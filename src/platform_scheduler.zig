//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/src/platform_scheduler.rs and the dispatch primitives in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Dispatcher and scheduler views are borrowed. Clone to keep a view and
//! deinit the clone. Queue callbacks consume their runnable, including on
//! rejection. Never poll or destroy a thread-bound runnable on a producer.

const std = @import("std");
const builtin = @import("builtin");
const s = @import("scheduler.zig");
const core = @import("scheduler/core.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const Duration = Io.Duration;
const Priority = s.Priority;

pub const RunnableVariant = s.Runnable;
const services = @import("platform_types/services.zig");
pub const TasksIncluded = services.TasksIncluded;
pub const TimerResolutionGuard = services.TimerResolutionGuard;

/// Optional profiler integration. A begin/end pair brackets a single poll.
/// Hooks may be called concurrently. Metadata is borrowed for the call.
pub const Profiler = struct {
    pub const Kind = enum { cooperative, blocking };
    context: *anyopaque,
    queued: ?*const fn (*anyopaque) void = null,
    begin: *const fn (*anyopaque, Kind, *const s.RunnableMeta) void,
    end: *const fn (*anyopaque, Kind) void,

    pub fn run(self: Profiler, kind: Kind, r: RunnableVariant) void {
        self.begin(self.context, kind, r.metadata());
        defer self.end(self.context, kind);
        r.run();
    }
};

pub fn runBlocking(r: RunnableVariant, profiler: ?Profiler) void {
    if (profiler) |p| p.run(.blocking, r) else r.run();
}

/// Native dispatch primitives. Keep the thread-safe allocator, Io, profiler
/// and context alive through all callbacks. The native default blocking path
/// uses the Io pool separately from cooperative workers. Its owner must await
/// blocking_group after stopping submissions and before releasing storage.
pub const PlatformDispatcher = struct {
    allocator: Allocator,
    io: Io,
    context: *anyopaque,
    vtable: *const VTable,
    lifetime: s.Lifetime = .{},
    blocking_group: *Io.Group,
    profiler: ?Profiler = null,

    pub const VTable = struct {
        is_main_thread: *const fn (*anyopaque) bool,
        dispatch: *const fn (*anyopaque, RunnableVariant, Priority) void,
        dispatch_on_main_thread: *const fn (*anyopaque, RunnableVariant, Priority) void,
        /// Transfer the runnable only on success. Dropping it resolves a timer.
        dispatch_after: *const fn (*anyopaque, Duration, RunnableVariant) anyerror!void,
        /// Transfer the body only on success. Copy name if startup is deferred.
        spawn_dedicated_thread: *const fn (*anyopaque, []const u8, s.ThreadPriority, s.ThreadBody) anyerror!void,
        dispatch_blocking: ?*const fn (*anyopaque, RunnableVariant) void = null,
        dispatch_on_main_thread_when_idle: ?*const fn (*anyopaque, RunnableVariant, ?Duration) void = null,
        idle_time_remaining: ?*const fn (*anyopaque) ?Duration = null,
        now: ?*const fn (*anyopaque) s.Instant = null,
        increase_timer_resolution: ?*const fn (*anyopaque) TimerResolutionGuard = null,
    };

    pub fn clone(self: PlatformDispatcher) PlatformDispatcher {
        self.lifetime.retain(self.context);
        return self;
    }
    pub fn deinit(self: PlatformDispatcher) void {
        self.lifetime.release(self.context);
    }
    pub fn isMainThread(self: PlatformDispatcher) bool {
        return self.vtable.is_main_thread(self.context);
    }
    pub fn dispatch(self: PlatformDispatcher, r: RunnableVariant, priority: Priority) void {
        self.vtable.dispatch(self.context, r, priority);
    }
    pub fn dispatchBlocking(self: PlatformDispatcher, r: RunnableVariant) void {
        if (self.vtable.dispatch_blocking) |send| return send(self.context, r);
        if (builtin.cpu.arch.isWasm()) return self.dispatch(r, .medium);
        self.blocking_group.concurrent(self.io, runBlocking, .{ r, self.profiler }) catch |err| r.fail(err);
    }
    pub fn dispatchOnMainThread(self: PlatformDispatcher, r: RunnableVariant, priority: Priority) void {
        self.vtable.dispatch_on_main_thread(self.context, r, priority);
    }
    pub fn dispatchAfter(self: PlatformDispatcher, duration: Duration, r: RunnableVariant) !void {
        try self.vtable.dispatch_after(self.context, duration, r);
    }
    pub fn dispatchOnMainThreadWhenIdle(self: PlatformDispatcher, r: RunnableVariant, timeout: ?Duration) void {
        if (self.vtable.dispatch_on_main_thread_when_idle) |idle| return idle(self.context, r, timeout);
        self.dispatchOnMainThread(r, .low);
    }
    pub fn idleTimeRemaining(self: PlatformDispatcher) ?Duration {
        return (self.vtable.idle_time_remaining orelse return null)(self.context);
    }
    pub fn spawnDedicatedThread(self: PlatformDispatcher, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) !void {
        try self.vtable.spawn_dedicated_thread(self.context, name, priority, body);
    }
    pub fn now(self: PlatformDispatcher) s.Instant {
        return if (self.vtable.now) |read| read(self.context) else .now(self.io, .awake);
    }
    pub fn increaseTimerResolution(self: PlatformDispatcher) TimerResolutionGuard {
        return (self.vtable.increase_timer_resolution orelse return .{})(self.context);
    }
};

/// One shared session-ID space and clock per platform scheduler. Executors,
/// scheduled futures, and cloned clocks each retain their own reference.
pub const PlatformScheduler = struct {
    dispatcher: PlatformDispatcher,
    next_session: Atomic(u16) = .init(0),
    refs: Atomic(usize) = .init(1),

    pub fn init(dispatcher: PlatformDispatcher) !*PlatformScheduler {
        const self = try dispatcher.allocator.create(PlatformScheduler);
        self.* = .{ .dispatcher = dispatcher.clone() };
        return self;
    }
    pub fn clone(self: *PlatformScheduler) *PlatformScheduler {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn deinit(self: *PlatformScheduler) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const d = self.dispatcher;
        d.allocator.destroy(self);
        d.deinit();
    }
    pub fn nextSessionId(self: *PlatformScheduler) s.SessionId {
        return .init(self.next_session.fetchAdd(1, .seq_cst));
    }
    /// A local future must be spawned on the thread that will poll it. A
    /// background-only platform may also create a session to get its handles.
    pub fn foreground(self: *PlatformScheduler) s.LocalExecutor {
        return .forSession(self.scheduler(), self.nextSessionId());
    }
    pub fn background(self: *PlatformScheduler) s.BackgroundExecutor {
        return .init(self.scheduler());
    }
    /// Borrowed. The clock returned by this view borrows the same context.
    pub fn scheduler(self: *PlatformScheduler) s.Scheduler {
        return .{
            .allocator = self.dispatcher.allocator,
            .io = self.dispatcher.io,
            .context = self,
            .lifetime = .{ .retain = retain, .release = release },
            .vtable = &.{
                .is_main_thread = mainThread,
                .num_cpus = numCpus,
                .enqueue = enqueue,
                .timer = timer,
                .read_clock = readClock,
                .start_dedicated = startDedicated,
                .block = block,
                .idle_time_remaining = idleTimeRemaining,
            },
        };
    }

    fn from(ctx: *anyopaque) *PlatformScheduler {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        _ = from(ctx).clone();
    }
    fn release(ctx: *anyopaque) void {
        from(ctx).deinit();
    }
    fn mainThread(ctx: *anyopaque) bool {
        return from(ctx).dispatcher.isMainThread();
    }
    fn numCpus(_: *anyopaque) usize {
        return @max(1, std.Thread.getCpuCount() catch 1);
    }
    fn readClock(ctx: *anyopaque, mode: Io.Clock) s.Instant {
        const d = from(ctx).dispatcher;
        return if (mode == .awake) d.now() else .now(d.io, mode);
    }
    fn idleTimeRemaining(ctx: *anyopaque) ?Duration {
        return from(ctx).dispatcher.idleTimeRemaining();
    }
    fn enqueue(ctx: *anyopaque, r: RunnableVariant, info: s.ScheduleInfo) void {
        const d = from(ctx).dispatcher;
        if (info.session_id != null) {
            if (d.profiler) |p| if (p.queued) |queued| queued(p.context);
            switch (info.policy) {
                .normal => d.dispatchOnMainThread(r, .medium),
                .when_idle => |timeout| d.dispatchOnMainThreadWhenIdle(r, timeout),
            }
        } else if (info.blocking) {
            d.dispatchBlocking(r);
        } else d.dispatch(r, info.priority);
    }

    // Completion and cancellation both close the one-shot. No separate
    // background poll is required, even when the receiver was dropped first.
    const Fire = struct {
        sender: s.Timer.Sender,
        pub const Output = void;
        pub fn poll(_: *Fire, _: s.Waker) s.Poll(void) {
            return .{ .ready = {} };
        }
        pub fn deinit(self: *Fire) void {
            self.sender.deinit();
        }
    };
    fn timer(ctx: *anyopaque, duration: Duration) anyerror!s.Timer {
        const self = from(ctx);
        const d = self.dispatcher;
        var pair = try s.Timer.init(d.allocator, d.io);
        errdefer pair.timer.deinit();
        const builder = s.RunnableBuilder.init(d.allocator, d.io);
        var job = builder.spawn(Fire{ .sender = pair.sender }, self.scheduler().schedule(.{})) catch |err| {
            pair.sender.deinit();
            return err;
        };
        job.task.detach();
        errdefer job.runnable.deinit();
        try d.dispatchAfter(duration, job.runnable);
        return pair.timer;
    }
    fn startDedicated(ctx: *anyopaque, options: s.DedicatedOptions) anyerror!s.DedicatedExecutor {
        const self = from(ctx);
        const d = self.dispatcher;
        return s.DedicatedExecutor.startThread(d.allocator, d.io, self.nextSessionId(), options, .{ .context = ctx, .launch = launch });
    }
    fn launch(ctx: *anyopaque, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) !void {
        try from(ctx).dispatcher.spawnDedicatedThread(name, priority, body);
    }

    fn block(ctx: *anyopaque, _: ?s.SessionId, future: s.BlockingFuture, timeout: ?Duration) anyerror!bool {
        const d = from(ctx).dispatcher;
        // Untimed waits need no platform policy. Neither path pumps local work.
        const duration = timeout orelse return s.nativeBlock(d.allocator, d.io, future, null);
        const deadline = core.deadline(.now(d.io, .awake), duration);
        const parker = try d.allocator.create(Parker);
        parker.* = .{ .io = d.io, .allocator = d.allocator };
        const w: s.Waker = .{ .context = parker, .vtable = &.{ .clone = Parker.clone, .wake = Parker.wake, .drop = Parker.drop } };
        defer w.deinit();
        while (true) {
            parker.event.reset();
            if (try future.poll(w)) return true;
            var resolution = d.increaseTimerResolution();
            defer resolution.deinit();
            // Bound even a future that continuously wakes itself. Always
            // give the initial poll a chance to observe a ready result.
            if (s.Instant.now(d.io, .awake).nanoseconds >= deadline.nanoseconds) return false;
            parker.event.waitTimeout(d.io, .{ .deadline = deadline.withClock(.awake) }) catch |err| switch (err) {
                error.Timeout => if (s.Instant.now(d.io, .awake).nanoseconds >= deadline.nanoseconds) return false,
                error.Canceled => return err,
            };
        }
    }

    /// The future can keep a waker beyond timeout, including on a foreign thread.
    const Parker = struct {
        allocator: Allocator,
        io: Io,
        refs: Atomic(usize) = .init(1),
        event: Io.Event = .unset,
        fn get(w: s.Waker) *Parker {
            return @ptrCast(@alignCast(w.context));
        }
        fn clone(w: s.Waker) s.Waker {
            _ = get(w).refs.fetchAdd(1, .monotonic);
            return w;
        }
        fn wake(w: s.Waker) void {
            const p = get(w);
            p.event.set(p.io);
        }
        fn drop(w: s.Waker) void {
            const p = get(w);
            if (p.refs.fetchSub(1, .acq_rel) == 1) p.allocator.destroy(p);
        }
    };
};

const t = std.testing;

/// A manually stepped platform. Keeps at most one runnable of each kind so
/// misrouted submissions and unexpected polls cannot pass unnoticed.
const Probe = struct {
    group: Io.Group = .init,
    main: ?s.Runnable = null,
    main_priority: Priority = .high,
    background: ?s.Runnable = null,
    priority: Priority = .medium,
    delayed: ?s.Runnable = null,
    timeout: ?Duration = null,
    reject_timer: bool = false,
    reject_worker: bool = false,
    worker: ?s.ThreadBody = null,
    thread_priority: s.ThreadPriority = .normal,
    guards: usize = 0,
    restored: usize = 0,
    queued: usize = 0,

    fn cast(ctx: *anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx));
    }
    fn isMain(_: *anyopaque) bool {
        return true;
    }
    fn dispatch(ctx: *anyopaque, r: s.Runnable, priority: Priority) void {
        const p = cast(ctx);
        std.debug.assert(p.background == null);
        p.background = r;
        p.priority = priority;
    }
    fn local(ctx: *anyopaque, r: s.Runnable, priority: Priority) void {
        const p = cast(ctx);
        std.debug.assert(p.main == null);
        p.main = r;
        p.main_priority = priority;
    }
    fn idle(ctx: *anyopaque, r: s.Runnable, timeout: ?Duration) void {
        local(ctx, r, .low);
        cast(ctx).timeout = timeout;
    }
    fn budget(_: *anyopaque) ?Duration {
        return .fromMilliseconds(5);
    }
    fn after(ctx: *anyopaque, duration: Duration, r: s.Runnable) !void {
        const p = cast(ctx);
        if (p.reject_timer) return error.TimerUnavailable;
        std.debug.assert(p.delayed == null);
        p.delayed = r;
        p.timeout = duration;
    }
    fn launch(ctx: *anyopaque, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) !void {
        const p = cast(ctx);
        if (p.reject_worker) return error.LaunchFailed;
        try t.expectEqualStrings("deferred", name);
        std.debug.assert(p.worker == null);
        p.worker = body;
        p.thread_priority = priority;
    }
    fn now(_: *anyopaque) s.Instant {
        return .fromNanoseconds(1234);
    }
    fn resolution(ctx: *anyopaque) TimerResolutionGuard {
        cast(ctx).guards += 1;
        return .{ .context = ctx, .release = restore };
    }
    fn restore(ctx: *anyopaque) void {
        cast(ctx).restored += 1;
    }
    fn queuedPoll(ctx: *anyopaque) void {
        cast(ctx).queued += 1;
    }
    fn begin(_: *anyopaque, _: Profiler.Kind, _: *const s.RunnableMeta) void {}
    fn end(_: *anyopaque, _: Profiler.Kind) void {}
    fn view(self: *Probe, comptime metered: bool) PlatformDispatcher {
        return .{
            .allocator = t.allocator,
            .io = t.io,
            .context = self,
            .blocking_group = &self.group,
            .profiler = .{ .context = self, .queued = queuedPoll, .begin = begin, .end = end },
            .vtable = &.{
                .is_main_thread = isMain,
                .dispatch = dispatch,
                .dispatch_on_main_thread = local,
                .dispatch_after = after,
                .spawn_dedicated_thread = launch,
                .now = now,
                .increase_timer_resolution = resolution,
                .dispatch_on_main_thread_when_idle = if (metered) idle else null,
                .idle_time_remaining = if (metered) budget else null,
            },
        };
    }
    fn take(slot: *?s.Runnable) s.Runnable {
        const r = slot.*.?;
        slot.* = null;
        return r;
    }
    fn deinit(self: *Probe) void {
        self.group.await(t.io) catch {};
        if (self.worker) |body| body.deinit();
        if (self.delayed) |r| r.deinit();
        if (self.main) |r| r.deinit();
        if (self.background) |r| r.deinit();
    }
};

test "idle timeout and metering follow every wake, normal work and fallback priorities stay distinct" {
    inline for (.{ true, false }) |metered| {
        var p: Probe = .{};
        defer p.deinit();
        const ps = try PlatformScheduler.init(p.view(metered));
        defer ps.deinit();
        const fg = ps.foreground();
        defer fg.deinit();
        const bg = ps.background();
        defer bg.deinit();
        try t.expectEqual(fg.scheduler().context, bg.scheduler().context);
        try t.expectEqual(s.SessionId.init(0), fg.sessionId());
        try t.expectEqual(s.SessionId.init(1), ps.nextSessionId());
        const timeout = Duration.fromMilliseconds(100);
        var task = try fg.spawnWhenIdle(timeout, s.Yield{});
        defer task.deinit();
        for (0..2) |i| {
            try t.expectEqual(i + 1, p.queued);
            try t.expectEqual(if (metered) timeout else null, p.timeout);
            try t.expectEqual(if (metered) Duration.fromMilliseconds(5) else null, fg.scheduler().idleTimeRemaining());
            try t.expectEqual(Priority.low, p.main_priority);
            p.timeout = null;
            Probe.take(&p.main).run();
        }
        try fg.blockOn(&task);
        var ordinary = try fg.spawn(s.Yield{ .remaining = 0 });
        defer ordinary.deinit();
        try t.expectEqual(Priority.medium, p.main_priority);
        Probe.take(&p.main).run();
        try fg.blockOn(&ordinary);
        for ([_]Priority{ .high, .medium, .low }) |priority| {
            var job = try bg.spawnWithPriority(priority, s.Yield{ .remaining = 0 });
            defer job.deinit();
            try t.expectEqual(priority, p.priority);
            Probe.take(&p.background).run();
            try fg.blockOn(&job);
        }
    }
}

test "timer scheduling, cancellation, rejected registration, clock and reference lifetimes" {
    var p: Probe = .{};
    defer p.deinit();
    const ps = try PlatformScheduler.init(p.view(true));
    const bg = ps.background();
    const clock = ps.scheduler().clock().clone();
    defer clock.deinit();
    ps.deinit();
    defer bg.deinit();
    try t.expectEqual(1234, clock.now().nanoseconds);
    try t.expect(clock.utcNow().nanoseconds > 1234);
    try t.expect(!bg.isTest() and bg.scheduler().numCpus() > 0);
    var zero = try bg.timer(.zero);
    defer zero.deinit();
    try t.expect(zero.poll(.noop) == .ready and p.delayed == null);
    for ([_]bool{ true, false }) |cancel| {
        var timer = try bg.timer(.fromSeconds(5));
        defer timer.deinit();
        try t.expect(p.background == null and timer.poll(.noop) == .pending);
        try t.expectEqual(Duration.fromSeconds(5), p.timeout.?);
        const r = Probe.take(&p.delayed);
        if (cancel) r.deinit() else r.run();
        try t.expect(timer.poll(.noop) == .ready);
    }
    var abandoned = try bg.timer(.fromSeconds(5));
    abandoned.deinit();
    Probe.take(&p.delayed).run();
    p.reject_timer = true;
    try t.expectError(error.TimerUnavailable, bg.timer(.fromSeconds(1)));
}

test "timed block guards each park, polls first, leaves a late wake valid, and never pumps main" {
    const Late = struct {
        waker: ?s.Waker = null,
        pub const Output = u8;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(u8) {
            if (self.waker != null) return .{ .ready = 17 };
            self.waker = w.clone();
            return .pending;
        }
    };
    var p: Probe = .{};
    defer p.deinit();
    const ps = try PlatformScheduler.init(p.view(true));
    defer ps.deinit();
    const fg = ps.foreground();
    defer fg.deinit();
    var local = try fg.spawn(s.Yield{ .remaining = 0 });
    defer local.deinit();
    var ready = s.Task(u8).ready(7);
    try t.expectEqual(7, (try fg.blockWithTimeout(.zero, &ready)).?);
    try t.expectEqual(0, p.guards);
    var late: Late = .{};
    try t.expectEqual(null, try fg.blockWithTimeout(.fromMilliseconds(1), &late));
    try t.expectEqual(1, p.guards);
    late.waker.?.wake();
    try t.expectEqual(17, try fg.blockOn(&late));
    var yielding: s.Yield = .{ .remaining = 4 };
    try t.expect((try fg.blockWithTimeout(.fromSeconds(1), &yielding)) != null);
    try t.expectEqual(5, p.guards);
    try t.expectEqual(p.guards, p.restored);
    try t.expect(!local.isReady());
    Probe.take(&p.main).run();
    try fg.blockOn(&local);
}

test "default blocking work uses a separate native worker" {
    const Work = struct {
        pub const Output = std.Thread.Id;
        pub fn run(_: *@This()) Output {
            return std.Thread.getCurrentId();
        }
    };
    var p: Probe = .{};
    defer p.deinit();
    const ps = try PlatformScheduler.init(p.view(false));
    defer ps.deinit();
    const bg = ps.background();
    defer bg.deinit();
    var work = try bg.spawnBlocking(Work{});
    defer work.deinit();
    try t.expect(try ps.scheduler().blockOn(&work) != std.Thread.getCurrentId());
    try t.expect(p.background == null);
}

test "delayed, discarded and rejected dedicated starts preserve policy and skip cancelled factories" {
    const Factory = struct {
        called: *bool,
        pub const Future = s.Yield;
        pub fn start(self: *@This(), _: s.LocalExecutor) Future {
            self.called.* = true;
            return .{};
        }
    };
    var p: Probe = .{};
    defer p.deinit();
    const ps = try PlatformScheduler.init(p.view(false));
    defer ps.deinit();
    const bg = ps.background();
    defer bg.deinit();
    var called = false;
    const builder = bg.dedicated().name("deferred").priority(Priority.high);
    var task = try builder.spawn(Factory{ .called = &called });
    defer task.deinit();
    try t.expectEqual(s.ThreadPriority.user_interactive, p.thread_priority);
    try t.expect(!task.isReady());
    p.worker.?.deinit();
    p.worker = null;
    try t.expect(task.poll(.noop) == .cancelled);
    var cancelled = try builder.priority(.high).spawn(Factory{ .called = &called });
    try t.expectEqual(s.ThreadPriority.high, p.thread_priority);
    cancelled.deinit();
    p.worker.?.run();
    p.worker = null;
    try t.expect(!called);
    p.reject_worker = true;
    try t.expectError(error.LaunchFailed, builder.executor());
}

fn allocationCase(allocator: Allocator) !void {
    var p: Probe = .{};
    defer p.deinit();
    var d = p.view(true);
    d.allocator = allocator;
    const ps = try PlatformScheduler.init(d);
    defer ps.deinit();
    var timer = try ps.scheduler().timer(.fromMilliseconds(3));
    defer timer.deinit();
    Probe.take(&p.delayed).run();
    _ = try ps.scheduler().blockWithTimeout(null, .zero, &timer);
    const worker = try ps.scheduler().startDedicatedSession(.{ .name = "deferred" });
    worker.deinit();
}

test "scheduler, timer, timed parker and dedicated startup unwind all allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, allocationCase, .{});
}

test "an expired wait bounds a self-waking future and restores the resolution before a retry" {
    var p: Probe = .{};
    defer p.deinit();
    const ps = try PlatformScheduler.init(p.view(true));
    defer ps.deinit();
    const fg = ps.foreground();
    defer fg.deinit();
    var yielding: s.Yield = .{ .remaining = 1 };
    try t.expectEqual(null, try fg.blockWithTimeout(.zero, &yielding));
    try t.expectEqual(1, p.guards);
    try t.expectEqual(p.guards, p.restored);
    try fg.blockOn(&yielding);
    var guard = p.view(false).increaseTimerResolution();
    guard.deinit();
    guard.deinit();
    try t.expectEqual(2, p.restored);
}
