//! Task, action and frame profiling. Zig rewrite of crates/gpui/src/profiler.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37,
//! under Apache-2.0.
//!
//! Dispatchers call initThread/deinitThread around each worker and pair
//! updateRunningTaskAt with saveTaskTimingAt using their scheduler's clock.
//! Native blocking work uses profileBlockingTask and defer guard.deinit().
//! On the foreground install journal.installForegroundJournal once per app,
//! and use the same clock for WindowProfiler.withClock. See journal and hang
//! for platform callbacks, runnable accounting and shutdown ordering.
//!
//! Names of actions, inputs and views, and source file names must have static
//! lifetime. Thread names are copied. Snapshot slices belong to their caller.
//! Free slices of owning records with deinitSlice. For builds without task
//! instrumentation the root can declare gpui_profiler_enabled = false.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const common = @import("profiler/common.zig");
const actions = @import("profiler/actions.zig");
const frames = @import("profiler/frames.zig");
pub const journal = @import("profiler/journal.zig");
pub const hang = @import("profiler/hang.zig");
pub const enabled = common.enabled;
pub const Instant = std.Io.Timestamp;
pub const Duration = std.Io.Duration;
pub const SpawnTime = Instant;
pub const YieldTime = Instant;
pub const Clock = common.Clock;
pub const systemClock = common.systemClock;
pub const WindowId = u64;
pub const ThreadId = std.Thread.Id;
pub const TasksIncluded = enum { only_completed, completed_and_running };
pub const ActionStatistics = actions.ActionStatistics;
pub const ActionTiming = actions.ActionTiming;
pub const takeActionStats = actions.takeActionStats;
pub const FrameTiming = frames.FrameTiming;
pub const PresentTiming = frames.PresentTiming;
pub const FrameEvent = frames.FrameEvent;
pub const DrawPhases = frames.DrawPhases;
pub const ViewTiming = frames.ViewTiming;
pub const ViewPhase = frames.ViewPhase;
pub const VIEW_TIMING_FLOOR = frames.VIEW_TIMING_FLOOR;
pub const FRAME_BUDGET_FLOOR = frames.FRAME_BUDGET_FLOOR;
pub const UNKNOWN_REFRESH_FRAME_BUDGET = frames.UNKNOWN_REFRESH_FRAME_BUDGET;
pub const FRAME_DURATION_BUCKETS_MS = frames.FRAME_DURATION_BUCKETS_MS;
pub const FRAME_WORK_BUCKETS_PERCENT = frames.FRAME_WORK_BUCKETS_PERCENT;
pub const Histogram = frames.Histogram;
pub const histogramBucketCounts = frames.histogramBucketCounts;
pub const FrameDurationSnapshot = frames.FrameDurationSnapshot;
pub const InputLatencySnapshot = frames.InputLatencySnapshot;
pub const RefreshIntervalFrames = frames.RefreshIntervalFrames;
pub const WindowProfiler = frames.WindowProfiler;
pub const FrameTimingCollector = frames.FrameTimingCollector;
pub const recordFrameEvent = frames.recordFrameEvent;

/// Free batches of owning records (thread snapshots, deltas, sealed frames,
/// hang incidents). FrameTimingCollector returns a plain slice, freed with
/// allocator.free. DrainedEntries has its own deinit method.
pub fn deinitSlice(allocator: Allocator, records: anytype) void {
    for (records) |*record| record.deinit(allocator);
    allocator.free(records);
}

pub const SerializedLocation = struct {
    file: []const u8,
    line: u32,
    column: u32,

    pub fn from(src: std.lang.SourceLocation) SerializedLocation {
        return .{ .file = src.file, .line = src.line, .column = src.column };
    }
};

pub const TaskTiming = struct {
    location: SerializedLocation,
    spawned: SpawnTime,
    start: Instant,
    end: YieldTime,

    pub fn placeholder() TaskTiming {
        return placeholderAt(common.systemNow());
    }
    pub fn placeholderAt(at: Instant) TaskTiming {
        return .{ .location = .from(@src()), .spawned = at, .start = at, .end = at };
    }
    pub fn pollDuration(self: TaskTiming) Duration {
        return common.elapsed(self.start, self.end);
    }
    pub fn sinceSpawn(self: TaskTiming) Duration {
        return common.elapsed(self.spawned, self.end);
    }
};

pub const TaskKind = enum { cooperative, blocking };
pub const ActiveTiming = struct {
    kind: TaskKind = .cooperative,
    location: SerializedLocation,
    spawned: SpawnTime,
    start: Instant,

    fn finish(self: ActiveTiming, end: Instant) TaskTiming {
        return .{ .location = self.location, .spawned = self.spawned, .start = self.start, .end = end };
    }
};

pub const TaskStatistics = struct {
    poll_time_to_beat: Duration = .fromMicroseconds(100),
    runtime_to_beat: Duration = .fromMicroseconds(100),
    longest_poll_times: [5]TaskTiming = @splat(.placeholderAt(.zero)),
    longest_runtimes: [5]TaskTiming = @splat(.placeholderAt(.zero)),

    pub fn record(self: *TaskStatistics, timing: TaskTiming, kind: TaskKind) void {
        if (timing.sinceSpawn().nanoseconds >= self.runtime_to_beat.nanoseconds)
            self.runtime_to_beat = replace(&self.longest_runtimes, timing, TaskTiming.sinceSpawn);
        if (kind == .cooperative and timing.pollDuration().nanoseconds >= self.poll_time_to_beat.nanoseconds)
            self.poll_time_to_beat = replace(&self.longest_poll_times, timing, TaskTiming.pollDuration);
    }

    fn replace(table: *[5]TaskTiming, timing: TaskTiming, comptime measure: fn (TaskTiming) Duration) Duration {
        var slot: usize = 0;
        for (table, 0..) |old, i| {
            if (measure(old).nanoseconds < measure(table[slot]).nanoseconds) slot = i;
        }
        table[slot] = timing;
        var floor = measure(timing);
        for (table) |entry| floor.nanoseconds = @min(floor.nanoseconds, measure(entry).nanoseconds);
        return floor;
    }

    pub fn format(self: TaskStatistics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("Tasks that blocked the longest before yielding\n");
        for (self.longest_poll_times) |t| try printTiming(writer, t.location, t.pollDuration());
        try writer.writeAll("Tasks that ran the longest\n");
        for (self.longest_runtimes) |t| try printTiming(writer, t.location, t.sinceSpawn());
    }
    fn printTiming(writer: *std.Io.Writer, loc: SerializedLocation, d: Duration) !void {
        var buf: [80]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "{f}", .{d}) catch unreachable;
        try writer.print("{s:<20} - {s}:{d}\n", .{ formatted, loc.file, loc.line });
    }
};

fn copyName(a: Allocator, name: ?[]const u8) !?[]const u8 {
    return if (name) |n| try a.dupe(u8, n) else null;
}
fn freeName(a: Allocator, name: ?[]const u8) void {
    if (name) |n| a.free(n);
}

pub const ThreadTaskTimings = struct {
    thread_name: ?[]const u8,
    thread_id: ThreadId,
    timings: []TaskTiming,
    stats: TaskStatistics,
    total_pushed: u64,

    pub fn deinit(self: *ThreadTaskTimings, a: Allocator) void {
        freeName(a, self.thread_name);
        a.free(self.timings);
        self.* = undefined;
    }
    pub const collect = getAllTimings;
};
pub const ThreadTaskStatistics = struct {
    thread_name: ?[]const u8,
    thread_id: ThreadId,
    stats: TaskStatistics,

    pub fn deinit(self: *ThreadTaskStatistics, a: Allocator) void {
        freeName(a, self.thread_name);
        self.* = undefined;
    }
    pub const collectAndReset = takeAllStats;
};

pub const SerializedTaskTiming = struct {
    location: SerializedLocation,
    start: u128,
    duration: u128,

    pub fn from(anchor: Instant, timing: TaskTiming) SerializedTaskTiming {
        return .{
            .location = timing.location,
            .start = @intCast(common.elapsed(anchor, timing.start).nanoseconds),
            .duration = @intCast(timing.pollDuration().nanoseconds),
        };
    }
    pub fn convert(a: Allocator, anchor: Instant, timings: []const TaskTiming) ![]SerializedTaskTiming {
        const result = try a.alloc(SerializedTaskTiming, timings.len);
        for (timings, result) |t, *r| r.* = .from(anchor, t);
        return result;
    }
};

fn hashThread(id: ThreadId) u64 {
    // Same SipHash-1-3 and zero keys as DefaultHasher over a u64 ID.
    const value: u64 = id;
    return std.crypto.auth.siphash.SipHash64(1, 3).toInt(std.mem.asBytes(&value), &@splat(0));
}

pub const SerializedThreadTaskTimings = struct {
    thread_name: ?[]const u8,
    thread_id: u64,
    timings: []SerializedTaskTiming,

    pub fn convert(a: Allocator, anchor: Instant, thread: *const ThreadTaskTimings) !SerializedThreadTaskTimings {
        const name = try copyName(a, thread.thread_name);
        errdefer freeName(a, name);
        return .{ .thread_name = name, .thread_id = hashThread(thread.thread_id), .timings = try SerializedTaskTiming.convert(a, anchor, thread.timings) };
    }
    pub fn deinit(self: *SerializedThreadTaskTimings, a: Allocator) void {
        freeName(a, self.thread_name);
        a.free(self.timings);
        self.* = undefined;
    }
};

pub const ThreadTimingsDelta = struct {
    thread_id: u64,
    thread_name: ?[]const u8,
    new_timings: []SerializedTaskTiming,

    pub fn deinit(self: *ThreadTimingsDelta, a: Allocator) void {
        freeName(a, self.thread_name);
        a.free(self.new_timings);
        self.* = undefined;
    }
};

/// Cursor updates commit together after all output allocations succeed.
pub const ProfilingCollector = struct {
    const Cursor = struct { committed: u64 = 0, pending: ?u64 = null };
    allocator: Allocator,
    startup_time: Instant,
    cursors: std.AutoHashMapUnmanaged(ThreadId, Cursor) = .empty,

    pub fn init(a: Allocator, startup: Instant) ProfilingCollector {
        return .{ .allocator = a, .startup_time = startup };
    }
    pub fn deinit(self: *ProfilingCollector) void {
        self.cursors.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn startupTime(self: *const ProfilingCollector) Instant {
        return self.startup_time;
    }
    pub fn reset(self: *ProfilingCollector) void {
        self.cursors.clearRetainingCapacity();
    }
    pub fn collectUnseen(self: *ProfilingCollector, threads: []const ThreadTaskTimings) ![]ThreadTimingsDelta {
        const a = self.allocator;
        var deltas: std.ArrayList(ThreadTimingsDelta) = .empty;
        errdefer {
            for (threads) |*thread| {
                if (self.cursors.getPtr(thread.thread_id)) |cursor| cursor.pending = null;
            }
            for (deltas.items) |*delta| delta.deinit(a);
            deltas.deinit(a);
        }
        try self.cursors.ensureUnusedCapacity(a, @intCast(threads.len));
        try deltas.ensureTotalCapacityPrecise(a, threads.len);
        for (threads) |*thread| {
            const item = self.cursors.getOrPutAssumeCapacity(thread.thread_id);
            if (!item.found_existing) item.value_ptr.* = .{};
            const cursor = item.value_ptr.pending orelse item.value_ptr.committed;
            item.value_ptr.pending = thread.total_pushed;
            const oldest = thread.total_pushed -| thread.timings.len;
            const skip: usize = @intCast(@min(thread.timings.len, cursor -| oldest));
            if (skip == thread.timings.len) continue;
            const name = try copyName(a, thread.thread_name);
            errdefer freeName(a, name);
            deltas.appendAssumeCapacity(.{
                .thread_id = hashThread(thread.thread_id),
                .thread_name = name,
                .new_timings = try SerializedTaskTiming.convert(a, self.startup_time, thread.timings[skip..]),
            });
        }
        const result = try deltas.toOwnedSlice(a);
        for (threads) |*thread| {
            const cursor = self.cursors.getPtr(thread.thread_id).?;
            if (cursor.pending) |value| cursor.* = .{ .committed = value };
        }
        return result;
    }
};

pub const MAX_TASK_TIMINGS = 16 * 1024 * 1024 / @sizeOf(TaskTiming);
pub const TaskTimings = common.TraceBuffer(TaskTiming, MAX_TASK_TIMINGS);

pub const ThreadTimings = struct {
    allocator: Allocator,
    thread_name: ?[]const u8,
    thread_id: ThreadId,
    timings: TaskTimings = .{},
    running: ?ActiveTiming = null,
    suspended: std.ArrayList(ActiveTiming) = .empty,
    stats: TaskStatistics = .{},

    pub fn init(a: Allocator, name: ?[]const u8, id: ThreadId) !ThreadTimings {
        return .{ .allocator = a, .thread_name = try copyName(a, name), .thread_id = id };
    }
    pub fn deinit(self: *ThreadTimings) void {
        self.suspended.deinit(self.allocator);
        self.timings.clear(self.allocator);
        freeName(self.allocator, self.thread_name);
        self.* = undefined;
    }
    pub fn updateRunningTask(self: *ThreadTimings, spawned: SpawnTime, location: SerializedLocation, start: Instant) !void {
        try self.startTask(.{ .spawned = spawned, .location = location, .start = start });
    }
    pub fn startTask(self: *ThreadTimings, timing: ActiveTiming) !void {
        if (!enabled) return;
        if (self.running) |outer| try self.suspended.append(self.allocator, outer);
        self.running = timing;
    }
    /// A failed trace allocation still completes the poll and records stats.
    pub fn saveTaskTiming(self: *ThreadTimings, ended: YieldTime) !(if (enabled) TaskTiming else void) {
        if (!enabled) return;
        const active = self.running orelse return error.NoRunningTask;
        self.running = self.suspended.pop();
        const timing = active.finish(ended);
        self.stats.record(timing, active.kind);
        if (traceEnabled()) try self.timings.push(self.allocator, timing);
        return timing;
    }
    pub fn getThreadTaskTimings(self: *const ThreadTimings, a: Allocator, included: TasksIncluded, now: Instant) !ThreadTaskTimings {
        const running = included == .completed_and_running and self.running != null;
        const timings = try a.alloc(TaskTiming, self.timings.len() + @as(usize, @intFromBool(running)));
        errdefer a.free(timings);
        self.timings.copyInto(timings[0..self.timings.len()]);
        if (running) timings[self.timings.len()] = self.running.?.finish(now);
        return .{
            .thread_name = try copyName(a, self.thread_name),
            .thread_id = self.thread_id,
            .timings = timings,
            .stats = self.stats,
            .total_pushed = self.timings.total_pushed,
        };
    }
    pub fn takeStats(self: *ThreadTimings, included: TasksIncluded, now: Instant) TaskStatistics {
        var stats = self.stats;
        self.stats = .{};
        if (included == .completed_and_running) {
            if (self.running) |active| stats.record(active.finish(now), active.kind);
        }
        return stats;
    }
};

/// Registry membership is separate from snapshot ownership. The only lock
/// ordering is registry then worker. No worker calls the journal with a lock
/// held, and unregistering never runs a destructor under the registry lock.
pub const GuardedTaskTimings = struct {
    lock: common.SpinLock = .{},
    data: ThreadTimings,
    clock: Clock,
    next: ?*GuardedTaskTimings = null,
    refs: std.atomic.Value(usize) = .init(1),

    fn release(self: *GuardedTaskTimings) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = self.data.allocator;
        self.data.deinit();
        a.destroy(self);
    }
};
pub const GlobalThreadTimings = struct {
    lock: common.SpinLock = .{},
    first: ?*GuardedTaskTimings = null,
    count: usize = 0,

    fn retainAll(self: *GlobalThreadTimings, a: Allocator) ![]*GuardedTaskTimings {
        self.lock.lock();
        defer self.lock.unlock();
        const list = try a.alloc(*GuardedTaskTimings, self.count);
        var current = self.first;
        for (list) |*slot| {
            const worker = current.?;
            _ = worker.refs.fetchAdd(1, .monotonic);
            slot.* = worker;
            current = worker.next;
        }
        return list;
    }
    fn releaseAll(a: Allocator, list: []*GuardedTaskTimings) void {
        for (list) |worker| worker.release();
        a.free(list);
    }
};

pub var GLOBAL_THREAD_TIMINGS: GlobalThreadTimings = .{};
threadlocal var current_thread: ?*GuardedTaskTimings = null;
const Tls = struct {
    // FreeBSD sys/_pthreadtypes.h defines the key as int. Zig 0.17.1
    // currently leaves std.c.pthread_key_t void on this target.
    const pthread = if (builtin.os.tag == .freebsd) struct {
        const pthread_key_t = c_int;
        extern "c" fn pthread_key_create(key: *c_int, destroy_value: *const fn (*anyopaque) callconv(.c) void) c_int;
        extern "c" fn pthread_setspecific(key: c_int, value: ?*anyopaque) c_int;
    } else std.c;
    var key: ?pthread.pthread_key_t = null;

    fn destroy(ptr: *anyopaque) callconv(.c) void {
        unregister(@ptrCast(@alignCast(ptr)));
    }
};

/// Register an explicit worker. The allocator and clock must be thread-safe
/// and live through any simultaneous collections. Pair with deinitThread.
/// Unregistered platform callbacks lazily use page storage and system time.
pub fn initThread(a: Allocator, name: ?[]const u8, clock: Clock) !void {
    if (!enabled) return;
    if (current_thread != null) return error.AlreadyRegistered;
    const worker = try a.create(GuardedTaskTimings);
    errdefer a.destroy(worker);
    worker.* = .{ .data = try .init(a, name, std.Thread.getCurrentId()), .clock = clock };
    errdefer worker.data.deinit();
    const registry = &GLOBAL_THREAD_TIMINGS;
    registry.lock.lock();
    defer registry.lock.unlock();
    if (comptime std.Thread.use_pthreads) {
        if (Tls.key == null) {
            var key: Tls.pthread.pthread_key_t = undefined;
            const result = Tls.pthread.pthread_key_create(&key, Tls.destroy);
            if (if (comptime builtin.os.tag == .freebsd) result != 0 else result != .SUCCESS) return error.ThreadLocalStorageUnavailable;
            Tls.key = key;
        }
        if (Tls.pthread.pthread_setspecific(Tls.key.?, worker) != 0) return error.ThreadLocalStorageUnavailable;
    }
    current_thread = worker;
    worker.next = registry.first;
    registry.first = worker;
    registry.count += 1;
}

fn unregister(worker: *GuardedTaskTimings) void {
    const registry = &GLOBAL_THREAD_TIMINGS;
    registry.lock.lock();
    var link = &registry.first;
    while (link.*.? != worker) link = &link.*.?.next;
    link.* = worker.next;
    registry.count -= 1;
    registry.lock.unlock();
    worker.release();
}
pub fn deinitThread() void {
    const worker = current_thread orelse return;
    if (comptime std.Thread.use_pthreads) {
        if (Tls.pthread.pthread_setspecific(Tls.key.?, null) != 0) @panic("failed to release profiler TLS");
    }
    current_thread = null;
    unregister(worker);
}
fn currentWorker() !*GuardedTaskTimings {
    if (current_thread == null) {
        var buffer: [std.Thread.max_name_len:0]u8 = undefined;
        var name: ?[]const u8 = null;
        if (comptime std.Thread.use_pthreads and (builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .freebsd)) {
            if (std.c.pthread_getname_np(std.c.pthread_self(), &buffer, buffer.len + 1) == 0 and buffer[0] != 0)
                name = std.mem.sliceTo(&buffer, 0);
        }
        try initThread(std.heap.page_allocator, name, systemClock(std.Io.Threaded.global_single_threaded.io()));
    }
    return current_thread.?;
}
pub fn getAllTimings(a: Allocator, included: TasksIncluded) ![]ThreadTaskTimings {
    if (!enabled) return &.{};
    const workers = try GLOBAL_THREAD_TIMINGS.retainAll(a);
    defer GlobalThreadTimings.releaseAll(a, workers);
    const result = try a.alloc(ThreadTaskTimings, workers.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*record| record.deinit(a);
        a.free(result);
    }
    for (workers, result) |worker, *item| {
        worker.lock.lock();
        defer worker.lock.unlock();
        item.* = try worker.data.getThreadTaskTimings(a, included, worker.clock.now());
        initialized += 1;
    }
    return result;
}
pub fn getCurrentThreadTimings(a: Allocator, included: TasksIncluded) !ThreadTaskTimings {
    if (!enabled) return .{ .thread_id = std.Thread.getCurrentId(), .thread_name = null, .timings = &.{}, .stats = .{}, .total_pushed = 0 };
    const worker = try currentWorker();
    worker.lock.lock();
    defer worker.lock.unlock();
    return worker.data.getThreadTaskTimings(a, included, worker.clock.now());
}
pub const getCurrentThreadTaskTimings = getCurrentThreadTimings;

/// All allocations precede the first destructive reset.
pub fn takeAllStats(a: Allocator, included: TasksIncluded) ![]ThreadTaskStatistics {
    if (!enabled) return &.{};
    const workers = try GLOBAL_THREAD_TIMINGS.retainAll(a);
    defer GlobalThreadTimings.releaseAll(a, workers);
    const result = try a.alloc(ThreadTaskStatistics, workers.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*record| record.deinit(a);
        a.free(result);
    }
    for (workers, result) |worker, *item| {
        item.* = .{ .thread_name = try copyName(a, worker.data.thread_name), .thread_id = worker.data.thread_id, .stats = .{} };
        initialized += 1;
    }
    for (workers, result) |worker, *item| {
        worker.lock.lock();
        defer worker.lock.unlock();
        item.stats = worker.data.takeStats(included, worker.clock.now());
    }
    return result;
}

pub fn updateRunningTask(spawned: SpawnTime, location: SerializedLocation) !void {
    if (!enabled) return;
    try startPoll(spawned, location, null);
}
pub fn updateRunningTaskAt(spawned: SpawnTime, location: SerializedLocation, start: Instant) !void {
    if (!enabled) return;
    try startPoll(spawned, location, start);
}
fn startPoll(spawned: SpawnTime, location: SerializedLocation, start: ?Instant) !void {
    // A dispatcher must still run its runnable after a profiler error. It
    // should only call saveTaskTimingAt when the matching start succeeded.
    errdefer journal.foregroundRunnableCounter().finished();
    const worker = try currentWorker();
    const started_at = start orelse worker.clock.now();
    journal.beginForegroundTurn();
    errdefer journal.endForegroundTurn();
    worker.lock.lock();
    defer worker.lock.unlock();
    try worker.data.updateRunningTask(spawned, location, started_at);
}
pub fn saveTaskTiming() !void {
    if (!enabled) return;
    const worker = current_thread orelse return error.NoRunningTask;
    try saveTaskTimingAt(worker.clock.now());
}
pub fn saveTaskTimingAt(ended: Instant) !void {
    if (!enabled) return;
    const worker = current_thread orelse return error.NoRunningTask;
    worker.lock.lock();
    const active = worker.data.running orelse {
        worker.lock.unlock();
        return error.NoRunningTask;
    };
    const result = worker.data.saveTaskTiming(ended);
    worker.lock.unlock();
    // Tracing OOM must not unbalance the foreground turn or runnable count.
    journal.recordTaskPoll(active.finish(ended));
    _ = try result;
}

pub const BlockingTaskGuard = struct {
    worker: ?*GuardedTaskTimings,
    pub fn deinit(self: *BlockingTaskGuard) void {
        if (!enabled) return;
        const worker = self.worker orelse return;
        std.debug.assert(current_thread == worker);
        self.worker = null;
        const end = worker.clock.now();
        worker.lock.lock();
        const result = worker.data.saveTaskTiming(end);
        worker.lock.unlock();
        _ = result catch |err| switch (err) {
            error.OutOfMemory => std.log.warn("blocking task trace dropped (out of memory)", .{}),
            error.NoRunningTask => unreachable,
        };
    }
};
/// metadata has spawned and location fields. A blocking worker never opens
/// a foreground poll, even when nested in a dispatch on the same thread.
pub fn profileBlockingTask(metadata: anytype) !BlockingTaskGuard {
    if (!enabled) return .{ .worker = null };
    const worker = try currentWorker();
    worker.lock.lock();
    defer worker.lock.unlock();
    try worker.data.startTask(.{ .kind = .blocking, .spawned = metadata.spawned, .location = metadata.location, .start = worker.clock.now() });
    return .{ .worker = worker };
}

const trace_setting: u64 = 1 << 63;
var trace_state: common.AtomicU64 = .init(0);
var trace_lock: common.SpinLock = .{};

/// Only the explicit setting is changed. Scopes keep tracing enabled until
/// their last guard is released. Serializing transitions prevents a stale
/// clear from racing with a new scope.
pub fn setTraceEnabled(value: bool) bool {
    trace_lock.lock();
    defer trace_lock.unlock();
    const state = trace_state.load(.monotonic);
    if ((state & trace_setting != 0) == value) return false;
    setTraceState(state ^ trace_setting);
    return true;
}
fn setTraceState(state: u64) void {
    trace_state.store(state, .release);
    if (state != 0) return;
    const registry = &GLOBAL_THREAD_TIMINGS;
    registry.lock.lock();
    var worker = registry.first;
    while (worker) |w| : (worker = w.next) {
        w.lock.lock();
        w.data.timings.clear(w.data.allocator);
        w.lock.unlock();
    }
    registry.lock.unlock();
    frames.clearTrace();
}
pub fn traceEnabled() bool {
    return trace_state.load(.monotonic) != 0;
}
pub const TraceGuard = struct {
    active: bool = true,
    pub fn deinit(self: *TraceGuard) void {
        if (!self.active) return;
        trace_lock.lock();
        defer trace_lock.unlock();
        self.active = false;
        const state = trace_state.load(.monotonic);
        std.debug.assert(state & ~trace_setting > 0);
        setTraceState(state - 1);
    }
};
pub fn traceScope() TraceGuard {
    trace_lock.lock();
    defer trace_lock.unlock();
    const state = trace_state.load(.monotonic);
    if ((state & ~trace_setting) == ~trace_setting) @panic("too many profiler trace scopes");
    setTraceState(state + 1);
    return .{};
}

test {
    testing.refAllDecls(@This());
    testing.refAllDecls(frames);
    testing.refAllDecls(journal);
    testing.refAllDecls(hang);
    testing.refAllDecls(WindowProfiler);
    testing.refAllDecls(FrameTimingCollector);
    testing.refAllDecls(hang.HangDetector);
    testing.refAllDecls(hang.SerializedHangIncident);
}

test "nested cooperative and blocking dispatch, runtime sampling, stats reset and trace cursor" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try journal.installIsolated(a, clock.clock(), 32, 2);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    try initThread(a, "foreground", clock.clock());
    defer deinitThread();
    try testing.expectError(error.AlreadyRegistered, initThread(a, null, clock.clock()));
    try testing.expectError(error.NoRunningTask, saveTaskTiming());

    var scope = traceScope();
    defer scope.deinit();
    const loc: SerializedLocation = .from(@src());
    try updateRunningTask(.zero, loc);
    clock.advance(.fromMilliseconds(1));
    try updateRunningTaskAt(.zero, .from(@src()), clock.now());
    clock.advance(.fromMilliseconds(2));
    try saveTaskTimingAt(clock.now());
    {
        var guard = try profileBlockingTask(.{ .spawned = Instant.zero, .location = loc });
        defer guard.deinit();
        clock.advance(.fromMilliseconds(15));
        var sampled = try getCurrentThreadTimings(a, .completed_and_running);
        defer sampled.deinit(a);
        try testing.expectEqual(1, sampled.total_pushed);
        try testing.expectEqual(2, sampled.timings.len);
        try testing.expectEqual(15, sampled.timings[1].pollDuration().toMilliseconds());
        const stats = try takeAllStats(a, .completed_and_running);
        defer deinitSlice(a, stats);
        try testing.expectEqualStrings("foreground", stats[0].thread_name.?);
        try testing.expectEqual(2, stats[0].stats.longest_poll_times[0].pollDuration().toMilliseconds());
        try testing.expectEqual(0, stats[0].stats.longest_poll_times[1].pollDuration().toMilliseconds());
        try testing.expectEqual(18, stats[0].stats.longest_runtimes[1].sinceSpawn().toMilliseconds());
    }

    var collector = ProfilingCollector.init(a, .zero);
    defer collector.deinit();
    const batch = try getAllTimings(a, .only_completed);
    defer deinitSlice(a, batch);
    try testing.expectEqual(2, batch[0].timings.len);
    try testing.expectEqual(15, batch[0].stats.longest_runtimes[0].pollDuration().toMilliseconds());
    try testing.expectEqual(0, batch[0].stats.longest_poll_times[0].pollDuration().nanoseconds);
    var serialized = try SerializedThreadTaskTimings.convert(a, .zero, &batch[0]);
    defer serialized.deinit(a);
    const deltas = try collector.collectUnseen(batch);
    defer deinitSlice(a, deltas);
    try testing.expectEqual(serialized.thread_id, deltas[0].thread_id);
    try testing.expectEqual(15_000_000, deltas[0].new_timings[1].duration);
    try testing.expectEqual(3_000_000, deltas[0].new_timings[1].start);
    try testing.expectEqual(loc.line, deltas[0].new_timings[1].location.line);
    const empty = try collector.collectUnseen(batch);
    defer deinitSlice(a, empty);
    try testing.expectEqual(0, empty.len);
    clock.advance(.fromMilliseconds(3));
    try saveTaskTiming();
    var last = try getCurrentThreadTaskTimings(a, .only_completed);
    defer last.deinit(a);
    const tail = try collector.collectUnseen(&.{last});
    defer deinitSlice(a, tail);
    try testing.expectEqual(1, tail[0].new_timings.len);
    try testing.expectEqual(21_000_000, tail[0].new_timings[0].duration);
    collector.reset();
    const reset = try collector.collectUnseen(&.{last});
    defer deinitSlice(a, reset);
    try testing.expectEqual(3, reset[0].new_timings.len);
    var drained = try reader.collectUnseen(a);
    defer drained.deinit(a);
    try testing.expectEqual(3, drained.entries.len);
    try testing.expectEqual(2, drained.entries[0].event.task_poll.pollDuration().toMilliseconds());
    try testing.expectEqual(21, drained.entries[1].event.task_poll.pollDuration().toMilliseconds());
    try testing.expect(drained.entries[2].boundary == .idle);
    scope.deinit();
    var cleared = try getCurrentThreadTimings(a, .only_completed);
    defer cleared.deinit(a);
    try testing.expectEqual(0, cleared.total_pushed);
    try testing.expectEqual(0, cleared.timings.len);
    try testing.expectEqual(21, cleared.stats.longest_poll_times[0].pollDuration().toMilliseconds());
    const report = try std.fmt.allocPrint(a, "{f}", .{cleared.stats});
    defer a.free(report);
    try testing.expect(std.mem.indexOf(u8, report, loc.file) != null);
}

test "task thresholds track poll duration separately from total runtime" {
    var stats: TaskStatistics = .{};
    var timing = TaskTiming.placeholderAt(.zero);
    timing.end = .fromNanoseconds(99_999);
    stats.record(timing, .cooperative);
    try testing.expectEqual(100, stats.poll_time_to_beat.toMicroseconds());
    for (0..5) |i| {
        timing.start = .fromNanoseconds(@as(i96, i + 1) * 1_000_000);
        timing.end = timing.start.addDuration(.fromMicroseconds(100));
        stats.record(timing, .cooperative);
    }
    try testing.expectEqual(100, stats.poll_time_to_beat.toMicroseconds());
    timing.start = .fromNanoseconds(20_000_000);
    timing.end = timing.start.addDuration(.fromMilliseconds(1));
    stats.record(timing, .cooperative);
    try testing.expectEqual(100, stats.poll_time_to_beat.toMicroseconds());
    try testing.expectEqual(2100, stats.runtime_to_beat.toMicroseconds());
}

test "profiler retains the five longest polls independent of queue time and reports source lines" {
    var stats: TaskStatistics = .{};
    for (0..6) |i| {
        const wait = Duration.fromMilliseconds(@intCast(100 * (5 - i)));
        const poll = Duration.fromMilliseconds(@intCast(i + 1));
        const start = Instant.zero.addDuration(wait);
        stats.record(.{
            .location = .{ .file = "worker.zig", .line = 42, .column = 7 },
            .spawned = .zero,
            .start = start,
            .end = start.addDuration(poll),
        }, .cooperative);
    }
    var polls: [5]i64 = undefined;
    var runtimes: [5]i64 = undefined;
    for (0..5) |i| {
        polls[i] = stats.longest_poll_times[i].pollDuration().toMilliseconds();
        runtimes[i] = stats.longest_runtimes[i].sinceSpawn().toMilliseconds();
    }
    std.mem.sort(i64, &polls, {}, std.sort.asc(i64));
    std.mem.sort(i64, &runtimes, {}, std.sort.asc(i64));
    try testing.expectEqualSlices(i64, &.{ 2, 3, 4, 5, 6 }, &polls);
    try testing.expectEqualSlices(i64, &.{ 105, 204, 303, 402, 501 }, &runtimes);
    const report = try std.fmt.allocPrint(testing.allocator, "{f}", .{stats});
    defer testing.allocator.free(report);
    try testing.expectEqual(10, std.mem.count(u8, report, "worker.zig:42\n"));
}

test "overlapping trace scopes, explicit setting and frame collection on two threads" {
    const a = testing.allocator;
    const sample: FrameEvent = .{ .draw = .{ .window_id = 4, .draw_start = .zero, .draw_end = .zero } };
    var before = FrameTimingCollector.init();
    try recordFrameEvent(sample);
    try testing.expect(setTraceEnabled(true));
    defer _ = setTraceEnabled(false);
    try testing.expect(!setTraceEnabled(true));
    var outer = traceScope();
    defer outer.deinit();
    var inner = traceScope();
    defer inner.deinit();
    try testing.expect(setTraceEnabled(false));
    outer.deinit();
    try testing.expect(traceEnabled());
    try recordFrameEvent(sample);
    var local = FrameTimingCollector.forCurrentThread();
    const Other = struct {
        fn run() void {
            recordFrameEvent(sample) catch unreachable;
        }
    };
    const thread = try std.Thread.spawn(.{}, Other.run, .{});
    thread.join();
    try recordFrameEvent(.{ .present = .{ .window_id = 4, .present_start = .zero, .present_end = .zero } });
    const mine = try local.collectUnseen(a);
    defer a.free(mine);
    try testing.expectEqual(1, mine.len);
    try testing.expect(mine[0] == .present);
    const all = try before.collectUnseen(a);
    defer a.free(all);
    try testing.expectEqual(3, all.len);
    try recordFrameEvent(sample);
    inner.deinit();
    try testing.expect(!traceEnabled());
    const cleared = try before.collectUnseen(a);
    defer a.free(cleared);
    try testing.expectEqual(0, cleared.len);
}

test "registry snapshots retain a worker through concurrent thread teardown" {
    const a = testing.allocator;
    const Context = struct {
        ready: std.Io.Event = .unset,
        finish: std.Io.Event = .unset,
        worker: *GuardedTaskTimings = undefined,
        fn run(self: *@This()) void {
            initThread(testing.allocator, "worker", systemClock(testing.io)) catch unreachable;
            self.worker = current_thread.?;
            defer if (!std.Thread.use_pthreads) deinitThread();
            updateRunningTask(common.systemNow(), .from(@src())) catch unreachable;
            self.ready.set(testing.io);
            self.finish.waitUncancelable(testing.io);
            saveTaskTiming() catch unreachable;
        }
    };
    var ctx: Context = .{};
    const thread = try std.Thread.spawn(.{}, Context.run, .{&ctx});
    ctx.ready.waitUncancelable(testing.io);
    const refs = GLOBAL_THREAD_TIMINGS.retainAll(a) catch |err| {
        ctx.finish.set(testing.io);
        thread.join();
        return err;
    };
    defer GlobalThreadTimings.releaseAll(a, refs);
    ctx.finish.set(testing.io);
    thread.join();
    // GCD and other thread pools can retain registered workers between
    // tasks. Check this exact worker under the registry lock, independently
    // of registration order and the lifetime of unrelated threads.
    const retained = std.mem.findScalar(*GuardedTaskTimings, refs, ctx.worker) orelse return error.MissingWorker;
    const after = try GLOBAL_THREAD_TIMINGS.retainAll(a);
    defer GlobalThreadTimings.releaseAll(a, after);
    try testing.expect(std.mem.findScalar(*GuardedTaskTimings, after, ctx.worker) == null);
    try testing.expectEqualStrings("worker", refs[retained].data.thread_name.?);
    try testing.expect(refs[retained].data.running == null);
}

fn taskAllocations(a: Allocator) !void {
    var clock: common.TestClock = .{};
    try initThread(a, "worker", clock.clock());
    defer deinitThread();
    var scope = traceScope();
    defer scope.deinit();
    try updateRunningTask(.zero, .from(@src()));
    try updateRunningTask(.zero, .from(@src()));
    clock.advance(.fromMilliseconds(2));
    try saveTaskTiming();
    try saveTaskTiming();
    const threads = try getAllTimings(a, .only_completed);
    defer deinitSlice(a, threads);
    var serialized = try SerializedThreadTaskTimings.convert(a, .zero, &threads[0]);
    defer serialized.deinit(a);
    var collector = ProfilingCollector.init(a, .zero);
    defer collector.deinit();
    const deltas = try collector.collectUnseen(threads);
    defer deinitSlice(a, deltas);
    const stats = try takeAllStats(a, .only_completed);
    defer deinitSlice(a, stats);
}
test "task snapshots and registry clean up at every failed allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, taskAllocations, .{});
}

test "task telemetry round trip, saturating anchors, duplicate snapshots and cursor falling behind" {
    const a = testing.allocator;
    var timings = [_]TaskTiming{ .placeholderAt(.zero), .placeholderAt(.fromNanoseconds(2000)) };
    timings[0].end = .fromNanoseconds(500);
    timings[1].end = .fromNanoseconds(3000);
    var thread: ThreadTaskTimings = .{ .thread_name = "dispatch", .thread_id = 42, .timings = &timings, .stats = .{}, .total_pushed = 2 };
    const anchor: Instant = .fromNanoseconds(1000);
    var serialized = try SerializedThreadTaskTimings.convert(a, anchor, &thread);
    defer serialized.deinit(a);
    const data = try std.json.Stringify.valueAlloc(a, serialized, .{});
    defer a.free(data);
    const parsed = try std.json.parseFromSlice(SerializedThreadTaskTimings, a, data, .{});
    defer parsed.deinit();
    try testing.expectEqualDeep(serialized, parsed.value);
    try testing.expectEqual(0, parsed.value.timings[0].start);
    try testing.expectEqual(500, parsed.value.timings[0].duration);
    try testing.expectEqual(1000, parsed.value.timings[1].start);
    var collector = ProfilingCollector.init(a, anchor);
    defer collector.deinit();
    try testing.expectEqual(anchor, collector.startupTime());
    const first = try collector.collectUnseen(&.{ thread, thread });
    defer deinitSlice(a, first);
    try testing.expectEqual(1, first.len);
    thread.total_pushed = 8;
    const wrapped = try collector.collectUnseen(&.{thread});
    defer deinitSlice(a, wrapped);
    try testing.expectEqual(2, wrapped[0].new_timings.len);
    thread.total_pushed += 1;
    const advanced = try collector.collectUnseen(&.{thread});
    defer deinitSlice(a, advanced);
    try testing.expectEqual(1, advanced[0].new_timings.len);
}

test "lazy platform registration and the system clock" {
    const a = testing.allocator;
    const clock = systemClock(testing.io);
    const start = clock.now();
    try testing.expect(clock.utcNow().nanoseconds > 0);
    try updateRunningTask(start, .from(@src()));
    defer deinitThread();
    try saveTaskTiming();
    var result = try getCurrentThreadTimings(a, .only_completed);
    defer result.deinit(a);
    try testing.expectEqual(std.Thread.getCurrentId(), result.thread_id);
    try testing.expectEqual(0, result.total_pushed);
    try testing.expect(clock.now().nanoseconds >= start.nanoseconds);
}

test "failed nested start and failed trace append leave the outer poll and runnable accounting balanced" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try journal.installIsolated(a, clock.clock(), 16, 2);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    var failing = testing.FailingAllocator.init(a, .{});
    try initThread(failing.allocator(), null, clock.clock());
    defer deinitThread();
    var scope = traceScope();
    defer scope.deinit();
    const counter = journal.foregroundRunnableCounter();
    counter.queued();
    try updateRunningTask(.zero, .from(@src()));
    clock.advance(.fromMilliseconds(5));
    counter.queued();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, updateRunningTask(.zero, .from(@src())));
    try testing.expect(counter.hasRunnables());
    try testing.expectError(error.OutOfMemory, saveTaskTiming());
    try testing.expect(!counter.hasRunnables());
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    try testing.expectEqual(2, batch.entries.len);
    try testing.expectEqual(5, batch.entries[0].event.task_poll.pollDuration().toMilliseconds());
    try testing.expect(batch.entries[1].boundary == .idle);
}
