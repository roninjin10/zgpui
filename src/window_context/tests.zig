//! Integration tests for the native Zig rewrite of GPUI window_context.rs
//! and app/async_context.rs, Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const wc = @import("../window_context.zig");
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const sim = @import("../test_platform.zig");
const exec = @import("../executor.zig");
const s = @import("../scheduler.zig");
const Empty = @import("../view.zig").EmptyView;
const Id = @import("../platform_types.zig").WindowId;

const Fixture = struct {
    clock: s.TestRuntime,
    platform: *sim.TestPlatform,
    application: gp.Application,
    cx: *App,

    fn init() !Fixture {
        return initWithAllocator(a);
    }

    fn initWithAllocator(allocator: std.mem.Allocator) !Fixture {
        var clock = try s.TestRuntime.init(allocator, t.io, .{});
        errdefer clock.deinit();
        const fg = exec.ForegroundExecutor.fromLocal(clock.scheduler().foreground());
        defer fg.deinit();
        const platform = try a.create(sim.TestPlatform);
        errdefer a.destroy(platform);
        platform.* = try sim.TestPlatform.init(a, fg);
        errdefer platform.deinit();
        var application = try gp.Application.init(allocator, t.io, platform.platform());
        application.setQuitMode(.explicit);
        return .{ .clock = clock, .platform = platform, .application = application, .cx = application.runtime.appContext() };
    }

    fn deinit(self: *Fixture) void {
        self.application.deinit();
        self.platform.deinit();
        a.destroy(self.platform);
        self.clock.deinit();
    }

    fn open(self: *Fixture) !gp.WindowHandle(Empty) {
        return self.cx.openWindow(.{}, struct {
            fn build(_: *Window, cx: *App) !e.Entity(Empty) {
                return cx.create(Empty{});
            }
        }.build);
    }
};

fn windowId(window: *Window, _: *App) Id {
    return window.windowHandle().?.id;
}
fn number(_: *Window, _: *app.Context(u32)) u32 {
    return 5;
}
fn increment(value: *u32, window: *Window, cx: *app.Context(u32)) Id {
    value.* += 1;
    cx.notify();
    return window.windowHandle().?.id;
}

test "WindowContext associated window and entity current window are independent" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = try fixture.open();
    const second = try fixture.open();
    var async_window = gp.AsyncWindowContext.init(fixture.cx, first.erase());
    defer async_window.deinit();
    var cx = wc.WindowContext.fromAsync(&async_window);
    defer cx.deinit();
    var other = wc.StrongWindowContext.init(fixture.cx, second.erase());
    defer other.deinit();
    try t.expectEqual(first.id, cx.windowHandle().id);
    try t.expectEqual(first.id, try cx.updateContextWindow(windowId));
    var value = try other.newWindowEntity(u32, number);
    defer value.deinit();
    var weak = value.downgrade();
    defer weak.deinit();
    try t.expectEqual(second.id, try value.updateIn(&cx, increment));
    try t.expectEqual(second.id, try weak.updateIn(&cx, increment));
    try t.expectEqual(7, value.read(fixture.cx).*);
    try first.close(fixture.cx);
    try t.expectError(error.WindowClosed, cx.update(windowId));
    try t.expectEqual(second.id, try value.updateIn(&cx, increment));
    try second.close(fixture.cx);
    try t.expectError(error.NoCurrentWindow, value.updateIn(&cx, increment));
    try t.expectError(error.NoCurrentWindow, weak.updateIn(&cx, increment));
    value.deinit();
    try t.expectError(error.EntityReleased, weak.updateIn(&cx, increment));
    try fixture.application.check();
}

const Focusable = struct {
    handle: @import("../focus.zig").FocusHandle,

    pub fn focusHandle(self: *const Focusable, _: *const App) @import("../focus.zig").FocusHandle {
        return self.handle.clone();
    }

    pub fn deinit(self: *Focusable) void {
        self.handle.deinit();
    }

    pub fn render(_: *Focusable, _: *Window, _: *app.Context(Focusable)) @import("../element.zig").Empty(Window) {
        return .{};
    }

    fn make(_: *Window, cx: *app.Context(Focusable)) !Focusable {
        return .{ .handle = try cx.app.focusHandle() };
    }
};

test "WindowContext typed root replacement, snapshot, focus and error rollback" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const other = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    const Probe = struct {
        fn getId(root: anytype, _: *const App) e.EntityId {
            return root.entityId();
        }
        fn snapshot(root: *const Window.Views.AnyView, window: *Window, x: *App) !e.Entity(Focusable) {
            const old = root.entityId();
            var replacement = try wc.replaceRoot(window, x, Focusable, Focusable.make);
            errdefer replacement.deinit();
            try t.expectEqual(old, root.entityId());
            try t.expectEqual(replacement.entityId(), window.root_view);
            try t.expect(window.dirty);
            try t.expect(root.entityType().is(Empty));
            return replacement;
        }
        fn fail(_: *Window, _: *app.Context(Empty)) !Empty {
            return error.BuildRejected;
        }
        fn empty(_: *Window, _: *app.Context(Empty)) Empty {
            return .{};
        }
        fn rootId(root: *const Window.Views.AnyView, _: *Window, _: *App) e.EntityId {
            return root.entityId();
        }
        fn focusLater(_: *Focusable, window: *Window, context: *app.Context(Focusable)) !void {
            window.blur();
            try wc.focusSelf(context, window);
            try t.expect(window.focusedId() == null);
        }
    };
    const previous = try cx.readWindow(handle, Probe.getId);
    try t.expectError(error.BuildRejected, cx.replaceRootView(Empty, Probe.fail));
    try t.expectEqual(previous, try cx.updateRoot(Probe.rootId));
    var replacement = try cx.updateRoot(Probe.snapshot);
    defer replacement.deinit();
    try t.expectError(error.TypeMismatch, cx.readWindow(handle, Probe.getId));
    const host = f.application.runtime.lookup(handle.id).?;
    const typed = host.handle().downcast(Focusable).?;
    try t.expectEqual(replacement.entityId(), try cx.readWindow(typed, Probe.getId));
    try t.expectEqual(replacement.entityId(), try cx.updateRoot(Probe.rootId));
    try t.expectEqual(try cx.readWindow(other, Probe.getId), try cx.updateWindow(other.erase(), Probe.rootId));
    try cx.focus(&replacement);
    const id = replacement.read(f.cx).handle.id;
    try t.expectEqual(id, host.window.focusedId().?);
    try replacement.updateIn(&cx, Probe.focusLater);
    try t.expectEqual(id, host.window.focusedId().?);
    var other_context = wc.ScopedWindowContext.init(f.cx, other.erase());
    defer other_context.deinit();
    try other_context.focus(&replacement);
    try t.expectEqual(id, f.application.runtime.lookup(other.id).?.window.focusedId().?);
    var back = try cx.replaceRootView(Empty, Probe.empty);
    defer back.deinit();
    try t.expectEqual(back.entityId(), try cx.readWindow(handle, Probe.getId));
    try f.application.check();
}

test "WindowContext insertion, nested creation, close before delivery and optional observers" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.open();
    const second = try f.open();
    var source = wc.WindowContext.init(f.cx, first.erase());
    defer source.deinit();
    var dest = wc.WindowContext.init(f.cx, second.erase());
    defer dest.deinit();
    const Probe = struct {
        seen: usize = 0,
        last: ?Id = null,
        pub fn call(self: *@This(), _: *u32, window: ?*Window, _: *app.Context(u32)) void {
            self.seen += 1;
            self.last = if (window) |w| w.windowHandle().?.id else null;
        }
        fn construct(_: *app.Context(u32)) u32 {
            return 22;
        }
        fn fail(_: *app.Context(u32)) !u32 {
            return error.Unavailable;
        }
        fn parent(context: *app.Context(e.Entity(u32))) !e.Entity(u32) {
            return context.app.new(u32, construct);
        }
        fn close(window: *Window, x: *App) !e.Entity(u32) {
            const result = try x.create(@as(u32, 41));
            window.removeWindow();
            return result;
        }
        fn get(value: *const u32, _: *const App) u32 {
            return value.*;
        }
    };
    var probe = Probe{};
    var subscription = try f.cx.observeNew(u32, &probe);
    defer subscription.deinit();
    var slot = try source.reserveEntity(u32);
    defer slot.deinit();
    const id = slot.entityId();
    try t.expectError(error.Unavailable, dest.insertEntity(&slot, Probe.fail));
    try t.expectEqual(0, probe.seen);
    var entity = try dest.insertEntity(&slot, Probe.construct);
    defer entity.deinit();
    try t.expectEqual(id, entity.entityId());
    try t.expectError(error.SlotConsumed, dest.insertEntity(&slot, Probe.construct));
    try t.expectEqual(second.id, probe.last.?);
    try t.expectEqual(second.id, source.withWindow(id, windowId).?);
    var parent = try dest.new(e.Entity(u32), Probe.parent);
    defer parent.deinit();
    try t.expectEqual(2, probe.seen);
    try t.expectEqual(second.id, dest.withWindow(parent.read(f.cx).entityId(), windowId).?);
    var orphan = try dest.update(Probe.close);
    defer orphan.deinit();
    try t.expect(probe.last == null);
    try t.expect(dest.withWindow(orphan.entityId(), windowId) == null);
    var late = try dest.new(u32, Probe.construct);
    defer late.deinit();
    try t.expectEqual(4, probe.seen);
    try t.expectEqual(22, try late.readWith(&dest, Probe.get));
    try t.expectError(error.NoCurrentWindow, late.updateIn(&source, increment));
    try t.expectError(error.WindowClosed, dest.newWindowEntity(u32, number));
    try f.application.check();
}

test "WindowContext leases, callback errors, reentry, global state and scoped effects" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    var value = try cx.newWindowEntity(u32, number);
    defer value.deinit();
    const Probe = struct {
        outer: *wc.WindowContext,
        id: e.EntityId,
        count: usize = 0,
        pub fn call(self: *@This(), window: *Window, x: *App) !usize {
            self.count += 1;
            try t.expectError(error.Borrowed, self.outer.update(windowId));
            try t.expect(self.outer.withWindow(self.id, windowId) == null);
            var scoped = wc.ScopedWindowContext.init(x, window.windowHandle().?);
            defer scoped.deinit();
            try t.expectError(error.WindowBusy, scoped.update(windowId));
            try t.expect(scoped.withWindow(self.id, windowId) == null);
            try x.setGlobal(@as(i16, 88));
            return self.count;
        }
        fn fail(_: *u32, _: *Window, context: *app.Context(u32)) !void {
            try t.expectError(error.AlreadyLeased, context.app.entities.tryRead(context.handle));
            return error.Refused;
        }
        fn tryAgain(_: *Window, _: *App) !void {
            return error.WindowBusy;
        }
        fn read(value_: *const i16, _: *const Window, _: *const App) i16 {
            return value_.*;
        }
        fn readApp(value_: *const i16, _: *const App) i16 {
            return value_.*;
        }
        fn change(value_: *i16, _: *Window, x: *App) !void {
            value_.* += 1;
            try t.expectError(error.AlreadyLeased, x.globalMut(i16));
            return error.UnexpectedChange;
        }
        fn set(value_: *u32, _: *app.Context(u32)) void {
            value_.* = 30;
        }
    };
    var probe = Probe{ .outer = &cx, .id = value.entityId() };
    try t.expectError(error.MissingGlobal, cx.readGlobal(i16, Probe.read));
    try t.expectEqual(1, try cx.update(&probe));
    try t.expectEqual(88, try cx.readGlobal(i16, Probe.read));
    try t.expectError(error.UnexpectedChange, cx.updateGlobal(i16, Probe.change));
    try t.expectEqual(89, try cx.readAppGlobal(i16, Probe.readApp));
    try t.expectError(error.Refused, value.updateIn(&cx, Probe.fail));
    try t.expectError(error.WindowBusy, cx.withWindow(value.entityId(), Probe.tryAgain).?);
    try value.update(&cx, Probe.set);
    try t.expectEqual(handle.id, try value.updateIn(&cx, increment));
    try t.expectEqual(31, value.read(f.cx).*);
    try f.application.check();
}

test "WindowContext async closures pin their context across polls and release captures on cancellation" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    const Future = struct {
        pub const Output = Id;
        context: *wc.WindowContext,
        waiting: bool = true,
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(Id) {
            if (self.waiting) {
                self.waiting = false;
                w.wakeByRef();
                return .pending;
            }
            return .{ .ready = self.context.update(windowId) catch |err| return .{ .failed = err } };
        }
    };
    const Factory = struct {
        starts: *usize,
        drops: *usize,
        pub fn call(self: *@This(), context: *wc.WindowContext) !Future {
            self.starts.* += 1;
            return .{ .context = context };
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn fail(_: *wc.WindowContext) !usize {
            return error.CouldNotStart;
        }
    };
    var starts: usize = 0;
    var drops: usize = 0;
    const job = Factory{ .starts = &starts, .drops = &drops };
    var task = try cx.spawnWithPriority(.high, job);
    defer task.deinit();
    var cancelled = try cx.spawn(job);
    cancelled.deinit();
    var failure = try cx.spawn(Factory.fail);
    defer failure.deinit();
    cx.deinit();
    try t.expectEqual(0, starts);
    try t.expectError(error.CouldNotStart, f.clock.scheduler().run());
    try f.clock.scheduler().run();
    try t.expectEqual(1, starts);
    try t.expectEqual(2, drops);
    try t.expectEqual(handle.id, task.poll(.noop).ready);
    try t.expectEqual(error.CouldNotStart, failure.poll(.noop).failed);
}

test "WindowContext lifetime distinguishes borrow, quitting, released and absent runtime" {
    var owner = try app.ApplicationHandle.init(a, t.io);
    defer owner.deinit();
    const handle = gp.AnyWindowHandle{ .id = @fromBackingInt(1), .root_type = .of(Empty) };
    var strong = wc.StrongWindowContext.init(&owner.cell.?.app, handle);
    defer strong.deinit();
    var copy = strong.clone();
    defer copy.deinit();
    var weak = try strong.toWeak();
    defer weak.deinit();
    var retained = weak.clone();
    defer retained.deinit();
    var legacy = try retained.asAsync();
    defer legacy.deinit();
    owner.deinit();
    strong.deinit();
    try t.expectError(error.NoApplication, weak.update(windowId));
    try copy.app_handle.beginShutdown();
    try t.expectError(error.Quitting, weak.update(windowId));
    copy.deinit();
    try t.expectError(error.Released, weak.update(windowId));
    var expired = wc.WindowContext.fromAsync(&legacy);
    defer expired.deinit();
    try t.expectError(error.Released, expired.update(windowId));
    try t.expect(expired.withWindow(.fromU64(1), windowId) == null);
}

test "WindowContext next-frame captures, strong entity pin, callback failure and close" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    const Frame = struct {
        calls: *usize,
        drops: *usize,
        pub fn call(self: *@This(), _: *Window, _: *App) !void {
            self.calls.* += 1;
            return error.FrameCallback;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn count(n: *u32, _: *Window, _: *app.Context(u32)) void {
            n.* += 1;
        }
        fn schedule(_: *u32, w: *Window, context: *app.Context(u32)) !void {
            try wc.onNextFrameIn(context, w, count);
        }
        fn deliver(w: *Window, _: *App) !void {
            try w.runHostedCallbacks();
        }
    };
    var calls: usize = 0;
    var drops: usize = 0;
    const frame = Frame{ .calls = &calls, .drops = &drops };
    try cx.onNextFrame(frame);
    var value = try cx.newWindowEntity(u32, number);
    defer value.deinit();
    var weak = value.downgrade();
    defer weak.deinit();
    try value.updateIn(&cx, Frame.schedule);
    value.deinit();
    try t.expect(weak.isUpgradable());
    try t.expectError(error.FrameCallback, cx.update(Frame.deliver));
    try t.expect(!weak.isUpgradable());
    try t.expectEqual(1, calls);
    try t.expectEqual(1, drops);
    try cx.onNextFrame(frame);
    try handle.close(f.cx);
    try t.expectEqual(2, drops);
    try t.expectError(error.WindowClosed, cx.onNextFrame(frame));
    try t.expectEqual(2, drops);
    try f.application.check();
}

test "WindowContext task uses weak entity, background future and prompt cancellation" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    const Job = struct {
        pub const Output = usize;
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(usize) {
            return .{ .ready = 65 };
        }
        fn start(weak: *const e.WeakEntity(u32), context: *wc.WindowContext) bool {
            return !weak.isUpgradable() and context.windowHandle().root_type.is(Empty);
        }
        fn schedule(_: *u32, w: *Window, context: *app.Context(u32)) !s.Task(bool) {
            return wc.spawnIn(context, w, start);
        }
    };
    var entity = try cx.newWindowEntity(u32, number);
    defer entity.deinit();
    var task = try entity.updateIn(&cx, Job.schedule);
    defer task.deinit();
    entity.deinit();
    var background = try cx.backgroundSpawn(Job{});
    defer background.deinit();
    const buttons = [_]@import("../platform_types.zig").PromptButton{ .{ .ok = .newStatic("Continue") }, .{ .cancel = .newStatic("Stop") } };
    var receiver = cx.prompt(.warning, "Proceed?", "A detail", &buttons);
    defer receiver.deinit();
    try t.expectEqualStrings("Proceed?", f.platform.pendingPrompt().?.message);
    try t.expect(receiver.poll(.noop) == .pending);
    try f.platform.simulatePromptAnswer("Stop");
    try f.clock.scheduler().run();
    try t.expect(task.poll(.noop).ready);
    try t.expectEqual(65, background.poll(.noop).ready);
    try t.expectEqual(1, receiver.poll(.noop).ready);
    try handle.close(f.cx);
    var cancelled = cx.prompt(.info, "Closed", null, &buttons);
    defer cancelled.deinit();
    try t.expect(cancelled.poll(.noop) == .cancelled);
    try t.expectEqual(error.AlreadyConsumed, cancelled.poll(.noop).failed);
}

test "WindowContext render publication follows last access, never last surviving subscriber" {
    const Model = struct {
        child: e.Entity(u32),
        pub fn deinit(self: *@This()) void {
            self.child.deinit();
        }
        pub fn render(self: *@This(), _: *Window, cx: *app.Context(@This())) !@import("../element.zig").Empty(Window) {
            _ = try cx.app.entities.tryRead(&self.child);
            return .{};
        }
        pub fn call(self: *const @This(), _: *Window, _: *app.Context(@This())) !@This() {
            return .{ .child = try self.child.clone() };
        }
    };
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.open();
    const second = try f.open();
    var cx = wc.WindowContext.init(f.cx, first.erase());
    defer cx.deinit();
    var other = wc.WindowContext.init(f.cx, second.erase());
    defer other.deinit();
    var model = Model{ .child = try cx.newWindowEntity(u32, number) };
    defer model.deinit();
    var left = try cx.replaceRootView(Model, &model);
    defer left.deinit();
    var right = try other.replaceRootView(Model, &model);
    defer right.deinit();
    var rng = std.Random.DefaultPrng.init(0x8d2c9e);
    const ids = [_]Id{ first.id, second.id };
    var last: Id = first.id;
    for (0..32) |i| {
        last = ids[if (i < 2) i else rng.random().uintLessThan(usize, 2)];
        const host = f.application.runtime.lookup(last).?;
        try host.draw(true);
        try t.expectEqual(last, try model.child.updateIn(&cx, increment));
    }
    try f.application.runtime.lookup(last).?.handle().close(f.cx);
    try t.expectError(error.NoCurrentWindow, model.child.updateIn(&cx, increment));
    try f.application.check();
}

test "WindowContext deferred callbacks, observations, events, globals and final release" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    var owner = try cx.newWindowEntity(u32, number);
    defer owner.deinit();
    var target = try f.cx.create(@as(u16, 4));
    defer target.deinit();
    const Context = app.Context(u32);
    const Probe = struct {
        released: ?u32 = null,
        fn deferred(n: *u32, _: *Window, _: *Context) void {
            n.* += 1;
        }
        fn change(n: *u32, h: *const e.Entity(u16), _: *Window, c: *Context) void {
            n.* += h.read(c.app).*;
        }
        fn event(n: *u32, _: *const e.Entity(u16), amount: *const u8, _: *Window, _: *Context) void {
            n.* += amount.*;
        }
        fn global(n: *u32, _: *Window, context: *Context) void {
            n.* += context.app.global(u8).*;
        }
        fn release(n: *u32, other: *u16, _: *Window, _: *Context) void {
            n.* += other.*;
        }
        pub fn call(self: *@This(), n: *u32, _: *Window, _: *App) void {
            self.released = n.*;
        }
    };
    var probe = Probe{};
    const w = f.application.runtime.lookup(handle.id).?.window;
    var context = Context{ .app = f.cx, .handle = &owner };
    var changes = try wc.observeIn(&context, &target, w, Probe.change);
    defer changes.deinit();
    var events = try wc.subscribeIn(&context, &target, u8, w, Probe.event);
    defer events.deinit();
    var globals = try wc.observeGlobalIn(&context, u8, w, Probe.global);
    defer globals.deinit();
    var releases = try wc.observeReleaseIn(&context, &target, w, Probe.release);
    defer releases.deinit();
    var on_release = try wc.onReleaseIn(&context, w, &probe);
    defer on_release.deinit();
    try wc.deferIn(&context, w, Probe.deferred);
    try f.cx.flush();
    try t.expectEqual(6, owner.read(f.cx).*);
    try f.cx.emit(target.entityId(), @as(u8, 3));
    try f.cx.emit(target.entityId(), @as(u16, 7));
    try f.cx.setGlobal(@as(u8, 2));
    try f.cx.tryNotify(target.entityId());
    try f.cx.flush();
    try t.expectEqual(15, owner.read(f.cx).*);
    changes.deinit();
    try f.cx.tryNotify(target.entityId());
    try f.cx.flush();
    try t.expectEqual(15, owner.read(f.cx).*);
    target.deinit();
    try f.cx.flush();
    try t.expectEqual(19, owner.read(f.cx).*);
    owner.deinit();
    try f.cx.flush();
    try t.expectEqual(19, probe.released.?);
}

test "WindowContext listener is weak and processor holds its entity strongly" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    var entity = try cx.newWindowEntity(u32, number);
    defer entity.deinit();
    const Handler = struct {
        fn listen(value: *u32, delta: *const u32, _: *Window, _: *app.Context(u32)) void {
            value.* += delta.*;
        }
        fn process(value: *u32, delta: u32, _: *Window, _: *app.Context(u32)) !u32 {
            if (delta == 0) return error.InvalidDelta;
            value.* += delta;
            return value.*;
        }
    };
    var context = app.Context(u32){ .app = f.cx, .handle = &entity };
    const w = f.application.runtime.lookup(handle.id).?.window;
    var listener = wc.listener(&context, Handler.listen);
    defer listener.deinit();
    var processor = try wc.processor(&context, Handler.process);
    entity.deinit();
    const n: u32 = 2;
    try listener.call(&n, w, f.cx);
    try t.expectError(error.InvalidDelta, processor.call(@as(u32, 0), w, f.cx));
    try t.expectEqual(10, try processor.call(@as(u32, 3), w, f.cx));
    processor.deinit();
    try listener.call(&n, w, f.cx);
    try t.expect(!listener.entity.isUpgradable());
    try f.application.check();
}

test "WindowContext allocation failure preserves caller capture and reusable reservation" {
    var failing = t.FailingAllocator.init(a, .{});
    var f = try Fixture.initWithAllocator(failing.allocator());
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    var reservation = try cx.reserveEntity(u32);
    defer reservation.deinit();
    const id = reservation.entityId();
    const Job = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: *Window, _: *App) void {}
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn asyncJob(_: *wc.WindowContext) void {}
        fn build(_: *app.Context(u32)) u32 {
            return 10;
        }
    };
    var drops: usize = 0;
    const job = Job{ .drops = &drops };
    {
        failing.fail_index = failing.alloc_index;
        defer failing.fail_index = std.math.maxInt(usize);
        try t.expectError(error.OutOfMemory, cx.insertEntity(&reservation, Job.build));
        try t.expectEqual(id, reservation.entityId());
        try t.expectError(error.OutOfMemory, cx.onNextFrame(job));
        try t.expectError(error.OutOfMemory, cx.spawn(Job.asyncJob));
        try t.expectError(error.OutOfMemory, cx.replaceRootView(Focusable, Focusable.make));
        try t.expect(handle.isOpen(f.cx));
        try t.expectEqual(0, drops);
    }
    var value = try cx.insertEntity(&reservation, Job.build);
    defer value.deinit();
    try t.expectEqual(handle.id, try value.updateIn(&cx, increment));
    try cx.onNextFrame(job);
    try handle.close(f.cx);
    try t.expectEqual(1, drops);
    try f.application.check();
}

test "WindowContext wrong application, retained callback pin and generation reuse" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    var other = try App.init(a, t.io);
    defer other.deinit();
    var foreign = try other.create(@as(u32, 10));
    defer foreign.deinit();
    try t.expectError(error.WrongContext, foreign.updateIn(&cx, increment));
    var value = try cx.newWindowEntity(u32, number);
    defer value.deinit();
    var weak = value.downgrade();
    defer weak.deinit();
    const Drop = struct {
        handle: *e.Entity(u32),
        pub fn call(self: *@This(), n: *u32, _: *Window, context: *app.Context(u32)) !u32 {
            self.handle.deinit();
            var pin = try context.entity();
            defer pin.deinit();
            return n.*;
        }
    };
    var drop = Drop{ .handle = &value };
    try t.expectEqual(5, try value.updateIn(&cx, &drop));
    try t.expect(!weak.isUpgradable());
    try f.cx.flush();
    var reused = try f.cx.create(@as(u32, 42));
    defer reused.deinit();
    try t.expect(!reused.entityId().eql(weak.entityId()));
    try t.expect(cx.withWindow(weak.entityId(), windowId) == null);
    try t.expectError(error.NoCurrentWindow, reused.updateIn(&cx, increment));
    try t.expectError(error.EntityReleased, weak.updateIn(&cx, increment));
    try f.application.check();
}

test "WindowContext inherited async app access survives window closure and onDrop runs once" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.open();
    var cx = wc.WindowContext.init(f.cx, first.erase());
    defer cx.deinit();
    try first.close(f.cx);
    const Probe = struct {
        count: u32 = 8,
        fn build(_: *Window, x: *App) !e.Entity(Empty) {
            return x.create(Empty{});
        }
        fn get(self: *const @This(), _: *const App) u32 {
            return self.count;
        }
        fn change(self: *@This(), _: *App) void {
            self.count += 1;
        }
        fn emit(_: *u32, c: *app.Context(u32)) !void {
            try c.emit(@as(u8, 3));
        }
        pub fn call(self: *@This(), _: *const e.Entity(u32), event: *const u8, _: *App) void {
            self.count += event.*;
        }
        fn drop(n: *u32, _: *app.Context(u32)) void {
            n.* += 1;
        }
    };
    try t.expect(cx.isTest());
    const fg = try cx.foregroundExecutor();
    defer fg.deinit();
    try t.expect(!try cx.hasGlobal(Probe));
    try t.expect(cx.tryReadGlobal(Probe, Probe.get) == null);
    try t.expectEqual(8, try cx.readDefaultGlobal(Probe, Probe.get));
    try cx.updateAppGlobal(Probe, Probe.change);
    try t.expectEqual(9, cx.tryReadGlobal(Probe, Probe.get).?);
    var task = cx.openWindow(.{}, Probe.build);
    defer task.deinit();
    const fresh = try task.poll(.noop).ready;
    try t.expect(fresh.isOpen(f.cx));
    try cx.refresh();
    try t.expect(f.application.runtime.lookup(fresh.id).?.window.dirty);
    var value = try f.cx.create(@as(u32, 1));
    defer value.deinit();
    var probe = Probe{};
    var sub = try cx.subscribe(&value, u8, &probe);
    defer sub.deinit();
    try value.update(&cx, Probe.emit);
    try t.expectEqual(11, probe.count);
    var weak = value.downgrade();
    defer weak.deinit();
    var guard = try cx.onDrop(&weak, Probe.drop);
    guard.deinit();
    guard.deinit();
    try t.expectEqual(2, value.read(f.cx).*);
    var expired = try cx.onDrop(&weak, Probe.drop);
    defer expired.deinit();
    value.deinit();
    try t.expectError(error.EntityReleased, expired.run());
    try f.application.check();
}

test "WindowContext context created in the initial builder resolves type and custom prompts" {
    var f = try Fixture.init();
    defer f.deinit();
    const types = @import("../platform_types.zig");
    const Probe = struct {
        context: ?wc.WindowContext = null,
        pub fn call(self: *@This(), w: *Window, x: *App) !e.Entity(Empty) {
            self.context = try wc.toAsync(w);
            return x.create(Empty{});
        }
        fn present(_: ?*anyopaque, level: types.PromptLevel, message: []const u8, detail: ?[]const u8, buttons: []const types.PromptButton, window: *Window, x: *App) !exec.Task(usize) {
            try t.expect(window.app == x);
            try t.expectEqual(.critical, level);
            try t.expectEqualStrings("Continue?", message);
            try t.expect(detail == null);
            try t.expect(buttons[0] == .ok and buttons[1].isCancel());
            return .ready(1);
        }
        fn generic(w: anytype, _: anytype) @TypeOf(w.windowHandle().?.id) {
            return w.windowHandle().?.id;
        }
    };
    var probe = Probe{};
    defer if (probe.context) |*c| c.deinit();
    const handle = try f.cx.openWindow(.{}, &probe);
    const cx = &probe.context.?;
    try t.expectEqual(handle, cx.windowHandle().downcast(Empty).?);
    try t.expectEqual(handle.id, try cx.update(Probe.generic));
    try f.cx.setGlobal(wc.PromptBuilder{ .mode = .custom, .present = Probe.present });
    var response = try cx.promptLabels(a, .critical, "Continue?", null, &.{ "ok", "cancel" });
    defer response.deinit();
    try t.expectEqual(1, response.poll(.noop).ready);
    try t.expect(!f.platform.hasPendingPrompt());
    try f.application.check();
}

test "WindowContext reentrant close while replacing the root safely releases both views" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    const Probe = struct {
        fn make(w: *Window, _: *app.Context(Empty)) Empty {
            w.removeWindow();
            return .{};
        }
    };
    try t.expectError(error.WindowClosed, cx.replaceRootView(Empty, Probe.make));
    try t.expect(!handle.isOpen(f.cx));
    try t.expectError(error.WindowClosed, cx.update(windowId));
    try f.application.check();
}

test "WindowContext generic defaults support direct visual test results and fallible closures" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const Direct = struct {
        const Self = @This();
        const Defaults = wc.Methods(Self);
        window: *Window,
        pub const newWindowEntity = Defaults.newWindowEntity;
        pub const replaceRootView = Defaults.replaceRootView;
        pub const focus = Defaults.focus;

        pub fn Result(comptime T: type) type {
            return T;
        }
        pub fn windowHandle(self: *const Self) gp.AnyWindowHandle {
            return self.window.windowHandle().?;
        }
        pub fn updateContextWindow(self: *const Self, callback: anytype) @TypeOf(e.invoke(callback, .{ self.window, self.window.app })) {
            const x = self.window.app;
            x.startUpdate();
            defer x.finishUpdate();
            const scope = wc.CreationScope.init(x, self.windowHandle().id);
            defer scope.deinit();
            return e.invoke(callback, .{ self.window, x });
        }
        fn identity(_: anytype, _: anytype) usize {
            return 17;
        }
        fn fail(_: *Window, _: *app.Context(u32)) !u32 {
            return error.Refused;
        }
    };
    const direct = Direct{ .window = f.application.runtime.lookup(handle.id).?.window };
    try t.expectEqual(@as(usize, 17), direct.updateContextWindow(Direct.identity));
    try t.expectError(error.Refused, direct.newWindowEntity(u32, Direct.fail));
    var root = try direct.replaceRootView(Focusable, Focusable.make);
    defer root.deinit();
    try direct.focus(&root);
    try t.expectEqual(root.read(f.cx).handle.id, direct.window.focusedId().?);
    var scoped = wc.ScopedWindowContext.init(f.cx, direct.windowHandle());
    defer scoped.deinit();
    var value = try direct.newWindowEntity(u32, number);
    defer value.deinit();
    try t.expectEqual(handle.id, try value.updateIn(&scoped, increment));
    try f.application.check();
}

test "WindowContext cancellation destroys an in-flight future before its borrowed context" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    const Pending = struct {
        pub const Output = void;
        context: *wc.WindowContext,
        seen: *?Id,

        pub fn poll(_: *@This(), _: s.Waker) s.Poll(void) {
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.seen.* = self.context.update(windowId) catch null;
        }
    };
    const Start = struct {
        seen: ?Id = null,
        started: bool = false,
        pub fn call(self: *@This(), context: *wc.WindowContext) Pending {
            self.started = true;
            return .{ .context = context, .seen = &self.seen };
        }
    };
    var job = Start{};
    var task = try cx.spawn(&job);
    defer task.deinit();
    cx.deinit();
    try f.clock.scheduler().run();
    try t.expect(job.started and job.seen == null);
    task.cancel();
    try f.clock.scheduler().run();
    try t.expect(task.poll(.noop) == .cancelled);
    try t.expectEqual(handle.id, job.seen.?);
    try f.application.check();
}

test "WindowContext foreign focus registry and direct callback failure leave the window reusable" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    var cx = wc.WindowContext.init(f.cx, handle.erase());
    defer cx.deinit();
    var other = try App.init(a, t.io);
    defer other.deinit();
    var h = try other.focusHandle();
    var view = f.cx.create(Focusable{ .handle = h }) catch |err| {
        h.deinit();
        return err;
    };
    defer view.deinit();
    try t.expectError(error.ForeignFocusHandle, cx.focus(&view));
    try t.expect(f.application.runtime.lookup(handle.id).?.window.focusedId() == null);
    try t.expectEqual(handle.id, try cx.update(windowId));
    try f.application.check();
}

test "Window assets share work and only useAsset records a view dependency" {
    const asset = @import("../asset_cache.zig");
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const w = f.application.runtime.lookup(handle.id).?.window;
    const Byte = struct {
        pub const Source = []const u8;
        pub const Output = u8;
        pub const Future = struct {
            pub const Output = u8;
            byte: u8,
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(u8) {
                return .{ .ready = self.byte };
            }
        };
        pub fn load(key: *const Source, _: *App) !Future {
            return .{ .byte = key.*[0] };
        }
    };
    const key: []const u8 = "glyph";
    try t.expect(try w.getAsset(Byte, &key) == null);
    const entry = try asset.assetEntry(Byte, &key, f.cx);
    try t.expectEqual(0, entry.state.views.ids.count());
    try t.expect(try w.useAsset(Byte, &key) == null);
    try t.expect(try w.useAsset(Byte, &key) == null);
    try t.expectEqual(1, entry.state.views.ids.count());
    try t.expect(entry.state.views.ids.contains(w.currentView()));
    try f.clock.scheduler().run();
    try t.expectEqual('g', (try w.getAsset(Byte, &key)).?);
    try t.expectEqual('g', (try w.useAsset(Byte, &key)).?);
}

test "Context.focusView checks both app ownership and the focusable entity" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const w = f.application.runtime.lookup(handle.id).?.window;
    var recipient = try f.cx.create(Focusable{ .handle = try f.cx.focusHandle() });
    defer recipient.deinit();
    var owner = try f.cx.create(@as(u8, 1));
    defer owner.deinit();
    const context = app.Context(u8){ .app = f.cx, .handle = &owner };
    try context.focusView(&recipient, w);
    try t.expectEqual(recipient.read(f.cx).handle.id, w.focusedId().?);
    var other = try Fixture.init();
    defer other.deinit();
    const second = try other.open();
    try t.expectError(error.WrongContext, context.focusView(&recipient, other.application.runtime.lookup(second.id).?.window));
}

test "Window.spawn forwards the associated window and releases the submitted context" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.open();
    const second = try f.open();
    const w = f.application.runtime.lookup(first.id).?.window;
    const other = f.application.runtime.lookup(second.id).?.window;
    const Job = struct {
        fn run(context: *wc.WindowContext) !Id {
            return context.update(windowId);
        }
        fn closed(context: *wc.WindowContext) !bool {
            try t.expectError(error.WindowClosed, context.update(windowId));
            return true;
        }
    };
    var active = try w.spawnWithPriority(.high, Job.run);
    defer active.deinit();
    var closed = try other.spawn(Job.closed);
    defer closed.deinit();
    other.removeWindow();
    try f.clock.scheduler().run();
    try t.expectEqual(first.id, active.poll(.noop).ready);
    try t.expect(closed.poll(.noop).ready);
}

test "Window presentation keeps deferred demand and does not consume frame callbacks" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const host = f.application.runtime.lookup(handle.id).?;
    var native = f.platform.expectWindow(handle.id);
    defer native.deinit();
    const w = host.window;
    const Batch = struct {
        count: usize = 0,
        pub fn call(self: *@This(), win: *Window, _: *App) !void {
            self.count += 1;
            if (self.count == 1) try win.onNextFrame(self);
        }
    };
    var batch: Batch = .{};
    try w.onNextFrame(&batch);
    const generation = w.generation;
    const draws = native.drawCount();
    native.setNextDrawOutcome(.deferred);
    try w.presentIfNeeded();
    try t.expect(host.pacer.needs_present);
    try w.presentIfNeeded();
    try t.expect(!host.pacer.needs_present);
    try w.presentIfNeeded();
    try t.expectEqual(draws + 2, native.drawCount());
    try t.expectEqual(0, batch.count);
    try t.expectEqual(1, try w.runNextFrameCallbacks());
    try t.expectEqual(1, batch.count);
    try t.expectEqual(1, try w.runNextFrameCallbacks());
    try t.expectEqual(2, batch.count);
    try t.expectEqual(0, try w.runNextFrameCallbacks());
    try t.expectEqual(generation, w.generation);
    try t.expectEqual(draws + 2, native.drawCount());
}

test "Window callback batch may close the host without invalidating a later callback" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const w = f.application.runtime.lookup(handle.id).?.window;
    const Batch = struct {
        observed: bool = false,
        fn close(win: *Window, _: *App) void {
            win.removeWindow();
        }
        pub fn call(self: *@This(), win: *Window, _: *App) void {
            self.observed = win.host.?.closing;
        }
    };
    var batch: Batch = .{};
    try w.onNextFrame(Batch.close);
    try w.onNextFrame(&batch);
    try t.expectEqual(2, try w.runNextFrameCallbacks());
    try t.expect(batch.observed);
    try t.expect(f.application.runtime.lookup(handle.id) == null);
}

test "Window.requestResize sends native geometry and boundsChanged supersedes a queued resize" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const host = f.application.runtime.lookup(handle.id).?;
    const w = host.window;
    var native = f.platform.expectWindow(handle.id);
    defer native.deinit();
    const g = @import("../geometry.zig");
    const requested = g.size(g.px(143), g.px(78));
    const origin = native.bounds().origin;
    const previous = native.contentSize();
    try w.requestResize(requested);
    try t.expectEqual(previous, native.contentSize());
    try f.clock.scheduler().run();
    try t.expectEqual(requested, native.contentSize());
    try t.expectEqual(origin, native.bounds().origin);
    try t.expectEqual(requested, w.viewportSize());
    // A bounds event during a draw cannot overwrite current layout. A
    // newer idle notification must supersede it even before the next tick.
    w.phase = .paint;
    native.simulateResize(.init(g.px(91), g.px(57)));
    w.phase = .idle;
    try t.expect(host.pending_resize != null);
    try t.expectEqual(requested, w.viewportSize());
    // Deliver the newer native size while still painting, then reconcile
    // explicitly before the pending frame runs.
    w.phase = .paint;
    native.simulateResize(.init(g.px(122), g.px(67)));
    w.phase = .idle;
    try t.expect(host.pending_resize != null);
    try w.boundsChanged();
    try t.expect(host.pending_resize == null);
    try t.expectEqual(native.contentSize(), w.viewportSize());
    try t.expectEqual(native.contentSize(), w.pointer.viewport_size);
    native.forceFrame();
    try t.expectEqual(native.contentSize(), w.viewportSize());
    try f.clock.scheduler().run();
}

test "App.shutdown refuses live updates and closes each registered window once" {
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    {
        f.cx.startUpdate();
        defer f.cx.finishUpdate();
        try t.expectError(error.Borrowed, f.cx.shutdown());
        try t.expect(f.application.runtime.lookup(handle.id) != null);
    }
    try f.cx.shutdown();
    try t.expect(f.application.runtime.lookup(handle.id) == null);
    try f.cx.shutdown();
    try t.expectError(error.Quitting, f.open());
}

test "Window raw handles forward native capabilities and stay distinct from GPUI root handles" {
    const p = @import("../platform.zig");
    var f = try Fixture.init();
    defer f.deinit();
    const handle = try f.open();
    const host = f.application.runtime.lookup(handle.id).?;
    const w = host.window;
    try t.expectEqual(handle.id, w.windowHandle().?.id);
    try t.expectError(error.HandleUnavailable, w.nativeWindowHandle());
    try t.expectError(error.HandleUnavailable, w.nativeDisplayHandle());

    // Supply just the optional native methods on the test platform.
    const Handles = struct {
        fn window(_: *anyopaque, _: std.meta.ArgsTuple(fn () anyerror!p.NativeWindowHandle)) anyerror!p.NativeWindowHandle {
            return .{ .web = 34 };
        }
        fn display(_: *anyopaque, _: std.meta.ArgsTuple(fn () anyerror!p.NativeDisplayHandle)) anyerror!p.NativeDisplayHandle {
            return .web;
        }
        fn denied(_: *anyopaque, _: std.meta.ArgsTuple(fn () anyerror!p.NativeDisplayHandle)) anyerror!p.NativeDisplayHandle {
            return error.DisplayDenied;
        }
    };
    const original = host.native.impl.methods;
    var table = original.*;
    table.windowHandle = Handles.window;
    table.displayHandle = Handles.display;
    host.native.impl.methods = &table;
    defer host.native.impl.methods = original;
    try t.expectEqual(34, (try w.nativeWindowHandle()).web);
    try t.expect((try w.nativeDisplayHandle()) == .web);
    table.displayHandle = Handles.denied;
    try t.expectError(error.DisplayDenied, w.nativeDisplayHandle());
    try t.expectEqual(handle.id, w.windowHandle().?.id);
}
