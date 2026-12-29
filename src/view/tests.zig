//! Integration tests for crates/gpui/src/view.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const t = std.testing;
const view = @import("../view.zig");
const app = @import("../app.zig");
const elem = @import("../element.zig");
const entity = @import("../entity.zig");
const layout = @import("../layout.zig");
const builtin = @import("builtin");
const focus = @import("../focus.zig");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const App = app.App;
const Id = entity.EntityId;
const E = elem.Elements(W);
const V = view.Views(W);
const W = @import("test_window.zig").Window(null);

test "view strong and weak handles preserve downcasts and do not resurrect entities" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var erased = V.AnyView.init(try cx.create(view.EmptyView{}));
    defer erased.deinit();
    var weak = erased.downgrade();
    defer weak.deinit();
    try t.expectError(error.TypeMismatch, erased.downcast(u32));
    try t.expect(erased.entityType().is(view.EmptyView));
    var typed = try erased.downcast(view.EmptyView);
    var other = V.AnyWeakView.init(typed.downgrade());
    defer other.deinit();
    try t.expect(other.eql(&weak));
    var copy = (try weak.upgrade()).?;
    defer copy.deinit();
    typed.deinit();
    try t.expect(weak.entityId().eql(copy.entityId()));
    copy.deinit();
    try t.expectEqual(null, try weak.upgrade());
    try cx.flush();
    try t.expectEqual(null, try other.upgrade());
}

const scene = @import("../scene.zig");
const Bounds = g.Bounds(g.Pixels);
const GlobalId = elem.GlobalElementId;
const a = t.allocator;

pub fn box(width: f32) style.StyleRefinement {
    return .{ .size = .{ .width = .from(g.px(width)), .height = .from(g.px(24)) } };
}

/// Shared concrete widgets for the isolated and combined suites. The child
/// of a reactive view is a consuming component with an identified leaf.
pub fn Widgets(comptime Window: type) type {
    return struct {
        const UI = elem.Elements(Window);
        pub const Counter = struct {
            renders: usize = 0,
            value: u8 = 1,
            paint_read: ?*const entity.Entity(u8) = null,

            pub fn render(self: *Counter, w: *Window, cx: *app.Context(Counter)) !Component {
                self.renders += 1;
                try t.expect(w.currentView().eql(cx.entityId()));
                try t.expect(w.element_id_stack.ids.getLast().view.eql(cx.entityId()));
                if (w.fail == .render) return error.RenderFailed;
                return .{ .id = cx.entityId(), .value = self.value, .paint_read = self.paint_read };
            }

            pub fn increment(self: *Counter, cx: *app.Context(Counter)) void {
                self.value +%= 1;
                cx.notify();
            }
        };

        pub const Component = struct {
            id: Id,
            value: u8,
            paint_read: ?*const entity.Entity(u8) = null,

            pub fn render(self: Component, w: *Window, _: *App) !Leaf {
                try t.expectEqualStrings(@typeName(Component), w.element_id_stack.ids.getLast().name);
                try t.expect(w.currentView().eql(self.id));
                return .{ .owner = self.id, .value = self.value, .paint_read = self.paint_read };
            }
        };

        pub const Leaf = struct {
            pub const RequestLayoutState = u64;
            pub const PrepaintState = Bounds;
            owner: Id,
            value: u8,
            paint_read: ?*const entity.Entity(u8),

            pub fn id(_: *const Leaf) ?elem.ElementId {
                return .from("leaf");
            }
            pub fn a11yRole(_: *const Leaf) ?Window.A11y.Role {
                return .button;
            }

            fn check(self: *Leaf, global: *const GlobalId, w: *Window) !u64 {
                const path = global.ids;
                try t.expect(w.currentView().eql(self.owner));
                try t.expect(w.element_id_stack.matches(global.*));
                try t.expect(path[path.len - 3].view.eql(self.owner));
                try t.expectEqualStrings(@typeName(Component), path[path.len - 2].name);
                try t.expectEqualStrings("leaf", path[path.len - 1].name);
                return global.hash();
            }

            pub fn requestLayout(self: *Leaf, global: ?*const GlobalId, _: ?*const u64, w: *Window, cx: *App) !UI.LayoutRequest(u64) {
                return .{ .layout_id = try w.requestLayout(box(36).resolve(), &.{}, cx), .state = try self.check(global.?, w) };
            }
            pub fn prepaint(self: *Leaf, global: ?*const GlobalId, _: ?*const u64, bounds: Bounds, hash: *u64, w: *Window, _: *App) !Bounds {
                try t.expectEqual(hash.*, try self.check(global.?, w));
                w.prepaints += 1;
                if (w.focusedId()) |fid| {
                    try w.rendered_frame.dispatch_tree.setFocusId(fid);
                    w.rendered_frame.focus = fid;
                }
                (try w.layouts.layoutLine("prepaint", g.px(12), &.{}, null)).release();
                if (w.fail == .prepaint) return error.PrepaintFailed;
                return bounds;
            }
            pub fn paint(self: *Leaf, global: ?*const GlobalId, _: ?*const u64, bounds: Bounds, hash: *u64, prepared: *Bounds, w: *Window, cx: *App) !void {
                try t.expectEqual(hash.*, try self.check(global.?, w));
                try t.expect(prepared.eql(bounds));
                if (w.fail == .paint) return error.PaintFailed;
                try w.recordGroup();
                w.paints += 1;
                const extra = if (self.paint_read) |dep| (try cx.entities.tryRead(dep)).* else 0;
                (try w.layouts.layoutLine("paint", g.px(12), &.{}, null)).release();
                try w.rendered_frame.insertPrimitive(scene.Quad{
                    .bounds = bounds.scale(w.scaleFactor()),
                    .content_mask = .{ .bounds = w.mask.bounds.scale(w.scaleFactor()) },
                    .border_color = .{ .h = @as(f32, @floatFromInt(self.value +% extra)) / 256 },
                });
            }
        };
    };
}

const Parts = Widgets(W);

test "view nested typed and erased render paths use real Zafi layout, focus, scene and debug metadata" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var registry = try focus.FocusRegistry.init(a, t.io);
    defer registry.deinit();
    var target = try registry.allocate();
    defer target.deinit();
    w.focus_target = &target;
    var handle = try cx.create(Parts.Counter{});
    defer handle.deinit();
    var erased = V.AnyView.from(try handle.clone());
    defer erased.deinit();
    var weak = erased.downgrade();
    defer weak.deinit();
    var weak_copy = weak.clone();
    defer weak_copy.deinit();
    var restored = (try weak_copy.upgrade()).?;
    defer restored.deinit();
    try t.expect(erased.eql(&restored));
    var buffer: [1024]u8 = undefined;
    try t.expect(std.mem.containsAtLeast(u8, try std.fmt.bufPrint(&buffer, "{f}", .{restored}), 1, @typeName(Parts.Counter)));
    try t.expect(std.mem.startsWith(u8, try std.fmt.bufPrint(&buffer, "{f}", .{weak}), "AnyWeakView"));
    try t.expect(view.Render(W, Parts.Counter).Output == Parts.Component);
    try t.expect(view.RenderOnce(W, Parts.Component).Output == Parts.Leaf);
    try t.expect(view.AnyView(W) == V.AnyView);
    try t.expect(view.AnyWeakView(W) == V.AnyWeakView);
    try t.expect(E.IntoElement(entity.Entity(Parts.Counter)) == view.ViewElement(W, entity.Entity(Parts.Counter)));
    try t.expect(E.IntoElement(Parts.Component) == V.ViewElement(Parts.Component));
    try t.expect(view.View(W, Parts.Component).entityId(&.{ .id = handle.entityId(), .value = 0 }) == null);
    try w.draw(try handle.clone(), &cx);
    try t.expect(w.wasViewRendered(handle.entityId()));
    try t.expect(w.root_size.eql(g.size(g.px(36), g.px(24))));
    try t.expectEqual(1, w.rendered_frame.scene.quads.items.len);
    try t.expectEqual(72, w.rendered_frame.scene.quads.items[0].bounds.size.width.value);
    var batches = w.rendered_frame.scene.batches();
    try t.expect(batches.next().? == .quads);
    try t.expectEqual(null, batches.next());
    try t.expectEqualStrings(@typeName(Parts.Counter), w.last_profile);
    try t.expectEqual([3]usize{ 1, 1, 1 }, w.profiles);
    try t.expectEqual(0, w.erased_resolutions);

    var callbacks = w.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try w.draw(try restored.clone(), &cx);
    try t.expectEqual(2, handle.read(&cx).renders);
    try t.expectEqual(1, w.erased_resolutions);
    try t.expectEqual(5, w.resolutions);
    try t.expectEqualStrings(@typeName(Parts.Counter), w.last_profile);
    if (builtin.mode == .debug) try t.expectEqualStrings(@typeName(Parts.Counter), w.a11y.nodeCreator(handle.entityId(), null, null).view.?);
    const hash = elem.PathHash.fromPath(&.{ .from(handle.entityId()), .from(@typeName(Parts.Component)), .from("leaf") });
    const update = w.a11y.lastA11yTreeUpdate().?;
    try t.expectEqual(72, update.get(hash.accesskitNodeId()).?.bounds.?.x1);
    try t.expectEqual(2, w.paints);
    try t.expectEqual(2, w.creates);
}

test "view cached layout refines the default style, defers rendering, and bypasses the cache while picking" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.create(Parts.Counter{});
    defer handle.deinit();
    const site = @src();
    w.inspector = true;
    {
        var scope = elem.ElementArenaScope.enter(&w.arena);
        defer scope.deinit();
        const erased = V.AnyView.from(try handle.clone());
        const cached = erased.cached(box(108)).withSource(site);
        try t.expect(cached.id().?.view.eql(handle.entityId()));
        var root = try E.intoAnyElement(cached);
        defer root.deinit();
        try w.begin(&cx);
        const size = try root.layoutAsRoot(layout.AvailableSpace.maxSize(), &w, &cx);
        try t.expectEqual(108, size.width.value);
        try t.expectEqual(style.Display.block, w.last_style.display);
        try t.expectEqual(0, handle.read(&cx).renders);
        if (builtin.mode == .debug) try t.expectEqual(site.line, w.inspected.?.line) else try t.expect(w.inspected == null);
        try t.expectEqual(null, try root.prepaint(&w, &cx));
        try t.expectEqual(1, handle.read(&cx).renders);
        try w.preparePaint();
        try root.paint(&w, &cx);
        try w.finish();
    }
    w.picking = true;
    try w.draw(V.cached(try handle.clone(), box(108)), &cx);
    try t.expectEqual(36, w.root_size.width.value);
    try t.expectEqual(2, handle.read(&cx).renders);
    try t.expectEqual(2, w.paints);
}

test "view replacement resolves the stored erased render pointer on each draw" {
    const Patch = struct {
        fn run(handle: *const V.AnyView, _: *W, _: *App) anyerror!E.AnyElement {
            try t.expect(handle.entityType().is(Parts.Counter));
            return E.intoAnyElement(E.Empty{});
        }
    };
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.create(Parts.Counter{});
    defer handle.deinit();
    var erased = V.AnyView.from(try handle.clone());
    defer erased.deinit();
    w.replacement = Patch.run;
    try w.draw(try erased.clone(), &cx);
    try t.expectEqual(0, handle.read(&cx).renders);
    try t.expectEqual(0, w.paints);
    w.replacement = null;
    try w.draw(try erased.clone(), &cx);
    try t.expectEqual(1, handle.read(&cx).renders);
    try t.expectEqual(1, w.paints);
    try t.expectEqual(2, w.erased_resolutions);
    try w.draw(W.PatchComponent{}, &cx);
    try t.expectEqual(0, w.patched_renders);
    w.patch_component = true;
    try w.draw(W.PatchComponent{}, &cx);
    try t.expectEqual(1, w.patched_renders);
}

const Props = struct {
    drops: *usize,
    extra: u8,
    fail: bool = false,

    pub fn call(self: *Props, model: *u8, w: *W, cx: *app.Context(u8)) !Parts.Component {
        try t.expect(w.currentView().eql(cx.entityId()));
        if (self.fail) return error.Rejected;
        model.* += self.extra;
        return .{ .id = cx.entityId(), .value = model.* };
    }
    pub fn deinit(self: *Props, _: std.mem.Allocator) void {
        self.drops.* += 1;
    }
};

test "view WithView uses typed leases, owned props, borrowed callbacks and plain functions" {
    const Static = struct {
        fn render(model: *u8, _: *W, cx: *app.Context(u8)) Parts.Component {
            return .{ .id = cx.entityId(), .value = model.* };
        }
    };
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var model = try cx.create(@as(u8, 5));
    defer model.deinit();
    var drops: usize = 0;
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    try w.draw(view.withView(try model.clone(), Props{ .drops = &drops, .extra = 3 }), &cx);
    try t.expectEqual(1, drops);
    try t.expect(w.wasViewRendered(model.entityId()));
    try t.expectEqual(8, model.read(&cx).*);
    var borrowed: Props = .{ .drops = &drops, .extra = 2 };
    try w.draw(V.withView(try model.clone(), &borrowed), &cx);
    try t.expectEqual(10, model.read(&cx).*);
    try t.expectEqual(1, drops);
    try w.draw(view.withView(try model.clone(), Static.render), &cx);
    try t.expectEqual(3, w.paints);

    var unused = V.viewElement(view.WithView(u8, Props).init(try model.clone(), borrowed));
    unused.deinit(a);
    try t.expectEqual(2, drops);
    try t.expectError(error.Rejected, w.draw(view.withView(try model.clone(), Props{ .drops = &drops, .extra = 1, .fail = true }), &cx));
    try t.expectEqual(3, drops);
    try t.expectEqual(0, cx.entities.active_leases);
    try w.expectBalanced();
}

test "view custom optional identity scopes a consuming render on all passes" {
    const Custom = struct {
        key: ?Id,

        pub fn entityId(self: *const @This()) ?Id {
            return self.key;
        }
        pub fn render(self: @This(), w: *W, _: *App) !E.Empty {
            if (self.key) |id| {
                try t.expect(id.eql(w.currentView()));
                try t.expect(w.element_id_stack.ids.getLast().view.eql(id));
            } else {
                try t.expectEqualStrings(@typeName(@This()), w.element_id_stack.ids.getLast().name);
                try t.expectEqual(0, w.rendered_entity_stack.items.len);
            }
            return .{};
        }
    };
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var model = try cx.create(@as(u32, 42));
    defer model.deinit();
    const key_id = model.entityId();
    try w.draw(V.ViewElement(Custom).init(.{ .key = key_id }), &cx);
    try t.expect(w.wasViewRendered(key_id));
    try t.expectEqual([3]usize{ 1, 1, 1 }, w.profiles);
    try w.draw(Custom{ .key = null }, &cx);
    try t.expect(!w.wasViewRendered(key_id));
    try t.expectEqual([3]usize{ 1, 1, 1 }, w.profiles);
}

test "view draw errors unwind profiles, entity leases, namespaces and unconsumed handles" {
    inline for (.{ .profile, .render, .layout, .prepaint, .paint }, .{ error.ProfileFailed, error.RenderFailed, error.LayoutFailed, error.PrepaintFailed, error.PaintFailed }) |fail, expected| {
        for ([_]bool{ false, true }) |cache| {
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var handle = try cx.create(Parts.Counter{});
            defer handle.deinit();
            var weak = handle.downgrade();
            defer weak.deinit();
            const erased = V.AnyView.from(try handle.clone());
            w.fail = fail;
            try t.expectError(expected, w.draw(if (cache) erased.cached(box(45)) else erased.intoElement(), &cx));
            try w.expectBalanced();
            try t.expectEqual(0, cx.entities.active_leases);
            try t.expectEqual(0, cx.depth);
            try t.expectEqual(0, w.paints);
            try handle.update(&cx, Parts.Counter.increment);
            handle.deinit();
            try t.expectEqual(null, try weak.upgrade());
        }
    }
}

test "view abandoned arena handles, small chunks, wrong context and duplicate leases" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var other = try App.init(a, t.io);
    defer other.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.create(view.EmptyView{});
    defer handle.deinit();
    var weak = handle.downgrade();
    defer weak.deinit();
    try t.expectError(error.WrongContext, V.AnyView.from(try handle.clone()).render(&w, &other));
    {
        var lease = try cx.entities.tryLease(&handle);
        defer cx.entities.endLease(&lease);
        try t.expectError(error.AlreadyLeased, V.View(@TypeOf(handle)).render(try handle.clone(), &w, &cx));
    }
    {
        var small = try elem.ElementArena.init(a, 16);
        defer small.deinit();
        var scope = elem.ElementArenaScope.enter(&small);
        defer scope.deinit();
        var owned = try V.AnyView.from(try handle.clone()).intoAnyElement();
        defer owned.deinit();
        try t.expect(owned.box == .heap);
    }
    try w.draw(try handle.clone(), &cx);
    try t.expectEqual(style.Display.none, w.last_style.display);
    var escaped: E.AnyElement = undefined;
    {
        var scope = elem.ElementArenaScope.enter(&w.arena);
        defer scope.deinit();
        escaped = try E.intoAnyElement(V.cached(try handle.clone(), box(25)));
        _ = try escaped.requestLayout(&w, &cx);
        handle.deinit();
        try t.expect(weak.isUpgradable());
    }
    defer escaped.deinit();
    try t.expect(!weak.isUpgradable());
    try t.expectError(error.InvalidArenaBox, escaped.prepaint(&w, &cx));
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.create(Parts.Counter{});
    defer handle.deinit();
    var weak = handle.downgrade();
    defer weak.deinit();
    defer {
        handle.deinit();
        std.debug.assert(!weak.isUpgradable());
    }
    var draw_arena = try elem.ElementArena.init(allocator, 4096);
    defer draw_arena.deinit();
    var scope = elem.ElementArenaScope.enter(&draw_arena);
    defer scope.deinit();
    w.element_id_stack = .init(allocator);
    defer {
        w.element_id_stack.deinit();
        w.element_id_stack = .init(a);
        w.rendered_entity_stack.deinit(allocator);
        w.rendered_entity_stack = .empty;
    }
    var root = try E.intoAnyElement(V.AnyView.from(try handle.clone()));
    defer root.deinit();
    _ = try root.layoutAsRoot(layout.AvailableSpace.maxSize(), &w, &cx);
    try t.expectEqual(null, try root.prepaint(&w, &cx));
    try root.paint(&w, &cx);
    try w.expectBalanced();
}

test "view every draw arena, identity and render stack allocation failure releases ownership" {
    try t.checkAllAllocationFailures(a, allocationScenario, .{});
}

test "view weak identity survives slot reuse and app destruction without retaining a view" {
    var stale: V.AnyWeakView = blk: {
        var cx = try App.init(a, t.io);
        defer cx.deinit();
        var first = V.AnyView.from(try cx.create(view.EmptyView{}));
        var weak = first.downgrade();
        errdefer weak.deinit();
        first.deinit();
        try cx.flush();
        var next = V.AnyView.from(try cx.create(view.EmptyView{}));
        defer next.deinit();
        var fresh = next.downgrade();
        defer fresh.deinit();
        try t.expect(!fresh.eql(&weak));
        try t.expect(!next.entityId().eql(weak.entityId()));
        try t.expectEqual(null, try weak.upgrade());
        break :blk weak;
    };
    defer stale.deinit();
    try t.expectEqual(null, try stale.upgrade());
    var invalid = V.AnyWeakView.from(entity.WeakEntity(view.EmptyView).newInvalid());
    defer invalid.deinit();
    try t.expectEqual(null, try invalid.upgrade());
}
