//! Native lifecycle delivery, ported from GPUI app.rs at 8033604e6b36
//! under Apache-2.0. Event payloads are borrowed for one dispatch.
const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const p = @import("../platform.zig");
const t = p.types;
const sub = @import("../subscription.zig");
const common = @import("../element/common.zig");
const invoke = @import("../entity.zig").invoke;
const s = @import("../scheduler.zig");

pub const SHUTDOWN_TIMEOUT: std.Io.Duration = .fromMilliseconds(200);

const Key = struct {
    event: *const @import("../window_keyboard.zig").KeystrokeEvent,
    window: *@import("../window.zig").Window,
};
const Signal = union(enum) {
    observe_key: Key,
    intercept_key: Key,
    keyboard,
    text_scale,
    thermal,
    sleep,
    wake,
    memory,
    power,
    lifecycle: t.AppLifecyclePhase,
    urls: []const []const u8,
    reopen,
    notification: t.SystemNotificationResponse,
    displays_changed,
    display: t.DisplayEvent,
    closed: t.WindowId,
    restart,
    quit,
};
const Kind = std.meta.Tag(Signal);

// Native URL, reopen and notification-response APIs each hold one callback.
// Keep an identity even for zero-sized capture types, including while a
// delivery is checked out of the subscriber set.
const Replacement = struct {
    revision: u64 = 0,
    fn current(self: *const Replacement, listener: *Listener) bool {
        return listener.revision == self.revision;
    }
};

const Listener = struct {
    revision: u64 = 0,
    ptr: *anyopaque,
    allocator: Allocator,
    call: *const fn (*anyopaque, *App, Signal) anyerror!void,
    alive: ?*const fn (*anyopaque) bool = null,
    destroy: *const fn (Allocator, *anyopaque, bool) void,

    pub fn deinit(self: *Listener) void {
        self.destroy(self.allocator, self.ptr, true);
    }

    fn init(a: Allocator, comptime kind: Kind, callback: anytype) !Listener {
        const F = @TypeOf(callback);
        const C = if (@typeInfo(F) == .@"fn") *const F else F;
        const Capture = struct {
            value: C,
            fn destroy(allocator: Allocator, raw: *anyopaque, owned: bool) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (owned) common.drop(allocator, &self.value);
                allocator.destroy(self);
            }
            fn isAlive(raw: *anyopaque) bool {
                const self: *@This() = @ptrCast(@alignCast(raw));
                return self.value.subscriberAlive();
            }
            fn run(raw: *anyopaque, cx: *App, event: Signal) !void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                const cb = if (@typeInfo(C) == .pointer) self.value else &self.value;
                switch (kind) {
                    .observe_key, .intercept_key => {
                        const payload = @field(event, @tagName(kind));
                        try common.unwrap(invoke(cb, .{ payload.event, payload.window, cx }));
                    },
                    .urls => try common.unwrap(invoke(cb, .{event.urls})),
                    .display => try common.unwrap(invoke(cb, .{ event.display, cx })),
                    .lifecycle => try common.unwrap(invoke(cb, .{ event.lifecycle, cx })),
                    .notification => try common.unwrap(invoke(cb, .{ event.notification, cx })),
                    .closed => try common.unwrap(invoke(cb, .{ cx, event.closed })),
                    .quit => {
                        const result = try common.unwrap(invoke(cb, .{cx}));
                        if (@TypeOf(result) != void) try cx.runtime.?.events.pending.add(cx, result);
                    },
                    else => try common.unwrap(invoke(cb, .{cx})),
                }
            }
        };
        const capture = try a.create(Capture);
        capture.* = .{ .value = callback };
        return .{
            .ptr = capture,
            .allocator = a,
            .call = Capture.run,
            .destroy = Capture.destroy,
            .alive = if (comptime kind == .observe_key and std.meta.hasFn(C, "subscriberAlive")) Capture.isAlive else null,
        };
    }
};

const Delivery = struct {
    cx: *App,
    event: Signal,
    fn visit(self: Delivery, listener: *Listener) bool {
        if (listener.alive) |alive| if (!alive(listener.ptr)) return false;
        listener.call(listener.ptr, self.cx, self.event) catch |err| self.cx.recordEffectError(err);
        if (self.cx.runtime.?.events.replacement(std.meta.activeTag(self.event))) |slot|
            return slot.current(listener);
        return self.event != .quit;
    }
};
const Listeners = sub.SubscriberSet(Kind, Listener);

/// All shutdown futures share a single deadline. Poll every unfinished
/// task before sleeping, including when an earlier handler fails.
const Pending = struct {
    pub const Output = void;
    const Future = struct {
        ptr: *anyopaque,
        poll_fn: *const fn (*anyopaque, s.Waker) s.Poll(void),
        drop_fn: *const fn (*anyopaque, Allocator) void,
        done: bool = false,

        fn init(a: Allocator, future: anytype) !Future {
            const F = @TypeOf(future);
            if (F.Output != void) @compileError("shutdown futures must resolve to void");
            const ops = struct {
                fn pollOne(raw: *anyopaque, w: s.Waker) s.Poll(void) {
                    const f: *F = @ptrCast(@alignCast(raw));
                    return f.poll(w);
                }
                fn destroy(raw: *anyopaque, allocator: Allocator) void {
                    const f: *F = @ptrCast(@alignCast(raw));
                    common.drop(allocator, f);
                    allocator.destroy(f);
                }
            };
            const f = try a.create(F);
            f.* = future;
            return .{ .ptr = f, .poll_fn = ops.pollOne, .drop_fn = ops.destroy };
        }
    };
    tasks: std.ArrayList(Future) = .empty,
    failure: ?anyerror = null,

    fn add(self: *Pending, cx: *App, future: anytype) !void {
        var owned = future;
        errdefer common.drop(cx.allocator, &owned);
        if (comptime @import("builtin").target.cpu.arch.isWasm()) {
            var task = try cx.runtime.?.foreground.spawn(owned);
            task.detach();
            return;
        }
        try self.tasks.ensureUnusedCapacity(cx.allocator, 1);
        self.tasks.appendAssumeCapacity(try Future.init(cx.allocator, owned));
    }
    pub fn poll(self: *Pending, w: s.Waker) s.Poll(void) {
        var left = false;
        for (self.tasks.items) |*task| {
            if (task.done) continue;
            switch (task.poll_fn(task.ptr, w)) {
                .pending => {
                    left = true;
                    continue;
                },
                .failed => |err| if (self.failure == null) {
                    self.failure = err;
                },
                .ready, .cancelled => {},
            }
            task.done = true;
        }
        if (left) return .pending;
        if (self.failure) |err| return .{ .failed = err };
        return .{ .ready = {} };
    }
    fn finish(self: *Pending, rt: *gp.Runtime) void {
        if (self.tasks.items.len == 0) return;
        defer self.deinit(rt.appContext().allocator);
        if (comptime !@import("builtin").target.cpu.arch.isWasm()) {
            const result = rt.foreground.blockWithTimeout(SHUTDOWN_TIMEOUT, self) catch |err| return rt.appContext().recordEffectError(err);
            if (result == null) {
                rt.appContext().recordEffectError(error.ShutdownTimeout);
            }
        }
    }
    fn deinit(self: *Pending, a: Allocator) void {
        for (self.tasks.items) |*task| task.drop_fn(task.ptr, a);
        self.tasks.deinit(a);
        self.* = .{};
    }
};

const Restart = struct {
    path: ?[]const u8 = null,
    arguments: []const []const u8 = &.{},
    fn freeArguments(self: Restart, a: Allocator) void {
        for (self.arguments) |item| a.free(item);
        a.free(self.arguments);
    }
    fn deinit(self: Restart, a: Allocator) void {
        self.freeArguments(a);
        if (self.path) |item| a.free(item);
    }
};

/// The platform owns a reference per active registration. Revoking an
/// earlier application must never replace a more recent callback.
const Routes = struct {
    a: Allocator,
    weak: app.AsyncApp,
    live: std.EnumSet(Kind) = .empty,
    refs: usize = 1,

    fn drop(self: *Routes) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.weak.deinit();
            self.a.destroy(self);
        }
    }
    fn from(raw: ?*anyopaque) *Routes {
        return @ptrCast(@alignCast(raw.?));
    }
    fn route(self: *Routes, platform: p.Platform, comptime kind: Kind, enable: bool) void {
        if (self.live.contains(kind) == enable) return;
        const method = switch (kind) {
            .keyboard => p.Platform.onKeyboardLayoutChange,
            .text_scale => p.Platform.onTextScaleFactorChange,
            .thermal => p.Platform.onThermalStateChange,
            .sleep => p.Platform.onSystemSleep,
            .wake => p.Platform.onSystemWake,
            .power => p.Platform.onPowerModeChange,
            .memory => p.Platform.onMemoryWarning,
            .lifecycle => p.Platform.onAppLifecycle,
            .urls => p.Platform.onOpenUrls,
            .reopen => p.Platform.onReopen,
            .notification => p.Platform.onSystemNotificationResponse,
            .displays_changed => p.Platform.onDisplaysChanged,
            .quit => p.Platform.onQuit,
            else => @compileError("not a native event"),
        };
        const Callback = @typeInfo(@TypeOf(method)).@"fn".param_types[1].?;
        const Native = struct {
            fn release(raw: ?*anyopaque) void {
                const routes = from(raw);
                routes.live.remove(kind);
                routes.drop();
            }
            fn deliver(raw: ?*anyopaque, args: Callback.Args) Callback.Result {
                const routes = from(raw);
                if (kind == .quit) {
                    const cell = routes.weak.cell orelse return true;
                    if (cell.strong == 0) return true;
                    const rt = cell.app.runtime orelse return true;
                    var owner = rt.owner.clone();
                    defer owner.deinit();
                    return rt.events.shutdown(rt);
                }
                const value: Signal = if (Callback == p.VoidCallback)
                    @unionInit(Signal, @tagName(kind), {})
                else
                    @unionInit(Signal, @tagName(kind), args[0]);
                const request = Dispatch{ .event = value };
                routes.weak.tryUpdate(&request) catch |err| {
                    // A platform may synchronously announce a power change
                    // during a read or update. Coalesce until the borrow ends.
                    if (kind == .power and err == error.Borrowed) {
                        if (routes.weak.cell) |cell| cell.pending_power = true;
                    }
                };
            }
            fn inactive(_: ?*anyopaque, _: Callback.Args) Callback.Result {
                if (kind == .quit) return true;
            }
        };
        if (enable) {
            self.live.insert(kind);
            self.refs += 1;
            method(platform, .{ .context = self, .call = Native.deliver, .release = Native.release });
        } else method(platform, .{ .call = Native.inactive });
    }
    const eager = [_]Kind{ .keyboard, .text_scale, .thermal, .sleep, .wake, .power, .memory, .lifecycle, .displays_changed, .quit };
    const lazy = [_]Kind{ .urls, .reopen, .notification };
};

const Dispatch = struct {
    event: Signal,
    pub fn call(self: *const Dispatch, cx: *App) void {
        const rt = cx.runtime orelse return;
        if (rt.shutting_down) return;
        const profiler = @import("../profiler.zig");
        if (profiler.enabled) switch (self.event) {
            .sleep => profiler.journal.recordPowerTransition(.suspended),
            .wake => {
                profiler.journal.recordPowerTransition(.awake);
                cx.deferCallback(@import("../window/profiler.zig").resync) catch |err| cx.recordEffectError(err);
            },
            else => {},
        };
        switch (self.event) {
            .power => {
                rt.power_mode = rt.platform.powerMode();
                rt.events.emit(cx, self.event);
            },
            .displays_changed => rt.events.changed(cx) catch |err| cx.recordEffectError(err),
            else => rt.events.emit(cx, self.event),
        }
    }
};

pub const Events = struct {
    listeners: Listeners,
    displays: []t.DisplayInfo,
    routes: *Routes,
    pending: Pending = .{},
    next: Restart = .{},
    restarting: bool = false,
    urls: Replacement = .{},
    notification: Replacement = .{},
    reopen: Replacement = .{},

    fn replacement(self: *Events, kind: Kind) ?*Replacement {
        return switch (kind) {
            .urls => &self.urls,
            .notification => &self.notification,
            .reopen => &self.reopen,
            else => null,
        };
    }

    pub fn init(a: Allocator, owner: app.ApplicationHandle, platform: p.Platform) !Events {
        var listeners = try Listeners.init(a);
        errdefer listeners.deinit();
        const displays = try snapshot(a, platform);
        errdefer a.free(displays);
        const routes = try a.create(Routes);
        routes.* = .{ .a = a, .weak = owner.toAsync() };
        return .{ .listeners = listeners, .displays = displays, .routes = routes };
    }

    pub fn observesPower(self: *const Events) bool {
        return self.routes.live.contains(.power);
    }

    pub fn resumePower(self: *Events, rt: *gp.Runtime) void {
        if (!self.observesPower() or rt.shutting_down) return;
        const request = Dispatch{ .event = .power };
        rt.owner.tryUpdate(&request) catch {};
    }

    pub fn install(self: *Events, platform: p.Platform) void {
        inline for (Routes.eager) |kind| self.routes.route(platform, kind, true);
    }

    pub fn deinit(self: *Events, a: Allocator, platform: p.Platform) void {
        inline for (Routes.eager ++ Routes.lazy) |kind| self.routes.route(platform, kind, false);
        // User capture destructors can still inspect platform state such
        // as App.powerMode() while this Runtime is attached to the app.
        defer self.routes.drop();
        self.listeners.deinit();
        self.pending.deinit(a);
        self.next.deinit(a);
        a.free(self.displays);
    }

    pub fn emit(self: *Events, cx: *App, event: Signal) void {
        self.listeners.retain(std.meta.activeTag(event), Delivery{ .cx = cx, .event = event }, Delivery.visit) catch |err| cx.recordEffectError(err);
    }
    fn snapshot(a: Allocator, platform: p.Platform) ![]t.DisplayInfo {
        const displays = platform.displays();
        const result = try a.alloc(t.DisplayInfo, displays.len);
        for (displays, result) |display, *item| item.* = display.snapshot();
        return result;
    }
    pub fn changed(self: *Events, cx: *App) !void {
        const a = cx.allocator;
        const old = self.displays;
        const current = try snapshot(a, cx.platform());
        errdefer a.free(current);
        const changes = try a.alloc(t.DisplayEvent, old.len + current.len);
        defer a.free(changes);
        var count: usize = 0;
        const before = t.DisplaySet{ .displays = old };
        const after = t.DisplaySet{ .displays = current };
        for (old) |info| {
            if (after.findDisplay(info.id) != null) continue;
            changes[count] = .{ .removed = info.id };
            count += 1;
        }
        for (current) |info| {
            if (before.findDisplay(info.id)) |prev| {
                const delta = info.changesSince(prev);
                if (delta.isEmpty()) continue;
                changes[count] = .{ .changed = .{ .id = info.id, .changes = delta } };
            } else changes[count] = .{ .added = info.id };
            count += 1;
        }
        // Observers can close windows or insert new ones. Snapshot the IDs
        // before publishing any change and resolve each at delivery time.
        const handles = if (count != 0) try cx.windows(a) else &.{};
        defer a.free(handles);
        self.displays = current;
        a.free(old);
        for (changes[0..count]) |event| {
            if (event != .changed) continue;
            for (handles) |handle| {
                const host = handle.resolve(cx) catch continue;
                const display = host.native.display() orelse continue;
                if (display.id() == event.changed.id) host.displayChanged();
            }
        }
        for (changes[0..count]) |event| self.emit(cx, .{ .display = event });
    }
    /// Ask the monitor first, so its final snapshot overlaps quit handlers.
    /// The monitor has an Io.Event, not a scheduler waker. Check completion
    /// with a short timer under the same deadline as the other futures.
    fn flushMonitor(cx: *App) !void {
        if (comptime !@import("../profiler.zig").enabled or @import("builtin").target.cpu.arch.isWasm()) return;
        const completion = (try cx.hang_monitor.requestFlush()) orelse return;
        cx.hang_flush_requested = true;
        const Wait = struct {
            pub const Output = void;
            rt: *gp.Runtime,
            receipt: @TypeOf(completion),
            timer: ?s.Timer = null,

            pub fn poll(self: *@This(), waker: s.Waker) s.Poll(void) {
                while (!self.receipt.isDone()) {
                    if (self.timer == null) {
                        self.timer = self.rt.foreground.inner.timer(.fromMilliseconds(1)) catch |err| return .{ .failed = err };
                    }
                    switch (self.timer.?.poll(waker)) {
                        .ready => {
                            self.timer.?.deinit();
                            self.timer = null;
                        },
                        .pending => return .pending,
                        .cancelled => return .cancelled,
                        .failed => |err| return .{ .failed = err },
                    }
                }
                self.receipt.wait() catch |err| return .{ .failed = err };
                return .{ .ready = {} };
            }
            pub fn deinit(self: *@This()) void {
                if (self.timer) |*timer| timer.deinit();
                self.receipt.deinit();
            }
        };
        const rt = cx.runtime.?;
        try rt.events.pending.add(cx, Wait{ .rt = rt, .receipt = completion });
    }

    fn begin(cx: *App) void {
        const rt = cx.runtime.?;
        rt.shutting_down = true;
        flushMonitor(cx) catch |err| cx.recordEffectError(err);
        rt.events.emit(cx, .quit);
        while (rt.windows.count() != 0) {
            const host = rt.windows.values()[rt.windows.count() - 1];
            std.debug.assert(!host.busy);
            host.close();
        }
        cx.drag.deinit();
    }

    pub fn shutdown(self: *Events, rt: *gp.Runtime) bool {
        if (rt.shutting_down) return true;
        const cx = rt.appContext();
        if (cx.depth != 0) return false;
        for (rt.windows.values()) |host| if (host.busy) return false;
        rt.owner.tryUpdate(begin) catch |err| switch (err) {
            error.Borrowed => return false,
            error.Released => return true,
            error.Quitting => cx.update(begin),
        };
        // GPUI clears its quitting guard when app_will_quit futures finish.
        // A test harness can inspect final state until application teardown.
        const cell = rt.owner.cell.?;
        const previous = cell.quitting;
        rt.owner.beginShutdown() catch |err| if (err != error.Quitting) unreachable;
        defer cell.quitting = previous;
        self.pending.finish(rt);
        return true;
    }
};

pub fn listen(cx: *App, comptime kind: Kind, callback: anytype) !sub.Subscription {
    const rt = cx.runtime orelse return error.NoApplication;
    if (rt.shutting_down) return error.Quitting;
    var l = try Listener.init(cx.allocator, kind, callback);
    const replacement = rt.events.replacement(kind);
    if (replacement) |slot| l.revision = slot.revision +% 1;
    errdefer l.destroy(cx.allocator, l.ptr, false);
    const result = try rt.events.listeners.insert(kind, l);
    if (replacement) |slot| {
        slot.revision = l.revision;
        // Publish before dropping the replaced capture. Its destructor may
        // install another handler or cancel a subscription.
        rt.events.listeners.retain(kind, slot, Replacement.current) catch unreachable;
    }
    inline for (Routes.lazy) |lazy| if (kind == lazy) rt.events.routes.route(rt.platform, lazy, true);
    return result;
}

/// Entity-scoped shutdown observers join the very same bounded wait as
/// app-scoped ones. The future transfers here even on registration failure.
pub fn addShutdownFuture(cx: *App, future: anytype) !void {
    try cx.runtime.?.events.pending.add(cx, future);
}

pub fn setRestartPath(cx: *App, path: ?[]const u8) !void {
    const rt = cx.runtime orelse return error.NoApplication;
    const next = if (path) |item| try cx.allocator.dupe(u8, item) else null;
    if (rt.events.next.path) |old| cx.allocator.free(old);
    rt.events.next.path = next;
}

pub fn setRestartArguments(cx: *App, args: []const []const u8) !void {
    const rt = cx.runtime orelse return error.NoApplication;
    const a = cx.allocator;
    const next = try a.alloc([]const u8, args.len);
    var n: usize = 0;
    errdefer {
        for (next[0..n]) |item| a.free(item);
        a.free(next);
    }
    for (args, next) |arg, *out| {
        out.* = try a.dupe(u8, arg);
        n += 1;
    }
    rt.events.next.freeArguments(a);
    rt.events.next.arguments = next;
}

pub fn restart(cx: *App) void {
    const rt = cx.runtime orelse return;
    if (rt.shutting_down or rt.events.restarting) return;
    rt.events.restarting = true;
    defer rt.events.restarting = false;
    cx.startUpdate();
    defer cx.finishUpdate();
    rt.events.emit(cx, .restart);
    const next = rt.events.next;
    rt.events.next = .{};
    defer next.deinit(cx.allocator);
    rt.platform.restart(next.path, next.arguments);
}
