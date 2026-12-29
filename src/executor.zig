//! Zig rewrite under Apache-2.0 of zed-industries/gpui crates/gpui/src/executor.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use ForegroundExecutor.init(dispatcher) on the UI thread, or fromLocal
//! with a deterministic scheduler's foreground session. Handles are owned.
//! Clone to share and deinit when finished. Only BackgroundExecutor and
//! SendForegroundExecutor may cross threads. Spawn moves the future on
//! success. As in scheduler.zig, the caller must ensure cross-thread captures
//! and outputs are safe to transfer. Deinit a task to cancel, or detach it.

const std = @import("std");
const s = @import("scheduler.zig");
const core = @import("scheduler/core.zig");
const platform = @import("platform_scheduler.zig");
const SourceLocation = std.lang.SourceLocation;
const Duration = std.Io.Duration;
pub const PlatformDispatcher = platform.PlatformDispatcher;
pub const PlatformScheduler = platform.PlatformScheduler;
pub const Task = s.Task;
pub const Priority = s.Priority;
pub const ThreadPriority = s.ThreadPriority;
pub const Timer = s.Timer;
pub const DedicatedBuilder = s.DedicatedBuilder;
pub const DedicatedExecutor = s.DedicatedExecutor;

/// A thread-safe submission handle targeting one foreground session.
pub const SendForegroundExecutor = struct {
    inner: s.SendLocalExecutor,

    pub fn clone(self: SendForegroundExecutor) SendForegroundExecutor {
        return .{ .inner = self.inner.clone() };
    }
    pub fn deinit(self: SendForegroundExecutor) void {
        self.inner.deinit();
    }
    pub fn spawn(self: SendForegroundExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawn(future);
    }
};

/// Schedules parallel work and supplies the shared clock and timer service.
pub const BackgroundExecutor = struct {
    inner: s.BackgroundExecutor,

    /// Compatibility constructor. Prefer foreground.backgroundExecutor() so
    /// both handles use the same platform scheduler and session-ID space.
    pub fn init(dispatcher: PlatformDispatcher) !BackgroundExecutor {
        const foreground = try ForegroundExecutor.init(dispatcher);
        defer foreground.deinit();
        return foreground.backgroundExecutor();
    }
    /// Takes ownership of the supplied scheduler executor.
    pub fn fromScheduler(inner: s.BackgroundExecutor) BackgroundExecutor {
        return .{ .inner = inner };
    }
    pub fn asRef(self: *const BackgroundExecutor) *const s.BackgroundExecutor {
        return &self.inner;
    }
    pub fn clone(self: BackgroundExecutor) BackgroundExecutor {
        return fromScheduler(self.inner.clone());
    }
    pub fn deinit(self: BackgroundExecutor) void {
        self.inner.deinit();
    }
    pub fn format(_: BackgroundExecutor, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("BackgroundExecutor { .. }");
    }
    /// Return a new owned handle.
    pub fn schedulerExecutor(self: BackgroundExecutor) s.BackgroundExecutor {
        return self.inner.clone();
    }
    /// Move the inner handle out. Do not use or deinit the wrapper afterwards.
    pub fn intoSchedulerExecutor(self: BackgroundExecutor) s.BackgroundExecutor {
        return self.inner;
    }
    pub fn scheduler(self: BackgroundExecutor) s.Scheduler {
        return self.inner.scheduler();
    }
    pub fn spawn(self: BackgroundExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawn(future);
    }
    /// Supply @src() when the profiler needs a source location.
    pub fn spawnAt(self: BackgroundExecutor, location: SourceLocation, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawnAt(location, future);
    }
    pub fn spawnWithPriority(self: BackgroundExecutor, priority: Priority, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawnWithPriority(priority, future);
    }
    /// A blocking job declares Output and run(*Self) Output. Cancellation
    /// cannot interrupt a started run. Test schedulers run it inline unless
    /// their owner explicitly enables native blocking threads.
    pub fn spawnBlocking(self: BackgroundExecutor, work: anytype) !Task(@TypeOf(work).Output) {
        return self.inner.spawnBlocking(work);
    }
    /// Borrowed builder. Its thread name must live through submission.
    pub fn dedicated(self: BackgroundExecutor) DedicatedBuilder {
        return self.inner.dedicated();
    }
    /// A factory's start(local) constructs its Future on the dedicated thread.
    pub fn spawnDedicated(self: BackgroundExecutor, factory: anytype) !Task(@TypeOf(factory).Future.Output) {
        return self.inner.spawnDedicated(factory);
    }
    pub fn spawnDedicatedWithPriority(self: BackgroundExecutor, priority: ThreadPriority, factory: anytype) !Task(@TypeOf(factory).Future.Output) {
        return self.inner.spawnDedicatedWithPriority(priority, factory);
    }
    /// All submissions share a session. Deinit cancels even detached work.
    pub fn dedicatedExecutor(self: BackgroundExecutor) !DedicatedExecutor {
        return .init(self.inner);
    }
    pub fn now(self: BackgroundExecutor) s.Instant {
        return self.inner.now();
    }
    pub fn utcNow(self: BackgroundExecutor) s.SystemTime {
        return self.inner.utcNow();
    }
    /// Return a retained clock suitable for a profiler.
    pub fn clock(self: BackgroundExecutor) s.Clock {
        return self.scheduler().clock().clone();
    }
    /// Arms at creation. Nonpositive durations are immediately ready.
    pub fn timer(self: BackgroundExecutor, duration: Duration) !Timer {
        return self.inner.timer(duration);
    }
    pub fn numCpus(self: BackgroundExecutor) usize {
        return self.scheduler().numCpus();
    }
    pub fn isMainThread(self: BackgroundExecutor) bool {
        return self.scheduler().isMainThread();
    }
    pub fn isTest(self: BackgroundExecutor) bool {
        return self.inner.isTest();
    }
};

/// Thread-affine foreground session. Use toSend for cross-thread producers.
pub const ForegroundExecutor = struct {
    inner: s.LocalExecutor,

    pub fn init(dispatcher: PlatformDispatcher) !ForegroundExecutor {
        const ps = try PlatformScheduler.init(dispatcher);
        defer ps.deinit();
        return fromLocal(ps.foreground());
    }
    /// Move an existing session into this wrapper, preserving its destination.
    pub fn fromLocal(inner: s.LocalExecutor) ForegroundExecutor {
        return .{ .inner = inner };
    }
    pub fn asRef(self: *const ForegroundExecutor) *const s.LocalExecutor {
        return &self.inner;
    }
    pub fn clone(self: ForegroundExecutor) ForegroundExecutor {
        return fromLocal(self.inner.clone());
    }
    pub fn deinit(self: ForegroundExecutor) void {
        self.inner.deinit();
    }
    pub fn schedulerExecutor(self: ForegroundExecutor) s.LocalExecutor {
        return self.inner.clone();
    }
    /// Consumes the wrapper without modifying the session.
    pub fn intoSchedulerExecutor(self: ForegroundExecutor) s.LocalExecutor {
        return self.inner;
    }
    pub fn scheduler(self: ForegroundExecutor) s.Scheduler {
        return self.inner.scheduler();
    }
    pub fn backgroundExecutor(self: ForegroundExecutor) BackgroundExecutor {
        return .fromScheduler(.init(self.scheduler()));
    }
    pub fn toSend(self: ForegroundExecutor) SendForegroundExecutor {
        return .{ .inner = self.inner.toSend() };
    }
    pub fn spawn(self: ForegroundExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return self.spawnBoxed(future);
    }
    /// RunnableBuilder pins and erases the future in the task allocation.
    pub fn spawnBoxed(self: ForegroundExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawn(future);
    }
    pub fn spawnAt(self: ForegroundExecutor, location: SourceLocation, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawnAt(location, future);
    }
    /// Ordinary foreground submissions are FIFO regardless of priority.
    pub fn spawnWithPriority(self: ForegroundExecutor, _: Priority, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawn(future);
    }
    /// Each wake requests another idle slice. Platforms without metering
    /// fall back to low priority and ignore the timeout.
    pub fn spawnWhenIdle(self: ForegroundExecutor, timeout: ?Duration, future: anytype) !Task(@TypeOf(future).Output) {
        return self.inner.spawnWhenIdle(timeout, future);
    }
    pub fn idleTimeRemaining(self: ForegroundExecutor) ?Duration {
        return self.scheduler().idleTimeRemaining();
    }
    pub fn blockOn(self: ForegroundExecutor, future: anytype) anyerror!@TypeOf(future.*).Output {
        return self.inner.blockOn(future);
    }
    /// Null leaves the caller's pinned future available to poll again.
    pub fn blockWithTimeout(self: ForegroundExecutor, timeout: Duration, future: anytype) anyerror!?@TypeOf(future.*).Output {
        return self.inner.blockWithTimeout(timeout, future);
    }
};

/// Optional application logger. The trace and its addresses are borrowed
/// during the callback. Keep context alive until the observer has finished.
pub const TaskErrorLogger = struct {
    context: ?*anyopaque = null,
    log: *const fn (?*anyopaque, anyerror, SourceLocation, ?std.debug.StackTrace) void = report,

    fn report(_: ?*anyopaque, err: anyerror, location: SourceLocation, trace: ?std.debug.StackTrace) void {
        std.log.err("{s}:{d}:{d}: {s}", .{ location.file, location.line, location.column, @errorName(err) });
        if (trace) |stack| std.debug.dumpStackTrace(&stack);
    }
};

/// Equivalent of TaskExt for Task(error_set!T), also accepting failed polls.
/// Pass a task pointer, an App-like context, and @src(). foregroundExecutor()
/// may return an owned handle or a borrowed pointer. Apps may supply a
/// taskErrorLogger() override. Failure to spawn leaves the original task owned.
pub const TaskExt = struct {
    pub fn detachAndLogErr(task: anytype, cx: anytype, location: SourceLocation) !void {
        return observe(task, cx, location, false, @returnAddress());
    }
    /// Zig error values carry no stack. Capture the caller's stack at detach
    /// while it is still available, then emit it only on failure.
    pub fn detachAndLogErrWithBacktrace(task: anytype, cx: anytype, location: SourceLocation) !void {
        return observe(task, cx, location, true, @returnAddress());
    }

    fn observe(task: anytype, cx: anytype, location: SourceLocation, comptime backtrace: bool, address: usize) !void {
        const T = @TypeOf(task.*);
        const App = switch (@typeInfo(@TypeOf(cx))) {
            .pointer => |ptr| ptr.child,
            else => @TypeOf(cx),
        };
        const Observer = struct {
            inner: T,
            logger: TaskErrorLogger,
            location: SourceLocation,
            addresses: [if (backtrace) 32 else 0]usize = undefined,
            count: usize = 0,

            pub const Output = void;
            fn report(self: *@This(), err: anyerror) void {
                self.logger.log(self.logger.context, err, self.location, if (backtrace) .{
                    .return_addresses = self.addresses[0..self.count],
                    .skipped = .unknown,
                } else null);
            }
            pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
                switch (self.inner.poll(w)) {
                    .pending => return .pending,
                    .cancelled => return .cancelled,
                    .failed => |err| self.report(err),
                    .ready => |value| {
                        if (@typeInfo(T.Output) == .error_union) {
                            var result = value catch |err| {
                                self.report(err);
                                return .{ .ready = {} };
                            };
                            core.dropValue(&result);
                        } else {
                            var result = value;
                            core.dropValue(&result);
                        }
                    },
                }
                return .{ .ready = {} };
            }
            pub fn deinit(self: *@This()) void {
                // Cancellation may discard this observer before its first
                // poll. Unwrap any already-owned success so its destructor
                // runs even though error unions have no deinit method.
                if (@typeInfo(T.Output) == .error_union and self.inner != .consumed and self.inner.isReady()) {
                    switch (self.inner.poll(.noop)) {
                        .ready => |result| {
                            var value = result catch return;
                            core.dropValue(&value);
                        },
                        .failed, .cancelled => {},
                        .pending => unreachable,
                    }
                    return;
                }
                self.inner.deinit();
            }
        };
        var observer: Observer = .{
            .inner = task.*,
            .location = location,
            .logger = if (@hasDecl(App, "taskErrorLogger")) cx.taskErrorLogger() else .{},
        };
        if (backtrace) observer.count = std.debug.captureCurrentStackTrace(.{ .first_address = address }, &observer.addresses).return_addresses.len;
        const fg = cx.foregroundExecutor();
        defer if (@TypeOf(fg) == ForegroundExecutor) fg.deinit();
        var watcher = try fg.spawnAt(location, observer);
        task.* = .consumed;
        watcher.detach();
    }
};
pub const detachAndLogErr = TaskExt.detachAndLogErr;
pub const detachAndLogErrWithBacktrace = TaskExt.detachAndLogErrWithBacktrace;

const t = std.testing;
const Thread = std.Thread;
const Value = struct {
    pub const Output = usize;
    pub fn poll(_: *@This(), _: s.Waker) s.Poll(usize) {
        return .{ .ready = 42 };
    }
    pub fn run(_: *@This()) usize {
        return 42;
    }
};

test "scheduler conversions retain identity, sessions, clocks and shared CPU overrides" {
    var runtime = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const local = ts.foreground();
    const id = local.sessionId();
    const fg = ForegroundExecutor.fromLocal(local);
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    try t.expect(fg.asRef() == &fg.inner and bg.asRef() == &bg.inner);
    for ([_]s.LocalExecutor{ fg.schedulerExecutor(), fg.clone().intoSchedulerExecutor() }) |view| {
        defer view.deinit();
        try t.expectEqual(id, view.sessionId());
        try t.expectEqual(ts, view.scheduler().asTest().?);
    }
    for ([_]s.BackgroundExecutor{ bg.schedulerExecutor(), bg.clone().intoSchedulerExecutor() }) |view| {
        defer view.deinit();
        try t.expectEqual(ts, view.scheduler().asTest().?);
    }
    const second = ForegroundExecutor.fromLocal(ts.foreground());
    defer second.deinit();
    const other = second.backgroundExecutor();
    defer other.deinit();
    try t.expect(bg.isTest() and bg.isMainThread());
    try t.expectEqual(4, bg.numCpus());
    ts.setNumCpus(8);
    try t.expectEqual(8, other.numCpus());
    ts.setNumCpus(0);
    try t.expectEqual(4, bg.numCpus());
    const clock = bg.clock();
    defer clock.deinit();
    ts.clock().setUtcNow(.zero);
    const start = clock.now();
    var immediate = try bg.timer(.zero);
    defer immediate.deinit();
    try t.expect(immediate.poll(.noop) == .ready and !ts.hasPendingTasks());
    var timer = try bg.timer(.fromSeconds(10));
    defer timer.deinit();
    try t.expectEqual(s.TestScheduler.Counts{}, ts.pendingTaskCounts());
    try t.expect(timer.poll(.noop) == .pending);
    try t.expect(ts.advanceClockToNextTimer());
    try t.expect(try ts.tick());
    try t.expect(timer.poll(.noop) == .ready and !ts.hasPendingTasks());
    try t.expectEqual(10, start.durationTo(bg.now()).toSeconds());
    try t.expectEqual(10, bg.utcNow().toSeconds());
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("BackgroundExecutor { .. }", try std.fmt.bufPrint(&buf, "{f}", .{bg}));
}

test "blocked foreground sessions exclude their own idle tasks and background polls simulate a worker" {
    const Where = struct {
        bg: BackgroundExecutor,
        pub const Output = bool;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(bool) {
            return .{ .ready = self.bg.isMainThread() };
        }
    };
    var runtime = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const first = ForegroundExecutor.fromLocal(ts.foreground());
    defer first.deinit();
    const second = ForegroundExecutor.fromLocal(ts.foreground());
    defer second.deinit();
    const bg = first.backgroundExecutor();
    defer bg.deinit();
    var pending = try first.spawnWhenIdle(null, Value{});
    defer pending.deinit();
    var other = try second.spawnWhenIdle(.fromSeconds(1), Value{});
    defer other.deinit();
    try t.expectEqual(42, try first.blockOn(&other));
    try t.expect(!pending.isReady());
    try t.expectEqual(null, first.idleTimeRemaining());
    try t.expectEqual(42, try second.blockOn(&pending));
    var where = try bg.spawn(Where{ .bg = bg });
    defer where.deinit();
    try t.expect(!try first.blockOn(&where));
    try t.expect(bg.isMainThread());
    var job = try bg.spawnBlocking(Value{});
    defer job.deinit();
    try t.expectEqual(42, try first.blockOn(&job));
    var slow = try bg.spawnWithPriority(.low, s.Yield{ .remaining = 2 });
    defer slow.deinit();
    ts.setTimeoutTicks(.{ .min = 0, .max = 0 });
    try t.expectEqual(null, try first.blockWithTimeout(.zero, &slow));
    try first.blockOn(&slow);
}

test "randomized session interleavings preserve foreground FIFO irrespective of priorities and drain detached captures" {
    const Step = struct {
        index: usize,
        next: *usize,
        pub const Output = void;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            if (self.index != self.next.*) return .{ .failed = error.OutOfOrder };
            self.next.* += 1;
            return .{ .ready = {} };
        }
    };
    const Held = struct {
        timer: Timer,
        released: *usize,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            return self.timer.poll(w);
        }
        pub fn deinit(self: *@This()) void {
            self.released.* += 1;
            self.timer.deinit();
        }
    };
    for (0..32) |seed| {
        var rt = try s.TestRuntime.init(t.allocator, t.io, .withSeed(seed));
        defer rt.deinit();
        const ts = rt.scheduler();
        var next = [_]usize{ 0, 0 };
        var released: usize = 0;
        var rng = std.Random.DefaultPrng.init(seed);
        for (&next) |*index| {
            const fg = ForegroundExecutor.fromLocal(ts.foreground());
            defer fg.deinit();
            const bg = fg.backgroundExecutor();
            defer bg.deinit();
            for (0..16) |i| {
                var task = try fg.spawnWithPriority(rng.random().enumValue(Priority), Step{ .index = i, .next = index });
                task.detach();
            }
            var held = try bg.spawn(Held{ .timer = try bg.timer(.fromSeconds(60)), .released = &released });
            held.detach();
        }
        try ts.run();
        try t.expectEqual([_]usize{ 16, 16 }, next);
        try t.expectEqual(0, released);
        try rt.finish();
        try t.expectEqual(2, released);
    }
}

test "send handle submits on a foreign thread after the original session handle is released" {
    const Worker = struct {
        send: SendForegroundExecutor,
        task: ?Task(Thread.Id) = null,
        pub const Output = Thread.Id;
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(Output) {
            return .{ .ready = Thread.getCurrentId() };
        }
        fn submit(self: *@This()) void {
            self.task = self.send.spawn(self.*) catch unreachable;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{ .allow_parking = true });
    defer rt.deinit();
    const fg = ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    const send = fg.toSend();
    var worker: Worker = .{ .send = send.clone() };
    defer worker.send.deinit();
    send.deinit();
    fg.deinit();
    (try Thread.spawn(.{}, Worker.submit, .{&worker})).join();
    defer worker.task.?.deinit();
    try rt.scheduler().run();
    try t.expectEqual(Thread.getCurrentId(), worker.task.?.poll(.noop).ready);
    try rt.finish();
}

test "simulated dedicated factory receives its own session" {
    const Factory = struct {
        pub const Future = struct {
            local: s.LocalExecutor,
            pub const Output = s.SessionId;
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
                if (!self.local.isTest()) return .{ .failed = error.NotSimulated };
                return .{ .ready = self.local.sessionId() };
            }
        };
        pub fn start(_: *@This(), local: s.LocalExecutor) Future {
            return .{ .local = local };
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var root = try bg.spawnDedicatedWithPriority(.high, Factory{});
    defer root.deinit();
    var second = try bg.spawnDedicated(Factory{});
    defer second.deinit();
    const dedicated = try bg.dedicatedExecutor();
    defer dedicated.deinit();
    const id = try fg.blockOn(&root);
    try t.expect(id != fg.inner.sessionId() and id != dedicated.session_id);
    try t.expect(id != try fg.blockOn(&second));
}

test "detached Result observers log once on the foreground with caller and optional trace, and release success" {
    const Owned = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const App = struct {
        fg: ForegroundExecutor,
        reports: usize = 0,
        traced: usize = 0,
        expected_line: u32,
        pub fn foregroundExecutor(self: *@This()) ForegroundExecutor {
            return self.fg.clone();
        }
        pub fn taskErrorLogger(self: *@This()) TaskErrorLogger {
            return .{ .context = self, .log = log };
        }
        fn log(ctx: ?*anyopaque, err: anyerror, location: SourceLocation, trace: ?std.debug.StackTrace) void {
            const app: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(app.fg.scheduler().isMainThread());
            std.debug.assert(location.line == app.expected_line and err == error.Demo);
            app.reports += 1;
            if (trace != null) app.traced += 1;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const location = @src();
    var app: App = .{ .fg = .fromLocal(rt.scheduler().foreground()), .expected_line = location.line };
    defer app.fg.deinit();
    var drops: usize = 0;
    const Result = error{Demo}!Owned;
    var success = Task(Result).ready(Owned{ .drops = &drops });
    try detachAndLogErr(&success, &app, location);
    var failure = Task(Result).ready(error.Demo);
    try detachAndLogErr(&failure, &app, location);
    var debug = Task(Result).ready(error.Demo);
    try detachAndLogErrWithBacktrace(&debug, &app, location);
    try t.expect(success == .consumed and failure == .consumed and debug == .consumed);
    try t.expectEqual(0, app.reports);
    try rt.scheduler().run();
    try t.expectEqual(2, app.reports);
    try t.expectEqual(1, app.traced);
    try t.expectEqual(1, drops);
    var unobserved = Task(Result).ready(Owned{ .drops = &drops });
    try detachAndLogErr(&unobserved, &app, location);
    rt.deinit();
    try t.expectEqual(2, drops);
}

test "a borrowed App executor observes pending error results and preserves ownership on spawn refusal" {
    const App = struct {
        fg: ForegroundExecutor,
        logged: bool = false,
        pub fn foregroundExecutor(self: *const @This()) *const ForegroundExecutor {
            return &self.fg;
        }
        pub fn taskErrorLogger(self: *@This()) TaskErrorLogger {
            return .{ .context = self, .log = log };
        }
        fn log(ctx: ?*anyopaque, err: anyerror, _: SourceLocation, _: ?std.debug.StackTrace) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(err == error.Rejected and !self.logged);
            self.logged = true;
        }
    };
    const Delayed = struct {
        yield: s.Yield = .{},
        pub const Output = error{Rejected}!void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(Output) {
            if (self.yield.poll(w) == .pending) return .pending;
            return .{ .ready = error.Rejected };
        }
    };
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var rt = try s.TestRuntime.init(failing.allocator(), t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    var app: App = .{ .fg = .fromLocal(ts.foreground()) };
    defer app.fg.deinit();
    const bg = app.fg.backgroundExecutor();
    defer bg.deinit();
    var task = try bg.spawn(Delayed{});
    defer task.deinit();
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, detachAndLogErr(&task, &app, @src()));
    try t.expect(task == .spawned);
    failing.fail_index = std.math.maxInt(usize);
    try detachAndLogErr(&task, &app, @src());
    try t.expect(task == .consumed);
    try t.expect(try ts.tick());
    try t.expect(!app.logged);
    try ts.run();
    try t.expect(app.logged);
}
