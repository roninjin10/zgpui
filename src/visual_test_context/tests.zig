//! Offscreen integration cases from app/visual_test_context.rs. Zig rewrite
//! under Apache-2.0. The platform fixture never opens a native window.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const App = @import("../app.zig").App;
const Window = @import("../window.zig").Window;
const Entity = @import("../entity.zig").Entity;
const platform = @import("../test_platform.zig");
const ex = @import("../executor.zig");
const testing = @import("../testing.zig");
const s = @import("../scheduler.zig");
const Visual = @import("../visual_test_context.zig").VisualTestAppContext;
const px = @import("../geometry.zig").px;
const Empty = Window.E.Empty;

fn empty(_: *Window, cx: *App) !Entity(Empty) {
    return cx.create(Empty{});
}
fn close(_: *const Window.Views.AnyView, w: *Window, _: *App) void {
    w.removeWindow();
}

test "context port visual offscreen placement, input and closed-window errors" {
    var rt = try testing.newRuntime(a, t.io, 0);
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var host = try platform.TestPlatform.init(a, fg);
    defer host.deinit();
    var cx = try Visual.init(a, t.io, host.platform());
    defer cx.deinit();
    const window = (try cx.openOffscreenWindowDefault(empty)).erase();
    var inspection = host.expectWindow(window.id);
    defer inspection.deinit();
    try t.expectEqual(px(-10000), inspection.bounds().origin.x);
    try t.expectEqual(px(-10000), inspection.bounds().origin.y);
    try t.expectEqual(px(1280), inspection.bounds().size.width);
    try t.expectEqual(px(800), inspection.bounds().size.height);
    try t.expect(!inspection.isActive());
    try cx.simulateMouseMove(window, .{}, .left, .{});
    try cx.simulateClick(window, .{}, .{});
    try cx.simulateKeystrokes(window, "cmd-p escape");
    try cx.simulateInput(window, "a𝄞");
    try t.expectError(error.NoHeadlessRenderer, cx.captureScreenshot(window));
    try cx.updateWindow(window, close);
    try t.expectError(error.WindowClosed, cx.captureScreenshot(window));
    try t.expectError(error.WindowClosed, cx.simulateClick(window, .{}, .{}));
}

test "context port last visual clone cancels parked entity owners before leak detection" {
    var rt = try testing.newRuntime(a, t.io, 0);
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var host = try platform.TestPlatform.init(a, fg);
    defer host.deinit();
    var cx = try Visual.init(a, t.io, host.platform());
    const Park = struct {
        pub const Output = void;
        entity: Entity(u8),
        dropped: *bool,
        timer: s.Timer,
        pub fn poll(job: *@This(), w: s.Waker) s.Poll(void) {
            return job.timer.poll(w);
        }
        pub fn deinit(job: *@This()) void {
            job.timer.deinit();
            job.entity.deinit();
            job.dropped.* = true;
        }
    };
    var dropped = false;
    var task = try cx.foregroundExecutor().spawn(Park{
        .entity = try cx.create(@as(u8, 10)),
        .dropped = &dropped,
        .timer = try cx.scheduler().timer(.fromSeconds(99)),
    });
    task.detach();
    try cx.runUntilParked();
    var other = cx.clone();
    cx.deinit();
    try t.expect(!dropped);
    other.deinit();
    try t.expect(dropped);
}

test "context port visual waits poll through the deadline and settle 32ms of animations" {
    var rt = try testing.newRuntime(a, t.io, 0);
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var host = try platform.TestPlatform.init(a, fg);
    defer host.deinit();
    var cx = try Visual.init(a, t.io, host.platform());
    defer cx.deinit();
    const Probe = struct {
        count: usize = 0,
        pub fn call(self: *@This(), value: *const u32) bool {
            self.count += 1;
            return value.* == 9;
        }
    };
    var probe = Probe{};
    var target = try cx.create(@as(u32, 0));
    defer target.deinit();
    var wait = cx.waitFor(&target, &probe, .fromMilliseconds(25));
    defer wait.deinit();
    try t.expect(wait.poll(.noop) == .pending);
    for (0..2) |_| {
        try cx.advanceClock(.fromMilliseconds(10));
        try t.expect(wait.poll(.noop) == .pending);
    }
    try target.write(&cx, 9);
    try cx.advanceClock(.fromMilliseconds(5));
    try t.expect(wait.poll(.noop) == .ready);
    try t.expectEqual(4, probe.count);
    try target.write(&cx, 1);
    var expired = cx.waitFor(&target, &probe, .fromMilliseconds(15));
    defer expired.deinit();
    const block = testing.TestForegroundExecutorExt.init(cx.foregroundExecutor().*);
    try t.expectError(error.Timeout, block.blockTest(&expired));
    const before = cx.backgroundExecutor().now();
    var settle = try cx.waitForAnimations();
    defer settle.deinit();
    try block.blockTest(&settle);
    try t.expectEqual(std.Io.Duration.fromMilliseconds(32), before.durationTo(cx.backgroundExecutor().now()));
}

test "context port visual wait errors, cancellation and owned predicates release immediately" {
    var rt = try testing.newRuntime(a, t.io, 0);
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var host = try platform.TestPlatform.init(a, fg);
    defer host.deinit();
    var cx = try Visual.init(a, t.io, host.platform());
    defer cx.deinit();
    const Wait = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: *const u8) bool {
            return false;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var entity = try cx.create(@as(u8, 42));
    var cancelled = cx.waitFor(&entity, Wait{ .drops = &drops }, .fromSeconds(3));
    try t.expect(cancelled.poll(.noop) == .pending);
    cancelled.deinit();
    try t.expectEqual(1, drops);
    var released = cx.waitFor(&entity, Wait{ .drops = &drops }, .fromSeconds(3));
    defer released.deinit();
    entity.deinit();
    try t.expectEqual(error.EntityReleased, released.poll(.noop).failed);
    try t.expectEqual(2, drops);
    var other = try @import("../app.zig").ApplicationHandle.init(a, t.io);
    defer other.deinit();
    var foreign = try other.new(u8, struct {
        fn value(_: *@import("../app.zig").Context(u8)) u8 {
            return 7;
        }
    }.value);
    defer foreign.deinit();
    var wrong = cx.waitFor(&foreign, Wait{ .drops = &drops }, .zero);
    defer wrong.deinit();
    try t.expectEqual(error.WrongContext, wrong.poll(.noop).failed);
    try t.expectEqual(3, drops);
}
