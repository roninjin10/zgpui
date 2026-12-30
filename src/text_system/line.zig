//! Retained, decorated lines, logical splitting, and forward-only chunking.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const paint_api = @import("paint.zig");
const Pixels = g.Pixels;
const px = g.px;
const Point = g.Point(Pixels);
const Bounds = g.Bounds(Pixels);

/// Parallel, paint-order slices of precomputed raster cache data.
pub const GlyphRasterData = struct {
    bounds: []g.Bounds(g.DevicePixels) = &.{},
    params: []f.RenderGlyphParams = &.{},

    pub fn init(a: Allocator, count: usize) !GlyphRasterData {
        const bounds = try a.alloc(g.Bounds(g.DevicePixels), count);
        errdefer a.free(bounds);
        return .{ .bounds = bounds, .params = try a.alloc(f.RenderGlyphParams, count) };
    }

    pub fn clone(self: GlyphRasterData, a: Allocator) !GlyphRasterData {
        const result = try GlyphRasterData.init(a, self.bounds.len);
        @memcpy(result.bounds, self.bounds);
        @memcpy(result.params, self.params);
        return result;
    }

    pub fn deinit(self: *GlyphRasterData, a: Allocator) void {
        a.free(self.bounds);
        a.free(self.params);
        self.* = .{};
    }
};

pub const DecorationRun = struct {
    len: u32,
    color: f.Hsla,
    background_color: ?f.Hsla = null,
    underline: ?f.UnderlineStyle = null,
    strikethrough: ?f.StrikethroughStyle = null,

    pub fn fromRun(run: f.TextRun) !DecorationRun {
        return .{
            .len = std.math.cast(u32, run.len) orelse return error.RunTooLong,
            .color = run.color,
            .background_color = run.background_color,
            .underline = run.underline,
            .strikethrough = run.strikethrough,
        };
    }

    pub fn sameStyle(self: DecorationRun, other: DecorationRun, include_background: bool) bool {
        return self.color.eql(other.color) and
            (!include_background or optionalEql(self.background_color, other.background_color)) and
            optionalEql(self.underline, other.underline) and optionalEql(self.strikethrough, other.strikethrough);
    }

    fn optionalEql(x: anytype, y: @TypeOf(x)) bool {
        return if (x) |v| y != null and v.eql(y.?) else y == null;
    }

    pub fn append(runs: *std.ArrayList(DecorationRun), a: Allocator, next: DecorationRun) !bool {
        if (runs.items.len > 0) {
            const prev = &runs.items[runs.items.len - 1];
            if (prev.sameStyle(next, true)) {
                prev.len = std.math.add(u32, prev.len, next.len) catch return error.RunTooLong;
                return false;
            }
        }
        try runs.append(a, next);
        return true;
    }

    fn withLen(self: DecorationRun, length: usize) DecorationRun {
        var result = self;
        result.len = @intCast(length);
        return result;
    }
};

fn isBoundary(text: []const u8, index: usize) bool {
    return index == text.len or (index < text.len and text[index] & 0xc0 != 0x80);
}

pub const ShapedLine = struct {
    layout: *const l.LineLayout,
    text: []const u8,
    decoration_runs: []const DecorationRun,
    owner: *l.LineRef,

    /// Adopt a retained reference and an owned slice from the same allocator.
    pub fn fromRef(ref: *l.LineRef, decorations: []const DecorationRun) ShapedLine {
        return .{ .layout = &ref.layout, .text = ref.text, .decoration_runs = decorations, .owner = ref };
    }

    /// Copy a standalone layout. The text and decorations may be transient.
    pub fn init(a: Allocator, text: []const u8, layout: *const l.LineLayout, decorations: []const DecorationRun) !ShapedLine {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        var copy = try layout.clone(a);
        defer copy.deinit(a);
        return fromLayout(a, text, &copy, decorations);
    }

    // Move a freshly built layout and copy its text and decoration slice.
    fn fromLayout(a: Allocator, text: []const u8, layout: *l.LineLayout, decorations: []const DecorationRun) !ShapedLine {
        const ref = try a.create(l.LineRef);
        errdefer a.destroy(ref);
        const bytes = try a.dupe(u8, text);
        errdefer a.free(bytes);
        const styles = try a.dupe(DecorationRun, decorations);
        ref.* = .{ .allocator = a, .text = bytes, .runs = &.{}, .layout = layout.* };
        layout.* = .{};
        return fromRef(ref, styles);
    }

    pub fn deinit(self: *ShapedLine) void {
        self.owner.allocator.free(self.decoration_runs);
        self.owner.release();
        self.* = undefined;
    }

    pub fn clone(self: *const ShapedLine) !ShapedLine {
        const styles = try self.owner.allocator.dupe(DecorationRun, self.decoration_runs);
        return fromRef(self.owner.retain(), styles);
    }

    pub fn len(self: *const ShapedLine) usize {
        return self.layout.len;
    }
    pub fn width(self: *const ShapedLine) Pixels {
        return self.layout.width;
    }

    /// Return an independent line with a different logical byte length, for
    /// example when painting visible substitutions for invisible characters.
    pub fn withLen(self: *const ShapedLine, length: usize) !ShapedLine {
        const result = try ShapedLine.init(self.owner.allocator, self.text, self.layout, self.decoration_runs);
        result.owner.layout.len = length;
        return result;
    }

    pub fn cursor(self: *const ShapedLine) !ShapedLineCursor {
        if (self.len() != self.text.len) return error.AdjustedLength;
        return .{ .line = self, .unordered_remainder = if (self.layout.isByteOrdered()) null else try self.clone() };
    }

    /// Split without reshaping, retaining visual order and partitioning any
    /// decoration spanning the logical UTF-8 boundary.
    pub fn splitAt(self: *const ShapedLine, index: usize) ![2]ShapedLine {
        if (!isBoundary(self.text, index)) return error.InvalidBoundary;
        const a = self.owner.allocator;
        var parts = try self.layout.splitAt(a, index);
        defer for (&parts) |*part| part.deinit(a);
        var decorations: [2]std.ArrayList(DecorationRun) = .{ .empty, .empty };
        defer for (&decorations) |*styles| styles.deinit(a);
        var offset: usize = 0;
        for (self.decoration_runs) |run| {
            const end = offset + run.len;
            if (end <= index) {
                try decorations[0].append(a, run);
            } else if (offset >= index) {
                try decorations[1].append(a, run);
            } else {
                try decorations[0].append(a, run.withLen(index - offset));
                try decorations[1].append(a, run.withLen(end - index));
            }
            offset = end;
        }
        var left = try fromLayout(a, self.text[0..index], &parts[0], decorations[0].items);
        errdefer left.deinit();
        const right = try fromLayout(a, self.text[index..], &parts[1], decorations[1].items);
        return .{ left, right };
    }

    pub fn paint(self: *const ShapedLine, origin: Point, height: Pixels, alignment: f.TextAlign, width_limit: ?Pixels, window: anytype) !void {
        return paint_api.paintLayout(self.layout, origin, height, alignment, width_limit, self.decoration_runs, window);
    }

    pub fn paintWithUnderlineHandler(self: *const ShapedLine, origin: Point, height: Pixels, alignment: f.TextAlign, width_limit: ?Pixels, window: anytype, handler: anytype) !void {
        return paint_api.paintLine(paint_api.placement(self.layout, origin, height, alignment, width_limit), self.decoration_runs, window, handler);
    }

    pub fn paintBackground(self: *const ShapedLine, origin: Point, height: Pixels, alignment: f.TextAlign, width_limit: ?Pixels, window: anytype) !void {
        return paint_api.paintLayoutBackground(self.layout, origin, height, alignment, width_limit, self.decoration_runs, window);
    }
};

/// Borrows a shaped line. In source order, only the bytes and glyphs in
/// each requested chunk are visited. Visual-order runs use logical splitAt.
pub const ShapedLineCursor = struct {
    line: *const ShapedLine,
    unordered_remainder: ?ShapedLine,
    byte_index: usize = 0,
    run_index: usize = 0,
    glyph_index: usize = 0,
    decoration_index: usize = 0,
    decoration_offset: usize = 0,
    x_offset: Pixels = .{},

    pub fn deinit(self: *ShapedLineCursor) void {
        if (self.unordered_remainder) |*rem| rem.deinit();
        self.* = undefined;
    }

    pub fn xOffset(self: *const ShapedLineCursor) Pixels {
        return self.x_offset;
    }

    /// Take the bytes from the last boundary to index. Invalid input and
    /// allocation failures leave the cursor at its original position.
    pub fn takeUntil(self: *ShapedLineCursor, index: usize) !ShapedLine {
        if (index < self.byte_index or !isBoundary(self.line.text, index)) return error.InvalidBoundary;
        if (self.unordered_remainder) |*rem| {
            const parts = try rem.splitAt(index - self.byte_index);
            rem.deinit();
            rem.* = parts[1];
            self.byte_index = index;
            self.x_offset = self.line.layout.xForIndex(index);
            return parts[0];
        }
        const before = self.*;
        errdefer self.* = before;
        const a = self.line.owner.allocator;
        const original = self.line.layout;
        var layout: l.LineLayout = .{ .font_size = original.font_size, .ascent = original.ascent, .descent = original.descent, .len = index - self.byte_index };
        defer layout.deinit(a);
        var next_x = original.width;
        while (self.run_index < original.runs.items.len) {
            const run = &original.runs.items[self.run_index];
            const glyphs = run.glyphs.items();
            const start = self.glyph_index;
            while (self.glyph_index < glyphs.len and glyphs[self.glyph_index].index < index) self.glyph_index += 1;
            if (start < self.glyph_index) {
                try layout.runs.append(a, .{ .font_id = run.font_id });
                const out = &layout.runs.items[layout.runs.items.len - 1].glyphs;
                out.* = try .withCapacity(a, self.glyph_index - start);
                for (glyphs[start..self.glyph_index]) |glyph| {
                    var local = glyph;
                    local.position.x.value -= self.x_offset.value;
                    local.index -= self.byte_index;
                    try out.push(a, local);
                }
            }
            if (self.glyph_index < glyphs.len) {
                next_x = glyphs[self.glyph_index].position.x;
                break;
            }
            self.run_index += 1;
            self.glyph_index = 0;
        }
        layout.width = px(next_x.value - self.x_offset.value);
        var decorations: std.ArrayList(DecorationRun) = .empty;
        defer decorations.deinit(a);
        while (self.decoration_index < self.line.decoration_runs.len) {
            const run = self.line.decoration_runs[self.decoration_index];
            if (self.decoration_offset >= index and !(run.len == 0 and self.decoration_offset == index)) break;
            const end = self.decoration_offset + run.len;
            const start = @max(self.decoration_offset, self.byte_index);
            const length = @min(end, index) - start;
            if (length > 0 or run.len == 0) try decorations.append(a, run.withLen(length));
            if (end > index) break;
            self.decoration_index += 1;
            self.decoration_offset = end;
        }
        const piece = try ShapedLine.fromLayout(a, self.line.text[self.byte_index..index], &layout, decorations.items);
        self.byte_index = index;
        self.x_offset = next_x;
        return piece;
    }
};

pub const WrappedLine = struct {
    layout: *const l.WrappedLineLayout,
    text: []const u8,
    decoration_runs: []const DecorationRun,
    owner: *l.WrappedRef,
    shared_style: ?*SharedStyle = null,

    /// A single immutable decoration can outlive its window, just like
    /// the layout. The slice remains valid when the line is moved.
    pub const SharedStyle = struct {
        refs: std.atomic.Value(usize) = .init(1),
        runs: [1]DecorationRun,

        pub fn retain(self: *SharedStyle) *SharedStyle {
            _ = self.refs.fetchAdd(1, .monotonic);
            return self;
        }

        pub fn release(self: *SharedStyle, a: Allocator) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) a.destroy(self);
        }
    };

    pub fn fromSharedStyle(ref: *l.WrappedRef, style: *SharedStyle) WrappedLine {
        return fromRetainedStyle(ref, style.retain());
    }

    /// Transfer one owned reference to both the layout and its decoration.
    pub fn fromRetainedStyle(ref: *l.WrappedRef, style: *SharedStyle) WrappedLine {
        var line = fromRef(ref, &style.runs);
        line.shared_style = style;
        return line;
    }

    pub fn fromRef(ref: *l.WrappedRef, decorations: []const DecorationRun) WrappedLine {
        return .{ .layout = &ref.layout, .owner = ref, .text = ref.line.text, .decoration_runs = decorations };
    }

    pub fn deinit(self: *WrappedLine) void {
        const a = self.owner.line.allocator;
        if (self.shared_style) |style| style.release(a) else a.free(self.decoration_runs);
        self.owner.release();
        self.* = undefined;
    }

    pub fn deinitMany(allocator: Allocator, lines: []WrappedLine) void {
        for (lines) |*line| line.deinit();
        allocator.free(lines);
    }

    pub fn len(self: *const WrappedLine) usize {
        return self.layout.len();
    }

    pub fn placement(self: *const WrappedLine, origin: Point, height: Pixels, alignment: f.TextAlign, bounds: ?Bounds) l.PlacedLine {
        const width = if (bounds) |b| b.size.width else self.layout.wrap_width orelse self.layout.unwrapped_layout.width;
        return self.layout.placed(height, alignment, width).at(origin);
    }

    pub fn paint(self: *const WrappedLine, origin: Point, height: Pixels, alignment: f.TextAlign, bounds: ?Bounds, window: anytype) !void {
        return self.paintWithUnderlineHandler(origin, height, alignment, bounds, window, null);
    }

    pub fn paintWithUnderlineHandler(self: *const WrappedLine, origin: Point, height: Pixels, alignment: f.TextAlign, bounds: ?Bounds, window: anytype, handler: anytype) !void {
        return paint_api.paintLine(self.placement(origin, height, alignment, bounds), self.decoration_runs, window, handler);
    }

    pub fn paintBackground(self: *const WrappedLine, origin: Point, height: Pixels, alignment: f.TextAlign, bounds: ?Bounds, window: anytype) !void {
        return paint_api.paintLineBackground(self.placement(origin, height, alignment, bounds), self.decoration_runs, window);
    }
};
