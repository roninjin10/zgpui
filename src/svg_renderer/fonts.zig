//! Resolve platform fonts during parsing. Keep the owned files with the
//! document and return an independent read cursor for each raster pass.
const std = @import("std");
const svg = @import("svg_backend");
const z2d = @import("z2d");
const f = @import("../font.zig");
const ts = @import("../text_system.zig");
const Allocator = std.mem.Allocator;
const TextSystem = ts.TextSystem;
const Shape = svg.document.Shape;
const Font = z2d.font.Font;
const Character = struct { id: f.FontId, ch: u21 };
const FontChunks = svg.raster.FontChunks;
const PlatformFonts = svg.raster.PlatformFonts;

/// A font with complete coverage replaces the whole chunk. Otherwise
/// individual missing glyphs use the first fallback that supplied them.
const Choice = struct {
    complete: ?f.FontId = null,
    replacements: std.AutoHashMapUnmanaged(u21, f.FontId) = .empty,

    fn selected(self: *const Choice, ch: u21) ?f.FontId {
        return self.complete orelse self.replacements.get(ch);
    }
};
const Choices = std.AutoHashMapUnmanaged(f.FontId, Choice);

pub const SvgTextFont = struct {
    family: []const u8,
    size: f32,
    weight: []const u8 = "normal",
    style: []const u8 = "normal",
};

const Face = struct {
    data: ts.FontData,
    font: Font,
};

pub const Faces = struct {
    requests: std.HashMapUnmanaged(f.Font, ?f.FontId, f.Font.Context, 80) = .empty,
    faces: std.AutoHashMapUnmanaged(f.FontId, Face) = .empty,
    coverage: std.AutoHashMapUnmanaged(Character, bool) = .empty,
    chunks: std.StringHashMapUnmanaged(Choices) = .empty,

    pub fn deinit(self: *Faces, a: Allocator) void {
        var requests = self.requests.keyIterator();
        while (requests.next()) |request_key| a.free(request_key.family);
        self.requests.deinit(a);
        self.coverage.deinit(a);
        var chunks = self.chunks.iterator();
        while (chunks.next()) |chunk| {
            a.free(chunk.key_ptr.*);
            var choices = chunk.value_ptr.valueIterator();
            while (choices.next()) |choice| choice.replacements.deinit(a);
            chunk.value_ptr.deinit(a);
        }
        self.chunks.deinit(a);
        var it = self.faces.valueIterator();
        while (it.next()) |face| face.data.deinit();
        self.faces.deinit(a);
    }

    pub fn load(self: *Faces, a: Allocator, system: *TextSystem, doc: *svg.Document) !void {
        var chunks: FontChunks = .{};
        defer chunks.deinit(a);
        var prepare = Prepare{ .faces = self, .allocator = a, .system = system };
        var it = doc.paths();
        while (try it.next()) |item| {
            if (item == .image or item == .shape) {
                doc.shape_count += 1;
                if (doc.shape_count > (svg.Limits{}).max_shapes) return error.TooManyShapes;
            }
            if (item != .shape or item.shape.geometry != .text) continue;
            const id = try self.request(a, system, descriptor(item.shape));
            const run = item.shape.geometry.text;
            const text = try svg.raster.runText(a, run);
            defer a.free(text);
            try chunks.append(a, doc, run, text, if (id) |face| face.value else null, &prepare);
        }
        try chunks.flush(&prepare);
    }

    const Prepare = struct {
        faces: *Faces,
        allocator: Allocator,
        system: *TextSystem,

        pub fn call(self: *Prepare, text: []const u8, spans: []const FontChunks.Span) !void {
            // Nested SVGs can be reparsed into fresh trees during rendering.
            // Key by the normalized text, never by transient node pointers.
            const a = self.allocator;
            const choices = self.faces.chunks.getPtr(text) orelse blk: {
                try self.faces.chunks.ensureUnusedCapacity(a, 1);
                const key = try a.dupe(u8, text);
                self.faces.chunks.putAssumeCapacityNoClobber(key, .empty);
                break :blk self.faces.chunks.getPtr(key).?;
            };
            for (spans) |span| {
                const id = f.FontId.init(span.id orelse continue);
                if (choices.contains(id)) continue;
                try choices.ensureUnusedCapacity(a, 1);
                const choice = try self.faces.choose(a, self.system, id, text);
                choices.putAssumeCapacityNoClobber(id, choice);
            }
        }
    };

    pub fn provider(self: *const Faces) PlatformFonts {
        return .{ .ctx = self, .primary = primary, .select = select };
    }

    fn descriptor(shape: Shape) f.Font {
        return .{
            .family = shape.font_family orelse "",
            .weight = .init(@floatFromInt(shape.font_weight orelse 400)),
            .style = if (shape.font_italic orelse false) .italic else .normal,
        };
    }

    fn primary(context: *const anyopaque, shape: Shape) ?PlatformFonts.Face {
        const self: *const Faces = @ptrCast(@alignCast(context));
        const id = (self.requests.get(descriptor(shape)) orelse return null) orelse return null;
        return .{ .id = id.value, .font = &self.faces.getPtr(id).?.font };
    }

    fn select(context: *const anyopaque, text: []const u8, spans: []const FontChunks.Span, out: []?*const Font) void {
        const self: *const Faces = @ptrCast(@alignCast(context));
        const choices = self.chunks.getPtr(text) orelse return;
        for (spans) |span| {
            const id = f.FontId.init(span.id orelse continue);
            const choice = choices.getPtr(id) orelse continue;
            if (choice.complete == null and choice.replacements.count() == 0) continue;
            var i = span.first;
            var it = std.unicode.Utf8View.initUnchecked(text[span.start..span.end]).iterator();
            while (it.nextCodepoint()) |ch| : (i += 1) {
                if (choice.selected(ch)) |chosen| out[i] = &self.faces.getPtr(chosen).?.font;
            }
        }
    }

    fn request(self: *Faces, a: Allocator, system: *TextSystem, key: f.Font) !?f.FontId {
        if (self.requests.get(key)) |cached| return cached;
        try self.requests.ensureUnusedCapacity(a, 1);
        // The key can come from a nested SVG that will be dropped before
        // drawing. Own its family list independently of that document.
        var stable = key;
        stable.family = try a.dupe(u8, key.family);
        self.requests.putAssumeCapacityNoClobber(stable, null);
        var families: std.ArrayList([]const u8) = .empty;
        defer families.deinit(a);
        var names = std.mem.splitScalar(u8, key.family, ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t\r\n'\"");
            if (name.len == 0) continue;
            const family = if (generic(name)) |category| system.backend.genericFontFamily(category) orelse continue else name;
            try families.append(a, family);
        }

        // Platform lookup can succeed for a face with no readable outlines.
        // Try the remaining authored families before the system defaults.
        const descriptor_base: f.Font = .{ .weight = key.weight, .style = key.style };
        const explicit_count = families.items.len;
        try families.append(a, descriptor_base.family);
        try families.appendSlice(a, &ts.fallback_font_stack);
        var attempted: std.AutoHashMapUnmanaged(f.FontId, void) = .empty;
        defer attempted.deinit(a);
        for (families.items, 0..) |family, i| {
            var candidate = descriptor_base;
            candidate.family = family;
            var id = try system.directFont(candidate) orelse continue;
            if (i + 1 < explicit_count) {
                candidate.fallbacks = f.FontFallbacks.fromFonts(families.items[i + 1 .. explicit_count]);
                id = try system.directFont(candidate) orelse id;
            }
            if ((try attempted.getOrPut(a, id)).found_existing) continue;
            if (!try self.retain(a, system, id)) continue;
            self.requests.getPtr(stable).?.* = id;
            return id;
        }
        return null;
    }

    fn retain(self: *Faces, a: Allocator, system: *TextSystem, id: f.FontId) !bool {
        if (self.faces.contains(id)) return true;
        var data = system.backend.fontData(id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        } orelse return false;
        var retained = false;
        defer if (!retained) data.deinit();
        const file = z2d.font.File.loadBuffer(data.data) catch return false;
        const font = file.loadFontIndex(data.index) catch return false;
        try self.faces.put(a, id, .{ .font = font, .data = data });
        retained = true;
        return true;
    }

    fn covers(self: *Faces, a: Allocator, id: f.FontId, ch: u21) !bool {
        const entry = try self.coverage.getOrPut(a, .{ .id = id, .ch = ch });
        if (!entry.found_existing) {
            var cursor = self.faces.getPtr(id).?.font;
            entry.value_ptr.* = z2d.text.hasGlyph(&cursor, ch);
        }
        return entry.value_ptr.*;
    }

    // usvg 0.51.0 process_chunk / shape_text shape the entire chunk for
    // each span font. The first missing character selects the next face,
    // excluding every face tried so far. A span uses only its portion of
    // that result, including when the missing character was in a sibling.
    fn choose(self: *Faces, a: Allocator, system: *TextSystem, base: f.FontId, text: []const u8) !Choice {
        var result: Choice = .{};
        errdefer result.replacements.deinit(a);
        var used: std.ArrayList(f.FontId) = .empty;
        defer used.deinit(a);
        const utf8 = try std.unicode.Utf8View.init(text);
        var missing = utf8.iterator();
        while (missing.nextCodepoint()) |ch| {
            if (try self.covers(a, base, ch)) continue;
            if (used.items.len == 0) try used.append(a, base);
            while (!result.replacements.contains(ch)) {
                const next = system.backend.fallbackFont(base, ch, used.items) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return result,
                } orelse return result;
                for (used.items) |previous| if (next.eql(previous)) return result;
                try used.append(a, next);
                if (!try self.retain(a, system, next)) continue;
                var complete = true;
                var all = utf8.iterator();
                while (all.nextCodepoint()) |cp| {
                    if (!try self.covers(a, next, cp)) {
                        complete = false;
                    } else if (!result.replacements.contains(cp) and !try self.covers(a, base, cp)) {
                        try result.replacements.put(a, cp, next);
                    }
                }
                if (complete) {
                    result.complete = next;
                    result.replacements.clearAndFree(a);
                    return result;
                }
            }
        }
        return result;
    }
};

fn generic(name: []const u8) ?ts.GenericFontFamily {
    inline for (.{ "serif", "sans-serif", "monospace", "cursive", "fantasy" }, 0..) |candidate, i| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

fn advance(a: Allocator, face: Font, text: []const u8, size: f32) !f64 {
    if (text.len == 0) return 0;
    var cursor = face;
    var result = try z2d.text.shape(a, &cursor, text, 0, 0, .{ .mode = .extents_only, .size = size });
    defer result.deinit(a);
    return result.extents().advance;
}

/// Measure from the same face and shaper used for painting. Direct text
/// input keeps '<', '&', quotes and whitespace literal without building XML.
pub fn measure(a: Allocator, system: *TextSystem, text: []const u8, font: SvgTextFont) !f32 {
    if (font.size <= 0 or !std.math.isFinite(font.size) or text.len == 0) return 0;
    var faces: Faces = .{};
    defer faces.deinit(a);
    const style: f.FontStyle = if (std.ascii.eqlIgnoreCase(font.style, "italic"))
        .italic
    else if (std.ascii.eqlIgnoreCase(font.style, "oblique"))
        .oblique
    else
        .normal;
    const weight: u16 = if (std.ascii.eqlIgnoreCase(font.weight, "bold")) 700 else std.fmt.parseInt(u16, font.weight, 10) catch 400;
    const id = try faces.request(a, system, .{ .family = font.family, .weight = .init(@floatFromInt(weight)), .style = style }) orelse return 0;
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(a);
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const ch = try std.unicode.utf8Decode(bytes);
        if ((ch < 32 and ch != '\t' and ch != '\n' and ch != '\r') or ch == 0xfffe or ch == 0xffff or ch == 0x200b) continue;
        try normalized.appendSlice(a, if (ch < 32) " " else bytes);
    }
    const bytes = normalized.items;
    var choice = try faces.choose(a, system, id, bytes);
    defer choice.replacements.deinit(a);
    var selected = choice.complete orelse id;
    var start: usize = 0;
    var width: f64 = 0;
    var chars = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (chars.nextCodepointSlice()) |glyph| {
        const next = choice.selected(try std.unicode.utf8Decode(glyph)) orelse id;
        if (selected.eql(next)) continue;
        const end = chars.i - glyph.len;
        width += try advance(a, faces.faces.getPtr(selected).?.font, bytes[start..end], font.size);
        selected = next;
        start = end;
    }
    width += try advance(a, faces.faces.getPtr(selected).?.font, bytes[start..], font.size);
    return @floatCast(width);
}
