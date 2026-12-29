//! Concrete window harness. Layout is deterministic. Dispatch, focus,
//! entities, subscriptions, geometry and draw arenas are GPUI implementations.
const std = @import("std");
const t = std.testing;
const elements = @import("../element.zig");
const g = @import("../geometry.zig");
const app = @import("../app.zig");
const App = app.App;
const key = @import("../key_dispatch.zig");
const focus = @import("../focus.zig");
const Style = @import("../style.zig").Style;
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const E = elements.Elements(Window);
const ElementId = elements.ElementId;
const GlobalId = elements.GlobalElementId;
const AnyElement = E.AnyElement;
const available: E.Space = .{ .width = .{ .definite = g.px(40) }, .height = .max_content };

const Accessibility = struct {
    pub const Role = enum { button };
    pub const Rect = struct { bounds: Bounds, scale: f32 };
    pub fn a11yDeviceRect(bounds: Bounds, scale: f32) Rect {
        return .{ .bounds = bounds, .scale = scale };
    }
    pub const Node = struct {
        role: Role,
        label: ?[]const u8 = null,
        bounds: ?Rect = null,
        pub fn init(role: Role) Node {
            return .{ .role = role };
        }
    };
    pub const Nodes = struct {
        depth: usize = 0,
        labels: usize = 0,
        pub fn pop(self: *Nodes) !void {
            if (self.depth == 0) return error.MissingA11yNode;
            self.depth -= 1;
        }
    };
    pub const A11ySubtreeBuilder = struct {
        id: u64,
        nodes: *Nodes,
        pub fn init(id: u64, nodes: *Nodes) A11ySubtreeBuilder {
            return .{ .id = id, .nodes = nodes };
        }
    };
    nodes: Nodes = .{},
    active: bool = true,
    duplicate: bool = false,
    node: ?Node = null,
    node_id: ?u64 = null,

    pub fn isActive(self: *const Accessibility) bool {
        return self.active;
    }
    pub const NodeCreator = struct {
        element_id: ?[]const u8,
        source_location: ?[]const u8,
    };
    pub fn beginTransaction(self: *Accessibility) Accessibility {
        return self.*;
    }
    pub fn endTransaction(_: *Accessibility) void {}
    pub fn rollback(self: *Accessibility, checkpoint: Accessibility) void {
        self.* = checkpoint;
    }
    pub fn beginElement(self: *Accessibility, id: u64, node: Node, bounds: Bounds, _: f32, creator: NodeCreator) !?A11ySubtreeBuilder {
        if (self.duplicate) return null;
        if (@import("builtin").mode == .debug) {
            try t.expectEqualStrings("button", creator.element_id.?);
            try t.expect(creator.source_location != null);
        }
        try t.expect(node.bounds.?.bounds.eql(bounds));
        self.node = node;
        self.node_id = id;
        self.nodes.depth += 1;
        return .init(id, &self.nodes);
    }
    pub fn endElement(self: *Accessibility, scope: ?A11ySubtreeBuilder) !void {
        if (scope != null) try self.nodes.pop();
    }
};

const Window = struct {
    pub const LayoutId = u32;
    pub const AvailableSpace = union(enum) {
        definite: g.Pixels,
        min_content,
        max_content,
        pub const default: @This() = .min_content;
    };
    pub const InspectorElementId = u64;
    pub const A11y = Accessibility;
    element_id_stack: elements.ElementIdStack = .init(t.allocator),
    dispatch: key.DispatchTree,
    offset: ?Point = null,
    focus_source: ?*const focus.FocusHandle = null,
    focus_assigned: bool = false,
    inspect: bool = true,
    inspector_paths: usize = 0,
    a11y: Accessibility = .{},
    measures: usize = 0,
    layouts: LayoutId = 0,
    hidden: usize = 0,
    renders: usize = 0,
    paints: usize = 0,

    fn init(cx: *const App) Window {
        return .{ .dispatch = .init(t.allocator, &cx.keymap, &cx.actions) };
    }
    fn deinit(self: *Window) void {
        self.element_id_stack.deinit();
        self.dispatch.deinit();
    }
    pub fn requestLayout(self: *Window, style: Style, children: []const LayoutId, _: *App) !LayoutId {
        try t.expectEqual(0, children.len);
        if (style.display == .none) self.hidden += 1;
        self.layouts += 1;
        return self.layouts;
    }
    pub fn computeLayout(self: *Window, _: LayoutId, _: E.Space, _: *App) void {
        self.measures += 1;
    }
    pub fn layoutBounds(self: *const Window, _: LayoutId) Bounds {
        return g.bounds(self.offset orelse @as(Point, .{}), g.size(g.px(30), g.px(20)));
    }
    pub fn pushDispatchNode(self: *Window, _: LayoutId) !key.DispatchNodeId {
        return self.dispatch.pushNode();
    }
    pub fn popDispatchNode(self: *Window) void {
        self.dispatch.popNode();
    }
    pub fn setActiveDispatchNode(self: *Window, node: key.DispatchNodeId) !void {
        try self.dispatch.setActiveNode(node);
    }
    pub fn pushAbsoluteElementOffset(self: *Window, offset: Point) !void {
        if (self.offset != null) return error.NestedOffset;
        self.offset = offset;
    }
    pub fn popAbsoluteElementOffset(self: *Window) void {
        self.offset = null;
    }
    pub fn hasFocus(self: *const Window) bool {
        return self.focus_assigned;
    }
    pub fn focusedHandle(self: *Window) ?focus.FocusHandle {
        return if (self.focus_assigned) self.focus_source.?.clone() else null;
    }
    pub fn inspectorEnabled(self: *Window) bool {
        return self.inspect;
    }
    pub fn buildInspectorElementId(self: *Window, path: *const elements.InspectorElementPath) !u64 {
        try t.expect(self.element_id_stack.matches(path.global_id));
        try t.expect(path.source_location.line != 0);
        self.inspector_paths += 1;
        return path.global_id.hash();
    }
    pub fn scaleFactor(_: *Window) f32 {
        return 2.625;
    }
};

const Resource = struct {
    value: usize,
    drops: *usize,
    pub fn deinit(self: *Resource) void {
        self.drops.* += 1;
    }
};

const Probe = struct {
    pub const RequestLayoutState = Resource;
    pub const PrepaintState = Resource;
    name: ?ElementId = .from("button"),
    drops: *usize,
    fail: enum { never, request, prepare, synthetic, paint } = .never,
    node: ?key.DispatchNodeId = null,
    seen_bounds: ?Bounds = null,
    reenter: ?*anyopaque = null,

    pub fn deinit(self: *Probe) void {
        self.drops.* += 1;
    }
    pub fn id(self: Probe, value: anytype) Probe {
        var result = self;
        result.name = .from(value);
        return result;
    }
    pub fn elementId(self: *const Probe) ?ElementId {
        return self.name;
    }
    pub fn sourceLocation(_: *const Probe) ?std.lang.SourceLocation {
        return @src();
    }
    pub fn a11yRole(_: *const Probe) ?Accessibility.Role {
        return .button;
    }
    pub fn writeA11yInfo(_: *const Probe, node: *Accessibility.Node) void {
        node.label = "click";
    }
    pub fn a11ySyntheticChildren(self: *Probe, state: *Resource, builder: *Accessibility.A11ySubtreeBuilder) !void {
        try t.expectEqual(1, builder.nodes.depth);
        if (self.fail == .synthetic) return error.SyntheticFailure;
        builder.nodes.labels += 1;
        state.value += 1;
    }

    fn check(self: *Probe, global: ?*const GlobalId, inspector: ?*const u64, w: *Window) !void {
        try t.expectEqual(self.name != null, global != null);
        if (global) |path| try t.expect(w.element_id_stack.matches(path.*));
        if (w.inspect) try t.expectEqual(w.element_id_stack.hash().value, inspector.?.*) else try t.expect(inspector == null);
    }

    pub fn requestLayout(self: *Probe, global: ?*const GlobalId, inspector: ?*const u64, w: *Window, cx: *App) !E.LayoutRequest(Resource) {
        try self.check(global, inspector, w);
        if (self.reenter) |raw| {
            const d: *E.Drawable(Probe) = @ptrCast(@alignCast(raw));
            try t.expectError(error.ReentrantDraw, d.requestLayout(w, cx));
        }
        if (self.fail == .request) return error.LayoutFailure;
        return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = .{ .value = 3, .drops = self.drops } };
    }

    pub fn prepaint(self: *Probe, global: ?*const GlobalId, inspector: ?*const u64, bounds: Bounds, req: *Resource, w: *Window, _: *App) !Resource {
        try self.check(global, inspector, w);
        self.node = w.dispatch.activeNodeId().?;
        self.seen_bounds = bounds;
        if (self.fail == .prepare) return error.PrepareFailure;
        if (w.focus_source != null) w.focus_assigned = true;
        req.value += 1;
        return .{ .value = 5, .drops = self.drops };
    }

    pub fn paint(self: *Probe, global: ?*const GlobalId, inspector: ?*const u64, bounds: Bounds, req: *Resource, prep: *Resource, w: *Window, _: *App) !void {
        try self.check(global, inspector, w);
        try t.expect(self.seen_bounds.?.eql(bounds));
        try t.expectEqual(self.node.?, w.dispatch.activeNodeId().?);
        if (self.fail == .paint) return error.PaintFailure;
        try t.expectEqual(4, req.value);
        prep.value += 1;
        w.paints += 1;
    }
};

test "element drawable transitions, layout cache, namespace identity, inspector, dispatch and accessibility" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var w = Window.init(&cx);
    defer w.deinit();
    var drops: usize = 0;
    var d = E.Drawable(Probe).init((Probe{ .name = null, .drops = &drops }).id("button"));
    d.element.reenter = &d;
    try t.expectError(error.InvalidPaintPhase, d.paint(&w, &cx));
    try t.expectError(error.InvalidPrepaintPhase, d.prepaint(&w, &cx));
    try w.element_id_stack.push(.from("root"));
    try t.expectEqual(1, try d.requestLayout(&w, &cx));
    try t.expectEqual(.request_layout, d.phase);
    try t.expectError(error.LayoutAlreadyRequested, d.requestLayout(&w, &cx));
    try t.expectFmt("root.button", "{f}", .{d.global_id.?});
    try t.expect((try d.layoutAsRoot(available, &w, &cx)).eql(g.size(g.px(30), g.px(20))));
    _ = try d.layoutAsRoot(available, &w, &cx);
    try t.expectEqual(1, w.measures);
    _ = try d.layoutAsRoot(.{ .width = .min_content, .height = .max_content }, &w, &cx);
    try t.expectEqual(2, w.measures);
    _ = w.element_id_stack.pop();
    try t.expectError(error.ChangedElementId, d.prepaint(&w, &cx));
    try w.element_id_stack.push(.from("root"));
    try d.prepaint(&w, &cx);
    try t.expectEqual(.prepaint, d.phase);
    try t.expectEqual(null, w.dispatch.activeNodeId());
    try t.expectEqual(0, w.a11y.nodes.depth);
    try t.expectEqual(1, w.a11y.nodes.labels);
    try t.expectEqual(1, w.inspector_paths);
    try t.expectEqual(d.global_id.?.accesskitNodeId(), w.a11y.node_id.?);
    try t.expectEqual(2.625, w.a11y.node.?.bounds.?.scale);
    try t.expectEqualStrings("click", w.a11y.node.?.label.?);
    try t.expectError(error.CannotMeasureAfterPrepaint, d.layoutAsRoot(available, &w, &cx));
    try t.expectError(error.InvalidPrepaintPhase, d.prepaint(&w, &cx));
    var painted = try d.paint(&w, &cx);
    try t.expectEqual(4, painted.request.value);
    try t.expectEqual(7, painted.prepaint.value);
    try t.expectEqual(.painted, d.phase);
    try t.expectEqual(1, w.element_id_stack.ids.items.len);
    try t.expectError(error.InvalidPaintPhase, d.paint(&w, &cx));
    d.deinit(t.allocator);
    try t.expectEqual(1, drops);
    painted.deinit();
    try t.expectEqual(3, drops);
}

test "element erased root offsets, downcast, focus discovery, arena invalidation and no double boxing" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var w = Window.init(&cx);
    defer w.deinit();
    var registry = try focus.FocusRegistry.init(t.allocator, t.io);
    defer registry.deinit();
    var source = try registry.allocate();
    defer source.deinit();
    w.focus_source = &source;
    w.inspect = false;
    const focus_id = ElementId.from(&source);
    try t.expectEqual(source.id, focus_id.focus_handle);
    var arena = try elements.ElementArena.init(t.allocator, 4096);
    defer arena.deinit();
    var scope = elements.ElementArenaScope.enter(&arena);
    var drops: usize = 0;
    var elem = try E.intoAny(Probe{ .drops = &drops });
    defer elem.deinit();
    const ptr = (try elem.downcastMut(Probe)).?;
    elem = try E.intoAnyElement(elem.intoAny());
    try t.expectEqual(ptr, (try elem.downcastMut(Probe)).?);
    try t.expectEqual(null, try elem.downcastMut(E.Empty));
    const at = g.point(g.px(9), g.px(15));
    var focused = (try elem.prepaintAsRoot(at, available, &w, &cx)).?;
    defer focused.deinit();
    try t.expect(focused.eql(source));
    try t.expectEqual(null, w.offset);
    try t.expect(ptr.seen_bounds.?.origin.eql(at));
    try elem.paint(&w, &cx);
    try t.expectEqual(2, drops);
    var second = try E.intoAny(Probe{ .name = null, .drops = &drops });
    defer second.deinit();
    _ = try second.requestLayout(&w, &cx);
    try t.expectEqual(null, try second.prepaintAt(.{}, &w, &cx));
    try second.paint(&w, &cx);
    try t.expectEqual(1, w.a11y.nodes.labels);
    try t.expectEqual(2, w.paints);
    scope.deinit();
    try t.expectEqual(6, drops);
    try t.expect(!elem.isValid());
    try t.expectError(error.InvalidArenaBox, elem.downcastMut(Probe));
    try t.expectError(error.InvalidArenaBox, elem.paint(&w, &cx));
    try t.expectError(error.InvalidArenaBox, elem.prepaintAt(.{}, &w, &cx));
    try t.expectEqual(null, w.offset);
}

test "element draw failures unwind dispatch, accessibility, offset, ID stacks and typed state" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    for ([_]@FieldType(Probe, "fail"){ .request, .prepare, .synthetic, .paint }) |fail| {
        var drops: usize = 0;
        var w = Window.init(&cx);
        defer w.deinit();
        var arena = try elements.ElementArena.init(t.allocator, 2048);
        defer arena.deinit();
        var scope = elements.ElementArenaScope.enter(&arena);
        var elem = try E.intoAny(Probe{ .fail = fail, .drops = &drops });
        defer elem.deinit();
        const result = elem.prepaintAsRoot(.{}, available, &w, &cx);
        switch (fail) {
            .request => try t.expectError(error.LayoutFailure, result),
            .prepare => try t.expectError(error.PrepareFailure, result),
            .synthetic => try t.expectError(error.SyntheticFailure, result),
            .paint => {
                try t.expectEqual(null, try result);
                try t.expectError(error.PaintFailure, elem.paint(&w, &cx));
            },
            .never => unreachable,
        }
        if (fail != .paint) {
            try t.expectEqual(null, w.dispatch.activeNodeId());
            try t.expectEqual(null, w.a11y.node);
        }
        try t.expectEqual(null, w.offset);
        try t.expectEqual(0, w.a11y.nodes.depth);
        try t.expect(w.element_id_stack.matches(.{}));
        try t.expectError(error.InvalidPaintPhase, elem.paint(&w, &cx));
        scope.deinit();
        const expected: usize = switch (fail) {
            .request => 1,
            .prepare => 2,
            else => 3,
        };
        try t.expectEqual(expected, drops);
    }
}

test "element duplicate, inactive and anonymous accessibility nodes skip synthetic children" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var drops: usize = 0;
    for (0..3) |i| {
        var w = Window.init(&cx);
        defer w.deinit();
        w.a11y.duplicate = i == 0;
        w.a11y.active = i != 1;
        var d = E.Drawable(Probe).init(.{ .drops = &drops, .name = if (i == 2) null else .from("id") });
        defer d.deinit(t.allocator);
        _ = try d.layoutAsRoot(available, &w, &cx);
        try d.prepaint(&w, &cx);
        try t.expectEqual(0, w.a11y.nodes.labels);
        try t.expectEqual(null, w.a11y.node_id);
        var out = try d.paint(&w, &cx);
        defer out.deinit();
        try t.expectEqual(6, out.prepaint.value);
    }
    try t.expectEqual(9, drops);
}

const Parent = struct {
    const Methods = E.ParentElement(Parent);
    const child = Methods.child;
    const children = Methods.children;
    entries: std.ArrayList(AnyElement) = .empty,
    fail_after: ?usize = null,

    pub fn extend(self: *Parent, inputs: []const AnyElement) !void {
        if (self.entries.items.len == self.fail_after) return error.Full;
        try self.entries.appendSlice(t.allocator, inputs);
    }
    pub fn deinit(self: *Parent) void {
        for (self.entries.items) |*elem| elem.deinit();
        self.entries.deinit(t.allocator);
    }
};

const Stateless = struct {
    pub fn render(_: Stateless, window: *Window, _: *App) E.Empty {
        window.renders += 1;
        return .{};
    }
};

const Stateful = struct {
    count: usize = 0,
    pub fn render(self: *Stateful, window: *Window, cx: *app.Context(Stateful)) !E.Empty {
        self.count += 1;
        window.renders += 1;
        const last = window.element_id_stack.ids.getLast();
        try t.expect(last.view.eql(cx.entityId()));
        return .{};
    }
};

const Converted = struct {
    pub fn intoElement(_: Converted) !E.Empty {
        return .{};
    }
};

test "element parent accepts mixed children, iterators, deferred RenderOnce and live Entity renders" {
    const Iter = struct {
        remaining: usize = 2,
        pub fn next(self: *@This()) ?Converted {
            if (self.remaining == 0) return null;
            self.remaining -= 1;
            return .{};
        }
    };
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var w = Window.init(&cx);
    defer w.deinit();
    var view = try cx.create(Stateful{});
    defer view.deinit();
    var arena = try elements.ElementArena.init(t.allocator, 4096);
    defer arena.deinit();
    var scope = elements.ElementArenaScope.enter(&arena);
    defer scope.deinit();
    var parent = Parent{};
    defer parent.deinit();
    _ = try (try parent.child(E.Empty{})).children(.{ Stateless{}, try view.clone(), Converted{} });
    var iter = Iter{};
    _ = try parent.children(&iter);
    const extra = [_]E.Empty{ .{}, .{} };
    _ = try parent.children(extra[0..]);
    try t.expectEqual(8, parent.entries.items.len);
    try t.expectEqual(0, w.renders);
    for (parent.entries.items) |*child| {
        _ = try child.requestLayout(&w, &cx);
        try t.expectEqual(null, try child.prepaint(&w, &cx));
        try child.paint(&w, &cx);
    }
    try t.expectEqual(1, view.read(&cx).count);
    try t.expectEqual(2, w.renders);
    try t.expectEqual(8, w.hidden);
    try t.expect(w.element_id_stack.matches(.{}));
}

test "element parent failure disposes every consumed handle including remaining tuple entries" {
    var arena = try elements.ElementArena.init(t.allocator, 4096);
    defer arena.deinit();
    var scope = elements.ElementArenaScope.enter(&arena);
    defer scope.deinit();
    var parent = Parent{ .fail_after = 1 };
    defer parent.deinit();
    try t.expectError(error.Full, parent.children(.{ E.Empty{}, E.Empty{}, try E.intoAny(E.Empty{}) }));
    try t.expectEqual(1, parent.entries.items.len);
    const erased = [_]AnyElement{ try E.intoAny(E.Empty{}), try E.intoAny(E.Empty{}) };
    try t.expectError(error.Full, parent.children(&erased));
}

test "element arena allocation failure drops concrete input, and erased Element protocol forwards state" {
    var drops: usize = 0;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var small = try elements.ElementArena.init(failing.allocator(), 4);
    defer small.deinit();
    {
        var scope = elements.ElementArenaScope.enter(&small);
        defer scope.deinit();
        var prebuilt = try E.intoAny(Probe{ .drops = &drops });
        defer prebuilt.deinit();
        try t.expect(prebuilt.box == .heap);
        failing.fail_index = failing.alloc_index;
        try t.expectError(error.OutOfMemory, E.intoAny(Probe{ .drops = &drops }));
        try t.expectEqual(1, drops);
    }
    try t.expectEqual(2, drops);
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var w = Window.init(&cx);
    defer w.deinit();
    defer elements.deinitThreadElementArena();
    var d = elements.Drawable(Window, AnyElement).init(try elements.intoAnyElement(Window, elements.Empty(Window){}));
    defer d.deinit(t.allocator);
    _ = try d.requestLayout(&w, &cx);
    try d.prepaint(&w, &cx);
    var painted = try d.paint(&w, &cx);
    defer painted.deinit();
    try t.expectEqual(1, w.hidden);
}

test "element fluent builder preserves conditional transformations" {
    const F = elements.FluentBuilder(usize);
    const Ops = struct {
        fn double(n: usize) usize {
            return n * 2;
        }
        fn next(n: usize) usize {
            return n + 1;
        }
        fn add(n: usize, m: usize) usize {
            return n + m;
        }
        fn positive(n: usize) bool {
            return n != 0;
        }
    };
    const some: ?usize = 3;
    const none: ?usize = null;
    try t.expectEqual(4, F.when(2, true, Ops.double));
    try t.expectEqual(3, F.whenElse(2, false, Ops.double, Ops.next));
    try t.expectEqual(5, F.whenSome(2, some, Ops.add));
    try t.expectEqual(2, F.whenSome(2, none, Ops.add));
    try t.expectEqual(4, F.whenNone(2, none, Ops.double));
    try t.expect(F.map(3, Ops.positive));
}
