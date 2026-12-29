//! Zig rewrite under Apache-2.0 of crates/gpui/src/elements/anchored.rs
//! from zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Absolute flex container for menus and popovers. Its marginless children
//! are measured together, then translated as a unit during prepaint. An
//! optional W.clientInset() or W.client_inset supplies the transparent inset.
const std = @import("std");
const e = @import("element.zig");
const common = @import("element/common.zig");
const App = @import("app.zig").App;
const g = @import("geometry.zig");
const Allocator = std.mem.Allocator;
const P = g.Pixels;
const Point = g.Point(P);
const Size = g.Size(P);
const Bounds = g.Bounds(P);
const Edges = g.Edges(P);
const Anchor = g.Anchor;
const Axis = g.Axis;
const GlobalId = ?*const e.GlobalElementId;
const px = g.px;

/// How to correct overflow. Margins only apply to edges which actually snap.
pub const AnchoredFitMode = union(enum) {
    snap_to_window,
    snap_to_window_with_margin: Edges,
    switch_anchor,

    pub fn eql(self: AnchoredFitMode, other: AnchoredFitMode) bool {
        return switch (self) {
            .snap_to_window_with_margin => |edges| other == .snap_to_window_with_margin and edges.eql(other.snap_to_window_with_margin),
            .snap_to_window => other == .snap_to_window,
            .switch_anchor => other == .switch_anchor,
        };
    }
};

/// Explicit positions and attachment targets are window or parent relative.
pub const AnchoredPositionMode = enum {
    window,
    local,

    fn origin(self: AnchoredPositionMode, position: ?Point, bounds: Bounds) Point {
        return switch (self) {
            .window => position orelse bounds.origin,
            .local => bounds.origin.add(position orelse .{}),
        };
    }
};

const Placement = union(enum) {
    in_place,
    at: Point,
    attached: struct { target: Bounds, corner: Anchor },

    fn position(self: Placement) ?Point {
        return switch (self) {
            .in_place => null,
            .at => |p| p,
            .attached => |a| a.target.corner(a.corner),
        };
    }
};

fn sideAlong(anchor: Anchor, axis: Axis) std.math.Order {
    return switch (axis) {
        .horizontal => switch (anchor) {
            .top_left, .bottom_left, .left_center => .lt,
            .top_center, .bottom_center => .eq,
            .top_right, .bottom_right, .right_center => .gt,
        },
        .vertical => switch (anchor) {
            .top_left, .top_center, .top_right => .lt,
            .left_center, .right_center => .eq,
            .bottom_left, .bottom_center, .bottom_right => .gt,
        },
    };
}

fn overflow(box: Bounds, visible: Bounds, axis: Axis) f32 {
    return @max(visible.origin.along(axis).value - box.origin.along(axis).value, 0) +
        @max(box.bottomRight().along(axis).value - visible.bottomRight().along(axis).value, 0);
}

const Positioning = struct {
    anchor: Anchor = .top_left,
    fit: AnchoredFitMode = .switch_anchor,
    placement: Placement = .in_place,
    mode: AnchoredPositionMode = .window,
    offset: Point = .{},

    fn translation(self: Positioning, bounds: Bounds, extent: Size, viewport: Size, inset: P) Point {
        const origin = self.mode.origin(self.placement.position(), bounds);
        var anchor = self.anchor;
        var desired = Bounds.fromAnchorAndSize(anchor, origin.add(self.offset), extent);
        const limits = Bounds.init(.{}, viewport);
        const axes = [_]Axis{ .horizontal, .vertical };
        if (self.placement == .attached) {
            // Compare both sides against the visible client area. A margin
            // alone cannot flip a menu that already fits.
            const visible = limits.inset(inset);
            const target = self.placement.attached.target;
            var corner = self.placement.attached.corner;
            var offset = self.offset;
            for (axes) |axis| {
                const side = sideAlong(corner, axis);
                if (side == .eq or sideAlong(anchor, axis) != side.invert()) continue;
                const over = overflow(desired, visible, axis);
                if (over == 0) continue;
                const next_corner = corner.otherSideAlong(axis);
                const next_anchor = anchor.otherSideAlong(axis);
                const next_offset = offset.applyAlong(axis, P.neg);
                const next_origin = self.mode.origin(target.corner(next_corner), bounds);
                const flipped = Bounds.fromAnchorAndSize(next_anchor, next_origin.add(next_offset), extent);
                if (overflow(flipped, visible, axis) < over) {
                    anchor = next_anchor;
                    corner = next_corner;
                    offset = next_offset;
                    desired = flipped;
                }
            }
        } else if (self.fit == .switch_anchor) {
            // Non-attached switches use the unoffset anchor point and must
            // fit completely on the axis being switched.
            for (axes) |axis| {
                if (overflow(desired, limits, axis) == 0) continue;
                const next = anchor.otherSideAlong(axis);
                const switched = Bounds.fromAnchorAndSize(next, origin, extent);
                if (overflow(switched, limits, axis) == 0) {
                    desired = switched;
                    anchor = next;
                }
            }
        }

        const margins: Edges = switch (self.fit) {
            .snap_to_window_with_margin => |edges| edges,
            else => .{},
        };
        const edges = margins.add(.all(inset));
        // Correct the far edges first, so oversized children keep their size
        // and align with the near edges.
        if (desired.right().value > limits.right().value)
            desired.origin.x = desired.origin.x.sub(desired.right().sub(limits.right()).add(edges.right));
        if (desired.left().value < 0) desired.origin.x = edges.left;
        if (desired.bottom().value > limits.bottom().value)
            desired.origin.y = desired.origin.y.sub(desired.bottom().sub(limits.bottom()).add(edges.bottom));
        if (desired.top().value < 0) desired.origin.y = edges.top;
        // GPUI rounds the relative displacement to whole logical pixels,
        // including half ties away from zero. Window snaps to device pixels later.
        return desired.origin.sub(bounds.origin).map(P.round);
    }
};

fn clientInset(window: anytype) P {
    const W = std.meta.Child(@TypeOf(window));
    const value: ?P = if (comptime std.meta.hasFn(W, "clientInset"))
        window.clientInset()
    else if (@hasField(W, "client_inset"))
        window.client_inset
    else
        null;
    return value orelse .{};
}

/// Child layout IDs live through prepaint. Keep the common small case inline.
pub fn AnchoredState(comptime W: type) type {
    return struct {
        const Self = @This();
        count: usize,
        local: [4]W.LayoutId = undefined,
        spill: ?[]W.LayoutId = null,

        fn init(a: Allocator, count: usize) !Self {
            var state = Self{ .count = count };
            if (count > state.local.len) state.spill = try a.alloc(W.LayoutId, count);
            return state;
        }
        pub fn childLayoutIds(self: *Self) []W.LayoutId {
            return self.spill orelse self.local[0..self.count];
        }
        pub fn deinit(self: *Self, allocator: Allocator) void {
            if (self.spill) |items| allocator.free(items);
            self.* = undefined;
        }
    };
}

/// Create an anchored parent. Builder calls move their input, as in Div.
pub fn anchored(comptime W: type, allocator: Allocator) Anchored(W) {
    return .init(allocator);
}

pub fn Anchored(comptime W: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = AnchoredState(W);
        pub const PrepaintState = void;

        // Most menus have a single child. Store up to two handles inline,
        // without a self-referential slice that would break on builder moves.
        const Children = union(enum) {
            small: struct {
                storage: [2]UI.AnyElement = undefined,
                len: usize = 0,
            },
            large: std.ArrayList(UI.AnyElement),

            fn slice(list: *Children) []UI.AnyElement {
                return switch (list.*) {
                    .small => |*small| small.storage[0..small.len],
                    .large => |large| large.items,
                };
            }

            fn append(list: *Children, allocator: Allocator, values: []const UI.AnyElement) !void {
                if (list.* == .large) return list.large.appendSlice(allocator, values);
                const small = &list.small;
                if (values.len <= small.storage.len - small.len) {
                    @memcpy(small.storage[small.len..][0..values.len], values);
                    small.len += values.len;
                    return;
                }
                var large: std.ArrayList(UI.AnyElement) = .empty;
                try large.ensureTotalCapacity(allocator, small.len + values.len);
                large.appendSliceAssumeCapacity(list.slice());
                large.appendSliceAssumeCapacity(values);
                list.* = .{ .large = large };
            }
        };

        allocator: Allocator,
        positioning: Positioning = .{},
        items: Children = .{ .small = .{} },
        failure: ?anyerror = null,

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }
        pub fn deinit(self: *Self) void {
            for (self.items.slice()) |*item| item.deinit();
            if (self.items == .large) self.items.large.deinit(self.allocator);
            self.* = undefined;
        }
        pub fn id(_: *const Self) ?e.ElementId {
            return null;
        }
        pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
            return null;
        }

        /// Select the corner of the menu which meets the requested point.
        pub fn anchor(self: Self, value: Anchor) Self {
            var next = self;
            next.positioning.anchor = value;
            return next;
        }
        pub fn position(self: Self, value: Point) Self {
            var next = self;
            next.positioning.placement = .{ .at = value };
            return next;
        }
        /// Place against a target. Flip to the other side only if doing so
        /// reduces overflow, reflecting the corresponding offset component.
        pub fn attach(self: Self, target: Bounds, corner: Anchor) Self {
            var next = self;
            next.positioning.placement = .{ .attached = .{ .target = target, .corner = corner } };
            return next;
        }
        pub fn offset(self: Self, value: Point) Self {
            var next = self;
            next.positioning.offset = value;
            return next;
        }
        pub fn positionMode(self: Self, mode: AnchoredPositionMode) Self {
            var next = self;
            next.positioning.mode = mode;
            return next;
        }
        pub fn snapToWindow(self: Self) Self {
            var next = self;
            next.positioning.fit = .snap_to_window;
            return next;
        }
        pub fn snapToWindowWithMargin(self: Self, margins: anytype) Self {
            var next = self;
            next.positioning.fit = .{ .snap_to_window_with_margin = Edges.from(margins) };
            return next;
        }

        /// Append erased handles, moving them only on success.
        pub fn extend(self: *Self, values: []const UI.AnyElement) !void {
            try self.check();
            try self.items.append(self.allocator, values);
        }
        pub fn child(self: Self, value: anytype) Self {
            var next = self;
            _ = UI.ParentElement(Self).child(&next, value) catch |err| {
                if (next.failure == null) next.failure = err;
                return next;
            };
            return next;
        }
        pub fn children(self: Self, values: anytype) Self {
            var next = self;
            _ = UI.ParentElement(Self).children(&next, values) catch |err| {
                if (next.failure == null) next.failure = err;
                return next;
            };
            return next;
        }
        /// Surface the first fluent child conversion or allocation failure.
        pub fn check(self: *const Self) anyerror!void {
            if (self.failure) |err| return err;
        }

        pub fn requestLayout(self: *Self, _: GlobalId, _: Inspector, window: *W, cx: *App) anyerror!UI.LayoutRequest(RequestLayoutState) {
            try self.check();
            const entries = self.items.slice();
            var state = try RequestLayoutState.init(cx.allocator, entries.len);
            errdefer state.deinit(cx.allocator);
            const ids = state.childLayoutIds();
            for (entries, ids) |*item, *layout| layout.* = try item.requestLayout(window, cx);
            const style = @import("style.zig").Style{ .position = .absolute, .display = .flex };
            return .{ .layout_id = try common.unwrap(window.requestLayout(style, ids, cx)), .state = state };
        }

        pub fn prepaint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, state: *RequestLayoutState, window: *W, cx: *App) anyerror!void {
            const ids = state.childLayoutIds();
            if (ids.len == 0) return;
            var combined: Bounds = try common.unwrap(window.layoutBounds(ids[0]));
            for (ids[1..]) |layout| combined = combined.unite(try common.unwrap(window.layoutBounds(layout)));
            const delta = self.positioning.translation(bounds, combined.size, window.viewportSize(), clientInset(window));
            try common.unwrap(window.pushElementOffset(delta));
            defer window.popElementOffset();
            for (self.items.slice()) |*item| {
                var focus = try item.prepaint(window, cx);
                if (focus) |*handle| handle.deinit();
            }
        }
        pub fn paint(self: *Self, _: GlobalId, _: Inspector, _: Bounds, _: *RequestLayoutState, _: *void, window: *W, cx: *App) anyerror!void {
            for (self.items.slice()) |*item| try item.paint(window, cx);
        }
    };
}

const t = std.testing;
const Window = @import("window.zig").Window;
const Fixture = @import("element_primitives/testing.zig").Fixture;
const d = @import("div.zig");
const red = @import("color.zig").red;

fn pt(x: f32, y: f32) Point {
    return .init(px(x), px(y));
}
fn rect(x: f32, y: f32, w: f32, h: f32) Bounds {
    return .init(pt(x, y), pt(w, h).toSize());
}

test "anchored attached submenus and dropdowns minimize overflow, preserve ties and flip only opposite sides" {
    const Case = struct { target: Bounds, corner: Anchor, anchor: Anchor = .top_left, expected: Point };
    for ([_]Case{
        .{ .target = rect(550, 100, 100, 20), .corner = .top_right, .expected = pt(352, 104) },
        .{ .target = rect(100, 400, 100, 20), .corner = .bottom_left, .expected = pt(98, 96) },
        .{ .target = rect(498, 100, 100, 20), .corner = .top_right, .expected = pt(596, 104) },
        .{ .target = rect(150, 100, 500, 20), .corner = .top_right, .expected = pt(592, 104) },
        .{ .target = rect(180, 100, 500, 20), .corner = .top_right, .expected = pt(8, 104) },
        .{ .target = rect(50, 100, 650, 20), .corner = .top_right, .expected = pt(592, 104) },
        .{ .target = rect(700, 100, 100, 20), .corner = .bottom_left, .expected = pt(592, 124) },
        .{ .target = rect(100, 400, 100, 20), .corner = .bottom_center, .anchor = .top_center, .expected = pt(48, 96) },
    }) |case| {
        const menu = anchored(Window, t.allocator).attach(case.target, case.corner).anchor(case.anchor).offset(pt(-2, 4)).snapToWindowWithMargin(px(8));
        try t.expectEqual(case.expected, menu.positioning.translation(.{}, pt(200, 300).toSize(), pt(800, 600).toSize(), px(0)));
    }
}

test "anchored reflects offsets independently for visible client area, rounds deltas and preserves oversized children" {
    const extent = pt(200, 300).toSize();
    const viewport = pt(800, 600).toSize();
    const Case = struct { target: Bounds, corner: Anchor, expected: Point };
    for ([_]Case{
        .{ .target = rect(498, 100, 100, 20), .corner = .top_right, .expected = pt(500, 124) },
        .{ .target = rect(498, 500, 100, 20), .corner = .bottom_right, .expected = pt(500, 496) },
        .{ .target = rect(498, 500, 50, 20), .corner = .bottom_left, .expected = pt(546, 496) },
        .{ .target = rect(100.25, 100.75, 50, 20), .corner = .top_left, .expected = pt(148, 125) },
    }) |case| {
        const menu = anchored(Window, t.allocator).attach(case.target, .bottom_right).offset(pt(-2, 4)).snapToWindowWithMargin(px(8));
        const result = Bounds.init(menu.positioning.translation(.{}, extent, viewport, px(10)), extent);
        try t.expectEqual(case.expected, result.corner(case.corner));
    }
    const edges = Edges{ .left = px(3), .top = px(5), .right = px(7), .bottom = px(9) };
    const menu = anchored(Window, t.allocator).snapToWindowWithMargin(edges);
    try t.expectEqual(pt(13, 15), menu.position(pt(-20, -20)).positioning.translation(.{}, extent, viewport, px(10)));
    try t.expectEqual(pt(583, 281), menu.position(pt(700, 500)).positioning.translation(.{}, extent, viewport, px(10)));
    try t.expectEqual(pt(13, 15), menu.position(pt(40, 40)).positioning.translation(.{}, extent, pt(150, 250).toSize(), px(10)));
    try t.expectEqual(pt(-1, 1), menu.position(pt(50.25, 20.75)).positioning.translation(rect(50.75, 20.25, 0, 0), extent, viewport, px(0)));
    try t.expect(menu.positioning.fit.eql(.{ .snap_to_window_with_margin = edges }));
    try t.expectEqual(px(9), clientInset(&struct { client_inset: ?P = px(9) }{}));
}

test "anchored local and in-place switching recalculate around the original point" {
    const extent = pt(200, 300).toSize();
    const viewport = pt(800, 600).toSize();
    const menu = anchored(Window, t.allocator).positionMode(.local).position(pt(20, 20)).anchor(.top_right);
    for ([_]f32{ 500, 100 }, [_]f32{ 320, 120 }) |x, expected| {
        const bounds = rect(x, 100, 0, 0);
        const translation = menu.positioning.translation(bounds, extent, viewport, px(0));
        try t.expectEqual(pt(expected, 120), bounds.origin.add(translation));
    }
    const snapped = anchored(Window, t.allocator).position(pt(100, 500)).snapToWindow();
    try t.expectEqual(pt(100, 300), snapped.positioning.translation(.{}, extent, viewport, px(0)));
    const in_place = anchored(Window, t.allocator).offset(pt(5, 7));
    try t.expectEqual(pt(-200, -300), in_place.positioning.translation(rect(700, 500, 0, 0), extent, viewport, px(0)));
    const attached = menu.attach(rect(0, 0, 100, 20), .top_right).anchor(.top_left);
    try t.expectEqual(pt(-200, 0), attached.positioning.translation(rect(650, 5, 0, 0), extent, viewport, px(0)));
}

test "anchored randomized fitting preserves every already fitting corner component" {
    var random = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const rng = random.random();
    const anchors = std.meta.tags(Anchor);
    for (0..100) |i| {
        const viewport = rect(0, 0, 1000, 800);
        const origin = if (i < 5) ([_]Point{ pt(450, 390), pt(0, 0), pt(900, 0), pt(0, 780), pt(900, 780) })[i] else pt(
            @floatFromInt(rng.intRangeAtMost(i32, -300, 1100)),
            @floatFromInt(rng.intRangeAtMost(i32, -300, 900)),
        );
        const target = Bounds.init(origin, pt(100, 20).toSize());
        const extent = if (i < 5) pt(200, 300).toSize() else pt(
            @floatFromInt(2 * rng.intRangeAtMost(u16, 1, 490)),
            @floatFromInt(2 * rng.intRangeAtMost(u16, 1, 390)),
        ).toSize();
        const offset = if (i < 5) pt(-2, 4) else pt(@floatFromInt(rng.int(i8)), @floatFromInt(rng.int(i8)));
        for (anchors) |corner| for (anchors) |anchor| {
            const menu = anchored(Window, t.allocator).attach(target, corner).anchor(anchor).offset(offset).snapToWindowWithMargin(px(8));
            const actual = Bounds.init(menu.positioning.translation(.{}, extent, viewport.size, px(0)), extent);
            // A fitting far edge may coincide with the viewport edge.
            try t.expectEqual(actual, actual.intersect(viewport));
            const desired = target.corner(corner).add(offset);
            const requested = Bounds.fromAnchorAndSize(anchor, desired, extent);
            if (requested.left().value >= 0 and requested.right().value <= 1000)
                try t.expectEqual(desired.x, actual.corner(anchor).x);
            if (requested.top().value >= 0 and requested.bottom().value <= 800)
                try t.expectEqual(desired.y, actual.corner(anchor).y);
        };
    }
}

test "anchored deferred local menus follow scrolled content and window menus stay fixed" {
    var fixture: Fixture = undefined;
    try fixture.init(pt(800, 600).toSize(), 1);
    defer fixture.deinit();
    var scroll = try d.ScrollHandle.init(t.allocator);
    defer scroll.deinit();
    for ([_]AnchoredPositionMode{ .window, .window, .local }, [_]f32{ 0, -60, -60 }, [_]f32{ 100, 100, 40 }) |mode, scroll_y, expected| {
        scroll.setOffset(pt(0, scroll_y));
        const menu = (try d.div(Window, t.allocator)).w(px(200)).h(px(300)).bg(red());
        const popup = anchored(Window, t.allocator).positionMode(mode).snapToWindow().position(pt(100, 100)).child(menu);
        const deferred = (try @import("deferred.zig").deferred(Window, popup)).priority(1);
        const tall = (try d.div(Window, t.allocator)).relative().h(px(2000)).wFull().child(deferred);
        const root = (try d.div(Window, t.allocator)).id("scroll").overflowYScroll().trackScroll(scroll).sizeFull().child(tall);
        const scene = try fixture.window.draw(root);
        try t.expectEqual(1, scene.quads.items.len);
        try t.expectEqual(rect(100, expected, 200, 300).scale(1), scene.quads.items[0].bounds);
    }
}

test "anchored uses the union of all flex children, including spilled IDs, and supports no children" {
    var fixture: Fixture = undefined;
    try fixture.init(pt(800, 600).toSize(), 2);
    defer fixture.deinit();
    const empty = anchored(Window, t.allocator);
    _ = try fixture.window.draw(empty);
    var menu = anchored(Window, t.allocator).position(pt(400, 100)).anchor(.top_right);
    for (0..5) |_| menu = menu.child((try d.div(Window, t.allocator)).size(px(30)).bg(red()));
    const scene = try fixture.window.draw((try d.div(Window, t.allocator)).sizeFull().child(menu));
    try t.expectEqual(5, scene.quads.items.len);
    for (scene.quads.items, 0..) |quad, i| try t.expectEqual(rect(@floatFromInt(250 + 30 * i), 100, 30, 30).scale(2), quad.bounds);
    try t.expect(fixture.window.state.balanced());
}

test "anchored failing transition from two inline children cleans up all consumed handles" {
    defer e.deinitThreadElementArena();
    const Capture = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn call(_: *@This(), _: Bounds, _: *Window, _: *App) void {
            unreachable;
        }
        fn paint(_: Bounds, _: void, _: *Window, _: *App) void {
            unreachable;
        }
        fn element(self: @This()) !Window.AnyElement {
            return Window.E.intoAnyElement(try @import("canvas.zig").canvas(Window, t.allocator, self, paint));
        }
    };
    var drops: usize = 0;
    const capture = Capture{ .drops = &drops };
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var menu = anchored(Window, failing.allocator()).children(.{ try capture.element(), try capture.element(), try capture.element(), try capture.element() });
    try t.expectError(error.OutOfMemory, menu.check());
    try t.expectEqual(2, drops);
    menu.deinit();
    try t.expectEqual(4, drops);
    try t.expectError(error.OutOfMemory, AnchoredState(Window).init(failing.allocator(), 5));
}
