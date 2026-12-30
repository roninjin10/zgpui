//! Tests use a recording window to verify the same paint requests a platform
//! window would receive, without opening a native window or loading fonts.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/text_system/line.rs at
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const t = std.testing;
const expect = t.expect;
const eq = t.expectEqual;
const a = t.allocator;
const api = @import("../text_system.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const px = g.px;
const point = g.point;
const Pixels = g.Pixels;
const Point = g.Point(Pixels);
const Bounds = g.Bounds(Pixels);
const Hsla = f.Hsla;
const black = Hsla.black();
const white = Hsla.white();
const blue = Hsla.blue();
const Decoration = api.DecorationRun;

const Descr = struct { usize, f32 };
fn make(text: []const u8, glyphs: []const Descr, width: f32, decorations: []const Decoration) !api.ShapedLine {
    var layout: l.LineLayout = .{ .font_size = px(16), .ascent = px(12), .descent = px(4), .width = px(width), .len = text.len };
    defer layout.deinit(a);
    try layout.runs.append(a, .{ .font_id = .init(1) });
    for (glyphs, 0..) |d, i| {
        try layout.runs.items[0].glyphs.push(a, .{ .id = .init(@intCast(i + 1)), .index = d[0], .position = point(px(d[1]), px(0)) });
    }
    return api.ShapedLine.init(a, text, &layout, decorations);
}

const Paint = struct {
    const State = struct { prepared: usize = 0 };
    const Run = struct { color: Hsla, font: f.FontId, size: Pixels };
    const Glyph = struct { origin: Point, id: f.GlyphId, run: Run, emoji: bool = false };
    const Mark = struct { origin: Point, width: Pixels, color: Hsla, thickness: Pixels, wavy: bool = false };
    const Fill = struct { bounds: Bounds, color: Hsla };

    active: bool = false,
    layers: usize = 0,
    prepared: usize = 0,
    fail_prepare: bool = false,
    fail_glyph: bool = false,
    glyphs: std.ArrayList(Glyph) = .empty,
    underlines: std.ArrayList(Mark) = .empty,
    strikes: std.ArrayList(Mark) = .empty,
    backgrounds: std.ArrayList(Fill) = .empty,

    fn deinit(self: *Paint) void {
        std.debug.assert(!self.active);
        self.glyphs.deinit(a);
        self.underlines.deinit(a);
        self.strikes.deinit(a);
        self.backgrounds.deinit(a);
    }
    pub fn beginTextLayer(self: *Paint) !void {
        try expect(!self.active);
        self.active = true;
        self.layers += 1;
    }
    pub fn endTextLayer(self: *Paint) void {
        std.debug.assert(self.active);
        self.active = false;
    }
    pub fn glyphPaintState(self: *Paint) State {
        std.debug.assert(self.active);
        return .{};
    }
    pub fn prepareGlyphRun(self: *Paint, state: *State, font: f.FontId, size: Pixels, color: Hsla) !Run {
        if (self.fail_prepare) return error.FailedPreparation;
        self.prepared += 1;
        state.prepared += 1;
        return .{ .font = font, .size = size, .color = color };
    }
    pub fn paintGlyphWithState(self: *Paint, run: *const Run, origin: Point, id: f.GlyphId) !void {
        if (self.fail_glyph) return error.FailedGlyph;
        try self.glyphs.append(a, .{ .origin = origin, .id = id, .run = run.* });
    }
    pub fn paintEmojiWithState(self: *Paint, state: *const State, origin: Point, font: f.FontId, id: f.GlyphId, size: Pixels) !void {
        try expect(state.prepared > 0);
        try self.glyphs.append(a, .{ .origin = origin, .id = id, .run = .{ .font = font, .size = size, .color = black }, .emoji = true });
    }
    pub fn paintUnderline(self: *Paint, origin: Point, width: Pixels, style: f.UnderlineStyle) !void {
        try self.underlines.append(a, .{ .origin = origin, .width = width, .color = style.color.?, .thickness = style.thickness, .wavy = style.wavy });
    }
    pub fn paintStrikethrough(self: *Paint, origin: Point, width: Pixels, style: f.StrikethroughStyle) !void {
        try self.strikes.append(a, .{ .origin = origin, .width = width, .color = style.color.?, .thickness = style.thickness });
    }
    pub fn paintTextBackground(self: *Paint, bounds: Bounds, color: Hsla) !void {
        try self.backgrounds.append(a, .{ .bounds = bounds, .color = color });
    }
};

test "glyph spans borrow one painter, refresh after underline callbacks and close on failure" {
    const Window = struct {
        target: Paint = .{},
        acquisitions: usize = 0,
        callbacks: usize = 0,
        synchronized_callbacks: usize = 0,

        pub fn beginTextLayer(self: *@This()) !void {
            try self.target.beginTextLayer();
        }
        pub fn endTextLayer(self: *@This()) void {
            self.target.endTextLayer();
        }
        pub fn glyphPaintState(self: *@This()) Paint.State {
            return self.target.glyphPaintState();
        }
        pub fn spritePainter(self: *@This()) *Paint {
            self.acquisitions += 1;
            self.synchronized_callbacks = self.callbacks;
            return &self.target;
        }
        pub fn paintStrikethrough(self: *@This(), origin: Point, width: Pixels, style: f.StrikethroughStyle) !void {
            try self.target.paintStrikethrough(origin, width, style);
        }
        fn underline(_: api.DecorationRange, origin: Point, width: Pixels, style: f.UnderlineStyle, self: *@This()) !void {
            self.callbacks += 1;
            try self.target.paintUnderline(origin, width, style);
        }
    };
    var window: Window = .{};
    defer window.target.deinit();
    var line = try make("abcde", &.{ .{ 0, 0 }, .{ 1, 4 }, .{ 2, 8 }, .{ 3, 12 }, .{ 4, 16 } }, 20, &.{
        .{ .len = 3, .color = blue, .underline = .{} },
        .{ .len = 2, .color = white },
    });
    defer line.deinit();
    try line.paintWithUnderlineHandler(.{}, px(20), .left, null, &window, Window.underline);
    try eq(2, window.acquisitions);
    try eq(1, window.synchronized_callbacks);
    try eq(5, window.target.glyphs.items.len);
    try eq(white, window.target.glyphs.items[3].run.color);
    window.target.fail_prepare = true;
    try t.expectError(error.FailedPreparation, line.paintWithUnderlineHandler(.{}, px(20), .left, null, &window, Window.underline));
    try expect(!window.target.active);
    try eq(5, window.target.glyphs.items.len);
    window.target.fail_prepare = false;
    window.target.fail_glyph = true;
    try t.expectError(error.FailedGlyph, line.paintWithUnderlineHandler(.{}, px(20), .left, null, &window, Window.underline));
    try expect(!window.target.active);
    try eq(3, window.target.layers);
}

test "style spans respect repeated clusters, reverse order and mixed runs that return to a style" {
    const styles = [_]Decoration{
        .{ .len = 3, .color = blue, .background_color = black },
        .{ .len = 0, .color = white },
        .{ .len = 2, .color = white, .background_color = blue },
    };
    var prng = std.Random.DefaultPrng.init(0xf80b6f94);
    const rng = prng.random();
    for (0..96) |trial| {
        var glyphs: [12]Descr = undefined;
        for (&glyphs, 0..) |*glyph, i| {
            const index = switch (trial % 3) {
                0 => i / 2,
                1 => 5 - i / 2,
                else => if (i == 0 or i == glyphs.len - 1) @as(usize, 0) else rng.uintLessThan(usize, 6),
            };
            glyph.* = .{ index, @floatFromInt(i * 4) };
        }
        var line = try make("abcdef", &glyphs, 48, &styles);
        defer line.deinit();
        var paint: Paint = .{};
        defer paint.deinit();
        try line.paint(.{}, px(16), .left, null, &paint);
        try line.paintBackground(.{}, px(16), .left, null, &paint);
        try eq(glyphs.len, paint.glyphs.items.len);
        var previous: ?Hsla = null;
        var spans: usize = 0;
        for (glyphs, paint.glyphs.items) |glyph, drawn| {
            const color = if (glyph[0] < 3) blue else if (glyph[0] < 5) white else black;
            const bg: ?Hsla = if (glyph[0] < 3) black else if (glyph[0] < 5) blue else null;
            try eq(color, drawn.run.color);
            if (previous == null or !previous.?.eql(color)) spans += 1;
            previous = color;
            var actual: ?Hsla = null;
            for (paint.backgrounds.items) |fill| {
                const left = fill.bounds.origin.x.value;
                if (glyph[1] >= left and glyph[1] < left + fill.bounds.size.width.value) {
                    try expect(actual == null);
                    actual = fill.color;
                }
            }
            try eq(bg, actual);
        }
        try eq(spans, paint.prepared);
    }
}

const Handler = struct {
    ranges: std.ArrayList(api.DecorationRange) = .empty,
    pub fn paintUnderline(self: *Handler, range: api.DecorationRange, origin: Point, width: Pixels, style: f.UnderlineStyle, window: *Paint) !void {
        try self.ranges.append(a, range);
        try window.paintUnderline(origin, width, style);
    }
};

test "underline handler and default paint share geometry, resolved colors, merged ranges and batching" {
    const decorations = [_]Decoration{
        .{ .len = 1, .color = blue, .background_color = white, .underline = .{ .thickness = px(2), .wavy = true }, .strikethrough = .{ .thickness = px(1) } },
        .{ .len = 2, .color = black, .background_color = white, .underline = .{ .color = blue, .thickness = px(2), .wavy = true }, .strikethrough = .{ .color = blue, .thickness = px(1) } },
        .{ .len = 1, .color = white, .background_color = blue, .underline = .{ .thickness = px(2) } },
    };
    var line = try make("abcde", &.{ .{ 0, 0 }, .{ 1, 8 }, .{ 2, 16 }, .{ 3, 24 }, .{ 4, 32 } }, 40, &decorations);
    defer line.deinit();
    const origin = point(px(-4.25), px(7.125));
    var paint: Paint = .{};
    defer paint.deinit();
    try line.paintBackground(origin, px(20), .center, px(80), &paint);
    try line.paint(origin, px(20), .center, px(80), &paint);
    try eq(@as(usize, 2), paint.layers);
    try eq(@as(usize, 4), paint.prepared);
    try eq(@as(usize, 5), paint.glyphs.items.len);
    try eq(point(px(15.75), px(21.125)), paint.glyphs.items[0].origin);
    try eq(black, paint.glyphs.items[4].run.color);
    try eq(@as(usize, 2), paint.underlines.items.len);
    const first = paint.underlines.items[0];
    try eq(px(15.75), first.origin.x);
    try eq(px(24), first.width);
    try eq(blue, first.color);
    try expect(first.wavy);
    try eq(px(7.125 + 14 + 4 * 0.618), first.origin.y);
    try eq(white, paint.underlines.items[1].color);
    try eq(@as(usize, 1), paint.strikes.items.len);
    try eq(px(24), paint.strikes.items[0].width);
    try eq(px(17.125), paint.strikes.items[0].origin.y);
    try eq(@as(usize, 2), paint.backgrounds.items.len);
    try eq(g.size(px(24), px(20)), paint.backgrounds.items[0].bounds.size);
    try eq(px(39.75), paint.backgrounds.items[1].bounds.origin.x);
    try eq(px(8), paint.backgrounds.items[1].bounds.size.width);
    var custom: Paint = .{};
    defer custom.deinit();
    var handler: Handler = .{};
    defer handler.ranges.deinit(a);
    try line.paintWithUnderlineHandler(origin, px(20), .center, px(80), &custom, &handler);
    try t.expectEqualSlices(Paint.Mark, paint.underlines.items, custom.underlines.items);
    try t.expectEqualSlices(api.DecorationRange, &.{ .{ .start = 0, .end = 3 }, .{ .start = 3, .end = 4 } }, handler.ranges.items);
    custom.fail_glyph = true;
    try t.expectError(error.FailedGlyph, line.paint(origin, px(20), .left, null, &custom));
    try expect(!custom.active);
}

test "zero advance source extends all marks half an em, absent backgrounds skip layers" {
    var line = try make("a", &.{.{ 0, 0 }}, 0, &.{.{ .len = 1, .color = black, .underline = .{}, .strikethrough = .{}, .background_color = blue }});
    defer line.deinit();
    var paint: Paint = .{};
    defer paint.deinit();
    try api.paintLayoutBackground(line.layout, .{}, px(20), .right, null, &.{}, &paint);
    try eq(@as(usize, 0), paint.layers);
    try line.paint(.{}, px(20), .right, null, &paint);
    try line.paintBackground(.{}, px(20), .right, null, &paint);
    try eq(px(-8), paint.underlines.items[0].origin.x);
    try eq(px(8), paint.underlines.items[0].width);
    try eq(px(-8), paint.strikes.items[0].origin.x);
    try eq(px(8), paint.strikes.items[0].width);
    try eq(px(-8), paint.backgrounds.items[0].bounds.origin.x);
    try eq(px(8), paint.backgrounds.items[0].bounds.size.width);
}

test "visual glyph order seeks source styles backwards, separates source gaps and rebases split pieces" {
    const styles = [_]Decoration{
        .{ .len = 1, .color = blue, .underline = .{}, .background_color = white },
        .{ .len = 1, .color = white, .background_color = black },
        .{ .len = 1, .color = blue, .underline = .{}, .background_color = white },
    };
    var line = try make("abc", &.{ .{ 2, 0 }, .{ 0, 6 }, .{ 1, 14 } }, 24, &styles);
    defer line.deinit();
    var paint: Paint = .{};
    defer paint.deinit();
    var handler: Handler = .{};
    defer handler.ranges.deinit(a);
    try line.paintWithUnderlineHandler(.{}, px(20), .left, null, &paint, &handler);
    try line.paintBackground(.{}, px(20), .left, null, &paint);
    try t.expectEqualSlices(api.DecorationRange, &.{ .{ .start = 2, .end = 3 }, .{ .start = 0, .end = 1 } }, handler.ranges.items);
    try eq(px(6), paint.underlines.items[0].width);
    try eq(px(8), paint.underlines.items[1].width);
    try eq(px(14), paint.backgrounds.items[0].bounds.size.width);
    try eq(white, paint.glyphs.items[2].run.color);
    var cursor = try line.cursor();
    defer cursor.deinit();
    var one = try cursor.takeUntil(1);
    defer one.deinit();
    var two = try cursor.takeUntil(2);
    defer two.deinit();
    var three = try cursor.takeUntil(3);
    defer three.deinit();
    try eq(px(8), one.width());
    try eq(px(10), two.width());
    try eq(px(6), three.width());
    try eq(f.GlyphId.init(1), three.layout.runs.items[0].glyphs.items()[0].id);
    try eq(px(24), cursor.xOffset());
}

test "wrapped row alignment, fractional baseline origins and emoji callbacks" {
    var noop: api.NoopTextSystem = .{};
    var system = try api.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const text = "ab🌍c";
    const lines = try window.shapeText(text, px(10), &.{.{ .len = text.len, .color = blue, .background_color = black, .underline = .{} }}, px(12), null);
    defer api.WrappedLine.deinitMany(a, lines);
    const line = &lines[0];
    try eq(@as(usize, 3), line.layout.rowCount());
    var paint: Paint = .{};
    defer paint.deinit();
    const origin = point(px(5.5), px(1.25));
    const bounds = Bounds{ .size = g.size(px(30), px(80)) };
    try line.paintBackground(origin, px(14.5), .right, bounds, &paint);
    try line.paint(origin, px(14.5), .right, bounds, &paint);
    try eq(@as(usize, 3), paint.backgrounds.items.len);
    try eq(@as(usize, 3), paint.underlines.items.len);
    try eq(@as(usize, 4), paint.glyphs.items.len);
    try eq(point(px(23.5), px(1.25)), paint.backgrounds.items[0].bounds.origin);
    try eq(point(px(29.5), px(30.25)), paint.backgrounds.items[2].bounds.origin);
    try eq(px(6), paint.underlines.items[2].width);
    try expect(paint.glyphs.items[2].emoji);
    try eq(px(26.75), paint.glyphs.items[2].origin.y);
    try eq(px(11.5), line.placement(origin, px(14.5), .right, null).row(2).origin.x);
}

test "cursor preserves metadata, empty runs, repeated boundaries, and UTF-8 partitioning" {
    const text = "aé🌏z";
    var layout: l.LineLayout = .{ .font_size = px(20), .ascent = px(14), .descent = px(6), .width = px(31), .len = text.len };
    defer layout.deinit(a);
    try layout.runs.append(a, .{ .font_id = .init(1), .glyphs = .{} });
    try layout.runs.items[0].glyphs.push(a, .{ .index = 0, .position = point(px(0), px(2)) });
    try layout.runs.items[0].glyphs.push(a, .{ .index = 1, .position = point(px(6), px(-1)) });
    try layout.runs.append(a, .{ .font_id = .init(9) });
    try layout.runs.items[1].glyphs.push(a, .{ .index = 3, .position = point(px(13), px(1)), .is_emoji = true, .id = .init(55) });
    try layout.runs.items[1].glyphs.push(a, .{ .index = 7, .position = point(px(25), px(0)) });
    var line = try api.ShapedLine.init(a, text, &layout, &.{ .{ .len = 0, .color = black }, .{ .len = 7, .color = white }, .{ .len = 1, .color = blue } });
    defer line.deinit();
    var cursor = try line.cursor();
    defer cursor.deinit();
    var empty = try cursor.takeUntil(0);
    defer empty.deinit();
    try eq(@as(usize, 1), empty.decoration_runs.len);
    try eq(@as(u32, 0), empty.decoration_runs[0].len);
    var first = try cursor.takeUntil(1);
    defer first.deinit();
    try eq(px(6), first.width());
    try t.expectError(error.InvalidBoundary, cursor.takeUntil(0));
    try t.expectError(error.InvalidBoundary, cursor.takeUntil(2));
    try t.expectError(error.InvalidBoundary, line.splitAt(5));
    try t.expectError(error.InvalidBoundary, cursor.takeUntil(9));
    var middle = try cursor.takeUntil(7);
    defer middle.deinit();
    try eq(@as(usize, 2), middle.layout.runs.items.len);
    try eq(@as(u32, 6), middle.decoration_runs[0].len);
    try eq(px(19), middle.width());
    const emoji = middle.layout.runs.items[1].glyphs.items()[0];
    try eq(point(px(7), px(1)), emoji.position);
    try eq(@as(usize, 2), emoji.index);
    try expect(emoji.is_emoji);
    try eq(f.GlyphId.init(55), emoji.id);
    try eq(f.FontId.init(9), middle.layout.runs.items[1].font_id);
    var repeated = try cursor.takeUntil(7);
    defer repeated.deinit();
    try eq(px(0), repeated.width());
    var last = try cursor.takeUntil(text.len);
    defer last.deinit();
    try eq(px(6), last.width());
    try eq(px(31), cursor.xOffset());
    try eq(px(14), last.layout.ascent);
    try eq(px(6), last.layout.descent);
    var adjusted = try line.withLen(1);
    defer adjusted.deinit();
    try eq(@as(usize, 1), adjusted.len());
    try eq(@as(usize, 8), line.len());
    try t.expectError(error.AdjustedLength, adjusted.cursor());
    var split = try line.splitAt(3);
    defer for (&split) |*part| part.deinit();
    try eq(@as(u32, 3), split[0].decoration_runs[1].len);
    try eq(@as(u32, 4), split[1].decoration_runs[0].len);
    try eq(px(13), split[0].width());
    try eq(px(18), split[1].width());
    try t.expectEqualStrings("🌏z", split[1].text);
    try eq(px(0), split[1].layout.runs.items[0].glyphs.items()[0].position.x);
}

test "paint uses anchored glyph positions on long lines and negative origins" {
    const count = 8192;
    var noop: api.NoopTextSystem = .{};
    var system = try api.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const bytes = try a.alloc(u8, count);
    defer a.free(bytes);
    @memset(bytes, 'a');
    var line = try window.shapeLine(bytes, px(11.7), &.{ .{ .len = count - 1 }, .{ .len = 1, .underline = .{} } }, null);
    defer line.deinit();
    var paint: Paint = .{};
    defer paint.deinit();
    const origin = point(px(-53000.375), px(0));
    try line.paint(origin, px(16), .left, null, &paint);
    try eq(@as(usize, count), paint.glyphs.items.len);
    const expected = px(origin.x.value + line.layout.xForIndex(count - 1).value);
    try eq(expected, paint.glyphs.items[count - 1].origin.x);
    try eq(expected, paint.underlines.items[0].origin.x);
    try eq(@as(usize, 2), paint.prepared);
}

fn markAt(marks: []const Paint.Mark, x: f32) !?Hsla {
    var color: ?Hsla = null;
    for (marks) |mark| {
        if (mark.origin.x.value <= x and x < mark.origin.x.value + mark.width.value) {
            try expect(color == null);
            color = mark.color;
        }
    }
    return color;
}

test "seeded visual permutations keep every painted cell attached to its source decoration" {
    var prng = std.Random.DefaultPrng.init(0x721159c);
    const rng = prng.random();
    const palette = [_]Hsla{ white, black, blue };
    const text = "abcdefghijklmno";
    var styles: [text.len]Decoration = undefined;
    var glyphs: [text.len]Descr = undefined;
    for (0..100) |_| {
        for (&styles, &glyphs, 0..) |*style, *glyph, i| {
            style.* = .{
                .len = 1,
                .color = palette[rng.uintLessThan(usize, palette.len)],
                .background_color = if (rng.boolean()) white else null,
                .underline = if (rng.boolean()) .{ .color = if (rng.boolean()) black else null } else null,
                .strikethrough = if (rng.boolean()) .{ .color = if (rng.boolean()) blue else null } else null,
            };
            glyph.* = .{ i, @floatFromInt(i * 8) };
            const swap = rng.uintLessThan(usize, i + 1);
            std.mem.swap(usize, &glyph[0], &glyphs[swap][0]);
        }
        var line = try make(text, &glyphs, text.len * 8, &styles);
        defer line.deinit();
        var scene: Paint = .{};
        defer scene.deinit();
        try line.paint(.{}, px(16), .left, null, &scene);
        try line.paintBackground(.{}, px(16), .left, null, &scene);
        try eq(text.len, scene.glyphs.items.len);
        for (glyphs, scene.glyphs.items) |glyph, drawn| {
            const style = styles[glyph[0]];
            try eq(style.color, drawn.run.color);
            const x = glyph[1] + 4;
            const underline: ?Hsla = if (style.underline) |u| u.color orelse style.color else null;
            const strike: ?Hsla = if (style.strikethrough) |s| s.color orelse style.color else null;
            try eq(underline, try markAt(scene.underlines.items, x));
            try eq(strike, try markAt(scene.strikes.items, x));
            var background: ?Hsla = null;
            for (scene.backgrounds.items) |fill| {
                const start = fill.bounds.origin.x.value;
                if (start <= x and x < start + fill.bounds.size.width.value) {
                    try expect(background == null);
                    background = fill.color;
                }
            }
            try eq(style.background_color, background);
        }
    }
}

test "seeded cursor partitions agree with successive logical splits for ordered and reordered runs" {
    var prng = std.Random.DefaultPrng.init(0x227c122);
    const rng = prng.random();
    const text = "aé🌎zbbδ";
    const boundaries = [_]usize{ 0, 1, 3, 7, 8, 9, 10, 12 };
    const styles = [_]Decoration{ .{ .len = 7, .color = black }, .{ .len = 1, .color = white }, .{ .len = 4, .color = blue } };
    for (0..40) |seed| {
        var glyphs: [boundaries.len - 1]Descr = undefined;
        var advance: f32 = 0;
        for (&glyphs, 0..) |*glyph, i| {
            glyph.* = .{ boundaries[i], advance };
            advance += @floatFromInt(1 + rng.uintLessThan(u8, 15));
            if (seed % 2 == 1) std.mem.swap(usize, &glyph[0], &glyphs[rng.uintLessThan(usize, i + 1)][0]);
        }
        var line = try make(text, &glyphs, advance, &styles);
        defer line.deinit();
        var cursor = try line.cursor();
        defer cursor.deinit();
        var rest = try line.clone();
        defer rest.deinit();
        var previous: usize = 0;
        for (boundaries) |boundary| {
            if (boundary != text.len and rng.boolean()) continue;
            var piece = try cursor.takeUntil(boundary);
            defer piece.deinit();
            var parts = try rest.splitAt(boundary - previous);
            rest.deinit();
            rest = parts[1];
            defer parts[0].deinit();
            const expected = &parts[0];
            try t.expectEqualStrings(expected.text, piece.text);
            try eq(expected.width(), piece.width());
            try t.expectEqualSlices(Decoration, expected.decoration_runs, piece.decoration_runs);
            try eq(expected.layout.runs.items.len, piece.layout.runs.items.len);
            for (expected.layout.runs.items, piece.layout.runs.items) |*left, *right|
                try t.expectEqualSlices(l.ShapedGlyph, left.glyphs.items(), right.glyphs.items());
            previous = boundary;
        }
        try eq(px(advance), cursor.xOffset());
    }
}
