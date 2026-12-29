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
    alternatives: std.AutoHashMapUnmanaged(Character, ?f.FontId) = .empty,

    pub fn deinit(self: *Faces, a: Allocator) void {
        var requests = self.requests.keyIterator();
        while (requests.next()) |request_key| a.free(request_key.family);
        self.requests.deinit(a);
        self.alternatives.deinit(a);
        var it = self.faces.valueIterator();
        while (it.next()) |face| face.data.deinit();
        self.faces.deinit(a);
    }

    pub fn load(self: *Faces, a: Allocator, system: *TextSystem, doc: *svg.Document) !void {
        var it = doc.paths();
        while (try it.next()) |item| {
            if (item == .image or item == .shape) {
                doc.shape_count += 1;
                if (doc.shape_count > (svg.Limits{}).max_shapes) return error.TooManyShapes;
            }
            if (item != .shape or item.shape.geometry != .text) continue;
            const key = descriptor(item.shape);
            const id = try self.request(a, system, key) orelse continue;
            var utf8 = (try std.unicode.Utf8View.init(item.shape.geometry.text.utf8)).iterator();
            while (utf8.nextCodepoint()) |ch| {
                _ = try self.alternative(a, system, id, ch);
            }
        }
    }

    pub fn provider(self: *const Faces) svg.raster.PlatformFonts {
        return .{ .ctx = self, .primary = primary, .fallback = fallback };
    }

    fn descriptor(shape: Shape) f.Font {
        return .{
            .family = shape.font_family orelse "",
            .weight = .init(@floatFromInt(shape.font_weight orelse 400)),
            .style = if (shape.font_italic orelse false) .italic else .normal,
        };
    }

    fn primary(context: *const anyopaque, shape: Shape) ?Font {
        const self: *const Faces = @ptrCast(@alignCast(context));
        const id = (self.requests.get(descriptor(shape)) orelse return null) orelse return null;
        return self.faces.getPtr(id).?.font;
    }

    fn fallback(context: *const anyopaque, shape: Shape, glyph: []const u8) ?Font {
        const self: *const Faces = @ptrCast(@alignCast(context));
        const id = (self.requests.get(descriptor(shape)) orelse return null) orelse return null;
        const ch = std.unicode.utf8Decode(glyph) catch return null;
        const selected = (self.alternatives.get(.{ .id = id, .ch = ch }) orelse return null) orelse return null;
        return self.faces.getPtr(selected).?.font;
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

        const id = try system.resolveFontStack(.{ .weight = key.weight, .style = key.style }, families.items) orelse return null;
        if (!try self.retain(a, system, id)) return null;
        self.requests.getPtr(stable).?.* = id;
        return id;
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

    fn alternative(self: *Faces, a: Allocator, system: *TextSystem, id: f.FontId, ch: u21) !?f.FontId {
        const entry = try self.alternatives.getOrPut(a, .{ .id = id, .ch = ch });
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = null;
        if (try hasGlyph(system, id, ch)) return null;
        var excluded: [16]f.FontId = @splat(id);
        for (1..excluded.len) |n| {
            const used = excluded[0..n];
            const next = system.backend.fallbackFont(id, ch, used) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            } orelse return null;
            for (used) |previous| if (next.eql(previous)) return null;
            if (try self.retain(a, system, next) and try hasGlyph(system, next, ch)) {
                entry.value_ptr.* = next;
                return next;
            }
            excluded[n] = next;
        }
        return null;
    }
};

fn hasGlyph(system: *TextSystem, id: f.FontId, ch: u21) !bool {
    const glyph = system.backend.glyphForChar(id, ch) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    } orelse return false;
    return glyph.value != 0;
}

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
    var run: std.ArrayList(u8) = .empty;
    defer run.deinit(a);
    var selected = id;
    var width: f64 = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const ch = try std.unicode.utf8Decode(bytes);
        if ((ch < 32 and ch != '\t' and ch != '\n' and ch != '\r') or ch == 0xfffe or ch == 0xffff or ch == 0x200b) continue;
        const next = try faces.alternative(a, system, id, ch) orelse id;
        if (!selected.eql(next)) {
            width += try advance(a, faces.faces.getPtr(selected).?.font, run.items, font.size);
            run.clearRetainingCapacity();
            selected = next;
        }
        try run.appendSlice(a, if (ch < 32) " " else bytes);
    }
    width += try advance(a, faces.faces.getPtr(selected).?.font, run.items, font.size);
    return @floatCast(width);
}
