//! Cross-module replay tests. Zig rewrite under Apache-2.0 of cached view
//! cases in crates/gpui/src/window.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const elem = @import("../element.zig");
const view = @import("../view.zig");
const entity = @import("../entity.zig");
const g = @import("../geometry.zig");
const focus = @import("../focus.zig");
const box = @import("tests.zig").box;
const layout = @import("../layout.zig");

pub fn FrameTests(comptime records: type) type {
    return struct {
        const W = @import("test_window.zig").Window(records);
        const V = view.Views(W);
        const E = elem.Elements(W);
        const Parts = @import("tests.zig").Widgets(W);
        const Counter = Parts.Counter;

        const Parent = struct {
            child: entity.Entity(Counter),
            renders: usize = 0,

            pub fn deinit(self: *Parent) void {
                self.child.deinit();
            }
            pub fn render(self: *Parent, w: *W, cx: *app.Context(Parent)) anyerror!E.AnyElement {
                try t.expect(w.currentView().eql(cx.entityId()));
                self.renders += 1;
                return E.intoAnyElement(V.AnyView.from(try self.child.clone()).cached(box(36)));
            }
        };

        const Observer = struct {
            window: *W,

            pub fn call(self: *Observer, handle: anytype, _: *App) !void {
                try self.window.markViewDirty(handle.entityId());
            }
        };

        fn checkOutput(w: *W, value: u8) !void {
            const scene = &w.rendered_frame.scene;
            try t.expectEqual(1, scene.quads.items.len);
            try t.expectEqual(@as(f32, @floatFromInt(value)) / 256, scene.quads.items[0].border_color.h);
            try t.expectEqual(72, scene.quads.items[0].bounds.size.width.value);
            var batches = scene.batches();
            try t.expect(batches.next().? == .quads);
            try t.expectEqual(null, batches.next());
        }

        test "view frame nested cache replays focus, scene and both access phases until a descendant notifies" {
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
            var paint_dep = try cx.create(@as(u8, 9));
            defer paint_dep.deinit();
            var child = try cx.create(Counter{ .paint_read = &paint_dep });
            defer child.deinit();
            var parent = try cx.create(Parent{ .child = try child.clone() });
            defer parent.deinit();
            var observer = Observer{ .window = &w };
            var sub = try cx.observe(&child, &observer);
            defer sub.deinit();
            for (0..4) |_| {
                try w.draw(V.cached(try parent.clone(), box(36)), &cx);
                var reads = cx.entities.takeAccessed();
                defer reads.deinit(a);
                try t.expect(reads.contains(parent.entityId()));
                try t.expect(reads.contains(child.entityId()));
                try t.expect(reads.contains(paint_dep.entityId()));
                try t.expectEqual(1, parent.read(&cx).renders);
                try t.expectEqual(1, child.read(&cx).renders);
                try t.expectEqual(1, w.paints);
                try t.expectEqual(1, w.prepaints);
                try t.expectEqual(2, w.creates);
                try checkOutput(&w, 10);
                try t.expect(w.wasViewRendered(child.entityId()));
                try t.expect(w.wasViewRendered(parent.entityId()));
                try t.expectEqual(target.id, w.rendered_frame.focus.?);
            }

            try child.update(&cx, Counter.increment);
            try cx.checkEffects();
            try t.expect(w.rendered_frame.dirty_views.contains(child.entityId()));
            try t.expect(w.rendered_frame.dirty_views.contains(parent.entityId()));
            try w.draw(V.cached(try parent.clone(), box(36)), &cx);
            try checkOutput(&w, 11);
            try t.expectEqual(2, parent.read(&cx).renders);
            try t.expectEqual(2, child.read(&cx).renders);
            try t.expectEqual(2, w.paints);
            try w.markViewDirty(parent.entityId());
            try w.draw(V.cached(try parent.clone(), box(36)), &cx);
            try t.expectEqual(3, parent.read(&cx).renders);
            try t.expectEqual(2, child.read(&cx).renders);
            try checkOutput(&w, 11);
        }

        fn verifyDraw(w: *W, cx: *App, child: *const entity.Entity(Counter), width: f32, count: usize) !void {
            try w.draw(V.cached(try child.clone(), box(width)), cx);
            try t.expectEqual(count, child.read(cx).renders);
            try t.expectEqual(count, w.prepaints);
            try t.expectEqual(count, w.paints);
            try checkOutput(w, child.read(cx).value);
        }

        test "view frame keys own text, compare opacity bits, refresh, groups and inspector picking" {
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var child = try cx.create(Counter{});
            defer child.deinit();
            var family = "first".*;
            w.text.font_family = &family;
            w.track_group = true;
            try verifyDraw(&w, &cx, &child, 36, 1);
            const nodes = w.engine.nodeCount();
            try verifyDraw(&w, &cx, &child, 36, 1);
            try t.expectEqual(nodes, w.engine.nodeCount());
            family[0] = 'x';
            try verifyDraw(&w, &cx, &child, 36, 2);
            w.mask.bounds.size.width = g.px(380);
            try verifyDraw(&w, &cx, &child, 36, 3);
            w.rem = g.px(17);
            try verifyDraw(&w, &cx, &child, 36, 4);
            try verifyDraw(&w, &cx, &child, 80, 5);
            w.opacity = @bitCast(@as(u32, 0x7fc0000a));
            try verifyDraw(&w, &cx, &child, 80, 6);
            try verifyDraw(&w, &cx, &child, 80, 6);
            w.opacity = @bitCast(@as(u32, 0x7fc0000b));
            try verifyDraw(&w, &cx, &child, 80, 7);
            w.opacity = -0.0;
            try verifyDraw(&w, &cx, &child, 80, 8);
            w.opacity = 0;
            try verifyDraw(&w, &cx, &child, 80, 9);
            w.paint_opacity = 0.75;
            try verifyDraw(&w, &cx, &child, 80, 9);
            try t.expectEqual(1, w.animation_frames);
            w.paint_opacity = 0.5;
            try verifyDraw(&w, &cx, &child, 80, 10);
            w.paint_opacity = null;
            try verifyDraw(&w, &cx, &child, 80, 10);
            try t.expectEqual(1, w.animation_frames);

            w.group_hitbox = .FIRST;
            try verifyDraw(&w, &cx, &child, 80, 11);
            w.group_hitbox = .{ .value = 11 };
            try verifyDraw(&w, &cx, &child, 80, 11);
            w.hovered = true;
            try verifyDraw(&w, &cx, &child, 80, 12);
            w.group_hitbox = null;
            try verifyDraw(&w, &cx, &child, 80, 13);
            w.refreshing = true;
            try verifyDraw(&w, &cx, &child, 80, 14);
            try verifyDraw(&w, &cx, &child, 80, 14);
            w.picking = true;
            try verifyDraw(&w, &cx, &child, 80, 15);
            try t.expectEqual(36, w.root_size.width.value);
            try t.expectEqual(0, w.element_states.count());
            w.picking = false;
            try verifyDraw(&w, &cx, &child, 80, 16);

            var callbacks = w.a11y.callbacks(null).?;
            defer callbacks.deinit();
            var initial = try callbacks.activation();
            initial.deinit();
            try verifyDraw(&w, &cx, &child, 80, 17);
            try verifyDraw(&w, &cx, &child, 80, 18);
            try callbacks.deactivation();
            try verifyDraw(&w, &cx, &child, 80, 18);
        }

        const Attempt = struct {
            handle: *const entity.Entity(Counter),
            cx: *App,
            reject: bool,

            pub fn call(self: *Attempt, w: *W) !E.AnyElement {
                var root = try E.intoAnyElement(V.cached(try self.handle.clone(), box(36)));
                errdefer root.deinit();
                var acquired = try root.prepaintAsRoot(.{}, layout.AvailableSpace.maxSize(), w, self.cx);
                defer if (acquired) |*handle| handle.deinit();
                if (self.reject) return error.Retry;
                return root;
            }
        };

        fn retryDraw(w: *W, cx: *App, handle: *const entity.Entity(Counter), keep: bool) !void {
            var scope = elem.ElementArenaScope.enter(&w.arena);
            defer scope.deinit();
            try w.begin(cx);
            const initial = w.layouts.layoutIndex();
            var attempt: Attempt = .{ .handle = handle, .cx = cx, .reject = true };
            try t.expectError(error.Retry, w.transact(&attempt));
            try t.expectEqual(initial, w.layouts.layoutIndex());
            try t.expectEqual(0, w.rendered_frame.dispatch_tree.pendingUpdatesLen());
            try t.expectEqual(null, w.rendered_frame.focus);
            try t.expectEqual(0, w.rendered_frame.records.current().prepaint_children.items.len);
            try w.expectBalanced();
            if (keep) {
                attempt.reject = false;
                var retry = try w.transact(&attempt);
                defer retry.deinit();
                try w.preparePaint();
                try retry.paint(w, cx);
            } else {
                try w.preparePaint();
            }
            try w.finish();
        }

        test "view frame speculative replay retries without rendering and sweeps an abandoned retry" {
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var child = try cx.create(Counter{});
            defer child.deinit();
            var registry = try focus.FocusRegistry.init(a, t.io);
            defer registry.deinit();
            var target = try registry.allocate();
            defer target.deinit();
            w.focus_target = &target;
            try verifyDraw(&w, &cx, &child, 36, 1);
            try retryDraw(&w, &cx, &child, true);
            try t.expectEqual(1, child.read(&cx).renders);
            try t.expectEqual(1, w.paints);
            try t.expectEqual(target.id, w.rendered_frame.focus.?);
            try checkOutput(&w, 1);
            try verifyDraw(&w, &cx, &child, 36, 1);
            try retryDraw(&w, &cx, &child, false);
            try t.expectEqual(0, w.rendered_frame.scene.quads.items.len);
            try t.expect(!w.wasViewRendered(child.entityId()));
            try t.expectEqual(0, w.element_states.count());
            try verifyDraw(&w, &cx, &child, 36, 2);

            var callbacks = w.a11y.callbacks(null).?;
            defer callbacks.deinit();
            var initial = try callbacks.activation();
            initial.deinit();
            try retryDraw(&w, &cx, &child, true);
            try t.expectEqual(4, child.read(&cx).renders);
            try t.expectEqual(3, w.paints);
            const path = elem.PathHash.fromPath(&.{ .from(child.entityId()), .from(@typeName(Parts.Component)), .from("leaf") });
            try t.expect(w.a11y.lastA11yTreeUpdate().?.get(path.accesskitNodeId()) != null);
        }

        test "view frame errors leave no active record, callback, access scope or borrowed state" {
            inline for (.{ .render, .prepaint, .paint }, .{ error.RenderFailed, error.PrepaintFailed, error.PaintFailed }) |fail, expected| {
                var cx = try App.init(a, t.io);
                defer cx.deinit();
                var w: W = undefined;
                try w.init(&cx);
                defer w.deinit();
                var child = try cx.create(Counter{});
                defer child.deinit();
                w.fail = fail;
                if (fail == .paint) {
                    try t.expectError(expected, w.draw(V.cached(try child.clone(), box(36)), &cx));
                } else {
                    var scope = elem.ElementArenaScope.enter(&w.arena);
                    defer scope.deinit();
                    try w.begin(&cx);
                    var attempt: Attempt = .{ .handle = &child, .cx = &cx, .reject = false };
                    try t.expectError(expected, w.transact(&attempt));
                    try t.expectEqual(0, w.element_states.count());
                    try t.expectEqual(0, w.rendered_frame.dispatch_tree.pendingUpdatesLen());
                    try t.expectEqual(0, w.layouts.layoutIndex().lines_index);
                    try w.preparePaint();
                    try w.finish();
                }
                try w.expectBalanced();
                try t.expectEqual(0, cx.entities.active_leases);
                var reads = cx.entities.takeAccessed();
                reads.deinit(a);
            }
        }

        test "view frame randomized cache hits and invalidations match a fresh renderer" {
            var rng = std.Random.DefaultPrng.init(0x76861ddce352bec7 ^ @as(u64, t.random_seed));
            const random = rng.random();
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var fresh: W = undefined;
            try fresh.init(&cx);
            defer fresh.deinit();
            var child = try cx.create(Counter{});
            defer child.deinit();
            var oracle = try cx.create(Counter{});
            defer oracle.deinit();
            var observer = Observer{ .window = &w };
            var sub = try cx.observe(&child, &observer);
            defer sub.deinit();
            var width: f32 = 60;
            var expected: usize = 0;
            var reusable = false;
            for (0..384) |_| {
                var changed = false;
                w.picking = false;
                switch (random.uintLessThan(u8, 15)) {
                    0 => {
                        try w.draw(E.Empty{}, &cx);
                        try t.expectEqual(0, w.element_states.count());
                        try t.expectEqual(0, w.rendered_frame.scene.quads.items.len);
                        reusable = false;
                        continue;
                    },
                    1 => w.picking = true,
                    2 => w.refreshing = true,
                    3 => {
                        try child.update(&cx, Counter.increment);
                        try oracle.update(&cx, Counter.increment);
                        try cx.checkEffects();
                        changed = true;
                    },
                    4 => {
                        width = if (width == 60) 77 else 60;
                        changed = true;
                    },
                    5 => {
                        w.text.line_clamp = if (w.text.line_clamp == null) 2 else null;
                        changed = true;
                    },
                    6 => {
                        w.rem = g.px(if (w.rem.value == 16) 17 else 16);
                        changed = true;
                    },
                    7 => {
                        w.opacity = if (w.opacity == 1) 0.25 else 1;
                        changed = true;
                    },
                    else => {},
                }
                if (!reusable or changed or w.picking or w.refreshing) expected += 1;
                if (random.boolean()) {
                    try w.draw(V.AnyView.from(try child.clone()).cached(box(width)), &cx);
                } else {
                    try w.draw(V.cached(try child.clone(), box(width)), &cx);
                }
                try t.expectEqual(expected, child.read(&cx).renders);
                try t.expectEqual(expected, w.paints);
                try t.expectEqual(expected, w.prepaints);
                try checkOutput(&w, child.read(&cx).value);
                fresh.refreshing = true;
                fresh.picking = w.picking;
                fresh.opacity = w.opacity;
                fresh.rem = w.rem;
                fresh.text = w.text;
                try fresh.draw(V.cached(try oracle.clone(), box(width)), &cx);
                try t.expect(fresh.root_size.eql(w.root_size));
                try t.expectEqualDeep(fresh.rendered_frame.scene.quads.items, w.rendered_frame.scene.quads.items);
                reusable = !w.picking;
            }
        }

        const Row = struct {
            const Children = struct {
                items: [2]E.AnyElement,
                pub fn deinit(self: *Children) void {
                    for (&self.items) |*child| child.deinit();
                }
            };
            pub const RequestLayoutState = Children;
            pub const PrepaintState = void;
            const Id = elem.GlobalElementId;
            const Bounds = g.Bounds(g.Pixels);

            left: *const entity.Entity(Parent),
            right: *const entity.Entity(Parent),

            pub fn requestLayout(self: *Row, _: ?*const Id, _: ?*const u64, w: *W, cx: *App) !E.LayoutRequest(Children) {
                var left = try E.intoAnyElement(V.cached(try self.left.clone(), box(36)));
                errdefer left.deinit();
                var right = try E.intoAnyElement(V.cached(try self.right.clone(), box(36)));
                errdefer right.deinit();
                const ids = [_]W.LayoutId{ try left.requestLayout(w, cx), try right.requestLayout(w, cx) };
                return .{
                    .layout_id = try w.requestLayout(.{ .display = .flex }, &ids, cx),
                    .state = .{ .items = .{ left, right } },
                };
            }

            pub fn prepaint(_: *Row, _: ?*const Id, _: ?*const u64, _: Bounds, children: *Children, w: *W, cx: *App) !void {
                for (&children.items) |*child| {
                    var handle = try child.prepaint(w, cx);
                    if (handle) |*owned| owned.deinit();
                }
            }

            pub fn paint(_: *Row, _: ?*const Id, _: ?*const u64, _: Bounds, children: *Children, _: *void, w: *W, cx: *App) !void {
                for (&children.items) |*child| try child.paint(w, cx);
            }
        };

        test "view frame repeated cached parent keeps both nested copies" {
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var child = try cx.create(Counter{});
            defer child.deinit();
            var parent = try cx.create(Parent{ .child = try child.clone() });
            defer parent.deinit();
            const row: Row = .{ .left = &parent, .right = &parent };
            for (0..3) |_| {
                try w.draw(row, &cx);
                try t.expectEqual(2, child.read(&cx).renders);
                try t.expectEqual(4, w.element_states.count());
                try t.expectEqual(2, w.rendered_frame.scene.quads.items.len);
            }
            try w.markViewDirty(child.entityId());
            try w.draw(row, &cx);
            try t.expectEqual(4, child.read(&cx).renders);
        }

        test "view frame shared child caches are path-local and notify reaches both parent paths" {
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var child = try cx.create(Counter{});
            defer child.deinit();
            var left = try cx.create(Parent{ .child = try child.clone() });
            defer left.deinit();
            var right = try cx.create(Parent{ .child = try child.clone() });
            defer right.deinit();
            const row: Row = .{ .left = &left, .right = &right };
            for (0..3) |_| {
                try w.draw(row, &cx);
                try t.expectEqual(2, child.read(&cx).renders);
                try t.expectEqual(4, w.element_states.count());
                const quads = w.rendered_frame.scene.quads.items;
                try t.expectEqual(2, quads.len);
                try t.expectEqual(0, quads[0].bounds.origin.x.value);
                try t.expectEqual(72, quads[1].bounds.origin.x.value);
            }
            try w.markViewDirty(child.entityId());
            try t.expect(w.rendered_frame.dirty_views.contains(left.entityId()));
            try t.expect(w.rendered_frame.dirty_views.contains(right.entityId()));
            try w.draw(row, &cx);
            try t.expectEqual(4, child.read(&cx).renders);
            try t.expectEqual(2, left.read(&cx).renders);
            try t.expectEqual(2, right.read(&cx).renders);
        }

        const Local = struct {
            weak: ?entity.WeakEntity(u8) = null,
            renders: usize = 0,

            pub fn deinit(self: *Local) void {
                if (self.weak) |*weak| weak.deinit();
            }
            fn initialize(_: *W, _: *app.Context(u8)) u8 {
                return 37;
            }
            fn update(value: *u8, cx: *app.Context(u8)) void {
                value.* += 1;
                cx.notify();
            }
            pub fn render(self: *Local, w: *W, cx: *app.Context(Local)) !Parts.Component {
                self.renders += 1;
                var state = try elem.WindowMethods(W).useKeyedState(w, u8, "number", cx.app, initialize);
                defer state.deinit();
                if (self.weak) |*old| old.deinit();
                self.weak = state.downgrade();
                return .{ .id = cx.entityId(), .value = state.read(cx.app).* };
            }
        };

        test "view frame keyed state survives reuse, invalidates its view and releases on omission" {
            var cx = try App.init(a, t.io);
            defer cx.deinit();
            var w: W = undefined;
            try w.init(&cx);
            defer w.deinit();
            var model = try cx.create(Local{});
            defer model.deinit();
            var observer = Observer{ .window = &w };
            var sub = try cx.observe(&model, &observer);
            defer sub.deinit();
            for (0..3) |_| {
                try w.draw(V.cached(try model.clone(), box(36)), &cx);
                try checkOutput(&w, 37);
                try t.expectEqual(1, model.read(&cx).renders);
            }
            var weak = model.read(&cx).weak.?.clone();
            defer weak.deinit();
            try weak.update(&cx, Local.update);
            try cx.checkEffects();
            try t.expect(w.rendered_frame.dirty_views.contains(model.entityId()));
            try w.draw(V.cached(try model.clone(), box(36)), &cx);
            try checkOutput(&w, 38);
            try t.expectEqual(model.read(&cx).weak.?.entityId(), weak.entityId());
            try w.draw(E.Empty{}, &cx);
            try cx.flush();
            try t.expectEqual(null, try weak.upgrade());
            try t.expectEqual(0, w.element_states.count());
            try w.draw(V.cached(try model.clone(), box(36)), &cx);
            try checkOutput(&w, 37);
            try t.expect(!model.read(&cx).weak.?.entityId().eql(weak.entityId()));
        }
    };
}
