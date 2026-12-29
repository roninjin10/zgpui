//! End-to-end layout, dispatch and accessibility through an erased element.
//! This window has a real Zafi tree and a real GPUI accessibility adapter.
const std = @import("std");
const t = std.testing;
const elem = @import("../element.zig");
const a = @import("../a11y.zig");
const g = @import("../geometry.zig");
const lay = @import("../layout.zig");
const App = @import("../app.zig").App;
const key = @import("../key_dispatch.zig");
const Style = @import("../style.zig").Style;

const W = struct {
    pub const LayoutId = lay.LayoutId;
    pub const AvailableSpace = lay.AvailableSpace;
    pub const A11y = a;
    engine: lay.LayoutEngine(void) = .init(t.allocator),
    element_id_stack: elem.ElementIdStack = .init(t.allocator),
    a11y: a.A11y,
    dispatch: key.DispatchTree,

    pub fn pushDispatchNode(self: *W, _: LayoutId) !key.DispatchNodeId {
        return self.dispatch.pushNode();
    }
    pub fn popDispatchNode(self: *W) void {
        self.dispatch.popNode();
    }
    pub fn setActiveDispatchNode(self: *W, id: key.DispatchNodeId) !void {
        try self.dispatch.setActiveNode(id);
    }
    pub fn currentView(_: *W) a.EntityId {
        return .fromU64(1);
    }
    pub fn scaleFactor(_: *W) f32 {
        return 2.625;
    }
    pub fn requestLayout(self: *W, style: Style, children: []const LayoutId, _: *App) !LayoutId {
        return self.engine.requestLayout(self.element_id_stack.hash().value, .fromStyle(&style), g.px(16), 2.625, children);
    }
    pub fn computeLayout(self: *W, id: LayoutId, space: lay.Constraints, _: *App) !void {
        try self.engine.computeLayout(id, space, 2.625, {});
    }
    pub fn layoutBounds(self: *W, id: LayoutId) !a.Bounds {
        return self.engine.layoutBounds(id, 2.625);
    }
    pub fn deinit(self: *W) void {
        self.dispatch.deinit();
        self.a11y.deinit();
        self.engine.deinit();
        self.element_id_stack.deinit();
    }
};

const E = elem.Elements(W);
const Leaf = struct {
    pub const RequestLayoutState = void;
    pub const PrepaintState = void;
    pub fn id(_: *const Leaf) ?elem.ElementId {
        return .from("edge");
    }
    pub fn a11yRole(_: *const Leaf) ?a.Role {
        return .button;
    }
    pub fn requestLayout(_: *Leaf, _: ?*const elem.GlobalElementId, _: ?*const void, w: *W, cx: *App) !E.LayoutRequest(void) {
        const v = g.px(786.0 / 2.625);
        return .{ .layout_id = try w.requestLayout(.{ .size = .{ .width = .from(v), .height = .from(v) } }, &.{}, cx), .state = {} };
    }
    pub fn prepaint(_: *Leaf, _: ?*const elem.GlobalElementId, _: ?*const void, _: a.Bounds, _: *void, _: *W, _: *App) void {}
    pub fn paint(_: *Leaf, _: ?*const elem.GlobalElementId, _: ?*const void, _: a.Bounds, _: *void, _: *void, _: *W, _: *App) void {}
    pub fn a11ySyntheticChildren(_: *Leaf, _: *void, builder: *a.A11ySubtreeBuilder) !void {
        try t.expect(try builder.pushChild(builder.syntheticNodeId("label"), .text("edge")));
    }
};

test "element layout and accessibility agree on device edges and synthetic descendants" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var w: W = .{ .a11y = try a.A11y.init(t.allocator, t.io, .{}), .dispatch = .init(t.allocator, &cx.keymap, &cx.actions) };
    defer w.deinit();
    var callbacks = w.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try w.a11y.startFrame(g.size(g.px(600), g.px(600)), 2.625);
    var arena = try elem.ElementArena.init(t.allocator, 4096);
    defer arena.deinit();
    var scope = elem.ElementArenaScope.enter(&arena);
    defer scope.deinit();
    var leaf: elem.AnyElement(W) = try elem.intoAnyElement(W, Leaf{});
    defer leaf.deinit();
    _ = try leaf.layoutAsRoot(lay.AvailableSpace.maxSize(), &w, &cx);
    try t.expectEqual(null, try leaf.prepaint(&w, &cx));
    try leaf.paint(&w, &cx);
    var final = (try w.a11y.finishFrame(.{})).?;
    defer final.deinit();
    const button = final.get(elem.ElementId.from("edge").hash()).?;
    try t.expectEqual(786, button.bounds.?.x1);
    try t.expectEqual(786, button.bounds.?.y1);
    try t.expectEqual(1, button.children.len);
    try t.expectEqualStrings("edge", final.get(button.children[0]).?.value.?);
}
