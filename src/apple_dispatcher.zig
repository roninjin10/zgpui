//! Apple dispatch primitives. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform_apple/src/dispatcher.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Includes the headless run/quit
//! path from crates/gpui_platform_macos/src/platform.rs.
//!
//! Link -lc -lobjc -framework Foundation -framework CoreFoundation.
//! On main, create AppleDispatcher.init(allocator, io), then pass its borrowed
//! dispatcher() to executor.ForegroundExecutor.init. Executors and cloned
//! dispatcher views retain the backend. Deinit each owned handle once.
//! The allocator, Io and any borrowed profiler must be thread-safe and live
//! through all callbacks, including detached tasks and abandoned timers.
//! Standalone dispatchers preserve submitted callbacks until delivery.
//! Apple platform owners use initHosted and shutdown before releasing their
//! dispatcher. They can revoke queued callbacks after the run loop exits.
//! Close dedicated sessions and drive the main queue before waiting for
//! callbacks at teardown. No window system is needed for MainRunLoop.

const std = @import("std");
const s = @import("scheduler.zig");
const platform = @import("platform_scheduler.zig");
const profiler = @import("profiler.zig");
const objc = @import("apple_display/native.zig");
const priority = @import("apple_dispatcher/priority.zig");
const loop = @import("apple_dispatcher/run_loop.zig");
const activity = @import("apple_dispatcher/activity.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Duration = Io.Duration;
const gcd = std.c.dispatch;
const Runnable = platform.RunnableVariant;

pub const PlatformDispatcher = platform.PlatformDispatcher;
pub const AppleActivity = activity.AppleActivity;
pub const ActivityOptions = activity.ActivityOptions;
pub const MainRunLoop = loop.MainRunLoop;
pub const Options = struct {
    /// Replace the GPUI profiler, including foreground queue accounting.
    /// Hooks borrow their context and can run on multiple threads at once.
    profiler: ?platform.Profiler = null,
};

/// Private GCD group per dispatcher. GCD retains it for group_async_f.
/// Delays, dedicated threads and the independent blocking pool also hold
/// explicit references, since their last poll may release the dispatcher.
const Callbacks = opaque {
    extern "c" fn dispatch_group_create() ?*Callbacks;
    extern "c" fn dispatch_group_enter(group: *Callbacks) void;
    extern "c" fn dispatch_group_leave(group: *Callbacks) void;
    extern "c" fn dispatch_group_wait(group: *Callbacks, when: gcd.time_t) isize;
    extern "c" fn dispatch_group_async_f(group: *Callbacks, queue: gcd.queue_t, ctx: ?*anyopaque, callback: gcd.function_t) void;

    fn enter(self: *Callbacks) void {
        gcd.retain(@ptrCast(self));
        dispatch_group_enter(self);
    }

    fn leave(self: *Callbacks) void {
        dispatch_group_leave(self);
        gcd.release(@ptrCast(self));
    }
};

fn globalQueue(p: s.Priority) gcd.queue_t {
    // dispatch/queue.h defines LOW as -2. Zig 0.17.1's queue_priority_t.LOW
    // is -1, for which dispatch_get_global_queue returns a null queue.
    const identifier: isize = switch (p) {
        .high => 2,
        .medium => 0,
        .low => -2,
        .realtime_audio => @panic("Realtime audio requires a dedicated thread"),
    };
    return gcd.get_global_queue(identifier, 0);
}

// Clamp direct dispatcher calls too. Wrapping a large delay can fire it immediately.
fn delayNanoseconds(duration: Duration) i64 {
    return @intCast(std.math.clamp(duration.nanoseconds, 0, 30 * 365 * 24 * 60 * 60 * std.time.ns_per_s));
}

fn location(meta: *const s.RunnableMeta) profiler.SerializedLocation {
    return if (meta.location) |src| .from(src) else .{ .file = "<unknown>", .line = 0, .column = 0 };
}

fn runCooperative(r: Runnable, hooks: ?platform.Profiler) void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    if (hooks) |p| return p.run(.cooperative, r);
    const meta = r.metadata();
    profiler.updateRunningTask(meta.spawned.instant, location(meta)) catch return r.run();
    defer profiler.saveTaskTiming() catch {};
    r.run();
}

// The runnable owns a pinned header until it is consumed. This common path
// can transfer its pointer directly, just like RunnableVariant::into_raw.
fn trampoline(context: ?*anyopaque) callconv(.c) void {
    runCooperative(.{ .header = @ptrCast(@alignCast(context.?)) }, null);
}

/// Extra callback data is needed only for custom profiling or dispatch_after.
const Job = struct {
    allocator: Allocator,
    runnable: Runnable,
    hooks: ?platform.Profiler,
    delayed: ?*Callbacks = null,

    fn run(context: ?*anyopaque) callconv(.c) void {
        const ptr: *Job = @ptrCast(@alignCast(context.?));
        const job = ptr.*;
        job.allocator.destroy(ptr);
        defer if (job.delayed) |group| group.leave();
        runCooperative(job.runnable, job.hooks);
    }

    fn fail(context: ?*anyopaque) callconv(.c) void {
        // Even on allocation failure, local captures must be dropped on
        // their destination thread, never on a producer waking that thread.
        const r: Runnable = .{ .header = @ptrCast(@alignCast(context.?)) };
        const pool = objc.Pool.init();
        defer pool.deinit();
        r.fail(error.OutOfMemory);
    }
};

/// Reference-counted platform backend. Queue priorities are GCD's legacy
/// HIGH, DEFAULT and LOW, preserving their native QoS and inheritance rules.
pub const AppleDispatcher = struct {
    allocator: Allocator,
    io: Io,
    hooks: ?platform.Profiler,
    foreground: ?*profiler.journal.ForegroundRunnableCounter,
    refs: std.atomic.Value(usize) = .init(1),
    callbacks: *Callbacks,
    blocking: Io.Group = .init,
    host: ?Host = null,

    pub fn init(allocator: Allocator, io: Io) !*AppleDispatcher {
        return initWithOptions(allocator, io, .{});
    }

    pub fn initWithOptions(allocator: Allocator, io: Io, options: Options) !*AppleDispatcher {
        const self = try allocator.create(AppleDispatcher);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .hooks = options.profiler,
            .foreground = if (profiler.enabled and options.profiler == null and loop.isMainThread())
                profiler.journal.foregroundRunnableCounter()
            else
                null,
            .callbacks = Callbacks.dispatch_group_create() orelse return error.CreateDispatchGroupFailed,
        };
        return self;
    }

    /// Use only for a platform-owned session. The caller retains its initial
    /// reference until shutdown on the main thread. Borrowed foreground
    /// executors deliberately do not transfer this responsibility.
    pub fn initHosted(allocator: Allocator, io: Io) !*AppleDispatcher {
        if (!loop.isMainThread()) return error.NotMainThread;
        const self = try init(allocator, io);
        errdefer self.deinit();
        const live = try @import("scheduler/core.zig").LiveTasks.init(allocator, io);
        errdefer live.release();
        self.host = .{ .dispatcher = self, .live = live, .workers = Callbacks.dispatch_group_create() orelse return error.CreateDispatchGroupFailed };
        self.host.?.register();
        return self;
    }

    /// End a platform-owned session after closing dedicated sessions and
    /// stopping external producers. Drop local work here, on its origin thread,
    /// without polling futures or processing native events. Already running
    /// workers must finish or honor cooperative cancellation before return.
    pub fn shutdown(self: *AppleDispatcher) void {
        if (!loop.isMainThread()) @panic("Apple dispatcher shutdown must run on main");
        if (self.host) |*host| host.close() else @panic("only the owning platform may shut down a dispatcher");
    }

    /// Borrow the platform interface. Clone the view to keep it independently.
    pub fn dispatcher(self: *AppleDispatcher) PlatformDispatcher {
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .context = self,
            .blocking_group = &self.blocking,
            .profiler = self.hooks,
            .lifetime = .{ .retain = retain, .release = release },
            .vtable = &.{
                .is_main_thread = mainThread,
                .dispatch = sendBackground,
                .dispatch_on_main_thread = sendMain,
                .dispatch_after = sendAfter,
                .dispatch_blocking = sendBlocking,
                .spawn_dedicated_thread = launch,
            },
        };
    }

    pub fn isMainThread(_: *const AppleDispatcher) bool {
        return loop.isMainThread();
    }

    /// Wait for submitted callbacks, including delays and open dedicated
    /// sessions. Does not pump main, count sleeping futures or prevent later
    /// submissions. Stop external producers first. Use only one waiter and
    /// never call from inside a callback. Null waits indefinitely.
    pub fn waitForCallbacks(self: *AppleDispatcher, timeout: ?Duration) bool {
        const when: gcd.time_t = if (timeout) |t|
            if (t.nanoseconds <= 0) .NOW else gcd.time(.NOW, @intCast(@min(t.nanoseconds, std.math.maxInt(i64))))
        else
            .FOREVER;
        return Callbacks.dispatch_group_wait(self.callbacks, when) == 0;
    }

    /// Release this reference. Outstanding schedulers keep their own views.
    pub fn deinit(self: *AppleDispatcher) void {
        release(self);
    }

    fn from(ctx: *anyopaque) *AppleDispatcher {
        return @ptrCast(@alignCast(ctx));
    }

    fn retain(ctx: *anyopaque) void {
        _ = from(ctx).refs.fetchAdd(1, .monotonic);
    }

    fn release(ctx: *anyopaque) void {
        const self = from(ctx);
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    fn destroy(self: *AppleDispatcher) void {
        self.blocking.await(self.io) catch {};
        if (self.host) |*host| {
            std.debug.assert(host.phase == .closed);
            gcd.release(@ptrCast(host.workers));
            host.live.release();
        }
        gcd.release(@ptrCast(self.callbacks));
        self.allocator.destroy(self);
    }

    fn mainThread(_: *anyopaque) bool {
        return loop.isMainThread();
    }

    fn submit(self: *AppleDispatcher, queue: gcd.queue_t, r: Runnable) void {
        const hooks = self.hooks orelse return Callbacks.dispatch_group_async_f(self.callbacks, queue, r.header, trampoline);
        const job = self.allocator.create(Job) catch return Callbacks.dispatch_group_async_f(self.callbacks, queue, r.header, Job.fail);
        job.* = .{ .allocator = self.allocator, .runnable = r, .hooks = hooks };
        Callbacks.dispatch_group_async_f(self.callbacks, queue, job, Job.run);
    }

    fn sendBackground(ctx: *anyopaque, r: Runnable, p: s.Priority) void {
        const self = from(ctx);
        if (self.host) |*host| return host.enqueue(switch (p) {
            .high => .high,
            .medium => .medium,
            .low => .low,
            .realtime_audio => @panic("Realtime audio requires a dedicated thread"),
        }, r);
        self.submit(globalQueue(p), r);
    }

    fn sendMain(ctx: *anyopaque, r: Runnable, _: s.Priority) void {
        const self = from(ctx);
        if (self.host) |*host| return host.enqueue(.main, r);
        if (self.foreground) |counter| counter.queued();
        self.submit(gcd.get_main_queue(), r);
    }

    fn sendAfter(ctx: *anyopaque, duration: Duration, r: Runnable) !void {
        const self = from(ctx);
        const when = gcd.time(.NOW, delayNanoseconds(duration));
        // dispatch_after_f forbids FOREVER. Reject before taking ownership.
        if (when == .FOREVER) return error.DeadlineOverflow;
        if (self.host) |*host| return host.after(when, r);
        const job = try self.allocator.create(Job);
        self.callbacks.enter();
        job.* = .{ .allocator = self.allocator, .runnable = r, .hooks = self.hooks, .delayed = self.callbacks };
        gcd.after_f(when, globalQueue(.high), job, Job.run);
    }

    fn sendBlocking(ctx: *anyopaque, r: Runnable) void {
        const self = from(ctx);
        if (self.host) |*host| {
            if (!host.live.track(r, .backend)) return r.deinit();
            host.launch_gate.lockUncancelable(self.io);
            if (host.stop_launches) {
                host.launch_gate.unlock(self.io);
                return r.deinit();
            }
        }
        const group = self.callbacks;
        group.enter();
        retain(self);
        const submitted = self.blocking.concurrent(self.io, runBlocking, .{ self, r });
        if (self.host) |*host| host.launch_gate.unlock(self.io);
        submitted catch |err| {
            defer group.leave();
            defer release(self);
            r.fail(err);
        };
    }

    fn runBlocking(self: *AppleDispatcher, r: Runnable) void {
        defer self.finishBlocking();
        const pool = objc.Pool.init();
        defer pool.deinit();
        if (self.hooks) |hooks| return platform.runBlocking(r, hooks);
        const meta = r.metadata();
        var guard = profiler.profileBlockingTask(.{ .spawned = meta.spawned.instant, .location = location(meta) }) catch return r.run();
        defer guard.deinit();
        r.run();
    }

    fn finishBlocking(self: *AppleDispatcher) void {
        const group = self.callbacks;
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            // Io.Group still accesses its own storage after this callback
            // returns. The last worker must not join its own group.
            gcd.async_f(globalQueue(.medium), self, reapBlocking);
        } else group.leave();
    }

    fn reapBlocking(ctx: ?*anyopaque) callconv(.c) void {
        const self = from(ctx.?);
        const group = self.callbacks;
        self.destroy();
        group.leave();
    }

    fn launch(ctx: *anyopaque, name: []const u8, p: s.ThreadPriority, body: s.ThreadBody) !void {
        const copy = try priority.Name.init(name);
        const group = from(ctx).callbacks;
        group.enter();
        errdefer group.leave();
        const thread = try std.Thread.spawn(.{}, dedicated, .{ group, copy, p, body });
        thread.detach();
    }

    fn dedicated(group: *Callbacks, name: priority.Name, p: s.ThreadPriority, body: s.ThreadBody) void {
        defer group.leave();
        name.apply();
        const pool = objc.Pool.init();
        defer pool.deinit();
        priority.configure(p);
        body.run();
    }
};

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(AppleDispatcher);
    std.testing.refAllDecls(MainRunLoop);
}

const testing = std.testing;
const exec = @import("executor.zig");
const Thread = std.Thread;
const Atomic = std.atomic.Value;
const test_timeout = Duration.fromSeconds(5);
const event_timeout: Io.Timeout = .{ .duration = .{ .raw = test_timeout, .clock = .awake } };

/// Use private counters for callbacks on shared system workers. No global
/// tracing settings or process-wide queue properties are changed by tests.
const Probe = struct {
    queued: Atomic(usize) = .init(0),
    begun: Atomic(usize) = .init(0),
    ended: Atomic(usize) = .init(0),
    blocking: Atomic(usize) = .init(0),
    located: Atomic(usize) = .init(0),

    fn cast(ctx: *anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx));
    }
    fn enqueue(ctx: *anyopaque) void {
        _ = cast(ctx).queued.fetchAdd(1, .monotonic);
    }
    fn begin(ctx: *anyopaque, kind: platform.Profiler.Kind, meta: *const s.RunnableMeta) void {
        const self = cast(ctx);
        _ = self.begun.fetchAdd(1, .monotonic);
        if (kind == .blocking) _ = self.blocking.fetchAdd(1, .monotonic);
        if (meta.location != null) _ = self.located.fetchAdd(1, .monotonic);
    }
    fn end(ctx: *anyopaque, _: platform.Profiler.Kind) void {
        _ = cast(ctx).ended.fetchAdd(1, .monotonic);
    }
    fn options(self: *Probe) Options {
        return .{ .profiler = .{ .context = self, .queued = enqueue, .begin = begin, .end = end } };
    }
    fn create(self: *Probe) !*AppleDispatcher {
        return AppleDispatcher.initWithOptions(testing.allocator, testing.io, self.options());
    }
};

fn pump(task: anytype) !void {
    const end = s.Instant.now(testing.io, .awake).addDuration(test_timeout);
    while (!task.isReady()) {
        if (s.Instant.now(testing.io, .awake).nanoseconds >= end.nanoseconds) return error.Timeout;
        _ = MainRunLoop.runInMode(.fromMilliseconds(10), true);
    }
}

const Where = struct {
    pub const Output = struct {
        id: Thread.Id,
        main: bool,
        queue: gcd.queue_t,
    };

    pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
        return .{ .ready = self.run() };
    }

    pub fn run(_: *@This()) Output {
        return .{ .id = Thread.getCurrentId(), .main = loop.isMainThread(), .queue = gcd.get_current_queue() };
    }
};

test "Apple default trampoline forwards spawn metadata, accounts for main requeues and retains cloned views" {
    const Sample = struct {
        step: s.Yield = .{},
        pub const Output = u32;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(u32) {
            if (self.step.poll(w) == .pending) return .pending;
            var snapshot = profiler.getCurrentThreadTimings(testing.allocator, .completed_and_running) catch |err| return .{ .failed = err };
            defer snapshot.deinit(testing.allocator);
            if (snapshot.timings.len != 1) return .{ .failed = error.MissingTiming };
            const timing = snapshot.timings[0];
            if (timing.start.nanoseconds < timing.spawned.nanoseconds) return .{ .failed = error.InvalidTiming };
            return .{ .ready = timing.location.line };
        }
    };
    try profiler.initThread(testing.allocator, "apple-main-test", profiler.systemClock(testing.io));
    defer profiler.deinitThread();
    const d = try AppleDispatcher.init(testing.allocator, testing.io);
    const view = d.dispatcher().clone();
    d.deinit();
    const fg = exec.ForegroundExecutor.init(view) catch |err| {
        view.deinit();
        return err;
    };
    view.deinit();
    defer fg.deinit();
    try testing.expect(fg.scheduler().isMainThread());
    const counter = profiler.journal.foregroundRunnableCounter();
    const at = @src();
    var task = try fg.spawnAt(at, Sample{});
    defer task.deinit();
    try testing.expect(counter.hasRunnables());
    try testing.expectEqual(null, try fg.blockWithTimeout(.fromMilliseconds(1), &task));
    try testing.expect(!task.isReady());
    try pump(&task);
    try testing.expectEqual(at.line, try fg.blockOn(&task));
    try testing.expect(!counter.hasRunnables());
    try testing.expectEqual(null, fg.idleTimeRemaining());
}

test "Apple native GCD priorities, main queue, delay, blocking pool and per-poll profiling" {
    var probe: Probe = .{};
    const d = try probe.create();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    try testing.expect(d.isMainThread() and bg.isMainThread() and !bg.isTest());
    try testing.expect(fg.scheduler().context == bg.scheduler().context);
    var local = try fg.spawnWhenIdle(.fromSeconds(30), Where{});
    defer local.deinit();
    try testing.expect(!d.waitForCallbacks(.zero));
    try pump(&local);
    const main = try fg.blockOn(&local);
    try testing.expect(main.main and main.id == Thread.getCurrentId() and main.queue == gcd.get_main_queue());
    var blocking = try bg.spawnBlocking(Where{});
    defer blocking.deinit();
    const worker = (try fg.blockWithTimeout(test_timeout, &blocking)) orelse return error.Timeout;
    try testing.expect(!worker.main and worker.id != main.id);
    for ([_]s.Priority{ .high, .medium, .low }, [_]std.c.qos_class_t{ .USER_INITIATED, .DEFAULT, .UTILITY }) |p, qos| {
        var job = try bg.spawnWithPriority(p, Where{});
        defer job.deinit();
        const current = (try fg.blockWithTimeout(test_timeout, &job)) orelse return error.Timeout;
        try testing.expect(!current.main and current.id != main.id and current.id != worker.id);
        try testing.expectEqual(gcd.get_global_queue(@backingInt(qos), 0), current.queue);
    }
    const builder = s.RunnableBuilder.init(testing.allocator, testing.io);
    var delayed = try builder.spawn(Where{}, bg.scheduler().schedule(.{}));
    defer delayed.task.deinit();
    d.dispatcher().dispatchAfter(.fromMilliseconds(1), delayed.runnable) catch |err| {
        delayed.runnable.deinit();
        return err;
    };
    const after = (try fg.blockWithTimeout(test_timeout, &delayed.task)) orelse return error.Timeout;
    try testing.expect(!after.main and after.queue == gcd.get_global_queue(2, 0));
    var yielding = try bg.spawnAt(@src(), s.Yield{ .remaining = 3 });
    defer yielding.deinit();
    try testing.expect((try fg.blockWithTimeout(test_timeout, &yielding)) != null);
    try testing.expect(d.waitForCallbacks(test_timeout));
    try testing.expectEqual(1, probe.queued.load(.acquire));
    try testing.expectEqual(1, probe.blocking.load(.acquire));
    try testing.expectEqual(4, probe.located.load(.acquire));
    try testing.expectEqual(10, probe.begun.load(.acquire));
    try testing.expectEqual(10, probe.ended.load(.acquire));
}

test "Apple GCD timers fire without main pumping, resolve abandoned receivers and resume a parked local" {
    const Delayed = struct {
        timer: s.Timer,
        polls: *usize,
        pub const Output = Thread.Id;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(Output) {
            self.polls.* += 1;
            if (self.timer.poll(w) == .pending) return .pending;
            return .{ .ready = Thread.getCurrentId() };
        }
        pub fn deinit(self: *@This()) void {
            self.timer.deinit();
        }
    };
    var probe: Probe = .{};
    const d = try probe.create();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    for ([_]Duration{ .zero, .fromSeconds(-1) }) |duration| {
        var immediate = try bg.timer(duration);
        defer immediate.deinit();
        try testing.expect(immediate.poll(.noop) == .ready);
    }
    try testing.expect(d.waitForCallbacks(.zero));
    const before = bg.now();
    var slow = try bg.timer(.fromMilliseconds(15));
    defer slow.deinit();
    var abandoned = try bg.timer(.fromMilliseconds(1));
    abandoned.deinit();
    try testing.expect((try fg.blockWithTimeout(test_timeout, &slow)) != null);
    try testing.expect(before.durationTo(bg.now()).nanoseconds >= 14 * std.time.ns_per_ms);
    var polls: usize = 0;
    const timer = try bg.timer(.fromMilliseconds(30));
    var local = fg.spawn(Delayed{ .timer = timer, .polls = &polls }) catch |err| {
        var owned = timer;
        owned.deinit();
        return err;
    };
    defer local.deinit();
    try pump(&local);
    try testing.expectEqual(Thread.getCurrentId(), try fg.blockOn(&local));
    try testing.expect(d.waitForCallbacks(test_timeout));
    try testing.expectEqual(2, polls);
    try testing.expectEqual(2, probe.queued.load(.acquire));
    try testing.expectEqual(5, probe.ended.load(.acquire));
    try testing.expectEqual(0, delayNanoseconds(.fromNanoseconds(-100)));
    const maximum: i64 = 30 * 365 * 24 * 60 * 60 * std.time.ns_per_s;
    try testing.expectEqual(maximum, delayNanoseconds(.fromNanoseconds(1 << 63)));
    try testing.expectEqual(maximum, delayNanoseconds(.fromNanoseconds((1 << 64) + 7)));
}

test "Apple dedicated sessions set requested pthread QoS and name before the factory and keep one native thread" {
    const Sample = struct {
        pub const Output = struct {
            id: Thread.Id,
            qos: std.c.qos_class_t,
            relative: c_int,
            name: [Thread.max_name_len:0]u8,
        };

        fn sample() !Output {
            var value: Output = .{ .id = Thread.getCurrentId(), .qos = .UNSPECIFIED, .relative = 0, .name = @splat(0) };
            if (std.c.pthread_get_qos_class_np(std.c.pthread_self(), &value.qos, &value.relative) != 0) return error.QueryQosFailed;
            if (std.c.pthread_getname_np(std.c.pthread_self(), &value.name, value.name.len + 1) != 0) return error.QueryNameFailed;
            return value;
        }

        pub fn poll(_: *@This(), _: s.Waker) s.Poll(Output) {
            if (loop.isMainThread()) return .{ .failed = error.UnexpectedMainThread };
            return .{ .ready = sample() catch |err| return .{ .failed = err } };
        }
    };
    const Factory = struct {
        pub const Future = s.Task(Sample.Output);
        pub fn start(_: *@This(), _: s.LocalExecutor) Future {
            return .ready(Sample.sample() catch unreachable);
        }
    };
    var probe: Probe = .{};
    const d = try probe.create();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    for ([_]s.ThreadPriority{ .user_interactive, .utility }, [_]std.c.qos_class_t{ .USER_INTERACTIVE, .UTILITY }) |p, qos| {
        var task = try bg.spawnDedicatedWithPriority(p, Factory{});
        defer task.deinit();
        const observed = (try fg.blockWithTimeout(test_timeout, &task)) orelse return error.Timeout;
        try testing.expect(observed.id != Thread.getCurrentId());
        try testing.expectEqual(qos, observed.qos);
        try testing.expectEqual(0, observed.relative);
    }
    {
        var name = "GPUI-専用".*;
        const worker = try bg.dedicated().name(&name).executor();
        defer worker.deinit();
        @memset(&name, 'x');
        try testing.expect(!d.waitForCallbacks(.zero));
        var first = try worker.spawn(Sample{});
        defer first.deinit();
        var second = try worker.spawn(Sample{});
        defer second.deinit();
        const observed = (try fg.blockWithTimeout(test_timeout, &first)) orelse return error.Timeout;
        try testing.expectEqualStrings("GPUI-専用", std.mem.sliceTo(&observed.name, 0));
        try testing.expectEqual(observed.id, (try fg.blockWithTimeout(test_timeout, &second)).?.id);
    }
    var audio = try bg.spawnWithPriority(.realtime_audio, Sample{});
    defer audio.deinit();
    try testing.expect((try fg.blockWithTimeout(test_timeout, &audio)).?.id != Thread.getCurrentId());
    try testing.expectError(error.InvalidThreadName, bg.dedicated().name("bad\x00name").executor());
    try testing.expectError(error.InvalidUtf8, bg.dedicated().name("\xff").executor());
    try testing.expect(d.waitForCallbacks(test_timeout));
    try testing.expectEqual(0, probe.begun.load(.acquire));
}

test "Apple headless CFRunLoop honors launch-time quit and a foreign quit after main thread submissions" {
    const State = struct {
        ran: bool = false,
        timed_out: bool = false,
        const Self = @This();
        fn watchdog(self: *@This()) void {
            self.timed_out = true;
            MainRunLoop.stop();
        }
        const Local = struct {
            state: *Self,
            pub const Output = void;
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
                self.state.ran = loop.isMainThread();
                return .{ .ready = {} };
            }
        };
        const Worker = struct {
            send: exec.SendForegroundExecutor,
            state: *Self,
            pub const Output = bool;
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(bool) {
                defer MainRunLoop.stop();
                var local = self.send.spawn(Local{ .state = self.state }) catch |err| return .{ .failed = err };
                local.detach();
                return .{ .ready = loop.isMainThread() };
            }
            pub fn deinit(self: *@This()) void {
                self.send.deinit();
            }
        };
    };
    var state: State = .{};
    var probe: Probe = .{};
    const d = try probe.create();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var guard = try MainRunLoop.Timer.init(test_timeout, test_timeout, &state, State.watchdog);
    defer guard.deinit();
    MainRunLoop.stop();
    MainRunLoop.run();
    try testing.expect(!state.timed_out);
    const send = fg.toSend();
    var job = bg.spawn(State.Worker{ .send = send, .state = &state }) catch |err| {
        send.deinit();
        return err;
    };
    defer job.deinit();
    MainRunLoop.run();
    try testing.expect(!state.timed_out and state.ran);
    try testing.expect(!try fg.blockOn(&job));
    try testing.expect(d.waitForCallbacks(test_timeout));
    try testing.expectEqual(1, probe.queued.load(.acquire));
}

test "Apple randomized mixed-priority foreground submissions preserve FIFO, affinity and exactly-once destruction" {
    const State = struct {
        order: [128]usize = undefined,
        drops: [128]usize = @splat(0),
        len: usize = 0,
        off_main: bool = false,
        const Self = @This();
        const Item = struct {
            index: usize,
            state: *Self,
            pub const Output = void;
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
                self.state.order[self.state.len] = self.index;
                self.state.len += 1;
                return .{ .ready = {} };
            }
            pub fn deinit(self: *@This()) void {
                self.state.drops[self.index] += 1;
                if (!loop.isMainThread()) self.state.off_main = true;
            }
        };
    };
    var probe: Probe = .{};
    const d = try probe.create();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    for (0..8) |_| {
        var state: State = .{};
        var expected: [128]usize = undefined;
        var len: usize = 0;
        for (0..128) |i| {
            const item = State.Item{ .index = i, .state = &state };
            var task = if (rng.random().boolean())
                try fg.spawnWithPriority(rng.random().enumValue(s.Priority), item)
            else
                try fg.spawnWhenIdle(.fromMilliseconds(rng.random().int(u8)), item);
            if (rng.random().boolean()) {
                task.deinit();
            } else {
                task.detach();
                expected[len] = i;
                len += 1;
            }
        }
        try testing.expectEqual(0, state.len);
        var sentinel = try fg.spawn(Where{});
        defer sentinel.deinit();
        try pump(&sentinel);
        try testing.expect(!state.off_main);
        try testing.expectEqualSlices(usize, expected[0..len], state.order[0..state.len]);
        for (state.drops) |count| try testing.expectEqual(1, count);
    }
    try testing.expect(d.waitForCallbacks(.zero));
    try testing.expectEqual(8 * 129, probe.queued.load(.acquire));
    try testing.expectEqual(probe.queued.load(.acquire), probe.ended.load(.acquire));
}

test "Apple main wake allocation failure on a foreign producer drops the future on its owner" {
    const Park = struct {
        saved: *?s.Waker,
        dropped: *?Thread.Id,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            self.saved.* = w.clone();
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.dropped.* = Thread.getCurrentId();
        }
    };
    var saved: ?s.Waker = null;
    var dropped: ?Thread.Id = null;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var probe: Probe = .{};
    const d = try AppleDispatcher.initWithOptions(failing.allocator(), testing.io, probe.options());
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var task = try fg.spawn(Park{ .saved = &saved, .dropped = &dropped });
    defer task.deinit();
    _ = MainRunLoop.runInMode(.fromMilliseconds(20), false);
    try testing.expect(saved != null and !task.isReady());
    failing.fail_index = failing.alloc_index;
    (try Thread.spawn(.{}, s.Waker.wake, .{saved.?})).join();
    try testing.expect(dropped == null);
    try pump(&task);
    try testing.expectEqual(Thread.getCurrentId(), dropped.?);
    try testing.expectError(error.OutOfMemory, fg.blockOn(&task));
    try testing.expect(d.waitForCallbacks(.zero));
}

const BlockingGate = struct {
    started: Io.Event = .unset,
    gate: Io.Event = .unset,
    finished: Atomic(bool) = .init(false),
    drops: Atomic(usize) = .init(0),

    const Work = struct {
        state: *BlockingGate,
        pub const Output = void;
        pub fn run(self: *@This()) void {
            self.state.started.set(testing.io);
            self.state.gate.waitTimeout(testing.io, event_timeout) catch return;
            self.state.finished.store(true, .release);
        }
        pub fn deinit(self: *@This()) void {
            _ = self.state.drops.fetchAdd(1, .release);
        }
    };
};

test "Apple cancelled blocking work can release the last dispatcher reference without joining itself" {
    var gate: BlockingGate = .{};
    var probe: Probe = .{};
    const d = try probe.create();
    // Observe final destruction without keeping a dispatcher view alive.
    const callbacks = d.callbacks;
    gcd.retain(@ptrCast(callbacks));
    defer gcd.release(@ptrCast(callbacks));
    {
        defer d.deinit();
        const bg = try exec.BackgroundExecutor.init(d.dispatcher());
        defer bg.deinit();
        var job = try bg.spawnBlocking(BlockingGate.Work{ .state = &gate });
        defer job.deinit();
        try gate.started.waitTimeout(testing.io, event_timeout);
        job.deinit();
        try testing.expect(!d.waitForCallbacks(.fromMilliseconds(1)));
        var cooperative = try bg.spawn(s.Yield{ .remaining = 4 });
        defer cooperative.deinit();
        try testing.expect((try bg.scheduler().blockWithTimeout(null, test_timeout, &cooperative)) != null);
        try testing.expect(!gate.finished.load(.acquire));
    }
    gate.gate.set(testing.io);
    try testing.expectEqual(0, Callbacks.dispatch_group_wait(callbacks, gcd.time(.NOW, 5 * std.time.ns_per_s)));
    try testing.expect(gate.finished.load(.acquire));
    try testing.expectEqual(1, gate.drops.load(.acquire));
    try testing.expectEqual(1, probe.blocking.load(.acquire));
    try testing.expectEqual(6, probe.ended.load(.acquire));
}

test "Apple unavailable blocking pool fails the join handle and cleans up without starting work" {
    var io = Io.Threaded.init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer io.deinit();
    var gate: BlockingGate = .{};
    const d = try AppleDispatcher.init(testing.allocator, io.io());
    defer d.deinit();
    const bg = try exec.BackgroundExecutor.init(d.dispatcher());
    defer bg.deinit();
    var job = try bg.spawnBlocking(BlockingGate.Work{ .state = &gate });
    defer job.deinit();
    try testing.expectError(error.ConcurrencyUnavailable, bg.scheduler().blockOn(&job));
    try testing.expect(!gate.started.isSet());
    try testing.expectEqual(1, gate.drops.load(.acquire));
    try testing.expect(d.waitForCallbacks(.zero));
}

fn allocationCase(allocator: Allocator) !void {
    var probe: Probe = .{};
    const d = try AppleDispatcher.initWithOptions(allocator, testing.io, probe.options());
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var local = try fg.spawn(s.Yield{});
    defer local.deinit();
    try pump(&local);
    try fg.blockOn(&local);
    // Serialize allocation-failure accounting with the foreign release.
    var timer = try bg.timer(.fromMilliseconds(1));
    defer timer.deinit();
    if (!d.waitForCallbacks(test_timeout)) return error.Timeout;
    try testing.expect(timer.poll(.noop) == .ready);
}

test "Apple dispatcher, executor, main callback and delayed registration unwind allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationCase, .{});
}

test "Apple accepted delays own their captures across release of the last public handle" {
    const Owned = struct {
        drops: *Atomic(usize),
        polls: *Atomic(usize),
        pub const Output = void;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            _ = self.polls.fetchAdd(1, .release);
            return .{ .ready = {} };
        }
        pub fn deinit(self: *@This()) void {
            _ = self.drops.fetchAdd(1, .release);
        }
    };
    var drops = Atomic(usize).init(0);
    var polls = Atomic(usize).init(0);
    var probe: Probe = .{};
    const d = try probe.create();
    const callbacks = d.callbacks;
    gcd.retain(@ptrCast(callbacks));
    defer gcd.release(@ptrCast(callbacks));
    {
        defer d.deinit();
        const bg = try exec.BackgroundExecutor.init(d.dispatcher());
        defer bg.deinit();
        const builder = s.RunnableBuilder.init(testing.allocator, testing.io);
        for ([_]Duration{ .zero, .fromNanoseconds(-1), .fromMilliseconds(10) }, 0..) |duration, i| {
            var pair = try builder.spawn(Owned{ .drops = &drops, .polls = &polls }, bg.scheduler().schedule(.{}));
            defer pair.task.deinit();
            if (i == 2) pair.task.cancel();
            d.dispatcher().dispatchAfter(duration, pair.runnable) catch |err| {
                pair.runnable.deinit();
                return err;
            };
            pair.task.detach();
        }
        var abandoned = try bg.timer(.fromMilliseconds(15));
        abandoned.deinit();
    }
    try testing.expectEqual(0, Callbacks.dispatch_group_wait(callbacks, gcd.time(.NOW, 5 * std.time.ns_per_s)));
    try testing.expectEqual(2, polls.load(.acquire));
    try testing.expectEqual(3, drops.load(.acquire));
    try testing.expectEqual(4, probe.ended.load(.acquire));
}

test "Apple dedicated cancellation drops parked captures on the worker and tolerates a stale foreign wake" {
    const State = struct {
        saved: s.Waker = undefined,
        polled: Thread.Id = undefined,
        dropped: ?Thread.Id = null,
        ready: Io.Event = .unset,

        const Self = @This();
        const Parked = struct {
            state: *Self,
            pub const Output = void;
            pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
                self.state.polled = Thread.getCurrentId();
                self.state.saved = w.clone();
                self.state.ready.set(testing.io);
                return .pending;
            }
            pub fn deinit(self: *@This()) void {
                self.state.dropped = Thread.getCurrentId();
            }
        };
    };
    var state: State = .{};
    var probe: Probe = .{};
    const d = try probe.create();
    defer d.deinit();
    const bg = try exec.BackgroundExecutor.init(d.dispatcher());
    defer bg.deinit();
    var task = blk: {
        const dedicated = try bg.dedicatedExecutor();
        defer dedicated.deinit();
        var parked = try dedicated.spawn(State.Parked{ .state = &state });
        errdefer parked.deinit();
        try state.ready.waitTimeout(testing.io, event_timeout);
        break :blk parked;
    };
    defer task.deinit();
    defer state.saved.wake();
    try testing.expect(d.waitForCallbacks(test_timeout));
    try testing.expect(state.polled != Thread.getCurrentId());
    try testing.expectEqual(state.polled, state.dropped.?);
    try testing.expect(task.poll(.noop) == .cancelled);
}

test "Apple default blocking profiler samples a live task on a private Io pool" {
    const Work = struct {
        pub const Output = anyerror!Thread.Id;
        pub fn run(_: *@This()) Output {
            var snapshot = try profiler.getCurrentThreadTimings(testing.allocator, .completed_and_running);
            defer snapshot.deinit(testing.allocator);
            if (snapshot.timings.len != 1) return error.MissingBlockingTiming;
            return snapshot.thread_id;
        }
    };
    var pool = Io.Threaded.init(testing.allocator, .{});
    defer pool.deinit();
    const d = try AppleDispatcher.init(testing.allocator, pool.io());
    defer d.deinit();
    const bg = try exec.BackgroundExecutor.init(d.dispatcher());
    defer bg.deinit();
    var job = try bg.spawnBlocking(Work{});
    defer job.deinit();
    const id = try ((try bg.scheduler().blockWithTimeout(null, test_timeout, &job)) orelse return error.Timeout);
    try testing.expect(id != Thread.getCurrentId());
    try testing.expect(d.waitForCallbacks(test_timeout));
}

/// A native callback can outlive both the event loop and the application's
/// allocator. GCD therefore gets only a serial number, never a pointer to a
/// hosted job. Claim and revoke use the same lock. A stale delivery simply
/// misses the registry, even if a later application reused the same address.
///
/// Each queue preserves order within its QoS class. The runnable already has
/// an intrusive queue node, so a foreground wake needs no allocation even
/// under memory pressure. Delays need individual tickets because they expire
/// out of order.
const Host = struct {
    const List = std.DoublyLinkedList;
    const Queue = enum { main, high, medium, low };
    const Delay = struct {
        node: List.Node = .{},
        lookup: List.Node = .{},
        token: usize,
        host: *Host,
        job: Runnable,
    };
    const Delivery = struct {
        job: Runnable,
        callbacks: *Callbacks,
        workers: ?*Callbacks,

        fn run(self: Delivery) void {
            defer if (self.workers) |workers| workers.leave();
            defer self.callbacks.leave();
            runCooperative(self.job, null);
        }
    };

    var mutex: std.c.pthread_mutex_t = .{};
    var next_token: usize = 1;
    var hosts: List = .{};
    var timers: [256]List = @splat(.{});

    dispatcher: *AppleDispatcher,
    live: *@import("scheduler/core.zig").LiveTasks,
    workers: *Callbacks,
    // Serialize only this dispatcher's blocking submissions with Group.cancel.
    // No Io operations or user code run inside the global registry lock.
    launch_gate: Io.Mutex = .init,
    stop_launches: bool = false,
    node: List.Node = .{},
    token: usize = 0,
    phase: enum { open, closing, closed } = .open,
    queues: [4]List = @splat(.{}),
    delays: List = .{},
    late: List = .{},

    fn lock() void {
        if (std.c.pthread_mutex_lock(&mutex) != .SUCCESS) unreachable;
    }
    fn unlock() void {
        if (std.c.pthread_mutex_unlock(&mutex) != .SUCCESS) unreachable;
    }
    fn ticket() usize {
        const id = next_token;
        next_token += 1;
        return id;
    }
    fn register(self: *Host) void {
        lock();
        defer unlock();
        self.token = ticket();
        hosts.append(&self.node);
    }
    fn bucket(token: usize) *List {
        return &timers[token % timers.len];
    }

    fn enqueue(self: *Host, q: Queue, r: Runnable) void {
        const tracked = self.live.track(r, .backend);
        lock();
        if (!tracked or self.phase != .open) {
            // A worker can be in the middle of waking a parked local task.
            // Its destructor must run on the owner even during cancellation.
            if (r.header.bound_thread != null and !loop.isMainThread()) {
                if (self.phase == .closing) {
                    self.late.append(&r.header.queue_node);
                    unlock();
                    return;
                }
                unlock();
                // An independently retained producer outlived the session.
                // Preserve thread affinity for its final cancellation.
                gcd.async_f(gcd.get_main_queue(), r.header, discardLocal);
                return;
            }
            unlock();
            return r.deinit();
        }
        const d = self.dispatcher;
        if (q == .main) if (d.foreground) |counter| counter.queued();
        d.callbacks.enter();
        self.queues[@backingInt(q)].append(&r.header.queue_node);
        const id = self.token;
        unlock();
        switch (q) {
            inline else => |kind| {
                const queue = if (kind == .main) gcd.get_main_queue() else globalQueue(@field(s.Priority, @tagName(kind)));
                gcd.async_f(queue, @ptrFromInt(id), delivery(kind).call);
            },
        }
    }
    fn discardLocal(raw: ?*anyopaque) callconv(.c) void {
        const job: Runnable = .{ .header = @ptrCast(@alignCast(raw.?)) };
        job.deinit();
    }
    fn delivery(comptime q: Queue) type {
        return struct {
            fn call(ctx: ?*anyopaque) callconv(.c) void {
                const job = claim(@intFromPtr(ctx), q) orelse return;
                job.run();
            }
        };
    }
    fn claim(token: usize, q: Queue) ?Delivery {
        lock();
        defer unlock();
        var next = hosts.first;
        while (next) |node| : (next = node.next) {
            const self: *Host = @alignCast(@fieldParentPtr("node", node));
            if (self.token != token) continue;
            const entry = self.queues[@backingInt(q)].popFirst().?;
            if (q != .main) self.workers.enter();
            return .{ .job = Runnable.fromNode(entry), .callbacks = self.dispatcher.callbacks, .workers = if (q == .main) null else self.workers };
        }
        return null;
    }

    fn after(self: *Host, when: gcd.time_t, r: Runnable) !void {
        const d = self.dispatcher;
        const delay = try d.allocator.create(Delay);
        errdefer d.allocator.destroy(delay);
        if (!self.live.track(r, .backend)) return error.DispatcherClosed;
        lock();
        if (self.phase != .open) {
            unlock();
            return error.DispatcherClosed;
        }
        const id = ticket();
        delay.* = .{ .token = id, .host = self, .job = r };
        self.delays.append(&delay.node);
        bucket(id).append(&delay.lookup);
        d.callbacks.enter();
        unlock();
        gcd.after_f(when, globalQueue(.high), @ptrFromInt(id), fire);
    }
    fn fire(ctx: ?*anyopaque) callconv(.c) void {
        const id = @intFromPtr(ctx);
        lock();
        const list = bucket(id);
        var next = list.first;
        while (next) |node| : (next = node.next) {
            const entry: *Delay = @alignCast(@fieldParentPtr("lookup", node));
            if (entry.token != id) continue;
            list.remove(node);
            const self = entry.host;
            self.delays.remove(&entry.node);
            self.workers.enter();
            const d = self.dispatcher;
            const job = Delivery{ .job = entry.job, .callbacks = d.callbacks, .workers = self.workers };
            unlock();
            d.allocator.destroy(entry);
            return job.run();
        }
        unlock();
    }

    fn close(self: *Host) void {
        lock();
        if (self.phase != .open) {
            unlock();
            return;
        }
        self.phase = .closing;
        hosts.remove(&self.node);
        var pending = self.queues;
        self.queues = @splat(.{});
        var canceled_timers = self.delays;
        self.delays = .{};
        var next = canceled_timers.first;
        while (next) |node| : (next = node.next) {
            const entry: *Delay = @alignCast(@fieldParentPtr("node", node));
            bucket(entry.token).remove(&entry.lookup);
        }
        unlock();

        // Never hold a registry lock across drops or wakes. LiveTasks also
        // owns the cancellation of sleeping futures which have no queue node.
        self.live.close();
        const d = self.dispatcher;
        for (&pending, 0..) |*queue, index| {
            while (queue.popFirst()) |node| {
                if (index == @backingInt(Queue.main)) if (d.foreground) |counter| counter.finished();
                Runnable.fromNode(node).deinit();
                d.callbacks.leave();
            }
        }
        while (canceled_timers.popFirst()) |node| {
            const entry: *Delay = @alignCast(@fieldParentPtr("node", node));
            entry.job.deinit();
            d.allocator.destroy(entry);
            d.callbacks.leave();
        }

        // Synchronize only with workers that already claimed work, never
        // with queued main callbacks or unexpired GCD deadlines.
        self.launch_gate.lockUncancelable(d.io);
        self.stop_launches = true;
        self.launch_gate.unlock(d.io);
        d.blocking.cancel(d.io);
        _ = Callbacks.dispatch_group_wait(self.workers, .FOREVER);
        lock();
        self.phase = .closed;
        var late = self.late;
        self.late = .{};
        unlock();
        while (late.popFirst()) |node| Runnable.fromNode(node).deinit();
    }
};

fn hostedAllocationCase(a: Allocator) !void {
    const d = try AppleDispatcher.initHosted(a, testing.io);
    defer {
        d.shutdown();
        d.deinit();
    }
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var local = try fg.spawn(s.Yield{});
    defer local.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var timer = try bg.timer(.fromSeconds(3600));
    defer timer.deinit();
    var abandoned = try bg.timer(.fromSeconds(3600));
    abandoned.deinit();
    try testing.expect(timer.poll(.noop) == .pending);
    d.shutdown();
    try testing.expect(timer.poll(.noop) == .ready);
    try testing.expect(local.poll(.noop) == .cancelled);
    try testing.expect(d.waitForCallbacks(.zero));
    if (bg.timer(.fromSeconds(1))) |accepted| {
        var value = accepted;
        value.deinit();
        return error.ExpectedDispatcherClosed;
    } else |err| if (err != error.DispatcherClosed) return err;
    var rejected = try fg.spawn(s.Yield{});
    defer rejected.deinit();
    try testing.expect(rejected.poll(.noop) == .cancelled);
}

test "Apple hosted shutdown revokes deadlines and queued main work even on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, hostedAllocationCase, .{});
}

test "Apple hosted shutdown cancels parked futures and ignores stale callbacks across sessions" {
    const Parked = struct {
        saved: *?s.Waker,
        dropped: *?Thread.Id,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            std.debug.assert(self.saved.* == null);
            self.saved.* = w.clone();
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            std.debug.assert(self.dropped.* == null);
            self.dropped.* = Thread.getCurrentId();
        }
    };
    try profiler.initThread(testing.allocator, "hosted-dispatcher", profiler.systemClock(testing.io));
    defer profiler.deinitThread();
    var previous: usize = 0;
    var old_timer: usize = 0;
    for (0..16) |_| {
        var saved: ?s.Waker = null;
        defer if (saved) |w| w.deinit();
        var dropped: ?Thread.Id = null;
        const d = try AppleDispatcher.initHosted(testing.allocator, testing.io);
        defer {
            d.shutdown();
            d.deinit();
        }
        const fg = try exec.ForegroundExecutor.init(d.dispatcher());
        defer fg.deinit();
        var local = try fg.spawn(Parked{ .saved = &saved, .dropped = &dropped });
        defer local.deinit();
        var timer = try fg.inner.timer(.fromSeconds(60));
        defer timer.deinit();
        if (previous != 0) {
            // Simulate late delivery after the old dispatcher was freed.
            Host.delivery(.main).call(@ptrFromInt(previous));
            Host.fire(@ptrFromInt(old_timer));
            try testing.expect(saved == null and timer.poll(.noop) == .pending);
        }
        previous = d.host.?.token;
        const delay: *Host.Delay = @alignCast(@fieldParentPtr("node", d.host.?.delays.first.?));
        old_timer = delay.token;
        var sentinel = try fg.spawn(Where{});
        defer sentinel.deinit();
        try pump(&sentinel);
        try testing.expect((try fg.blockOn(&sentinel)).main);
        try testing.expect(saved != null and dropped == null);
        d.shutdown();
        try testing.expectEqual(Thread.getCurrentId(), dropped.?);
        try testing.expect(local.poll(.noop) == .cancelled);
        saved.?.wakeByRef();
        try testing.expect(d.waitForCallbacks(.zero));
        try testing.expect(!profiler.journal.foregroundRunnableCounter().hasRunnables());
    }
}

test "Apple hosted shutdown joins claimed workers and cancels blocking work" {
    const d = try AppleDispatcher.initHosted(testing.allocator, testing.io);
    defer {
        d.shutdown();
        d.deinit();
    }
    const bg = try exec.BackgroundExecutor.init(d.dispatcher());
    defer bg.deinit();
    var gate: BlockingGate = .{};
    var task = try bg.spawnBlocking(BlockingGate.Work{ .state = &gate });
    defer task.deinit();
    try gate.started.waitTimeout(testing.io, event_timeout);
    var timer = try bg.timer(.fromMilliseconds(1));
    defer timer.deinit();
    try testing.expect((try bg.scheduler().blockWithTimeout(null, test_timeout, &timer)) != null);
    for ([_]s.Priority{ .high, .medium, .low }) |priority_level| {
        var job = try bg.spawnWithPriority(priority_level, Where{});
        defer job.deinit();
        const location_info = try bg.scheduler().blockOn(&job);
        try testing.expect(!location_info.main);
    }
    d.shutdown();
    try testing.expect(task.poll(.noop) == .cancelled);
    try testing.expect(!gate.finished.load(.acquire));
    try testing.expectEqual(1, gate.drops.load(.acquire));
    try testing.expect(d.waitForCallbacks(.zero));
}

test "Apple hosted timer completions race with repeated application cancellation" {
    const Wait = struct {
        timer: s.Timer,
        drops: *usize,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            return self.timer.poll(w);
        }
        pub fn deinit(self: *@This()) void {
            std.debug.assert(loop.isMainThread());
            self.timer.deinit();
            self.drops.* += 1;
        }
    };
    try profiler.initThread(testing.allocator, "timer-churn", profiler.systemClock(testing.io));
    defer profiler.deinitThread();
    for (0..12) |_| {
        var drops: usize = 0;
        const d = try AppleDispatcher.initHosted(testing.allocator, testing.io);
        defer {
            d.shutdown();
            d.deinit();
        }
        const fg = try exec.ForegroundExecutor.init(d.dispatcher());
        defer fg.deinit();
        const bg = fg.backgroundExecutor();
        defer bg.deinit();
        for (0..48) |i| {
            var timer = try bg.timer(switch (i % 3) {
                0 => .zero,
                1 => .fromMilliseconds(1),
                else => .fromSeconds(60),
            });
            var local = fg.spawn(Wait{ .timer = timer, .drops = &drops }) catch |err| {
                timer.deinit();
                return err;
            };
            local.detach();
        }
        var sentinel = try fg.spawn(Where{});
        defer sentinel.deinit();
        try pump(&sentinel);
        // Also race the queue handoff of running cooperative tasks with
        // cancellation. No main-loop turns are required after this point.
        for (0..16) |_| {
            var job = try bg.spawn(s.Yield{ .remaining = 256 });
            job.detach();
        }
        d.shutdown();
        try testing.expectEqual(48, drops);
        try testing.expect(d.waitForCallbacks(.zero));
    }
}
