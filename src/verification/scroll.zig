//! Exercise the production variable-height list between layout passes.
//! The fixture supplies only the viewport and measured row sizes. The
//! reference stores independent rows and sums integer quarter-pixels, so
//! comparisons against the tree's f32 geometry are exact, even at ties.
const std = @import("std");
const g = @import("../geometry.zig");
const list = @import("../list/state.zig");
const State = list.ListState(struct {});
const Q = i32;
const max_rows = 127;
pub const trace_limit = 1 + 128 * 4;

fn pixel(units: Q) g.Pixels {
    return g.px(@as(f32, @floatFromInt(units)) / 4);
}

const Row = struct {
    height: ?Q = null,
    ready: bool = false,
};

const Position = struct {
    row: usize,
    within: Q = 0,
};

const View = struct {
    height: Q,
    top: Q,
    bottom: Q,
};

const Flat = struct {
    rows: [max_rows]Row = @splat(.{}),
    count: usize,
    bottom: bool,
    hint: ?Q = null,
    anchor: ?Position = null,
    view: ?View = null,
    frozen: ?Q = null,
    tail_enabled: bool = false,
    following: bool = false,

    fn top(self: *const Flat) Position {
        return self.anchor orelse .{ .row = if (self.bottom) self.count else 0 };
    }

    fn prefix(self: *const Flat, end: usize) Q {
        var sum: Q = 0;
        for (self.rows[0..end]) |row| sum += row.height orelse 0;
        return sum;
    }

    fn scrollY(self: *const Flat) Q {
        const pos = self.top();
        return self.prefix(pos.row) + pos.within;
    }

    fn extent(self: *const Flat, total: Q) Q {
        const view = self.view orelse return total;
        return @max(0, total + view.top + view.bottom - view.height);
    }

    // For a scroll offset, skip all rows ending at the boundary. Reveals
    // instead keep the first row ending there, including collapsed rows.
    fn locate(self: *const Flat, y: Q, keep_end: bool) Position {
        var rest = y;
        for (self.rows[0..self.count], 0..) |row, i| {
            const h = row.height orelse 0;
            if (rest < h or (keep_end and rest == h)) return .{ .row = i, .within = rest };
            rest -= h;
        }
        return .{ .row = self.count, .within = rest };
    }

    fn splice(self: *Flat, range: list.RowRange, inserted: usize) void {
        const suffix = self.count - range.end;
        const next = range.start + inserted;
        @memmove(self.rows[next..][0..suffix], self.rows[range.end..self.count]);
        @memset(self.rows[range.start..next], .{ .height = self.hint });
        self.count = next + suffix;
        if (self.anchor) |*a| {
            if (a.row >= range.end) {
                a.row = next + (a.row - range.end);
            } else if (a.row >= range.start) {
                a.* = .{ .row = range.start };
            }
        }
    }

    fn dragTo(self: *Flat, requested: Q) void {
        if (self.view == null) return;
        const max = self.extent(self.frozen orelse self.prefix(self.count));
        const y = std.math.clamp(requested, 0, max);
        // The scrollbar allows one physical list pixel of slack at the end.
        self.following = self.tail_enabled and max > 0 and max - y <= 4;
        if (self.following) {
            self.anchor = .{ .row = self.count };
        } else if (self.bottom and y == max) {
            self.anchor = null;
        } else {
            self.anchor = self.locate(y, false);
        }
    }

    fn reveal(self: *Flat, index: usize) void {
        if (index >= self.count) {
            self.anchor = .{ .row = self.count };
            return;
        }
        self.following = false;
        const old = self.top();
        self.anchor = .{ .row = index };
        if (index <= old.row) return;
        const view = self.view orelse return;
        const h = self.rows[index].height orelse return;
        const spare = @max(0, view.height - view.bottom - h);
        const y = @max(0, self.prefix(index) + view.top - spare);
        const candidate = self.locate(y, true);
        // Unknown rows before this local interval do not prevent a reveal.
        const start = @min(index, @max(candidate.row, old.row));
        for (self.rows[start..index]) |row| if (row.height == null) return;
        self.anchor = if (candidate.row > old.row or
            (candidate.row == old.row and candidate.within > old.within)) candidate else old;
    }

    fn checkTree(self: *const Flat, tree: *const list.Tree) !void {
        const summary = tree.summary();
        if (tree.len() != self.count or summary.count != self.count) return error.ListRowCount;
        var iterator = tree.iter();
        var known: usize = 0;
        var height: Q = 0;
        for (self.rows[0..self.count]) |expected| {
            const actual = iterator.next() orelse return error.ListLostRow;
            if (actual.measured != expected.ready) return error.ListMeasurementReadiness;
            if (expected.height) |h| {
                known += 1;
                height += h;
                const hint = actual.hint orelse return error.ListMissingEstimate;
                if (hint.height.value != pixel(h).value) return error.ListHeight;
            } else if (actual.hint != null) return error.ListUnexpectedEstimate;
        }
        if (iterator.next() != null) return error.ListExtraRow;
        if (summary.height != pixel(height).value or summary.has_known_height != (known != 0) or
            summary.has_unknown_height != (known < self.count)) return error.ListSummary;
    }

    fn checkRow(self: *const Flat, state: State, index: usize) !void {
        const pos = self.top();
        const item = state.boundsForItem(index);
        const above = state.itemIsAboveViewport(index);
        const below = state.itemIsBelowViewport(index);
        const prefix_y = self.prefix(index);
        const match = state.inner.items.find(list.Summary, {}, list.Count{ .index = index }, .right);
        if (match.start.count != index or match.start.height != pixel(prefix_y).value or
            (match.item == null) != (index == self.count)) return error.ListPrefix;
        if (index < pos.row or index == self.count or !self.rows[index].ready) {
            if (item != null) return error.ListUnexpectedBounds;
            if (self.view != null and index < pos.row) {
                if (above != true or below != false) return error.ListBeforeAnchor;
            } else if (above != null or below != null) return error.ListUnknownVisibility;
            return;
        }
        const actual = item orelse return error.ListMissingBounds;
        const y = prefix_y - self.scrollY();
        const h = self.rows[index].height.?;
        const origin: Q = if (self.view != null) 37 else 0;
        if (actual.origin.y.value != pixel(origin + y).value or actual.size.height.value != pixel(h).value)
            return error.ListVerticalBounds;
        if (self.view) |view| {
            if (actual.origin.x.value != 9 or actual.size.width.value != 92) return error.ListHorizontalBounds;
            if (above != (y + h <= 0) or below != (y >= view.height)) return error.ListVisibility;
        } else if (above != null or below != null) return error.ListMissingViewport;
    }

    fn check(self: *const Flat, state: State, probe: usize) !void {
        try self.checkTree(&state.inner.items);
        if (state.itemCount() != self.count) return error.ListCount;
        if (state.isFollowingTail() != self.following) return error.ListFollow;
        if (state.isScrollbarDragging() != (self.frozen != null)) return error.ListDrag;
        const pos = self.top();
        const actual = state.logicalScrollTop();
        if (actual.item_ix != pos.row or actual.offset_in_item.value != pixel(pos.within).value)
            return error.ListLogicalAnchor;
        const total = self.prefix(self.count);
        const max = self.extent(self.frozen orelse total);
        const current = if (self.bottom and self.anchor == null) max else self.scrollY();
        if (state.maxOffsetForScrollbar().y.value != pixel(max).value or
            state.scrollPxOffsetForScrollbar().y.value != pixel(-current).value) return error.ListScrollbar;
        var at_end: ?bool = null;
        if (self.view != null and self.extent(total) > 0) {
            for (self.rows[0..self.count]) |row| {
                if (row.height == null) break;
            } else at_end = self.scrollY() >= self.extent(total);
        }
        if (state.isScrolledToEnd() != at_end) return error.ListEnd;
        for ([_]usize{ 0, pos.row, @min(pos.row + 1, self.count), probe % (self.count + 1), self.count }) |index|
            try self.checkRow(state, index);
    }
};

// The same sequence of external measurement results is fed into the index
// and the flat array. A provisional result contributes height but no bounds.
const Batch = struct {
    rows: []const Row,
    pub fn next(self: *Batch) ?list.Row {
        if (self.rows.len == 0) return null;
        const row = self.rows[0];
        self.rows = self.rows[1..];
        return .{ .hint = g.Size(g.Pixels).init(g.px(92), pixel(row.height.?)), .measured = row.ready };
    }
};

const Action = enum(u4) {
    splice,
    measure,
    jump,
    move,
    scrollbar,
    drag,
    viewport,
    estimate,
    invalidate,
    resize,
    follow,
    reveal,
    reset,
    invalid_range,
    extend,
    end,
};

fn step(state: State, model: *Flat, word: [4]u8) !void {
    const code: Action = @fromBackingInt(@intCast(word[0] & 15));
    const a: usize = word[1];
    const b: usize = word[2];
    const c = word[3];
    const n = model.count;
    const x = a % (n + 1);
    const y = b % (n + 1);
    const range = list.RowRange{ .start = @min(x, y), .end = @max(x, y) };
    switch (code) {
        .splice => {
            const room = max_rows - n + (range.end - range.start);
            const inserted = @min(room, c % 33);
            try state.splice(range, inserted);
            model.splice(range, inserted);
        },
        .extend => {
            const at = if (a % 2 == 0) n else 0;
            const count = @min(max_rows - n, b % 16 + 1);
            const empty = list.RowRange{ .start = at, .end = at };
            const handles: [16]?@import("../focus.zig").FocusHandle = @splat(null);
            try state.spliceFocusable(empty, handles[0..count]);
            model.splice(empty, count);
        },
        .measure => {
            for (model.rows[range.start..range.end], 0..) |*row, i| {
                const h = if (word[0] & 16 == 0) c else c +% @as(u8, @truncate(13 * i));
                row.* = .{ .height = h, .ready = word[0] & 32 == 0 };
            }
            var batch = Batch{ .rows = model.rows[range.start..range.end] };
            state.install(try list.replace(&state.inner.items, range, &batch));
        },
        .jump => {
            state.scrollTo(.{ .item_ix = x, .offset_in_item = pixel(c) });
            model.anchor = .{ .row = x, .within = if (x == n) 0 else c };
            if (x != n) model.following = false;
        },
        .move => {
            const distance = (@as(Q, word[1]) - 128) * (1 + @as(Q, c % 64));
            state.scrollBy(pixel(distance));
            if (distance != 0) model.anchor = model.locate(@max(0, model.scrollY() + distance), false);
            if (distance < 0) model.following = false;
        },
        .scrollbar => {
            const target: Q = switch (a % 4) {
                0 => -@as(Q, c),
                1 => @as(Q, word[2]) * 128 + c,
                2 => model.extent(model.frozen orelse model.prefix(n)) - @as(Q, c % 7),
                else => model.prefix(x),
            };
            state.setOffsetFromScrollbar(.init(.ZERO, pixel(-target)));
            model.dragTo(target);
        },
        .drag => {
            if (a % 2 == 0) {
                state.scrollbarDragStarted();
                model.frozen = model.prefix(n);
            } else {
                state.scrollbarDragEnded();
                model.frozen = null;
            }
        },
        .viewport => {
            const view = View{ .height = @as(Q, word[1]) * 4, .top = word[2] % 17, .bottom = c % 17 };
            model.view = view;
            state.inner.last_bounds = g.Bounds(g.Pixels).init(.init(g.px(6), pixel(37)), .init(g.px(100), pixel(view.height)));
            state.inner.last_padding = .{ .left = g.px(3), .right = g.px(5), .top = pixel(view.top), .bottom = pixel(view.bottom) };
        },
        .estimate => {
            _ = try state.withUniformItemHeight(pixel(c));
            model.hint = c;
            for (model.rows[0..n]) |*row| {
                if (row.height == null) row.height = c;
            }
        },
        .invalidate => {
            if (word[0] & 16 == 0) {
                try state.remeasureItems(range);
                for (model.rows[range.start..range.end]) |*row| row.ready = false;
            } else {
                try state.remeasure();
                for (model.rows[0..n]) |*row| row.ready = false;
            }
        },
        .resize => {
            try state.invalidateWidth();
            @memset(model.rows[0..n], .{ .height = model.hint });
        },
        .follow => switch (a % 3) {
            0 => {
                state.setFollowMode(.tail);
                model.following = true;
                model.tail_enabled = true;
                model.anchor = .{ .row = n };
            },
            1 => {
                state.pauseFollowingTail();
                model.following = false;
            },
            else => {
                state.setFollowMode(.normal);
                model.following = false;
                model.tail_enabled = false;
            },
        },
        .reveal => {
            state.scrollToRevealItem(x);
            model.reveal(x);
        },
        .reset => {
            const count = a % (max_rows + 1);
            const hint: ?Q = if (b % 2 == 0) null else c;
            if (hint) |h| try state.resetWithUniformHeight(count, pixel(h)) else try state.reset(count);
            model.count = count;
            model.hint = hint;
            model.frozen = null;
            model.anchor = null;
            @memset(model.rows[0..count], .{ .height = hint });
        },
        .invalid_range => {
            const bad = if (a % 2 == 0) list.RowRange{ .start = 0, .end = n + 1 } else list.RowRange{ .start = x + 1, .end = x };
            if (state.splice(bad, c)) |_| return error.ListAcceptedBadSplice else |err| if (err != error.InvalidRowRange) return err;
            if (state.remeasureItems(bad)) |_| return error.ListAcceptedBadRemeasure else |err| if (err != error.InvalidRowRange) return err;
        },
        .end => {
            state.scrollToEnd();
            model.anchor = .{ .row = n };
        },
    }
}

/// Raw bytes, with no length prefix. Bit 7 of the first byte selects bottom
/// alignment and bits 0..6 are the initial row count. Each remaining group
/// of four bytes is [opcode + flags, a, b, c]. A short final group is
/// zero-padded, so deleting any suffix still leaves a replayable trace.
pub fn replay(input: []const u8) !void {
    if (input.len > trace_limit) return error.TraceTooLong;
    const builtin = @import("builtin");
    const allocator = if (builtin.is_test) std.testing.allocator else if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    try run(allocator, input);
}

fn run(allocator: std.mem.Allocator, input: []const u8) !void {
    const header = if (input.len != 0) input[0] else 0;
    var model = Flat{ .count = header & 127, .bottom = header & 128 != 0 };
    var state = try State.init(allocator, model.count, if (model.bottom) .bottom else .top, .ZERO);
    defer state.deinit();
    var other = state.clone();
    defer other.deinit();
    try model.check(state, 0);

    var offset: usize = 1;
    while (offset < input.len) {
        var word: [4]u8 = @splat(0);
        const len = @min(word.len, input.len - offset);
        @memcpy(word[0..len], input[offset..][0..len]);
        errdefer std.debug.print("scroll replay failed at byte {d}, prefix {x}\n", .{ offset, input[0 .. offset + len] });
        // Mutate through either shared handle, then read through the other.
        // Some edits also keep an immutable pre-edit tree alive.
        const reverse = word[0] & 64 != 0;
        const writer = if (reverse) state else other;
        if (word[0] & 128 != 0) {
            const before = model;
            var snapshot = state.inner.items.clone();
            defer snapshot.deinit();
            try step(writer, &model, word);
            try before.checkTree(&snapshot);
        } else try step(writer, &model, word);
        try model.check(if (reverse) other else state, word[1]);
        offset += len;
    }
}

// Exact boundaries, zero-height runs, provisional measurements, then split
// and replace a range straddling the current anchor.
const boundaries = "\x24" ++
    "\x06\x19\x03\x02" ++ "\x87\x00\x00\x14" ++ "\x11\x00\x24\x14" ++
    "\x81\x04\x0c\x00" ++ "\x21\x0c\x10\x28" ++ "\x42\x04\x00\x00" ++
    "\x03\x81\x00\x00" ++ "\x80\x0b\x0e\x06" ++ "\x08\x04\x14\x00" ++
    "\x0b\x10\x00\x00" ++ "\x18\x00\x00\x00" ++ "\x09\x00\x00\x00";
// Freeze scrollbar extent, grow a bottom-aligned list while dragging,
// check both sides of the one-pixel re-engagement boundary, then reset.
const drag_tail = "\xc0" ++
    "\x06\x1e\x00\x00" ++ "\x07\x00\x00\x1f" ++ "\x0a\x00\x00\x00" ++
    "\x05\x00\x00\x00" ++ "\x8e\x00\x0f\x00" ++ "\x44\x02\x00\x05" ++
    "\x04\x02\x00\x04" ++ "\x05\x01\x00\x00" ++ "\x0a\x01\x00\x00" ++
    "\x8c\x00\x00\x00" ++ "\x0d\x00\x00\xff" ++ "\x03\x80\x00\x00";
// All sizes unknown, then a known suffix, a zero-height viewport, repeated
// navigation and an invalid edit through a second handle.
const unknown = "\x7f" ++
    "\x06\x00\x07\x06" ++ "\x91\x50\x7f\x00" ++ "\x0b\x58\x00\x00" ++
    "\x4b\x58\x00\x00" ++ "\x0f\x00\x00\x00" ++ "\x03\x7f\x00\x00" ++
    "\xcd\x01\x00\x05" ++ "\x80\x00\x7f\x00" ++ "\x0c\x23\x01\x03";

test "verification scroll reveal aligns the bottom then clamps an oversized row to the top inset" {
    const padding = g.Edges(g.Pixels){ .top = g.px(0.75), .bottom = g.px(0.5) };
    try std.testing.expectEqual(@as(f32, -18.75), list.revealOffset(5, 25, padding));
    try std.testing.expectEqual(@as(f32, 0.75), list.revealOffset(50, 25, padding));
}

test "verification scroll fixed traces, truncated tails and deterministic transitions" {
    for ([_][]const u8{ "", boundaries, drag_tail, unknown }) |bytes| try replay(bytes);
    for (0..4) |tail| try replay(boundaries[0 .. boundaries.len - tail]);
    var prng = std.Random.DefaultPrng.init(0xd69f_1b8e_ca72_40a5);
    for (0..48) |_| {
        var bytes: [trace_limit]u8 = undefined;
        prng.random().bytes(&bytes);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try run(arena.allocator(), &bytes);
    }
}

fn fuzzScroll(_: void, smith: *std.testing.Smith) !void {
    var bytes: [trace_limit]u8 = undefined;
    const len = smith.slice(&bytes);
    try replay(bytes[0..len]);
}

test "verification scroll fuzz against a flat list" {
    // Smith.slice consumes a little-endian u32 before the payload and
    // clamps it to the remaining input size. replay takes just the payload.
    const remaining = "\xff\xff\xff\xff";
    try std.testing.fuzz({}, fuzzScroll, .{ .corpus = &.{
        remaining ++ boundaries,
        remaining ++ drag_tail,
        remaining ++ unknown,
    } });
}
