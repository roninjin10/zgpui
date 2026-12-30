//! Zig rewrite under Apache-2.0 of crates/gpui/src/text_system/line.rs at
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Paint hooks mirror window glyph batching. The window supplies
//! beginTextLayer() !void, endTextLayer() void, glyphPaintState() State,
//! prepareGlyphRun(*State, FontId, Pixels, Hsla) !Run,
//! paintGlyphWithState(*const Run, Point, GlyphId) !void,
//! paintEmojiWithState(*const State, Point, FontId, GlyphId, Pixels) !void,
//! paintUnderline(Point, Pixels, UnderlineStyle) !void,
//! paintStrikethrough(Point, Pixels, StrikethroughStyle) !void and
//! paintTextBackground(Bounds, Hsla) !void. The window retains responsibility
//! for clipping, device scale, subpixel positioning and atlas lookup.
//! A window exposing spritePainter() supplies its prepared-run and glyph
//! hooks through that painter for the duration of each span.
const std = @import("std");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const DecorationRun = @import("line.zig").DecorationRun;
const Pixels = g.Pixels;
const Point = g.Point(Pixels);
const px = g.px;
const point = g.point;

pub const DecorationRange = struct {
    start: usize = 0,
    end: usize = 0,

    pub fn contains(self: DecorationRange, index: usize) bool {
        return index >= self.start and index < self.end;
    }

    // The first glyph has already been resolved. In a monotone fragment,
    // if the last glyph belongs to this style, every glyph between does too.
    // Mixed-direction runs can leave and re-enter the same source range.
    fn spanLen(self: DecorationRange, glyphs: []const l.ShapedGlyph, order: l.GlyphIndexOrder) usize {
        if (order != .unordered and self.contains(glyphs[glyphs.len - 1].index)) return glyphs.len;
        var count: usize = 1;
        while (count < glyphs.len and self.contains(glyphs[count].index)) count += 1;
        return count;
    }
};

const DecorationCursor = struct {
    ix: usize = 0,
    start: usize = 0,

    // Visual runs can visit logical source indices in either direction.
    fn seek(self: *DecorationCursor, runs: []const DecorationRun, index: usize, active: *DecorationRange) ?*const DecorationRun {
        while (index < self.start) {
            self.ix -= 1;
            self.start -= runs[self.ix].len;
        }
        while (self.ix < runs.len) {
            const run = &runs[self.ix];
            const end = self.start + run.len;
            if (index < end) {
                active.* = .{ .start = self.start, .end = end };
                return run;
            }
            self.start = end;
            self.ix += 1;
        }
        active.* = .{ .start = self.start, .end = std.math.maxInt(usize) };
        return null;
    }
};

pub fn placement(layout: *const l.LineLayout, origin: Point, height: Pixels, alignment: f.TextAlign, width: ?Pixels) l.PlacedLine {
    return l.PlacedLine.init(layout, &.{}, height, alignment, width orelse layout.width).at(origin);
}

/// Paint a bare, unwrapped layout and separately tracked decoration runs.
pub fn paintLayout(layout: *const l.LineLayout, origin: Point, height: Pixels, alignment: f.TextAlign, width: ?Pixels, runs: []const DecorationRun, window: anytype) !void {
    return paintLine(placement(layout, origin, height, alignment, width), runs, window, null);
}

pub fn paintLayoutBackground(layout: *const l.LineLayout, origin: Point, height: Pixels, alignment: f.TextAlign, width: ?Pixels, runs: []const DecorationRun, window: anytype) !void {
    return paintLineBackground(placement(layout, origin, height, alignment, width), runs, window);
}

// A zero-advance cluster still gets a visible mark, extending half an em left.
fn decorationStart(start: Pixels, end: Pixels, size: Pixels) Pixels {
    return if (start.value == end.value) px(start.value - size.value / 2) else start;
}

const Underline = struct {
    x: Pixels,
    style: f.UnderlineStyle,
    range: DecorationRange,

    fn finish(self: Underline, end: Pixels, y: Pixels, size: Pixels, window: anytype, handler: anytype) !void {
        const x = decorationStart(self.x, end, size);
        const width = px(end.value - x.value);
        if (@TypeOf(handler) == @TypeOf(null)) {
            try window.paintUnderline(point(x, y), width, self.style);
        } else if (@typeInfo(@TypeOf(handler)) == .@"fn") {
            try handler(self.range, point(x, y), width, self.style, window);
        } else try handler.paintUnderline(self.range, point(x, y), width, self.style, window);
    }
};

const Strike = struct {
    x: Pixels,
    style: f.StrikethroughStyle,

    fn finish(self: Strike, end: Pixels, y: Pixels, size: Pixels, window: anytype) !void {
        const x = decorationStart(self.x, end, size);
        try window.paintStrikethrough(point(x, y), px(end.value - x.value), self.style);
    }
};

// Synchronize clip and opacity once per span. Decoration callbacks can
// change either at boundaries, so each span reacquires its own painter.
noinline fn paintSpan(placed: l.PlacedRow, baseline: Pixels, glyphs: []const l.ShapedGlyph, font_id: f.FontId, size: Pixels, color: f.Hsla, window: anytype, state: anytype) !void {
    const painter = if (comptime std.meta.hasMethod(@TypeOf(window), "spritePainter")) window.spritePainter() else window;
    const run = try painter.prepareGlyphRun(state, font_id, size, color);
    const y = placed.origin.y.value + baseline.value;
    if (comptime @TypeOf(painter) == *@import("../window_sprites.zig").SpritePainter) {
        return painter.paintGlyphSpan(&run, state, placed.origin.x, placed.start_x, y, glyphs);
    }
    for (glyphs) |*glyph| {
        // Anchor every position to the row to avoid drift on long lines.
        const origin = point(placed.glyphX(glyph), px(y + glyph.position.y.value));
        if (glyph.is_emoji)
            try painter.paintEmojiWithState(state, origin, font_id, glyph.id, size)
        else
            try painter.paintGlyphWithState(&run, origin, glyph.id);
    }
}

/// The custom underline handler receives the merged source range, origin,
/// width, resolved style and window. Use a function or an object exposing
/// paintUnderline with those arguments and an error-union void result.
pub fn paintLine(line: l.PlacedLine, runs: []const DecorationRun, window: anytype, handler: anytype) !void {
    try window.beginTextLayer();
    defer window.endTextLayer();
    const layout = line.line;
    const baseline = layout.baselineOffset(line.line_height);
    var state = window.glyphPaintState();

    // One uniformly styled row already describes a complete paint span.
    // Check the actual cluster indices: a partial decoration can leave an
    // unstyled suffix, and the logical length may have been adjusted.
    if (line.boundaries.len == 0 and runs.len == 1 and layout.runs.items.len == 1) {
        const style = &runs[0];
        const run = &layout.runs.items[0];
        const glyphs = run.glyphs.items();
        if (style.underline == null and style.strikethrough == null and glyphs.len != 0 and
            run.glyphs.order != .unordered and glyphs[0].index < style.len and glyphs[glyphs.len - 1].index < style.len)
        {
            const placed = @call(.always_inline, l.PlacedLine.row, .{ line, 0 });
            return paintSpan(placed, baseline, glyphs, run.font_id, layout.font_size, style.color, window, &state);
        }
    }
    return paintStyledRows(line, runs, baseline, window, &state, handler);
}

noinline fn paintStyledRows(line: l.PlacedLine, runs: []const DecorationRun, baseline: Pixels, window: anytype, state: anytype, handler: anytype) !void {
    const layout = line.line;
    const size = layout.font_size;
    const underline_offset = f.underlineYOffset(line.line_height, layout.ascent, layout.descent);
    var cursor: DecorationCursor = .{};
    var rows = line.rows();
    while (rows.next()) |placed| {
        const y = placed.origin.y.value;
        const underline_y = px(y + underline_offset.value);
        const strike_y = px(y + (layout.ascent.value * 0.5 + baseline.value) * 0.5);
        var active: DecorationRange = .{};
        var color = f.Hsla.black();
        var underline: ?Underline = null;
        var strike: ?Strike = null;
        var fragments = placed.row.runs();
        while (fragments.next()) |fragment| {
            var glyphs = fragment.glyphs;
            while (glyphs.len > 0) {
                const first = &glyphs[0];
                if (!active.contains(first.index)) {
                    const x = placed.glyphX(first);
                    const style = cursor.seek(runs, first.index, &active);
                    color = if (style) |s| s.color else f.Hsla.black();
                    var next_underline = if (style) |s| s.underline else null;
                    var next_strike = if (style) |s| s.strikethrough else null;
                    if (next_underline) |*u| u.color = u.color orelse color;
                    if (next_strike) |*s| s.color = s.color orelse color;
                    if (underline) |*u| {
                        if (next_underline == null or !u.style.eql(next_underline.?) or active.start > u.range.end or active.end < u.range.start) {
                            try u.finish(x, underline_y, size, window, handler);
                            underline = null;
                        } else {
                            u.range.start = @min(u.range.start, active.start);
                            u.range.end = @max(u.range.end, active.end);
                        }
                    }
                    if (underline == null) {
                        if (next_underline) |u| underline = .{ .x = x, .style = u, .range = active };
                    }
                    if (strike) |s| {
                        if (next_strike == null or !s.style.eql(next_strike.?)) {
                            try s.finish(x, strike_y, size, window);
                            strike = null;
                        }
                    }
                    if (strike == null) {
                        if (next_strike) |s| strike = .{ .x = x, .style = s };
                    }
                }
                const count = active.spanLen(glyphs, fragment.order);
                try paintSpan(placed, baseline, glyphs[0..count], fragment.font_id, size, color, window, state);
                glyphs = glyphs[count..];
            }
        }
        if (underline) |u| try u.finish(placed.endX(), underline_y, size, window, handler);
        if (strike) |s| try s.finish(placed.endX(), strike_y, size, window);
    }
}

const Background = struct {
    x: Pixels,
    color: f.Hsla,

    fn finish(self: Background, end: Pixels, y: Pixels, line: l.PlacedLine, window: anytype) !void {
        const x = decorationStart(self.x, end, line.line.font_size);
        try window.paintTextBackground(g.Bounds(Pixels){ .origin = point(x, y), .size = g.size(px(end.value - x.value), line.line_height) }, self.color);
    }
};

pub fn paintLineBackground(line: l.PlacedLine, runs: []const DecorationRun, window: anytype) !void {
    for (runs) |run| {
        if (run.background_color != null) break;
    } else return;
    try window.beginTextLayer();
    defer window.endTextLayer();
    var cursor: DecorationCursor = .{};
    var rows = line.rows();
    while (rows.next()) |placed| {
        var active: DecorationRange = .{};
        var background: ?Background = null;
        var fragments = placed.row.runs();
        while (fragments.next()) |fragment| {
            var glyphs = fragment.glyphs;
            while (glyphs.len != 0) {
                const first = &glyphs[0];
                if (!active.contains(first.index)) {
                    const x = placed.glyphX(first);
                    const style = cursor.seek(runs, first.index, &active);
                    const color = if (style) |s| s.background_color else null;
                    if (background) |bg| {
                        if (color == null or !bg.color.eql(color.?)) {
                            try bg.finish(x, placed.origin.y, line, window);
                            background = null;
                        }
                    }
                    if (background == null) {
                        if (color) |c| background = .{ .x = x, .color = c };
                    }
                }
                glyphs = glyphs[active.spanLen(glyphs, fragment.order)..];
            }
        }
        if (background) |bg| try bg.finish(placed.endX(), placed.origin.y, line, window);
    }
}

test "single-span paint matches row traversal and rejects partially styled clusters" {
    const t = std.testing;
    const Recorder = struct {
        const Glyph = struct { at: Point, id: f.GlyphId, color: ?f.Hsla };
        active: bool = false,
        fail: bool = false,
        prepared: usize = 0,
        len: usize = 0,
        glyphs: [3]Glyph = undefined,

        pub fn beginTextLayer(self: *@This()) !void {
            try t.expect(!self.active);
            self.active = true;
        }
        pub fn endTextLayer(self: *@This()) void {
            self.active = false;
        }
        pub fn glyphPaintState(_: *@This()) usize {
            return 0;
        }
        pub fn prepareGlyphRun(self: *@This(), state: *usize, _: f.FontId, _: Pixels, color: f.Hsla) !f.Hsla {
            try t.expect(self.active);
            state.* += 1;
            self.prepared += 1;
            return color;
        }
        pub fn paintGlyphWithState(self: *@This(), run: *const f.Hsla, at: Point, id: f.GlyphId) !void {
            if (self.fail) return error.GlyphFailed;
            self.glyphs[self.len] = .{ .at = at, .id = id, .color = run.* };
            self.len += 1;
        }
        pub fn paintEmojiWithState(self: *@This(), state: *const usize, at: Point, _: f.FontId, id: f.GlyphId, _: Pixels) !void {
            try t.expect(state.* != 0);
            self.glyphs[self.len] = .{ .at = at, .id = id, .color = null };
            self.len += 1;
        }
        pub fn paintUnderline(_: *@This(), _: Point, _: Pixels, _: f.UnderlineStyle) !void {
            return error.UnexpectedUnderline;
        }
        pub fn paintStrikethrough(_: *@This(), _: Point, _: Pixels, _: f.StrikethroughStyle) !void {
            return error.UnexpectedStrikethrough;
        }
    };

    var layout = l.LineLayout{ .len = 1, .font_size = px(15), .ascent = px(11), .descent = px(4), .width = px(23.5) };
    defer layout.deinit(t.allocator);
    try layout.runs.append(t.allocator, .{ .font_id = .init(2) });
    const style = DecorationRun{ .len = 5, .color = .blue(), .background_color = .white() };
    const origin = point(px(-100.25), px(-13.125));
    for ([_][3]usize{ .{ 0, 1, 4 }, .{ 4, 1, 0 }, .{ 0, 0, 0 }, .{ 0, 4, 1 }, .{ 0, 4, 0 } }) |indices| {
        const glyphs = &layout.runs.items[0].glyphs;
        glyphs.deinit(t.allocator);
        glyphs.* = .{};
        for (indices, [_]f32{ -0.25, 6.0625, 11.875 }, 0..) |index, x, i| {
            try glyphs.push(t.allocator, .{ .index = index, .id = .init(@intCast(i)), .position = point(px(x), px(-1.5)), .is_emoji = i == 1 and index != 4 });
        }
        for ([_]f.TextAlign{ .left, .center, .right }) |alignment| {
            var actual = Recorder{};
            try paintLayout(&layout, origin, px(19.5), alignment, px(39), &.{style}, &actual);
            var reference = Recorder{};
            // A trailing empty run forces the general decoration traversal.
            try paintLayout(&layout, origin, px(19.5), alignment, px(39), &.{ style, .{ .len = 0, .color = .white() } }, &reference);
            try t.expectEqual(3, actual.len);
            try t.expectEqual(1, actual.prepared);
            try t.expectEqualDeep(reference, actual);
        }
        var fail = Recorder{ .fail = true };
        try t.expectError(error.GlyphFailed, paintLayout(&layout, origin, px(19.5), .left, null, &.{style}, &fail));
        try t.expect(!fail.active);
        var partial = Recorder{};
        try paintLayout(&layout, origin, px(19.5), .left, null, &.{.{ .len = 1, .color = .blue() }}, &partial);
        for (indices, partial.glyphs, 0..) |index, glyph, i| {
            if (i == 1 and index != 4) {
                try t.expect(glyph.color == null);
                continue;
            }
            try t.expectEqual(if (index == 0) f.Hsla.blue() else f.Hsla.black(), glyph.color.?);
        }
    }
}
