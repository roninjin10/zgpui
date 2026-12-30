//! Deterministic scheduler and test helpers. Zig rewrite of
//! crates/gpui_scheduler/src/test_scheduler.rs, zed-industries/gpui, Apache-2.0.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const e = @import("executor.zig");
const Io = std.Io;
const Thread = std.Thread;
const Allocator = std.mem.Allocator;
const List = std.DoublyLinkedList;
const Instant = c.Instant;
const Duration = c.Duration;
const SessionId = c.SessionId;
const Runnable = c.Runnable;
const Waker = c.Waker;

const enabledFlag = @import("../env_flag.zig").enabled;
fn env(comptime key: [:0]const u8) ?[]const u8 {
    if (builtin.link_libc) return std.mem.span(std.c.getenv(key) orelse return null);
    if (builtin.is_test and std.process.Environ.Block == std.process.Environ.PosixBlock) return std.testing.environ.getPosix(key);
    return null;
}

pub const TickRange = struct { min: usize = 1, max: usize = 1000 };
pub const TestSchedulerConfig = struct {
    seed: u64 = 0,
    randomize_order: bool = true,
    allow_parking: bool = false,
    capture_pending_traces: ?bool = null,
    timeout_ticks: TickRange = .{},

    pub fn withSeed(seed: u64) TestSchedulerConfig {
        return .{ .seed = seed };
    }
};

/// The same PCG seed expansion and ChaCha12 word stream as rand 0.9 StdRng.
/// Range draws use the high product and correct the ambiguous final bucket.
pub const SeededRng = struct {
    key: [32]u8,
    block: [64]u8 = undefined,
    counter: u64 = 0,
    offset: usize = 64,

    pub fn init(seed: u64) SeededRng {
        var key: [32]u8 = undefined;
        var state = seed;
        for (0..8) |i| {
            state = state *% 6364136223846793005 +% 11634580027462260723;
            const bits: u32 = @truncate(((state >> 18) ^ state) >> 27);
            std.mem.writeInt(u32, key[4 * i ..][0..4], std.math.rotr(u32, bits, state >> 59), .little);
        }
        return .{ .key = key };
    }
    fn word(self: *SeededRng) u32 {
        if (self.offset == 64) {
            std.crypto.stream.chacha.ChaCha12With64BitNonce.stream(&self.block, self.counter, self.key, @splat(0));
            self.counter +%= 1;
            self.offset = 0;
        }
        defer self.offset += 4;
        return std.mem.readInt(u32, self.block[self.offset..][0..4], .little);
    }
    fn wide(self: *SeededRng) u64 {
        const low = self.word();
        return low | (@as(u64, self.word()) << 32);
    }
    fn below(self: *SeededRng, end: usize) usize {
        std.debug.assert(end != 0);
        if (end <= std.math.maxInt(u32)) {
            const product = @as(u64, self.word()) * end;
            const lo: u32 = @truncate(product);
            var hi: usize = @intCast(product >> 32);
            if (lo > std.math.maxInt(u32) - end) {
                const extra = (@as(u64, self.word()) * end) >> 32;
                if (lo + extra > std.math.maxInt(u32)) hi += 1;
            }
            return hi;
        }
        return @intCast((@as(u128, self.wide()) * end) >> 64);
    }
    pub fn range(self: *SeededRng, min: usize, max: usize) usize {
        std.debug.assert(min <= max);
        if (max - min == std.math.maxInt(usize)) return @truncate(self.wide());
        return min + self.below(max - min + 1);
    }
    /// Inclusive integer bounds, or a floating-point interval [min, max).
    pub fn rangeAs(self: *SeededRng, comptime T: type, min: T, max: T) T {
        std.debug.assert(min <= max);
        if (@typeInfo(T) == .float) {
            if (min == max) return min;
            const f = self.random(T);
            const value = min * (1 - f) + max * f;
            return @min(std.math.nextAfter(T, max, min), @max(min, value));
        }
        const U = @Int(.unsigned, @bitSizeOf(T));
        const lo: U = @bitCast(min);
        const width = @as(U, @bitCast(max)) -% lo;
        if (width == std.math.maxInt(U)) return self.random(T);
        if (width < std.math.maxInt(usize)) return @bitCast(lo +% @as(U, @intCast(self.below(@as(usize, @intCast(width)) + 1))));
        const bound = width + 1;
        const threshold = (0 -% bound) % bound;
        while (true) {
            const draw = self.random(U);
            if (draw >= threshold) return @bitCast(lo +% (draw % bound));
        }
    }
    pub fn random(self: *SeededRng, comptime T: type) T {
        if (T == bool) return self.word() >= 1 << 31;
        if (T == f64) return @as(f64, @floatFromInt(self.wide() >> 11)) * 0x1p-53;
        if (T == f32) return @as(f32, @floatFromInt(self.word() >> 8)) * 0x1p-24;
        const U = @Int(.unsigned, @bitSizeOf(T));
        const bits: U = if (@bitSizeOf(T) <= 32) @truncate(self.word()) else if (@bitSizeOf(T) <= 64) @truncate(self.wide()) else blk: {
            var out: U = self.wide();
            var shift: usize = 64;
            while (shift < @bitSizeOf(T)) : (shift += 64) out |= @as(U, self.wide()) << @intCast(shift);
            break :blk out;
        };
        return @bitCast(bits);
    }
};

/// Borrowed from the scheduler. clone retains it for another owner.
pub const SharedRng = struct {
    scheduler: *TestScheduler,
    pub const Guard = struct {
        shared: SharedRng,
        value: *SeededRng,
        pub fn deinit(self: Guard) void {
            const s = self.shared.scheduler;
            s.rng_mutex.unlock(s.io);
        }
    };
    pub fn clone(self: SharedRng) SharedRng {
        _ = self.scheduler.clone();
        return self;
    }
    pub fn deinit(self: SharedRng) void {
        self.scheduler.deinit();
    }
    pub fn lock(self: SharedRng) Guard {
        self.scheduler.rng_mutex.lockUncancelable(self.scheduler.io);
        return .{ .shared = self, .value = &self.scheduler.generator };
    }
    /// Inclusive bounds, matching timeout_ticks.
    pub fn randomRange(self: SharedRng, min: usize, max: usize) usize {
        const guard = self.lock();
        defer guard.deinit();
        return guard.value.range(min, max);
    }
    pub fn randomRangeAs(self: SharedRng, comptime T: type, min: T, max: T) T {
        const guard = self.lock();
        defer guard.deinit();
        return guard.value.rangeAs(T, min, max);
    }
    pub fn random(self: SharedRng, comptime T: type) T {
        const guard = self.lock();
        defer guard.deinit();
        return guard.value.random(T);
    }
    pub fn randomBool(self: SharedRng, probability: f64) bool {
        std.debug.assert(probability >= 0 and probability <= 1);
        return probability == 1 or self.random(u64) < @as(u64, @intFromFloat(probability * 0x1p64));
    }
    pub fn randomRatio(self: SharedRng, numerator: u32, denominator: u32) bool {
        std.debug.assert(denominator > 0 and numerator <= denominator);
        return self.randomBool(@as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator)));
    }
};

/// Owned by the creating thread. Runtime shutdown is independent of executor,
/// clock, RNG and waker references. finish additionally checks determinism.
pub const TestRuntime = struct {
    inner: ?*TestScheduler,
    pub fn init(allocator: Allocator, io: Io, config: TestSchedulerConfig) !TestRuntime {
        if (config.timeout_ticks.max < config.timeout_ticks.min) return error.InvalidTickRange;
        const s = try allocator.create(TestScheduler);
        const pending = env("PENDING_TRACES") orelse "";
        s.* = .{
            .allocator = allocator,
            .io = io,
            .owner = c.currentThreadId(),
            .config = config,
            .seed = config.seed,
            .generator = .init(config.seed),
            .time = .init(io),
            .capture = config.capture_pending_traces orelse enabledFlag(pending),
            .debug = enabledFlag(env("DEBUG_SCHEDULER")),
            .allowed_once = config.allow_parking,
        };
        return .{ .inner = s };
    }
    pub fn scheduler(self: TestRuntime) *TestScheduler {
        return self.inner.?;
    }
    pub fn deinit(self: *TestRuntime) void {
        const s = self.inner orelse return;
        self.inner = null;
        s.close();
        s.deinit();
    }
    pub fn finish(self: *TestRuntime) !void {
        const s = self.inner orelse return;
        self.inner = null;
        defer s.deinit();
        s.close();
        s.lock();
        defer s.unlock();
        if (s.foreign_thread != null) return error.NonDeterministic;
        s.phase = .finished;
    }
};

const Trace = struct {
    node: List.Node = .{},
    addresses: [32]usize = undefined,
    count: usize = 0,
    active: bool = true,

    fn capture(self: *Trace, first_address: usize) void {
        self.count = std.debug.captureCurrentStackTrace(.{ .first_address = first_address }, &self.addresses).return_addresses.len;
    }
    fn dump(self: *Trace) void {
        std.debug.dumpStackTrace(&.{ .return_addresses = self.addresses[0..self.count], .skipped = .unknown });
    }
};

const BlockWake = struct {
    scheduler: *TestScheduler,
    refs: std.atomic.Value(usize) = .init(1),
    awoken: std.atomic.Value(bool) = .init(false),
    fn from(w: Waker) *BlockWake {
        return @ptrCast(@alignCast(w.context));
    }
    fn init(s: *TestScheduler) !Waker {
        const self = try s.allocator.create(BlockWake);
        self.* = .{ .scheduler = s.clone() };
        return .{ .context = self, .vtable = &.{ .clone = clone, .wake = wake, .drop = drop } };
    }
    fn clone(w: Waker) Waker {
        const self = from(w);
        _ = self.refs.fetchAdd(1, .monotonic);
        const s = self.scheduler;
        var copy = w;
        copy.trace = null;
        if (s.capture) {
            const trace = s.allocator.create(Trace) catch return copy;
            trace.* = .{};
            trace.capture(@returnAddress());
            s.lock();
            s.traces.append(&trace.node);
            s.unlock();
            copy.trace = trace;
        }
        return copy;
    }
    fn wake(w: Waker) void {
        const self = from(w);
        const s = self.scheduler;
        s.lock();
        defer s.unlock();
        s.checkThread();
        if (w.trace) |ptr| @as(*Trace, @ptrCast(@alignCast(ptr))).active = false;
        self.awoken.store(true, .seq_cst);
        s.signal();
    }
    fn drop(w: Waker) void {
        const self = from(w);
        const s = self.scheduler;
        s.lock();
        s.checkThread();
        if (w.trace) |ptr| {
            const trace: *Trace = @ptrCast(@alignCast(ptr));
            s.traces.remove(&trace.node);
            s.allocator.destroy(trace);
        }
        s.unlock();
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            s.allocator.destroy(self);
            s.deinit();
        }
    }
};

const Blocked = struct { prev: ?*Blocked, id: SessionId };
threadlocal var blocking_scheduler: ?*TestScheduler = null;

fn CaseFuture(comptime create: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(create)).@"fn".return_type.?).error_union.payload;
}

pub const TestScheduler = struct {
    allocator: Allocator,
    io: Io,
    owner: Thread.Id,
    config: TestSchedulerConfig,
    seed: u64,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: Io.Mutex = .init,
    condition: Io.Condition = .init,
    rng_mutex: Io.Mutex = .init,
    generator: SeededRng,
    time: c.TestClock,
    queue: List = .{},
    counts: Counts = .{},
    timers: c.TimerQueue = .{},
    parked: c.Parked = .{},
    retired_sessions: std.StaticBitSet(65536) = .empty,
    blocked: ?*Blocked = null,
    phase: enum { running, closing, closed, finished } = .running,
    closing: bool = false,
    main: bool = true,
    cpu_override: usize = 0,
    next_session: u16 = 0,
    unparked: bool = false,
    allowed_once: bool,
    blocking_enabled: bool = false,
    blocking_group: Io.Group = .init,
    reaper: ?Thread = null,
    pending: usize = 0,
    completed_since_poll: bool = false,
    capture: bool,
    debug: bool,
    traces: List = .{},
    foreign_thread: ?Thread.Id = null,
    foreign_trace: Trace = .{},

    pub const Counts = struct { foreground: usize = 0, background: usize = 0 };

    /// create(*TestScheduler) !Future runs with seed zero.
    pub fn once(allocator: Allocator, io: Io, comptime create: anytype) anyerror!CaseFuture(create).Output {
        return withSeed(allocator, io, 0, create);
    }
    pub fn withSeed(allocator: Allocator, io: Io, seed: u64, comptime create: anytype) anyerror!CaseFuture(create).Output {
        var runtime = try TestRuntime.init(allocator, io, .withSeed(seed));
        defer runtime.deinit();
        const s = runtime.scheduler();
        var future = try create(s);
        defer c.dropValue(&future);
        var value = try s.scheduler().blockOn(&future);
        errdefer c.dropValue(&value);
        try s.run();
        return value;
    }
    /// Caller owns the returned slice and its outputs. ITERATIONS and SEED
    /// override the count and starting seed. Errors report the failing seed.
    pub fn many(allocator: Allocator, io: Io, iterations: usize, comptime create: anytype) anyerror![]CaseFuture(create).Output {
        const count = if (env("ITERATIONS")) |v| try std.fmt.parseInt(usize, v, 10) else iterations;
        const seed = if (env("SEED")) |v| try std.fmt.parseInt(u64, v, 10) else 0;
        const interactive = !enabledFlag(env("SCHEDULER_NONINTERACTIVE"));
        const results = try allocator.alloc(CaseFuture(create).Output, count);
        var filled: usize = 0;
        errdefer {
            for (results[0..filled]) |*value| c.dropValue(value);
            allocator.free(results);
        }
        for (results, 0..) |*out, i| {
            const current = try std.math.add(u64, seed, i);
            if (interactive) std.debug.print("Running seed {d}\n", .{current});
            out.* = withSeed(allocator, io, current, create) catch |err| {
                std.debug.print("Failing seed {d}\n", .{current});
                return err;
            };
            filled += 1;
        }
        return results;
    }
    pub fn clone(self: *TestScheduler) *TestScheduler {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn deinit(self: *TestScheduler) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            if (!builtin.single_threaded) {
                if (self.reaper) |thread| thread.detach();
            }
            self.allocator.destroy(self);
        }
    }
    pub fn requireOwner(self: *TestScheduler) error{WrongThread}!void {
        if (self.owner != c.currentThreadId()) return error.WrongThread;
    }
    pub fn assertOwner(self: *TestScheduler) void {
        self.requireOwner() catch @panic("A test scheduler and its local executors can only run on the thread that created it");
    }
    fn lock(self: *TestScheduler) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *TestScheduler) void {
        self.mutex.unlock(self.io);
    }
    fn signal(self: *TestScheduler) void {
        self.unparked = true;
        self.condition.signal(self.io);
    }
    fn checkThread(self: *TestScheduler) void {
        if (self.allowed_once or blocking_scheduler == self or c.currentThreadId() == self.owner) return;
        switch (self.phase) {
            .closed => {},
            .finished => @panic("Foreign activity after TestRuntime.finish. Your test is not deterministic"),
            .running, .closing => {
                self.foreign_thread = c.currentThreadId();
                self.foreign_trace.capture(@returnAddress());
            },
        }
    }
    fn listPending(self: *TestScheduler) void {
        self.lock();
        defer self.unlock();
        var cursor = self.queue.first;
        while (cursor) |node| : (cursor = node.next) {
            const h = Runnable.fromNode(node).header;
            std.debug.print("  queued {s} task #{d}, spawned at {any} (0x{x})\n", .{ if (h.info.session_id == null) "background" else "foreground", h.meta.id(), h.meta.location, h.meta.return_address });
        }
        cursor = self.parked.list.first;
        while (cursor) |node| : (cursor = node.next) {
            const h: *c.Header = @alignCast(@fieldParentPtr("parked_node", node));
            if (!h.parked) continue;
            std.debug.print("  pending {s} task #{d}, spawned at {any} (0x{x})\n", .{ if (h.info.session_id == null) "background" else "foreground", h.meta.id(), h.meta.location, h.meta.return_address });
        }
    }
    pub fn dumpDiagnostics(self: *TestScheduler) void {
        self.lock();
        defer self.unlock();
        if (self.foreign_thread) |id| {
            std.debug.print("Activity on thread {d} while the test runs on {d}. Your test is not deterministic.\n", .{ id, self.owner });
            self.foreign_trace.dump();
        }
        var it = self.traces.first;
        while (it) |node| : (it = node.next) {
            const trace: *Trace = @fieldParentPtr("node", node);
            if (trace.active) trace.dump();
        }
    }
    pub fn scheduler(self: *TestScheduler) e.Scheduler {
        return .{ .allocator = self.allocator, .io = self.io, .context = self, .lifetime = .{ .retain = Adapter.retain, .release = Adapter.release }, .vtable = &.{
            .is_main_thread = Adapter.mainThread,
            .num_cpus = Adapter.cpus,
            .read_clock = Adapter.read,
            .timer = Adapter.timer,
            .enqueue = Adapter.enqueue,
            .block = Adapter.block,
            .start_dedicated = Adapter.dedicated,
            .as_test = Adapter.get,
        } };
    }
    const Adapter = struct {
        fn get(ctx: *anyopaque) *TestScheduler {
            return @ptrCast(@alignCast(ctx));
        }
        fn retain(ctx: *anyopaque) void {
            _ = get(ctx).clone();
        }
        fn release(ctx: *anyopaque) void {
            get(ctx).deinit();
        }
        fn mainThread(ctx: *anyopaque) bool {
            return get(ctx).isMainThread();
        }
        fn cpus(ctx: *anyopaque) usize {
            return get(ctx).numCpus();
        }
        fn read(ctx: *anyopaque, mode: Io.Clock) Instant {
            const s = get(ctx);
            return if (mode == .real) s.time.utcNow() else s.time.now();
        }
        fn timer(ctx: *anyopaque, duration: Duration) anyerror!c.Timer {
            return get(ctx).timer(duration);
        }
        fn enqueue(ctx: *anyopaque, r: Runnable, info: c.ScheduleInfo) void {
            get(ctx).schedule(r, info);
        }
        fn block(ctx: *anyopaque, session: ?SessionId, future: e.BlockingFuture, timeout: ?Duration) anyerror!bool {
            return get(ctx).blockUntil(session, future, timeout);
        }
        fn dedicated(ctx: *anyopaque, _: c.DedicatedOptions) anyerror!e.DedicatedExecutor {
            const s = get(ctx);
            return e.DedicatedExecutor.fromDispatch(s.allocator, s.io, s.allocateSessionId(), s.scheduler().schedule(.{}));
        }
    };
    pub fn foreground(self: *TestScheduler) e.LocalExecutor {
        return self.tryForeground() catch @panic("A test scheduler's local executors can only be created on the thread that created it");
    }
    pub fn tryForeground(self: *TestScheduler) !e.LocalExecutor {
        try self.requireOwner();
        return .forSession(self.scheduler(), self.allocateSessionId());
    }
    pub fn background(self: *TestScheduler) e.BackgroundExecutor {
        return .init(self.scheduler());
    }
    pub fn allocateSessionId(self: *TestScheduler) SessionId {
        self.lock();
        defer self.unlock();
        if (self.next_session == std.math.maxInt(u16)) @panic("Session IDs exhausted");
        self.next_session += 1;
        return .init(self.next_session);
    }
    pub fn clock(self: *TestScheduler) *c.TestClock {
        return &self.time;
    }
    pub fn rng(self: *TestScheduler) SharedRng {
        return .{ .scheduler = self };
    }
    pub fn yieldRandom(self: *TestScheduler) c.Yield {
        const random = self.rng();
        return .{ .remaining = if (random.randomBool(0.1)) random.randomRange(10, 19) else random.randomRange(0, 1) };
    }
    pub fn setTimeoutTicks(self: *TestScheduler, ticks: TickRange) void {
        std.debug.assert(ticks.min <= ticks.max);
        self.lock();
        defer self.unlock();
        self.config.timeout_ticks = ticks;
    }
    pub fn allowParking(self: *TestScheduler) void {
        self.lock();
        defer self.unlock();
        self.config.allow_parking = true;
        self.allowed_once = true;
    }
    pub fn forbidParking(self: *TestScheduler) void {
        self.lock();
        defer self.unlock();
        self.config.allow_parking = false;
    }
    pub fn parkingAllowed(self: *TestScheduler) bool {
        self.lock();
        defer self.unlock();
        return self.config.allow_parking;
    }
    pub fn allowBlockingThreads(self: *TestScheduler) void {
        self.lock();
        defer self.unlock();
        self.blocking_enabled = true;
    }
    pub fn forbidBlockingThreads(self: *TestScheduler) void {
        self.lock();
        defer self.unlock();
        self.blocking_enabled = false;
    }
    pub fn isMainThread(self: *TestScheduler) bool {
        return self.owner == c.currentThreadId() and self.main;
    }
    pub fn numCpus(self: *TestScheduler) usize {
        return self.numCpusOverride() orelse 4;
    }
    pub fn setNumCpus(self: *TestScheduler, count: usize) void {
        self.lock();
        defer self.unlock();
        self.cpu_override = count;
    }
    pub fn numCpusOverride(self: *TestScheduler) ?usize {
        self.lock();
        defer self.unlock();
        return if (self.cpu_override == 0) null else self.cpu_override;
    }
    pub fn pendingTaskCounts(self: *TestScheduler) Counts {
        self.lock();
        defer self.unlock();
        return self.counts;
    }
    pub fn hasPendingTasks(self: *TestScheduler) bool {
        self.lock();
        defer self.unlock();
        return self.queue.first != null or self.timers.len != 0 or self.pending != 0;
    }

    pub fn timer(self: *TestScheduler, duration: Duration) !c.Timer {
        if (duration.nanoseconds <= 0) return .{};
        const pair = try c.Timer.init(self.allocator, self.io);
        self.lock();
        if (self.phase != .running) {
            self.unlock();
            pair.sender.deinit();
        } else {
            self.timers.insert(pair.sender, c.deadline(self.time.now(), duration));
            self.unlock();
        }
        return pair.timer;
    }
    fn runBlocking(self: *TestScheduler, r: Runnable) void {
        const previous = blocking_scheduler;
        blocking_scheduler = self;
        defer blocking_scheduler = previous;
        r.run();
        self.lock();
        self.pending -= 1;
        self.completed_since_poll = true;
        self.signal();
        self.unlock();
    }
    fn schedule(self: *TestScheduler, r: Runnable, info: c.ScheduleInfo) void {
        self.lock();
        self.checkThread();
        if (self.phase == .closed or self.phase == .finished) {
            self.unlock();
            if (info.session_id != null) r.discardLocal(self.owner) else r.deinit();
            return;
        }
        if (!builtin.single_threaded and info.blocking and self.blocking_enabled and self.phase == .running) {
            self.pending += 1;
            self.blocking_group.concurrent(self.io, runBlocking, .{ self, r }) catch |err| {
                self.pending -= 1;
                self.unlock();
                r.fail(err);
                return;
            };
            self.unlock();
            return;
        }
        const len = self.counts.foreground + self.counts.background;
        const h = r.header;
        h.info = info;
        var ix = len;
        if (self.config.randomize_order) {
            var first: usize = 0;
            if (info.session_id) |id| {
                var it = self.queue.last;
                var pos = len;
                while (it) |node| : (it = node.prev) {
                    if (Runnable.fromNode(node).header.info.session_id == id) {
                        first = pos;
                        break;
                    }
                    pos -= 1;
                }
            }
            ix = self.rng().randomRange(first, len);
        }
        if (ix == len) {
            self.queue.append(&h.queue_node);
        } else {
            var it = if (ix < len / 2) self.queue.first else self.queue.last;
            if (ix < len / 2) {
                for (0..ix) |_| it = it.?.next;
            } else {
                for (ix + 1..len) |_| it = it.?.prev;
            }
            self.queue.insertBefore(it.?, &h.queue_node);
        }
        if (info.session_id != null) self.counts.foreground += 1 else self.counts.background += 1;
        self.signal();
        self.unlock();
    }
    /// Drop only the departing app's jobs. Destructors may enqueue more
    /// work, so take one at a time and release the queue lock before drop.
    pub fn cancelSession(self: *TestScheduler, id: SessionId) void {
        self.assertOwner();
        self.parked.cancelSession(id);
        self.lock();
        self.retired_sessions.set(@backingInt(id));
        while (true) {
            var it = self.queue.first;
            while (it) |node| : (it = node.next) {
                if (Runnable.fromNode(node).header.info.session_id == id) break;
            }
            const r = self.take(it orelse break);
            self.unlock();
            self.parked.remove(r);
            r.deinit();
            self.lock();
        }
        self.unlock();
    }
    fn isBlocked(self: *TestScheduler, session: SessionId) bool {
        var it = self.blocked;
        while (it) |b| : (it = b.prev) if (b.id == session) return true;
        return false;
    }
    fn take(self: *TestScheduler, node: *List.Node) Runnable {
        const r = Runnable.fromNode(node);
        self.queue.remove(node);
        if (r.header.info.session_id != null) self.counts.foreground -= 1 else self.counts.background -= 1;
        return r;
    }
    fn select(self: *TestScheduler, background_only: bool) ?Runnable {
        var seen: std.StaticBitSet(65536) = .empty;
        var count: usize = 0;
        var total: usize = 0;
        var cursor = self.queue.first;
        while (cursor) |node| : (cursor = node.next) {
            const h = Runnable.fromNode(node).header;
            h.candidate = false;
            if (h.info.session_id) |id| {
                if (background_only or self.isBlocked(id) or seen.isSet(@backingInt(id))) continue;
                seen.set(@backingInt(id));
            }
            if (!self.config.randomize_order) return self.take(node);
            h.candidate = true;
            total += h.info.priority.weight();
            count += 1;
        }
        if (count == 0) return null;
        var target = self.rng().randomRange(0, (if (total == 0) count else total) - 1);
        cursor = self.queue.first;
        while (cursor) |node| : (cursor = node.next) {
            const h = Runnable.fromNode(node).header;
            if (!h.candidate) continue;
            const weight = if (total == 0) 1 else h.info.priority.weight();
            if (target < weight) return self.take(node);
            target -= weight;
        }
        unreachable;
    }

    pub fn run(self: *TestScheduler) anyerror!void {
        _ = self.clone();
        defer self.deinit();
        while (try self.tick()) {}
    }
    pub fn runWithClockAdvancement(self: *TestScheduler) anyerror!void {
        _ = self.clone();
        defer self.deinit();
        while (try self.tick() or self.advanceClockToNextTimer()) {}
    }
    pub fn tick(self: *TestScheduler) anyerror!bool {
        return self.step(false);
    }
    pub fn tickBackgroundOnly(self: *TestScheduler) anyerror!bool {
        return self.step(true);
    }
    fn step(self: *TestScheduler, background_only: bool) anyerror!bool {
        try self.requireOwner();
        _ = self.clone();
        defer self.deinit();
        self.lock();
        var elapsed = self.timers.expired(self.time.now());
        if (elapsed.len > 0) {
            self.unlock();
            if (self.debug) std.debug.print("[scheduler] expired {d} timers at {d}\n", .{ elapsed.len, self.time.now().nanoseconds });
            elapsed.drain();
            return true;
        }
        const selected = self.select(background_only);
        self.unlock();
        const r = selected orelse return false;
        const session = r.header.info.session_id;
        if (self.closing or (session != null and self.retired_sessions.isSet(@backingInt(session.?)))) {
            self.parked.remove(r);
            r.deinit();
            return true;
        }
        const previous = self.main;
        self.main = r.header.info.session_id != null;
        defer self.main = previous;
        try self.parked.run(r, &self.closing);
        // The poll itself may have dropped the last context.
        if (session) |id| if (self.retired_sessions.isSet(@backingInt(id))) self.cancelSession(id);
        return true;
    }
    pub fn advanceClockToNextTimer(self: *TestScheduler) bool {
        self.lock();
        defer self.unlock();
        const next = self.timers.first() orelse return false;
        self.time.advance(self.time.now().durationTo(next));
        return true;
    }
    /// Drain at each intermediate deadline, including timers registered by
    /// earlier callbacks, before moving to the requested final instant.
    pub fn advanceClock(self: *TestScheduler, duration: Duration) anyerror!void {
        _ = self.clone();
        defer self.deinit();
        const target = c.deadline(self.time.now(), duration);
        if (self.debug) std.debug.print("[scheduler] advance clock by {f}\n", .{duration});
        while (true) {
            try self.run();
            self.lock();
            const next = self.timers.first();
            const due = next != null and next.?.nanoseconds <= target.nanoseconds;
            self.time.advance(self.time.now().durationTo(if (due) next.? else target));
            self.unlock();
            if (!due) return;
        }
    }
    fn blockUntil(self: *TestScheduler, session: ?SessionId, future: e.BlockingFuture, timeout: ?Duration) anyerror!bool {
        try self.requireOwner();
        const w = try BlockWake.init(self);
        defer w.deinit();
        var blocked: Blocked = .{ .prev = self.blocked, .id = session orelse .init(0) };
        if (session != null) self.blocked = &blocked;
        defer self.blocked = blocked.prev;
        const end = if (timeout) |d| c.deadline(.now(self.io, .awake), d) else null;
        self.lock();
        const range = self.config.timeout_ticks;
        self.unlock();
        const random = self.rng();
        var ticks = if (timeout != null) random.randomRange(range.min, range.max) else std.math.maxInt(usize);
        while (ticks > 0) : (ticks -= 1) {
            if (try future.poll(w)) return true;
            var stepped: ?bool = null;
            while (random.random(bool)) {
                if (stepped == null) stepped = false;
                if (!try self.tick()) break;
                stepped = true;
            }
            const awoken = BlockWake.from(w).awoken.swap(false, .seq_cst);
            if (!(stepped orelse true) and !awoken and !try self.park(end)) return false;
        }
        return false;
    }
    fn park(self: *TestScheduler, end: ?Instant) anyerror!bool {
        self.lock();
        if (self.completed_since_poll) {
            self.completed_since_poll = false;
            self.unlock();
            return true;
        }
        if (!self.config.allow_parking and self.pending == 0) {
            self.unlock();
            if (self.advanceClockToNextTimer()) return true;
            if (end != null) return false;
            const counts = self.pendingTaskCounts();
            std.debug.print("Parking forbidden. Queued tasks: {d} foreground, {d} background.\n", .{ counts.foreground, counts.background });
            self.listPending();
            if (self.capture) self.dumpDiagnostics() else std.debug.print("Set PENDING_TRACES=1 for task backtraces.\n", .{});
            return error.ParkingForbidden;
        }
        defer self.unlock();
        const hard = c.deadline(.now(self.io, .awake), .fromSeconds(15));
        const limit = @min(hard.nanoseconds, (end orelse hard).nanoseconds);
        while (true) {
            const before = Instant.now(self.io, .awake);
            if (before.nanoseconds >= hard.nanoseconds) return error.ParkingDeadlock;
            if (before.nanoseconds >= limit) return false;
            if (self.unparked) {
                self.unparked = false;
                return true;
            }
            const next = @min(limit, before.nanoseconds + 100 * std.time.ns_per_ms);
            self.condition.waitTimeout(self.io, &self.mutex, .{ .deadline = Instant.fromNanoseconds(next).withClock(.awake) }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return err,
            };
            self.time.advance(before.untilNow(self.io, .awake));
            if (self.timers.first()) |timer_at| if (timer_at.nanoseconds <= self.time.now().nanoseconds) return true;
        }
    }
    fn close(self: *TestScheduler) void {
        self.assertOwner();
        self.lock();
        if (self.phase != .running) {
            self.unlock();
            return;
        }
        self.closing = true;
        self.phase = .closing;
        self.unlock();
        // Destructors can enqueue, wake, or recursively drive the scheduler.
        // Never invoke one with the queue locked or inside a producer's wake.
        while (true) {
            self.lock();
            if (self.timers.len > 0) {
                var timers = self.timers;
                self.timers = .{};
                self.unlock();
                timers.drain();
                continue;
            }
            if (self.queue.first) |node| {
                const r = self.take(node);
                self.unlock();
                self.parked.remove(r);
                r.deinit();
                continue;
            }
            if (self.parked.list.first != null) {
                self.unlock();
                self.parked.cancelAll();
                self.lock();
                // A producer can be between claiming the wake and enqueueing.
                while (self.queue.first == null and self.parked.list.first != null)
                    self.condition.waitUncancelable(self.io, &self.mutex);
                self.unlock();
                continue;
            }
            self.phase = .closed;
            const outstanding = self.pending != 0;
            self.unlock();
            if (!builtin.single_threaded and outstanding) {
                // Synchronous work already running on the pool cannot be
                // interrupted. It may even depend on runtime teardown. Retain
                // its state until std.Io has released the group's resources.
                _ = self.clone();
                self.reaper = Thread.spawn(.{}, reapBlocking, .{self}) catch {
                    self.reapBlocking();
                    return;
                };
                return;
            }
            break;
        }
        self.blocking_group.await(self.io) catch {};
    }
    fn reapBlocking(self: *TestScheduler) void {
        self.blocking_group.await(self.io) catch {};
        self.deinit();
    }
    /// After runtime shutdown, join any opt-in blocking work before destroying
    /// its allocator or Io. Hold a cloned scheduler through this call.
    pub fn joinBlocking(self: *TestScheduler) void {
        self.assertOwner();
        if (builtin.single_threaded) return;
        if (self.reaper) |thread| {
            self.reaper = null;
            thread.join();
        }
    }
};
