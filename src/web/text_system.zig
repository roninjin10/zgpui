//! PlatformTextSystem adapter. A supplied native shaper has first refusal.
//! Browser-only applications use document fonts and dynamically added faces.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const f = @import("../font.zig");
const ot = @import("../font/opentype.zig");
const g = @import("../geometry.zig");
const px = g.px;
const l = @import("../line_layout.zig");
const ts = @import("../text_system.zig");
const Host = @import("host.zig").Host;
const GlyphCache = @import("glyph_cache.zig").GlyphCache;
const classify = @import("canvas_fallback.zig");
const canvas = @import("canvas_text.zig");
const runs = @import("run_replacements.zig");
const bit: usize = 1 << (@bitSizeOf(usize) - 1);
const Font = struct { id: f.FontId, desc: f.Font, mono: bool };
const Traits = struct {
    weight: u16 = 400,
    style: f.FontStyle = .normal,
    mono: bool = false,
    fn read(bytes: Str) Traits {
        const dir = ot.Directory.init(bytes, 0) orelse return .{};
        var face = Traits{};
        if (dir.table("head".*)) |head| if (head.len >= 46) {
            const flags = ot.be16(head, 44);
            if (flags & 2 != 0) face.style = .italic;
            if (flags & 1 != 0) face.weight = 700;
        };
        if (dir.table("OS/2".*)) |os| {
            if (os.len >= 6) {
                const weight = ot.be16(os, 4);
                if (weight >= 1 and weight <= 1000) face.weight = weight;
            }
            if (os.len >= 64) {
                const flags = ot.be16(os, 62);
                if (flags & 512 != 0) face.style = .oblique else if (flags & 1 != 0) face.style = .italic;
            }
        }
        if (dir.table("post".*)) |post| if (post.len >= 16) {
            face.mono = ot.be32(post, 12) != 0;
        };
        return face;
    }
};
const FontFile = struct { name: []u8, data: ts.FontData, face: Traits };
const Key = struct { font: usize, glyph: u32, size: u32 };
const T = WebTextSystem;
pub const WebTextSystem = struct {
    allocator: A,
    host: Host,
    native: ?ts.PlatformTextSystem = null,
    policy: classify.CanvasFontFallback = .emoji,
    glyphs: GlyphCache = .{},
    fonts: std.ArrayList(Font) = .empty,
    files: std.ArrayList(FontFile) = .empty,
    // Older IDs may still be referenced by retained scenes and cached metrics.
    current_fonts: usize = 0,
    cache: std.AutoHashMapUnmanaged(Key, canvas.Metrics) = .empty,
    sink: ?f.MissingGlyphSink = null,

    pub fn deinit(self: *T) void {
        const a = self.allocator;
        for (self.fonts.items) |*font| font.desc.deinit(a);
        self.fonts.deinit(a);
        for (self.files.items) |*file| {
            self.host.send(.font_remove, .{ .text = file.name });
            file.data.deinit();
            a.free(file.name);
        }
        self.files.deinit(a);
        self.glyphs.deinit(a);
        self.cache.deinit(a);
        self.* = undefined;
    }
    pub fn setMissingGlyphSink(self: *T, sink: ?f.MissingGlyphSink) void {
        self.sink = sink;
    }
    pub fn fontsChanged(self: *T) void {
        self.cache.clearRetainingCapacity();
        if (self.native == null) self.current_fonts = self.fonts.items.len;
    }
    fn match(self: *T, desc: f.Font) ?*FontFile {
        var best: ?*FontFile = null;
        var score: f32 = std.math.inf(f32);
        for (self.files.items) |*file| {
            if (!std.ascii.eqlIgnoreCase(file.name, desc.family)) continue;
            const distance = @abs(@as(f32, @floatFromInt(file.face.weight)) - desc.weight.value) + @as(f32, if (file.face.style == desc.style) 0 else 1000);
            if (distance <= score) {
                best = file;
                score = distance;
            }
        }
        return best;
    }
    pub fn addFonts(self: *T, files: []const Str) !void {
        if (self.native) |native| {
            try native.addFonts(files);
            self.cache.clearRetainingCapacity();
            return;
        }
        for (files) |bytes| {
            const name = try familyName(self.allocator, bytes);
            errdefer self.allocator.free(name);
            var data = try ts.FontData.init(self.allocator, bytes, 0);
            errdefer data.deinit();
            try self.files.ensureUnusedCapacity(self.allocator, 1);
            const face = Traits.read(bytes);
            if (self.host.call(.font_add, .{ .text = name, .data = bytes, .x = @floatFromInt(face.weight), .flags = @backingInt(face.style) }) == 0) return error.FontLoadFailed;
            for (self.files.items) |*old| {
                if (old.face.style == face.style and old.face.weight == face.weight and std.mem.eql(u8, old.name, name)) {
                    self.allocator.free(old.name);
                    old.data.deinit();
                    old.* = .{ .name = name, .data = data, .face = face };
                    break;
                }
            } else self.files.appendAssumeCapacity(.{ .name = name, .data = data, .face = face });
            self.fontsChanged();
        }
    }
    pub fn allFontNames(self: *T, a: A) ![][]const u8 {
        if (self.native) |native| return native.allFontNames(a);
        const list = try a.alloc(Str, self.files.items.len + 1);
        errdefer a.free(list);
        var i: usize = 0;
        errdefer for (list[0..i]) |item| a.free(item);
        for (list) |*item| {
            item.* = try a.dupe(u8, if (i == 0) f.SYSTEM_UI_FONT else self.files.items[i - 1].name);
            i += 1;
        }
        return list;
    }
    pub fn genericFontFamily(self: *T, family: ts.GenericFontFamily) ?Str {
        if (self.native) |native| return native.genericFontFamily(family);
        return if (family == .sans_serif) "sans-serif" else @tagName(family);
    }
    pub fn fontId(self: *T, desc: f.Font) !f.FontId {
        const id = if (self.native) |native| try native.fontId(desc) else f.FontId.init(self.fonts.items.len);
        if (id.value >= bit) return error.FontIdExhausted;
        for (self.fonts.items[self.current_fonts..]) |font| if (if (self.native != null) font.id.eql(id) else font.desc.eql(desc)) return font.id;
        const mono = if (self.native) |native| blk: {
            const thin = try native.glyphForChar(id, 'i') orelse break :blk false;
            const wide = try native.glyphForChar(id, 'm') orelse break :blk false;
            break :blk (try native.advance(id, thin)).width == (try native.advance(id, wide)).width;
        } else if (self.match(desc)) |file| file.face.mono else std.ascii.findIgnoreCase(desc.family, "mono") != null;
        try self.fonts.ensureUnusedCapacity(self.allocator, 1);
        self.fonts.appendAssumeCapacity(.{ .id = id, .mono = mono, .desc = try desc.clone(self.allocator) });
        return id;
    }
    fn record(self: *T, id: f.FontId) !*Font {
        const raw = id.value & ~bit;
        if (raw < self.fonts.items.len and self.fonts.items[raw].id.value == raw) return &self.fonts.items[raw];
        for (self.fonts.items) |*item| if (item.id.value == raw) return item;
        return error.InvalidFontId;
    }
    pub fn fontClass(self: *T, id: f.FontId) f.FallbackFontClass {
        const entry = self.record(id) catch return .proportional;
        return if (entry.mono) .monospace else .proportional;
    }
    fn isNative(self: *T, id: f.FontId) bool {
        return self.native != null and id.value & bit == 0;
    }
    fn base(id: f.FontId) f.FontId {
        return .init(id.value & ~bit);
    }
    pub fn prewarmFonts(self: *T, ids: []const f.FontId) !void {
        const native = self.native orelse return;
        const tmp = try self.allocator.alloc(f.FontId, ids.len);
        defer self.allocator.free(tmp);
        for (ids, tmp) |id, *mapped| mapped.* = base(id);
        try native.prewarmFonts(tmp);
    }
    pub fn fontData(self: *T, id: f.FontId) !?ts.FontData {
        if (id.value & bit != 0) return null;
        if (self.native) |native| return native.fontData(id);
        const font = try self.record(id);
        if (self.match(font.desc)) |file| return file.data.clone();
        return null;
    }
    pub fn fallbackFont(self: *T, id: f.FontId, character: u21, excluded: []const f.FontId) !?f.FontId {
        if (self.native) |native| return native.fallbackFont(base(id), character, excluded);
        return null;
    }
    pub fn fontMetrics(self: *T, id: f.FontId) !f.FontMetrics {
        if (self.native) |native| return native.fontMetrics(base(id));
        const glyph = try self.glyphs.getOrInsert(self.allocator, id, "Hg", false);
        const ink = try self.measure(id, glyph, 1000);
        const cap = try self.measure(id, try self.glyphs.getOrInsert(self.allocator, id, "H", false), 1000);
        const lower = try self.measure(id, try self.glyphs.getOrInsert(self.allocator, id, "x", false), 1000);
        return .{ .units_per_em = 1000, .ascent = if (ink.font_ascent > 0) ink.font_ascent else ink.ascent, .descent = if (ink.font_descent > 0) -ink.font_descent else -ink.descent, .line_gap = 0, .underline_position = -100, .underline_thickness = 50, .cap_height = cap.ascent, .x_height = lower.ascent, .bounding_box = .init(.init(ink.left, -ink.descent), .init(ink.right - ink.left, ink.ascent + ink.descent)) };
    }
    fn units(self: *T, id: f.FontId) !f32 {
        return if (self.native) |native| @floatFromInt((try native.fontMetrics(base(id))).units_per_em) else 1000;
    }
    pub fn typographicBounds(self: *T, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
        if (self.isNative(id)) return self.native.?.typographicBounds(id, glyph);
        const ink = try self.measure(id, glyph, try self.units(id));
        return .init(.init(ink.left, -ink.descent), .init(ink.right - ink.left, ink.ascent + ink.descent));
    }
    pub fn advance(self: *T, id: f.FontId, glyph: f.GlyphId) !g.Size(f32) {
        if (self.isNative(id)) return self.native.?.advance(id, glyph);
        return .init((try self.measure(id, glyph, try self.units(id))).advance, 0);
    }
    pub fn glyphForChar(self: *T, id: f.FontId, c: u21) !?f.GlyphId {
        if (self.isNative(id)) return self.native.?.glyphForChar(id, c);
        var bytes: [4]u8 = undefined;
        const text = bytes[0..try std.unicode.utf8Encode(c, &bytes)];
        return try self.glyphs.getOrInsert(self.allocator, id, text, if (classify.classifyCanvasFallback(text)) |choice| choice.emoji_presentation else false);
    }
    pub fn css(self: *T, id: f.FontId, size: f32, color: bool) ![]u8 {
        const font = try self.record(id);
        return canvas.cssFont(self.allocator, font.desc, font.mono, color, size);
    }
    pub fn measure(self: *T, id: f.FontId, glyph: f.GlyphId, size: f32) anyerror!canvas.Metrics {
        const key = Key{ .font = id.value, .glyph = glyph.value, .size = @bitCast(size) };
        if (self.cache.get(key)) |value| return value;
        const entry = self.glyphs.glyph(id, glyph) orelse return error.InvalidGlyph;
        if (entry.word) |whole| return (try self.measure(id, whole, size)).slice(entry.crop);
        const family = try self.css(id, size, entry.color);
        defer self.allocator.free(family);
        const result = try canvas.measure(self.host, entry.text, family);
        if (self.cache.count() >= 4096) self.cache.clearRetainingCapacity();
        try self.cache.put(self.allocator, key, result);
        return result;
    }
    pub fn glyphRasterBounds(self: *T, p: f.RenderGlyphParams) !g.Bounds(g.DevicePixels) {
        if (self.isNative(p.font_id)) return self.native.?.glyphRasterBounds(p);
        const entry = self.glyphs.glyph(p.font_id, p.glyph_id) orelse return error.InvalidGlyph;
        return (try self.measure(p.font_id, p.glyph_id, p.font_size.value * p.scale_factor)).croppedBounds(p, entry.crop);
    }
    pub fn rasterizeGlyph(self: *T, a: A, p: f.RenderGlyphParams, bounds: g.Bounds(g.DevicePixels)) !ts.RasterizedGlyph {
        if (self.isNative(p.font_id)) return self.native.?.rasterizeGlyph(a, p, bounds);
        const entry = self.glyphs.glyph(p.font_id, p.glyph_id) orelse return error.InvalidGlyph;
        const family = try self.css(p.font_id, p.font_size.value * p.scale_factor, entry.color);
        defer self.allocator.free(family);
        const shift = if (entry.word) |whole| (try self.measure(p.font_id, whole, p.font_size.value * p.scale_factor)).advance * entry.crop.first() else 0;
        return .{ .size = bounds.size, .data = try canvas.rasterizeAt(a, self.host, entry.text, family, entry.color, p, bounds, shift) };
    }
    pub fn recommendedRenderingMode(self: *T, id: f.FontId, size: g.Pixels) f.TextRenderingMode {
        return if (self.isNative(id)) self.native.?.recommendedRenderingMode(id, size) else .grayscale;
    }
    pub fn glyphDilationForColor(self: *T, color: f.Hsla) u8 {
        return if (self.native) |native| native.glyphDilationForColor(color) else 0;
    }

    pub fn layoutLine(self: *T, a: A, text: Str, size: g.Pixels, fonts: []const l.FontRun) !l.LineLayout {
        const native = self.native orelse return @import("context.zig").layout(self, a, text, size, fonts);
        const mapped = try a.alloc(l.FontRun, fonts.len);
        defer a.free(mapped);
        for (fonts, mapped) |run, *target| target.* = .{ .len = run.len, .font_id = base(run.font_id) };
        var line = try native.layoutLine(a, text, size, mapped);
        errdefer line.deinit(a);
        if (self.policy != .disabled and size.value > 0 and std.math.isFinite(size.value)) {
            var candidates = try runs.collectCandidates(a, text, mapped, &line);
            defer candidates.deinit(a);
            var replacements: std.ArrayList(runs.Replacement) = .empty;
            defer replacements.deinit(a);
            for (candidates.items) |candidate| {
                const span = candidate.glyphs orelse continue;
                if (!self.policy.allows(candidate.is_emoji) or !span.contiguous or (!span.missing and !(candidate.color and !span.native_color))) continue;
                const width = span.end_x.value - span.position.x.value;
                if (width < 0) continue;
                const id = f.FontId.init(candidate.font_id.value | bit);
                const glyph = try self.glyphs.getOrInsert(self.allocator, id, text[candidate.source.start..candidate.source.end], candidate.color);
                const ink = self.measure(id, glyph, size.value) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                try replacements.append(a, .{ .glyph_range = span.range, .font_id = id, .glyph = .{ .index = candidate.source.start, .position = span.position, .id = glyph, .is_emoji = candidate.color }, .width_delta = px(ink.advance - width) });
            }
            std.mem.sortUnstable(runs.Replacement, replacements.items, {}, runs.Replacement.less);
            try runs.applyReplacements(a, &line, replacements.items);
        }
        if (self.sink) |sink| {
            var missing: std.ArrayList(usize) = .empty;
            defer missing.deinit(a);
            for (line.runs.items) |r| if (r.font_id.value & bit == 0) {
                for (r.glyphs.items()) |glyph| if (glyph.id.value == 0) {
                    try missing.append(a, glyph.index);
                };
            };
            if (missing.items.len != 0) sink.report(a, try f.MissingGlyph.forTextIndices(a, text, mapped, missing.items, self));
        }
        return line;
    }
};

fn familyName(a: A, bytes: Str) ![]u8 {
    const dir = ot.Directory.init(bytes, 0) orelse return error.InvalidFont;
    const names = dir.table("name".*) orelse return error.InvalidFont;
    if (names.len < 6) return error.InvalidFont;
    const entries = ot.records(names, 6, ot.be16(names, 2), 12) orelse return error.InvalidFont;
    const base: usize = ot.be16(names, 4);
    for ([_]u16{ 16, 1 }) |kind| for (0..entries.len / 12) |i| {
        const offset = i * 12;
        if (ot.be16(entries, offset + 6) != kind) continue;
        const start = base + ot.be16(entries, offset + 10);
        const end = start + ot.be16(entries, offset + 8);
        if (end > names.len or end == start) continue;
        const platform = ot.be16(entries, offset);
        if (platform == 0 or platform == 3) {
            const n = end - start;
            if (n % 2 != 0) continue;
            const wide = try a.alloc(u16, n / 2);
            defer a.free(wide);
            for (wide, 0..) |*cp, j| cp.* = std.mem.nativeToLittle(u16, ot.be16(names, start + j * 2));
            return std.unicode.utf16LeToUtf8Alloc(a, wide);
        }
        if (platform == 1 and std.unicode.utf8ValidateSlice(names[start..end])) return a.dupe(u8, names[start..end]);
    };
    return error.InvalidFont;
}

test "web: browser shaping caches measurements, uses byte indices and reports bounded raster sizes" {
    const h = @import("host.zig");
    const Mock = struct {
        fn call(_: ?*anyopaque, op: h.Op, p: h.Packet) f64 {
            switch (op) {
                .measure => {
                    const metrics = canvas.Metrics{ .advance = 8, .left = -1, .right = 7, .ascent = 6, .descent = 2 };
                    @memcpy(p.out, std.mem.asBytes(&metrics));
                },
                .raster => @memset(p.out, 128),
                else => return 0,
            }
            return 1;
        }
    };
    const t = std.testing;
    const a = t.allocator;
    var web = T{ .allocator = a, .host = .{ .invoke = Mock.call } };
    defer web.deinit();
    const system = ts.PlatformTextSystem.init(&web);
    const id = try system.fontId(.{});
    const text = "é👩‍💻!";
    var line = try system.layoutLine(a, text, px(16), &.{.{ .font_id = id, .len = text.len }});
    defer line.deinit(a);
    try t.expectEqual(24, line.width.value);
    const glyphs = line.runs.items[0].glyphs.items();
    try t.expectEqual(3, glyphs.len);
    try t.expectEqual(2, glyphs[1].index);
    try t.expect(glyphs[1].is_emoji);
    const params = f.RenderGlyphParams{ .font_size = px(16), .font_id = id, .glyph_id = glyphs[0].id, .scale_factor = 1 };
    const bounds = try system.glyphRasterBounds(params);
    var image = try system.rasterizeGlyph(a, params, bounds);
    defer image.deinit(a);
    try t.expectEqual(100, image.data.len);
    try t.expectError(error.InvalidRasterSize, system.rasterizeGlyph(a, params, .init(.{}, .init(.init(4096), .init(4096)))));
}

test {
    _ = @import("context_tests.zig");
}
