//! Zig rewrite under Apache-2.0 of crates/gpui/src/elements/deferred.rs
//! from zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Layout stays in the original tree. Prepaint transfers the child to the
//! window's frame records, which discover nested draws in rounds and replay
//! their hitboxes and painting in stable priority order.
const std = @import("std");
const e = @import("element.zig");
const common = @import("element/common.zig");
const App = @import("app.zig").App;
const g = @import("geometry.zig");
const Bounds = g.Bounds(g.Pixels);
const Point = g.Point(g.Pixels);
const Mask = @import("style.zig").ContentMask(g.Pixels);
const GlobalId = ?*const e.GlobalElementId;

/// Consume any IntoElement, including prebuilt erased elements.
pub fn deferred(comptime W: type, child: anytype) !Deferred(W) {
    return .init(child);
}

/// Queue an already laid out element. Ownership transfers on success.
/// The explicit mask is in window coordinates. Null escapes ancestor clips.
/// Window's three-argument deferDraw captures the current clip unconditionally,
/// so use the underlying frame API for hosts with that older signature.
pub fn deferDraw(window: anytype, body: e.AnyElement(std.meta.Child(@TypeOf(window))), absolute_offset: Point, priority: usize, content_mask: ?Mask) anyerror!void {
    const W = std.meta.Child(@TypeOf(window));
    if (comptime std.meta.hasFn(W, "deferDraw") and @typeInfo(@TypeOf(W.deferDraw)).@"fn".param_types.len == 5) {
        _ = try common.unwrap(window.deferDraw(body, absolute_offset, priority, content_mask));
    } else if (comptime @hasField(W, "rendered_frame")) {
        _ = try window.rendered_frame.deferDraw(window, body, absolute_offset, priority, content_mask);
    } else {
        if (content_mask != null) return error.UnsupportedDeferredMask;
        _ = try common.unwrap(window.deferDraw(body, absolute_offset, priority));
    }
}

/// A transparent layout wrapper. Its paint pass belongs to the frame,
/// even when an ancestor drops the wrapping element before deferred paint.
pub fn Deferred(comptime W: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = void;
        pub const PrepaintState = void;

        child: ?UI.AnyElement,
        draw_priority: usize = 0,

        pub fn init(value: anytype) !Self {
            return .{ .child = try UI.intoAnyElement(value) };
        }
        pub fn deinit(self: *Self) void {
            if (self.child) |*body| body.deinit();
            self.* = undefined;
        }

        /// Higher values paint on top. Equal priorities retain discovery order.
        pub fn withPriority(self: Self, value: usize) Self {
            var next = self;
            next.draw_priority = value;
            return next;
        }
        pub const priority = withPriority;

        pub fn id(_: *const Self) ?e.ElementId {
            return null;
        }
        pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
            return null;
        }

        pub fn requestLayout(self: *Self, _: GlobalId, _: Inspector, window: *W, cx: *App) anyerror!UI.LayoutRequest(void) {
            const body = &(self.child orelse return error.AlreadyDeferred);
            return .{ .layout_id = try body.requestLayout(window, cx), .state = {} };
        }
        pub fn prepaint(self: *Self, _: GlobalId, _: Inspector, _: Bounds, _: *void, window: *W, _: *App) anyerror!void {
            var body = self.child orelse return error.AlreadyDeferred;
            self.child = null;
            errdefer body.deinit();
            try deferDraw(window, body, window.elementOffset(), self.draw_priority, null);
        }
        pub fn paint(_: *Self, _: GlobalId, _: Inspector, _: Bounds, _: *void, _: *void, _: *W, _: *App) void {
            // Only the frame may paint the transferred child.
        }
    };
}

const t = std.testing;
const Fixture = @import("element_primitives/testing.zig").Fixture;
const Window = @import("window.zig").Window;
const div = @import("div.zig").div;
const px = g.px;
const c = @import("color.zig");

test "deferred keeps child layout, releases its frame handle and escapes inherited clips" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(300), px(200)), 1);
    defer fixture.deinit();
    const window = fixture.window;
    const overlay = (try div(Window, t.allocator)).w(px(120)).h(px(100)).bg(c.red()).occlude();
    const parent = (try div(Window, t.allocator)).w(px(40)).h(px(20)).overflowHidden().child(try deferred(Window, overlay));
    const scene = try window.draw((try div(Window, t.allocator)).sizeFull().child(parent));
    try t.expectEqual(1, scene.quads.items.len);
    try t.expectEqual(g.size(px(120), px(100)).scale(1), scene.quads.items[0].bounds.size);
    const frame = &window.rendered_frame;
    try t.expectEqual(1, frame.active_deferred_draws.items.len);
    const queued = frame.deferred_draws.get(frame.active_deferred_draws.items[0]).?;
    try t.expect(queued.body == null and queued.content_mask == null);
    try t.expectEqual(0, queued.priority);
    var hits = try window.pointer.hitTest(t.allocator, .init(px(80), px(60)));
    defer hits.deinit(t.allocator);
    try t.expectEqual(1, hits.ids.len);
    _ = try window.draw(Window.E.Empty{});
    try t.expectEqual(0, frame.deferred_draws.count);
    try t.expectEqual(0, window.pointer.recordedHitboxes().len);
}

test "deferred nested global priority matches occlusion and scroll propagation" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(300), px(200)), 1);
    defer fixture.deinit();
    const window = fixture.window;
    const Case = struct { parent: usize, popup: usize, backdrop: ?usize, pass_scroll: bool, top_red: bool };
    for ([_]Case{
        .{ .parent = 0, .popup = 1, .backdrop = 20, .pass_scroll = false, .top_red = false },
        .{ .parent = 0, .popup = 1, .backdrop = 20, .pass_scroll = true, .top_red = false },
        .{ .parent = 0, .popup = 30, .backdrop = 20, .pass_scroll = false, .top_red = true },
        .{ .parent = 0, .popup = 20, .backdrop = 20, .pass_scroll = false, .top_red = true },
        .{ .parent = 20, .popup = 1, .backdrop = null, .pass_scroll = false, .top_red = false },
    }) |case| {
        const popup = (try deferred(Window, (try div(Window, t.allocator)).size(px(80)).bg(c.red()).occlude())).withPriority(case.popup);
        var parent = (try div(Window, t.allocator)).child(popup);
        if (case.backdrop == null) parent = parent.size(px(160)).bg(c.blue()).occlude();
        var root = (try div(Window, t.allocator)).sizeFull().child((try deferred(Window, parent)).priority(case.parent));
        if (case.backdrop) |priority| {
            const backdrop = (try div(Window, t.allocator)).absolute().left(px(0)).top(px(0)).sizeFull().bg(c.blue());
            root = root.child((try deferred(Window, if (case.pass_scroll) backdrop.blockMouseExceptScroll() else backdrop.occlude())).priority(priority));
        }
        const scene = try window.draw(root);
        try t.expectEqual(2, scene.quads.items.len);
        try t.expectEqual(if (case.top_red) c.blue() else c.red(), scene.quads.items[0].background.solid);
        try t.expectEqual(if (case.top_red) c.red() else c.blue(), scene.quads.items[1].background.solid);
        var hits = try window.pointer.hitTest(t.allocator, .init(px(40), px(40)));
        defer hits.deinit(t.allocator);
        const boxes = window.pointer.recordedHitboxes();
        try t.expectEqual(2, boxes.len);
        const red = if (boxes[0].bounds.size.width.value == 80) boxes[0].id else boxes[1].id;
        try t.expectEqual(case.top_red, hits.isHoveredIgnoringLastInput(red, null));
        try t.expectEqual(case.top_red or case.pass_scroll, hits.shouldHandleScroll(red));
    }
}

const canvas = @import("canvas.zig").canvas;
const input = @import("interactive.zig");

const Clicks = struct {
    count: usize = 0,
    pub fn call(self: *Clicks, _: *const input.MouseDownEvent, _: *Window, _: *App) void {
        self.count += 1;
    }
};

test "deferred explicit mask clips painting and input, while offsets are absolute" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(300), px(200)), 1);
    defer fixture.deinit();
    const window = fixture.window;
    var clicks: Clicks = .{};
    const Overlay = struct {
        fn prepare(bounds: Bounds, w: *Window, cx: *App) !void {
            var overlay = try Window.E.intoAnyElement((try div(Window, cx.allocator)).size(px(200)).bg(c.red()).occlude());
            errdefer overlay.deinit();
            _ = try overlay.layoutAsRoot(Window.AvailableSpace.minSize(), w, cx);
            const mask = Mask{ .bounds = .init(bounds.origin, .init(px(100), px(200))) };
            try deferDraw(w, overlay, bounds.origin, 1, mask);
        }
        fn draw(_: Bounds, _: void, _: *Window, _: *App) void {}
    };
    const background = (try div(Window, t.allocator)).absolute().sizeFull().onMouseDown(.left, &clicks);
    const overlay = (try canvas(Window, t.allocator, Overlay.prepare, Overlay.draw)).absolute().left(px(20)).top(px(10)).size(px(80));
    const scene = try window.draw((try div(Window, t.allocator)).sizeFull().children(.{ background, overlay }));
    const quad = scene.quads.items[0];
    try t.expectEqual(g.point(px(20), px(10)).scale(1), quad.bounds.origin);
    try t.expectEqual(g.size(px(100), px(190)).scale(1), quad.content_mask.bounds.size);
    _ = try window.dispatchEvent(&.{ .mouse_down = .{ .position = .init(px(50), px(50)) } });
    try t.expectEqual(0, clicks.count);
    _ = try window.dispatchEvent(&.{ .mouse_down = .{ .position = .init(px(150), px(50)) } });
    try t.expectEqual(1, clicks.count);
}

test "deferred a failed enqueue consumes the child once and prevents a second transfer" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(150), px(90)), 1);
    defer fixture.deinit();
    const NeverPainted = struct {
        dropped: *usize,
        pub fn deinit(self: *@This()) void {
            self.dropped.* += 1;
        }
        pub fn call(_: *@This(), _: Bounds, _: void, _: *Window, _: *App) void {
            unreachable;
        }
        fn prepare(_: Bounds, _: *Window, _: *App) void {
            unreachable;
        }
    };
    var drops: usize = 0;
    var wrapper = try deferred(Window, try canvas(Window, t.allocator, NeverPainted.prepare, NeverPainted{ .dropped = &drops }));
    defer wrapper.deinit();
    var state: void = {};
    try t.expectError(error.NoActiveNode, wrapper.prepaint(null, null, .{}, &state, fixture.window, &fixture.app));
    try t.expectEqual(1, drops);
    try t.expectError(error.AlreadyDeferred, wrapper.prepaint(null, null, .{}, &state, fixture.window, &fixture.app));
    try t.expectError(error.AlreadyDeferred, wrapper.requestLayout(null, null, fixture.window, &fixture.app));
    try t.expectEqual(1, drops);
}

// A minimal cached view using the same recording and replay API as WindowMethods.
// Only IDs, input callbacks and entity dependencies survive the drawing arena.
const Panel = struct {
    const frames = @import("frame_records.zig");
    record: ?frames.FrameRecordId = null,
    prepaint_layouts: frames.LayoutRange = .{},
    paint_layouts: frames.LayoutRange = .{},
    renders: usize = 0,
    clicks: Clicks = .{},
    leaf: *const @import("entity.zig").Entity(u8),
    output: u8 = 0,
    scrolls: usize = 0,

    const PaintLeaf = struct {
        panel: *Panel,
        fn prepare(_: Bounds, _: *Window, _: *App) void {}
        pub fn call(self: *@This(), _: Bounds, _: void, _: *Window, cx: *App) void {
            self.panel.output = self.panel.leaf.read(cx).*;
        }
    };

    const CountScroll = struct {
        panel: *Panel,
        pub fn call(self: *@This(), _: *const input.ScrollEvent, _: *Window, _: *App) void {
            self.panel.scrolls += 1;
        }
    };

    pub fn call(self: *Panel, bounds: Bounds, window: *Window, cx: *App) anyerror!?Window.AnyElement {
        const frame = &window.rendered_frame;
        if (self.record) |id| {
            if (!window.refreshing and frame.records.isReusable(id)) {
                try frame.reusePrepaintRecord(id, window.focusedId());
                return null;
            }
        }
        self.renders += 1;
        self.record = try frame.beginPrepaint();
        var entered = true;
        defer if (entered) frame.leaveRecord();
        const leaf = try canvas(Window, cx.allocator, PaintLeaf.prepare, PaintLeaf{ .panel = self });
        const target = (try div(Window, cx.allocator)).size(px(80)).bg(c.red())
            .onMouseDown(.left, &self.clicks).onScroll(CountScroll{ .panel = self }).child(leaf.sizeFull());
        const popup = (try deferred(Window, target)).withPriority(10);
        const parent = (try div(Window, cx.allocator)).id("parent").sizeFull().child(popup);
        var tree = try Window.E.intoAnyElement(try deferred(Window, parent));
        errdefer tree.deinit();
        var focus = try tree.prepaintAsRoot(bounds.origin, Window.AvailableSpace.fromSize(bounds.size), window, cx);
        if (focus) |*handle| handle.deinit();
        entered = false;
        try frame.endPrepaint();
        return tree;
    }

    const Paint = struct {
        panel: *Panel,
        pub fn call(self: *@This(), _: Bounds, state: ?Window.AnyElement, window: *Window, cx: *App) anyerror!void {
            const frame = &window.rendered_frame;
            const panel = self.panel;
            if (state) |value| {
                var tree = value;
                defer tree.deinit();
                try frame.beginPaint(panel.record.?);
                {
                    errdefer frame.leaveRecord();
                    try tree.paint(window, cx);
                }
                try frame.endPaint();
            } else try frame.reusePaintRecord(panel.record.?, &panel.prepaint_layouts, &panel.paint_layouts, &window.layouts);
        }
    };
};

test "deferred nested cached records reuse subscriptions, listeners and global order over changing frames" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(300), px(250)), 1);
    defer fixture.deinit();
    const window = fixture.window;
    const cx = &fixture.app;
    var slot = try cx.entities.reserve(u8);
    var leaf = try cx.entities.insert(&slot, 1);
    defer leaf.deinit();
    var panel = Panel{ .leaf = &leaf };
    const Step = struct { priority: ?usize, extras: usize, visible: bool, pass_scroll: bool = false };
    const steps = [_]Step{
        .{ .priority = null, .extras = 0, .visible = true },
        .{ .priority = 20, .extras = 2, .visible = false },
        .{ .priority = 10, .extras = 0, .visible = true },
        .{ .priority = 5, .extras = 3, .visible = true },
        .{ .priority = 20, .extras = 1, .visible = false, .pass_scroll = true },
        .{ .priority = null, .extras = 0, .visible = true },
    };
    const target = Point.init(px(40), px(40));
    var clicks: usize = 0;
    var scrolls: usize = 0;
    for (steps) |step| {
        cx.entities.clearAccessed();
        var root = (try div(Window, t.allocator)).sizeFull();
        for (0..step.extras) |_| root = root.child((try div(Window, t.allocator)).absolute().top(px(200)).size(px(10)).occlude());
        root = root.child((try canvas(Window, t.allocator, &panel, Panel.Paint{ .panel = &panel })).sizeFull());
        if (step.priority) |priority| {
            const bg = (try div(Window, t.allocator)).absolute().top(px(0)).left(px(0)).sizeFull().bg(c.blue());
            root = root.child((try deferred(Window, if (step.pass_scroll) bg.blockMouseExceptScroll() else bg.occlude())).priority(priority));
        }
        const scene = try window.draw(root);
        try t.expectEqual(1, panel.renders);
        try t.expectEqual(1, panel.output);
        try t.expectEqual(if (step.priority == null) @as(usize, 2) else 3, window.rendered_frame.deferred_draws.count);
        try t.expectEqual(if (step.visible) c.red() else c.blue(), scene.quads.items[scene.quads.items.len - 1].background.solid);
        var reads = cx.entities.takeAccessed();
        defer reads.deinit(cx.allocator);
        try t.expect(reads.contains(leaf.entityId()));
        _ = try window.dispatchEvent(&.{ .mouse_down = .{ .position = target } });
        _ = try window.dispatchEvent(&.{ .mouse_up = .{ .position = target } });
        _ = try window.dispatchEvent(&.{ .scroll = .{ .position = target, .delta = .{ .pixels = .init(px(0), px(-20)) } } });
        if (step.visible) clicks += 1;
        if (step.visible or step.pass_scroll) scrolls += 1;
        try t.expectEqual(clicks, panel.clicks.count);
        try t.expectEqual(scrolls, panel.scrolls);
    }
    var update = try cx.entities.tryLease(&leaf);
    update.getMut().* = 2;
    cx.entities.endLease(&update);
    window.refresh();
    _ = try window.draw((try canvas(Window, t.allocator, &panel, Panel.Paint{ .panel = &panel })).sizeFull());
    try t.expectEqual(2, panel.renders);
    try t.expectEqual(2, panel.output);
    _ = try window.draw(Window.E.Empty{});
    try t.expectEqual(0, window.rendered_frame.deferred_draws.count);
}

test "deferred ten rounds paint, an eleventh unwinds and the next frame can draw again" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(150), px(90)), 1);
    defer fixture.deinit();
    const Stack = struct {
        depth: usize,
        pub fn call(self: *@This(), _: *Window, cx: *App) !Window.AnyElement {
            var body = try Window.E.intoAnyElement((try div(Window, cx.allocator)).size(px(20)).bg(c.blue()).occlude());
            for (0..self.depth) |i| body = try Window.E.intoAnyElement((try deferred(Window, body)).priority(i));
            return body;
        }
    };
    var stack = Stack{ .depth = 10 };
    const window = fixture.window;
    const scene = try window.render(&stack);
    try t.expectEqual(1, scene.quads.items.len);
    try t.expectEqual(10, window.rendered_frame.deferred_draws.count);
    stack.depth = 11;
    try t.expectError(error.DeferredDepthExceeded, window.render(&stack));
    try t.expectEqual(1, window.scene().quads.items.len);
    try t.expect(window.state.balanced());
    stack.depth = 1;
    const next = try window.render(&stack);
    try t.expectEqual(1, next.quads.items.len);
    try t.expectEqual(1, window.rendered_frame.deferred_draws.count);
    try t.expectEqual(1, window.pointer.recordedHitboxes().len);
}

test "deferred prepaint snapshots the effective text fields of all parents" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(180), px(90)), 1);
    defer fixture.deinit();
    const Probe = struct {
        calls: usize = 0,

        pub fn call(self: *@This(), _: Bounds, w: *Window, _: *App) !void {
            self.calls += 1;
            const text = w.textStyle();
            try t.expectEqualStrings("Outer", text.font_family);
            try t.expectEqual(.right, text.text_align);
            try t.expectEqual(px(12), text.font_size.toPixels(w.remSize()));
            try t.expectEqual(c.blue(), text.color);
        }
        fn paint(_: Bounds, _: void, _: *Window, _: *App) void {}
    };
    var probe = Probe{};
    const leaf = (try canvas(Window, t.allocator, &probe, Probe.paint)).size(px(30));
    const overlay = try deferred(Window, leaf);
    const inner = (try div(Window, t.allocator)).textSize(px(12)).textColor(c.blue()).child(overlay);
    const outer = (try div(Window, t.allocator)).sizeFull().fontFamily("Outer").textAlign(.right).textSize(px(20)).child(inner);
    _ = try fixture.window.draw(outer);
    try t.expectEqual(1, probe.calls);
    try t.expectEqual(0, fixture.window.text_style_stack.items.len);
    const frame = &fixture.window.rendered_frame;
    const recorded = frame.deferred_draws.get(frame.active_deferred_draws.items[0]).?;
    try t.expectEqual(1, recorded.text_style_stack.len);
    try t.expectEqualStrings("Outer", recorded.text_style_stack[0].font_family.?);
}
