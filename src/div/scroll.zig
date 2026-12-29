//! Scroll state and geometry shared by divs and lists. Use a double precision
//! logical offset so a fractional wheel movement can advance a very long list.
const std = @import("std");
const g = @import("../geometry.zig");
const input = @import("../interactive.zig");
const gestures = @import("../gestures.zig");
const styles = @import("../style.zig");
const App = @import("../app.zig").App;
const Allocator = std.mem.Allocator;
const Pixels = g.Pixels;
const Precise = g.PrecisePixels;
const Point = g.Point(Pixels);
const Size = g.Size(Pixels);
const Bounds = g.Bounds(Pixels);
const Position = g.Point(Precise);
const PreciseBounds = g.Bounds(Precise);
const Overflow = g.Point(styles.Overflow);
const px = g.px;

pub const LogicalPosition = struct { index: usize = 0, distance: Pixels = .ZERO };
pub const RowRange = struct { start: usize, end: usize };

fn rowIndex(n: f64) usize {
    if (!(n > 0)) return 0;
    if (n >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
    return @intFromFloat(n);
}

/// Compact equivalent of a vector of evenly spaced child rectangles.
pub const UniformChildBounds = struct {
    first: Bounds,
    count: usize,
    padding_top: Pixels,
    viewport_height: Pixels,
    flipped: bool = false,

    pub fn init(first: Bounds, count: usize, padding_top: Pixels, viewport_height: Pixels, flipped: bool) UniformChildBounds {
        return .{ .first = first, .count = count, .padding_top = padding_top, .viewport_height = viewport_height, .flipped = flipped };
    }

    pub fn visibleRows(self: UniformChildBounds, offset: Precise) RowRange {
        const height: f64 = self.first.size.height.value;
        if (!(height > 0)) return .{ .start = 0, .end = 0 };
        const top = -offset.value;
        return .{
            .start = rowIndex(@floor((top - self.padding_top.value) / height)),
            .end = @min(self.count, rowIndex(@ceil((top + self.viewport_height.value) / height))),
        };
    }

    fn flipIndex(self: UniformChildBounds, index: usize) usize {
        return if (self.flipped) self.count - 1 - index else index;
    }
};

const Children = union(enum) {
    explicit: []Bounds,
    uniform: UniformChildBounds,

    fn len(self: Children) usize {
        return switch (self) {
            .explicit => |children| children.len,
            .uniform => |children| children.count,
        };
    }
    fn get(self: Children, index: usize) ?PreciseBounds {
        if (index >= self.len()) return null;
        switch (self) {
            .explicit => |children| return children[index].map(Precise.from),
            .uniform => |children| {
                var rect = children.first.map(Precise.from);
                rect.origin.y = rect.origin.y.add(rect.size.height.mul(children.flipIndex(index)));
                return rect;
            },
        }
    }
    fn deinit(self: Children, allocator: Allocator) void {
        if (self == .explicit) allocator.free(self.explicit);
    }
};

const Edge = enum {
    top,
    bottom,
    fn position(self: Edge, rect: Bounds) f64 {
        const value: f64 = rect.origin.y.value;
        return if (self == .top) value else value + rect.size.height.value;
    }
};

const ActiveItem = struct { index: usize, align_top: bool = false };

/// Binary-search two monotonic edge sequences. Rows with no height in
/// between real rows never become the first or last visible item.
fn partition(children: []const Bounds, edge: Edge, boundary: f64) usize {
    var lo: usize = 0;
    var hi = children.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const y = edge.position(children[mid]);
        if (y < boundary or (edge == .bottom and y == boundary)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

const State = struct {
    allocator: Allocator,
    refs: usize = 1,
    offset: Position = .{},
    ongoing: gestures.OngoingScroll = .{},
    bounds: Bounds = .{},
    maximum: Position = .{},
    children: Children = .{ .explicit = &.{} },
    scroll_to_bottom: bool = false,
    overflow: Overflow = .{},
    active: ?ActiveItem = null,

    fn logicalPosition(self: *const State, edge: Edge) LogicalPosition {
        const viewport = edge.position(self.bounds);
        const offset = self.offset.y.value;
        switch (self.children) {
            .explicit => |children| {
                var start = partition(children, .bottom, Edge.top.position(self.bounds) - offset);
                var end = partition(children, .top, Edge.bottom.position(self.bounds) - offset);
                while (start < end) {
                    const index = if (edge == .top) start else end - 1;
                    if (!children[index].size.height.isZero()) {
                        return .{ .index = index, .distance = .from(edge.position(children[index]) + offset - viewport) };
                    }
                    if (edge == .top) start += 1 else end -= 1;
                }
                return .{};
            },
            .uniform => |children| {
                const rows = children.visibleRows(self.offset.y);
                if (rows.end <= rows.start) return .{};
                const row = if (edge == .top) rows.start else rows.end - 1;
                const boundary = if (edge == .top) row else rows.end;
                const y = @as(f64, children.first.size.height.value) * @as(f64, @floatFromInt(boundary)) + offset;
                return .{ .index = children.flipIndex(row), .distance = .from(Edge.top.position(children.first) - viewport + y) };
            },
        }
    }

    fn reveal(self: *State) void {
        const active = self.active orelse return;
        const item = self.children.get(active.index) orelse return;
        self.active = null;
        const viewport = self.bounds.map(Precise.from);
        if (active.align_top) {
            self.offset.y = viewport.top().sub(item.top());
        } else if (self.overflow.y == .scroll) {
            self.offset.y = revealAxis(self.offset.y, item.top(), item.size.height, viewport.top(), viewport.size.height);
        }
        if (self.overflow.x == .scroll) {
            self.offset.x = revealAxis(self.offset.x, item.left(), item.size.width, viewport.left(), viewport.size.width);
        }
    }

    fn revealAxis(offset: Precise, start: Precise, extent: Precise, origin: Precise, viewport: Precise) Precise {
        if (extent.value > viewport.value or start.value + offset.value < origin.value) return origin.sub(start);
        if (start.value + extent.value + offset.value > origin.value + viewport.value) return origin.add(viewport).sub(start.add(extent));
        return offset;
    }
};

fn scrollExtent(content: Pixels, padding: Pixels, viewport: Pixels) Precise {
    return Precise.from(content).add(.from(padding)).sub(.from(viewport)).roundToHundredth().max(.ZERO);
}

/// The listener captures these values at paint. Movement on an inactive
/// axis leaves an explicit, pending setOffset request untouched.
pub const ScrollSettings = struct {
    overflow: Overflow,
    viewport_size: Size,
    line_height: Pixels,
    allow_concurrent_scroll: bool = false,
    restrict_scroll_to_axis: bool = false,
    maximum: Position,
};

/// A main-thread shared handle. Retain with clone and release with deinit.
/// Offsets are non-positive after clamping, maximums are non-negative.
pub const ScrollHandle = struct {
    state: *State,

    pub fn init(a: Allocator) !ScrollHandle {
        const state = try a.create(State);
        state.* = .{ .allocator = a };
        return .{ .state = state };
    }

    pub fn clone(self: ScrollHandle) ScrollHandle {
        self.state.refs = std.math.add(usize, self.state.refs, 1) catch @panic("scroll handle reference count overflow");
        return self;
    }

    pub fn deinit(self: *ScrollHandle) void {
        const state = self.state;
        state.refs -= 1;
        if (state.refs == 0) {
            state.children.deinit(state.allocator);
            state.allocator.destroy(state);
        }
        self.* = undefined;
    }

    pub fn setChildren(self: ScrollHandle, children: []const Bounds) !void {
        if (self.state.children == .explicit and self.state.children.explicit.len == children.len) {
            @memcpy(self.state.children.explicit, children);
            return;
        }
        const copy = try self.state.allocator.dupe(Bounds, children);
        self.state.children.deinit(self.state.allocator);
        self.state.children = .{ .explicit = copy };
    }

    pub fn setUniformChildren(self: ScrollHandle, children: UniformChildBounds) void {
        self.state.children.deinit(self.state.allocator);
        self.state.children = .{ .uniform = children };
    }

    pub fn childrenCount(self: ScrollHandle) usize {
        return self.state.children.len();
    }
    pub fn offset(self: ScrollHandle) Point {
        return self.state.offset.map(Pixels.from);
    }
    pub fn preciseOffset(self: ScrollHandle) Position {
        return self.state.offset;
    }
    pub fn maxOffset(self: ScrollHandle) Point {
        return self.state.maximum.map(Pixels.from);
    }
    pub fn preciseMaxOffset(self: ScrollHandle) Position {
        return self.state.maximum;
    }
    pub fn bounds(self: ScrollHandle) Bounds {
        return self.state.bounds;
    }

    pub fn isScrolledToEnd(self: ScrollHandle) ?bool {
        const maximum = self.state.maximum.y.value;
        return if (maximum > 0) -self.state.offset.y.value >= maximum else null;
    }

    pub fn flipVerticalOffset(self: ScrollHandle) void {
        self.state.offset.y = self.state.maximum.y.neg().sub(self.state.offset.y);
    }

    pub fn topItem(self: ScrollHandle) usize {
        return self.logicalScrollTop().index;
    }
    pub fn bottomItem(self: ScrollHandle) usize {
        return self.logicalScrollBottom().index;
    }

    pub fn boundsForItem(self: ScrollHandle, index: usize) ?Bounds {
        return (self.state.children.get(index) orelse return null).map(Pixels.from);
    }

    /// Reveal the row with the least necessary movement. A missing row
    /// remains pending until a future layout contains it.
    pub fn scrollToItem(self: ScrollHandle, index: usize) void {
        self.state.active = .{ .index = index };
    }
    pub fn scrollToTopOfItem(self: ScrollHandle, index: usize) void {
        self.state.active = .{ .index = index, .align_top = true };
    }
    pub fn scrollToBottom(self: ScrollHandle) void {
        self.state.scroll_to_bottom = true;
    }
    pub fn setOffset(self: ScrollHandle, position: Point) void {
        self.state.offset = position.map(Precise.from);
    }
    pub fn setPreciseOffset(self: ScrollHandle, position: Position) void {
        self.state.offset = position;
    }
    pub fn logicalScrollTop(self: ScrollHandle) LogicalPosition {
        return self.state.logicalPosition(.top);
    }
    pub fn logicalScrollBottom(self: ScrollHandle) LogicalPosition {
        return self.state.logicalPosition(.bottom);
    }

    /// Pass the actual snapped layout padding. Percentages on vertical edges
    /// have already been resolved relative to the containing block's width.
    pub fn clamp(self: ScrollHandle, viewport: Bounds, content: Size, padding: g.Edges(Pixels), overflow: Overflow, uniform_max_y: ?Precise) Point {
        const state = self.state;
        state.overflow = overflow;
        state.bounds = viewport;
        state.reveal();
        const maximum = Position.init(
            scrollExtent(content.width, padding.left.add(padding.right), viewport.size.width),
            uniform_max_y orelse scrollExtent(content.height, padding.top.add(padding.bottom), viewport.size.height),
        );
        state.maximum = maximum;
        state.offset.x = state.offset.x.clamp(maximum.x.neg(), .ZERO);
        state.offset.y = if (state.scroll_to_bottom) maximum.y.neg() else state.offset.y.clamp(maximum.y.neg(), .ZERO);
        state.scroll_to_bottom = false;
        return self.offset();
    }

    /// True means the offset actually changed. At a boundary, leave the
    /// event available for the nearest scrollable ancestor.
    pub fn applyScroll(self: ScrollHandle, event: input.ScrollEvent, settings: ScrollSettings, now: std.Io.Timestamp) bool {
        const state = self.state;
        const old = state.offset;
        const size = settings.viewport_size;
        var delta = event.delta.pixelDelta(settings.line_height, size);
        if (settings.restrict_scroll_to_axis and event.delta.precise()) state.ongoing.filterAt(&delta, event.touch_phase, now);
        const redirected = if (event.delta == .pages)
            event.delta.pixelDelta(settings.line_height, .init(size.height, size.width))
        else
            delta;
        const x = settings.overflow.x == .scroll;
        const y = settings.overflow.y == .scroll;
        const redirect = !settings.restrict_scroll_to_axis;
        var dx: Pixels = if (!x) .ZERO else if (!delta.x.isZero()) delta.x else if (redirect and !y) redirected.y else .ZERO;
        var dy: Pixels = if (!y) .ZERO else if (!delta.y.isZero()) delta.y else if (redirect and !x) redirected.x else .ZERO;
        if (!settings.allow_concurrent_scroll and !dx.isZero() and !dy.isZero()) {
            if (@abs(dx.value) > @abs(dy.value)) dy = .ZERO else dx = .ZERO;
        }
        if (!dx.isZero()) state.offset.x = old.x.add(.from(dx)).clamp(settings.maximum.x.neg(), .ZERO);
        if (!dy.isZero()) state.offset.y = old.y.add(.from(dy)).clamp(settings.maximum.y.neg(), .ZERO);
        return !state.offset.eql(old);
    }
};

/// A nested target relative to one scrolling ancestor. The next-frame
/// callback uses the most recent layout, even if the subtree moved.
pub const ScrollAnchor = struct {
    state: *Anchor,
    const Anchor = struct { refs: usize = 1, handle: ScrollHandle, last_origin: Point = .{} };

    pub fn forHandle(handle: ScrollHandle) !ScrollAnchor {
        const state = try handle.state.allocator.create(Anchor);
        state.* = .{ .handle = handle.clone() };
        return .{ .state = state };
    }
    pub fn clone(self: ScrollAnchor) ScrollAnchor {
        self.state.refs = std.math.add(usize, self.state.refs, 1) catch @panic("scroll anchor reference count overflow");
        return self;
    }
    pub fn deinit(self: *ScrollAnchor) void {
        self.state.refs -= 1;
        if (self.state.refs == 0) {
            const a = self.state.handle.state.allocator;
            self.state.handle.deinit();
            a.destroy(self.state);
        }
        self.* = undefined;
    }
    pub fn update(self: ScrollAnchor, origin: Point, window: anytype) void {
        const offset = window.elementOffset();
        const ancestor = offset.sub(self.state.handle.offset());
        self.state.last_origin = origin.sub(window.pixelSnapPoint(offset)).add(window.pixelSnapPoint(ancestor));
    }
    pub fn apply(self: ScrollAnchor) void {
        self.state.handle.setOffset(self.state.handle.bounds().origin.sub(self.state.last_origin));
    }
    pub fn scrollTo(self: ScrollAnchor, window: anytype, _: *App) !void {
        const W = @TypeOf(window);
        const Next = struct {
            anchor: ScrollAnchor,
            pub fn call(action: *@This(), _: W, _: *App) void {
                action.anchor.apply();
            }
            pub fn deinit(action: *@This()) void {
                action.anchor.deinit();
            }
        };
        var next = Next{ .anchor = self.clone() };
        errdefer next.deinit();
        try window.onNextFrame(next);
    }
};

const t = std.testing;
fn box(x: f32, y: f32, width: f32, height: f32) Bounds {
    return g.bounds(g.point(px(x), px(y)), g.size(px(width), px(height)));
}

test "div scroll variable rows, fractional view and collapsed rows inside gaps" {
    var handle = try ScrollHandle.init(t.allocator);
    defer handle.deinit();
    var copy = handle.clone();
    defer copy.deinit();
    const viewport = box(0, 0, 30, 20);
    const overflow = Overflow.init(.hidden, .scroll);
    try handle.setChildren(&.{ box(0, 0, 30, 20), box(0, 20, 30, 0), box(0, 25, 30, 20), box(0, 45, 30, 10) });
    _ = copy.clamp(viewport, .init(px(30), px(55)), .{}, overflow, null);
    try t.expectEqual(0, handle.bottomItem());
    copy.setOffset(.init(.{}, px(-20)));
    try t.expectEqual(2, handle.topItem());
    try t.expectEqual(px(5), handle.logicalScrollTop().distance);
    try t.expectEqual(px(5), handle.logicalScrollBottom().distance);
    handle.setOffset(.init(.{}, px(-25.5)));
    try t.expectEqual(px(-0.5), handle.logicalScrollTop().distance);
    try t.expectEqual(3, handle.bottomItem());
    try t.expectEqual(px(9.5), handle.logicalScrollBottom().distance);
    try t.expectEqual(null, handle.boundsForItem(4));
    try t.expectEqual(4, handle.childrenCount());
    handle.scrollToBottom();
    _ = handle.clamp(viewport, .init(px(30), px(55)), .{}, overflow, null);
    try t.expect(handle.isScrolledToEnd().?);
    copy.flipVerticalOffset();
    try t.expectEqual(px(0), handle.offset().y);
    try handle.setChildren(&.{});
    _ = handle.clamp(viewport, .{}, .{ .left = px(12), .right = px(18) }, overflow, null);
    try t.expectEqual(null, handle.isScrolledToEnd());
    try t.expect(handle.maxOffset().isZero());
}

test "div scroll keeps missing requests, reveals minimal extent, oversized rows align top left" {
    var handle = try ScrollHandle.init(t.allocator);
    defer handle.deinit();
    const viewport = box(5, 15, 30, 30);
    const overflow = Overflow.init(.scroll, .scroll);
    handle.scrollToItem(1);
    _ = handle.clamp(viewport, .{}, .{}, overflow, null);
    try handle.setChildren(&.{ box(5, 15, 10, 10), box(55, 55, 10, 10), box(65, 65, 100, 100) });
    const size = g.size(px(160), px(160));
    try t.expectEqual(Point.init(px(-30), px(-20)), handle.clamp(viewport, size, .{}, overflow, null));
    handle.scrollToTopOfItem(1);
    try t.expectEqual(Point.init(px(-30), px(-40)), handle.clamp(viewport, size, .{}, overflow, null));
    handle.scrollToItem(2);
    try t.expectEqual(Point.init(px(-60), px(-50)), handle.clamp(viewport, size, .{}, overflow, null));
    try t.expectEqual(Point.init(px(0), px(0)), handle.clamp(viewport, .init(px(30.001), px(30)), .{}, overflow, null));
}

test "div scroll uniform and explicit rows agree and reversed order flips indices" {
    var h = try ScrollHandle.init(t.allocator);
    defer h.deinit();
    const first = box(0, 0, 20, 16);
    var rows: [25]Bounds = undefined;
    for (&rows, 0..) |*row, i| row.* = box(0, @floatFromInt(i * 16), 20, 16);
    const size = g.size(px(20), px(400));
    _ = h.clamp(box(0, 0, 20, 49), size, .{}, .init(.hidden, .scroll), null);
    for (0..45) |i| {
        h.setOffset(.init(.{}, px(-@as(f32, @floatFromInt(i * 7)))));
        try h.setChildren(&rows);
        const top = h.logicalScrollTop();
        const bottom = h.logicalScrollBottom();
        h.setUniformChildren(.init(first, 25, .{}, px(49), false));
        try t.expectEqual(top, h.logicalScrollTop());
        try t.expectEqual(bottom, h.logicalScrollBottom());
        h.setUniformChildren(.init(first, 25, .{}, px(49), true));
        try t.expectEqual(24 - top.index, h.topItem());
        try t.expectEqual(24 - bottom.index, h.bottomItem());
        try t.expectEqual(rows[0], h.boundsForItem(24).?);
    }
    h.setUniformChildren(.init(first, 50000000, .{}, px(49), false));
    h.setPreciseOffset(.init(.{}, .init(-600000001.75)));
    try t.expectEqual(px(-1.75), h.logicalScrollTop().distance);
    try t.expectEqual(37500000, h.topItem());
}

test "div scroll page redirection, gesture axis lock, stationary pending offset and bubbling" {
    var handle = try ScrollHandle.init(t.allocator);
    defer handle.deinit();
    var cfg = ScrollSettings{
        .overflow = .init(.scroll, .hidden),
        .viewport_size = .init(px(300), px(30)),
        .line_height = px(20),
        .maximum = .init(.init(2000), .init(2000)),
    };
    const now = std.Io.Timestamp{ .nanoseconds = 100 };
    try t.expect(handle.applyScroll(.{ .delta = .{ .pages = .init(0, -1) } }, cfg, now));
    try t.expectEqual(px(-300), handle.offset().x);
    handle.setOffset(.init(px(120), .{}));
    cfg.overflow.y = .scroll;
    try t.expect(handle.applyScroll(.{ .delta = .{ .lines = .init(0, -1) } }, cfg, now));
    try t.expectEqual(Point.init(px(120), px(-20)), handle.offset());
    handle.setOffset(.{});
    try t.expect(!handle.applyScroll(.{ .delta = .{ .lines = .init(0, 1) } }, cfg, now));
    try t.expect(handle.applyScroll(.{ .delta = .{ .pixels = .init(px(-8), px(-8)) } }, cfg, now));
    try t.expectEqual(Point.init(px(0), px(-8)), handle.offset());
    cfg.allow_concurrent_scroll = true;
    cfg.restrict_scroll_to_axis = true;
    handle.setOffset(.{});
    const cases = [_]struct { input.TouchPhase, f32, f32, f32, f32 }{
        .{ .started, -10, -2, -10, 0 }, .{ .moved, -2, -4, -12, 0 },   .{ .moved, -2, -10, -14, -10 },
        .{ .ended, 0, 0, -14, -10 },    .{ .moved, -2, -4, -14, -14 },
    };
    for (cases) |case| {
        _ = handle.applyScroll(.{ .delta = .{ .pixels = .init(px(case[1]), px(case[2])) }, .touch_phase = case[0] }, cfg, now);
        try t.expectEqual(Point.init(px(case[3]), px(case[4])), handle.offset());
    }
}
