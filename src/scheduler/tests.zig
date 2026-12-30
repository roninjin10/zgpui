//! Inline Zig rewrite of crates/gpui_scheduler/src/tests.rs and the executor
//! tests in zed-industries/gpui, Apache-2.0. Includes native integration tests.

const std = @import("std");
const s = @import("../scheduler.zig");
const t = std.testing;
const a = t.allocator;
const io = t.io;
const expect = t.expect;
const eq = t.expectEqual;
const Thread = std.Thread;
const Atomic = std.atomic.Value;
const Waker = s.Waker;
const Poll = s.Poll;
const Task = s.Task;
const TestRuntime = s.TestRuntime;
const TestScheduler = s.TestScheduler;
const Duration = s.Duration;

const Value = struct {
    value: usize = 42,
    pub const Output = usize;
    pub fn poll(self: *@This(), _: Waker) Poll(usize) {
        return .{ .ready = self.value };
    }
};
const Never = struct {
    pub const Output = void;
    pub fn poll(_: *@This(), _: Waker) Poll(void) {
        return .pending;
    }
};

test "ready task, single consumption and fallible ready" {
    var task = Task(u32).ready(42);
    try expect(task.isReady());
    try eq(42, task.poll(.noop).ready);
    try eq(error.AlreadyConsumed, task.poll(.noop).failed);
    var second = s.FallibleTask(u32).ready(7);
    try eq(7, second.poll(.noop).ready.?);
    second.deinit();
}

test "background and foreground joins, main state and CPU overrides" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const fg = ts.foreground();
    defer fg.deinit();
    try expect(fg.isTest() and bg.isTest());
    try eq(ts, bg.scheduler().asTest().?);
    try eq(4, fg.scheduler().numCpus());
    ts.setNumCpus(8);
    try eq(8, ts.numCpusOverride().?);
    ts.setNumCpus(0);
    try eq(null, ts.numCpusOverride());
    var local = try fg.spawn(Value{});
    defer local.deinit();
    var remote = try bg.spawn(Value{ .value = 24 });
    defer remote.deinit();
    try expect(try ts.tickBackgroundOnly());
    try expect(!try ts.tickBackgroundOnly());
    try eq(24, try fg.blockOn(&remote));
    try eq(42, try fg.scheduler().blockOn(&local));
    try expect(!ts.hasPendingTasks());
    try rt.finish();
}

test "timer and yield block, timeout and retry" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const fg = ts.foreground();
    defer fg.deinit();
    const start = fg.now();
    var delayed = try bg.spawn(try bg.timer(.fromMilliseconds(100)));
    defer delayed.deinit();
    ts.setTimeoutTicks(.{ .min = 0, .max = 0 });
    try eq(null, try fg.blockWithTimeout(.fromMilliseconds(50), &delayed));
    try eq(start, fg.now());
    try ts.advanceClock(.fromMilliseconds(100));
    try fg.blockOn(&delayed);
    try eq(100, start.durationTo(bg.now()).toMilliseconds());
    var yields = try bg.spawn(s.Yield{ .remaining = 8 });
    defer yields.deinit();
    try fg.blockOn(&yields);
    try eq(100, start.durationTo(bg.now()).toMilliseconds());
}

const ThreadId = struct {
    pub const Output = Thread.Id;
    pub fn poll(_: *@This(), _: Waker) Poll(Output) {
        return .{ .ready = Thread.getCurrentId() };
    }
    pub fn run(_: *@This()) Output {
        return Thread.getCurrentId();
    }
};
test "native pool, blocking pool, timers, dedicated affinity and local pumping" {
    var rt = try s.NativeRuntime.init(a, io, .{ .workers = 2 });
    defer rt.deinit();
    const n = rt.scheduler();
    const fg = n.foreground();
    defer fg.deinit();
    const bg = n.background();
    defer bg.deinit();
    try expect(!bg.isTest() and n.isMainThread());
    var worker = try bg.spawn(ThreadId{});
    defer worker.deinit();
    try expect(try fg.blockOn(&worker) != Thread.getCurrentId());
    var blocking = try bg.spawnBlocking(ThreadId{});
    defer blocking.deinit();
    try expect(try fg.blockOn(&blocking) != Thread.getCurrentId());
    var never: Never = .{};
    try eq(null, try fg.blockWithTimeout(.zero, &never));
    var timer = try bg.timer(.fromMilliseconds(3));
    defer timer.deinit();
    try fg.blockOn(&timer);
    const d = try bg.dedicated().name("scheduler-test").priority(.utility).executor();
    defer d.deinit();
    var first = try d.spawn(ThreadId{});
    defer first.deinit();
    var second = try d.spawn(ThreadId{});
    defer second.deinit();
    const id = try fg.blockOn(&first);
    try expect(id != Thread.getCurrentId());
    try eq(id, try fg.blockOn(&second));
    var local = try fg.spawn(ThreadId{});
    defer local.deinit();
    try expect(try n.waitForWork(.zero));
    n.run();
    try eq(Thread.getCurrentId(), try fg.blockOn(&local));
}

const Log = struct {
    entries: [256]usize = undefined,
    len: usize = 0,
    fn add(self: *Log, id: usize) void {
        self.entries[self.len] = id;
        self.len += 1;
    }
    fn slice(self: *const Log) []const usize {
        return self.entries[0..self.len];
    }
};
const Record = struct {
    log: *Log,
    id: usize,
    pub const Output = void;
    pub fn poll(self: *@This(), _: Waker) Poll(void) {
        self.log.add(self.id);
        return .{ .ready = {} };
    }
    pub fn run(self: *@This()) void {
        self.log.add(self.id);
    }
};

fn ordering(seed: u64, randomized: bool) !Log {
    var rt = try TestRuntime.init(a, io, .{ .seed = seed, .randomize_order = randomized });
    defer rt.deinit();
    const ts = rt.scheduler();
    const first = ts.foreground();
    defer first.deinit();
    const second = ts.foreground();
    defer second.deinit();
    const bg = ts.background();
    defer bg.deinit();
    var log: Log = .{};
    for (0..30) |i| {
        const record: Record = .{ .log = &log, .id = i };
        var task = if (i < 10) try first.spawn(record) else if (i < 20) try second.spawn(record) else try bg.spawn(record);
        task.detach();
    }
    try eq(20, ts.pendingTaskCounts().foreground);
    try eq(10, ts.pendingTaskCounts().background);
    try ts.run();
    try eq(30, log.len);
    var expected = [_]usize{ 0, 10 };
    for (log.slice()) |id| {
        if (id >= 20) continue;
        try eq(expected[id / 10], id);
        expected[id / 10] += 1;
    }
    try eq(10, expected[0]);
    try eq(20, expected[1]);
    return log;
}

test "100 seeded replays preserve intra-session FIFO while interleaving sessions and background work" {
    const baseline = try ordering(0, false);
    for (baseline.slice(), 0..) |v, i| try eq(i, v);
    const first = try ordering(0, true);
    var different = false;
    for (0..100) |seed| {
        if (seed < 10) try t.expectEqualSlices(usize, baseline.slice(), (try ordering(seed, false)).slice());
        const trace = try ordering(seed, true);
        try t.expectEqualSlices(usize, trace.slice(), (try ordering(seed, true)).slice());
        different = different or !std.mem.eql(usize, first.slice(), trace.slice());
    }
    try expect(different);
}

test "priority weights, thread mappings and statistical preference over 100 seeds" {
    try eq(0, s.Priority.realtime_audio.weight());
    try eq(60, s.Priority.high.weight());
    try eq(30, s.Priority.medium.weight());
    try eq(10, s.Priority.low.weight());
    try eq(.high, s.ThreadPriority.fromPriority(.realtime_audio));
    try eq(.user_interactive, s.ThreadPriority.fromPriority(.high));
    try eq(.normal, s.ThreadPriority.fromPriority(.medium));
    try eq(.utility, s.ThreadPriority.fromPriority(.low));
    var high_first: usize = 0;
    for (0..100) |seed| {
        var rt = try TestRuntime.init(a, io, .withSeed(seed));
        defer rt.deinit();
        const ts = rt.scheduler();
        const bg = ts.background();
        defer bg.deinit();
        var log: Log = .{};
        for (0..6) |i| {
            var task = try bg.spawnWithPriority(if (i < 3) .low else .high, Record{ .id = i, .log = &log });
            task.detach();
        }
        try ts.run();
        var high: usize = 0;
        for (log.entries[0..3]) |v| high += @intFromBool(v >= 3);
        high_first += @intFromBool(high >= 2);
    }
    try expect(high_first > 50);
}

test "blocking excludes its own session and allows others to progress" {
    var progressed = false;
    for (0..1000) |seed| {
        var rt = try TestRuntime.init(a, io, .withSeed(seed));
        defer rt.deinit();
        const ts = rt.scheduler();
        const first = ts.foreground();
        defer first.deinit();
        const second = ts.foreground();
        defer second.deinit();
        var x = try first.spawn(Value{});
        defer x.deinit();
        var y = try second.spawn(Value{});
        defer y.deinit();
        var yields = ts.yieldRandom();
        try first.blockOn(&yields);
        try expect(!x.isReady());
        progressed = progressed or y.isReady();
        try ts.run();
        try expect(x.isReady() and y.isReady());
    }
    try expect(progressed);
}

test "random tick budgets both finish and time out without consuming the future" {
    var outcomes = [_]bool{ false, false };
    for (0..100) |seed| {
        var rt = try TestRuntime.init(a, io, .withSeed(seed));
        defer rt.deinit();
        const ts = rt.scheduler();
        const fg = ts.foreground();
        defer fg.deinit();
        const bg = ts.background();
        defer bg.deinit();
        var task = try bg.spawn(s.Yield{ .remaining = 10 });
        defer task.deinit();
        const result = try fg.blockWithTimeout(.fromMilliseconds(50), &task);
        outcomes[@intFromBool(result != null)] = true;
        if (result == null) try fg.blockOn(&task);
    }
    try expect(outcomes[0] and outcomes[1]);
}

test "once, many, arbitrary seed, RNG shared stream and probability boundaries" {
    const Case = struct {
        fn create(ts: *TestScheduler) !Task(usize) {
            const bg = ts.background();
            defer bg.deinit();
            return bg.spawn(Value{ .value = @intCast(ts.seed) });
        }
    };
    try eq(0, try TestScheduler.once(a, io, Case.create));
    try eq(42, try TestScheduler.withSeed(a, io, 42, Case.create));
    const results = try TestScheduler.many(a, io, 3, Case.create);
    defer a.free(results);
    for (results, 0..) |v, i| try eq(results[0] + i, v);
    var rt = try TestRuntime.init(a, io, .withSeed(7));
    defer rt.deinit();
    const shared = rt.scheduler().rng().clone();
    defer shared.deinit();
    var reference = s.SeededRng.init(7);
    for (0..100) |_| try eq(reference.random(u64), shared.random(u64));
    try expect(shared.randomBool(1) and !shared.randomBool(0));
    try expect(shared.randomRatio(5, 5) and !shared.randomRatio(0, 3));
    try eq(9, shared.randomRange(9, 9));
    for (0..100) |_| {
        const signed = shared.randomRangeAs(i16, -12, 4);
        try expect(signed >= -12 and signed <= 4);
        const real = shared.randomRangeAs(f32, -7, 3);
        try expect(real >= -7 and real < 3);
        const large = shared.randomRangeAs(u128, 10, 1 << 90);
        try expect(large >= 10 and large <= 1 << 90);
    }
    const float = shared.random(f64);
    try expect(float >= 0 and float < 1);
    const guard = shared.lock();
    defer guard.deinit();
    try expect(guard.value.range(7, 8) >= 7);
}

const Timed = struct {
    timer: s.Timer,
    ts: *TestScheduler,
    start: s.Instant,
    log: *Log,
    repeat: bool = false,
    pub const Output = void;
    pub fn poll(self: *@This(), w: Waker) Poll(void) {
        if (self.timer.poll(w) == .pending) return .pending;
        self.log.add(@intCast(self.start.durationTo(self.ts.clock().now()).toMilliseconds()));
        if (self.repeat) {
            self.repeat = false;
            self.timer.deinit();
            self.timer = self.ts.timer(.fromMilliseconds(10)) catch |err| return .{ .failed = err };
            return self.timer.poll(w);
        }
        return .{ .ready = {} };
    }
    pub fn deinit(self: *@This()) void {
        self.timer.deinit();
    }
};

test "unrepresentable timer and timeout stay in the future" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    const huge = std.Io.Duration.fromNanoseconds(1 << 90);
    var never = try fg.timer(huge);
    defer never.deinit();
    var soon = try fg.timer(.fromMilliseconds(1));
    defer soon.deinit();
    ts.forbidParking();
    try ts.advanceClock(.fromMilliseconds(1));
    try expect(try fg.blockWithTimeout(huge, &soon) != null);
    try expect(never.poll(.noop) == .pending);
    try expect(ts.advanceClockToNextTimer());
    try ts.run();
    try expect(never.poll(.noop) == .ready);
}

test "timer creation, zero and negative fast paths, stable batches, chained deadlines and UTC" {
    var rt = try TestRuntime.init(a, io, .{ .randomize_order = false });
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    const bg = ts.background();
    defer bg.deinit();
    try eq(1_751_414_398, bg.utcNow().toSeconds());
    const start = bg.now();
    ts.clock().setUtcNow(.zero);
    try eq(start, bg.now());
    var zero = try fg.timer(.zero);
    defer zero.deinit();
    var negative = try bg.timer(.fromSeconds(-1));
    defer negative.deinit();
    try expect(zero.poll(.noop) == .ready and negative.poll(.noop) == .ready);
    try expect(!ts.hasPendingTasks());
    var log: Log = .{};
    for ([_]i64{ 100, 50, 150, 100 }) |delay| {
        var task = try bg.spawn(Timed{ .timer = try bg.timer(.fromMilliseconds(delay)), .ts = ts, .start = start, .log = &log, .repeat = delay == 50 });
        task.detach();
    }
    try ts.run();
    try expect(ts.hasPendingTasks());
    try expect(ts.advanceClockToNextTimer());
    try expect(try ts.tickBackgroundOnly());
    try eq(0, log.len);
    try ts.advanceClock(.fromMilliseconds(75));
    try t.expectEqualSlices(usize, &.{ 50, 60, 100, 100 }, log.slice());
    try eq(125, bg.utcNow().toMilliseconds());
    try ts.runWithClockAdvancement();
    try t.expectEqualSlices(usize, &.{ 50, 60, 100, 100, 150 }, log.slice());
    try expect(!ts.advanceClockToNextTimer());
    var late = try fg.timer(.fromSeconds(2));
    defer late.deinit();
    ts.clock().advance(.fromSeconds(2));
    try ts.run();
    try expect(late.poll(.noop) == .ready);
}

test "dropping a timer sender completes and replacing a waiter releases the old waker" {
    var pair = try s.Timer.init(a, io);
    defer pair.timer.deinit();
    try expect(pair.timer.poll(.noop) == .pending);
    pair.sender.deinit();
    try expect(pair.timer.poll(.noop) == .ready);
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var timer = try bg.timer(.fromSeconds(60));
    defer timer.deinit();
    rt.deinit();
    try expect(timer.poll(.noop) == .ready);
    try eq(bg.now(), ts.clock().now());
}

test "forbidden parking, tick timeout and automatic timer advancement" {
    var rt = try TestRuntime.init(a, io, .{ .capture_pending_traces = true });
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    var never: Never = .{};
    try t.expectError(error.ParkingForbidden, fg.blockOn(&never));
    try eq(null, try fg.blockWithTimeout(.fromSeconds(2), &never));
    var timer = try fg.timer(.fromSeconds(120));
    defer timer.deinit();
    const start = fg.now();
    try fg.blockOn(&timer);
    try eq(120_000, start.durationTo(fg.now()).toMilliseconds());
    ts.allowParking();
    try expect(ts.parkingAllowed());
    ts.forbidParking();
    try expect(!ts.parkingAllowed());
    try t.expectError(error.InvalidTickRange, TestRuntime.init(a, io, .{ .timeout_ticks = .{ .min = 2, .max = 1 } }));
}

const Manual = struct {
    slots: [32]s.Runnable = undefined,
    info: [32]s.ScheduleInfo = undefined,
    start: usize = 0,
    end: usize = 0,
    refs: usize = 0,
    fn get(ctx: *anyopaque) *Manual {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        get(ctx).refs += 1;
    }
    fn release(ctx: *anyopaque) void {
        get(ctx).refs -= 1;
    }
    fn enqueue(ctx: *anyopaque, r: s.Runnable, info: s.ScheduleInfo) void {
        const self = get(ctx);
        self.slots[self.end] = r;
        self.info[self.end] = info;
        self.end += 1;
    }
    fn next(self: *Manual) s.Runnable {
        std.debug.assert(self.start < self.end);
        defer self.start += 1;
        return self.slots[self.start];
    }
    fn dispatch(self: *Manual) s.Schedule {
        return .{ .context = self, .enqueue = enqueue, .lifetime = .{ .retain = retain, .release = release } };
    }
    fn budget(_: *anyopaque) ?Duration {
        return .fromMilliseconds(5);
    }
};

test "idle policy follows each poll, custom local destinations bypass idle and preserve metadata" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    var queue: Manual = .{};
    var platform = ts.scheduler();
    var overrides = platform.vtable.*;
    overrides.as_test = null;
    overrides.enqueue = Manual.enqueue;
    overrides.idle_time_remaining = Manual.budget;
    platform.context = &queue;
    platform.lifetime = .{};
    platform.vtable = &overrides;
    const fg = s.LocalExecutor.forSession(platform, .init(9));
    defer fg.deinit();
    var task = try fg.spawnWhenIdle(.fromMilliseconds(100), s.Yield{});
    defer task.deinit();
    for (0..2) |i| {
        try eq(100, queue.info[i].policy.when_idle.?.toMilliseconds());
        try eq(i == 1, queue.info[i].woken_while_running);
        try eq(fg.sessionId(), queue.info[i].session_id.?);
        queue.next().run();
    }
    try eq(5, fg.scheduler().idleTimeRemaining().?.toMilliseconds());
    try expect(task.isReady());
    const custom = s.LocalExecutor.init(.init(7), ts.scheduler(), queue.dispatch());
    defer custom.deinit();
    var idle = try custom.spawnWhenIdle(null, s.Yield{});
    defer idle.deinit();
    queue.next().run();
    queue.next().run();
    try expect(queue.info[2].policy == .normal and queue.info[3].policy == .normal);
    var value = try custom.spawnAt(@src(), Value{});
    defer value.deinit();
    const entry = queue.next();
    try expect(entry.metadata().location.?.line != 0);
    entry.run();
    try eq(42, value.poll(.noop).ready);
    var override = try fg.spawnWithDispatch(Value{}, queue.dispatch());
    defer override.deinit();
    queue.next().run();
    try eq(42, override.poll(.noop).ready);
    try expect(!ts.hasPendingTasks());
}

const Probe = struct {
    slot: ?*?Waker = null,
    log: ?*Log = null,
    id: usize = 0,
    polls: ?*usize = null,
    dropped_on: ?*Thread.Id = null,
    inside: ?*bool = null,
    nested: ?Task(void) = null,
    executor: ?s.LocalExecutor = null,
    pub const Output = void;
    pub fn poll(self: *@This(), w: Waker) Poll(void) {
        if (self.polls) |count| count.* += 1;
        if (self.slot) |slot| {
            if (slot.*) |old| old.deinit();
            slot.* = w.clone();
        }
        return .pending;
    }
    pub fn deinit(self: *@This()) void {
        if (self.inside) |inside| std.debug.assert(!inside.*);
        if (self.log) |log| log.add(self.id);
        if (self.dropped_on) |id| id.* = Thread.getCurrentId();
        if (self.nested) |*task| task.deinit();
        if (self.executor) |local| local.deinit();
    }
};
fn wake(slot: *?Waker) void {
    const w = slot.*.?;
    slot.* = null;
    w.wake();
}
fn dropWake(slot: *?Waker) void {
    if (slot.*) |w| w.deinit();
    slot.* = null;
}

test "builder schedules once, coalesces repeated wakes and invalidates weak upgrades before stale clones drop" {
    var queue: Manual = .{};
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var polls: usize = 0;
    const pair = try s.RunnableBuilder.init(a, io).metadata(.init(io, @src())).spawn(Probe{ .slot = &slot, .polls = &polls }, queue.dispatch());
    var task = Task(void).fromAsyncTask(pair.task);
    defer task.deinit();
    const weak = pair.runnable.weakWaker();
    defer weak.deinit();
    const strong = pair.runnable.waker();
    defer strong.deinit();
    pair.runnable.schedule();
    queue.next().run();
    for (0..100) |_| strong.wakeByRef();
    try eq(2, queue.end);
    queue.next().run();
    try eq(2, polls);
    weak.cancel();
    try eq(3, queue.end);
    queue.next().run();
    try eq(null, weak.upgrade());
    try eq(0, queue.refs);
    try expect(task.poll(.noop) == .cancelled);
    wake(&slot);
    try eq(3, queue.end);
}

test "detached work without a wake source releases its captures and last waker drop requeues cleanup" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var log: Log = .{};
    var orphan = try fg.spawn(Probe{ .log = &log, .executor = fg.clone() });
    orphan.detach();
    var live = try fg.spawn(Probe{ .log = &log, .id = 1, .slot = &slot });
    live.detach();
    try ts.run();
    try eq(1, log.len);
    try expect(!ts.hasPendingTasks());
    dropWake(&slot);
    try eq(1, log.len);
    try ts.run();
    try t.expectEqualSlices(usize, &.{ 0, 1 }, log.slice());
}

test "dedicated submissions arrive individually, untrack on completion, and queued and parked cancellation is deferred" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const d = try s.DedicatedExecutor.init(bg);
    var first = try d.spawn(Value{ .value = 1 });
    defer first.deinit();
    var second = try d.spawn(Value{ .value = 2 });
    defer second.deinit();
    try eq(2, ts.pendingTaskCounts().foreground);
    try expect(try ts.tick());
    try eq(1, first.poll(.noop).ready);
    try expect(!second.isReady());
    var log: Log = .{};
    var slots: [2]?Waker = @splat(null);
    defer for (&slots) |*slot| dropWake(slot);
    var inside = false;
    var polls: usize = 0;
    var attached = try d.spawn(Probe{ .slot = &slots[0], .log = &log, .inside = &inside, .polls = &polls });
    defer attached.deinit();
    var detached = try d.spawn(Probe{ .slot = &slots[1], .log = &log, .inside = &inside, .polls = &polls });
    detached.detach();
    var cancelled = try d.spawn(Never{});
    cancelled.deinit();
    try ts.run();
    try eq(2, d.liveCount());
    var queued = try d.spawn(Probe{ .log = &log, .inside = &inside, .polls = &polls });
    var queued_detached = try d.spawn(Probe{ .log = &log, .inside = &inside, .polls = &polls });
    queued_detached.detach();
    try eq(4, d.liveCount());
    inside = true;
    d.deinit();
    for (&slots) |*slot| wake(slot);
    inside = false;
    try eq(0, log.len);
    try ts.run();
    try eq(2, polls);
    try eq(4, log.len);
    try eq(2, second.poll(.noop).ready);
    var q = queued.fallible();
    defer q.deinit();
    var p = attached.fallible();
    defer p.deinit();
    try eq(null, q.poll(.noop).ready);
    try eq(null, p.poll(.noop).ready);
}

test "custom dedicated dispatch survives executor drop and ends at cleanup before stale wakers" {
    var queue: Manual = .{};
    const d = try s.DedicatedExecutor.fromDispatch(a, io, .init(0), queue.dispatch());
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var task = try d.spawn(Probe{ .slot = &slot });
    queue.next().run();
    d.deinit();
    try eq(1, queue.refs);
    task.deinit();
    queue.next().run();
    try eq(0, queue.refs);
    wake(&slot);
    try eq(queue.start, queue.end);
}

const Failure = struct {
    pub const Output = void;
    pub fn poll(_: *@This(), _: Waker) Poll(void) {
        return .{ .failed = error.ExpectedFailure };
    }
};
fn Factory(comptime F: type) type {
    return struct {
        future: F,
        started: ?*bool = null,
        pub const Future = F;
        pub fn start(self: *@This(), _: s.LocalExecutor) F {
            if (self.started) |started| started.* = true;
            return self.future;
        }
    };
}

test "failed polls reach custom awaiters, simulated detached and unobserved work fail the loop and restore main context" {
    var queue: Manual = .{};
    const custom = try s.DedicatedExecutor.fromDispatch(a, io, .init(0), queue.dispatch());
    defer custom.deinit();
    var failed = try custom.spawn(Failure{});
    defer failed.deinit();
    var ok = try custom.spawn(Value{});
    defer ok.deinit();
    queue.next().run();
    queue.next().run();
    try eq(error.ExpectedFailure, failed.poll(.noop).failed);
    try eq(42, ok.poll(.noop).ready);
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const d = try bg.dedicated().executor();
    defer d.deinit();
    var task = try bg.spawn(Failure{});
    task.detach();
    try t.expectError(error.ExpectedFailure, ts.run());
    try expect(ts.isMainThread());
    var root = try bg.spawnDedicated(Factory(Failure){ .future = .{} });
    root.detach();
    try t.expectError(error.ExpectedFailure, ts.run());
    var submission = try d.spawn(Failure{});
    defer submission.deinit();
    try t.expectError(error.ExpectedFailure, ts.run());
    try eq(error.ExpectedFailure, submission.poll(.noop).failed);
    var detached = try d.spawn(Failure{});
    detached.detach();
    try t.expectError(error.ExpectedFailure, ts.run());
}

test "dedicated executor dropped inside its own task cancels after poll" {
    const Drop = struct {
        executor: s.DedicatedExecutor,
        events: *Log,
        pub const Output = void;
        pub fn poll(self: *@This(), _: Waker) Poll(void) {
            self.executor.deinit();
            self.events.add(1);
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.events.add(2);
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const d = try bg.dedicated().executor();
    var events: Log = .{};
    var task = try d.spawn(Drop{ .executor = d, .events = &events });
    defer task.deinit();
    try ts.run();
    try t.expectEqualSlices(usize, &.{ 1, 2 }, events.slice());
    try expect(task.poll(.noop) == .cancelled);
}

fn cancelOrder(dedicated: bool) !Log {
    var rt = try TestRuntime.init(a, io, .withSeed(7));
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const d = try bg.dedicated().executor();
    var slots: [50]?Waker = @splat(null);
    defer for (&slots) |*slot| dropWake(slot);
    var log: Log = .{};
    for (&slots, 0..) |*slot, i| {
        const probe: Probe = .{ .log = &log, .slot = slot, .id = i };
        var task = if (dedicated) try d.spawn(probe) else try bg.spawn(probe);
        task.detach();
    }
    try ts.run();
    for (&slots, 0..) |*slot, i| {
        if (i % 3 == 0) {
            if (dedicated) dropWake(slot) else wake(slot);
        }
    }
    try ts.run();
    d.deinit();
    if (dedicated) try ts.run();
    try rt.finish();
    try eq(50, log.len);
    return log;
}
test "dedicated cancellation and runtime teardown replay after re-parking and partial completion" {
    for ([_]bool{ true, false }) |d| {
        const first = try cancelOrder(d);
        const second = try cancelOrder(d);
        try t.expectEqualSlices(usize, first.slice(), second.slice());
    }
}

const ChildFactory = struct {
    trace: ?*Log = null,
    id: usize = 0,
    pub const Future = struct {
        factory: *ChildFactory,
        local: s.LocalExecutor,
        origin: Thread.Id,
        step: usize = 0,
        child: ?Task(Thread.Id) = null,
        pub const Output = Thread.Id;
        pub fn poll(self: *@This(), w: Waker) Poll(Output) {
            while (self.step < 3) {
                if (self.child == null) {
                    if (self.factory.trace) |log| log.add(self.factory.id * 100 + self.step);
                    self.child = self.local.spawnWhenIdle(null, ThreadId{}) catch |err| return .{ .failed = err };
                }
                switch (self.child.?.poll(w)) {
                    .ready => |id| if (id != self.origin) return .{ .failed = error.OffThread },
                    .pending => return .pending,
                    .cancelled => return .cancelled,
                    .failed => |err| return .{ .failed = err },
                }
                self.child = null;
                self.step += 1;
            }
            return .{ .ready = self.origin };
        }
        pub fn deinit(self: *@This()) void {
            if (self.child) |*child| child.deinit();
        }
    };
    pub fn start(self: *@This(), local: s.LocalExecutor) Future {
        return .{ .factory = self, .local = local, .origin = Thread.getCurrentId() };
    }
};
fn dedicatedTrace(seed: u64) !Log {
    var rt = try TestRuntime.init(a, io, .withSeed(seed));
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var log: Log = .{};
    var tasks: [4]Task(Thread.Id) = undefined;
    var len: usize = 0;
    defer for (tasks[0..len]) |*task| task.deinit();
    for (&tasks, 0..) |*task, i| {
        task.* = try bg.dedicated().name("named").priority(s.Priority.low).spawn(ChildFactory{ .id = i, .trace = &log });
        len += 1;
    }
    try eq(4, ts.pendingTaskCounts().foreground);
    for (&tasks) |*task| try eq(Thread.getCurrentId(), try ts.scheduler().blockOn(task));
    try eq(12, log.len);
    return log;
}
test "dedicated factories create thread-local children on the worker and simulated sessions replay interleaving" {
    var interleaved = false;
    for (0..20) |seed| {
        const log = try dedicatedTrace(seed);
        try t.expectEqualSlices(usize, log.slice(), (try dedicatedTrace(seed)).slice());
        for (log.slice()[1..], log.slice()[0 .. log.len - 1]) |v, prev| {
            if (prev / 100 != v / 100 and prev % 100 < 2) interleaved = true;
        }
    }
    try expect(interleaved);
    var rt = try s.NativeRuntime.init(a, io, .{ .workers = 1 });
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var task = try bg.spawnDedicatedWithPriority(.user_interactive, ChildFactory{});
    defer task.deinit();
    try expect(try bg.scheduler().blockOn(&task) != Thread.getCurrentId());
}

test "realtime stays simulated, detached child outlives root and pre-start cancellation skips the factory" {
    const SpawnChild = struct {
        log: *Log,
        pub const Future = Value;
        pub fn start(self: *@This(), local: s.LocalExecutor) Future {
            var child = local.spawn(Record{ .log = self.log, .id = 7 }) catch unreachable;
            child.detach();
            return .{};
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    const bg = ts.background();
    defer bg.deinit();
    var task = try bg.spawnWithPriority(.realtime_audio, ThreadId{});
    defer task.deinit();
    try eq(1, ts.pendingTaskCounts().foreground);
    try eq(0, ts.pendingTaskCounts().background);
    try eq(Thread.getCurrentId(), try fg.blockOn(&task));
    var log: Log = .{};
    var root = try fg.spawnDedicated(SpawnChild{ .log = &log });
    defer root.deinit();
    try expect(try ts.tick());
    try eq(42, root.poll(.noop).ready);
    try eq(0, log.len);
    try ts.run();
    try eq(7, log.entries[0]);
    var started = false;
    var cancelled = try bg.spawnDedicated(Factory(Value){ .future = .{}, .started = &started });
    cancelled.deinit();
    try ts.run();
    try expect(!started);
}

const Delayed = struct {
    body: ?s.ThreadBody = null,
    priority: s.ThreadPriority = .normal,
    named: bool = false,
    fn launch(ctx: *anyopaque, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) anyerror!void {
        const self: *Delayed = @ptrCast(@alignCast(ctx));
        self.priority = priority;
        self.named = std.mem.eql(u8, name, "deferred");
        self.body = body;
    }
    fn fail(_: *anyopaque, _: []const u8, _: s.ThreadPriority, _: s.ThreadBody) anyerror!void {
        return error.NoThread;
    }
};
test "a delayed backend can discard startup, skip cancelled work or reject launch" {
    var launcher: Delayed = .{};
    try t.expectError(error.NoThread, s.DedicatedExecutor.startThread(a, io, .init(3), .{}, .{ .context = &launcher, .launch = Delayed.fail }));
    for ([_]bool{ false, true }) |discard| {
        const d = try s.DedicatedExecutor.startThread(a, io, .init(3), .{ .name = "deferred", .priority = .high }, .{ .context = &launcher, .launch = Delayed.launch });
        try eq(.high, launcher.priority);
        try expect(launcher.named);
        var log: Log = .{};
        var task = try d.spawn(Record{ .id = 1, .log = &log });
        defer task.deinit();
        try expect(!task.isReady());
        if (discard) {
            launcher.body.?.deinit();
            d.deinit();
        } else {
            d.deinit();
            launcher.body.?.run();
        }
        try eq(0, log.len);
        try expect(task.poll(.noop) == .cancelled);
    }
}

const Gate = struct {
    entered: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    thread: Thread.Id = undefined,
    dropped: ?Thread.Id = null,
    const Wait = struct {
        gate: *Gate,
        pub const Output = void;
        pub fn poll(self: *@This(), _: Waker) Poll(void) {
            self.gate.thread = Thread.getCurrentId();
            self.gate.entered.set(io);
            self.gate.proceed.waitUncancelable(io);
            return .{ .ready = {} };
        }
        pub fn deinit(self: *@This()) void {
            self.gate.dropped = Thread.getCurrentId();
        }
    };
};

test "native dedicated cancellation during active poll drops on-worker and prevents the queue behind it" {
    var rt = try s.NativeRuntime.init(a, io, .{ .workers = 1 });
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    const d = try bg.dedicated().executor();
    var gate: Gate = .{};
    defer gate.proceed.set(io);
    var active = try d.spawn(Gate.Wait{ .gate = &gate });
    defer active.deinit();
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    var log: Log = .{};
    var queued = try d.spawn(Record{ .log = &log, .id = 1 });
    defer queued.deinit();
    d.deinit();
    gate.proceed.set(io);
    var first = active.fallible();
    defer first.deinit();
    var second = queued.fallible();
    defer second.deinit();
    try eq(null, try bg.scheduler().blockOn(&first));
    try eq(null, try bg.scheduler().blockOn(&second));
    try eq(gate.thread, gate.dropped.?);
    try expect(gate.thread != Thread.getCurrentId());
    try eq(0, log.len);
}

test "native dedicated parked cleanup runs on the worker, stale wakers retain no queue" {
    var rt = try s.NativeRuntime.init(a, io, .{ .workers = 1 });
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    const d = try bg.dedicated().executor();
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var dropped: Thread.Id = undefined;
    var parked = try d.spawn(Probe{ .slot = &slot, .dropped_on = &dropped });
    parked.detach();
    var marker = try d.spawn(ThreadId{});
    defer marker.deinit();
    const id = try bg.scheduler().blockOn(&marker);
    d.deinit();
    rt.deinit();
    try eq(id, dropped);
    wake(&slot);
    try t.expectError(error.SchedulerClosed, bg.dedicated().executor());
}

const Capture = struct {
    slot: *?Waker,
    pub const Output = void;
    pub fn poll(self: *@This(), w: Waker) Poll(void) {
        self.slot.* = w.clone();
        return .{ .ready = {} };
    }
};
test "foreign wake, foreign drop and scheduling are detected at finish, parking exempts later activity" {
    for (0..4) |operation| {
        var rt = try TestRuntime.init(a, io, .{ .capture_pending_traces = true });
        defer rt.deinit();
        const ts = rt.scheduler();
        const fg = ts.foreground();
        defer fg.deinit();
        var slot: ?Waker = null;
        defer dropWake(&slot);
        var capture = Capture{ .slot = &slot };
        try fg.blockOn(&capture);
        if (operation == 3) {
            ts.allowParking();
            ts.forbidParking();
        }
        if (operation == 2) {
            const bg = ts.background();
            defer bg.deinit();
            const work = struct {
                fn run(exec: s.BackgroundExecutor) void {
                    var task = exec.spawn(Value{}) catch unreachable;
                    task.detach();
                }
            };
            (try Thread.spawn(.{}, work.run, .{bg})).join();
            dropWake(&slot);
        } else if (operation == 1) {
            (try Thread.spawn(.{}, dropWake, .{&slot})).join();
        } else (try Thread.spawn(.{}, wake, .{&slot})).join();
        if (operation == 3) try rt.finish() else try t.expectError(error.NonDeterministic, rt.finish());
    }
}

test "off-thread producer wakes a parked block and elapsed time advances the clock" {
    const External = struct {
        event: std.Io.Event = .unset,
        done: Atomic(bool) = .init(false),
        slot: ?Waker = null,
        pub const Output = void;
        pub fn poll(self: *@This(), w: Waker) Poll(void) {
            if (self.done.load(.acquire)) return .{ .ready = {} };
            if (!self.event.isSet()) {
                self.slot = w.clone();
                self.event.set(io);
            }
            return .pending;
        }
        fn run(self: *@This()) void {
            self.event.waitUncancelable(io);
            io.sleep(.fromMilliseconds(5), .awake) catch unreachable;
            self.done.store(true, .release);
            wake(&self.slot);
        }
    };
    var rt = try TestRuntime.init(a, io, .{ .allow_parking = true });
    defer rt.deinit();
    const ts = rt.scheduler();
    var external: External = .{};
    const thread = try Thread.spawn(.{}, External.run, .{&external});
    try ts.scheduler().blockOn(&external);
    thread.join();
    const start = ts.clock().now();
    var never: Never = .{};
    ts.setTimeoutTicks(.{ .min = 1000, .max = 1000 });
    try eq(null, try ts.scheduler().blockWithTimeout(null, .fromMilliseconds(5), &never));
    try expect(start.durationTo(ts.clock().now()).nanoseconds > 0);
    try rt.finish();
}

test "blocking work runs deterministically by default, cancellation skips work, pool opt-in is reversible" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const fg = ts.foreground();
    defer fg.deinit();
    var log: Log = .{};
    var cancelled = try bg.spawnBlocking(Record{ .id = 0, .log = &log });
    cancelled.deinit();
    var first = try bg.spawnBlocking(ThreadId{});
    defer first.deinit();
    try eq(Thread.getCurrentId(), try fg.blockOn(&first));
    try eq(0, log.len);
    ts.allowBlockingThreads();
    var worker = try bg.spawnBlocking(ThreadId{});
    defer worker.deinit();
    ts.forbidBlockingThreads();
    try expect(try fg.blockOn(&worker) != Thread.getCurrentId());
    var local = try bg.spawnBlocking(ThreadId{});
    defer local.deinit();
    try eq(Thread.getCurrentId(), try fg.blockOn(&local));
    try rt.finish();
    ts.joinBlocking();
}

test "zero-budget timed blocks race 2000 off-thread submissions without lock inversion" {
    const Worker = struct {
        done: Atomic(bool) = .init(false),
        fn run(self: *@This(), bg: s.BackgroundExecutor) void {
            for (0..2000) |_| {
                var task = bg.spawn(Value{}) catch unreachable;
                task.detach();
            }
            self.done.store(true, .release);
        }
    };
    var rt = try TestRuntime.init(a, io, .{ .allow_parking = true, .timeout_ticks = .{ .min = 0, .max = 0 } });
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    const fg = ts.foreground();
    defer fg.deinit();
    var worker: Worker = .{};
    const thread = try Thread.spawn(.{}, Worker.run, .{ &worker, bg });
    var pending: Never = .{};
    while (!worker.done.load(.acquire)) try eq(null, try fg.blockWithTimeout(.zero, &pending));
    thread.join();
    try eq(2000, ts.pendingTaskCounts().background);
    try ts.run();
    try rt.finish();
}

test "SendLocalExecutor keeps its destination across worker submission, worker wake and original executor drop" {
    const Worker = struct {
        exec: s.SendLocalExecutor,
        task: ?Task(void) = null,
        slot: ?Waker = null,
        polls: usize = 0,
        origin: Thread.Id,
        const Owner = @This();
        const Local = struct {
            worker: *Owner,
            pub const Output = void;
            pub fn poll(self: *@This(), w: Waker) Poll(void) {
                const worker = self.worker;
                if (Thread.getCurrentId() != worker.origin) return .{ .failed = error.WrongThread };
                worker.polls += 1;
                if (worker.polls == 1) {
                    worker.slot = w.clone();
                    return .pending;
                }
                return .{ .ready = {} };
            }
        };
        fn submit(self: *@This()) void {
            self.task = self.exec.spawn(Local{ .worker = self }) catch unreachable;
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    ts.allowParking();
    const local = ts.foreground();
    const send = local.toSend();
    var worker = Worker{ .exec = send.clone(), .origin = Thread.getCurrentId() };
    defer worker.exec.deinit();
    send.deinit();
    local.deinit();
    (try Thread.spawn(.{}, Worker.submit, .{&worker})).join();
    defer worker.task.?.deinit();
    try ts.run();
    try eq(1, worker.polls);
    (try Thread.spawn(.{}, wake, .{&worker.slot})).join();
    try ts.run();
    try eq(2, worker.polls);
    try expect(worker.task.?.poll(.noop) == .ready);
    try rt.finish();
    try expect(!ts.hasPendingTasks());
}

const Outer = enum { foreground, send_local, background, blocking, root, dedicated };
const all_outer = [_]Outer{ .foreground, .send_local, .background, .blocking, .root, .dedicated };
const ProbeFactory = struct {
    pending: ?Probe,
    pub const Future = Probe;
    pub fn start(self: *@This(), _: s.LocalExecutor) Probe {
        defer self.pending = null;
        return self.pending.?;
    }
    pub fn deinit(self: *@This()) void {
        if (self.pending) |*probe| probe.deinit();
    }
};
const SubmitBlocking = struct {
    pending: ?Probe,
    background: s.BackgroundExecutor,
    pub const Output = void;
    pub fn run(self: *@This()) void {
        var task = self.background.spawn(self.pending.?) catch unreachable;
        self.pending = null;
        task.detach();
    }
    pub fn deinit(self: *@This()) void {
        if (self.pending) |*probe| probe.deinit();
        self.background.deinit();
    }
};
fn submitProbe(ts: *TestScheduler, outer: Outer, probe: Probe) !?s.DedicatedExecutor {
    const fg = ts.foreground();
    defer fg.deinit();
    const bg = ts.background();
    defer bg.deinit();
    var dedicated: ?s.DedicatedExecutor = null;
    errdefer if (dedicated) |d| d.deinit();
    var task = switch (outer) {
        .foreground => try fg.spawn(probe),
        .send_local => blk: {
            const send = fg.toSend();
            defer send.deinit();
            break :blk try send.spawn(probe);
        },
        .background => try bg.spawn(probe),
        .blocking => blk: {
            const clone = bg.clone();
            errdefer clone.deinit();
            break :blk try bg.spawnBlocking(SubmitBlocking{ .pending = probe, .background = clone });
        },
        .root => try bg.spawnDedicated(ProbeFactory{ .pending = probe }),
        .dedicated => blk: {
            dedicated = try bg.dedicated().executor();
            break :blk try dedicated.?.spawn(probe);
        },
    };
    task.detach();
    return dedicated;
}

test "teardown reclaims nested local tasks across six destinations before late same- or foreign-thread wakes" {
    for (all_outer) |outer| {
        for ([_]bool{ false, true }) |foreign| {
            var rt = try TestRuntime.init(a, io, .{});
            defer rt.deinit();
            const ts = rt.scheduler();
            const fg = ts.foreground();
            defer fg.deinit();
            var log: Log = .{};
            var drops: [2]Thread.Id = undefined;
            var slot: ?Waker = null;
            defer dropWake(&slot);
            const nested = try fg.spawn(Probe{ .id = 0, .log = &log, .executor = fg.clone(), .dropped_on = &drops[0] });
            const d = try submitProbe(ts, outer, .{ .id = 1, .log = &log, .nested = nested, .slot = &slot, .dropped_on = &drops[1] });
            try ts.run();
            try eq(0, log.len);
            try rt.finish();
            if (d) |executor| executor.deinit();
            try eq(2, log.len);
            for (drops) |id| try eq(Thread.getCurrentId(), id);
            if (foreign) (try Thread.spawn(.{}, wake, .{&slot})).join() else wake(&slot);
            try eq(2, log.len);
            try expect(!ts.hasPendingTasks());
        }
    }
}

test "work submitted after shutdown or by reentrant destructors is cancelled without polling on every destination" {
    const SpawnOnDrop = struct {
        ts: *TestScheduler,
        outer: Outer,
        log: *Log,
        polls: *usize,
        pub const Output = void;
        pub fn poll(_: *@This(), _: Waker) Poll(void) {
            unreachable;
        }
        pub fn deinit(self: *@This()) void {
            const d = submitProbe(self.ts, self.outer, .{ .log = self.log, .polls = self.polls }) catch unreachable;
            defer if (d) |exec| exec.deinit();
            self.ts.run() catch unreachable;
        }
    };
    for (all_outer) |outer| {
        for ([_]bool{ false, true }) |workers| {
            var rt = try TestRuntime.init(a, io, .{});
            defer rt.deinit();
            const ts = rt.scheduler();
            const bg = ts.background();
            defer bg.deinit();
            if (workers) ts.allowBlockingThreads();
            var polls: usize = 0;
            var log: Log = .{};
            var first = try bg.spawn(SpawnOnDrop{ .ts = ts, .outer = outer, .log = &log, .polls = &polls });
            first.detach();
            rt.deinit();
            try eq(1, log.len);
            const d = try submitProbe(ts, outer, .{ .log = &log, .polls = &polls });
            defer if (d) |exec| exec.deinit();
            try ts.run();
            try eq(2, log.len);
            try eq(0, polls);
            try expect(!ts.hasPendingTasks());
        }
    }
}

test "teardown keeps draining chains of destructors and defers cleanup beyond a producer wake" {
    const Chain = struct {
        bg: s.BackgroundExecutor,
        slot: *?Waker,
        inside: *bool,
        log: *Log,
        remaining: usize,
        pub const Output = void;
        pub fn poll(_: *@This(), _: Waker) Poll(void) {
            unreachable;
        }
        pub fn deinit(self: *@This()) void {
            self.log.add(self.remaining);
            if (self.remaining == 0) return;
            if (self.slot.* != null) {
                self.inside.* = true;
                wake(self.slot);
                self.inside.* = false;
            }
            var next = self.*;
            next.remaining -= 1;
            var task = self.bg.spawn(next) catch unreachable;
            task.detach();
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var inside = false;
    var log: Log = .{};
    var first = try bg.spawn(Probe{ .id = 100, .slot = &slot, .inside = &inside, .log = &log });
    first.detach();
    try ts.run();
    var chain = try bg.spawn(Chain{ .bg = bg, .slot = &slot, .inside = &inside, .log = &log, .remaining = 30 });
    chain.detach();
    rt.deinit();
    try eq(32, log.len);
    try expect(!ts.hasPendingTasks());
}

test "dropping runtime inside a poll reclaims other work then cancels the current pending task" {
    const DropRuntime = struct {
        rt: *TestRuntime,
        log: *Log,
        slot: *?Waker,
        pub const Output = void;
        pub fn poll(self: *@This(), w: Waker) Poll(void) {
            self.rt.deinit();
            std.debug.assert(self.log.len == 1);
            self.slot.* = w.clone();
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.log.add(1);
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    var log: Log = .{};
    var first = try fg.spawn(Probe{ .log = &log });
    defer first.deinit();
    try ts.run();
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var current = try fg.spawn(DropRuntime{ .rt = &rt, .log = &log, .slot = &slot });
    current.detach();
    try ts.run();
    try eq(2, log.len);
    var fallible = first.fallible();
    defer fallible.deinit();
    try eq(null, fallible.poll(.noop).ready);
    wake(&slot);
}

test "100 parked tasks interleaved with finished ones are reclaimed while other handles outlive the runtime" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    const clock = ts.scheduler().clock().clone();
    defer clock.deinit();
    var slots: [100]?Waker = @splat(null);
    defer for (&slots) |*slot| dropWake(slot);
    var log: Log = .{};
    for (&slots) |*slot| {
        var finished = try bg.spawn(Value{});
        finished.detach();
        var parked = try bg.spawn(Probe{ .log = &log, .slot = slot });
        parked.detach();
        try ts.run();
    }
    try eq(0, log.len);
    rt.deinit();
    try eq(100, log.len);
    (try Thread.spawn(.{}, s.BackgroundExecutor.deinit, .{bg})).join();
    try eq(1_751_414_398, clock.utcNow().toSeconds());
}

test "foreign wake racing teardown never destroys a local future on the producer thread" {
    for (0..64) |i| {
        var rt = try TestRuntime.init(a, io, .withSeed(i));
        defer rt.deinit();
        const ts = rt.scheduler();
        ts.allowParking();
        const fg = ts.foreground();
        defer fg.deinit();
        var slot: ?Waker = null;
        var dropped: Thread.Id = undefined;
        var task = try fg.spawn(Probe{ .slot = &slot, .dropped_on = &dropped });
        task.detach();
        try ts.run();
        const producer = try Thread.spawn(.{}, Waker.wake, .{slot.?});
        rt.deinit();
        producer.join();
        try eq(Thread.getCurrentId(), dropped);
    }
}

test "raw local submission after close remains stranded on a foreign thread until reclaimed on its owner" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    var queue: Manual = .{};
    const fg = s.LocalExecutor.init(.init(5), ts.scheduler(), queue.dispatch());
    defer fg.deinit();
    var log: Log = .{};
    var task = try fg.spawn(Probe{ .log = &log });
    task.detach();
    const stranded = queue.next();
    rt.deinit();
    (try Thread.spawn(.{}, s.Scheduler.scheduleLocal, .{ ts.scheduler(), fg.sessionId(), stranded, s.LocalDispatch.normal })).join();
    try eq(0, log.len);
    stranded.deinit();
    try eq(1, log.len);
}

fn deterministicAllocations(allocator: std.mem.Allocator) !void {
    var rt = try TestRuntime.init(allocator, io, .{ .capture_pending_traces = false });
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    const bg = ts.background();
    defer bg.deinit();
    var timer = try fg.timer(.fromSeconds(1));
    defer timer.deinit();
    const d = try bg.dedicated().executor();
    defer d.deinit();
    var first = try d.spawn(s.Yield{});
    defer first.deinit();
    var root = try fg.spawnDedicated(Factory(Value){ .future = .{} });
    defer root.deinit();
    var local = try fg.spawn(Value{});
    defer local.deinit();
    var remote = try bg.spawnAt(@src(), Value{});
    defer remote.deinit();
    try fg.blockOn(&timer);
    try ts.run();
    try eq(42, try fg.blockOn(&root));
}
fn nativeAllocations(allocator: std.mem.Allocator) !void {
    var rt = try s.NativeRuntime.init(allocator, io, .{ .workers = 1 });
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    const d = try bg.dedicated().name("allocation-test").executor();
    d.deinit();
}
test "all deterministic runtime, task, block, timer and dedicated startup allocation failures unwind" {
    try t.checkAllAllocationFailures(a, deterministicAllocations, .{});
    try t.checkAllAllocationFailures(a, nativeAllocations, .{});
}

test "failed spawn leaves captures with the caller and never retains the custom queue" {
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    var queue: Manual = .{};
    var log: Log = .{};
    var future = Probe{ .log = &log };
    const builder = s.RunnableBuilder.init(failing.allocator(), io);
    try t.expectError(error.OutOfMemory, builder.spawn(future, queue.dispatch()));
    try eq(0, log.len);
    try eq(0, queue.refs);
    future.deinit();
    try eq(1, log.len);
}

test "owned outputs transfer exactly once or are cleaned up when detached, dropped or cancelled in a poll" {
    const Owned = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Produce = struct {
        drops: *usize,
        cancel: ?*Task(Owned) = null,
        pub const Output = Owned;
        pub fn poll(self: *@This(), _: Waker) Poll(Owned) {
            if (self.cancel) |task| task.cancel();
            return .{ .ready = .{ .drops = self.drops } };
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var drops: usize = 0;
    var ready = Task(Owned).ready(.{ .drops = &drops });
    ready.detach();
    var detached = try bg.spawn(Produce{ .drops = &drops });
    detached.detach();
    var unclaimed = try bg.spawn(Produce{ .drops = &drops });
    var claimed = try bg.spawn(Produce{ .drops = &drops });
    var cancelled: Task(Owned) = undefined;
    cancelled = try bg.spawn(Produce{ .drops = &drops, .cancel = &cancelled });
    try ts.run();
    try eq(3, drops);
    cancelled.deinit();
    unclaimed.deinit();
    var output = claimed.poll(.noop).ready;
    claimed.deinit();
    try eq(4, drops);
    output.deinit();
    try eq(5, drops);
}

test "background poll observes worker context and wakes a local waiter through a timer sender" {
    const Signal = struct {
        ts: *TestScheduler,
        sender: s.Timer.Sender,
        pub const Output = bool;
        pub fn poll(self: *@This(), _: Waker) Poll(bool) {
            self.sender.signal();
            return .{ .ready = self.ts.isMainThread() };
        }
    };
    var rt = try TestRuntime.init(a, io, .{ .randomize_order = false });
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    const bg = ts.background();
    defer bg.deinit();
    const pair = try s.Timer.init(a, io);
    var local = try fg.spawn(pair.timer);
    defer local.deinit();
    var signal = try bg.spawn(Signal{ .ts = ts, .sender = pair.sender });
    defer signal.deinit();
    try expect(try ts.tick());
    try expect(!local.isReady());
    try expect(try ts.tickBackgroundOnly());
    try expect(!signal.poll(.noop).ready);
    try expect(ts.isMainThread());
    try ts.run();
    try expect(local.poll(.noop) == .ready);
}

test "native shutdown cancels parked local and background futures, resolves timers and preserves handles" {
    var rt = try s.NativeRuntime.init(a, io, .{ .workers = 1 });
    defer rt.deinit();
    const n = rt.scheduler();
    const fg = n.foreground();
    defer fg.deinit();
    const bg = n.background();
    defer bg.deinit();
    var slots: [2]?Waker = @splat(null);
    defer for (&slots) |*slot| dropWake(slot);
    var local = try fg.spawn(Probe{ .slot = &slots[0] });
    defer local.deinit();
    var remote = try bg.spawn(Probe{ .slot = &slots[1] });
    defer remote.deinit();
    var marker = try bg.spawn(Value{});
    defer marker.deinit();
    _ = try fg.blockOn(&marker);
    n.run();
    try expect(slots[0] != null and slots[1] != null);
    var timer = try fg.timer(.fromSeconds(120));
    defer timer.deinit();
    rt.deinit();
    try expect(local.poll(.noop) == .cancelled and remote.poll(.noop) == .cancelled);
    try expect(timer.poll(.noop) == .ready);
    for (&slots) |*slot| wake(slot);
    var rejected = try bg.spawn(Value{});
    defer rejected.deinit();
    try t.expectError(error.TaskCancelled, fg.blockOn(&rejected));
}

test "worker can schedule follow-up background work while deterministic blocking is enabled" {
    const Spawn = struct {
        bg: s.BackgroundExecutor,
        pub const Output = Task(usize);
        pub fn run(self: *@This()) Output {
            return self.bg.spawn(Value{}) catch unreachable;
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    ts.allowBlockingThreads();
    var worker = try bg.spawnBlocking(Spawn{ .bg = bg });
    defer worker.deinit();
    var followup = try ts.scheduler().blockOn(&worker);
    defer followup.deinit();
    try eq(42, try ts.scheduler().blockOn(&followup));
    try rt.finish();
    ts.joinBlocking();
}

test "owner affinity is enforced for session creation, stepping and blocking" {
    const Worker = struct {
        fn check(ts: *TestScheduler, passed: *bool) void {
            if (ts.isMainThread()) return;
            t.expectError(error.WrongThread, ts.tryForeground()) catch return;
            t.expectError(error.WrongThread, ts.run()) catch return;
            var ready: Value = .{};
            t.expectError(error.WrongThread, ts.scheduler().blockOn(&ready)) catch return;
            passed.* = true;
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    var passed = false;
    (try Thread.spawn(.{}, Worker.check, .{ rt.scheduler(), &passed })).join();
    try expect(passed);
    try rt.finish();
}

test "runtime shutdown does not wait for a started blocking closure that depends on teardown" {
    const Work = struct {
        gate: *Gate,
        pub const Output = usize;
        pub fn run(self: *@This()) usize {
            self.gate.entered.set(io);
            self.gate.proceed.waitUncancelable(io);
            return 19;
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler().clone();
    defer ts.deinit();
    const bg = ts.background();
    defer bg.deinit();
    ts.allowBlockingThreads();
    var gate: Gate = .{};
    var task = try bg.spawnBlocking(Work{ .gate = &gate });
    defer task.deinit();
    defer gate.proceed.set(io);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    try expect(ts.hasPendingTasks());
    try rt.finish();
    try expect(!task.isReady());
    gate.proceed.set(io);
    ts.joinBlocking();
    try eq(19, task.poll(.noop).ready);
    try expect(!ts.hasPendingTasks());
}

test "backend rejection propagates a cause without polling the future" {
    var queue: Manual = .{};
    var polls: usize = 0;
    const prepared = try s.RunnableBuilder.init(a, io).spawn(Probe{ .polls = &polls }, queue.dispatch());
    var task = prepared.task;
    defer task.deinit();
    prepared.runnable.fail(error.ConcurrencyUnavailable);
    try eq(error.ConcurrencyUnavailable, task.poll(.noop).failed);
    try eq(0, polls);
    try eq(0, queue.refs);
}

test "task debug formatting distinguishes immediate, spawned, consumed and fallible states" {
    var buf: [96]u8 = undefined;
    var value = Task(usize).ready(3);
    try t.expectEqualStrings("Task::Ready", try std.fmt.bufPrint(&buf, "{f}", .{value}));
    var maybe = value.fallible();
    defer maybe.deinit();
    try t.expectEqualStrings("Task::Consumed", try std.fmt.bufPrint(&buf, "{f}", .{value}));
    try t.expectEqualStrings("FallibleTask::Ready", try std.fmt.bufPrint(&buf, "{f}", .{maybe}));
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var task = try bg.spawn(Value{});
    defer task.deinit();
    try t.expectEqualStrings("Task::Spawned(queued)", try std.fmt.bufPrint(&buf, "{f}", .{task}));
}

test "once cleans parked futures on successful and failed test exits before late wakes" {
    const Case = struct {
        var slot: ?Waker = null;
        var log: Log = .{};
        const Exit = struct {
            fail: bool,
            pub const Output = void;
            pub fn poll(self: *@This(), _: Waker) Poll(void) {
                return if (self.fail) .{ .failed = error.ExpectedFailure } else .{ .ready = {} };
            }
        };
        fn create(ts: *TestScheduler) !Exit {
            const fg = ts.foreground();
            defer fg.deinit();
            var parked = try fg.spawn(Probe{ .slot = &slot, .log = &log });
            parked.detach();
            try ts.run();
            return .{ .fail = ts.seed != 0 };
        }
    };
    defer dropWake(&Case.slot);
    try TestScheduler.once(a, io, Case.create);
    try eq(1, Case.log.len);
    wake(&Case.slot);
    try t.expectError(error.ExpectedFailure, TestScheduler.withSeed(a, io, 5, Case.create));
    try eq(2, Case.log.len);
    wake(&Case.slot);
    try eq(2, Case.log.len);
}

test "dropping a parked dedicated root cancels before a subsequent wake and releases nested state" {
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var polls: usize = 0;
    var log: Log = .{};
    var root = try bg.spawnDedicated(ProbeFactory{ .pending = .{ .slot = &slot, .log = &log, .polls = &polls } });
    try ts.run();
    try eq(1, polls);
    root.deinit();
    wake(&slot);
    try ts.run();
    try eq(1, polls);
    try eq(1, log.len);
}

test "test trace ownership follows clones and blocking timeout leaves a late waker usable" {
    var rt = try TestRuntime.init(a, io, .{ .capture_pending_traces = true });
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ts.foreground();
    defer fg.deinit();
    var slot: ?Waker = null;
    defer dropWake(&slot);
    var pending = Probe{ .slot = &slot };
    try eq(null, try fg.blockWithTimeout(.fromMilliseconds(1), &pending));
    try expect(ts.traces.first != null);
    var next = slot.?.clone();
    try expect(next.willWake(slot.?));
    wake(&slot);
    try expect(ts.traces.first != null);
    next.deinit();
    try eq(null, ts.traces.first);
    try rt.finish();
}

test "task output teardown observes consumption and may replace its holder" {
    const ValueWithDrop = struct {
        owner: ?*Task(@This()) = null,
        drops: *usize,
        consumed: *bool,

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
            const slot = self.owner orelse return;
            self.consumed.* = slot.* == .consumed;
            slot.* = .ready(.{ .drops = self.drops, .consumed = self.consumed });
        }
    };
    for (0..3) |how| {
        var drops: usize = 0;
        var consumed = false;
        var task: Task(ValueWithDrop) = undefined;
        task = .ready(.{ .owner = &task, .drops = &drops, .consumed = &consumed });
        switch (how) {
            0 => task.deinit(),
            1 => task.detach(),
            else => task.deinitOnOwner(),
        }
        try expect(consumed);
        try expect(task == .immediate);
        task.deinit();
        try eq(2, drops);
    }
}

test "a completed join releases the waiter after consuming the task" {
    const Replace = struct {
        fn copy(w: Waker) Waker {
            return w;
        }
        fn ignore(_: Waker) void {}
        fn drop(w: Waker) void {
            const owner: *Task(usize) = @ptrCast(@alignCast(w.context));
            owner.* = .ready(55);
        }
    };
    var runtime = try TestRuntime.init(a, io, .{});
    defer runtime.deinit();
    const bg = runtime.scheduler().background();
    defer bg.deinit();
    var join = try bg.spawn(Value{});
    defer join.deinit();
    try expect(try runtime.scheduler().tickBackgroundOnly());
    try eq(42, join.poll(.{
        .context = &join,
        .vtable = &.{ .clone = Replace.copy, .wake = Replace.ignore, .drop = Replace.drop },
    }).ready);
    try expect(join == .immediate);
    try eq(55, join.poll(.noop).ready);
}

test "local sessions distinguish idle deadlines and coalesce notifications" {
    const Listener = struct {
        count: usize = 0,
        fn wake(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.count += 1;
        }
        fn notify(ptr: *anyopaque, _: s.LocalDispatch) void {
            @This().wake(ptr);
        }
    };
    var rt = try TestRuntime.init(a, io, .{});
    defer rt.deinit();
    var listener = Listener{};
    const backend = rt.scheduler().scheduler();
    const session = try s.LocalSession.init(backend, .{ .context = &listener, .notify = Listener.notify });
    defer session.deinit();
    const local = session.executor();
    defer local.deinit();
    var idle = try local.spawnWhenIdle(null, Value{});
    defer idle.deinit();
    var expired = try local.spawnWhenIdle(.zero, Value{});
    defer expired.deinit();
    var normal = try local.spawn(Value{});
    defer normal.deinit();
    try eq(3, listener.count);
    try eq(2, session.pendingIdleTurns());
    try expect(session.nextIdleTurn() == .deadline);
    try expect(session.turnKind(.idle) and expired.isReady() and !idle.isReady());
    try expect(session.turnKind(.normal) and normal.isReady());
    session.close();
    try expect(idle.poll(.noop) == .cancelled);
    listener.count = 0;
    const merged = try s.LocalSession.withWake(backend, .{ .context = &listener, .wake = Listener.wake });
    defer merged.deinit();
    const fg = merged.executor();
    defer fg.deinit();
    var one = try fg.spawn(Value{});
    defer one.deinit();
    var two = try fg.spawn(Value{});
    defer two.deinit();
    try eq(1, listener.count);
    try expect(merged.turn());
    try eq(s.WakeStatus.more_work, merged.rearmWake());
    merged.rearmOrWake();
    try eq(2, listener.count);
    try expect(merged.turn());
    try eq(s.WakeStatus.rearmed, merged.rearmWake());
    var low = try fg.spawnWhenIdle(.zero, Value{});
    defer low.deinit();
    for (0..4) |_| {
        var task = try fg.spawn(Value{});
        task.detach();
    }
    for (0..3) |_| {
        try expect(merged.turn());
        try expect(!low.isReady());
    }
    try expect(merged.turn() and low.isReady());
    try expect(merged.turn() and !merged.hasPendingTurns());
}
