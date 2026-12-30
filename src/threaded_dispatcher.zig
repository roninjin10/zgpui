//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/src/platform/threaded_dispatcher.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Real parallel workers and a monotonic timer thread, with an explicitly
//! pumped main thread. The creating thread owns the dispatcher and calls
//! deinit to cancel pending work and join all workers. The allocator and Io
//! must be thread-safe and outlive every outstanding handle and waker.
//! A started synchronous job must be able to finish independently of shutdown.

const std = @import("std");
const builtin = @import("builtin");
const s = @import("scheduler.zig");
const core = @import("scheduler/core.zig");
const platform = @import("platform_scheduler.zig");
const Thread = std.Thread;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const List = std.DoublyLinkedList;
const Duration = Io.Duration;
const Priority = s.Priority;
const Runnable = platform.RunnableVariant;
const Queue = @import("queue.zig").PriorityQueue(Runnable, Priority);
const TimerHeap = std.PriorityQueue(TimerEntry, void, TimerEntry.order);

pub const PlatformDispatcher = platform.PlatformDispatcher;

const TimerEntry = struct {
    due: s.Instant,
    seq: u64,
    runnable: Runnable,

    fn order(_: void, a: TimerEntry, b: TimerEntry) std.math.Order {
        const due = std.math.order(a.due.nanoseconds, b.due.nanoseconds);
        return if (due == .eq) std.math.order(a.seq, b.seq) else due;
    }
};

/// The threaded benchmark dispatcher leaves OS priority at the platform
/// default, as upstream does. Supply configure_thread to install a native
/// priority policy before any dedicated body runs.
pub const Options = struct {
    /// Zero selects available parallelism. A pool always has at least two workers.
    workers: usize = 0,
    configure_thread: ?*const fn ([]const u8, s.ThreadPriority) void = null,
    profiler: ?platform.Profiler = null,
};

pub const ThreadedDispatcher = struct {
    allocator: Allocator,
    io: Io,
    options: Options,
    owner: Thread.Id,
    refs: Atomic(usize) = .init(1),

    // One lock serializes idle observations with publishing main work,
    // counting a due timer, and closing the queues. Queue consumers never
    // acquire it while holding a channel lock. No poll/drop runs locked.
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    timer_changed: Io.Condition = .init,
    generation: u64 = 0,
    inflight: usize = 0,
    stopping: bool = false,
    closed: bool = false,

    background: Queue.Sender,
    main: Queue.Endpoints,
    failed_main: List = .{},
    failed_count: usize = 0,
    parked: core.Parked = .{},
    live: *core.LiveTasks,
    workers: []Thread,
    blocking: Io.Group = .init,
    dedicated: List = .{},
    timers: TimerHeap = .empty,
    next_seq: u64 = 0,
    timer_thread: Thread = undefined,

    pub fn init(allocator: Allocator, io: Io) !*ThreadedDispatcher {
        return initWithOptions(allocator, io, .{});
    }

    pub fn initWithOptions(allocator: Allocator, io: Io, options: Options) !*ThreadedDispatcher {
        const self = try allocator.create(ThreadedDispatcher);
        errdefer allocator.destroy(self);
        var bg = try Queue.Receiver.init(allocator, io);
        defer bg.receiver.deinit();
        errdefer bg.sender.deinit();
        var main = try Queue.Receiver.init(allocator, io);
        errdefer main.deinit();
        const live = try core.LiveTasks.init(allocator, io);
        errdefer live.release();
        const count = @max(2, if (options.workers != 0) options.workers else Thread.getCpuCount() catch 2);
        const workers = try allocator.alloc(Thread, count);
        errdefer allocator.free(workers);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .owner = Thread.getCurrentId(),
            .background = bg.sender,
            .main = main,
            .live = live,
            .workers = workers,
        };
        var started: usize = 0;
        errdefer {
            bg.sender.deinit();
            for (workers[0..started]) |thread| thread.join();
        }
        for (workers, 0..) |*handle, i| {
            var receiver = bg.receiver.clone();
            errdefer receiver.deinit();
            handle.* = try Thread.spawn(.{}, worker, .{ self, receiver, i });
            started += 1;
        }
        self.timer_thread = try Thread.spawn(.{}, timing, .{self});
        return self;
    }

    pub fn backgroundExecutor(self: *ThreadedDispatcher) !@import("executor.zig").BackgroundExecutor {
        const ps = try platform.PlatformScheduler.init(self.dispatcher());
        defer ps.deinit();
        return .fromScheduler(ps.background());
    }
    fn wakeSession(ptr: *anyopaque) void {
        from(ptr).notify();
    }
    pub fn foregroundSession(self: *ThreadedDispatcher) !*s.ForegroundSession {
        self.assertOwner();
        return s.ForegroundSession.withWake(self.dispatcher(), .{ .context = self, .wake = wakeSession });
    }
    /// Borrowed dispatch interface. PlatformScheduler retains it automatically.
    pub fn dispatcher(self: *ThreadedDispatcher) PlatformDispatcher {
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .context = self,
            .lifetime = .{ .retain = retain, .release = release },
            .blocking_group = &self.blocking,
            .profiler = self.options.profiler,
            .vtable = &.{
                .is_main_thread = mainThread,
                .dispatch = sendBackground,
                .dispatch_blocking = sendBlocking,
                .dispatch_on_main_thread = sendMain,
                .dispatch_after = sendAfter,
                .spawn_dedicated_thread = launch,
            },
        };
    }

    fn from(ctx: *anyopaque) *ThreadedDispatcher {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        _ = from(ctx).refs.fetchAdd(1, .monotonic);
    }
    fn release(ctx: *anyopaque) void {
        const self = from(ctx);
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.live.release();
        self.allocator.destroy(self);
    }
    fn lock(self: *ThreadedDispatcher) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *ThreadedDispatcher) void {
        self.mutex.unlock(self.io);
    }
    fn mainThread(ctx: *anyopaque) bool {
        return from(ctx).isMainThread();
    }
    pub fn isMainThread(self: *ThreadedDispatcher) bool {
        return self.owner == Thread.getCurrentId();
    }
    fn assertOwner(self: *ThreadedDispatcher) void {
        if (!self.isMainThread()) @panic("Only the creating thread may pump or close ThreadedDispatcher");
    }
    fn signalLocked(self: *ThreadedDispatcher) void {
        self.generation +%= 1;
        self.changed.broadcast(self.io);
    }
    /// Signal a state transition from an untracked source that has no
    /// runnable to submit. Calling dispatchOnMainThread signals implicitly.
    pub fn notify(self: *ThreadedDispatcher) void {
        self.lock();
        self.signalLocked();
        self.unlock();
    }
    fn finish(self: *ThreadedDispatcher) void {
        self.lock();
        self.inflight -= 1;
        self.signalLocked();
        self.unlock();
    }

    fn sendBackground(ctx: *anyopaque, r: Runnable, priority: Priority) void {
        from(ctx).submit(r, priority, false);
    }
    fn sendBlocking(ctx: *anyopaque, r: Runnable) void {
        from(ctx).submit(r, .medium, true);
    }
    fn submit(self: *ThreadedDispatcher, r: Runnable, priority: Priority, blocking: bool) void {
        self.lock();
        if (self.stopping or !self.live.track(r, .backend)) {
            self.unlock();
            r.deinit();
            return;
        }
        self.inflight += 1;
        const result = if (blocking)
            self.blocking.concurrent(self.io, runBlocking, .{ self, r })
        else
            self.background.send(priority, r);
        self.unlock();
        result catch |err| {
            // Keep it counted through failure cleanup and any handoffs.
            defer self.finish();
            r.fail(err);
        };
    }
    fn runBlocking(self: *ThreadedDispatcher, r: Runnable) void {
        defer self.finish();
        self.lock();
        const cancel = self.stopping;
        self.unlock();
        if (cancel) r.deinit() else platform.runBlocking(r, self.options.profiler);
    }
    fn runCounted(self: *ThreadedDispatcher, r: Runnable) void {
        defer self.finish();
        if (self.options.profiler) |p| p.run(.cooperative, r) else r.run();
    }
    fn worker(self: *ThreadedDispatcher, receiver: Queue.Receiver, index: usize) void {
        var rx = receiver;
        defer rx.deinit();
        var name: [64]u8 = undefined;
        setThreadName(std.fmt.bufPrint(&name, "ThreadedDispatcherWorker-{d}", .{index}) catch unreachable);
        while (true) {
            const r = rx.pop() catch |err| switch (err) {
                error.Disconnected => return,
                error.Canceled => continue,
            };
            self.lock();
            const cancel = self.stopping;
            self.unlock();
            if (cancel) {
                r.deinit();
                self.finish();
            } else self.runCounted(r);
        }
    }

    fn sendMain(ctx: *anyopaque, r: Runnable, priority: Priority) void {
        const self = from(ctx);
        self.lock();
        if (self.closed) {
            self.unlock();
            // A late raw local submission must never be destroyed off-owner.
            // Send handles have no bound thread and can be reclaimed here.
            if (r.header.bound_thread) |owner| r.discardLocal(owner) else r.deinit();
            return;
        }
        self.main.sender.send(priority, r) catch |err| switch (err) {
            error.Disconnected => unreachable, // Both endpoints close under this lock.
            error.OutOfMemory => {
                // Even a rejected wake may own thread-affine state. The
                // intrusive link lets the main thread fail it without allocation.
                self.failed_main.append(&r.header.queue_node);
                self.failed_count += 1;
            },
        };
        self.signalLocked();
        self.unlock();
    }
    fn mainCountLocked(self: *ThreadedDispatcher) usize {
        return self.failed_count + self.main.receiver.len();
    }
    fn runOneMainTask(self: *ThreadedDispatcher) bool {
        self.lock();
        const failure = self.failed_main.popFirst();
        const next = if (failure) |node| blk: {
            self.failed_count -= 1;
            break :blk Runnable.fromNode(node);
        } else self.main.receiver.tryPop() catch null;
        self.unlock();
        const r = next orelse return false;
        if (self.stopping or failure != null) {
            self.parked.remove(r);
            if (self.stopping) r.deinit() else r.fail(error.OutOfMemory);
        } else {
            if (self.options.profiler) |p| p.begin(p.context, .cooperative, r.metadata());
            defer if (self.options.profiler) |p| p.end(p.context, .cooperative);
            self.parked.run(r, &self.stopping) catch {};
        }
        return true;
    }
    fn drainMainQueue(self: *ThreadedDispatcher) bool {
        var ran = false;
        while (self.runOneMainTask()) ran = true;
        return ran;
    }

    fn sendAfter(ctx: *anyopaque, duration: Duration, r: Runnable) !void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.DispatcherClosed;
        const due = core.deadline(.now(self.io, .awake), duration);
        try self.timers.push(self.allocator, .{ .due = due, .seq = self.next_seq, .runnable = r });
        self.next_seq +%= 1;
        self.timer_changed.signal(self.io);
    }
    fn timing(self: *ThreadedDispatcher) void {
        setThreadName("ThreadedDispatcherTimer");
        self.lock();
        defer self.unlock();
        while (!self.stopping) {
            const timer = self.timers.peek() orelse {
                self.timer_changed.waitUncancelable(self.io, &self.mutex);
                continue;
            };
            if (timer.due.nanoseconds > s.Instant.now(self.io, .awake).nanoseconds) {
                self.timer_changed.waitTimeout(self.io, &self.mutex, .{ .deadline = timer.due.withClock(.awake) }) catch {};
                continue;
            }
            // No observer can see a gap between the heap and inflight.
            const entry = self.timers.pop().?;
            self.inflight += 1;
            self.unlock();
            self.runCounted(entry.runnable);
            self.lock();
        }
    }
    fn dueLocked(self: *ThreadedDispatcher) bool {
        const next = self.timers.peek() orelse return false;
        return next.due.nanoseconds <= s.Instant.now(self.io, .awake).nanoseconds;
    }

    /// Cancel exactly the current heap. A sender's destructor can wake a
    /// waiter and recursively arm another timer, so detach the batch first.
    pub fn cancelPendingTimers(self: *ThreadedDispatcher) usize {
        retain(self);
        defer release(self);
        self.lock();
        var batch = self.timers;
        self.timers = .empty;
        self.timer_changed.signal(self.io);
        self.signalLocked();
        self.unlock();
        defer batch.deinit(self.allocator);
        const count = batch.count();
        for (batch.items) |entry| entry.runnable.deinit();
        return count;
    }

    /// Future deadlines and parked futures are idle. A due timer counts even
    /// if the timer thread has not yet been scheduled to run it.
    pub fn isIdle(self: *ThreadedDispatcher) bool {
        self.lock();
        defer self.unlock();
        return self.inflight == 0 and self.mainCountLocked() == 0 and !self.dueLocked();
    }
    /// Caller owns the diagnostic string.
    pub fn debugState(self: *ThreadedDispatcher, allocator: Allocator) ![]u8 {
        self.lock();
        const inflight = self.inflight;
        const timers = self.timers.count();
        const main = self.mainCountLocked() != 0;
        self.unlock();
        return std.fmt.allocPrint(allocator, "ThreadedDispatcher {{ inflight: {d}, pending_timers: {d}, main_queue_has_work: {} }}", .{ inflight, timers, main });
    }

    /// Drain work, including handoffs from running workers. Do not wait for
    /// deadlines in the future. The creating thread supplies the event loop.
    pub fn runUntilIdle(self: *ThreadedDispatcher) void {
        self.runUntilIdleWith(self, drainMainQueue);
    }
    /// Pump a coalesced session and the dispatcher's existing main queue.
    /// Check both while holding the wake lock before waiting for workers.
    pub fn runSessionUntilIdle(self: *ThreadedDispatcher, session: *s.ForegroundSession) void {
        self.assertOwner();
        retain(self);
        defer release(self);
        while (!self.stopping) {
            if (session.turn() or self.drainMainQueue()) continue;
            self.lock();
            defer self.unlock();
            if (self.stopping) return;
            if (session.rearmWake() == .more_work or self.mainCountLocked() != 0) continue;
            if (self.inflight == 0 and !self.dueLocked()) return;
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }
    /// run_turn(context) returns true if it made progress.
    pub fn runUntilIdleWith(self: *ThreadedDispatcher, context: anytype, comptime run_turn: anytype) void {
        self.assertOwner();
        retain(self);
        defer release(self);
        while (!self.stopping) {
            if (run_turn(context)) continue;
            self.lock();
            defer self.unlock();
            if (self.stopping) return;
            if (self.mainCountLocked() != 0) continue;
            if (self.inflight == 0 and !self.dueLocked()) return;
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }
    fn always(_: void) bool {
        return true;
    }
    fn nothing(_: void) void {}
    /// Run up to the initial queue length. Higher priority additions may
    /// overtake earlier work. Never wait on a worker or a future deadline.
    pub fn runReadyMainTasks(self: *ThreadedDispatcher) bool {
        return self.runReadyMainTasksWith({}, always, nothing);
    }
    /// Call should_continue(context) before and after_poll(context) after
    /// each poll. Both run outside the queue lock.
    pub fn runReadyMainTasksWith(self: *ThreadedDispatcher, context: anytype, comptime should_continue: anytype, comptime after_poll: anytype) bool {
        self.assertOwner();
        retain(self);
        defer release(self);
        self.lock();
        const count = self.mainCountLocked();
        self.unlock();
        var ran = false;
        for (0..count) |_| {
            if (self.stopping or !should_continue(context) or !self.runOneMainTask()) break;
            ran = true;
            after_poll(context);
        }
        return ran;
    }

    fn Result(comptime ready: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(ready)).@"fn".return_type.?).optional.child;
    }
    fn noFrames(_: anytype) bool {
        return false;
    }
    /// Wait across temporary quiescence. ready(context) returns ?T.
    pub fn runUntil(self: *ThreadedDispatcher, context: anytype, comptime ready: anytype) error{DispatcherClosed}!Result(ready) {
        return self.runUntilWithFrames(context, ready, noFrames);
    }
    /// Observe readiness between every poll and frame. A generation counter
    /// protects against external wakes arriving between the check and wait.
    pub fn runUntilWithFrames(self: *ThreadedDispatcher, context: anytype, comptime ready: anytype, comptime dispatch_frames: anytype) error{DispatcherClosed}!Result(ready) {
        self.assertOwner();
        retain(self);
        defer release(self);
        while (!self.stopping) {
            self.lock();
            const before = self.generation;
            self.unlock();
            if (ready(context)) |result| return result;
            const ran = self.runOneMainTask();
            if (ready(context)) |result| return result;
            if (dispatch_frames(context) or ran) continue;
            self.lock();
            defer self.unlock();
            if (self.generation != before or self.mainCountLocked() != 0 or self.stopping) continue;
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
        return error.DispatcherClosed;
    }

    const Dedicated = struct {
        node: List.Node = .{},
        thread: Thread = undefined,
        body: s.ThreadBody,
        control: s.ThreadControl,
        name: []u8,
        priority: s.ThreadPriority,
        configure: ?*const fn ([]const u8, s.ThreadPriority) void,
        done: Atomic(bool) = .init(false),

        fn fromNode(node: *List.Node) *Dedicated {
            return @alignCast(@fieldParentPtr("node", node));
        }
        fn run(self: *Dedicated) void {
            setThreadName(self.name);
            if (self.configure) |configure| configure(self.name, self.priority);
            self.body.run();
            self.done.store(true, .release);
        }
        fn join(self: *Dedicated, allocator: Allocator) void {
            self.thread.join();
            self.control.deinit();
            allocator.free(self.name);
            allocator.destroy(self);
        }
    };

    fn launch(ctx: *anyopaque, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) !void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.DispatcherClosed;
        var cursor = self.dedicated.first;
        while (cursor) |node| {
            cursor = node.next;
            const old = Dedicated.fromNode(node);
            if (old.done.load(.acquire)) {
                self.dedicated.remove(node);
                old.join(self.allocator);
            }
        }
        const job = try self.allocator.create(Dedicated);
        errdefer self.allocator.destroy(job);
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        job.* = .{
            .body = body,
            .control = body.control(),
            .priority = priority,
            .name = copy,
            .configure = self.options.configure_thread,
        };
        errdefer job.control.deinit();
        job.thread = try Thread.spawn(.{}, Dedicated.run, .{job});
        self.dedicated.append(&job.node);
    }

    /// Stop accepting work, deliver cancellation on the owning thread, and
    /// join workers. Retained platform views remain safe for late submissions.
    pub fn deinit(self: *ThreadedDispatcher) void {
        self.assertOwner();
        self.lock();
        if (self.stopping) {
            self.unlock();
            return;
        }
        self.stopping = true;
        self.timer_changed.signal(self.io);
        self.signalLocked();
        self.unlock();
        defer release(self);

        self.background.deinit();
        var cursor = self.dedicated.first;
        while (cursor) |node| : (cursor = node.next) Dedicated.fromNode(node).control.stop();
        self.live.close();
        _ = self.cancelPendingTimers();
        self.parked.cancelAll();
        // A producer can be between claiming a wake and publishing it. Do
        // not destroy the receiver until every parked local has returned.
        while (true) {
            _ = self.drainMainQueue();
            self.lock();
            defer self.unlock();
            if (self.mainCountLocked() != 0) continue;
            if (self.parked.list.first == null) {
                self.closed = true;
                self.main.deinit();
                break;
            }
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
        self.timer_thread.join();
        for (self.workers) |handle| handle.join();
        self.allocator.free(self.workers);
        self.blocking.await(self.io) catch {};
        while (self.dedicated.popFirst()) |node| Dedicated.fromNode(node).join(self.allocator);
    }
};

/// Set the current worker's native name before entering user code. OS name
/// limits differ. Truncate on a UTF-8 boundary and tolerate unavailable APIs.
fn setThreadName(name: []const u8) void {
    var buf: [Thread.max_name_len + 1]u8 = undefined;
    var len = @min(name.len, Thread.max_name_len);
    while (len > 0 and len < name.len and name[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(buf[0..len], name[0..len]);
    buf[len] = 0;
    const terminated = buf[0..len :0];
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => _ = std.c.pthread_setname_np(terminated.ptr),
        .freebsd => std.c.pthread_set_name_np(std.c.pthread_self(), terminated.ptr),
        .linux => _ = std.posix.prctl(.SET_NAME, .{@intFromPtr(terminated.ptr)}) catch {},
        .windows => {
            const win = std.os.windows;
            var wide: [Thread.max_name_len]u16 = undefined;
            const n = std.unicode.wtf8ToWtf16Le(&wide, terminated) catch return;
            _ = win.ntdll.NtSetInformationThread(win.GetCurrentThread(), .NameInformation, &win.UNICODE_STRING.init(wide[0..n]), @sizeOf(win.UNICODE_STRING));
        },
        else => {},
    }
}

const t = std.testing;
const exec = @import("executor.zig");

fn testDispatcher() !*ThreadedDispatcher {
    return ThreadedDispatcher.initWithOptions(t.allocator, t.io, .{ .workers = 2 });
}

const Where = struct {
    pub const Output = Thread.Id;
    pub fn poll(_: *@This(), _: s.Waker) s.Poll(Output) {
        return .{ .ready = Thread.getCurrentId() };
    }
    pub fn run(_: *@This()) Output {
        return Thread.getCurrentId();
    }
};

test "main, native pool, blocking and dedicated threads share a platform scheduler" {
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    try t.expect(fg.scheduler().context == bg.scheduler().context);
    try t.expect(!bg.isTest() and bg.isMainThread() and bg.numCpus() >= 1);
    try t.expect(d.isIdle());
    var local = try fg.spawn(Where{});
    defer local.deinit();
    try t.expect(!d.isIdle());
    try t.expectEqual(null, try fg.blockWithTimeout(.zero, &local));
    var worker = try bg.spawn(Where{});
    defer worker.deinit();
    var blocking = try bg.spawnBlocking(Where{});
    defer blocking.deinit();
    d.runUntilIdle();
    const main = try fg.blockOn(&local);
    const pooled = try fg.blockOn(&worker);
    const separate = try fg.blockOn(&blocking);
    try t.expectEqual(Thread.getCurrentId(), main);
    try t.expect(main != pooled and main != separate and separate != pooled);
    const dedicated = try bg.dedicatedExecutor();
    defer dedicated.deinit();
    var one = try dedicated.spawn(Where{});
    defer one.deinit();
    var two = try dedicated.spawn(Where{});
    defer two.deinit();
    const id = try fg.blockOn(&one);
    try t.expect(id != main and id != pooled);
    try t.expectEqual(id, try fg.blockOn(&two));
    try t.expect(d.isIdle());
}

const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

test "cancelling a started blocking task keeps it counted until a cooperative worker releases it" {
    const Work = struct {
        const State = @This();
        started: Io.Event = .unset,
        gate: Io.Event = .unset,
        done: Atomic(bool) = .init(false),

        const Blocking = struct {
            work: *State,
            pub const Output = void;
            pub fn run(self: *@This()) void {
                self.work.started.set(t.io);
                self.work.gate.waitTimeout(t.io, timeout) catch return;
                self.work.done.store(true, .release);
            }
        };
        const Release = struct {
            work: *State,
            pub const Output = void;
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
                self.work.gate.set(t.io);
                return .{ .ready = {} };
            }
        };
    };
    var work: Work = .{};
    const d = try testDispatcher();
    defer d.deinit();
    defer work.gate.set(t.io);
    const bg = try exec.BackgroundExecutor.init(d.dispatcher());
    defer bg.deinit();
    var job = try bg.spawnBlocking(Work.Blocking{ .work = &work });
    defer job.deinit();
    try work.started.waitTimeout(t.io, timeout);
    job.deinit();
    try t.expect(!d.isIdle());
    const state = try d.debugState(t.allocator);
    defer t.allocator.free(state);
    try t.expectEqualStrings("ThreadedDispatcher { inflight: 1, pending_timers: 0, main_queue_has_work: false }", state);
    var release = try bg.spawn(Work.Release{ .work = &work });
    release.detach();
    d.runUntilIdle();
    try t.expect(work.done.load(.acquire) and d.isIdle());
}

const Handoff = struct {
    gate: Io.Event = .unset,
    done: bool = false,
    owner: Thread.Id,
    dispatcher: *ThreadedDispatcher,

    const Sender = struct {
        handoff: *Handoff,
        signal: s.Timer.Sender,
        pub const Output = void;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            if (self.handoff.dispatcher.isMainThread()) return .{ .failed = error.WrongThread };
            self.handoff.gate.waitTimeout(t.io, timeout) catch |err| return .{ .failed = err };
            return .{ .ready = {} };
        }
        pub fn deinit(self: *@This()) void {
            self.signal.signal();
        }
        fn external(self: *@This()) void {
            defer self.deinit();
            std.debug.assert(self.poll(.noop) == .ready);
        }
    };
    const Waiter = struct {
        handoff: *Handoff,
        timer: s.Timer,
        release: bool,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            if (self.handoff.owner != Thread.getCurrentId()) return .{ .failed = error.WrongThread };
            const result = self.timer.poll(w);
            if (result == .ready) self.handoff.done = true;
            if (self.release) self.handoff.gate.set(t.io);
            return result;
        }
        pub fn deinit(self: *@This()) void {
            self.timer.deinit();
        }
    };
    fn ready(self: *Handoff) ?usize {
        return if (self.done) 42 else null;
    }
};

test "ready turns never wait for background handoffs and runUntilIdle includes all their main wakes" {
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    for (0..48) |i| {
        var state: Handoff = .{ .dispatcher = d, .owner = Thread.getCurrentId() };
        const pair = try s.Timer.init(t.allocator, t.io);
        var sender = try bg.spawn(Handoff.Sender{ .handoff = &state, .signal = pair.sender });
        defer sender.deinit();
        var waiter = try fg.spawn(Handoff.Waiter{ .handoff = &state, .timer = pair.timer, .release = i % 2 == 0 });
        defer waiter.deinit();
        if (i % 2 != 0) {
            try t.expect(d.runReadyMainTasks());
            try t.expect(!d.runReadyMainTasks() and !state.done and !d.isIdle());
            state.gate.set(t.io);
        }
        d.runUntilIdle();
        try t.expect(state.done and d.isIdle());
        try fg.blockOn(&sender);
        try fg.blockOn(&waiter);
    }
}

test "runUntil waits across quiescence for an external thread waking a parked local" {
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var state: Handoff = .{ .dispatcher = d, .owner = Thread.getCurrentId() };
    const pair = try s.Timer.init(t.allocator, t.io);
    var sender: Handoff.Sender = .{ .handoff = &state, .signal = pair.sender };
    var task = try fg.spawn(Handoff.Waiter{ .handoff = &state, .timer = pair.timer, .release = true });
    defer task.deinit();
    const producer = try Thread.spawn(.{}, Handoff.Sender.external, .{&sender});
    defer producer.join();
    try t.expectEqual(42, try d.runUntil(&state, Handoff.ready));
    try fg.blockOn(&task);
}

test "ready batches snapshot a count, callbacks reenter unlocked, and readiness preempts frames and requeues" {
    const Sweep = struct {
        const State = @This();
        dispatcher: *ThreadedDispatcher,
        polls: usize = 0,
        frames: usize = 0,
        after: usize = 0,
        stop: usize = 0,

        const Future = struct {
            state: *State,
            pub const Output = void;
            pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
                self.state.polls += 1;
                if (self.state.polls >= 10_000) return .{ .ready = {} };
                w.wakeByRef();
                return .pending;
            }
        };
        fn shouldContinue(self: *State) bool {
            return self.after < 1;
        }
        fn afterPoll(self: *State) void {
            std.debug.assert(!self.dispatcher.isIdle());
            self.after += 1;
        }
        fn ready(self: *State) ?usize {
            return if (self.polls >= self.stop) self.polls else null;
        }
        fn frame(self: *State) bool {
            self.frames += 1;
            return false;
        }
        fn turn(self: *State) bool {
            return self.dispatcher.runReadyMainTasks();
        }
    };
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var state: Sweep = .{ .dispatcher = d };
    var first = try fg.spawn(Sweep.Future{ .state = &state });
    defer first.deinit();
    try t.expect(d.runReadyMainTasks());
    try t.expectEqual(1, state.polls);
    try t.expect(d.runReadyMainTasks());
    try t.expectEqual(2, state.polls);
    var second = try fg.spawn(Sweep.Future{ .state = &state });
    defer second.deinit();
    try t.expect(d.runReadyMainTasksWith(&state, Sweep.shouldContinue, Sweep.afterPoll));
    try t.expectEqual(3, state.polls);
    try t.expectEqual(1, state.after);
    state.stop = 5;
    try t.expectEqual(5, try d.runUntilWithFrames(&state, Sweep.ready, Sweep.frame));
    try t.expectEqual(1, state.frames);
    try t.expectEqual(5, try d.runUntilWithFrames(&state, Sweep.ready, Sweep.frame));
    try t.expectEqual(1, state.frames);
    first.cancel();
    second.cancel();
    d.runUntilIdleWith(&state, Sweep.turn);
    try t.expectEqual(5, state.polls);
    try t.expect(d.isIdle());
}

test "real timers preempt distant deadlines, cancellation wakes parked work and handles abandoned receivers" {
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var wait = try bg.spawn(try bg.timer(.fromSeconds(60)));
    defer wait.deinit();
    var abandoned = try bg.timer(.fromSeconds(120));
    abandoned.deinit();
    var local = try fg.spawn(try bg.timer(.fromSeconds(90)));
    defer local.deinit();
    d.runUntilIdle();
    try t.expect(d.isIdle() and !wait.isReady() and !local.isReady());
    const start = bg.now();
    var early = try bg.spawn(try bg.timer(.fromMilliseconds(10)));
    defer early.deinit();
    try t.expect((try fg.blockWithTimeout(.fromSeconds(5), &early)) != null);
    try t.expect(start.durationTo(bg.now()).nanoseconds >= 10 * std.time.ns_per_ms);
    try t.expectEqual(3, d.cancelPendingTimers());
    d.runUntilIdle();
    try t.expect(wait.poll(.noop) == .ready and local.poll(.noop) == .ready);
    try t.expectEqual(0, d.cancelPendingTimers());
    try t.expect(d.isIdle());
}

test "timers with equal deadlines fire FIFO and due timers stay visible through follow-up work" {
    const History = struct {
        const State = @This();
        items: [8]usize = undefined,
        len: usize = 0,
        const Record = struct {
            history: *State,
            index: usize,
            send: exec.SendForegroundExecutor,
            pub const Output = void;
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
                self.history.items[self.history.len] = self.index;
                self.history.len += 1;
                var child = self.send.spawn(Where{}) catch |err| return .{ .failed = err };
                child.detach();
                return .{ .ready = {} };
            }
        };
    };
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const send = fg.toSend();
    defer send.deinit();
    var history: History = .{};
    const builder = s.RunnableBuilder.init(t.allocator, t.io);
    {
        d.lock();
        defer d.unlock();
        const due = s.Instant.now(t.io, .awake);
        for ([_]usize{ 5, 2, 4, 3, 0, 6, 1, 7 }) |i| {
            var job = try builder.spawn(History.Record{ .history = &history, .index = i, .send = send }, fg.scheduler().schedule(.{}));
            job.task.detach();
            errdefer job.runnable.deinit();
            try d.timers.push(t.allocator, .{ .due = due, .seq = i, .runnable = job.runnable });
        }
        try t.expect(d.dueLocked());
        d.timer_changed.signal(d.io);
    }
    d.runUntilIdle();
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, history.items[0..history.len]);
    try t.expect(d.isIdle());
}

test "weighted main queue mixes idle, normal and high submissions in the reference order" {
    const Record = struct {
        log: *std.ArrayList(usize),
        id: usize,
        pub const Output = void;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.log.appendAssumeCapacity(self.id);
            return .{ .ready = {} };
        }
    };
    const d = try testDispatcher();
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var reference = try @import("queue.zig").PriorityQueue(usize, Priority).Receiver.init(t.allocator, t.io);
    defer reference.deinit();
    var log: std.ArrayList(usize) = .empty;
    defer log.deinit(t.allocator);
    const count = 256;
    try log.ensureTotalCapacity(t.allocator, count);
    var rng = std.Random.DefaultPrng.init(0x8033604);
    for (0..count) |i| {
        const future = Record{ .log = &log, .id = i };
        const priority = ([_]Priority{ .low, .medium, .high })[rng.random().uintLessThan(usize, 3)];
        try reference.sender.send(priority, i);
        var task = switch (priority) {
            .medium => try fg.spawnWithPriority(.high, future),
            .low => try fg.spawnWhenIdle(.zero, future),
            .high => blk: {
                const job = try s.RunnableBuilder.init(t.allocator, t.io).spawn(future, fg.scheduler().schedule(.{}));
                d.dispatcher().dispatchOnMainThread(job.runnable, .high);
                break :blk job.task;
            },
            .realtime_audio => unreachable,
        };
        task.detach();
    }
    d.runUntilIdle();
    try t.expectEqual(count, log.items.len);
    for (log.items) |id| try t.expectEqual(id, (try reference.receiver.tryPop()).?);
}

const DedicatedRoot = struct {
    gate: *s.Timer,
    done: *Io.Event,
    child_thread: *Thread.Id,
    dropped_on: *Thread.Id,
    const Child = struct {
        parent: DedicatedRoot,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            const status = self.parent.gate.poll(w);
            if (status == .ready) {
                self.parent.child_thread.* = Thread.getCurrentId();
                self.parent.done.set(t.io);
            }
            return status;
        }
    };
    pub const Future = struct {
        local: s.LocalExecutor,
        parent: DedicatedRoot,
        origin: Thread.Id,
        id: ?s.Task(Thread.Id) = null,
        pub const Output = Thread.Id;

        pub fn poll(self: *@This(), w: s.Waker) s.Poll(Output) {
            if (self.id == null) self.id = self.local.spawnWhenIdle(null, Where{}) catch |err| return .{ .failed = err };
            switch (self.id.?.poll(w)) {
                .ready => |id| {
                    if (id != self.origin or id != Thread.getCurrentId()) return .{ .failed = error.AffinityLost };
                    var child = self.local.spawn(Child{ .parent = self.parent }) catch |err| return .{ .failed = err };
                    child.detach();
                    return .{ .ready = id };
                },
                .pending => return .pending,
                .failed => |err| return .{ .failed = err },
                .cancelled => return .cancelled,
            }
        }
        pub fn deinit(self: *@This()) void {
            if (self.id) |*id| id.deinit();
            self.parent.dropped_on.* = Thread.getCurrentId();
        }
    };
    pub fn start(self: *DedicatedRoot, local: s.LocalExecutor) Future {
        return .{ .local = local, .parent = self.*, .origin = Thread.getCurrentId() };
    }
};

threadlocal var dedicated_priority: ?s.ThreadPriority = null;
threadlocal var dedicated_named: bool = false;

fn configureForTest(name: []const u8, priority: s.ThreadPriority) void {
    dedicated_named = std.mem.eql(u8, name, "gpui-worker");
    dedicated_priority = priority;
}

test "named dedicated policy precedes polling, idle children stay pinned and detached children outlive their root" {
    const Policy = struct {
        pub const Output = s.ThreadPriority;
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(Output) {
            if (!dedicated_named) return .{ .failed = error.MissingName };
            return .{ .ready = dedicated_priority.? };
        }
    };
    var gate = try s.Timer.init(t.allocator, t.io);
    defer gate.timer.deinit();
    var done: Io.Event = .unset;
    var child_thread: Thread.Id = undefined;
    var dropped_on: Thread.Id = undefined;
    const d = try ThreadedDispatcher.initWithOptions(t.allocator, t.io, .{ .workers = 2, .configure_thread = configureForTest });
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    const dedicated = try bg.dedicated().name("gpui-worker").priority(Priority.high).executor();
    defer dedicated.deinit();
    var policy = try dedicated.spawn(Policy{});
    defer policy.deinit();
    try t.expectEqual(s.ThreadPriority.user_interactive, try fg.blockOn(&policy));
    var root = try bg.spawnDedicatedWithPriority(.high, DedicatedRoot{
        .gate = &gate.timer,
        .done = &done,
        .child_thread = &child_thread,
        .dropped_on = &dropped_on,
    });
    defer root.deinit();
    const id = (try fg.blockWithTimeout(.fromSeconds(5), &root)) orelse return error.Timeout;
    try t.expectEqual(id, dropped_on);
    try t.expect(id != Thread.getCurrentId() and !done.isSet());
    gate.sender.signal();
    try done.waitTimeout(t.io, timeout);
    try t.expectEqual(id, child_thread);
}

const Park = struct {
    slot: *?s.Waker,
    dropped: *?Thread.Id,
    pub const Output = void;
    pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
        if (self.slot.* == null) self.slot.* = w.clone();
        return .pending;
    }
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.dropped.* == null);
        self.dropped.* = Thread.getCurrentId();
    }
};

test "shutdown reclaims parked tasks, closes retained views and races foreign wakes on the owner" {
    for (0..16) |_| {
        var slots: [3]?s.Waker = @splat(null);
        var dropped: [3]?Thread.Id = @splat(null);
        const d = try testDispatcher();
        var open = true;
        defer if (open) d.deinit();
        const fg = try exec.ForegroundExecutor.init(d.dispatcher());
        defer fg.deinit();
        const bg = fg.backgroundExecutor();
        defer bg.deinit();
        const send = fg.toSend();
        defer send.deinit();
        var local = try fg.spawn(Park{ .slot = &slots[0], .dropped = &dropped[0] });
        local.detach();
        var pooled = try bg.spawn(Park{ .slot = &slots[1], .dropped = &dropped[1] });
        defer pooled.deinit();
        const dedicated = try bg.dedicatedExecutor();
        defer dedicated.deinit();
        var parked = try dedicated.spawn(Park{ .slot = &slots[2], .dropped = &dropped[2] });
        parked.detach();
        var marker = try dedicated.spawn(Where{});
        defer marker.deinit();
        const worker = try fg.blockOn(&marker);
        var timer = try bg.timer(.fromSeconds(120));
        defer timer.deinit();
        d.runUntilIdle();
        try t.expect(slots[0] != null and slots[1] != null and slots[2] != null);
        const producer = try Thread.spawn(.{}, s.Waker.wake, .{slots[0].?});
        d.deinit();
        open = false;
        producer.join();
        try t.expectEqual(Thread.getCurrentId(), dropped[0].?);
        try t.expect(dropped[1] != null);
        try t.expectEqual(worker, dropped[2].?);
        try t.expect(pooled.poll(.noop) == .cancelled);
        try t.expect(timer.poll(.noop) == .ready);
        slots[1].?.wake();
        slots[2].?.wake();
        try t.expectError(error.DispatcherClosed, bg.dedicatedExecutor());
        try t.expectError(error.DispatcherClosed, bg.timer(.fromSeconds(1)));
        var rejected = try send.spawn(Where{});
        try t.expect(rejected.poll(.noop) == .cancelled);
        var remote = try bg.spawn(Where{});
        try t.expect(remote.poll(.noop) == .cancelled);
        var after = try fg.spawn(Where{});
        try t.expect(after.poll(.noop) == .cancelled);
    }
}

test "profiler observes metadata, foreground requeues and matching cooperative and blocking intervals" {
    const Counts = struct {
        queued: Atomic(usize) = .init(0),
        started: Atomic(usize) = .init(0),
        ended: Atomic(usize) = .init(0),
        blocking: Atomic(usize) = .init(0),
        located: Atomic(usize) = .init(0),

        fn cast(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn enqueue(ctx: *anyopaque) void {
            _ = cast(ctx).queued.fetchAdd(1, .monotonic);
        }
        fn begin(ctx: *anyopaque, kind: platform.Profiler.Kind, meta: *const s.RunnableMeta) void {
            const c = cast(ctx);
            _ = c.started.fetchAdd(1, .monotonic);
            if (kind == .blocking) _ = c.blocking.fetchAdd(1, .monotonic);
            if (meta.location != null) _ = c.located.fetchAdd(1, .monotonic);
        }
        fn end(ctx: *anyopaque, _: platform.Profiler.Kind) void {
            _ = cast(ctx).ended.fetchAdd(1, .monotonic);
        }
    };
    var c: Counts = .{};
    const d = try ThreadedDispatcher.initWithOptions(t.allocator, t.io, .{
        .workers = 2,
        .profiler = .{ .context = &c, .queued = Counts.enqueue, .begin = Counts.begin, .end = Counts.end },
    });
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var local = try fg.spawnAt(@src(), s.Yield{});
    local.detach();
    var worker = try bg.spawnAt(@src(), Where{});
    worker.detach();
    var blocking = try bg.spawnBlocking(Where{});
    blocking.detach();
    var timer = try bg.timer(.fromMilliseconds(1));
    defer timer.deinit();
    try fg.blockOn(&timer);
    d.runUntilIdle();
    try t.expectEqual(2, c.queued.load(.acquire));
    // Two local polls, the worker, and the delayed timer carry metadata.
    try t.expectEqual(4, c.located.load(.acquire));
    try t.expectEqual(5, c.started.load(.acquire));
    try t.expectEqual(5, c.ended.load(.acquire));
    try t.expectEqual(1, c.blocking.load(.acquire));
}

// checkAllAllocationFailures' bookkeeping is single-threaded. Serialize
// access while both queue consumers and the owner may release allocations.
const LockedAllocator = struct {
    inner: Allocator,
    mutex: Io.Mutex = .init,

    fn allocator(self: *LockedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = free,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
        } };
    }
    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(t.io);
        defer self.mutex.unlock(t.io);
        return self.inner.rawAlloc(len, alignment, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(t.io);
        defer self.mutex.unlock(t.io);
        self.inner.rawFree(memory, alignment, ret);
    }
};

fn threadedAllocations(allocator: Allocator) !void {
    var locked: LockedAllocator = .{ .inner = allocator };
    const d = try ThreadedDispatcher.initWithOptions(locked.allocator(), t.io, .{ .workers = 2 });
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var timer = try bg.timer(.fromSeconds(120));
    defer timer.deinit();
    var local = try fg.spawn(Where{});
    defer local.deinit();
    d.runUntilIdle();
    _ = try fg.blockOn(&local);
    var remote = try bg.spawnWithPriority(.high, Where{});
    defer remote.deinit();
    d.runUntilIdle();
    _ = try fg.blockOn(&remote);
    const dedicated = try bg.dedicated().name("allocation").executor();
    defer dedicated.deinit();
}

test "threaded startup, queue refusal, heap insertion and dedicated launch unwind every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, threadedAllocations, .{});
}

test "a foreign wake rejected for allocation failure destroys the local capture on its owner" {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var locked: LockedAllocator = .{ .inner = failing.allocator() };
    const d = try ThreadedDispatcher.initWithOptions(locked.allocator(), t.io, .{ .workers = 2 });
    defer d.deinit();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var slot: ?s.Waker = null;
    var dropped: ?Thread.Id = null;
    // Fill the queue's spare capacity with ordinary work so the wake needs
    // to grow it. The first refused submission also verifies the fallback.
    var local = try fg.spawn(Park{ .slot = &slot, .dropped = &dropped });
    defer local.deinit();
    d.runUntilIdle();
    const builder = s.RunnableBuilder.init(t.allocator, t.io);
    failing.fail_index = failing.alloc_index;
    while (d.failed_count == 0) {
        var item = try builder.spawn(Where{}, fg.inner.destination);
        item.task.detach();
        item.runnable.schedule();
    }
    (try Thread.spawn(.{}, s.Waker.wake, .{slot.?})).join();
    try t.expectEqual(2, d.failed_count);
    try t.expect(dropped == null);
    d.runUntilIdle();
    try t.expectEqual(Thread.getCurrentId(), dropped.?);
    try t.expectEqual(error.OutOfMemory, local.poll(.noop).failed);
    try t.expect(d.isIdle());
}

test "shutdown within a main poll cancels that poll and queued work without reentering either" {
    const Close = struct {
        dispatcher: *ThreadedDispatcher,
        dropped: *bool,
        pub const Output = void;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.dispatcher.deinit();
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.dropped.* = true;
        }
    };
    const d = try testDispatcher();
    const fg = try exec.ForegroundExecutor.init(d.dispatcher());
    defer fg.deinit();
    var dropped = false;
    var first = try fg.spawn(Close{ .dispatcher = d, .dropped = &dropped });
    defer first.deinit();
    var second = try fg.spawn(Where{});
    defer second.deinit();
    d.runUntilIdle();
    try t.expect(dropped and first.poll(.noop) == .cancelled and second.poll(.noop) == .cancelled);
}

test "runUntil observes an external notification between a readiness check and sleeping" {
    const Check = struct {
        dispatcher: *ThreadedDispatcher,
        polls: usize = 0,
        fn ready(self: *@This()) ?usize {
            self.polls += 1;
            if (self.polls == 2) self.dispatcher.notify();
            return if (self.polls == 3) self.polls else null;
        }
    };
    const d = try testDispatcher();
    defer d.deinit();
    var check: Check = .{ .dispatcher = d };
    try t.expectEqual(3, try d.runUntil(&check, Check.ready));
}

test "foreground session closes concurrent wakes on owner and isolates other sessions" {
    const d = try testDispatcher();
    defer d.deinit();
    const bg = try d.backgroundExecutor();
    defer bg.deinit();
    const peer = try d.foregroundSession();
    defer peer.deinit();
    const other = peer.executor();
    defer other.deinit();
    var marker = try other.spawn(Where{});
    defer marker.deinit();
    for (0..64) |_| {
        const session = try d.foregroundSession();
        defer session.deinit();
        const fg = session.executor();
        defer fg.deinit();
        var slot: ?s.Waker = null;
        var dropped: ?Thread.Id = null;
        var local = try fg.spawn(Park{ .slot = &slot, .dropped = &dropped });
        defer local.deinit();
        d.runSessionUntilIdle(session);
        try t.expect(!marker.isReady());
        const producer = try Thread.spawn(.{}, s.Waker.wake, .{slot.?});
        session.close();
        producer.join();
        try t.expectEqual(Thread.getCurrentId(), dropped.?);
        try t.expect(!session.hasPendingTurns());
        try t.expect(local.poll(.noop) == .cancelled);
        var rejected = try fg.spawn(Where{});
        defer rejected.deinit();
        try t.expect(rejected.poll(.noop) == .cancelled);
    }
    d.runSessionUntilIdle(peer);
    try t.expectEqual(Thread.getCurrentId(), try other.blockOn(&marker));
}
