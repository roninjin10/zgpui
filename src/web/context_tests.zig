const std = @import("std");
const h = @import("host.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const ts = @import("../text_system.zig");
const l = @import("../line_layout.zig");
const Metrics = @import("canvas_text.zig").Metrics;
const Cell = @import("context.zig").Cell;
const Web = @import("text_system.zig").WebTextSystem;
const t = std.testing;
const A = std.mem.Allocator;
const px = g.px;
const Str = []const u8;

const Browser = struct {
    widths: usize = 0,
    last_x: f64 = 0,
    last_text: Str = "",
    last_flags: u32 = 0,
    invalid: bool = false,
    rtl: bool = false,
    weights: [2]f64 = @splat(0),
    added: usize = 0,
    fn host(self: *Browser) h.Host {
        return .{ .context = self, .invoke = call };
    }
    fn call(raw: ?*anyopaque, op: h.Op, p: h.Packet) f64 {
        const self: *Browser = @ptrCast(@alignCast(raw.?));
        switch (op) {
            .measure => {
                self.widths += 1;
                const advance: f32 = if (std.mem.eql(u8, p.text, "AV")) 14 else 8;
                const m = Metrics{ .advance = advance, .left = 0, .right = advance, .ascent = 700, .descent = 100, .font_ascent = 800, .font_descent = 200 };
                @memcpy(p.out, std.mem.asBytes(&m));
            },
            .shape => {
                const cells = std.mem.bytesAsSlice(Cell, @as([]align(@alignOf(Cell)) u8, @alignCast(p.out)));
                const step: f32 = if (std.mem.eql(u8, p.text, "AV")) 7 else 8;
                for (cells, 0..) |*cell, i| {
                    const x: f32 = @floatFromInt(if (self.rtl) cells.len - i - 1 else i);
                    cell.left = step * x;
                    cell.right = if (self.invalid) std.math.nan(f32) else cell.left + step;
                }
            },
            .raster => {
                self.last_x = p.x;
                self.last_text = p.text;
                self.last_flags = p.flags;
                @memset(p.out, 128);
            },
            .font_add => {
                if (self.added < self.weights.len) self.weights[self.added] = p.x;
                self.added += 1;
            },
            else => return 0,
        }
        return 1;
    }
};
fn exercise(a: A) !void {
    var browser = Browser{};
    var web = Web{ .allocator = a, .host = browser.host() };
    defer web.deinit();
    const id = try web.fontId(.{});
    var line = try web.layoutLine(a, "AV", px(20), &.{.{ .len = 2, .font_id = id }});
    defer line.deinit(a);
    try t.expectEqual(16, line.ascent.value);
    try t.expectEqual(4, line.descent.value);
    try t.expectEqual(14, line.width.value);
    const glyphs = line.runs.items[0].glyphs.items();
    const left = web.glyphs.glyph(id, glyphs[0].id).?;
    const right = web.glyphs.glyph(id, glyphs[1].id).?;
    try t.expect(left.text.ptr == right.text.ptr);
    try t.expectEqualStrings("AV", left.text);
    try t.expectEqual(left.crop.end, right.crop.begin);
    var params = f.RenderGlyphParams{ .font_id = id, .glyph_id = glyphs[0].id, .scale_factor = 1, .font_size = px(20) };
    const first = try web.glyphRasterBounds(params);
    const before = browser.widths;
    params.glyph_id = glyphs[1].id;
    const second = try web.glyphRasterBounds(params);
    try t.expectEqual(before, browser.widths);
    try t.expectEqual(first.origin.x.value + first.size.width.value, 7 + second.origin.x.value);
    var mask = try web.rasterizeGlyph(a, params, second);
    defer mask.deinit(a);
    try t.expectEqualStrings("AV", browser.last_text);
    try t.expectApproxEqAbs(-7, browser.last_x, 0.001);
}
test "web: contextual atlas masks share UTF-8, keep adjacent edges and clean up every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}
test "web: visual order retains byte offsets, rejects malformed runs and caps context" {
    const a = t.allocator;
    var browser = Browser{ .rtl = true };
    var web = Web{ .allocator = a, .host = browser.host() };
    defer web.deinit();
    const id = try web.fontId(.{});
    const bold = try web.fontId(f.Font.init("serif").bold());
    const text = "אבגX";
    const runs = [_]l.FontRun{ .{ .font_id = id, .len = 6 }, .{ .font_id = bold, .len = 1 } };
    var line = try web.layoutLine(a, text, px(20), &runs);
    defer line.deinit(a);
    try t.expectEqual(bold, line.runs.items[0].font_id);
    try t.expectEqual(6, line.runs.items[0].glyphs.items()[0].index);
    try t.expectEqual(4, line.runs.items[1].glyphs.items()[0].index);
    try t.expectEqual(0, line.runs.items[1].glyphs.items()[2].index);
    try t.expectEqual(false, line.isByteOrdered());
    try t.expectError(error.InvalidFontRuns, web.layoutLine(a, text, px(20), runs[0..1]));
    try t.expectError(error.InvalidFontRuns, web.layoutLine(a, text, px(20), &.{ .{ .font_id = id, .len = 1 }, .{ .font_id = id, .len = 6 } }));
    try t.expectError(error.InvalidFontRuns, web.layoutLine(a, text, px(20), &.{.{ .font_id = id, .len = std.math.maxInt(usize) }}));
    browser.invalid = true;
    try t.expectError(error.InvalidFontMetrics, web.layoutLine(a, text, px(20), &runs));
    browser.invalid = false;
    browser.rtl = false;
    const long: [145]u8 = @splat('f');
    var bounded = try web.layoutLine(a, &long, px(20), &.{.{ .font_id = id, .len = long.len }});
    defer bounded.deinit(a);
    for (bounded.runs.items[0].glyphs.items()) |glyph| try t.expect(web.glyphs.glyph(id, glyph.id).?.text.len <= 64);
}
test "web: font styles coexist, late installation avoids stale global metrics and atlas IDs" {
    const regular = @embedFile("../apple_text/fixtures/GpuiTestFallback-Regular.ttf");
    const bold = @embedFile("../apple_text/fixtures/GpuiTestFallback-Bold.ttf");
    const a = t.allocator;
    var browser = Browser{};
    var web = Web{ .allocator = a, .host = browser.host() };
    defer web.deinit();
    const desc = f.Font.init("GpuiTestFallback");
    const before = try web.fontId(desc);
    _ = try web.fontMetrics(before);
    try web.addFonts(&.{ regular, bold });
    try t.expectEqual([2]f64{ 400, 700 }, browser.weights);
    try t.expectEqual(0, web.cache.count());
    const after = try web.fontId(desc);
    try t.expect(!after.eql(before));
    var data = (try web.fontData(after)).?;
    defer data.deinit();
    var heavy = (try web.fontData(try web.fontId(desc.bold()))).?;
    defer heavy.deinit();
    try t.expectEqualSlices(u8, regular, data.data);
    try t.expectEqualSlices(u8, bold, heavy.data);
    try t.expectError(error.InvalidFont, web.addFonts(&.{"not a font"}));
    try t.expectEqual(after, try web.fontId(desc));
}
test "web: native emoji and CJK policy respects native color, preserves baseline and shifts the tail" {
    const Native = struct {
        fn layout(raw: *anyopaque, a: A, text: Str, size: g.Pixels, runs: []const l.FontRun) anyerror!l.LineLayout {
            const native: *ts.NoopTextSystem = @ptrCast(@alignCast(raw));
            const result = try native.layoutLine(a, text, size, runs);
            const glyphs = result.runs.items[0].glyphs.buffer.items;
            glyphs[0].id = .init(0);
            glyphs[1].is_emoji = false;
            return result;
        }
    };
    const a = t.allocator;
    var browser = Browser{};
    var native = ts.NoopTextSystem.init();
    var api = ts.PlatformTextSystem.init(&native);
    var table = api.vtable.*;
    table.layoutLine = Native.layout;
    api.vtable = &table;
    var web = Web{ .allocator = a, .host = browser.host(), .native = api };
    defer web.deinit();
    const id = try web.fontId(.{});
    const text = "漢😀😍!";
    const runs = [_]l.FontRun{.{ .font_id = id, .len = text.len }};
    for ([_]@TypeOf(web.policy){ .disabled, .emoji, .emoji_and_cjk }, [_]f32{ 36, 32, 34 }) |policy, width| {
        web.policy = policy;
        var line = try web.layoutLine(a, text, px(10), &runs);
        defer line.deinit(a);
        try t.expectEqual(width, line.width.value);
        try t.expectEqual(10.25, line.ascent.value);
        try t.expectEqual(2.75, line.descent.value);
        const tail = line.runs.items[line.runs.items.len - 1];
        try t.expectEqual(0, tail.font_id.value);
        const glyphs = tail.glyphs.items();
        try t.expectEqual(width - 6, glyphs[glyphs.len - 1].position.x.value);
        try t.expect(glyphs[glyphs.len - 2].is_emoji);
    }
    try t.expectEqual(2, browser.widths);
}

test "web: installed fonts expose sorted families, real units, color glyphs and cascade exclusions" {
    const a = t.allocator;
    var browser = Browser{};
    var web = Web{ .allocator = a, .host = browser.host() };
    defer web.deinit();
    try web.addFonts(&.{
        @embedFile("../apple_text/fixtures/GpuiTestWithoutM.ttf"),
        @embedFile("../apple_text/fixtures/GpuiTestFallback-Regular.ttf"),
        @embedFile("../apple_text/fixtures/GpuiTestFallback-Bold.ttf"),
        @embedFile("../apple_text/fixtures/GpuiTestFormat13.ttf"),
        @embedFile("../font/fixtures/GpuiTestColor.ttf"),
    });
    const names = try web.allFontNames(a);
    defer @import("../text_system/platform.zig").freeFontNames(a, names);
    try t.expectEqual(4, names.len);
    for (names[1..], names[0 .. names.len - 1]) |name, prev| try t.expect(std.mem.lessThan(u8, prev, name));
    const without = try web.fontId(.{ .family = "GpuiTestWithoutM" });
    try t.expectEqual(1024, (try web.fontMetrics(without)).units_per_em);
    try t.expectEqual(0, browser.widths);
    const primary = try web.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{ "GpuiTestFallback", "GpuiTestFormat13" }) });
    const regular = try web.fontId(.{ .family = "GpuiTestFallback" });
    const heavy = try web.fontId(f.Font.init("GpuiTestFallback").bold());
    try t.expect(try web.glyphForChar(primary, 'y') == null);
    try t.expect(try web.glyphForChar(regular, 'x') == null);
    try t.expect(try web.glyphForChar(heavy, 'x') != null);
    try t.expectEqual(regular, (try web.fallbackFont(primary, 'y', &.{})).?);
    try t.expectEqual(heavy, (try web.fallbackFont(primary, 'y', &.{regular})).?);
    try t.expect(try web.fallbackFont(primary, 0x10ffff, &.{}) == null);
    const value = "Ayx\u{e000}";
    var line = try web.layoutLine(a, value, px(16), &.{.{ .font_id = primary, .len = value.len }});
    defer line.deinit(a);
    try t.expectEqual(4, line.runs.items.len);
    try t.expectEqual(primary, line.runs.items[0].font_id);
    try t.expect(line.runs.items[0].glyphs.items()[0].is_emoji);
    try t.expectEqual(regular, line.runs.items[1].font_id);
    try t.expectEqual(heavy, line.runs.items[2].font_id);
    try t.expectEqual(try web.fontId(.{ .family = "GpuiTestFormat13" }), line.runs.items[3].font_id);
}

test "web: long RTL spans share joining context at boundaries and use directional atlas keys" {
    const a = t.allocator;
    var browser = Browser{ .rtl = true };
    var web = Web{ .allocator = a, .host = browser.host() };
    defer web.deinit();
    const id = try web.fontId(.{});
    const letters: [128][2]u8 = @splat("ب".*);
    const text = std.mem.asBytes(&letters);
    var line = try web.layoutLine(a, text, px(20), &.{.{ .font_id = id, .len = text.len }});
    defer line.deinit(a);
    const glyphs = line.runs.items[0].glyphs.items();
    try t.expectEqual(128, glyphs.len);
    for (glyphs, 0..) |glyph, i| {
        const entry = web.glyphs.glyph(id, glyph.id).?;
        try t.expect(entry.rtl and entry.text.len <= 64 * 2);
        if (i != 0) try t.expect(entry.crop.begin > 0);
        if (i + 1 != glyphs.len) try t.expect(entry.crop.end < 65535);
        try t.expectEqual(2 * (127 - i), glyph.index);
    }
    const entry = web.glyphs.glyph(id, glyphs[70].id).?;
    const ltr = try web.glyphs.getSlice(a, id, entry.text, entry.crop);
    try t.expect(!ltr.eql(glyphs[70].id));
    const params = f.RenderGlyphParams{ .font_id = id, .glyph_id = glyphs[70].id, .scale_factor = 1, .font_size = px(20) };
    var mask = try web.rasterizeGlyph(a, params, .init(.{}, .init(.init(4), .init(5))));
    defer mask.deinit(a);
    try t.expectEqual(4, browser.last_flags);
}

test "web: feature-bearing CSS separates escaped families from validated tags" {
    const a = t.allocator;
    var browser = Browser{};
    var web = Web{ .allocator = a, .host = browser.host() };
    defer web.deinit();
    const id = try web.fontId(.{ .family = "A\tB", .features = .init(&.{
        .{ .tag = .expectValid("kern".*), .value = 0 },
        .{ .tag = .expectValid("ss01".*), .value = 1 },
    }) });
    const desc = try web.css(id, 24, false);
    defer a.free(desc);
    try t.expectEqualStrings("normal 400 24px \"A B\", sans-serif\t\"kern\" 0, \"ss01\" 1", desc);
}
