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

/// The custom underline handler receives the merged source range, origin,
/// width, resolved style and window. Use a function or an object exposing
/// paintUnderline with those arguments and an error-union void result.
pub fn paintLine(line: l.PlacedLine, runs: []const DecorationRun, window: anytype, handler: anytype) !void {
    try window.beginTextLayer();
    defer window.endTextLayer();
    const layout = line.line;
    const size = layout.font_size;
    const baseline = layout.baselineOffset(line.line_height);
    const underline_offset = f.underlineYOffset(line.line_height, layout.ascent, layout.descent);
    var cursor: DecorationCursor = .{};
    var state = window.glyphPaintState();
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
                // Window synchronizes the painter's clip and opacity on
                // access. No decoration callback can change them inside a
                // span. Reacquire after any callback at the next boundary.
                const painter = if (comptime std.meta.hasMethod(@TypeOf(window), "spritePainter")) window.spritePainter() else window;
                const run = try painter.prepareGlyphRun(&state, fragment.font_id, size, color);
                for (glyphs[0..count]) |*glyph| {
                    // Anchor to the row each time. Accumulating small advances
                    // can drift by pixels on long lines.
                    const origin = point(placed.glyphX(glyph), px(y + baseline.value + glyph.position.y.value));
                    if (glyph.is_emoji)
                        try painter.paintEmojiWithState(&state, origin, fragment.font_id, glyph.id, size)
                    else
                        try painter.paintGlyphWithState(&run, origin, glyph.id);
                }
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
