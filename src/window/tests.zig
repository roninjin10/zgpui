//! Window integration tests. Zig rewrite of crates/gpui/src/window.rs under Apache-2.0.
const std = @import("std");
const t = std.testing;
const Window = @import("../window.zig").Window;
const g = @import("../geometry.zig");
const px = g.px;
const c = @import("../color.zig");
const App = @import("../app.zig").App;
const ts = @import("../text_system.zig");
const d = @import("../div.zig");
const s = @import("../style.zig");
const f = @import("../focus.zig");
const elem = @import("../element.zig");

test "WindowSession clipped decorations preserve child paint, inheritance and the next visible frame" {
    var fx: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fx.init(g.size(px(80), px(60)), 1.5);
    defer fx.deinit();
    const Probe = struct {
        calls: usize = 0,
        hidden: bool = false,
        const Rect = g.Bounds(g.Pixels);
        fn prepare(_: Rect, _: *Window, _: *App) void {}
        pub fn call(self: *@This(), _: Rect, _: void, w: *Window, _: *App) !void {
            self.calls += 1;
            try t.expectEqual(self.hidden, w.contentMask().bounds.isEmpty());
            try t.expectEqual(c.blue(), w.textStyle().color);
        }
    };
    var probe: Probe = .{};
    for ([_]bool{ false, true, false }, 1..) |hidden, frame| {
        probe.hidden = hidden;
        const canvas = (try @import("../canvas.zig").canvas(Window, t.allocator, Probe.prepare, &probe)).sizeFull();
        const decorated = (try d.div(Window, t.allocator)).sizeFull().bg(c.red()).textColor(c.blue()).border1().borderColor(c.black());
        const clip = (try d.div(Window, t.allocator)).absolute().top(px(if (hidden) 63.25 else 2.25)).size(px(30)).overflowHidden();
        const root = (try d.div(Window, t.allocator)).sizeFull().overflowHidden();
        const painted = try fx.window.draw(root.child(clip.child(decorated.child(canvas))));
        try t.expectEqual(hidden, painted.quads.items.len == 0);
        try t.expectEqual(frame, probe.calls);
        try t.expectEqual(0, fx.window.text_style_stack.items.len);
        try t.expect(!fx.window.contentMask().bounds.isEmpty());
    }
}

test "WindowSession unifies frame, dispatch, layout, accessibility and device scale" {
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const window = try Window.create(&app, &system, .{ .viewport = g.size(px(160), px(60)), .scale_factor = 1.5 });
    defer window.destroy();
    var callbacks = window.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    var handle = try app.focusHandle();
    defer handle.deinit();
    try window.focus(&handle, &app);
    for (0..3) |index| {
        const bounds = g.size(px(80), px(30));
        var root = (try d.div(Window, t.allocator)).id("root").w(bounds.width).h(bounds.height).bg(c.red()).role(.button).trackFocus(&handle).tabStop(true);
        const scene = try window.draw(root.child((try d.div(Window, t.allocator)).w(px(20)).h(px(10)).bg(c.black())));
        try t.expectEqual(index + 1, window.generation);
        try t.expectEqual(2, scene.quads.items.len);
        try t.expectEqual(bounds.scale(window.scaleFactor()), scene.quads.items[0].bounds.size);
        try t.expect(window.hasFocus());
        try t.expect(window.rendered_frame.dispatch_tree.focusableNodeId(handle.id) != null);
        const node = window.tree_update.?.get(elem.ElementId.from("root").hash()).?;
        try t.expectEqual(scene.quads.items[0].bounds.right().value, node.bounds.?.x1);
        if (index == 0) try window.resize(g.size(px(160), px(60)), 2);
    }
    try t.expectError(error.InvalidScaleFactor, window.resize(.{}, 0));
}

test "WindowSession cache follows actual entity reads and refreshes all mounts" {
    const Counter = struct {
        renders: usize = 0,
        pub fn render(self: *@This(), _: *Window, cx: *@import("../app.zig").Context(@This())) !d.Div(Window) {
            self.renders += 1;
            return (try d.div(Window, cx.app.allocator)).w(px(44)).h(px(24)).bg(c.red());
        }
    };
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    var handle = try app.create(Counter{});
    defer handle.deinit();
    const config = @import("../window.zig").WindowConfig{ .viewport = g.size(px(110), px(40)) };
    const first = try Window.create(&app, &system, config);
    defer first.destroy();
    const second = try Window.create(&app, &system, config);
    defer second.destroy();
    const style = s.StyleRefinement{ .size = .{ .width = .from(px(44)), .height = .from(px(24)) } };
    for ([_]*Window{ first, second }) |w| {
        for (0..3) |_| {
            const frame = try w.draw(Window.Views.cached(try handle.clone(), style));
            try t.expectEqual(1, frame.quads.items.len);
        }
    }
    try t.expectEqual(2, handle.read(&app).renders);
    app.notify(handle.entityId());
    try t.expect(first.dirty and second.dirty);
    _ = try first.draw(Window.Views.cached(try handle.clone(), style));
    try t.expectEqual(3, handle.read(&app).renders);
    _ = try second.draw(Window.E.Empty{});
    app.notify(handle.entityId());
    try t.expect(first.dirty and !second.dirty);
}

test "WindowSession prebuilt children can outlive a different frame" {
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&app, &system, .{ .viewport = g.size(px(160), px(60)) });
    defer w.destroy();
    const root = (try d.div(Window, t.allocator)).w(px(80)).h(px(30)).child("the next frame");
    _ = try w.draw(Window.E.Empty{});
    _ = try w.draw(root);
}

test "WindowSession renders shaped text and emoji through the Metal atlas and reuses the frame" {
    if (@import("builtin").os.tag != .macos) return;
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var backend = @import("../apple_text.zig").AppleTextSystem.init(t.allocator, t.io);
    defer backend.deinit();
    var system = try ts.TextSystem.init(t.allocator, t.io, backend.platform());
    defer system.deinit();
    var renderer = @import("../metal.zig").MetalHeadlessRenderer.init(t.allocator) catch |err| {
        if (err == error.NoMetalDevice) return error.SkipZigTest;
        return err;
    };
    defer renderer.deinit();
    const w = try Window.create(&app, &system, .{
        .viewport = g.size(px(160), px(60)),
        .scale_factor = 2,
        .sprite_atlas = renderer.spriteAtlas(),
    });
    defer w.destroy();
    const Label = struct {
        fn build(_: *Window, cx: *App) !d.Div(Window) {
            return (try d.div(Window, cx.allocator)).w(px(160)).h(px(60)).bg(c.white()).child("Hello, Zig 😀");
        }
    };
    const size = @import("../atlas.zig").deviceSize(320, 120);
    const scene = try w.render(Label.build);
    try t.expect(scene.monochrome_sprites.items.len >= 8);
    try t.expectEqual(1, scene.polychrome_sprites.items.len);
    var first = try renderer.renderSceneToImage(scene, size);
    defer first.deinit();
    var ink: usize = 0;
    var colored: usize = 0;
    for (first.pixels()) |pixel| {
        try t.expectEqual(255, pixel[3]);
        if (pixel[0] < 64 and pixel[1] < 64 and pixel[2] < 64) ink += 1;
        if (pixel[2] -| pixel[0] > 64) colored += 1;
    }
    try t.expect(ink > 100);
    try t.expect(colored > 100);
    var second = try renderer.renderSceneToImage(try w.render(&Label.build), size);
    defer second.deinit();
    try t.expectEqualSlices([4]u8, first.pixels(), second.pixels());
}

test "WindowSession preserves published scene and input boundaries across failed draws" {
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&app, &system, .{ .viewport = g.size(px(160), px(60)) });
    defer w.destroy();
    var callbacks = w.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    const Failure = struct {
        fn build(window: *Window, _: *App) anyerror!Window.E.Empty {
            try t.expectError(error.FrameInProgress, window.draw(Window.E.Empty{}));
            try t.expectEqual(1, window.scene().quads.items.len);
            try window.pushRemSize(px(34));
            return error.BuilderFailed;
        }
    };
    _ = try w.draw((try d.div(Window, t.allocator)).w(px(72)).h(px(40)).bg(c.red()));
    const quad = w.scene().quads.items[0];
    for (0..2) |_| {
        try t.expectError(error.BuilderFailed, w.render(Failure.build));
        try t.expect(w.invalid_frame and w.dirty and w.refreshing);
        try t.expectEqual(1, w.generation);
        try t.expectEqual(1, w.scene().quads.items.len);
        try t.expectEqual(quad, w.scene().quads.items[0]);
        try t.expectEqual(px(16), w.remSize());
        try t.expect(w.tree_update != null);
    }
    _ = try w.draw(Window.E.Empty{});
    try t.expect(!w.invalid_frame);
    try t.expectEqual(2, w.generation);
    try t.expectEqual(0, w.scene().quads.items.len);
}

test "WindowSession callbacks drain once, defer new jobs and preserve in-frame invalidation" {
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    var log: [3]u8 = @splat(0);
    const Job = struct {
        counts: *[3]u8,
        pub fn call(self: *@This(), w: *Window, _: *App) !void {
            self.counts[0] += 1;
            try w.onNextFrame(Later{ .counts = self.counts });
            return error.CallbackFailed;
        }
        pub fn deinit(self: *@This()) void {
            self.counts[1] += 1;
        }
        const Later = struct {
            counts: *[3]u8,
            pub fn call(self: *@This(), w: *Window, _: *App) void {
                self.counts[2] += 1;
                w.refresh();
            }
        };
        fn last(w: *Window, _: *App) void {
            w.requestAnimationFrame();
        }
    };
    {
        const w = try Window.create(&app, &system, .{ .viewport = g.size(px(160), px(60)) });
        defer w.destroy();
        try w.onNextFrame(Job{ .counts = &log });
        try w.onNextFrame(Job.last);
        const queued = w.update_count;
        try t.expectError(error.CallbackFailed, w.draw(Window.E.Empty{}));
        try t.expectEqual([3]u8{ 1, 1, 0 }, log);
        try t.expect(w.dirty and w.update_count == queued + 2);
        try t.expectEqual(0, w.generation);
        _ = try w.draw(Window.E.Empty{});
        try t.expectEqual([3]u8{ 1, 1, 1 }, log);
        try t.expect(w.dirty and w.refreshing);
        _ = try w.draw(Window.E.Empty{});
        try t.expect(!w.dirty and !w.refreshing);
        try w.onNextFrame(Job{ .counts = &log });
    }
    try t.expectEqual([3]u8{ 1, 2, 1 }, log);
}

fn createAndDraw(a: std.mem.Allocator) !void {
    var app = try App.init(a, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&app, &system, .{ .viewport = g.size(px(100), px(50)) });
    defer w.destroy();
    _ = try w.draw((try d.div(Window, a)).id("root").w(px(60)).h(px(40)).bg(c.red()));
}

test "WindowSession frees every partially initialized component and drawing allocation" {
    try t.checkAllAllocationFailures(t.allocator, createAndDraw, .{});
}

test "WindowSession animation frames invalidate a cached ancestor but preserve sibling recordings" {
    const app_api = @import("../app.zig");
    const box = comptime s.StyleRefinement{ .size = .{ .width = .from(px(40)), .height = .from(px(20)) } };
    const Tile = struct {
        animated: bool,
        renders: usize = 0,

        pub fn render(self: *@This(), w: *Window, cx: *app_api.Context(@This())) !d.Div(Window) {
            self.renders += 1;
            if (self.animated and self.renders < 3) w.requestAnimationFrame();
            return (try d.div(Window, cx.app.allocator)).w(px(10 * @as(f32, @floatFromInt(self.renders)))).h(px(10)).bg(c.red());
        }
    };
    const Panel = struct {
        tile: @import("../entity.zig").Entity(Tile),
        renders: usize = 0,

        pub fn deinit(self: *@This()) void {
            self.tile.deinit();
        }
        pub fn render(self: *@This(), _: *Window, _: *app_api.Context(@This())) anyerror!Window.E.AnyElement {
            self.renders += 1;
            return Window.E.intoAnyElement(Window.Views.cached(try self.tile.clone(), box));
        }
    };
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&app, &system, .{ .viewport = g.size(px(100), px(40)) });
    defer w.destroy();
    var animated = try app.create(Tile{ .animated = true });
    defer animated.deinit();
    var panel = try app.create(Panel{ .tile = try animated.clone() });
    defer panel.deinit();
    var sibling = try app.create(Tile{ .animated = false });
    defer sibling.deinit();
    for ([_]usize{ 1, 2, 3, 3, 3 }) |expected| {
        const root = (try d.div(Window, t.allocator)).flex().flexRow()
            .child(Window.Views.cached(try panel.clone(), box))
            .child(Window.Views.cached(try sibling.clone(), box));
        const scene = try w.draw(root);
        try t.expectEqual(expected, animated.read(&app).renders);
        try t.expectEqual(expected, panel.read(&app).renders);
        try t.expectEqual(1, sibling.read(&app).renders);
        try t.expectEqual(2, scene.quads.items.len);
        try t.expectEqual(10 * @as(f32, @floatFromInt(expected)), scene.quads.items[0].bounds.size.width.value);
        if (expected < 3) try t.expect(w.dirty);
    }
    try t.expect(!w.dirty);
}
