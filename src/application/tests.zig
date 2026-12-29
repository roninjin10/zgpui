const std = @import("std");
const t = std.testing;
const a = t.allocator;
const scheduler = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const sim = @import("../test_platform.zig");
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const gp = @import("../application.zig");
const d = @import("../div.zig");
const px = @import("../geometry.zig").px;
const c = @import("../color.zig");

const Counter = struct {
    count: usize = 0,
    renders: usize = 0,
    fn make(window: *Window, cx: *App) !e.Entity(Counter) {
        try window.setWindowTitle("Counter");
        return cx.create(Counter{});
    }
    pub fn render(self: *Counter, _: *Window, cx: *app.Context(Counter)) !d.Div(Window) {
        self.renders += 1;
        return (try d.div(Window, cx.app.allocator)).id("counter").bg(c.red()).w(px(50)).h(px(50));
    }
    fn increment(self: *Counter, _: *Window, cx: *app.Context(Counter)) usize {
        self.count += 1;
        cx.notify();
        return self.count;
    }
};

test "ApplicationSession owns platform frames, root state, event wiring and stale handle lifetime" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const Start = struct {
        handle: gp.WindowHandle(Counter) = undefined,
        pub fn call(self: *@This(), cx: *App) !void {
            self.handle = try cx.openWindow(.{ .window_bounds = .{ .windowed = .{ .size = .init(px(400), px(300)) } } }, Counter.make);
            const list = try cx.windows(a);
            defer a.free(list);
            try t.expectEqual(1, list.len);
            try t.expect(list[0].downcast(u32) == null);
            try t.expectEqual(self.handle, list[0].downcast(Counter).?);
            try t.expectEqual(1, (try self.handle.read(cx)).renders);
        }
    };
    var start = Start{};
    try application.run(&start);
    const cx = application.runtime.appContext();
    const handle = start.handle;
    var async_window = gp.AsyncWindowContext.init(cx, handle.erase());
    defer async_window.deinit();
    var native = host.expectWindow(handle.id);
    defer native.deinit();
    try t.expectEqualStrings("Counter", native.title().?);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(1, native.drawCount());
    native.simulateActiveStatusChange(true);
    try t.expect(handle.isActive(cx).?);
    try t.expectEqual(1, try handle.update(cx, Counter.increment));
    try t.expect(native.frameScheduled());
    native.setNextDrawOutcome(.deferred);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(2, (try handle.read(cx)).renders);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(3, native.drawCount());
    try t.expectEqual(2, (try handle.read(cx)).renders);
    native.simulateResize(.init(px(320), px(240)));
    native.simulateScaleFactorChange(2);
    native.simulateAccessibilityActivation();
    native.forceFrame();
    const Probe = struct {
        fn check(_: *const Window.Views.AnyView, window: *Window, _: *App) !void {
            try t.expectEqual(px(320), window.viewportSize().width);
            try t.expectEqual(2, window.scaleFactor());
            try t.expect(window.isA11yActive());
            try t.expectEqual(1, window.scene().quads.items.len);
        }
    };
    try async_window.update(Probe.check);
    native.simulateClose();
    try t.expect(!handle.isOpen(cx));
    try t.expect(host.window(handle.id) == null);
    try t.expectError(error.WindowClosed, async_window.update(Probe.check));
    native.forceFrame();
    try application.check();
}

test "ApplicationSession rolls back open failure and defers removal through a leased update" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    const Fixture = struct {
        fn fail(_: *Window, _: *App) !e.Entity(Counter) {
            return error.CancelledOpen;
        }
        fn closeDuringEdit(counter: *Counter, window: *Window, context: *app.Context(Counter)) !void {
            const handle = window.windowHandle().?.downcast(Counter).?;
            try t.expectError(error.WindowBusy, handle.update(context.app, Counter.increment));
            window.removeWindow();
            try t.expect(!handle.isOpen(context.app));
            counter.count += 1;
            context.notify();
        }
    };
    try t.expectError(error.CancelledOpen, cx.openWindow(.{}, Fixture.fail));
    try t.expectEqual(0, host.state.registered.items.len);
    const handle = try cx.openWindow(.{}, Counter.make);
    var keep = try handle.entity(cx);
    defer keep.deinit();
    try handle.update(cx, Fixture.closeDuringEdit);
    try t.expectEqual(1, keep.read(cx).count);
    try t.expectEqual(0, host.state.registered.items.len);
    const fresh = try cx.openWindow(.{}, Counter.make);
    try t.expect(!handle.isOpen(cx) and fresh.isOpen(cx));
    try t.expectError(error.WindowClosed, handle.read(cx));
    try application.check();
}

fn exerciseLifecycle(allocator: std.mem.Allocator, host: *sim.TestPlatform) !void {
    var application = try gp.Application.init(allocator, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    const handle = try cx.openWindow(.{}, Counter.make);
    try handle.close(cx);
    try application.check();
}

test "ApplicationSession failed creation and first draw leave no dangling platform registrations" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    try t.checkAllAllocationFailures(a, exerciseLifecycle, .{&host});
    try t.expectEqual(0, host.state.registered.items.len);
}
