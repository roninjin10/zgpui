//! Shaped text in paint order. All text indices are UTF-8 byte offsets.
//! LineLayout owns its runs and each ShapedRun owns its glyphs. A wrapped
//! layout borrows its source line, and visual rows borrow their wrapped line.
//! The frame cache returns retained references with a release method.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("geometry.zig");
const px = g.px;
const Pixels = g.Pixels;
const font = @import("font.zig");
const FontId = font.FontId;
const wrapper = @import("line_wrapper.zig");
const placement = @import("line_layout/placement.zig");
const cache = @import("line_layout/cache.zig");

pub const Hit = placement.Hit;
pub const VisualRow = placement.VisualRow;
pub const PlacedRow = placement.PlacedRow;
pub const PlacedLine = placement.PlacedLine;
pub const WrappedLineLayout = placement.WrappedLineLayout;
pub const WrapAffinity = placement.WrapAffinity;
pub const LineLayoutCache = cache.LineLayoutCache;
pub const LineLayoutIndex = cache.LineLayoutIndex;
pub const LineRef = cache.LineRef;
pub const WrappedRef = cache.WrappedRef;

pub const FontRun = struct {
    len: usize,
    font_id: FontId,
};

/// The first glyph of a new visual row.
pub const WrapBoundary = struct {
    run_ix: usize = 0,
    glyph_ix: usize = 0,

    pub fn lessThan(self: WrapBoundary, other: WrapBoundary) bool {
        return if (self.run_ix == other.run_ix) self.glyph_ix < other.glyph_ix else self.run_ix < other.run_ix;
    }

    pub fn eql(self: WrapBoundary, other: WrapBoundary) bool {
        return self.run_ix == other.run_ix and self.glyph_ix == other.glyph_ix;
    }
};

pub const ShapedGlyph = struct {
    id: font.GlyphId = .init(0),
    position: g.Point(Pixels) = .{},
    index: usize,
    is_emoji: bool = false,
};

pub const ShapedRun = struct {
    font_id: FontId,
    glyphs: ShapedGlyphs = .{},

    pub fn deinit(self: *ShapedRun, allocator: Allocator) void {
        self.glyphs.deinit(allocator);
    }

    pub fn clone(self: *const ShapedRun, allocator: Allocator) !ShapedRun {
        return .{ .font_id = self.font_id, .glyphs = try self.glyphs.clone(allocator) };
    }
};

pub const GlyphIndexOrder = enum {
    constant,
    ascending,
    descending,
    unordered,

    fn between(a: usize, b: usize) GlyphIndexOrder {
        return if (a < b) .ascending else if (a > b) .descending else .constant;
    }

    fn combine(a: GlyphIndexOrder, b: GlyphIndexOrder) GlyphIndexOrder {
        if (a == .constant) return b;
        if (b == .constant or a == b) return a;
        return .unordered;
    }
};

/// A vector with cached monotonicity, enabling binary search for both
/// left-to-right and right-to-left glyph runs. Use intoVec before editing
/// source indices and fromVec to restore the order invariant afterwards.
pub const ShapedGlyphs = struct {
    pub const Buffer = std.ArrayList(ShapedGlyph);
    buffer: Buffer = .empty,
    order: GlyphIndexOrder = .constant,
    /// True when every glyph position.x is finite and monotonically non-decreasing.
    x_ordered: bool = true,

    pub fn fromVec(buffer: Buffer) ShapedGlyphs {
        var result = ShapedGlyphs{ .buffer = buffer };
        for (buffer.items, 0..) |glyph, i| {
            const x = glyph.position.x.value;
            if (!std.math.isFinite(x)) {
                result.x_ordered = false;
            } else if (i != 0 and !(buffer.items[i - 1].position.x.value <= x)) {
                result.x_ordered = false;
            }
            if (i != 0 and result.order != .unordered) {
                result.order = result.order.combine(.between(buffer.items[i - 1].index, glyph.index));
            }
        }
        return result;
    }

    pub fn withCapacity(allocator: Allocator, capacity: usize) !ShapedGlyphs {
        return .{ .buffer = try .initCapacity(allocator, capacity) };
    }

    pub fn fromSlice(allocator: Allocator, glyphs: []const ShapedGlyph) !ShapedGlyphs {
        const copy = try allocator.dupe(ShapedGlyph, glyphs);
        return fromVec(.fromOwnedSlice(copy));
    }

    pub fn clone(self: *const ShapedGlyphs, allocator: Allocator) !ShapedGlyphs {
        return .{ .order = self.order, .x_ordered = self.x_ordered, .buffer = try self.buffer.clone(allocator) };
    }

    pub fn intoVec(self: *ShapedGlyphs) Buffer {
        const result = self.buffer;
        self.* = .{};
        return result;
    }

    pub fn deinit(self: *ShapedGlyphs, allocator: Allocator) void {
        self.buffer.deinit(allocator);
        self.* = .{};
    }

    pub fn items(self: *const ShapedGlyphs) []const ShapedGlyph {
        return self.buffer.items;
    }

    pub const Positions = struct {
        remaining: []ShapedGlyph,

        pub fn next(self: *Positions) ?*g.Point(Pixels) {
            if (self.remaining.len == 0) return null;
            defer self.remaining = self.remaining[1..];
            return &self.remaining[0].position;
        }
    };

    pub fn positionsMut(self: *ShapedGlyphs) Positions {
        // Callers may write arbitrary positions; conservatively clear x_ordered.
        self.x_ordered = false;
        return .{ .remaining = self.buffer.items };
    }

    fn joinedOrder(self: *const ShapedGlyphs, first: usize) GlyphIndexOrder {
        const last = self.buffer.getLastOrNull() orelse return self.order;
        return self.order.combine(.between(last.index, first));
    }

    pub fn push(self: *ShapedGlyphs, allocator: Allocator, glyph: ShapedGlyph) !void {
        const order = self.joinedOrder(glyph.index);
        const x = glyph.position.x.value;
        const x_ok = self.x_ordered and std.math.isFinite(x) and
            (self.buffer.items.len == 0 or self.buffer.items[self.buffer.items.len - 1].position.x.value <= x);
        try self.buffer.append(allocator, glyph);
        self.order = order;
        self.x_ordered = x_ok;
    }

    /// Move the glyphs out of other, retaining its buffer for subsequent use.
    pub fn append(self: *ShapedGlyphs, allocator: Allocator, other: *ShapedGlyphs) !void {
        if (other.items().len == 0) return;
        std.debug.assert(self != other);
        const order = self.joinedOrder(other.items()[0].index).combine(other.order);
        const x_ok = self.x_ordered and other.x_ordered and
            (self.buffer.items.len == 0 or self.buffer.items[self.buffer.items.len - 1].position.x.value <= other.items()[0].position.x.value);
        try self.buffer.appendSlice(allocator, other.items());
        self.order = order;
        self.x_ordered = x_ok;
        other.buffer.clearRetainingCapacity();
        other.order = .constant;
        other.x_ordered = true;
    }

    pub fn translate(self: *ShapedGlyphs, text_offset: usize, x_offset: Pixels) void {
        if (!std.math.isFinite(x_offset.value)) self.x_ordered = false;
        var all_finite = self.x_ordered;
        for (self.buffer.items) |*glyph| {
            glyph.index += text_offset;
            glyph.position.x.value += x_offset.value;
            if (all_finite and !std.math.isFinite(glyph.position.x.value)) all_finite = false;
        }
        self.x_ordered = all_finite;
    }

    fn partition(self: *const ShapedGlyphs, index: usize, comptime op: std.math.CompareOperator) usize {
        var low: usize = 0;
        var high = self.items().len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (std.math.compare(self.items()[mid].index, op, index)) low = mid + 1 else high = mid;
        }
        return low;
    }

    fn atOrAfter(self: *const ShapedGlyphs, index: usize) ?usize {
        switch (self.order) {
            .constant, .ascending => {
                const i = self.partition(index, .lt);
                return if (i < self.items().len) i else null;
            },
            .descending => {
                const end = self.partition(index, .gte);
                if (end == 0) return null;
                return self.partition(self.items()[end - 1].index, .gt);
            },
            .unordered => {
                var best: ?usize = null;
                for (self.items(), 0..) |glyph, i| {
                    if (glyph.index >= index and (best == null or glyph.index < self.items()[best.?].index)) best = i;
                }
                return best;
            },
        }
    }

    pub fn splitAtIndex(self: *const ShapedGlyphs, allocator: Allocator, index: usize, offset: Pixels) ![2]ShapedGlyphs {
        const glyphs = self.items();
        var halves: [2]ShapedGlyphs = .{ .{}, .{} };
        errdefer for (&halves) |*half| half.deinit(allocator);
        if (self.order == .unordered) {
            for (glyphs) |glyph| try halves[@intFromBool(glyph.index >= index)].push(allocator, glyph);
        } else {
            const descending = self.order == .descending;
            const mid = if (descending) self.partition(index, .gte) else self.partition(index, .lt);
            halves[@intFromBool(descending)] = try fromSlice(allocator, glyphs[0..mid]);
            halves[@intFromBool(!descending)] = try fromSlice(allocator, glyphs[mid..]);
        }
        if (!std.math.isFinite(offset.value)) halves[1].x_ordered = false;
        var all_finite = halves[1].x_ordered;
        for (halves[1].buffer.items) |*glyph| {
            glyph.index -= index;
            glyph.position.x.value -= offset.value;
            if (all_finite and !std.math.isFinite(glyph.position.x.value)) all_finite = false;
        }
        halves[1].x_ordered = all_finite;
        return halves;
    }
};

pub const Break = enum { continuation, emergency, preferred };

/// Temporary tables reused when wrapping multiple lines.
pub const WrapScratch = struct {
    cluster_starts: std.ArrayList(usize) = .empty,
    break_indices: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *WrapScratch, allocator: Allocator) void {
        self.cluster_starts.deinit(allocator);
        self.break_indices.deinit(allocator);
        self.* = .{};
    }
};

pub const LineLayout = struct {
    font_size: Pixels = .{},
    width: Pixels = .{},
    ascent: Pixels = .{},
    descent: Pixels = .{},
    runs: std.ArrayList(ShapedRun) = .empty,
    len: usize = 0,

    pub fn deinit(self: *LineLayout, allocator: Allocator) void {
        for (self.runs.items) |*run| run.deinit(allocator);
        self.runs.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: *const LineLayout, allocator: Allocator) !LineLayout {
        var result = self.*;
        result.runs = try .initCapacity(allocator, self.runs.items.len);
        errdefer result.deinit(allocator);
        for (self.runs.items) |*run| result.runs.appendAssumeCapacity(try run.clone(allocator));
        return result;
    }

    pub fn glyphForIndex(self: *const LineLayout, index: usize) ?WrapBoundary {
        var best: ?WrapBoundary = null;
        var best_index: usize = std.math.maxInt(usize);
        for (self.runs.items, 0..) |*run, ri| {
            const gi = run.glyphs.atOrAfter(index) orelse continue;
            const found = run.glyphs.items()[gi].index;
            if (found < best_index) {
                best = .{ .run_ix = ri, .glyph_ix = gi };
                if (found == index) break;
                best_index = found;
            }
        }
        return best;
    }

    pub fn glyph(self: *const LineLayout, at: WrapBoundary) *const ShapedGlyph {
        return &self.runs.items[at.run_ix].glyphs.items()[at.glyph_ix];
    }

    pub fn isByteOrdered(self: *const LineLayout) bool {
        var last: usize = 0;
        for (self.runs.items) |*run| {
            const glyphs = run.glyphs.items();
            if (glyphs.len == 0) continue;
            if (glyphs[0].index < last or run.glyphs.order == .descending or run.glyphs.order == .unordered) return false;
            last = glyphs[glyphs.len - 1].index;
        }
        return true;
    }

    pub fn baselineOffset(self: *const LineLayout, line_height: Pixels) Pixels {
        return px((line_height.value - self.ascent.value - self.descent.value) / 2 + self.ascent.value);
    }

    pub fn indexForX(self: *const LineLayout, x: Pixels) ?usize {
        if (!(x.value < self.width.value)) return null;
        return PlacedRow.unwrapped(self, .{}).indexForX(x);
    }

    pub fn closestIndexForX(self: *const LineLayout, x: Pixels) usize {
        return PlacedRow.unwrapped(self, .{}).closestIndexForX(x);
    }

    pub fn xForIndex(self: *const LineLayout, index: usize) Pixels {
        return if (self.glyphForIndex(index)) |at| self.glyph(at).position.x else self.width;
    }

    pub fn fontIdForIndex(self: *const LineLayout, index: usize) ?FontId {
        const at = self.glyphForIndex(index) orelse return null;
        return self.runs.items[at.run_ix].font_id;
    }

    /// Split without reshaping. Each half owns independent buffers. Mixed
    /// direction runs are packed by their actual paint-order advances.
    pub fn splitAt(self: *const LineLayout, allocator: Allocator, byte_index: usize) ![2]LineLayout {
        if (byte_index > self.len) return error.InvalidBoundary;
        const ordered = self.isByteOrdered();
        const offset = if (ordered) self.xForIndex(byte_index) else px(0);
        var result: [2]LineLayout = .{ self.*, self.* };
        for (&result) |*line| line.runs = .empty;
        errdefer for (&result) |*line| line.deinit(allocator);
        result[0].len = byte_index;
        result[1].len = self.len - byte_index;
        result[0].width = offset;
        result[1].width = if (ordered) px(self.width.value - offset.value) else px(0);
        for (&result) |*line| try line.runs.ensureTotalCapacity(allocator, self.runs.items.len);
        for (self.runs.items) |*run| {
            var pieces = try run.glyphs.splitAtIndex(allocator, byte_index, offset);
            for (&result, &pieces) |*line, *piece| {
                if (piece.items().len == 0) {
                    piece.deinit(allocator);
                    continue;
                }
                line.runs.appendAssumeCapacity(.{ .font_id = run.font_id, .glyphs = piece.* });
            }
        }
        if (!ordered) {
            var source: Cursor = .{};
            var targets: [2]Cursor = .{ .{}, .{} };
            var at = source.next(self);
            var start: f32 = 0;
            while (at) |here| {
                const original = self.glyph(here);
                const side = @intFromBool(original.index >= byte_index);
                const line = &result[side];
                const dest = targets[side].next(line).?;
                const position = &line.runs.items[dest.run_ix].glyphs.buffer.items[dest.glyph_ix].position;
                line.runs.items[dest.run_ix].glyphs.x_ordered = false;
                position.x = px(line.width.value + (original.position.x.value - start));
                at = source.next(self);
                if (at) |following| {
                    if (@intFromBool(self.glyph(following).index >= byte_index) == side) continue;
                }
                const end = if (at) |following| self.glyph(following).position.x.value else self.width.value;
                line.width.value += end - start;
                start = end;
            }
        }
        return result;
    }

    /// Align base glyphs to the requested cell grid, preserving the relative
    /// offsets of zero-advance combining marks, including across runs.
    pub fn applyForceWidth(self: *LineLayout, force_width: Pixels) void {
        var cells: usize = 0;
        var last_shaped = -std.math.inf(f32);
        var last_actual: f32 = 0;
        for (self.runs.items) |*run| {
            var positions = run.glyphs.positionsMut();
            while (positions.next()) |pos| {
                const x = pos.x.value;
                if (x > last_shaped + force_width.value * 0.5) {
                    const forced = @as(f32, @floatFromInt(cells)) * force_width.value;
                    if (@abs(x - forced) > 1) pos.x = px(forced);
                    last_shaped = x;
                    last_actual = pos.x.value;
                    cells += 1;
                } else pos.x = px(last_actual + (x - last_shaped));
            }
        }
    }

    /// One width-independent decision per glyph. Boundaries are valid only
    /// where grapheme and shaping clusters agree. The caller owns the plan.
    pub fn wrapPlan(self: *const LineLayout, allocator: Allocator, text: []const u8, scratch: *WrapScratch) ![]Break {
        if (text.len != self.len) return error.InvalidTextLength;
        var breaks = try wrapper.LineWrapper.breakIndices(text);
        const ascii = for (text) |byte| {
            if (byte >= 128) break false;
        } else true;
        if (self.isByteOrdered()) return self.orderedPlan(allocator, text, ascii, &breaks);
        return self.visualPlan(allocator, text, ascii, &breaks, scratch);
    }

    // In source order we can merge the glyph, grapheme and line-break
    // streams. Only a glyph at a grapheme start can open a new cluster.
    // In particular, marks following a ligature may have a glyph even if
    // the base of their own grapheme has none.
    fn orderedPlan(self: *const LineLayout, allocator: Allocator, text: []const u8, ascii: bool, breaks: *wrapper.BreakIterator) ![]Break {
        var count: usize = 0;
        for (self.runs.items) |*run| count += run.glyphs.items().len;
        const plan = try allocator.alloc(Break, count);
        errdefer allocator.free(plan);
        // BreakIterator.init already validated all the bytes, including
        // text omitted from the shaping output.
        var groups = font.GraphemeIterator.initUnchecked(text);
        var cluster: usize = 0;
        var previous: ?usize = null;
        var next_break = breaks.next();
        var pending = false;
        var saw_word = false;
        var i: usize = 0;
        for (self.runs.items) |*run| {
            for (run.glyphs.items()) |item| {
                defer i += 1;
                const ix = item.index;
                if (ix >= text.len or text[ix] & 0xc0 == 0x80) return error.InvalidGlyphIndex;
                if (ascii) {
                    cluster = ix;
                } else {
                    while (groups.offset() <= ix) {
                        const start = groups.offset();
                        _ = groups.next().?;
                        if (start == ix) cluster = ix;
                    }
                }
                if (previous == cluster) {
                    plan[i] = .continuation;
                    continue;
                }
                previous = cluster;
                // Ignore opportunities inside ligatures and carry a
                // boundary on a space forward to the next non-space.
                while (next_break) |at| {
                    if (at > cluster) break;
                    if (at == cluster) pending = true;
                    next_break = breaks.next();
                }
                plan[i] = .emergency;
                if (text[cluster] == ' ') continue;
                if (saw_word and pending) plan[i] = .preferred;
                saw_word = true;
                pending = false;
            }
        }
        return plan;
    }

    // Reordered glyphs can revisit earlier source segments. Keep the
    // random-access map and indexed break opportunities for this case.
    fn visualPlan(self: *const LineLayout, allocator: Allocator, text: []const u8, ascii: bool, breaks: *wrapper.BreakIterator, scratch: *WrapScratch) ![]Break {
        try scratch.cluster_starts.resize(allocator, text.len);
        const starts = scratch.cluster_starts.items;
        @memset(starts, text.len);
        var count: usize = 0;
        for (self.runs.items) |*run| {
            count += run.glyphs.items().len;
            for (run.glyphs.items()) |item| {
                if (item.index >= text.len or text[item.index] & 0xc0 == 0x80) return error.InvalidGlyphIndex;
                starts[item.index] = item.index;
            }
        }
        if (!ascii) {
            var start: usize = 0;
            var iter = font.GraphemeIterator.initUnchecked(text);
            while (iter.next()) |group| {
                const ix = iter.offset() - group.len;
                if (starts[ix] == ix) start = ix;
                for (group[1..], 1..) |byte, offset| {
                    if (byte & 0xc0 != 0x80) starts[ix + offset] = start;
                }
            }
        }
        scratch.break_indices.clearRetainingCapacity();
        while (breaks.next()) |ix| {
            if (ix < starts.len and starts[ix] == ix) try scratch.break_indices.append(allocator, ix);
        }
        const indices = scratch.break_indices.items;
        const plan = try allocator.alloc(Break, count);
        var segment: ?wrapper.ByteRange = null;
        var previous: ?usize = null;
        var i: usize = 0;
        for (self.runs.items) |*run| {
            for (run.glyphs.items()) |item| {
                defer i += 1;
                const index = starts[item.index];
                if (previous == index) {
                    plan[i] = .continuation;
                    continue;
                }
                previous = index;
                plan[i] = .emergency;
                if (text[index] == ' ') continue;
                if (segment) |s| {
                    if (s.start <= index and index < s.end) continue;
                    plan[i] = .preferred;
                }
                // Segment changes also work for right-to-left paint order.
                var lo: usize = 0;
                var hi = indices.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (indices[mid] <= index) lo = mid + 1 else hi = mid;
                }
                segment = .{
                    .start = if (lo == 0) 0 else indices[lo - 1],
                    .end = if (lo == indices.len) text.len else indices[lo],
                };
            }
        }
        return plan;
    }

    pub fn fits(self: *const LineLayout, width: Pixels) bool {
        if (!(self.width.value <= width.value)) return false;
        for (self.runs.items) |*run| {
            for (run.glyphs.items()) |item| {
                if (!(item.position.x.value <= width.value)) return false;
            }
        }
        return true;
    }

    /// Apply a plan produced by this layout. A limited layout retains all
    /// remaining glyphs in the final row even if they overflow.
    pub fn wrap(self: *const LineLayout, allocator: Allocator, plan: []const Break, width: Pixels, max_lines: ?usize) ![]WrapBoundary {
        // A long monotone run already provides an index of possible row
        // ends. Reflow can search it without another per-glyph allocation.
        if (self.runs.items.len == 1 and plan.len >= 64 and plan[0] != .continuation) {
            const run = &self.runs.items[0].glyphs;
            if (run.x_ordered and run.items().len == plan.len)
                return self.wrapMonotone(allocator, run.items(), plan, width.value, max_lines);
        }
        return self.wrapSequential(allocator, plan, width, max_lines);
    }

    // Find the first glyph whose x is past the available row width. Keep
    // the subtraction in the same order as WrapState, including at f32
    // rounding boundaries. A preceding row's span is only a search hint.
    fn firstPast(glyphs: []const ShapedGlyph, start: usize, hint: usize, origin: f32, width: f32) usize {
        if (hint >= start and hint < glyphs.len and glyphs[hint].position.x.value - origin > width and
            (hint == start or !(glyphs[hint - 1].position.x.value - origin > width))) return hint;

        // Exponential search costs little even for many very short rows.
        var low = start;
        var high = start;
        var step: usize = 1;
        while (high < glyphs.len and !(glyphs[high].position.x.value - origin > width)) {
            low = high + 1;
            high = @min(high +| step, glyphs.len);
            step *|= 2;
        }
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (glyphs[mid].position.x.value - origin > width) high = mid else low = mid + 1;
        }
        return low;
    }

    fn wrapMonotone(self: *const LineLayout, allocator: Allocator, glyphs: []const ShapedGlyph, plan: []const Break, width: f32, max_lines: ?usize) ![]WrapBoundary {
        var result: std.ArrayList(WrapBoundary) = .empty;
        defer result.deinit(allocator);
        var wrapping = wrapper.WrapState(usize).init(0);
        // The first cluster cannot break before itself, even if oversized.
        var scan: usize = 1;
        while (scan < plan.len and plan[scan] == .continuation) scan += 1;
        var hint: usize = 0;
        while (scan < plan.len) {
            var end = firstPast(glyphs, scan + 1, hint, wrapping.start.x, width);
            // A glyph inside a shaping or grapheme cluster cannot end a row.
            while (end < plan.len and plan[end] == .continuation) end += 1;
            const x = if (end < plan.len) glyphs[end].position.x.value else self.width.value;
            // The layout width need not lie beyond the last glyph's origin.
            if (!(x - wrapping.start.x > width)) break;
            var item = end - 1;
            while (plan[item] == .continuation) item -= 1;
            // The last preference since the preceding overflow is the only
            // one WrapState could retain. These search ranges are disjoint.
            if (std.mem.findScalarLast(Break, plan[scan..end], .preferred)) |offset| {
                const at = scan + offset;
                wrapping.prefer(.{ .at = at, .x = glyphs[at].position.x.value });
            }
            while (wrapping.nextBreak(.{ .at = item, .x = glyphs[item].position.x.value }, x, width)) |boundary| {
                if (max_lines) |limit| {
                    if (result.items.len >= limit -| 1) return result.toOwnedSlice(allocator);
                }
                try result.append(allocator, .{ .run_ix = 0, .glyph_ix = boundary.at });
            }
            hint = end +| (end - scan);
            scan = end;
        }
        return result.toOwnedSlice(allocator);
    }

    fn wrapSequential(self: *const LineLayout, allocator: Allocator, plan: []const Break, width: Pixels, max_lines: ?usize) ![]WrapBoundary {
        var result: std.ArrayList(WrapBoundary) = .empty;
        defer result.deinit(allocator);
        var wrapping = wrapper.WrapState(WrapBoundary).init(.{});
        var cursor: Cursor = .{};
        var next = cursor.nextCluster(self, plan);
        while (next) |cluster| {
            const item = cluster.item;
            if (cluster.choice == .preferred) wrapping.prefer(item);
            next = cursor.nextCluster(self, plan);
            const end = if (next) |n| n.item.x else self.width.value;
            while (wrapping.nextBreak(item, end, width.value)) |boundary| {
                if (max_lines) |limit| {
                    if (result.items.len >= limit -| 1) return result.toOwnedSlice(allocator);
                }
                try result.append(allocator, boundary.at);
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn computeWrapBoundaries(self: *const LineLayout, allocator: Allocator, text: []const u8, width: Pixels, max_lines: ?usize, scratch: *WrapScratch) ![]WrapBoundary {
        const plan = try self.wrapPlan(allocator, text, scratch);
        defer allocator.free(plan);
        return self.wrap(allocator, plan, width, max_lines);
    }

    pub fn wrapped(self: *const LineLayout, allocator: Allocator, text: []const u8, width: ?Pixels, max_lines: ?usize) !WrappedLineLayout {
        var scratch: WrapScratch = .{};
        defer scratch.deinit(allocator);
        var result = WrappedLineLayout{ .unwrapped_layout = self, .wrap_width = width };
        if (width) |w| {
            if (max_lines != 1 and !self.fits(w)) result.wrap_boundaries = try self.computeWrapBoundaries(allocator, text, w, max_lines, &scratch);
        }
        return result;
    }
};

const Cursor = struct {
    at: WrapBoundary = .{},
    flat: usize = 0,

    fn next(self: *Cursor, line: *const LineLayout) ?WrapBoundary {
        while (self.at.run_ix < line.runs.items.len) {
            if (self.at.glyph_ix < line.runs.items[self.at.run_ix].glyphs.items().len) {
                const result = self.at;
                self.at.glyph_ix += 1;
                self.flat += 1;
                return result;
            }
            self.at.run_ix += 1;
            self.at.glyph_ix = 0;
        }
        return null;
    }

    const Cluster = struct { item: wrapper.WrapState(WrapBoundary).Item, choice: Break };

    fn nextCluster(self: *Cursor, line: *const LineLayout, plan: []const Break) ?Cluster {
        while (self.next(line)) |at| {
            const choice = plan[self.flat - 1];
            if (choice == .continuation) continue;
            return .{ .item = .{ .at = at, .x = line.glyph(at).position.x.value }, .choice = choice };
        }
        return null;
    }
};

test "ordered wrap plans agree with visual-order lookup across missing and repeated Unicode clusters" {
    const t = std.testing;
    const a = t.allocator;
    var random = std.Random.DefaultPrng.init(0x873c_f03b);
    const rng = random.random();
    var indexed: WrapScratch = .{};
    defer indexed.deinit(a);
    var scratch: WrapScratch = .{};
    defer scratch.deinit(a);
    for ([_][]const u8{
        "one   two\t$1,234.00 a-bcd",
        "fi\u{301} e\u{301}\u{302} test\u{a0}word",
        "🇫🇷 🇯🇵👩‍💻x \u{200d}y",
        "e\u{301} 中國語  ภาษาไทย",
        "\u{301} \u{300}a\u{200b} z",
        "क्‍षि 한글 が",
    }) |text| {
        const ascii = for (text) |byte| {
            if (byte >= 128) break false;
        } else true;
        for (0..48) |trial| {
            var line = LineLayout{ .len = text.len };
            defer line.deinit(a);
            try line.runs.append(a, .{ .font_id = .init(0) });
            for (text, 0..) |byte, index| {
                if (byte & 0xc0 == 0x80) continue;
                const copies: usize = if (trial == 0) 1 else rng.uintLessThan(usize, 4);
                for (0..copies) |_| {
                    if (rng.uintLessThan(u8, 5) == 0) try line.runs.append(a, .{ .font_id = .init(1) });
                    try line.runs.items[line.runs.items.len - 1].glyphs.push(a, .{ .index = index });
                }
            }
            try t.expect(line.isByteOrdered());
            var breaks = try wrapper.LineWrapper.breakIndices(text);
            const expected = try line.visualPlan(a, text, ascii, &breaks, &indexed);
            defer a.free(expected);
            const actual = try line.wrapPlan(a, text, &scratch);
            defer a.free(actual);
            try t.expectEqualSlices(Break, expected, actual);
            try t.expectEqual(0, scratch.cluster_starts.capacity);
            try t.expectEqual(0, scratch.break_indices.capacity);
        }
    }
}

test {
    _ = @import("line_layout/tests.zig");
}

test "monotone row searches agree with sequential cluster wrapping across signed positions, rounding and limits" {
    const t = std.testing;
    var random = std.Random.DefaultPrng.init(0xace7_1093_b007_4f53);
    const rng = random.random();
    var storage: [257]ShapedGlyph = undefined;
    var choices: [storage.len]Break = undefined;
    for (0..128) |trial| {
        const count = rng.intRangeLessThan(usize, 64, storage.len + 1);
        const glyphs = storage[0..count];
        const plan = choices[0..count];
        var x: f32 = switch (trial % 5) {
            0 => -1001.125,
            1 => 16777216,
            2 => -7.5,
            else => 0,
        };
        for (glyphs, plan, 0..) |*glyph, *choice, i| {
            glyph.* = .{ .index = i, .position = .init(px(x), px(0)) };
            choice.* = if (i == 0) .emergency else switch (trial % 6) {
                0 => .preferred,
                1 => .emergency,
                2 => if (i % 27 == 0) .preferred else .continuation,
                3 => if (i % 17 == 0) .preferred else .emergency,
                else => rng.enumValue(Break),
            };
            const step: f32 = if (trial % 6 == 0) 12.25 else @as(f32, @floatFromInt(rng.uintLessThan(u8, 51))) / 5;
            x += step;
        }
        var runs = [_]ShapedRun{.{ .font_id = .init(7), .glyphs = .fromVec(.fromOwnedSlice(glyphs)) }};
        const line = LineLayout{
            .runs = .fromOwnedSlice(&runs),
            .len = count,
            .width = px(switch (trial % 9) {
                0 => x - 41,
                1 => std.math.nan(f32),
                2 => std.math.inf(f32),
                else => x,
            }),
        };
        try t.expect(runs[0].glyphs.x_ordered);
        const exact = glyphs[33].position.x.value - glyphs[15].position.x.value;
        const widths = [_]f32{
            -1,
            0,
            std.math.nextAfter(f32, exact, -std.math.inf(f32)),
            exact,
            std.math.nextAfter(f32, exact, std.math.inf(f32)),
            19.375,
            73.5,
            std.math.inf(f32),
            std.math.nan(f32),
        };
        for (widths, 0..) |width, i| {
            const limit: ?usize = if (trial % 3 == 0) (trial + i) % 8 else null;
            const expected = try line.wrapSequential(t.allocator, plan, px(width), limit);
            defer t.allocator.free(expected);
            const actual = try line.wrap(t.allocator, plan, px(width), limit);
            defer t.allocator.free(actual);
            try t.expectEqualSlices(WrapBoundary, expected, actual);
        }
    }
}

fn exerciseMonotoneWrap(a: Allocator) !void {
    const t = std.testing;
    const part = "石柱 e\u{301} きゃ! ";
    const group = part ++ part ++ part ++ part;
    const bytes = group ++ group ++ group;
    var line = LineLayout{ .len = bytes.len };
    defer line.deinit(a);
    try line.runs.append(a, .{ .font_id = .init(2) });
    const glyphs = &line.runs.items[0].glyphs;
    for (bytes, 0..) |byte, i| {
        if (byte & 0xc0 == 0x80) continue;
        try glyphs.push(a, .{ .index = i, .position = .init(line.width, px(0)) });
        line.width.value += 7.25;
    }
    var scratch: WrapScratch = .{};
    defer scratch.deinit(a);
    const plan = try line.wrapPlan(a, bytes, &scratch);
    defer a.free(plan);
    try t.expect(plan.len >= 64 and std.mem.findScalar(Break, plan, .continuation) != null);
    const expected = try line.wrapSequential(a, plan, px(44), null);
    defer a.free(expected);
    const actual = try line.wrap(a, plan, px(44), null);
    defer a.free(actual);
    try t.expectEqualSlices(WrapBoundary, expected, actual);
    // Editing coordinates disables the monotone invariant. A late backward
    // jump must not be missed by the indexed path.
    var positions = glyphs.positionsMut();
    for (0..80) |_| _ = positions.next().?;
    positions.next().?.x = px(-400);
    try t.expect(!glyphs.x_ordered);
    const after = try line.wrap(a, plan, px(44), null);
    defer a.free(after);
    const sequential = try line.wrapSequential(a, plan, px(44), null);
    defer a.free(sequential);
    try t.expectEqualSlices(WrapBoundary, sequential, after);
}

test "mixed-script reflow, mutable coordinates and every failed allocation preserve the original line" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseMonotoneWrap, .{});
}
