//! Window scopes, frame delivery and lifetime cases from app/test_app_context_tests.rs
//! and app/test_context.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const s = @import("../scheduler.zig");
const p = @import("../platform.zig");
const key = @import("../keystroke.zig");
const px = @import("../geometry.zig").px;
const context = @import("../test_context.zig");
const Test = context.TestAppContext;
const Visual = context.VisualTestContext;
const Empty = context.Empty;
const eq = t.expectEqual;
const expect = t.expect;

const Counter = struct {
    const Cx = app.Context(Counter);
    count: usize = 0,
    renders: usize = 0,
    fn build(_: *Window, _: *Cx) Counter {
        return .{};
    }
    pub fn render(self: *Counter, _: *Window, _: *Cx) Empty {
        self.renders += 1;
        return .{};
    }
    fn increment(self: *Counter, _: *Window, cx: *Cx) void {
        self.count += 1;
        cx.notify();
    }
    fn read(self: *const Counter, _: *const App) Counter {
        return self.*;
    }
};

const Flag = struct {
    pub const Output = void;
    value: *usize,
    next: usize,
    pub fn call(self: *const Flag, weak: app.AsyncApp) Flag {
        var handle = weak;
        defer handle.deinit();
        return self.*;
    }
    pub fn poll(self: *Flag, _: s.Waker) s.Poll(void) {
        self.value.* = self.next;
        return .{ .ready = {} };
    }
};
fn close(w: *Window, _: *App) void {
    w.removeWindow();
}
fn activate(w: *Window, _: *App) void {
    w.activateWindow();
}
fn refresh(w: *Window, _: *App) void {
    w.refresh();
}
fn buildEmpty(_: *Window, cx: *App) !e.Entity(Empty) {
    return cx.create(Empty{});
}
fn readNothing(_: *const App) void {}

test "context port typed updates, explicit dirty render, forced idle frame and no task pumping" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var root = try cx.addWindowView(Counter.build);
    defer root.deinit();
    const handle = root.cx.windowHandle().downcast(Counter).?;
    const before = try cx.readWindow(handle, Counter.read);
    try cx.updateWindow(handle, Counter.increment);
    try root.cx.update(refresh);
    try root.cx.runUntilParked();
    const after = try root.view.readWith(&root.cx, Counter.read);
    try eq(before.renders, after.renders);
    try eq(1, after.count);
    var item = try root.cx.platformWindow();
    defer item.deinit();
    try expect(item.simulateScheduledFrame());
    try eq(before.renders + 1, (try cx.readWindow(handle, Counter.read)).renders);
    _ = try cx.runFrame();
    try expect(!item.frameScheduled());
    var step: usize = 0;
    var task = try cx.spawn(&Flag{ .value = &step, .next = 1 });
    task.detach();
    item.forceFrame();
    try eq(before.renders + 2, (try cx.readWindow(handle, Counter.read)).renders);
    try eq(0, step);
    try expect(try cx.tick());
    try eq(1, step);
}

test "context port maximized and sized windows leave next-frame callbacks pending" {
    const Frame = struct {
        const Outer = @This();
        count: usize = 0,
        const Job = struct {
            frame: *Outer,
            pub fn call(job: *@This(), _: *Window, _: *App) void {
                job.frame.count += 1;
            }
        };
        pub fn call(self: *Outer, w: *Window, _: *app.Context(Empty)) !Empty {
            try w.onNextFrame(Job{ .frame = self });
            return .{};
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var frame = Frame{};
    const full = try cx.addWindow(&frame);
    const size = p.Size.init(px(640), px(480));
    const sized = try cx.openWindow(size, &frame);
    var first = cx.platform().expectWindow(full.id);
    defer first.deinit();
    var second = cx.platform().expectWindow(sized.id);
    defer second.deinit();
    try eq(cx.platform().primaryDisplay().?.bounds(), first.bounds());
    try eq(p.Bounds{ .size = size }, second.bounds());
    try eq(0, frame.count);
    try cx.runUntilParked();
    try eq(0, frame.count);
    var step: usize = 0;
    var task = try cx.spawn(&Flag{ .value = &step, .next = 1 });
    task.detach();
    try expect(try cx.runFrame());
    try eq(2, frame.count);
    try eq(0, step);
    try cx.runUntilParked();
    try eq(1, step);
}

test "context port one window, one app and shared runtime ticks remain independent" {
    const Frame = struct {
        delivered: usize = 0,
        pub fn call(self: *@This(), _: *Window, _: *App) void {
            self.delivered += 1;
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var other = try cx.newApp();
    defer other.deinit();
    var first = try cx.addEmptyWindow();
    defer first.deinit();
    var second = try cx.addEmptyWindow();
    defer second.deinit();
    var sibling = try other.addEmptyWindow();
    defer sibling.deinit();
    var frame = Frame{};
    for ([_]*Visual{ &first, &sibling }) |visual| {
        const Schedule = struct {
            frame: *Frame,
            pub fn call(self: *@This(), w: *Window, _: *App) !void {
                try w.onNextFrame(self.frame);
            }
        };
        var job = Schedule{ .frame = &frame };
        try visual.update(&job);
    }
    var independent = try second.platformWindow();
    defer independent.deinit();
    try expect(independent.simulateScheduledFrame());
    try eq(0, frame.delivered);
    try expect(try second.runFrame());
    try eq(1, frame.delivered);
    try expect(try other.runFrame());
    try eq(2, frame.delivered);
}

test "context port combined pump runs tasks around exactly one frame without advancing time" {
    const Steps = struct {
        const Outer = @This();
        step: usize = 0,
        const Next = struct {
            steps: *Outer,
            pub fn call(job: *@This(), w: *Window, cx: *App) !void {
                if (job.steps.step == 2) {
                    job.steps.step = 3;
                    return;
                }
                try eq(1, job.steps.step);
                var task = try cx.runtime.?.foreground.spawn(Flag{ .value = &job.steps.step, .next = 2 });
                task.detach();
                try w.onNextFrame(job.*);
            }
        };
        pub fn call(self: *@This(), w: *Window, _: *App) !void {
            try w.onNextFrame(Next{ .steps = self });
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    const start = cx.backgroundExecutor().now();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    var steps = Steps{};
    var task = try cx.spawn(&Flag{ .value = &steps.step, .next = 1 });
    task.detach();
    try visual.update(&steps);
    try visual.runUntilParkedWithFrame();
    try eq(2, steps.step);
    try eq(start, cx.backgroundExecutor().now());
    _ = try visual.runFrame();
    try eq(3, steps.step);
}

test "context port updates flush effects at outer scope but leave foreground work parked" {
    const Job = struct {
        const Outer = @This();
        step: usize = 0,
        cx: *Test,
        flushed: bool = false,
        const Deferred = struct {
            job: *Outer,
            pub fn call(self: *@This(), _: *App) void {
                self.job.flushed = true;
            }
        };
        fn schedule(self: *Outer, target: *App) !void {
            var task = try target.runtime.?.foreground.spawn(Flag{ .value = &self.step, .next = self.step + 1 });
            task.detach();
        }
        pub fn call(self: *Outer, target: *App) !void {
            try target.deferCallback(Deferred{ .job = self });
            try self.schedule(target);
            try expect(!self.flushed);
            try t.expectError(error.Borrowed, self.cx.openWindowWithOptions(.{}, buildEmpty));
        }
        const EntityJob = struct {
            job: *Outer,
            pub fn call(self: *@This(), _: *Counter, context_: *app.Context(Counter)) !void {
                try self.job.schedule(context_.app);
            }
        };
        const WindowJob = struct {
            job: *Outer,
            pub fn call(self: *@This(), _: *Counter, _: *Window, context_: *app.Context(Counter)) !void {
                try self.job.schedule(context_.app);
            }
        };
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var job = Job{ .cx = &cx };
    try cx.update(&job);
    try expect(job.flushed);
    try eq(0, job.step);
    try cx.runUntilParked();
    try eq(1, job.step);
    var entity = try cx.create(Counter{});
    defer entity.deinit();
    var entity_job = Job.EntityJob{ .job = &job };
    try entity.update(&cx, &entity_job);
    try eq(1, job.step);
    try cx.runUntilParked();
    try eq(2, job.step);
    const window = try cx.addWindow(Counter.build);
    var window_job = Job.WindowJob{ .job = &job };
    try cx.updateWindow(window, &window_job);
    try eq(2, job.step);
    try cx.runUntilParked();
    try eq(3, job.step);
}

test "context port visual creation, root and weak updates use the entity's own window" {
    const Inner = struct {
        fn build(_: *app.Context(@This())) @This() {
            return .{};
        }
        fn identify(_: *@This(), w: *Window, _: *app.Context(@This())) p.types.WindowId {
            return w.windowHandle().?.id;
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    var other = try cx.addWindowView(Counter.build);
    defer other.deinit();
    try other.view.updateIn(&visual, Counter.increment);
    try eq(1, (try other.view.readWith(&visual, Counter.read)).count);
    var local = try visual.new(Inner, Inner.build);
    defer local.deinit();
    var weak = local.downgrade();
    defer weak.deinit();
    try eq(visual.windowHandle().id, try local.updateIn(&other.cx, Inner.identify));
    try eq(visual.windowHandle().id, try weak.updateIn(&other.cx, Inner.identify));
    try visual.update(close);
    try t.expectError(error.NoCurrentWindow, local.updateIn(&other.cx, Inner.identify));
    var unmounted = try cx.create(Inner{});
    defer unmounted.deinit();
    try t.expectError(error.NoCurrentWindow, unmounted.updateIn(&other.cx, Inner.identify));
}

test "context port platform inspection during update, activation, close and late errors" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    var inspection = try visual.platformWindow();
    defer inspection.deinit();
    const Show = struct {
        visual: *Visual,
        pub fn call(self: *@This(), w: *Window, _: *App) !void {
            var current = try self.visual.platformWindow();
            defer current.deinit();
            try w.setWindowTitle("window");
            try t.expectEqualStrings("window", current.title().?);
            w.host.?.native.setDocumentPath("/test");
            var stroke = try key.KeybindingKeystroke.fromKeystroke(a, .{ .key = "escape" });
            defer stroke.deinit(a);
            w.host.?.native.previewFile("/preview", &.{stroke});
        }
    };
    var job = Show{ .visual = &visual };
    try visual.update(&job);
    try t.expectEqualStrings("window", (try visual.windowTitle()).?);
    try t.expectEqualStrings("/test", (try visual.documentPath()).?);
    var snapshot = try visual.windowStatus(a);
    defer snapshot.deinit();
    const preview = (try visual.previewedFile()).?;
    try t.expectEqualStrings("/preview", preview.path);
    try t.expectEqualStrings("escape", preview.dismiss_keystrokes[0].inner.key);
    try expect(!inspection.isActive());
    try visual.update(activate);
    try cx.runUntilParked();
    try expect(inspection.isActive());
    try visual.deactivateWindow();
    try expect(!inspection.isActive());
    try visual.update(activate);
    try cx.runUntilParked();
    try eq(visual.window.id, cx.platform().activeWindow().?);
    try expect(!try visual.simulateClose());
    var allowed = false;
    inspection.onShouldClose(.init(&allowed, struct {
        fn canClose(permit: *bool) bool {
            return permit.*;
        }
    }.canClose));
    try expect(!try visual.simulateClose());
    allowed = true;
    try expect(try visual.simulateClose());
    try visual.update(close);
    try expect(cx.platform().activeWindow() == null);
    try expect(cx.platform().window(visual.window.id) == null);
    try t.expectEqualStrings("window", inspection.title().?);
    inspection.setDocumentPath(null);
    inspection.previewFile("/replacement", &.{});
    try t.expectEqualStrings("window", snapshot.title.?);
    try t.expectEqualStrings("/test", snapshot.document_path.?);
    try t.expectEqualStrings("/preview", snapshot.preview.?.path);
    try t.expectEqualStrings("escape", snapshot.preview.?.dismiss_keystrokes[0].inner.key);
    try t.expectError(error.WindowClosed, visual.windowStatus(a));
    try t.expectError(error.WindowClosed, visual.platformWindow());
    try t.expectError(error.WindowClosed, visual.simulateClick(.{}, .{}));
    try t.expectError(error.WindowClosed, visual.deactivateWindow());
    try t.expectError(error.WindowClosed, cx.captureScreenshot(visual.window));
}

test "context port visual owns the app without driving sibling tasks at release" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var peer = try cx.newApp();
    var weak = peer.toAsync();
    defer weak.deinit();
    var visual = try peer.addEmptyWindow();
    peer.deinit();
    try visual.update(refresh);
    var step: usize = 0;
    var task = try cx.spawn(&Flag{ .value = &step, .next = 1 });
    task.detach();
    const Drop = struct {
        window: *Visual,
        pub fn call(self: *@This(), _: *App) void {
            self.window.deinit();
        }
    };
    var drop = Drop{ .window = &visual };
    try cx.update(&drop);
    try eq(0, step);
    try t.expectError(error.Released, weak.read(readNothing));
    try cx.runUntilParked();
    try eq(1, step);
}

test "context port window placement, visibility, scale, manager requests and accessibility" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    const bounds = p.Bounds.init(.init(px(10), px(20)), .init(px(300), px(200)));
    const windowed = p.types.WindowBounds{ .windowed = bounds };
    const fullscreen = p.types.WindowBounds{ .fullscreen = bounds };
    const maximized = p.types.WindowBounds{ .maximized = bounds };
    const full = try cx.openWindowWithOptions(.{ .window_bounds = fullscreen }, buildEmpty);
    var first = cx.platform().expectWindow(full.id);
    defer first.deinit();
    try eq(fullscreen, first.windowBounds());
    try first.toggleFullscreen();
    try eq(windowed, first.windowBounds());
    const max = try cx.openWindowWithOptions(.{ .window_bounds = maximized }, buildEmpty);
    var visual = Visual.fromWindow(max.erase(), &cx);
    defer visual.deinit();
    var item = try visual.platformWindow();
    defer item.deinit();
    try eq(maximized, item.windowBounds());
    try item.setBounds(.{}, null);
    try eq(maximized, item.windowBounds());
    try item.toggleFullscreen();
    try item.zoom();
    try eq(fullscreen, item.windowBounds());
    try item.toggleFullscreen();
    try eq(maximized, item.windowBounds());
    try item.zoom();
    try eq(windowed, item.windowBounds());
    try cx.runUntilParked();
    const Methods = struct {
        fn request(w: *Window, _: *App) void {
            const native = w.host.?.native;
            native.minimize();
            native.startWindowMove();
            native.showWindowMenu(.init(px(3), px(4)));
        }
        fn size(w: *Window, _: *App) p.Size {
            return w.viewportSize();
        }
        fn scale(w: *Window, _: *App) f32 {
            return w.scaleFactor();
        }
        fn accessible(w: *Window, _: *App) bool {
            return w.isA11yActive();
        }
    };
    try eq(0, item.minimizeCount());
    try eq(0, item.windowMoveCount());
    try expect(item.windowMenuPosition() == null);
    try visual.update(Methods.request);
    try eq(1, item.minimizeCount());
    try eq(1, item.windowMoveCount());
    try eq(p.Point.init(px(3), px(4)), item.windowMenuPosition().?);
    try eq(2, try visual.update(Methods.scale));
    const size = p.Size.init(px(640), px(480));
    try visual.simulateResize(size);
    try eq(size, try visual.update(Methods.size));
    try visual.simulateScaleFactorChange(1);
    try eq(1, try visual.update(Methods.scale));
    try eq(size, try visual.update(Methods.size));
    try visual.simulateVisibilityChange(.hidden);
    try eq(.hidden, item.visibility());
    try visual.simulateVisibilityChange(.visible);
    try expect(item.frameScheduled());
    try visual.simulateAccessibilityActivation();
    _ = try visual.runFrame();
    try expect(try visual.update(Methods.accessible));
}

test "context port input rechecks registration if the pending frame closes the window" {
    const Schedule = struct {
        fn register(w: *Window, _: *App) !void {
            try w.onNextFrame(close);
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    try visual.update(Schedule.register);
    try visual.simulateMouseDown(.{}, .left, .{});
    try t.expectError(error.WindowClosed, visual.platformWindow());
}

test "context port current window follows nested creation, most recent frame reads and closure" {
    const Reader = struct {
        target: *e.Entity(u32),
        pub fn call(self: *const @This(), _: *Window, _: *app.Context(@This())) @This() {
            return self.*;
        }
        pub fn render(self: *@This(), _: *Window, cx: *app.Context(@This())) Empty {
            _ = self.target.read(cx.app);
            return .{};
        }
    };
    const Create = struct {
        pub fn create(_: *Window, cx: *App) !e.Entity(u32) {
            return cx.create(@as(u32, 1));
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var origin = try cx.addEmptyWindow();
    defer origin.deinit();
    var shared = try origin.update(Create.create);
    const id = shared.entityId();
    try eq(origin.window.id, cx.currentWindow(id).?.id);
    const reader = Reader{ .target = &shared };
    const first = try cx.addWindow(&reader);
    const second = try cx.addWindow(&reader);
    try eq(second.id, cx.currentWindow(id).?.id);
    var native = cx.platform().expectWindow(first.id);
    defer native.deinit();
    native.forceFrame();
    try cx.check();
    try eq(first.id, cx.currentWindow(id).?.id);
    var visual = Visual.fromWindow(first.erase(), &cx);
    defer visual.deinit();
    try visual.update(close);
    try expect(cx.currentWindow(id) == null);
    var peer = Visual.fromWindow(second.erase(), &cx);
    defer peer.deinit();
    try peer.update(refresh);
    _ = try cx.runFrame();
    try eq(second.id, cx.currentWindow(id).?.id);
    try peer.update(close);
    shared.deinit();
    try cx.update(struct {
        fn flush(_: *App) void {}
    }.flush);
    var next = try origin.create(@as(u32, 2));
    defer next.deinit();
    try expect(cx.currentWindow(id) == null);
    try eq(origin.window.id, cx.currentWindow(next.entityId()).?.id);
}

test "context port visual context wraps windows opened by the borrowed application" {
    const Raw = struct {
        fn open(cx: *App) !gp.WindowHandle(Empty) {
            return cx.openWindow(context.testWindowOptions(.{ .size = .init(px(90), px(41)) }), buildEmpty);
        }
        fn root(view: *const Window.Views.AnyView, _: *Window, _: *App) e.EntityId {
            return view.entityId();
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    const handle = (try cx.update(Raw.open)).erase();
    var visual = Visual.fromWindow(handle, &cx);
    defer visual.deinit();
    const id = try cx.updateWindow(handle, Raw.root);
    try eq(handle.id, cx.currentWindow(id).?.id);
    try visual.update(close);
    try expect(cx.currentWindow(id) == null);
}
