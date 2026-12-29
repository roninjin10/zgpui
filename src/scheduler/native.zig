//! Native backend for the Zig rewrite of crates/gpui_scheduler/src/executor.rs
//! under Apache-2.0. Blocking follows crates/gpui/src/platform_scheduler.rs.
//! The optional Darwin thread policy follows gpui_platform_apple/src/dispatcher.rs.
//! The app drives the main queue. No window-system dependency is required.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const e = @import("executor.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Thread = std.Thread;
const List = std.DoublyLinkedList;
const Runnable = c.Runnable;
const Waker = c.Waker;
const Duration = c.Duration;
const Instant = c.Instant;
const Atomic = std.atomic.Value;

/// Heap lifetime allows a waker captured during a timed block to arrive late.
const Parker = struct {
    allocator: Allocator,
    io: Io,
    refs: Atomic(usize) = .init(1),
    event: Io.Event = .unset,
    fn from(w: Waker) *Parker {
        return @ptrCast(@alignCast(w.context));
    }
    fn clone(w: Waker) Waker {
        _ = from(w).refs.fetchAdd(1, .monotonic);
        return w;
    }
    fn wake(w: Waker) void {
        const p = from(w);
        p.event.set(p.io);
    }
    fn drop(w: Waker) void {
        const p = from(w);
        if (p.refs.fetchSub(1, .acq_rel) == 1) p.allocator.destroy(p);
    }
};

/// Poll once even at a zero timeout. While blocked, local work never reenters
/// the caller. Backends with their own event loops may reuse this implementation.
pub fn block(allocator: Allocator, io: Io, future: e.BlockingFuture, timeout: ?Duration) anyerror!bool {
    const end: Io.Timeout = if (timeout) |d| .{ .deadline = c.deadline(.now(io, .awake), d).withClock(.awake) } else .none;
    const p = try allocator.create(Parker);
    p.* = .{ .allocator = allocator, .io = io };
    const w: Waker = .{ .context = p, .vtable = &.{ .clone = Parker.clone, .wake = Parker.wake, .drop = Parker.drop } };
    defer w.deinit();
    while (true) {
        p.event.reset();
        if (try future.poll(w)) return true;
        if (end == .deadline and end.deadline.raw.nanoseconds <= Instant.now(io, .awake).nanoseconds) return false;
        p.event.waitTimeout(io, end) catch |err| switch (err) {
            error.Timeout => return false,
            error.Canceled => return err,
        };
    }
}

pub const NativeOptions = struct {
    /// Zero chooses the number of logical CPUs.
    workers: usize = 0,
    /// A platform may supply its own thread-start policy.
    configure_thread: ?*const fn ([]const u8, c.ThreadPriority) void = null,
};

/// Owns the pool, timer thread and dedicated workers. deinit joins them all.
pub const NativeRuntime = struct {
    inner: ?*NativeScheduler,
    pub fn init(allocator: Allocator, io: Io, options: NativeOptions) !NativeRuntime {
        const cpus = Thread.getCpuCount() catch 1;
        const s = try allocator.create(NativeScheduler);
        errdefer allocator.destroy(s);
        const live = try c.LiveTasks.init(allocator, io);
        errdefer live.release();
        const threads = try allocator.alloc(Thread, if (options.workers != 0) options.workers else @max(cpus, 1));
        errdefer allocator.free(threads);
        s.* = .{ .allocator = allocator, .io = io, .owner = Thread.getCurrentId(), .options = options, .cpus = cpus, .threads = threads, .live = live };
        var count: usize = 0;
        errdefer {
            s.lock();
            s.stopping = true;
            s.work_ready.broadcast(io);
            s.unlock();
            for (threads[0..count]) |thread| thread.join();
        }
        for (threads) |*thread| {
            thread.* = try Thread.spawn(.{}, NativeScheduler.worker, .{s});
            count += 1;
        }
        s.timer_thread = try Thread.spawn(.{}, NativeScheduler.timing, .{s});
        return .{ .inner = s };
    }
    pub fn scheduler(self: NativeRuntime) *NativeScheduler {
        return self.inner.?;
    }
    pub fn deinit(self: *NativeRuntime) void {
        const s = self.inner orelse return;
        self.inner = null;
        s.close();
        s.deinit();
    }
};

pub const NativeScheduler = struct {
    allocator: Allocator,
    io: Io,
    owner: Thread.Id,
    options: NativeOptions,
    cpus: usize,
    refs: Atomic(usize) = .init(1),
    mutex: Io.Mutex = .init,
    work_ready: Io.Condition = .init,
    local_ready: Io.Condition = .init,
    timer_changed: Io.Condition = .init,
    next_session: Atomic(u32) = .init(0),
    local: List = .{},
    parked: c.Parked = .{},
    background_queues: [4]List = @splat(.{}),
    selection: usize = 0,
    live: *c.LiveTasks,
    threads: []Thread,
    blocking: Io.Group = .init,
    timer_thread: Thread = undefined,
    timers: c.TimerQueue = .{},
    dedicated: List = .{},
    stopping: bool = false,
    closed: bool = false,

    pub fn clone(self: *NativeScheduler) *NativeScheduler {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn deinit(self: *NativeScheduler) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.live.release();
            self.allocator.destroy(self);
        }
    }
    fn lock(self: *NativeScheduler) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *NativeScheduler) void {
        self.mutex.unlock(self.io);
    }
    fn assertOwner(self: *NativeScheduler) void {
        if (!self.isMainThread()) @panic("Only the native scheduler's owner can drain its main queue");
    }
    pub fn isMainThread(self: *NativeScheduler) bool {
        return self.owner == Thread.getCurrentId();
    }
    pub fn allocateSessionId(self: *NativeScheduler) c.SessionId {
        const id = self.next_session.fetchAdd(1, .monotonic);
        if (id > std.math.maxInt(u16)) @panic("Session IDs exhausted");
        return .init(@intCast(id));
    }
    pub fn foreground(self: *NativeScheduler) e.LocalExecutor {
        self.assertOwner();
        return .forSession(self.scheduler(), self.allocateSessionId());
    }
    pub fn background(self: *NativeScheduler) e.BackgroundExecutor {
        return .init(self.scheduler());
    }
    pub fn scheduler(self: *NativeScheduler) e.Scheduler {
        return .{ .allocator = self.allocator, .io = self.io, .context = self, .lifetime = .{ .retain = retain, .release = release }, .vtable = &.{
            .is_main_thread = mainThread,
            .num_cpus = numCpus,
            .enqueue = enqueue,
            .timer = timer,
            .read_clock = read,
            .start_dedicated = startDedicated,
            .block = wait,
        } };
    }
    fn from(ctx: *anyopaque) *NativeScheduler {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        _ = from(ctx).clone();
    }
    fn release(ctx: *anyopaque) void {
        from(ctx).deinit();
    }
    fn mainThread(ctx: *anyopaque) bool {
        return from(ctx).isMainThread();
    }
    fn numCpus(ctx: *anyopaque) usize {
        return from(ctx).cpus;
    }
    fn read(ctx: *anyopaque, mode: Io.Clock) Instant {
        return .now(from(ctx).io, mode);
    }
    fn wait(ctx: *anyopaque, _: ?c.SessionId, future: e.BlockingFuture, timeout: ?Duration) anyerror!bool {
        const self = from(ctx);
        return block(self.allocator, self.io, future, timeout);
    }
    fn enqueue(ctx: *anyopaque, r: Runnable, info: c.ScheduleInfo) void {
        const self = from(ctx);
        self.lock();
        if (info.session_id != null) {
            if (self.closed) {
                self.unlock();
                r.discardLocal(self.owner);
                return;
            }
            self.local.append(&r.header.queue_node);
            self.local_ready.signal(self.io);
        } else if (self.stopping or !self.live.track(r, .backend)) {
            self.unlock();
            r.deinit();
            return;
        } else if (info.blocking) {
            self.blocking.concurrent(self.io, Runnable.run, .{r}) catch |err| {
                self.unlock();
                r.fail(err);
                return;
            };
        } else {
            self.background_queues[@backingInt(info.priority)].append(&r.header.queue_node);
            self.work_ready.signal(self.io);
        }
        self.unlock();
    }
    /// Drains one local poll, including idle requests on this unmetered queue.
    pub fn tick(self: *NativeScheduler) bool {
        self.assertOwner();
        self.lock();
        const next = self.local.popFirst();
        self.unlock();
        const r = Runnable.fromNode(next orelse return false);
        _ = self.clone();
        defer self.deinit();
        if (self.stopping) {
            self.parked.remove(r);
            r.deinit();
        } else self.parked.run(r, &self.stopping) catch {};
        return true;
    }
    pub fn run(self: *NativeScheduler) void {
        _ = self.clone();
        defer self.deinit();
        while (self.tick()) {}
    }
    pub fn waitForWork(self: *NativeScheduler, timeout: ?Duration) !bool {
        self.assertOwner();
        const limit: Io.Timeout = if (timeout) |d| .{ .deadline = c.deadline(.now(self.io, .awake), d).withClock(.awake) } else .none;
        self.lock();
        defer self.unlock();
        while (self.local.first == null and !self.stopping) {
            self.local_ready.waitTimeout(self.io, &self.mutex, limit) catch |err| switch (err) {
                error.Timeout => return false,
                error.Canceled => return err,
            };
        }
        return self.local.first != null;
    }

    // Weighted round robin among nonempty queues. FIFO within each priority.
    fn takeWork(self: *NativeScheduler) ?Runnable {
        const order = [_]c.Priority{ .high, .medium, .high, .high, .medium, .high, .low, .high, .medium, .high };
        for (0..order.len) |_| {
            const p = order[self.selection];
            self.selection = (self.selection + 1) % order.len;
            if (self.background_queues[@backingInt(p)].popFirst()) |node| return Runnable.fromNode(node);
        }
        return Runnable.fromNode(self.background_queues[0].popFirst() orelse return null);
    }
    fn worker(self: *NativeScheduler) void {
        self.lock();
        defer self.unlock();
        while (true) {
            if (self.takeWork()) |r| {
                const cancel = self.stopping;
                self.unlock();
                if (cancel) r.deinit() else r.run();
                self.lock();
            } else if (self.stopping) return else self.work_ready.waitUncancelable(self.io, &self.mutex);
        }
    }
    fn timer(ctx: *anyopaque, duration: Duration) anyerror!c.Timer {
        const self = from(ctx);
        const end = c.deadline(.now(self.io, .awake), duration);
        const pair = try c.Timer.init(self.allocator, self.io);
        self.lock();
        if (self.stopping) {
            self.unlock();
            pair.sender.deinit();
        } else {
            self.timers.insert(pair.sender, end);
            self.timer_changed.signal(self.io);
            self.unlock();
        }
        return pair.timer;
    }
    fn timing(self: *NativeScheduler) void {
        self.lock();
        while (!self.stopping) {
            if (self.timers.first()) |end| {
                var batch = self.timers.expired(.now(self.io, .awake));
                if (batch.len != 0) {
                    self.unlock();
                    batch.drain();
                    self.lock();
                } else self.timer_changed.waitTimeout(self.io, &self.mutex, .{ .deadline = end.withClock(.awake) }) catch {};
            } else self.timer_changed.waitUncancelable(self.io, &self.mutex);
        }
        var remaining = self.timers;
        self.timers = .{};
        self.unlock();
        remaining.drain();
    }

    const Session = struct {
        node: List.Node = .{},
        handle: Thread = undefined,
        control: e.ThreadControl,
        body: e.ThreadBody,
        configure: ?*const fn ([]const u8, c.ThreadPriority) void,
        name: []u8,
        priority: c.ThreadPriority,
        done: Atomic(bool) = .init(false),

        fn fromNode(node: *List.Node) *Session {
            return @alignCast(@fieldParentPtr("node", node));
        }
        fn run(self: *Session) void {
            if (self.configure) |configure| configure(self.name, self.priority) else configureThread(self.name, self.priority);
            self.body.run();
            self.done.store(true, .release);
        }
        fn join(self: *Session, allocator: Allocator) void {
            self.handle.join();
            self.control.deinit();
            allocator.free(self.name);
            allocator.destroy(self);
        }
    };

    fn startDedicated(ctx: *anyopaque, options: c.DedicatedOptions) anyerror!e.DedicatedExecutor {
        const self = from(ctx);
        return e.DedicatedExecutor.startThread(self.allocator, self.io, self.allocateSessionId(), options, .{ .context = ctx, .launch = launch });
    }
    fn launch(ctx: *anyopaque, name: []const u8, priority: c.ThreadPriority, body: e.ThreadBody) anyerror!void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.SchedulerClosed;
        var it = self.dedicated.first;
        while (it) |node| {
            it = node.next;
            const session = Session.fromNode(node);
            if (session.done.load(.acquire)) {
                self.dedicated.remove(node);
                session.join(self.allocator);
            }
        }
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        session.* = .{ .name = copy, .priority = priority, .body = body, .control = body.control(), .configure = self.options.configure_thread };
        errdefer session.control.deinit();
        session.handle = try Thread.spawn(.{}, Session.run, .{session});
        self.dedicated.append(&session.node);
    }
    fn close(self: *NativeScheduler) void {
        self.assertOwner();
        self.lock();
        self.stopping = true;
        self.work_ready.broadcast(self.io);
        self.timer_changed.signal(self.io);
        self.unlock();
        self.live.close();
        var it = self.dedicated.first;
        while (it) |node| : (it = node.next) Session.fromNode(node).control.stop();
        self.parked.cancelAll();
        while (true) {
            self.run();
            self.lock();
            if (self.local.first == null and self.parked.list.first == null) {
                self.closed = true;
                self.unlock();
                break;
            }
            if (self.local.first == null) self.local_ready.waitUncancelable(self.io, &self.mutex);
            self.unlock();
        }
        self.timer_thread.join();
        for (self.threads) |thread| thread.join();
        self.allocator.free(self.threads);
        self.blocking.await(self.io) catch {};
        while (self.dedicated.popFirst()) |node| Session.fromNode(node).join(self.allocator);
    }
};

fn configureThread(name: []const u8, priority: c.ThreadPriority) void {
    if (builtin.os.tag == .macos) {
        var buf: [Thread.max_name_len + 1]u8 = undefined;
        const len = @min(name.len, Thread.max_name_len);
        @memcpy(buf[0..len], name[0..len]);
        buf[len] = 0;
        _ = std.c.pthread_setname_np(buf[0..len :0]);
        switch (priority) {
            .normal => {},
            .user_interactive => _ = std.c.pthread_set_qos_class_self_np(.USER_INTERACTIVE, 0),
            .utility => _ = std.c.pthread_set_qos_class_self_np(.UTILITY, 0),
            .high => requestAudioPolicy(),
        }
    }
}

// Mach scheduling is best effort. The kernel may deny realtime policy.
extern "c" fn pthread_mach_thread_np(std.c.pthread_t) u32;
extern "c" fn thread_policy_set(u32, c_int, [*]const u32, u32) c_int;
fn requestAudioPolicy() void {
    const thread = pthread_mach_thread_np(std.c.pthread_self());
    const extended = [_]u32{0};
    const precedence = [_]u32{63};
    if (thread_policy_set(thread, 1, &extended, 1) != 0) return;
    if (thread_policy_set(thread, 3, &precedence, 1) != 0) return;
    var timebase: std.c.mach_timebase_info_data = undefined;
    if (std.c.mach_timebase_info(&timebase) != 0 or timebase.numer == 0) return;
    const period = 2_900_000.0 * @as(f64, @floatFromInt(timebase.denom)) / @as(f64, @floatFromInt(timebase.numer));
    const constraint = [_]u32{ @intFromFloat(period), @intFromFloat(period * 0.75), @intFromFloat(period * 0.85), 0 };
    _ = thread_policy_set(thread, 2, &constraint, constraint.len);
}
