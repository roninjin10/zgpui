//! Borrowed views of shaped lines. Coordinate tests use half-open row and
//! glyph edges in the same coordinate system as the painted positions.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/text_system/line_layout.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("../geometry.zig");
const font = @import("../font.zig");
const layout = @import("../line_layout.zig");
const LineLayout = layout.LineLayout;
const ShapedGlyph = layout.ShapedGlyph;
const WrapBoundary = layout.WrapBoundary;
const Pixels = g.Pixels;
const px = g.px;
const point = g.point;
const Point = g.Point(Pixels);
const TextAlign = font.TextAlign;

pub const WrapAffinity = enum { upstream, downstream };
const HitMode = enum { index, closest };

/// An outside hit retains the byte offset of the nearest row edge.
pub const Hit = union(enum) {
    inside: usize,
    outside: usize,

    pub fn index(self: Hit) usize {
        return switch (self) {
            inline else => |ix| ix,
        };
    }
};

pub const RunFragment = struct {
    font_id: font.FontId,
    glyphs: []const ShapedGlyph,
    /// Slicing a monotone run preserves its direction. A slice of a mixed
    /// run conservatively keeps the unordered classification.
    order: layout.GlyphIndexOrder = .unordered,
    x_ordered: bool = false,
};

pub const RunIterator = struct {
    row: VisualRow,
    first: usize,
    limit: usize,

    fn fragment(self: RunIterator, i: usize) ?RunFragment {
        const run = &self.row.line.runs.items[i];
        const glyphs = run.glyphs.items();
        var start: usize = 0;
        var end = glyphs.len;
        if (self.row.start) |at| {
            if (at.run_ix == i) start = at.glyph_ix;
        }
        if (self.row.end) |at| {
            if (at.run_ix == i) end = at.glyph_ix;
        }
        if (start >= end) return null;
        return .{ .font_id = run.font_id, .glyphs = glyphs[start..end], .order = run.glyphs.order, .x_ordered = run.glyphs.x_ordered };
    }

    pub fn next(self: *RunIterator) ?RunFragment {
        while (self.first < self.limit) {
            const i = self.first;
            self.first += 1;
            if (self.fragment(i)) |f| return f;
        }
        return null;
    }

    pub fn nextBack(self: *RunIterator) ?RunFragment {
        while (self.first < self.limit) {
            self.limit -= 1;
            if (self.fragment(self.limit)) |f| return f;
        }
        return null;
    }
};

pub const VisualRow = struct {
    line: *const LineLayout,
    start: ?WrapBoundary = null,
    end: ?WrapBoundary = null,

    fn init(line: *const LineLayout, boundaries: []const WrapBoundary, i: usize) VisualRow {
        return .{
            .line = line,
            .start = if (i > 0) boundaries[i - 1] else null,
            .end = if (i < boundaries.len) boundaries[i] else null,
        };
    }

    /// Nonempty fragments, in paint order, with unwrapped positions.
    pub fn runs(self: VisualRow) RunIterator {
        return .{
            .row = self,
            .first = if (self.start) |at| at.run_ix else 0,
            .limit = if (self.end) |at| at.run_ix + 1 else self.line.runs.items.len,
        };
    }

    pub fn startX(self: VisualRow) Pixels {
        return if (self.start) |at| self.line.glyph(at).position.x else px(0);
    }

    pub fn endIndex(self: VisualRow) usize {
        return if (self.end) |at| self.line.glyph(at).index else self.line.len;
    }

    /// Actual advance, even for a row wider than the wrapping constraint.
    pub fn width(self: VisualRow) Pixels {
        const end = if (self.end) |at| self.line.glyph(at).position.x.value else self.line.width.value;
        return px(@max(0, @min(end, self.line.width.value) - self.startX().value));
    }
};

pub const PlacedRow = struct {
    row: VisualRow,
    origin: Point,
    start_x: Pixels,

    pub fn unwrapped(line: *const LineLayout, origin: Point) PlacedRow {
        return .{ .row = .{ .line = line }, .origin = origin, .start_x = px(0) };
    }

    pub fn glyphX(self: PlacedRow, glyph: *const ShapedGlyph) Pixels {
        return px(self.origin.x.value + (glyph.position.x.value - self.start_x.value));
    }

    pub fn endX(self: PlacedRow) Pixels {
        return px(self.origin.x.value + self.row.width().value);
    }

    // Guess a caret stop from the first advance. Check the proposed
    // partition in paint coordinates, including the strict edge used by
    // closestIndexForX. Rounding, zero advances and proportional fonts
    // can spoil the estimate but cannot change the answer.
    inline fn partitionX(self: PlacedRow, glyphs: []const ShapedGlyph, x: f32, comptime op: std.math.CompareOperator) usize {
        if (glyphs.len >= 16) {
            const first = self.glyphX(&glyphs[0]).value;
            const step = self.glyphX(&glyphs[1]).value - first;
            if (step > 0) {
                const estimate = (x - first) / step;
                if (estimate >= 0 and estimate < @as(f32, @floatFromInt(glyphs.len))) {
                    const at: usize = @intFromFloat(estimate);
                    if (std.math.compare(self.glyphX(&glyphs[at]).value, op, x)) {
                        if (at + 1 == glyphs.len or !std.math.compare(self.glyphX(&glyphs[at + 1]).value, op, x)) return at + 1;
                    } else if (at == 0 or std.math.compare(self.glyphX(&glyphs[at - 1]).value, op, x)) return at;
                }
            }
        }
        var lo: usize = 0;
        var hi = glyphs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.math.compare(self.glyphX(&glyphs[mid]).value, op, x)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// A row contained in one ordered fragment has no cross-run state.
    /// Use the same checked partition as the general walk. Byte offsets
    /// can repeat or run backwards even when the painted x values increase.
    inline fn singleRunHit(self: PlacedRow, x: Pixels, end_x: Pixels, comptime mode: HitMode) ?usize {
        const runs = self.row.runs();
        if (runs.limit != runs.first + 1) return null;
        const run = @call(.always_inline, RunIterator.fragment, .{ runs, runs.first }) orelse return null;
        const glyphs = run.glyphs;
        if (!run.x_ordered or glyphs.len < 16 or !std.math.isFinite(x.value) or
            !std.math.isFinite(self.origin.x.value) or !std.math.isFinite(self.start_x.value)) return null;

        const cut = self.partitionX(glyphs, x.value, if (mode == .index) .lte else .lt);
        if (mode == .index) {
            if (cut != 0) return glyphs[cut - 1].index;
            return if (self.row.start != null) glyphs[0].index else 0;
        }

        // At the left edge the first glyph seeds the walk. Otherwise the
        // previous stop is the first glyph of the cluster just before cut.
        var prev = cut -| 1;
        const index = glyphs[prev].index;
        while (prev > 0 and glyphs[prev - 1].index == index) prev -= 1;
        const distance = x.value - self.glyphX(&glyphs[prev]).value;
        var next = cut;
        while (next < glyphs.len and glyphs[next].index == index) next += 1;
        if (next == glyphs.len) return if (end_x.value - x.value >= distance) index else self.row.endIndex();
        const stop = &glyphs[next];
        return if (self.glyphX(stop).value - x.value < distance) stop.index else index;
    }

    pub fn indexForX(self: PlacedRow, x: Pixels) usize {
        const can_bsearch = !std.math.isNan(x.value) and std.math.isFinite(self.origin.x.value) and std.math.isFinite(self.start_x.value);
        var fragments = self.row.runs();
        while (fragments.nextBack()) |run| {
            if (can_bsearch and run.x_ordered and run.glyphs.len >= 8) {
                const lo = self.partitionX(run.glyphs, x.value, .lte);
                if (lo > 0) return run.glyphs[lo - 1].index;
                continue;
            }
            var i = run.glyphs.len;
            while (i > 0) {
                i -= 1;
                const glyph = &run.glyphs[i];
                if (self.glyphX(glyph).value <= x.value) return glyph.index;
            }
        }
        return if (self.row.start) |at| self.row.line.glyph(at).index else 0;
    }

    /// Ties choose the earlier paint-order stop. Repeated glyphs of a
    /// cluster do not introduce extra caret stops, even across font runs.
    pub fn closestIndexForX(self: PlacedRow, x: Pixels) usize {
        const can_bsearch = std.math.isFinite(x.value) and std.math.isFinite(self.origin.x.value) and std.math.isFinite(self.start_x.value);
        var previous: ?usize = null;
        var previous_x: f32 = 0;
        var fragments = self.row.runs();
        while (fragments.next()) |run| {
            var tail = run.glyphs;
            if (can_bsearch and run.x_ordered and tail.len >= 16) {
                const last_x = self.glyphX(&tail[tail.len - 1]).value;
                if (last_x < x.value) {
                    const last_ix = tail[tail.len - 1].index;
                    var k = tail.len - 1;
                    while (k > 0 and tail[k - 1].index == last_ix) k -= 1;
                    if (k > 0 or previous != last_ix) {
                        previous = last_ix;
                        previous_x = self.glyphX(&tail[k]).value;
                    }
                    continue;
                }
                const lo = self.partitionX(tail, x.value, .lt);
                if (lo > 0) {
                    const prev_ix = tail[lo - 1].index;
                    var k = lo - 1;
                    while (k > 0 and tail[k - 1].index == prev_ix) k -= 1;
                    if (k > 0 or previous != prev_ix) {
                        previous = prev_ix;
                        previous_x = self.glyphX(&tail[k]).value;
                    }
                    tail = tail[lo..];
                }
            }
            for (tail) |*glyph| {
                const next_x = self.glyphX(glyph).value;
                if (previous) |ix| {
                    if (ix == glyph.index) continue;
                    if (next_x >= x.value) return if (next_x - x.value < x.value - previous_x) glyph.index else ix;
                }
                previous = glyph.index;
                previous_x = next_x;
            }
        }
        if (previous) |ix| {
            if (self.endX().value - x.value >= x.value - previous_x) return ix;
        }
        return self.row.endIndex();
    }
};

fn Rows(comptime Row: type) type {
    return struct {
        line: if (Row == PlacedRow) PlacedLine else WrappedLineLayout,
        index: usize = 0,

        pub fn len(self: @This()) usize {
            return self.line.rowCount() - self.index;
        }

        pub fn next(self: *@This()) ?Row {
            if (self.index == self.line.rowCount()) return null;
            defer self.index += 1;
            return self.line.row(self.index);
        }
    };
}

const Cluster = struct {
    index: usize,
    row: usize,

    fn lessThan(_: void, a: Cluster, b: Cluster) bool {
        return if (a.index == b.index) a.row < b.row else a.index < b.index;
    }
};

pub const WrappedLineLayout = struct {
    unwrapped_layout: *const LineLayout,
    wrap_boundaries: []const WrapBoundary = &.{},
    wrap_width: ?Pixels = null,

    /// Release boundaries allocated by LineLayout.wrapped. The underlying
    /// line is borrowed and must remain alive while this value is in use.
    pub fn deinit(self: *WrappedLineLayout, allocator: Allocator) void {
        allocator.free(self.wrap_boundaries);
        self.* = undefined;
    }

    pub fn rows(self: WrappedLineLayout) Rows(VisualRow) {
        return .{ .line = self };
    }

    pub fn rowCount(self: WrappedLineLayout) usize {
        return self.wrap_boundaries.len + 1;
    }

    pub fn row(self: WrappedLineLayout, i: usize) VisualRow {
        return .init(self.unwrapped_layout, self.wrap_boundaries, i);
    }

    pub fn contentWidth(self: WrappedLineLayout) Pixels {
        var widest: f32 = 0;
        var it = self.rows();
        while (it.next()) |visual| widest = @max(widest, visual.width().value);
        return px(widest);
    }

    /// Owned source offsets at which adjacent logical clusters occupy
    /// different rows. A bidirectional row can cover disjoint source spans.
    pub fn sourceBreaks(self: WrappedLineLayout, allocator: Allocator) ![]usize {
        const line = self.unwrapped_layout;
        if (self.wrap_boundaries.len == 0 or line.isByteOrdered()) {
            const result = try allocator.alloc(usize, self.wrap_boundaries.len);
            for (self.wrap_boundaries, result) |at, *index| index.* = line.glyph(at).index;
            return result;
        }
        var clusters: std.ArrayList(Cluster) = .empty;
        defer clusters.deinit(allocator);
        for (0..self.rowCount()) |i| {
            var fragments = self.row(i).runs();
            while (fragments.next()) |run| {
                for (run.glyphs) |glyph| try clusters.append(allocator, .{ .index = glyph.index, .row = i });
            }
        }
        std.mem.sortUnstable(Cluster, clusters.items, {}, Cluster.lessThan);
        var result: std.ArrayList(usize) = .empty;
        defer result.deinit(allocator);
        var previous: ?Cluster = null;
        for (clusters.items) |cluster| {
            if (previous) |prev| {
                if (prev.index == cluster.index) continue;
                if (prev.row != cluster.row) try result.append(allocator, cluster.index);
            }
            previous = cluster;
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn len(self: WrappedLineLayout) usize {
        return self.unwrapped_layout.len;
    }

    pub fn width(self: WrappedLineLayout) Pixels {
        const available = if (self.wrap_width) |w| w.value else std.math.floatMax(f32);
        return px(@min(available, self.unwrapped_layout.width.value));
    }

    pub fn size(self: WrappedLineLayout, line_height: Pixels) g.Size(Pixels) {
        return g.size(self.width(), px(line_height.value * @as(f32, @floatFromInt(self.rowCount()))));
    }

    pub fn ascent(self: WrappedLineLayout) Pixels {
        return self.unwrapped_layout.ascent;
    }

    pub fn descent(self: WrappedLineLayout) Pixels {
        return self.unwrapped_layout.descent;
    }

    pub fn fontSize(self: WrappedLineLayout) Pixels {
        return self.unwrapped_layout.font_size;
    }

    pub fn runs(self: WrappedLineLayout) []const layout.ShapedRun {
        return self.unwrapped_layout.runs.items;
    }

    pub fn wrapBoundaries(self: WrappedLineLayout) []const WrapBoundary {
        return self.wrap_boundaries;
    }

    pub fn placed(self: WrappedLineLayout, line_height: Pixels, alignment: TextAlign, available_width: Pixels) PlacedLine {
        return .init(self.unwrapped_layout, self.wrap_boundaries, line_height, alignment, available_width);
    }

    pub fn indexForPosition(self: WrappedLineLayout, pos: Point, line_height: Pixels) Hit {
        return self.placed(line_height, .left, self.width()).hitTest(pos, .index);
    }

    pub fn closestIndexForPosition(self: WrappedLineLayout, pos: Point, line_height: Pixels) Hit {
        return self.placed(line_height, .left, self.width()).hitTest(pos, .closest);
    }

    pub fn positionForIndex(self: WrappedLineLayout, index: usize, line_height: Pixels) ?Point {
        const line = self.placed(line_height, .left, self.width());
        return @call(.always_inline, PlacedLine.positionForIndex, .{ line, index, .upstream });
    }
};

pub const PlacedLine = struct {
    line: *const LineLayout,
    boundaries: []const WrapBoundary,
    origin: Point = .{},
    line_height: Pixels,
    alignment: TextAlign,
    available_width: Pixels,

    pub fn init(line: *const LineLayout, boundaries: []const WrapBoundary, line_height: Pixels, alignment: TextAlign, available_width: Pixels) PlacedLine {
        return .{ .line = line, .boundaries = boundaries, .line_height = line_height, .alignment = alignment, .available_width = available_width };
    }

    pub fn at(self: PlacedLine, origin: Point) PlacedLine {
        var result = self;
        result.origin = origin;
        return result;
    }

    fn rowY(self: PlacedLine, i: usize) f32 {
        return self.origin.y.value + self.line_height.value * @as(f32, @floatFromInt(i));
    }

    pub fn rowCount(self: PlacedLine) usize {
        return self.boundaries.len + 1;
    }

    pub fn rows(self: PlacedLine) Rows(PlacedRow) {
        return .{ .line = self };
    }

    pub fn row(self: PlacedLine, i: usize) PlacedRow {
        const visual = VisualRow.init(self.line, self.boundaries, i);
        const x = self.origin.x.value + switch (self.alignment) {
            .left => @as(f32, 0),
            .center => (self.available_width.value - visual.width().value) / 2,
            .right => self.available_width.value - visual.width().value,
        };
        return .{ .row = visual, .origin = point(px(x), px(self.rowY(i))), .start_x = visual.startX() };
    }

    pub fn indexForPosition(self: PlacedLine, pos: Point) Hit {
        return self.hitTest(pos, .index);
    }

    pub fn closestIndexForPosition(self: PlacedLine, pos: Point) Hit {
        return self.hitTest(pos, .closest);
    }

    // Keep zero origin and left alignment visible to the wrapped-line
    // entry points without changing placement for translated or aligned text.
    inline fn hitTest(self: PlacedLine, pos: Point, comptime mode: HitMode) Hit {
        const y = pos.y.value;
        if (y < self.origin.y.value) return .{ .outside = 0 };
        if (!(y < self.rowY(self.rowCount()))) return .{ .outside = self.line.len };
        var i: usize = 0;
        if (self.boundaries.len > 0) {
            const quotient = (y - self.origin.y.value) / self.line_height.value;
            if (std.math.isFinite(quotient) and quotient > 0) {
                i = @intFromFloat(@min(quotient, @as(f32, @floatFromInt(self.rowCount()))));
            }
            // Test edges in paint coordinates to avoid fractional rounding at
            // integer multiples of the line height.
            if (y < self.rowY(i)) i -|= 1 else if (y >= self.rowY(i + 1)) i += 1;
            if (i >= self.rowCount()) return .{ .outside = self.line.len };
        }
        const placed = @call(.always_inline, PlacedLine.row, .{ self, i });
        if (pos.x.value < placed.origin.x.value) {
            var fragments = placed.row.runs();
            return .{ .outside = if (fragments.next()) |run| run.glyphs[0].index else 0 };
        }
        const end_x = placed.endX();
        if (pos.x.value >= end_x.value) return .{ .outside = placed.row.endIndex() };
        if (placed.singleRunHit(pos.x, end_x, mode)) |hit| return .{ .inside = hit };
        return .{ .inside = switch (mode) {
            .index => placed.indexForX(pos.x),
            .closest => placed.closestIndexForX(pos.x),
        } };
    }

    inline fn beforeTarget(boundary: WrapBoundary, target: WrapBoundary, affinity: WrapAffinity) bool {
        return if (affinity == .upstream) boundary.lessThan(target) else !target.lessThan(boundary);
    }

    fn rowForGlyph(self: PlacedLine, target: WrapBoundary, affinity: WrapAffinity) usize {
        const edges = self.boundaries;
        if (edges.len >= 8 and target.run_ix == 0 and edges[0].run_ix == 0 and edges[0].glyph_ix != 0) {
            // Equal-length visual rows are common in source code. A
            // preference for a word boundary can shift any later row.
            const adjusted = target.glyph_ix -| @intFromBool(affinity == .upstream);
            const guess = adjusted / edges[0].glyph_ix;
            if (guess <= edges.len and (guess == 0 or beforeTarget(edges[guess - 1], target, affinity)) and
                (guess == edges.len or !beforeTarget(edges[guess], target, affinity))) return guess;
        }
        var low: usize = 0;
        var high = edges.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (beforeTarget(edges[mid], target, affinity)) low = mid + 1 else high = mid;
        }
        return low;
    }

    pub fn positionForIndex(self: PlacedLine, index: usize, affinity: WrapAffinity) ?Point {
        if (index > self.line.len) return null;
        if (self.boundaries.len == 0 and self.alignment == .left) {
            return point(px(self.origin.x.value + self.line.xForIndex(index).value), self.origin.y);
        }
        const found = self.line.glyphForIndex(index);
        const low = if (found) |target| self.rowForGlyph(target, affinity) else self.boundaries.len;
        const placed = @call(.always_inline, PlacedLine.row, .{ self, low });
        const x = if (found) |target|
            if (placed.row.end != null and placed.row.end.?.eql(target)) placed.endX() else placed.glyphX(self.line.glyph(target))
        else
            placed.endX();
        return point(x, placed.origin.y);
    }
};
