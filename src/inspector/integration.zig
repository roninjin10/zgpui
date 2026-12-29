//! End-to-end checks for the Window hooks. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs inspector_tests, upstream 8033604e6b36.
const std = @import("std");
const t = std.testing;
const api = @import("../inspector.zig");
const app = @import("../app.zig");
const App = app.App;
const W = @import("../window.zig").Window;
const Div = @import("../div.zig").Div(W);
const ts = @import("../text_system.zig");
const g = @import("../geometry.zig");
const px = g.px;
const colors = @import("../color.zig");
const Patch = @import("../style.zig").StyleRefinement;

const Child = struct {
    widths: [3]f32 = @splat(0),

    fn order(_: *W, _: *App) []const usize {
        return &.{ 2, 0, 1 };
    }
    pub fn call(self: *Child, bounds: []const g.Bounds(g.Pixels), _: *W, _: *App) void {
        for (bounds, &self.widths) |rect, *width| width.* = rect.size.width.value;
    }
    pub fn render(self: *Child, _: *W, cx: *app.Context(Child)) !Div {
        const a = cx.app.allocator;
        var root = (try Div.initAt(a, @src())).id("inspector-root").flex().onChildrenPrepainted(self).withDynamicPrepaintOrder(order);
        errdefer root.deinit();
        for (0..3) |_| root = root.child((try Div.initAt(a, @src())).size(px(10)).flexShrink0());
        return root;
    }
    fn edit(state: *?api.DivInspectorState, _: *W) !void {
        const div = &state.*.?;
        try t.expectEqual(g.Length.from(px(10)), div.base_style.size.width.?);
        try t.expectEqual(px(10), div.bounds.size.width);
        try t.expectEqual(g.Size(g.Pixels){}, div.content_size);
        div.base_style.size.width = .from(px(25));
    }
};
const ChildHandle = @import("../entity.zig").Entity(Child);
const cached_style = Patch{ .size = .{ .width = .from(px(100)), .height = .from(px(100)) } };

fn drawChild(w: *W, child: *ChildHandle) !void {
    _ = try w.draw(W.Views.cached(try child.clone(), cached_style));
}

fn expectClosed(w: *W, child: *ChildHandle) !void {
    try drawChild(w, child);
    try drawChild(w, child);
    try t.expectEqual([3]f32{ 10, 10, 10 }, child.read(w.app).widths);
    try t.expectEqual(0, w.rendered_frame.inspector.next_instance_ids.capacity());
    try t.expectEqual(0, w.rendered_frame.inspector.hitboxes.capacity());
}

test "inspector integrated cached child, reordered prepaint, two windows and two close cycles" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const config = @import("../window.zig").WindowConfig{ .viewport = .init(px(800), px(200)) };
    const w = try W.create(&cx, &system, config);
    defer w.destroy();
    const other = try W.create(&cx, &system, config);
    defer other.destroy();
    var child = try cx.create(Child{});
    defer child.deinit();
    var second = try cx.create(Child{});
    defer second.deinit();
    try expectClosed(w, &child);
    try expectClosed(other, &second);
    for (0..2) |_| {
        try w.toggleInspector(&cx);
        try drawChild(w, &child);
        const frame = &w.rendered_frame.inspector;
        var iter = frame.next_instance_ids.iterator();
        var siblings: ?api.InspectorElementPath = null;
        while (iter.next()) |entry| if (entry.value_ptr.* == 3) {
            siblings = entry.key_ptr.*;
        };
        const path = siblings orelse return error.MissingSiblings;
        var selected = (api.InspectorElementId{ .path = path, .instance_id = 1 }).clone();
        defer selected.deinit();
        const position = for (w.pointer.recordedHitboxes()) |hit| {
            const id = frame.hitboxes.get(hit.id) orelse continue;
            if (api.idEql(id, selected)) break hit.bounds.center();
        } else return error.MissingMiddleHitbox;
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = position } });
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = position } });
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = position } });
        try t.expect(!w.isInspectorPicking(&cx));
        try t.expect(w.inspector.view.?.read(&cx).matches(&selected));
        try drawChild(w, &child);
        try t.expect(try w.withInspectorState(api.DivInspectorState, &selected, &cx, Child.edit) != null);
        w.refresh();
        try drawChild(w, &child);
        try t.expectEqual([3]f32{ 10, 25, 10 }, child.read(&cx).widths);
        try expectClosed(other, &second);
        try w.toggleInspector(&cx);
        try expectClosed(w, &child);
    }
    try cx.checkEffects();
}

test "inspector integrated panel anchoring, self exclusion, overlay, page scrolling and highlighting" {
    const Panel = struct {
        fn render(_: *api.Inspector, w: *W, cx: *app.Context(api.Inspector)) !Div {
            try t.expect(!w.inspectorEnabled());
            return (try Div.initAt(cx.app.allocator, @src())).sizeFull().bg(colors.red());
        }
        fn layer() !Div {
            return (try Div.initAt(t.allocator, @src())).size(px(50));
        }
        fn nested() !Div {
            var tree = try layer();
            errdefer tree.deinit();
            for (0..6) |_| tree = (try layer()).child(tree);
            return tree;
        }
    };
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(800), px(160)), .scale_factor = 1.5 });
    defer w.destroy();
    try cx.setInspectorRenderer(Panel.render);
    try w.toggleInspector(&cx);
    const cursor = g.point(px(25), px(25));
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = cursor } });
    const scene = try w.draw(try Panel.nested());
    try t.expectEqual(7, w.rendered_frame.inspector.hitboxes.count());
    try t.expectEqual(2, scene.quads.items.len);
    var found_panel = false;
    var found_highlight = false;
    for (scene.quads.items) |quad| {
        if (quad.background.eql(.from(colors.red()))) {
            found_panel = true;
            try t.expectEqual(@as(f32, 480), quad.bounds.left().value);
            try t.expectEqual(@as(f32, 720), quad.bounds.size.width.value);
        } else if (quad.background.eql(.from(colors.rgba(0x61afef4d)))) {
            found_highlight = true;
            try t.expectEqual(@as(f32, 75), quad.bounds.size.width.value);
        }
    }
    try t.expect(found_panel and found_highlight);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = cursor } });
    for ([_]f32{ 1, 1, -1 }, [_]f32{ 1, 2, 1 }) |pages, expected| {
        _ = try w.dispatchEvent(&.{ .scroll = .{ .position = cursor, .delta = .{ .pages = .{ .y = pages } } } });
        try t.expectEqual(expected, w.inspector.view.?.read(&cx).pick_depth.?);
    }
    if (@import("../profiler.zig").enabled) {
        w.debug_frame_overlay.recordFrame(.fromMilliseconds(10));
        w.cycleDebugFrameOverlayMode();
        const enabled = try w.draw(try Panel.nested());
        try t.expect(enabled.quads.items.len > 20);
        try t.expect(!w.dirty);
        w.resetDebugFrameOverlayStats();
        try t.expect(w.dirty);
    }
    try cx.checkEffects();
}

test "inspector integrated picking preserves platform hooks and identifies image and SVG callers" {
    const image = @import("../image_source.zig");
    const Probe = struct {
        times: usize = 0,
        moves: usize = 0,
        fn imageLocation() std.lang.SourceLocation {
            return @src();
        }
        fn svgLocation() std.lang.SourceLocation {
            return @src();
        }
        fn time(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.times += 1;
            return self.times;
        }
        fn move(_: *const @import("../interactive.zig").MouseMoveEvent, w: *W, _: *App) void {
            const self: *@This() = @ptrCast(@alignCast(w.pointer.hooks.context.?));
            self.moves += 1;
        }
        fn load(_: *W, _: *App) ?image.ImageResult {
            return null;
        }
        fn tree(source: *image.ImageSource) !Div {
            const a = t.allocator;
            var root = (try @import("../div.zig").divAt(W, a, @src())).id("root").sizeFull().flex().onMouseMove(move);
            errdefer root.deinit();
            root = root.child((try @import("../img.zig").imgAt(W, a, source, imageLocation())).id("image").size(px(30)));
            return root.child((try @import("../svg.zig").svgAt(W, a, svgLocation())).id("svg").size(px(30)));
        }
        fn edit(slot: *?api.DivInspectorState, _: *W) !void {
            try t.expectEqual(px(30), slot.*.?.bounds.size.width);
            slot.*.?.base_style.size.width = .from(px(40));
        }
        fn verify(slot: *?api.DivInspectorState, _: *W) !void {
            try t.expectEqual(px(40), slot.*.?.bounds.size.width);
        }
    };
    var probe: Probe = .{};
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{
        .viewport = .init(px(800), px(200)),
        .pointer_hooks = .{ .context = &probe, .now_ns = Probe.time },
    });
    defer w.destroy();
    var source = try image.ImageSource.initCustom(W, t.allocator, Probe.load);
    defer source.deinit();
    for ([_]f32{ 10, 40 }, [_]std.lang.SourceLocation{ Probe.imageLocation(), Probe.svgLocation() }) |x, location| {
        try w.toggleInspector(&cx);
        _ = try w.draw(try Probe.tree(&source));
        try t.expectEqual(3, w.rendered_frame.inspector.hitboxes.count());
        const pos = g.point(px(x), px(10));
        const before = probe.moves;
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = pos } });
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = pos } });
        try t.expectEqual(before, probe.moves);
        try t.expect(!w.isInspectorPicking(&cx));
        var id = w.inspector.view.?.read(&cx).activeElementId().?.clone();
        defer id.deinit();
        try t.expectEqual(location.line, id.path.source_location.line);
        _ = try w.draw(try Probe.tree(&source));
        try t.expect(try w.withInspectorState(api.DivInspectorState, &id, &cx, Probe.edit) != null);
        w.refresh();
        _ = try w.draw(try Probe.tree(&source));
        try t.expect(try w.withInspectorState(api.DivInspectorState, &id, &cx, Probe.verify) != null);
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = pos } });
        try t.expectEqual(before + 1, probe.moves);
        try w.toggleInspector(&cx);
    }
    try t.expect(probe.times > 0);
    try cx.checkEffects();
}

test "inspector integrated opening observer and mutating callback can close and reopen safely" {
    const Owned = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Probe = struct {
        w: *W,
        drops: usize = 0,
        created: usize = 0,
        pub fn call(self: *@This(), _: *api.Inspector, _: ?*anyopaque, ctx: *app.Context(api.Inspector)) !void {
            self.created += 1;
            try t.expect(self.w.inspectorEnabled());
            if (self.created == 1) try self.w.toggleInspector(ctx.app);
        }
        fn nested(_: *?Owned, _: *W) void {
            unreachable;
        }
        const Self = @This();
        const Callback = struct {
            probe: *Self,
            id: *const api.InspectorElementId,
            pub fn call(self: *@This(), state: *?Owned, w: *W) !void {
                state.* = .{ .drops = &self.probe.drops };
                try t.expect(w.isInspectorPicking(w.app));
                try t.expectError(error.InspectorStateInUse, w.withInspectorState(Owned, self.id, w.app, nested));
                try w.toggleInspector(w.app);
                try t.expect(!w.inspectorEnabled());
                try w.toggleInspector(w.app);
                try t.expectEqual(0, self.probe.drops);
                return error.CallbackFailed;
            }
        };
    };
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(800), px(200)) });
    defer w.destroy();
    var probe: Probe = .{ .w = w };
    var observer = try cx.observeNew(api.Inspector, &probe);
    defer observer.deinit();
    try w.toggleInspector(&cx);
    try t.expect(!w.inspectorEnabled());
    try w.toggleInspector(&cx);
    _ = try w.draw((try Div.initAt(t.allocator, @src())).size(px(40)));
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(10), px(10)) } });
    var id = w.inspector.view.?.read(&cx).activeElementId().?.clone();
    defer id.deinit();
    var invoke = Probe.Callback{ .probe = &probe, .id = &id };
    try t.expectError(error.CallbackFailed, w.withInspectorState(Owned, &id, &cx, &invoke));
    try t.expectEqual(1, probe.drops);
    try t.expectEqual(3, probe.created);
    try t.expect(w.isInspectorPicking(&cx));
    try t.expect(w.inspector.view.?.read(&cx).activeElementId() == null);
    try t.expectEqual(0, w.rendered_frame.inspector.hitboxes.capacity());
    try cx.checkEffects();
}

test "inspector integrated panel failure restores the inspector and auto-sized root across retries" {
    const Panel = struct {
        attempts: usize = 0,
        pub fn call(self: *@This(), _: *api.Inspector, w: *W, cx: *app.Context(api.Inspector)) !Div {
            try t.expect(!w.inspectorEnabled());
            try t.expectError(error.InspectorBusy, w.toggleInspector(cx.app));
            try t.expectError(error.FrameInProgress, w.draw(W.E.Empty{}));
            self.attempts += 1;
            if (self.attempts == 1) return error.PanelFailed;
            return (try Div.initAt(cx.app.allocator, @src())).sizeFull();
        }
        fn root() !Div {
            return (try Div.initAt(t.allocator, @src())).bg(colors.red());
        }
    };
    var panel: Panel = .{};
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var other = try App.init(t.allocator, t.io);
    defer other.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(800), px(120)) });
    defer w.destroy();
    try cx.setInspectorRenderer(&panel);
    try t.expectError(error.WrongContext, w.toggleInspector(&other));
    try w.toggleInspector(&cx);
    try t.expectError(error.PanelFailed, w.draw(try Panel.root()));
    try t.expect(w.inspectorEnabled() and w.isInspectorPicking(&cx));
    try t.expect(!w.isInspectorPicking(&other));
    const opened = try w.draw(try Panel.root());
    try t.expectEqual(2, panel.attempts);
    try t.expectEqual(1, w.rendered_frame.inspector.hitboxes.count());
    try t.expectEqual(320, opened.quads.items[0].bounds.size.width.value);
    try t.expectEqual(120, opened.quads.items[0].bounds.size.height.value);
    try w.resize(.init(px(120), px(120)), 1);
    _ = try w.draw(try Panel.root());
    try t.expectEqual(px(0), w.inspector.rootSize(w).width);
    try w.toggleInspector(&cx);
    const closed = try w.draw(try Panel.root());
    try t.expectEqual(120, closed.quads.items[0].bounds.size.width.value);
    try cx.checkEffects();
}

fn inspectWithAllocator(a: std.mem.Allocator) !void {
    const Panel = struct {
        fn render(_: *api.Inspector, _: *W, cx: *app.Context(api.Inspector)) !Div {
            return (try Div.initAt(cx.app.allocator, @src())).sizeFull();
        }
    };
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(800), px(120)) });
    defer w.destroy();
    try cx.setInspectorRenderer(Panel.render);
    try w.toggleInspector(&cx);
    _ = try w.draw((try Div.initAt(a, @src())).id("inspected").sizeFull().bg(colors.red()));
    try cx.checkEffects();
    try w.toggleInspector(&cx);
    try cx.checkEffects();
}

test "inspector integrated allocation failures release the panel, view, frame and journal" {
    try t.checkAllAllocationFailures(t.allocator, inspectWithAllocator, .{});
}

test "inspector integrated default constructors keep anonymous interactive elements pickable" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(800), px(120)) });
    defer w.destroy();
    try w.toggleInspector(&cx);
    const a = t.allocator;
    var root = (try Div.init(a)).flex();
    root = root.child((try @import("../svg.zig").Svg(W).init(a)).size(px(10)));
    root = root.child((try @import("../svg.zig").Svg(W).init(a)).size(px(10)));
    _ = try w.draw(root);
    try t.expectEqual(3, w.rendered_frame.inspector.hitboxes.count());
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(5), px(5)) } });
    const first = w.inspector.view.?.read(&cx).activeElementId().?.instance_id;
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = .init(px(15), px(5)) } });
    const picked = w.inspector.view.?.read(&cx).activeElementId().?;
    try t.expectEqual(first + 1, picked.instance_id);
    try cx.checkEffects();
}
