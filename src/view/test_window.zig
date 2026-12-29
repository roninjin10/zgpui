//! Window for the Apache-2.0 Zig rewrite of crates/gpui/src/view.rs.
//! Run identical draw tests with a direct scene and with Frame(P).
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const view = @import("../view.zig");
const elem = @import("../element.zig");
const App = @import("../app.zig").App;
const entity = @import("../entity.zig");
const key = @import("../key_dispatch.zig");
const focus = @import("../focus.zig");
const layout = @import("../layout.zig");
const g = @import("../geometry.zig");
const line = @import("../line_layout.zig");
const style = @import("../style.zig");
const scene = @import("../scene.zig");
const accessibility = @import("../a11y.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const Phase = @import("../profiler.zig").ViewPhase;
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const Id = entity.EntityId;
const GlobalId = elem.GlobalElementId;
const Node = key.DispatchNodeId;
const Mask = style.ContentMask(g.Pixels);

/// Direct drawing exercises the Window protocol even when building this
/// module in isolation. Every deferred layout is a fresh draw in this mode.
const DirectFrame = struct {
    dispatch_tree: key.DispatchTree,
    scene: scene.Scene = .init(a),
    focus: ?focus.FocusId = null,

    fn deinit(self: *DirectFrame) void {
        self.dispatch_tree.deinit();
        self.scene.deinit();
    }

    pub fn wasViewRendered(self: *const DirectFrame, id: Id) bool {
        var path = self.dispatch_tree.viewPathReversed(id);
        return path.next() != null;
    }

    pub fn insertPrimitive(self: *DirectFrame, value: anytype) !void {
        try self.scene.insertPrimitive(value);
    }
};

fn DirectPass(comptime W: type) type {
    const Element = elem.AnyElement(W);
    return struct {
        pub fn prepaintView(w: *W, id: Id, global_id: ?*const GlobalId, bounds: Bounds, body: *?Element, cx: *App, render: anytype) anyerror!void {
            try t.expect(w.element_id_stack.matches(global_id.?.*));
            try w.setViewId(id);
            try w.pushRenderedView(id);
            defer w.popRenderedView();
            var acquired = if (body.*) |*child| try child.prepaint(w, cx) else blk: {
                body.* = try entity.invoke(render, .{ w, cx });
                try t.expectError(error.ViewAlreadyRendered, entity.invoke(render, .{ w, cx }));
                break :blk try body.*.?.prepaintAsRoot(bounds.origin, W.AvailableSpace.fromSize(bounds.size), w, cx);
            };
            if (acquired) |*handle| handle.deinit();
        }

        pub fn paintView(w: *W, id: Id, _: bool, global_id: ?*const GlobalId, body: *?Element, cx: *App) anyerror!void {
            try t.expect(w.element_id_stack.matches(global_id.?.*));
            try w.pushRenderedView(id);
            defer w.popRenderedView();
            try body.*.?.paint(w, cx);
        }
    };
}

pub fn Window(comptime Records: ?type) type {
    return struct {
        const W = @This();
        const E = elem.Elements(W);
        const V = view.Views(W);
        const Methods = view.WindowMethods(W);
        const Pass = if (Records) |F| F.WindowMethods(W) else DirectPass(W);
        const Frame = if (Records) |F| F.Frame(struct {
            pub const Element = E.AnyElement;
            pub const InputHandler = u8;
            pub const TooltipRequest = u8;
            pub const MouseListener = u8;
        }) else DirectFrame;

        pub const LayoutId = layout.LayoutId;
        pub const AvailableSpace = layout.AvailableSpace;
        pub const InspectorElementId = u64;
        pub const A11y = accessibility;
        pub const viewElement = Methods.viewElement;
        pub const withRenderedView = Methods.withRenderedView;
        pub const pushRenderedView = Methods.pushRenderedView;
        pub const popRenderedView = Methods.popRenderedView;
        pub const currentView = Methods.currentView;
        pub const setViewId = Methods.setViewId;
        pub const markViewDirty = Methods.markViewDirty;
        pub const wasViewRendered = Methods.wasViewRendered;
        pub const transact = Pass.transact;
        pub const prepaintView = Pass.prepaintView;
        pub const paintView = Pass.paintView;

        rendered_frame: Frame,
        engine: layout.LayoutEngine(void) = .init(a),
        element_id_stack: elem.ElementIdStack = .init(a),
        element_states: elem.ElementStates = .init(a),
        rendered_entity_stack: std.ArrayList(Id) = .empty,
        offsets: std.ArrayList(Point) = .empty,
        layouts: line.LineLayoutCache,
        font_generation: std.atomic.Value(usize) = .init(1),
        a11y: A11y.A11y,
        arena: elem.ElementArena,
        focus_target: ?*const focus.FocusHandle = null,
        refreshing: bool = false,
        picking: bool = false,
        inspector: bool = false,
        inspected: ?std.lang.SourceLocation = null,
        opacity: f32 = 1,
        paint_opacity: ?f32 = null,
        rem: g.Pixels = g.px(16),
        text: style.TextStyle = .{},
        mask: Mask = .{ .bounds = g.bounds(g.point(g.px(0), g.px(0)), g.size(g.px(480), g.px(320))) },
        hovered: bool = false,
        track_group: bool = false,
        group_hitbox: ?scene.HitboxId = null,
        animation_frames: usize = 0,
        root_size: g.Size(g.Pixels) = .{},
        last_style: style.Style = .{},
        creates: usize = 0,
        paints: usize = 0,
        prepaints: usize = 0,
        resolutions: usize = 0,
        erased_resolutions: usize = 0,
        replacement: ?V.ErasedRender = null,
        patch_component: bool = false,
        patched_renders: usize = 0,
        profile_depth: usize = 0,
        profiles: [3]usize = @splat(0),
        last_profile: []const u8 = "",
        fail: enum { never, profile, render, layout, prepaint, paint } = .never,

        // Initialize in place. Frame borrows the element-state map, while
        // LineLayoutCache borrows the font generation and shaping context.
        pub fn init(self: *W, cx: *App) !void {
            self.* = .{ .rendered_frame = undefined, .layouts = undefined, .a11y = undefined, .arena = undefined };
            self.layouts = .init(a, self, &self.font_generation);
            errdefer self.layouts.deinit();
            self.arena = try .init(a, 16 * 1024);
            errdefer self.arena.deinit();
            self.a11y = try .init(a, t.io, .{});
            errdefer self.a11y.deinit();
            var tree = key.DispatchTree.init(a, &cx.keymap, &cx.actions);
            errdefer tree.deinit();
            self.rendered_frame = if (Records != null) try .init(a, tree, &self.element_states) else .{ .dispatch_tree = tree };
        }
        pub fn deinit(self: *W) void {
            self.arena.deinit();
            self.rendered_frame.deinit();
            self.engine.deinit();
            self.element_states.deinit();
            self.element_id_stack.deinit();
            self.rendered_entity_stack.deinit(a);
            self.offsets.deinit(a);
            self.layouts.deinit();
            self.a11y.deinit();
        }

        pub fn begin(self: *W, cx: *App) !void {
            cx.entities.clearAccessed();
            try self.a11y.startFrame(self.mask.bounds.size, self.scaleFactor());
            if (Records != null) {
                try self.rendered_frame.beginFrame();
            } else {
                self.rendered_frame.dispatch_tree.deinit();
                self.rendered_frame.dispatch_tree = .init(a, &cx.keymap, &cx.actions);
                self.rendered_frame.scene.clear();
                self.rendered_frame.focus = null;
                try self.element_states.beginFrame();
            }
        }

        pub fn preparePaint(self: *W) !void {
            if (Records != null) try self.rendered_frame.preparePaint();
            if (self.paint_opacity) |value| self.opacity = value;
        }

        pub fn finish(self: *W) !void {
            if (Records != null) {
                _ = try self.rendered_frame.finishFrame(true);
                self.engine.clearDropping(self.rendered_frame.freed.layout_scopes.items);
            } else {
                const tree = &self.rendered_frame.dispatch_tree;
                try tree.publish(if (tree.nodes.items.len != 0) @fromBackingInt(0) else null);
                try self.rendered_frame.scene.finish();
                try self.element_states.endFrame();
                self.engine.clear();
            }
            if (try self.a11y.finishFrame(.{})) |update| {
                var owned = update;
                owned.deinit();
            }
            self.layouts.finishFrame();
            self.refreshing = false;
            try self.expectBalanced();
        }

        pub fn expectBalanced(self: *W) !void {
            try t.expectEqual(0, self.rendered_entity_stack.items.len);
            try t.expectEqual(0, self.offsets.items.len);
            try t.expectEqual(0, self.profile_depth);
            try t.expect(self.element_id_stack.matches(.{}));
            try t.expectEqual(0, self.element_states.borrows);
            try t.expectEqual(0, self.a11y.transaction_depth);
            if (Records != null) try t.expect(self.rendered_frame.records.isAtRoot());
        }

        pub fn draw(self: *W, value: anytype, cx: *App) !void {
            var scope = elem.ElementArenaScope.enter(&self.arena);
            defer scope.deinit();
            var root = try E.intoAnyElement(value);
            defer root.deinit();
            try self.begin(cx);
            self.root_size = try root.layoutAsRoot(AvailableSpace.maxSize(), self, cx);
            var acquired = try root.prepaint(self, cx);
            defer if (acquired) |*handle| handle.deinit();
            if (self.focus_target) |expected| try t.expectEqual(expected.id, acquired.?.id);
            try self.preparePaint();
            try root.paint(self, cx);
            try self.finish();
        }

        pub fn requestLayout(self: *W, patch: style.Style, children: []const LayoutId, _: *App) !LayoutId {
            if (self.fail == .layout) return error.LayoutFailed;
            self.last_style = patch;
            const path = self.element_id_stack.hash();
            const scope = if (Records != null) path.mixDepth(self.rendered_frame.records.depth()) else path;
            if (Records != null) try self.rendered_frame.records.pushLayoutScope(scope);
            return self.engine.requestLayout(scope.value, .fromStyle(&patch), self.rem, self.scaleFactor(), children);
        }
        pub fn computeLayout(self: *W, id: LayoutId, space: E.Space, _: *App) !void {
            try self.engine.computeLayout(id, space, self.scaleFactor(), {});
        }
        pub fn layoutBounds(self: *W, id: LayoutId) !Bounds {
            return (try self.engine.layoutBounds(id, self.scaleFactor())).add(self.offsets.getLastOrNull() orelse .{});
        }
        pub fn pushAbsoluteElementOffset(self: *W, offset: Point) !void {
            try self.offsets.append(a, offset);
        }
        pub fn popAbsoluteElementOffset(self: *W) void {
            _ = self.offsets.pop().?;
        }
        pub fn pushDispatchNode(self: *W, _: LayoutId) !Node {
            if (Records != null) return self.rendered_frame.pushDispatchNode();
            return self.rendered_frame.dispatch_tree.pushNode();
        }
        pub fn popDispatchNode(self: *W) void {
            self.rendered_frame.dispatch_tree.popNode();
        }
        pub fn setActiveDispatchNode(self: *W, id: Node) !void {
            try self.rendered_frame.dispatch_tree.setActiveNode(id);
        }
        pub fn inspectorEnabled(self: *W) bool {
            return self.inspector;
        }
        pub fn buildInspectorElementId(self: *W, path: *const elem.InspectorElementPath) !u64 {
            try t.expect(self.element_id_stack.matches(path.global_id));
            self.inspected = path.source_location;
            return path.global_id.hash();
        }
        pub fn isInspectorPicking(self: *W, _: *App) bool {
            return self.picking;
        }
        pub fn hasFocus(self: *W) bool {
            return self.rendered_frame.focus != null;
        }
        pub fn focusedId(self: *W) ?focus.FocusId {
            return if (self.focus_target) |handle| handle.id else null;
        }
        pub fn focusedHandle(self: *W) ?focus.FocusHandle {
            return if (self.hasFocus()) self.focus_target.?.clone() else null;
        }
        pub fn scaleFactor(_: *W) f32 {
            return 2;
        }
        pub fn contentMask(self: *W) Mask {
            return self.mask;
        }
        pub fn textStyle(self: *W) style.TextStyle {
            return self.text;
        }
        pub fn remSize(self: *W) g.Pixels {
            return self.rem;
        }
        pub fn elementOpacity(self: *W) f32 {
            return self.opacity;
        }
        pub fn isA11yActive(self: *W) bool {
            return self.a11y.isActive();
        }
        pub fn requestAnimationFrame(self: *W) void {
            self.animation_frames += 1;
        }
        pub fn lookupGroup(self: *W, _: SharedString) ?Records.?.GroupState {
            return if (self.group_hitbox != null) .{ .depth = 0, .contains_mouse = self.hovered } else null;
        }
        pub fn isHovered(self: *W, _: scene.HitboxId) bool {
            return self.hovered;
        }
        pub fn currentGroupHitbox(self: *W, _: SharedString) ?scene.HitboxId {
            return self.group_hitbox;
        }

        pub fn recordGroup(self: *W) !void {
            if (Records == null or !self.track_group) return;
            const store = &self.rendered_frame.records;
            if (self.group_hitbox) |hit| {
                var cell = try store.bindOuterGroup(.newStatic("outer"), hit, 0, self.hovered, self.hovered);
                cell.deinit();
            } else {
                try store.recordMissingOuterGroup(.newStatic("outer"));
            }
        }
        pub fn beginViewProfile(self: *W) !usize {
            if (self.fail == .profile) return error.ProfileFailed;
            self.profile_depth += 1;
            return self.profile_depth;
        }
        pub fn endViewProfile(self: *W, depth: usize, name: []const u8, phase: Phase) void {
            std.debug.assert(depth == self.profile_depth);
            self.profile_depth -= 1;
            self.profiles[@backingInt(phase)] += 1;
            self.last_profile = name;
        }
        pub const PatchComponent = struct {
            pub fn render(_: @This(), _: *W, _: *App) E.Empty {
                return .{};
            }
            fn replacementRender(_: @This(), window: *W, _: *App) anyerror!E.AnyElement {
                window.patched_renders += 1;
                return E.intoAnyElement(E.Empty{});
            }
        };
        pub fn resolveViewRender(self: *W, function: anytype) @TypeOf(function) {
            self.resolutions += 1;
            if (@TypeOf(function) == V.ErasedRender) {
                self.erased_resolutions += 1;
                return self.replacement orelse function;
            }
            if (@TypeOf(function) == @TypeOf(&PatchComponent.replacementRender) and self.patch_component)
                return PatchComponent.replacementRender;
            return function;
        }
        pub fn layoutLine(self: *W, _: std.mem.Allocator, text: []const u8, size: g.Pixels, _: []const line.FontRun) !line.LineLayout {
            self.creates += 1;
            return .{ .font_size = size, .len = text.len, .width = size.mul(@as(f32, @floatFromInt(text.len))) };
        }
    };
}
