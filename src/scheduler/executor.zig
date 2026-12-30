//! Zig rewrite of crates/gpui_scheduler/src/{gpui_scheduler,executor}.rs,
//! zed-industries/gpui, Apache-2.0. Platform adapters implement Scheduler.VTable.

const std = @import("std");
const c = @import("core.zig");
const Io = std.Io;
const Thread = std.Thread;
const Allocator = std.mem.Allocator;
const SessionId = c.SessionId;
const Schedule = c.Schedule;
const Task = c.Task;
const Duration = c.Duration;
const Runnable = c.Runnable;
const Poll = c.Poll;
const Timer = c.Timer;
const Waker = c.Waker;
const DedicatedOptions = c.DedicatedOptions;
const Builder = c.RunnableBuilder;

// Keep "never" representable in native clocks, including signed GCD delays.
fn boundedDelay(duration: Duration) Duration {
    const limit = Duration.fromSeconds(30 * 365 * 24 * 60 * 60);
    return if (duration.nanoseconds > limit.nanoseconds) limit else duration;
}

/// A borrowed, pinned future used only for the duration of block.
pub const BlockingFuture = struct {
    context: *anyopaque,
    poll_fn: *const fn (*anyopaque, Waker) Poll(void),

    pub fn poll(self: BlockingFuture, w: Waker) anyerror!bool {
        return switch (self.poll_fn(self.context, w)) {
            .ready => true,
            .pending => false,
            .cancelled => error.TaskCancelled,
            .failed => |err| err,
        };
    }
};

/// A borrowed backend interface. Executors retain it. enqueue consumes a
/// runnable and routes it by session_id, policy, blocking and priority.
/// start_dedicated must return immediately, even when startup is deferred.
pub const Scheduler = struct {
    allocator: Allocator,
    io: Io,
    context: *anyopaque,
    vtable: *const VTable,
    lifetime: c.Lifetime = .{},

    pub const VTable = struct {
        is_main_thread: *const fn (*anyopaque) bool,
        num_cpus: *const fn (*anyopaque) usize,
        enqueue: *const fn (*anyopaque, Runnable, c.ScheduleInfo) void,
        timer: *const fn (*anyopaque, Duration) anyerror!Timer,
        read_clock: *const fn (*anyopaque, Io.Clock) c.Instant,
        start_dedicated: *const fn (*anyopaque, DedicatedOptions) anyerror!DedicatedExecutor,
        block: *const fn (*anyopaque, ?SessionId, BlockingFuture, ?Duration) anyerror!bool,
        idle_time_remaining: ?*const fn (*anyopaque) ?Duration = null,
        as_test: ?*const fn (*anyopaque) *@import("test_scheduler.zig").TestScheduler = null,
    };

    pub fn clone(self: Scheduler) Scheduler {
        self.lifetime.retain(self.context);
        return self;
    }
    pub fn deinit(self: Scheduler) void {
        self.lifetime.release(self.context);
    }
    pub fn isMainThread(self: Scheduler) bool {
        return self.vtable.is_main_thread(self.context);
    }
    pub fn numCpus(self: Scheduler) usize {
        return self.vtable.num_cpus(self.context);
    }
    pub fn asTest(self: Scheduler) ?*@import("test_scheduler.zig").TestScheduler {
        return (self.vtable.as_test orelse return null)(self.context);
    }
    pub fn isTest(self: Scheduler) bool {
        return self.vtable.as_test != null;
    }
    pub fn clock(self: Scheduler) c.Clock {
        return .{ .context = self.context, .read = self.vtable.read_clock, .lifetime = self.lifetime };
    }
    pub fn idleTimeRemaining(self: Scheduler) ?Duration {
        return (self.vtable.idle_time_remaining orelse return null)(self.context);
    }
    pub fn scheduleLocal(self: Scheduler, id: SessionId, r: Runnable, policy: c.LocalDispatch) void {
        self.vtable.enqueue(self.context, r, .{ .session_id = id, .policy = policy });
    }
    pub fn scheduleBackgroundWithPriority(self: Scheduler, r: Runnable, priority: c.Priority) void {
        self.vtable.enqueue(self.context, r, .{ .priority = priority });
    }
    pub fn scheduleBackground(self: Scheduler, r: Runnable) void {
        self.scheduleBackgroundWithPriority(r, .medium);
    }
    pub fn scheduleBlocking(self: Scheduler, r: Runnable) void {
        self.vtable.enqueue(self.context, r, .{ .blocking = true });
    }
    pub fn schedule(self: Scheduler, info: c.ScheduleInfo) Schedule {
        return .{ .context = self.context, .enqueue = self.vtable.enqueue, .lifetime = self.lifetime, .info = info };
    }
    pub fn timer(self: Scheduler, duration: Duration) !Timer {
        if (duration.nanoseconds <= 0) return .{};
        return self.vtable.timer(self.context, boundedDelay(duration));
    }
    pub fn startDedicatedSession(self: Scheduler, options: DedicatedOptions) !DedicatedExecutor {
        return self.vtable.start_dedicated(self.context, options);
    }
    pub fn block(self: Scheduler, session: ?SessionId, future: BlockingFuture, timeout: ?Duration) anyerror!bool {
        return self.vtable.block(self.context, session, future, if (timeout) |d| boundedDelay(d) else null);
    }

    /// Returns null at timeout. The caller retains the pinned future and can
    /// resume polling it later. An error leaves cleanup to the caller too.
    pub fn blockWithTimeout(self: Scheduler, session: ?SessionId, timeout: ?Duration, future: anytype) anyerror!?@TypeOf(future.*).Output {
        const T = @TypeOf(future.*).Output;
        const Adapter = struct {
            source: @TypeOf(future),
            output: T = undefined,
            fn poll(ctx: *anyopaque, w: Waker) Poll(void) {
                const adapter: *@This() = @ptrCast(@alignCast(ctx));
                return switch (adapter.source.poll(w)) {
                    .ready => |value| blk: {
                        adapter.output = value;
                        break :blk .{ .ready = {} };
                    },
                    .pending => .pending,
                    .cancelled => .cancelled,
                    .failed => |err| .{ .failed = err },
                };
            }
        };
        var adapter: Adapter = .{ .source = future };
        if (try self.block(session, .{ .context = &adapter, .poll_fn = Adapter.poll }, timeout)) return adapter.output;
        return null;
    }
    pub fn blockOn(self: Scheduler, future: anytype) anyerror!@TypeOf(future.*).Output {
        return (try self.blockWithTimeout(null, null, future)) orelse error.Incomplete;
    }
};

fn submit(s: Scheduler, dest: Schedule, bound: ?Thread.Id, address: usize, location: ?std.lang.SourceLocation, future: anytype) !Task(@TypeOf(future).Output) {
    var builder = Builder.init(s.allocator, s.io);
    builder.bound_thread = bound;
    builder.meta = .{ .location = location, .return_address = address, .spawned = .{ .instant = .now(s.io, .awake) } };
    const pair = try builder.spawn(future, dest);
    pair.runnable.schedule();
    return pair.task;
}

/// Thread-affine owner of one session. All spawn calls move their future
/// on success. A custom destination receives idle submissions as normal work.
pub const LocalExecutor = struct {
    backend: Scheduler,
    session_id: SessionId,
    destination: Schedule,
    owner: Thread.Id,
    custom: bool,

    pub fn forSession(s: Scheduler, id: SessionId) LocalExecutor {
        if (s.asTest()) |t| t.assertOwner();
        var local = init(id, s, s.schedule(.{ .session_id = id }));
        local.custom = false;
        return local;
    }
    pub fn init(id: SessionId, s: Scheduler, dispatch: Schedule) LocalExecutor {
        var dest = dispatch.clone();
        dest.info = .{ .session_id = id };
        return .{ .backend = s.clone(), .session_id = id, .destination = dest, .owner = c.currentThreadId(), .custom = true };
    }
    pub fn clone(self: LocalExecutor) LocalExecutor {
        self.check();
        var copy = self;
        copy.backend = self.backend.clone();
        copy.destination = self.destination.clone();
        return copy;
    }
    pub fn deinit(self: LocalExecutor) void {
        self.check();
        self.destination.deinit();
        self.backend.deinit();
    }
    fn check(self: LocalExecutor) void {
        if (self.owner != c.currentThreadId()) @panic("LocalExecutor used on a foreign thread. Submit through toSend()");
    }
    pub fn toSend(self: LocalExecutor) SendLocalExecutor {
        self.check();
        return .{ .backend = self.backend.clone(), .destination = self.destination.clone() };
    }
    pub fn sessionId(self: LocalExecutor) SessionId {
        return self.session_id;
    }
    pub fn scheduler(self: LocalExecutor) Scheduler {
        return self.backend;
    }
    pub fn isTest(self: LocalExecutor) bool {
        return self.backend.isTest();
    }
    pub fn spawn(self: LocalExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        self.check();
        return submit(self.backend, self.destination, self.owner, @returnAddress(), null, future);
    }
    pub fn spawnAt(self: LocalExecutor, location: std.lang.SourceLocation, future: anytype) !Task(@TypeOf(future).Output) {
        self.check();
        return submit(self.backend, self.destination, self.owner, @returnAddress(), location, future);
    }
    pub fn spawnWhenIdle(self: LocalExecutor, timeout: ?Duration, future: anytype) !Task(@TypeOf(future).Output) {
        self.check();
        var dest = self.destination;
        if (!self.custom) dest.info.policy = .{ .when_idle = timeout };
        return submit(self.backend, dest, self.owner, @returnAddress(), null, future);
    }
    pub fn spawnWithDispatch(self: LocalExecutor, future: anytype, dispatch: Schedule) !Task(@TypeOf(future).Output) {
        self.check();
        var dest = dispatch;
        dest.info = .{ .session_id = self.session_id };
        return submit(self.backend, dest, self.owner, @returnAddress(), null, future);
    }
    pub fn blockOn(self: LocalExecutor, future: anytype) anyerror!@TypeOf(future.*).Output {
        self.check();
        return (try self.backend.blockWithTimeout(self.session_id, null, future)) orelse error.Incomplete;
    }
    pub fn blockWithTimeout(self: LocalExecutor, timeout: Duration, future: anytype) anyerror!?@TypeOf(future.*).Output {
        self.check();
        return self.backend.blockWithTimeout(self.session_id, timeout, future);
    }
    pub fn timer(self: LocalExecutor, duration: Duration) !Timer {
        return self.backend.timer(duration);
    }
    pub fn background(self: LocalExecutor) BackgroundExecutor {
        return .init(self.backend);
    }
    pub fn utcNow(self: LocalExecutor) c.SystemTime {
        return self.backend.clock().utcNow();
    }
    pub fn now(self: LocalExecutor) c.Instant {
        return self.backend.clock().now();
    }
    pub fn dedicated(self: LocalExecutor) DedicatedBuilder {
        return .{ .backend = self.backend };
    }
    pub fn spawnDedicated(self: LocalExecutor, factory: anytype) !Task(@TypeOf(factory).Future.Output) {
        return self.dedicated().spawn(factory);
    }
};

/// Use from any thread for futures and results safe to move between threads.
pub const SendLocalExecutor = struct {
    backend: Scheduler,
    destination: Schedule,
    pub fn clone(self: SendLocalExecutor) SendLocalExecutor {
        return .{ .backend = self.backend.clone(), .destination = self.destination.clone() };
    }
    pub fn deinit(self: SendLocalExecutor) void {
        self.destination.deinit();
        self.backend.deinit();
    }
    pub fn spawn(self: SendLocalExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return submit(self.backend, self.destination, null, @returnAddress(), null, future);
    }
};

/// Synchronous work declares Output and run(*Self) Output.
fn Blocking(comptime Work: type) type {
    return struct {
        work: Work,
        pub const Output = Work.Output;
        pub fn poll(self: *@This(), _: Waker) Poll(Output) {
            return .{ .ready = self.work.run() };
        }
        pub fn deinit(self: *@This()) void {
            c.dropValue(&self.work);
        }
    };
}

pub const BackgroundExecutor = struct {
    backend: Scheduler,
    pub fn init(s: Scheduler) BackgroundExecutor {
        return .{ .backend = s.clone() };
    }
    pub fn clone(self: BackgroundExecutor) BackgroundExecutor {
        return init(self.backend);
    }
    pub fn deinit(self: BackgroundExecutor) void {
        self.backend.deinit();
    }
    pub fn scheduler(self: BackgroundExecutor) Scheduler {
        return self.backend;
    }
    pub fn isTest(self: BackgroundExecutor) bool {
        return self.backend.isTest();
    }
    pub fn spawn(self: BackgroundExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return submit(self.backend, self.backend.schedule(.{}), null, @returnAddress(), null, future);
    }
    pub fn spawnAt(self: BackgroundExecutor, location: std.lang.SourceLocation, future: anytype) !Task(@TypeOf(future).Output) {
        return submit(self.backend, self.backend.schedule(.{}), null, @returnAddress(), location, future);
    }
    pub fn spawnWithPriority(self: BackgroundExecutor, priority: c.Priority, future: anytype) !Task(@TypeOf(future).Output) {
        if (priority == .realtime_audio) return self.spawnRealtime(future);
        return submit(self.backend, self.backend.schedule(.{ .priority = priority }), null, @returnAddress(), null, future);
    }
    pub fn spawnRealtime(self: BackgroundExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        const executor = try self.dedicated().priority(c.ThreadPriority.high).executor();
        defer executor.deinit();
        return executor.submitOne(future, false, @returnAddress());
    }
    pub fn spawnBlocking(self: BackgroundExecutor, work: anytype) !Task(@TypeOf(work).Output) {
        return submit(self.backend, self.backend.schedule(.{ .blocking = true }), null, @returnAddress(), null, Blocking(@TypeOf(work)){ .work = work });
    }
    pub fn timer(self: BackgroundExecutor, duration: Duration) !Timer {
        return self.backend.timer(duration);
    }
    pub fn now(self: BackgroundExecutor) c.Instant {
        return self.backend.clock().now();
    }
    pub fn utcNow(self: BackgroundExecutor) c.SystemTime {
        return self.backend.clock().utcNow();
    }
    pub fn dedicated(self: BackgroundExecutor) DedicatedBuilder {
        return .{ .backend = self.backend };
    }
    pub fn spawnDedicated(self: BackgroundExecutor, factory: anytype) !Task(@TypeOf(factory).Future.Output) {
        return self.dedicated().spawn(factory);
    }
    pub fn spawnDedicatedWithPriority(self: BackgroundExecutor, priority: c.ThreadPriority, factory: anytype) !Task(@TypeOf(factory).Future.Output) {
        return self.dedicated().priority(priority).spawn(factory);
    }
};

/// A borrowed builder. Options and thread name must live through submission.
pub const DedicatedBuilder = struct {
    backend: Scheduler,
    options: DedicatedOptions = .{},
    pub fn name(self: DedicatedBuilder, thread_name: []const u8) DedicatedBuilder {
        var copy = self;
        copy.options.name = thread_name;
        return copy;
    }
    pub fn priority(self: DedicatedBuilder, p: anytype) DedicatedBuilder {
        var copy = self;
        copy.options.priority = if (@TypeOf(p) == c.Priority) .fromPriority(p) else p;
        return copy;
    }
    pub fn executor(self: DedicatedBuilder) !DedicatedExecutor {
        return self.backend.startDedicatedSession(self.options);
    }

    /// factory.start receives a borrowed LocalExecutor on the first worker
    /// poll. The returned Future may hold local state across suspensions.
    pub fn spawn(self: DedicatedBuilder, factory: anytype) !Task(@TypeOf(factory).Future.Output) {
        const F = @TypeOf(factory);
        const Root = struct {
            factory: F,
            backend: Scheduler,
            destination: Schedule,
            id: SessionId,
            local: ?LocalExecutor = null,
            inner: F.Future = undefined,
            pub const Output = F.Future.Output;
            pub fn poll(root: *@This(), w: Waker) Poll(Output) {
                if (root.local == null) {
                    root.local = .init(root.id, root.backend, root.destination);
                    root.local.?.custom = false;
                    root.inner = root.factory.start(root.local.?);
                }
                root.local.?.check();
                return root.inner.poll(w);
            }
            pub fn deinit(root: *@This()) void {
                if (root.local) |local| {
                    local.check();
                    c.dropValue(&root.inner);
                    local.deinit();
                }
                c.dropValue(&root.factory);
                root.backend.deinit();
            }
        };
        const session = try self.executor();
        defer session.deinit();
        const backend = self.backend.clone();
        errdefer backend.deinit();
        return session.submitOne(Root{ .factory = factory, .backend = backend, .id = session.session_id, .destination = session.destination }, false, @returnAddress());
    }
};

/// Dropping this handle cancels its unfinished submissions, including detached
/// ones. Their cleanup is dispatched to the session after any current poll.
pub const DedicatedExecutor = struct {
    allocator: Allocator,
    io: Io,
    session_id: SessionId,
    destination: Schedule,
    tasks: *c.LiveTasks,

    pub fn init(bg: BackgroundExecutor) !DedicatedExecutor {
        return bg.dedicated().executor();
    }
    pub fn fromDispatch(allocator: Allocator, io: Io, id: SessionId, dispatch: Schedule) !DedicatedExecutor {
        const tasks = try c.LiveTasks.init(allocator, io);
        var dest = dispatch.clone();
        dest.info = .{ .session_id = id };
        return .{ .allocator = allocator, .io = io, .session_id = id, .destination = dest, .tasks = tasks };
    }
    pub fn deinit(self: DedicatedExecutor) void {
        self.tasks.close();
        self.tasks.release();
        self.destination.deinit();
    }
    pub fn liveCount(self: DedicatedExecutor) usize {
        return self.tasks.len();
    }
    pub fn spawn(self: DedicatedExecutor, future: anytype) !Task(@TypeOf(future).Output) {
        return self.submitOne(future, true, @returnAddress());
    }
    fn submitOne(self: DedicatedExecutor, future: anytype, tracked: bool, address: usize) !Task(@TypeOf(future).Output) {
        var builder = Builder.init(self.allocator, self.io);
        builder.meta = .{ .return_address = address, .spawned = .{ .instant = .now(self.io, .awake) } };
        const pair = try builder.spawn(future, self.destination);
        if (tracked and !self.tasks.track(pair.runnable, .scope)) {
            pair.runnable.deinit();
        } else pair.runnable.schedule();
        return pair.task;
    }

    /// The launcher takes ownership of body on success. It may delay startup
    /// or discard it via deinit. Copy the borrowed name for asynchronous use.
    pub fn startThread(allocator: Allocator, io: Io, id: SessionId, options: DedicatedOptions, launcher: ThreadLauncher) !DedicatedExecutor {
        const q = try allocator.create(ThreadQueue);
        q.* = .{ .allocator = allocator, .io = io };
        const body: ThreadBody = .{ .queue = q };
        errdefer body.deinit();
        const session = try fromDispatch(allocator, io, id, .{
            .context = q,
            .enqueue = ThreadQueue.enqueue,
            .lifetime = .{ .retain = ThreadQueue.retainSender, .release = ThreadQueue.releaseSender },
        });
        errdefer session.deinit();
        var buf: [64]u8 = undefined;
        const thread_name = options.name orelse try std.fmt.bufPrint(&buf, "spawn_dedicated session SessionId({d})", .{@backingInt(id)});
        try launcher.launch(launcher.context, thread_name, options.priority, body);
        return session;
    }
};

pub const ThreadLauncher = struct {
    context: *anyopaque,
    launch: *const fn (*anyopaque, []const u8, c.ThreadPriority, ThreadBody) anyerror!void,
};

const ThreadQueue = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    condition: Io.Condition = .init,
    refs: std.atomic.Value(usize) = .init(1),
    senders: usize = 0,
    stopped: bool = false,
    discarded: bool = false,
    queue: std.DoublyLinkedList = .{},
    lanes: c.TurnLanes = .{},

    fn release(self: *ThreadQueue) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
    fn retainSender(ctx: *anyopaque) void {
        const self: *ThreadQueue = @ptrCast(@alignCast(ctx));
        _ = self.refs.fetchAdd(1, .monotonic);
        self.mutex.lockUncancelable(self.io);
        self.senders += 1;
        self.mutex.unlock(self.io);
    }
    fn releaseSender(ctx: *anyopaque) void {
        const self: *ThreadQueue = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        self.senders -= 1;
        if (self.senders == 0) self.condition.signal(self.io);
        self.mutex.unlock(self.io);
        self.release();
    }
    fn enqueue(ctx: *anyopaque, r: Runnable, info: c.ScheduleInfo) void {
        const self: *ThreadQueue = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        if (self.discarded) {
            self.mutex.unlock(self.io);
            r.deinit();
            return;
        }
        self.lanes.append(&self.queue, &r.header.queue_node, info.policy);
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
    }
};

/// Move-only thread entry. run and deinit both consume the body.
pub const ThreadBody = struct {
    queue: *ThreadQueue,
    pub fn run(self: ThreadBody) void {
        const q = self.queue;
        defer q.release();
        var parked: c.Parked = .{};
        var closing = false;
        q.mutex.lockUncancelable(q.io);
        while (true) {
            if (!closing and q.stopped) {
                closing = true;
                q.mutex.unlock(q.io);
                parked.cancelAll();
                q.mutex.lockUncancelable(q.io);
            }
            if (q.lanes.take(&q.queue)) |node| {
                const r = Runnable.fromNode(node);
                q.mutex.unlock(q.io);
                if (closing) {
                    parked.remove(r);
                    r.deinit();
                } else parked.run(r, &closing) catch {};
                q.mutex.lockUncancelable(q.io);
                continue;
            }
            if ((closing and parked.list.first == null) or q.senders == 0) break;
            q.condition.waitUncancelable(q.io, &q.mutex);
        }
        q.discarded = true;
        q.mutex.unlock(q.io);
    }
    pub fn deinit(self: ThreadBody) void {
        const q = self.queue;
        q.mutex.lockUncancelable(q.io);
        q.discarded = true;
        var queue = q.queue;
        var lanes = q.lanes;
        q.lanes = .{};
        q.queue = .{};
        q.mutex.unlock(q.io);
        while (lanes.take(&queue)) |node| Runnable.fromNode(node).deinit();
        q.release();
    }
    pub fn control(self: ThreadBody) ThreadControl {
        _ = self.queue.refs.fetchAdd(1, .monotonic);
        return .{ .queue = self.queue };
    }
};

/// Optional shutdown handle retained by runtimes that join native threads.
pub const ThreadControl = struct {
    queue: *ThreadQueue,
    pub fn stop(self: ThreadControl) void {
        const q = self.queue;
        q.mutex.lockUncancelable(q.io);
        q.stopped = true;
        q.condition.signal(q.io);
        q.mutex.unlock(q.io);
    }
    pub fn deinit(self: ThreadControl) void {
        self.queue.release();
    }
};
