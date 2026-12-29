//! Persistent count/height index and logical scroll anchors. An item may
//! contribute an estimate while remaining unavailable for bounds queries.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("../geometry.zig");
const st = @import("../sum_tree.zig");
const App = @import("../app.zig").App;
const Focus = @import("../focus.zig").FocusHandle;
const cb = @import("../div/callback.zig");
const P = g.Pixels;
const px = g.px;
const Size = g.Size(P);
const Point = g.Point(P);
const Bounds = g.Bounds(P);
const Padding = g.Edges(P);
pub const RowRange = @import("../div/scroll.zig").RowRange;

pub const ListAlignment = enum { top, bottom };
pub const FollowMode = enum { normal, tail };
pub const ListSizingBehavior = enum { infer, auto };
pub const ListHorizontalSizingBehavior = enum { fit_list, unconstrained };
pub const ListMeasuringBehavior = union(enum) {
    visible,
    /// True when all rows have stable measurements.
    measure: bool,

    pub fn reset(self: *ListMeasuringBehavior) void {
        if (self.* == .measure) self.measure = false;
    }
};
pub const ListOffset = struct {
    item_ix: usize = 0,
    offset_in_item: P = .ZERO,
};
pub const ListScrollEvent = struct {
    /// Half-open range in list order.
    visible_range: RowRange,
    /// Total number of list items.
    count: usize,
    is_scrolled: bool,
    is_following_tail: bool,
};

pub const Follow = enum { normal, paused, following };
pub const Anchor = struct {
    position: ListOffset,
    pending: ?union(enum) {
        absolute: P,
        proportional: f32,
        reveal: P,
    } = null,
    provisional: bool = false,
    pending_end: bool = false,
};

pub const Summary = ItemSummary;
const ItemSummary = struct {
    count: usize = 0,
    height: f32 = 0,
    has_focus_handles: bool = false,
    has_unknown_height: bool = false,
    has_known_height: bool = false,

    pub fn zero() Summary {
        return .{};
    }
    pub fn addSummary(self: *Summary, part: *const Summary) void {
        self.count += part.count;
        self.height += part.height;
        self.has_focus_handles = self.has_focus_handles or part.has_focus_handles;
        self.has_unknown_height = self.has_unknown_height or part.has_unknown_height;
        self.has_known_height = self.has_known_height or part.has_known_height;
    }
};

pub const Count = struct {
    index: usize,
    pub fn cmp(self: Count, pos: *const Summary) std.math.Order {
        return std.math.order(self.index, pos.count);
    }
};
const Height = struct {
    value: f32,
    pub fn cmp(self: Height, pos: *const Summary) std.math.Order {
        return std.math.order(self.value, pos.height);
    }
};

pub const Row = struct {
    hint: ?Size = null,
    measured: bool = false,
    focus: ?Focus = null,

    pub const Summary = ItemSummary;
    pub const summary_borrows_item = false;
    pub fn summary(self: *const Row) @This().Summary {
        return .{
            .count = 1,
            .height = if (self.hint) |s| s.height.value else 0,
            .has_focus_handles = self.focus != null,
            .has_unknown_height = self.hint == null,
            .has_known_height = self.hint != null,
        };
    }
    pub fn cloneItem(self: *const Row, _: Allocator) Allocator.Error!Row {
        var copy = self.*;
        if (self.focus) |h| copy.focus = h.clone();
        return copy;
    }
    pub fn deinitItem(self: *Row, _: Allocator) void {
        if (self.focus) |*h| h.deinit();
    }
    pub fn size(self: Row) ?Size {
        return if (self.measured) self.hint else null;
    }
    /// Temporary borrowed item. Tree construction retains the handle.
    pub fn withMeasurement(self: Row, result: Size, ready: bool) Row {
        return .{ .focus = self.focus, .hint = result, .measured = ready };
    }
    pub fn containsFocused(self: Row, window: anytype) bool {
        const handle = self.focus orelse return false;
        return handle.containsFocused(&window.focus_state, &window.rendered_frame.dispatch_tree);
    }
};

pub const Tree = st.SumTree(Row);
const NewRows = struct {
    count: usize,
    index: usize = 0,
    height: ?P,
    handles: ?[]const ?Focus = null,

    pub fn next(self: *NewRows) ?Row {
        if (self.index == self.count) return null;
        defer self.index += 1;
        return .{ .hint = hint(self.height), .focus = if (self.handles) |h| h[self.index] else null };
    }
};
fn hint(height: ?P) ?Size {
    return if (height) |h| .init(.ZERO, h) else null;
}
fn newRows(a: Allocator, count: usize, height: ?P) !Tree {
    // A persistent tree can share repeated runs. Build powers of two
    // from the same immutable branches and append the set bits of count.
    // This also keeps a width change cheap for a very long list whose
    // unmeasured rows all have the same (possibly absent) hint.
    var result = try Tree.init(a, {});
    errdefer result.deinit();
    if (count == 0) return result;
    var run = try Tree.fromItem(a, .{ .hint = hint(height) }, {});
    defer run.deinit();
    var n = count;
    while (true) {
        if (n & 1 != 0) try result.append(&run, {});
        n >>= 1;
        if (n == 0) break;
        try run.append(&run, {});
    }
    return result;
}
pub fn replace(tree: *const Tree, range: RowRange, input: anytype) !Tree {
    var cursor = tree.cursor(Summary, {});
    var result = try cursor.slice(Count{ .index = range.start }, .right);
    errdefer result.deinit();
    _ = cursor.seekForward(Count{ .index = range.end }, .right);
    if (@TypeOf(input) == *Tree) {
        try result.append(input, {});
    } else try result.extend(input, {});
    try cursor.appendSuffix(&result);
    return result;
}

pub fn revealOffset(height: f32, viewport: f32, padding: Padding) f32 {
    return @min(padding.top.value + height + padding.bottom.value - viewport, padding.top.value);
}
fn fraction(offset: P, height: P) f32 {
    return if (height.value > 0) std.math.clamp(offset.value / height.value, 0, 1) else 0;
}

/// Intrusive shared state. Each clone, including those retained by a painted
/// listener, owns a reference. All operations run on the UI thread.
pub fn ListState(comptime W: type) type {
    const ScrollHandler = cb.Callback(struct { *const ListScrollEvent, *W, *App }, void);
    const Readiness = cb.Callback(struct { usize, *App }, bool);
    return struct {
        const Self = @This();
        const Inner = struct {
            allocator: Allocator,
            refs: usize = 1,
            items: Tree,
            last_bounds: ?Bounds = null,
            last_padding: ?Padding = null,
            anchor: ?Anchor = null,
            alignment: ListAlignment,
            overdraw: P,
            was_reset: bool = false,
            scroll_handler: ?ScrollHandler = null,
            drag_height: ?P = null,
            measuring: ListMeasuringBehavior = .visible,
            readiness: ?Readiness = null,
            follow: Follow = .normal,
            height_hint: ?P = null,
            measuring_rows: bool = false,
        };
        inner: *Inner,

        pub fn init(a: Allocator, count: usize, alignment: ListAlignment, overdraw: P) !Self {
            const inner = try a.create(Inner);
            errdefer a.destroy(inner);
            inner.* = .{ .allocator = a, .items = try newRows(a, count, null), .alignment = alignment, .overdraw = overdraw };
            return .{ .inner = inner };
        }
        pub fn clone(self: Self) Self {
            self.inner.refs += 1;
            return self;
        }
        pub fn deinit(self: *Self) void {
            const s = self.inner;
            self.* = undefined;
            s.refs -= 1;
            if (s.refs != 0) return;
            s.items.deinit();
            if (s.scroll_handler) |*handler| handler.deinit();
            if (s.readiness) |*handler| handler.deinit();
            s.allocator.destroy(s);
        }

        /// During measurement, row pointers and cursors borrow the tree.
        /// A renderer must defer changes to its own list until after layout.
        fn checkMutable(self: Self) void {
            if (self.inner.measuring_rows) @panic("cannot mutate a list from its own layout callback");
        }
        pub fn beginLayout(self: Self) void {
            self.checkMutable();
            self.inner.measuring_rows = true;
        }
        pub fn endLayout(self: Self) void {
            self.inner.measuring_rows = false;
        }

        pub fn install(self: Self, next: Tree) void {
            self.inner.items.deinit();
            self.inner.items = next;
        }
        pub fn itemCount(self: Self) usize {
            return self.inner.items.summary().count;
        }
        pub fn measureAll(self: Self) Self {
            self.checkMutable();
            self.inner.measuring = .{ .measure = false };
            return self;
        }

        const Rebuild = struct {
            iter: Tree.Iter,
            height: ?P,
            invalidate: bool,
            pub fn next(it: *@This()) ?Row {
                const row = it.iter.next() orelse return null;
                if (it.invalidate) return .{ .focus = row.focus, .hint = hint(it.height) };
                if (row.hint != null) return row.*;
                return .{ .focus = row.focus, .hint = hint(it.height) };
            }
        };
        /// Estimates only unknown heights. A width change and future splices
        /// use this hint again until it is replaced or cleared by reset.
        pub fn withUniformItemHeight(self: Self, height: P) !Self {
            self.checkMutable();
            const s = self.inner;
            const summary = s.items.summary();
            if (summary.has_unknown_height) {
                if (!summary.has_known_height and !summary.has_focus_handles) {
                    self.install(try newRows(s.allocator, summary.count, height));
                } else {
                    var rebuild = Rebuild{ .iter = s.items.iter(), .height = height, .invalidate = false };
                    self.install(try .fromIter(s.allocator, &rebuild, {}));
                }
            }
            self.inner.height_hint = height;
            return self;
        }
        pub fn invalidateWidth(self: Self) !void {
            const s = self.inner;
            if (!s.items.summary().has_focus_handles) {
                self.install(try newRows(s.allocator, self.itemCount(), s.height_hint));
            } else {
                var rebuild = Rebuild{ .iter = s.items.iter(), .height = s.height_hint, .invalidate = true };
                self.install(try .fromIter(s.allocator, &rebuild, {}));
            }
            s.measuring.reset();
        }
        pub fn reset(self: Self, count: usize) !void {
            try self.resetWithHint(count, null);
        }
        pub fn resetWithUniformHeight(self: Self, count: usize, height: P) !void {
            try self.resetWithHint(count, height);
        }
        fn resetWithHint(self: Self, count: usize, height: ?P) !void {
            self.checkMutable();
            const s = self.inner;
            self.install(try newRows(s.allocator, count, height));
            s.was_reset = true;
            s.measuring.reset();
            s.anchor = null;
            s.drag_height = null;
            s.height_hint = height;
        }

        /// Invalidate every measurement and scale the offset inside the
        /// anchor row proportionally when its final height becomes available.
        pub fn remeasure(self: Self) !void {
            try self.invalidate(.{ .start = 0, .end = self.itemCount() }, true);
        }
        /// Invalidate a half-open range. Preserve absolute offset in pixels.
        pub fn remeasureItems(self: Self, range: RowRange) !void {
            try self.invalidate(range, false);
        }
        fn validate(self: Self, range: RowRange) !void {
            if (range.start > range.end or range.end > self.itemCount()) return error.InvalidRowRange;
        }
        fn invalidate(self: Self, range: RowRange, proportional: bool) !void {
            self.checkMutable();
            try self.validate(range);
            const s = self.inner;
            var anchor = s.anchor;
            if (anchor) |*a| {
                const pos = a.position;
                if (range.start <= pos.item_ix and pos.item_ix < range.end) {
                    if (!proportional) {
                        a.pending = .{ .absolute = pos.offset_in_item };
                    } else if (self.at(pos.item_ix).item.?.size()) |size| {
                        a.pending = .{ .proportional = fraction(pos.offset_in_item, size.height) };
                    }
                }
            }
            const Invalidated = struct {
                cursor: Tree.Cursor(Summary),
                end: usize,
                pub fn next(it: *@This()) ?Row {
                    if (it.cursor.start().count >= it.end) return null;
                    var row = it.cursor.nextValue().?.*;
                    row.measured = false;
                    return row;
                }
            };
            var invalidated = Invalidated{ .cursor = s.items.cursor(Summary, {}), .end = range.end };
            _ = invalidated.cursor.seek(Count{ .index = range.start }, .right);
            self.install(try replace(&s.items, range, &invalidated));
            s.anchor = anchor;
            s.measuring.reset();
        }
        pub fn splice(self: Self, range: RowRange, count: usize) !void {
            try self.spliceRows(range, count, null);
        }
        /// Each non-null handle is cloned. A focused row stays in the element
        /// tree even after scrolling outside the visible range.
        pub fn spliceFocusable(self: Self, range: RowRange, handles: []const ?Focus) !void {
            try self.spliceRows(range, handles.len, handles);
        }
        fn spliceRows(self: Self, range: RowRange, count: usize, handles: ?[]const ?Focus) !void {
            self.checkMutable();
            try self.validate(range);
            const s = self.inner;
            if (handles) |values| {
                var replacements = NewRows{ .count = count, .height = s.height_hint, .handles = values };
                self.install(try replace(&s.items, range, &replacements));
            } else {
                var replacements = try newRows(s.allocator, count, s.height_hint);
                defer replacements.deinit();
                self.install(try replace(&s.items, range, &replacements));
            }
            if (s.anchor) |*a| {
                const ix = a.position.item_ix;
                if (a.provisional and range.start <= ix) {
                    a.provisional = false;
                    a.pending = null;
                }
                if (range.start <= ix and ix < range.end) {
                    a.position = .{ .item_ix = range.start };
                    a.pending = null;
                } else if (range.end <= ix) {
                    a.position.item_ix = ix - (range.end - range.start) + count;
                }
            }
        }
        pub fn setScrollHandler(self: Self, handler: anytype) !void {
            const s = self.inner;
            cb.replace(s.allocator, &s.scroll_handler, try ScrollHandler.init(s.allocator, handler));
        }
        pub fn setItemMeasurementReadiness(self: Self, ready: anytype) !void {
            const s = self.inner;
            cb.replace(s.allocator, &s.readiness, try Readiness.init(s.allocator, ready));
        }
        pub fn isReady(self: Self, index: usize, cx: *App) !bool {
            return if (self.inner.readiness) |ready| ready.call(.{ index, cx }) else true;
        }

        fn at(self: Self, index: usize) Tree.Match(Summary) {
            return self.inner.items.find(Summary, {}, Count{ .index = index }, .right);
        }
        fn scrollTop(self: Self, top: ListOffset) f32 {
            return self.at(top.item_ix).start.height + top.offset_in_item.value;
        }
        fn offsetAt(self: Self, y: f32) ListOffset {
            const start = self.inner.items.find(Summary, {}, Height{ .value = y }, .right).start;
            return .{ .item_ix = start.count, .offset_in_item = px(y - start.height) };
        }
        pub fn logicalScrollTop(self: Self) ListOffset {
            return if (self.inner.anchor) |a| a.position else .{
                .item_ix = if (self.inner.alignment == .top) 0 else self.itemCount(),
            };
        }
        fn setAnchor(self: Self, position: ListOffset) void {
            const s = self.inner;
            var next = Anchor{ .position = position };
            if (s.anchor) |a| {
                if (position.item_ix < self.itemCount()) {
                    if (a.pending) |pending| switch (pending) {
                        .reveal => {},
                        .absolute => next.pending = .{ .absolute = position.offset_in_item },
                        .proportional => {
                            if (a.provisional) {
                                next.pending = .{ .absolute = position.offset_in_item };
                            } else if (self.at(position.item_ix).item.?.hint) |size| {
                                if (size.height.value > 0) next.pending = .{ .proportional = fraction(position.offset_in_item, size.height) };
                            }
                        },
                    };
                }
            }
            s.anchor = next;
        }
        pub fn scrollBy(self: Self, distance: P) void {
            if (distance.value == 0) return;
            self.checkMutable();
            if (distance.value < 0) self.stopFollowing();
            const y = self.scrollTop(self.logicalScrollTop());
            self.setAnchor(self.offsetAt(@max(y + distance.value, 0)));
        }
        pub fn scrollTo(self: Self, top: ListOffset) void {
            self.checkMutable();
            if (top.item_ix >= self.itemCount()) return self.scrollToEnd();
            self.stopFollowing();
            self.setAnchor(top);
        }
        /// Anchor past the last item. Backfill walks from the end, including
        /// the bottom of the last row even when that row grows.
        pub fn scrollToEnd(self: Self) void {
            self.checkMutable();
            self.setAnchor(.{ .item_ix = self.itemCount() });
        }
        fn stopFollowing(self: Self) void {
            if (self.isFollowingTail()) self.inner.follow = .paused;
        }
        pub fn isFollowingTail(self: Self) bool {
            return self.inner.follow == .following;
        }
        pub fn setFollowMode(self: Self, mode: FollowMode) void {
            self.checkMutable();
            switch (mode) {
                .normal => {
                    self.pauseFollowingTail();
                    self.inner.follow = .normal;
                },
                .tail => {
                    self.inner.follow = .following;
                    self.scrollToEnd();
                },
            }
        }
        /// Keep the current position until the user reaches the end again.
        pub fn pauseFollowingTail(self: Self) void {
            self.checkMutable();
            if (self.isFollowingTail()) {
                if (self.inner.anchor) |*a| a.pending_end = false;
                self.stopFollowing();
            }
        }
        /// Reveal a row with minimal movement. Only inspect heights between
        /// the anchor/target viewport and the requested row, so a distant
        /// unmeasured prefix cannot invalidate an otherwise local jump.
        pub fn scrollToRevealItem(self: Self, ix: usize) void {
            self.checkMutable();
            const s = self.inner;
            if (ix >= self.itemCount()) return self.scrollToEnd();
            self.stopFollowing();
            const top = self.logicalScrollTop();
            if (top.item_ix == ix) {
                if (s.anchor) |a| {
                    if (a.pending) |p| if (p == .reveal) return;
                }
            }
            var position = ListOffset{ .item_ix = ix };
            var space_above: ?P = .ZERO;
            if (ix > top.item_ix) {
                if (s.last_bounds) |bounds| {
                    const row = self.at(ix);
                    const size = row.item.?.hint;
                    const item_height = if (size) |v| v.height.value else 0;
                    const goal = @max(row.start.height + revealOffset(item_height, bounds.size.height.value, s.last_padding orelse .{}), 0);
                    const start = s.items.find(Summary, {}, Height{ .value = goal }, .left).start;
                    var cursor = s.items.cursor(Summary, {});
                    _ = cursor.seek(Count{ .index = std.math.clamp(start.count, top.item_ix, ix) }, .right);
                    const span = cursor.summary(Summary, Count{ .index = ix }, .right);
                    if (!span.has_unknown_height) {
                        if (size != null) {
                            const offset = goal - start.height;
                            position = if (start.count > top.item_ix or
                                (start.count == top.item_ix and offset > top.offset_in_item.value))
                                .{ .item_ix = start.count, .offset_in_item = px(offset) }
                            else
                                top;
                            space_above = null;
                        } else space_above = px(@max(row.start.height - self.scrollTop(top), 0));
                    }
                }
            }
            self.setAnchor(position);
            if (space_above) |space| s.anchor.?.pending = .{ .reveal = space };
        }

        pub fn viewportBounds(self: Self) Bounds {
            return self.inner.last_bounds orelse .{};
        }
        pub fn boundsForItem(self: Self, ix: usize) ?Bounds {
            const top = self.logicalScrollTop();
            if (ix < top.item_ix) return null;
            const row = self.at(ix);
            const size = (row.item orelse return null).size() orelse return null;
            const bounds = self.viewportBounds();
            const padding = self.inner.last_padding orelse Padding{};
            const y = bounds.top().value + row.start.height - self.scrollTop(top);
            return .fromCorners(.init(px(bounds.left().value + padding.left.value), px(y)), .init(px(bounds.right().value - padding.right.value), px(y + size.height.value)));
        }
        pub fn itemIsAboveViewport(self: Self, ix: usize) ?bool {
            const bounds = self.inner.last_bounds orelse return null;
            if (ix < self.logicalScrollTop().item_ix) return true;
            return (self.boundsForItem(ix) orelse return null).bottom().value <= bounds.top().value;
        }
        pub fn itemIsBelowViewport(self: Self, ix: usize) ?bool {
            const bounds = self.inner.last_bounds orelse return null;
            if (ix < self.logicalScrollTop().item_ix) return false;
            return (self.boundsForItem(ix) orelse return null).top().value >= bounds.bottom().value;
        }
        fn maximum(self: Self, content: f32, viewport: f32) f32 {
            const padding = self.inner.last_padding orelse Padding{};
            return @max(content + padding.top.value + padding.bottom.value - viewport, 0);
        }
        pub fn isScrolledToEnd(self: Self) ?bool {
            const bounds = self.inner.last_bounds orelse return null;
            const summary = self.inner.items.summary();
            if (summary.has_unknown_height) return null;
            const max = self.maximum(summary.height, bounds.size.height.value);
            if (max <= 0) return null;
            return self.scrollTop(self.logicalScrollTop()) >= max;
        }

        /// Freeze the scrollbar extent during a drag as overdraw is measured.
        pub fn scrollbarDragStarted(self: Self) void {
            self.inner.drag_height = px(self.inner.items.summary().height);
        }
        pub fn scrollbarDragEnded(self: Self) void {
            self.inner.drag_height = null;
        }
        pub fn isScrollbarDragging(self: Self) bool {
            return self.inner.drag_height != null;
        }
        pub fn maxOffsetForScrollbar(self: Self) Point {
            const extent = self.inner.drag_height orelse px(self.inner.items.summary().height);
            return .init(.ZERO, px(self.maximum(extent.value, self.viewportBounds().size.height.value)));
        }
        pub fn scrollPxOffsetForScrollbar(self: Self) Point {
            const s = self.inner;
            const y = if (s.anchor == null and s.alignment == .bottom) self.maxOffsetForScrollbar().y.value else self.scrollTop(self.logicalScrollTop());
            return .init(.ZERO, px(-y));
        }
        pub fn setOffsetFromScrollbar(self: Self, offset: Point) void {
            self.checkMutable();
            const s = self.inner;
            if (s.last_bounds == null) return;
            const max = self.maxOffsetForScrollbar().y.value;
            const y = std.math.clamp(-offset.y.value, 0, max);
            if (max > 0 and y >= @max(max - 1, 0) and s.follow != .normal) {
                s.follow = .following;
                self.scrollToEnd();
                return;
            }
            self.stopFollowing();
            if (s.alignment == .bottom and y == max) {
                s.anchor = null;
            } else self.setAnchor(self.offsetAt(y));
        }
        fn visibleRange(self: Self, height: P, top: ListOffset) RowRange {
            var cursor = self.inner.items.cursor(Summary, {});
            _ = cursor.seek(Count{ .index = top.item_ix }, .right);
            const y = cursor.start().height + top.offset_in_item.value;
            _ = cursor.seekForward(Height{ .value = y + height.value }, .left);
            return .{ .start = top.item_ix, .end = cursor.start().count + @as(usize, @intFromBool(cursor.item() != null)) };
        }
        /// The listener owns a mutable top for the whole frame, so multiple
        /// wheel events before the next draw are applied in order.
        pub fn scroll(self: Self, top: *ListOffset, height: P, delta: P, view: @import("../entity.zig").EntityId, window: *W, cx: *App) !void {
            const s = self.inner;
            if (s.was_reset or delta.value == 0) return;
            self.checkMutable();
            const max = self.maximum(s.items.summary().height, height.value);
            const y = std.math.clamp(self.scrollTop(top.*) - delta.value, 0, max);
            top.* = self.offsetAt(y);
            if (s.alignment == .bottom and y == max) {
                s.anchor = null;
            } else self.setAnchor(top.*);
            if (delta.value > 0) self.stopFollowing();
            defer cx.notify(view);
            if (s.scroll_handler) |handler| {
                const event = ListScrollEvent{ .visible_range = self.visibleRange(height, top.*), .count = self.itemCount(), .is_scrolled = s.anchor != null, .is_following_tail = self.isFollowingTail() };
                try handler.call(.{ &event, window, cx });
            }
        }
    };
}
