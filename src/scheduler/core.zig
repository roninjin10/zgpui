//! Zig rewrite of crates/gpui_scheduler/src/{gpui_scheduler,executor,clock,test_clock}.rs
//! from zed-industries/gpui, Apache-2.0. Polls are explicit state machines.
//! A runnable is a unique permission to poll or discard a pinned future.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const List = std.DoublyLinkedList;
const Atomic = std.atomic.Value;
const Thread = std.Thread;
pub fn currentThreadId() Thread.Id {
    return if (@import("builtin").single_threaded) 0 else Thread.getCurrentId();
}

pub const Duration = Io.Duration;
pub const Instant = Io.Timestamp;
pub const SystemTime = Io.Timestamp;
pub const SessionId = enum(u16) {
    _,
    pub fn init(id: u16) SessionId {
        return @fromBackingInt(@intCast(id));
    }
};

/// Share the same three-to-one fairness rule across coalesced hosts and
/// dedicated workers. Each lane remains FIFO. Call with the queue locked.
pub const TurnLanes = struct {
    idle: List = .{},
    streak: u2 = 0,

    pub fn append(self: *TurnLanes, normal: *List, node: *List.Node, policy: LocalDispatch) void {
        if (policy == .normal) return normal.append(node);
        if (self.idle.first == null) self.streak = 0;
        self.idle.append(node);
    }
    pub fn take(self: *TurnLanes, normal: *List) ?*List.Node {
        if (self.idle.first == null) return normal.popFirst();
        if (self.streak < 3 and normal.first != null) {
            self.streak += 1;
            return normal.popFirst();
        }
        self.streak = 0;
        return self.idle.popFirst();
    }
};

pub const LocalDispatch = union(enum) {
    normal,
    when_idle: ?Duration,
};

pub const Priority = enum(u8) {
    realtime_audio,
    high,
    medium,
    low,

    pub fn weight(self: Priority) u32 {
        return switch (self) {
            .realtime_audio => 0,
            .high => 60,
            .medium => 30,
            .low => 10,
        };
    }
};

pub const ThreadPriority = enum {
    normal,
    high,
    user_interactive,
    utility,

    pub fn fromPriority(p: Priority) ThreadPriority {
        return switch (p) {
            .realtime_audio => .high,
            .high => .user_interactive,
            .medium => .normal,
            .low => .utility,
        };
    }
};

pub const DedicatedOptions = struct {
    name: ?[]const u8 = null,
    priority: ThreadPriority = .normal,
};

pub const SpawnTime = struct { instant: Instant };
pub const RunnableMeta = struct {
    task_id: usize = 0,
    location: ?std.lang.SourceLocation = null,
    return_address: usize = 0,
    spawned: SpawnTime,

    var next_id: Atomic(usize) = .init(1);

    pub fn id(self: RunnableMeta) usize {
        return self.task_id;
    }

    pub fn init(io: Io, location: std.lang.SourceLocation) RunnableMeta {
        return .{ .location = location, .spawned = .{ .instant = .now(io, .awake) } };
    }
};

/// Shared context lifetime. Use the default only for borrowed, stable storage.
pub const Lifetime = struct {
    retain: *const fn (*anyopaque) void = ignore,
    release: *const fn (*anyopaque) void = ignore,
    fn ignore(_: *anyopaque) void {}
};

/// A borrowed clock. Clone it before retaining it beyond the scheduler's lifetime.
pub const Clock = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, Io.Clock) Instant,
    lifetime: Lifetime = .{},

    pub fn clone(self: Clock) Clock {
        self.lifetime.retain(self.context);
        return self;
    }
    pub fn deinit(self: Clock) void {
        self.lifetime.release(self.context);
    }
    pub fn now(self: Clock) Instant {
        return self.read(self.context, .awake);
    }
    pub fn utcNow(self: Clock) SystemTime {
        return self.read(self.context, .real);
    }
};

pub fn deadline(start: Instant, duration: Duration) Instant {
    return .fromNanoseconds(start.nanoseconds +| @max(0, duration.nanoseconds));
}

pub const TestClock = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    instant: Instant,
    utc: SystemTime = .fromNanoseconds(1_751_414_398 * std.time.ns_per_s),

    pub fn init(io: Io) TestClock {
        return .{ .io = io, .instant = .now(io, .awake) };
    }
    pub fn now(self: *TestClock) Instant {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.instant;
    }
    pub fn utcNow(self: *TestClock) SystemTime {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.utc;
    }
    pub fn setUtcNow(self: *TestClock, utc: SystemTime) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.utc = utc;
    }
    pub fn advance(self: *TestClock, duration: Duration) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.instant = deadline(self.instant, duration);
        self.utc = deadline(self.utc, duration);
    }
};

/// A future exposes Output, poll(*Self, Waker) Poll(Output), and optionally
/// deinit(*Self). The waker passed to poll is borrowed for the current poll.
pub fn Poll(comptime T: type) type {
    return union(enum) {
        pending,
        ready: T,
        cancelled,
        failed: anyerror,
    };
}

/// Clone to keep a waker. wake consumes the clone, wakeByRef borrows it.
pub const Waker = struct {
    context: *anyopaque,
    vtable: *const VTable,
    trace: ?*anyopaque = null,
    pub const VTable = struct {
        clone: *const fn (Waker) Waker,
        wake: *const fn (Waker) void,
        drop: *const fn (Waker) void,
    };
    pub fn clone(self: Waker) Waker {
        return self.vtable.clone(self);
    }
    pub fn wakeByRef(self: Waker) void {
        self.vtable.wake(self);
    }
    pub fn wake(self: Waker) void {
        self.wakeByRef();
        self.deinit();
    }
    pub fn deinit(self: Waker) void {
        self.vtable.drop(self);
    }
    pub fn willWake(self: Waker, other: Waker) bool {
        return self.context == other.context and self.vtable == other.vtable;
    }
    pub const noop: Waker = .{ .context = @ptrFromInt(1), .vtable = &.{
        .clone = struct {
            fn copy(w: Waker) Waker {
                return w;
            }
        }.copy,
        .wake = ignore,
        .drop = ignore,
    } };
    fn ignore(_: Waker) void {}
};

pub const ScheduleInfo = struct {
    session_id: ?SessionId = null,
    priority: Priority = .medium,
    policy: LocalDispatch = .normal,
    blocking: bool = false,
    woken_while_running: bool = false,
};

/// The callback takes ownership of one runnable. It must enqueue without
/// blocking, even on the destination thread. Context hooks cover every poll.
pub const Schedule = struct {
    context: *anyopaque,
    enqueue: *const fn (*anyopaque, Runnable, ScheduleInfo) void,
    lifetime: Lifetime = .{},
    info: ScheduleInfo = .{},

    pub fn clone(self: Schedule) Schedule {
        self.lifetime.retain(self.context);
        return self;
    }
    pub fn deinit(self: Schedule) void {
        self.lifetime.release(self.context);
    }
    fn submit(self: Schedule, r: Runnable, during: bool) void {
        // Another thread can finish the task as soon as enqueue publishes it.
        // Keep the callback's context alive until enqueue itself has returned.
        const destination = self.clone();
        defer destination.deinit();
        var info = self.info;
        info.woken_while_running = during;
        destination.enqueue(destination.context, r, info);
    }
};
pub const WithInfo = Schedule;

pub const dropValue = @import("../util/ownership.zig").dropValue;

// Match IndexMap.swap_remove, including the order of subsequent cancellation.
fn swapRemove(list: *List, node: *List.Node) void {
    const last = list.popLast().?;
    if (last == node) return;
    list.insertBefore(node, last);
    list.remove(node);
}

/// A cancellation list owns no future or external waker. Entries unlink on
/// completion. Each entry keeps the list itself alive through concurrent close.
pub const LiveTasks = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    refs: Atomic(usize) = .init(1),
    list: List = .{},
    count: usize = 0,
    closed: bool = false,

    const Entry = struct {
        node: List.Node = .{},
        group: ?*LiveTasks = null,
        task: *Header = undefined,
        linked: bool = false,

        fn remove(self: *Entry) void {
            const group = self.group orelse return;
            group.mutex.lockUncancelable(group.io);
            if (self.linked) {
                swapRemove(&group.list, &self.node);
                group.count -= 1;
            }
            group.mutex.unlock(group.io);
            group.release();
        }
    };
    pub fn init(allocator: Allocator, io: Io) !*LiveTasks {
        const self = try allocator.create(LiveTasks);
        self.* = .{ .allocator = allocator, .io = io };
        return self;
    }
    pub fn release(self: *LiveTasks) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
    pub fn len(self: *LiveTasks) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.count;
    }
    pub fn track(self: *LiveTasks, r: Runnable, comptime which: enum { scope, backend }) bool {
        const entry = if (which == .scope) &r.header.scope else &r.header.backend;
        if (entry.group != null) return true;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return false;
        _ = self.refs.fetchAdd(1, .monotonic);
        entry.* = .{ .group = self, .task = r.header, .linked = true };
        self.list.append(&entry.node);
        self.count += 1;
        return true;
    }
    pub fn close(self: *LiveTasks) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        while (self.list.popFirst()) |node| {
            const entry: *Entry = @alignCast(@fieldParentPtr("node", node));
            self.count -= 1;
            entry.linked = false;
            const weak = WeakWaker.init(entry.task);
            self.mutex.unlock(self.io);
            weak.cancel();
            weak.deinit();
            self.mutex.lockUncancelable(self.io);
        }
        self.mutex.unlock(self.io);
    }
};

/// Storage remains valid while any weak waker exists. Future, destination
/// and output have independent, shorter lifetimes.
pub const Header = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    refs: Atomic(usize) = .init(2), // active future + join handle
    state: enum { queued, running, sleeping, finishing, done } = .queued,
    notified: bool = false,
    cancelled: bool = false,
    failure: ?anyerror = null,
    attached: bool = true,
    wakers: usize = 0,
    waiter: ?Waker = null,
    bound_thread: ?Thread.Id,
    meta: RunnableMeta,
    destination: Schedule,
    vtable: *const VTable,
    output: ?*anyopaque = null,
    scope: LiveTasks.Entry = .{},
    backend: LiveTasks.Entry = .{},
    queue_node: List.Node = .{},
    parked_node: List.Node = .{},
    parked: bool = false,
    idle_deadline: ?Instant = null,
    candidate: bool = false,
    info: ScheduleInfo = .{},

    const VTable = struct {
        poll: *const fn (*Header, Waker) Poll(void),
        drop: *const fn (*Header) void,
        drop_output: *const fn (*Header) void,
        destroy: *const fn (*Header) void,
    };

    fn lock(self: *Header) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *Header) void {
        self.mutex.unlock(self.io);
    }
    fn retain(self: *Header) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    fn release(self: *Header) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.vtable.destroy(self);
    }
    fn fromWaker(w: Waker) *Header {
        return @ptrCast(@alignCast(w.context));
    }
    fn borrowed(self: *Header) Waker {
        return .{ .context = self, .vtable = &.{
            .clone = cloneWaker,
            .wake = wakeWaker,
            .drop = dropWaker,
        } };
    }
    fn cloneWaker(w: Waker) Waker {
        const self = fromWaker(w);
        self.lock();
        defer self.unlock();
        self.retain();
        self.wakers += 1;
        return w;
    }
    fn wakeWaker(w: Waker) void {
        fromWaker(w).notify(false);
    }
    fn dropWaker(w: Waker) void {
        const self = fromWaker(w);
        self.lock();
        self.wakers -= 1;
        const orphan = self.wakers == 0 and !self.attached and self.state == .sleeping;
        self.unlock();
        if (orphan) self.notify(true);
        self.release();
    }

    fn notify(self: *Header, cancel: bool) void {
        self.lock();
        if (self.state == .finishing or self.state == .done) {
            self.unlock();
            return;
        }
        self.cancelled = self.cancelled or cancel;
        if (self.state == .running) self.notified = true;
        if (self.state != .sleeping) {
            self.unlock();
            return;
        }
        self.state = .queued;
        const dispatch = self.destination;
        self.unlock();
        dispatch.submit(.{ .header = self }, false);
    }

    fn abandon(self: *Header, cancel: bool) void {
        self.lock();
        self.attached = false;
        const waiter = self.waiter;
        self.waiter = null;
        const orphan = self.state == .sleeping and self.wakers == 0;
        const discard = self.state == .done and !self.cancelled and self.output != null;
        self.unlock();
        if (waiter) |w| w.deinit();
        if (discard) self.vtable.drop_output(self);
        if (cancel or orphan) self.notify(true);
        self.release();
    }

    fn run(self: *Header, discard: bool, rejected: ?anyerror) ?anyerror {
        if (self.bound_thread) |id| {
            if (id != currentThreadId()) std.debug.panic("Local task polled or dropped off its spawning thread. Spawned at {any}, return address 0x{x}", .{ self.meta.location, self.meta.return_address });
        }
        self.lock();
        std.debug.assert(self.state == .queued);
        self.state = .running;
        const skip = discard or self.cancelled;
        self.unlock();
        const result: Poll(void) = if (skip) .cancelled else if (rejected) |err| .{ .failed = err } else self.vtable.poll(self, self.borrowed());
        self.lock();
        if (result == .pending and !self.cancelled) {
            if (self.notified) {
                self.notified = false;
                self.state = .queued;
                const dispatch = self.destination;
                self.unlock();
                dispatch.submit(.{ .header = self }, true);
                return null;
            }
            if (self.attached or self.wakers != 0) {
                self.state = .sleeping;
                self.unlock();
                return null;
            }
        }
        self.state = .finishing;
        self.cancelled = self.cancelled or result == .cancelled or result == .pending;
        const failure: ?anyerror = if (result == .failed) result.failed else null;
        self.failure = failure;
        self.unlock();

        // Reentrant destructors and wake callbacks must never see a held lock.
        self.vtable.drop(self);
        self.scope.remove();
        self.backend.remove();
        self.destination.deinit();
        if (self.cancelled and self.output != null) {
            self.vtable.drop_output(self);
            self.output = null;
        }
        self.lock();
        const invalidate = self.output != null and !self.attached;
        const waiter = self.waiter;
        self.waiter = null;
        self.state = .done;
        self.unlock();
        if (invalidate) self.vtable.drop_output(self);
        if (waiter) |w| w.wake();
        self.release();
        return failure;
    }
};

pub const WeakWaker = struct {
    header: *Header,
    fn init(h: *Header) WeakWaker {
        h.retain();
        return .{ .header = h };
    }
    pub fn clone(self: WeakWaker) WeakWaker {
        return init(self.header);
    }
    pub fn deinit(self: WeakWaker) void {
        self.header.release();
    }
    pub fn cancel(self: WeakWaker) void {
        self.header.notify(true);
    }
    pub fn upgrade(self: WeakWaker) ?Waker {
        const h = self.header;
        h.lock();
        defer h.unlock();
        if (h.state == .finishing or h.state == .done) return null;
        h.retain();
        h.wakers += 1;
        return h.borrowed();
    }
};

pub const Runnable = struct {
    header: *Header,
    pub fn fromNode(node: *List.Node) Runnable {
        return .{ .header = @alignCast(@fieldParentPtr("queue_node", node)) };
    }
    pub fn metadata(self: Runnable) *const RunnableMeta {
        return &self.header.meta;
    }
    pub fn waker(self: Runnable) Waker {
        return self.header.borrowed().clone();
    }
    pub fn weakWaker(self: Runnable) WeakWaker {
        return .init(self.header);
    }
    pub fn run(self: Runnable) void {
        _ = self.header.run(false, null);
    }
    /// Deterministic runners report failed polls even for detached tasks.
    pub fn runChecked(self: Runnable) anyerror!void {
        if (self.header.run(false, null)) |err| return err;
    }
    /// A backend unable to start the work can propagate the cause to the
    /// awaiter without polling the future.
    pub fn fail(self: Runnable, err: anyerror) void {
        _ = self.header.run(false, err);
    }
    pub fn deinit(self: Runnable) void {
        _ = self.header.run(true, null);
    }
    pub fn schedule(self: Runnable) void {
        self.header.destination.submit(self, false);
    }
    /// A local destructor cannot be called from a foreign thread after its
    /// queue disappears. As in GPUI, ownership stays stranded in that case.
    pub fn discardLocal(self: Runnable, owner: Thread.Id) void {
        if (owner == currentThreadId()) self.deinit();
    }
};

pub fn Task(comptime T: type) type {
    return union(enum) {
        immediate: T,
        spawned: *Header,
        consumed,
        const Self = @This();
        pub const Output = T;

        pub fn ready(value: T) Self {
            return .{ .immediate = value };
        }
        pub fn fromAsyncTask(task: Self) Self {
            return task;
        }
        pub fn format(self: *const Self, writer: *Io.Writer) Io.Writer.Error!void {
            try writer.writeAll("Task::");
            try self.writeState(writer);
        }
        fn writeState(self: *const Self, writer: *Io.Writer) Io.Writer.Error!void {
            switch (self.*) {
                .immediate => try writer.writeAll("Ready"),
                .consumed => try writer.writeAll("Consumed"),
                .spawned => |h| {
                    h.lock();
                    const state = @tagName(h.state);
                    h.unlock();
                    try writer.print("Spawned({s})", .{state});
                },
            }
        }
        pub fn isReady(self: *const Self) bool {
            if (self.* != .spawned) return true;
            const h = self.spawned;
            h.lock();
            defer h.unlock();
            return h.state == .done;
        }
        pub fn poll(self: *Self, w: Waker) Poll(T) {
            switch (self.*) {
                .immediate => |value| {
                    self.* = .consumed;
                    return .{ .ready = value };
                },
                .consumed => return .{ .failed = error.AlreadyConsumed },
                .spawned => |h| {
                    // Waker hooks may acquire other locks, including the lock
                    // of a parent task. Keep them outside this critical section.
                    const new = w.clone();
                    h.lock();
                    const old = h.waiter;
                    if (h.state != .done) {
                        h.waiter = new;
                        h.unlock();
                        if (old) |prev| prev.deinit();
                        return .pending;
                    }
                    const result: Poll(T) = if (h.cancelled) .cancelled else if (h.failure) |err| .{ .failed = err } else .{ .ready = @as(*T, @ptrCast(@alignCast(h.output.?))).* };
                    h.attached = false;
                    h.unlock();
                    self.* = .consumed;
                    new.deinit();
                    h.release();
                    return result;
                },
            }
        }
        // Move the handle out before invoking any user cleanup. A future,
        // output or waiter can replace the task in its former owner.
        fn take(self: *Self) Self {
            const task = self.*;
            self.* = .consumed;
            return task;
        }
        pub fn fallible(self: *Self) FallibleTask(T) {
            return .{ .task = self.take() };
        }
        pub fn cancel(self: *Self) void {
            if (self.* == .spawned) self.spawned.notify(true);
        }

        /// A foreground driver can shut down with no remaining run-loop
        /// turns. Reclaim an idle local future inline on its owner thread.
        /// Queued and running futures, and futures on a scheduler's parked
        /// list, still use ordinary cancellation through that scheduler.
        pub fn deinitOnOwner(self: *Self) void {
            var owned = self.take();
            defer owned.release(true);
            if (owned != .spawned) return;
            const h = owned.spawned;
            if (h.bound_thread != currentThreadId()) return;
            h.lock();
            const idle = h.state == .sleeping and !h.parked;
            if (idle) {
                h.cancelled = true;
                h.state = .queued;
            }
            h.unlock();
            if (idle) _ = h.run(true, null);
        }
        pub fn deinit(self: *Self) void {
            var owned = self.take();
            owned.release(true);
        }
        pub fn detach(self: *Self) void {
            var owned = self.take();
            owned.release(false);
        }
        fn release(self: *Self, cancel_task: bool) void {
            switch (self.*) {
                .immediate => |*value| dropValue(value),
                .spawned => |h| h.abandon(cancel_task),
                .consumed => {},
            }
        }
    };
}

pub fn FallibleTask(comptime T: type) type {
    return struct {
        task: Task(T),
        pub const Output = ?T;
        const Self = @This();
        pub fn ready(value: T) Self {
            return .{ .task = .ready(value) };
        }
        pub fn format(self: *const Self, writer: *Io.Writer) Io.Writer.Error!void {
            try writer.writeAll("FallibleTask::");
            try self.task.writeState(writer);
        }
        pub fn isReady(self: *const Self) bool {
            return self.task.isReady();
        }
        pub fn poll(self: *Self, w: Waker) Poll(?T) {
            return switch (self.task.poll(w)) {
                .pending => .pending,
                .cancelled => .{ .ready = null },
                .ready => |value| .{ .ready = value },
                .failed => |err| .{ .failed = err },
            };
        }
        pub fn detach(self: *Self) void {
            self.task.detach();
        }
        pub fn deinit(self: *Self) void {
            self.task.deinit();
        }
    };
}

pub fn Prepared(comptime T: type) type {
    return struct { runnable: Runnable, task: Task(T) };
}

/// One allocation pins the future, output, queue links and wake state. On
/// allocation failure the caller still owns the future and the destination.
pub const RunnableBuilder = struct {
    allocator: Allocator,
    io: Io,
    meta: ?RunnableMeta = null,
    bound_thread: ?Thread.Id = null,

    pub fn init(allocator: Allocator, io: Io) RunnableBuilder {
        return .{ .allocator = allocator, .io = io };
    }
    pub fn metadata(self: RunnableBuilder, meta: RunnableMeta) RunnableBuilder {
        var result = self;
        result.meta = meta;
        return result;
    }
    pub fn spawn(self: RunnableBuilder, future: anytype, destination: Schedule) !Prepared(@TypeOf(future).Output) {
        const F = @TypeOf(future);
        const T = F.Output;
        const Cell = struct {
            header: Header,
            future: F,
            result: T = undefined,
            const Self = @This();
            fn cell(h: *Header) *Self {
                return @alignCast(@fieldParentPtr("header", h));
            }
            fn poll(h: *Header, w: Waker) Poll(void) {
                const c = cell(h);
                return switch (c.future.poll(w)) {
                    .pending => .pending,
                    .ready => |value| blk: {
                        c.result = value;
                        h.output = @ptrCast(&c.result);
                        break :blk .{ .ready = {} };
                    },
                    .failed => |err| .{ .failed = err },
                    .cancelled => .cancelled,
                };
            }
            fn drop(h: *Header) void {
                dropValue(&cell(h).future);
            }
            fn dropOutput(h: *Header) void {
                dropValue(&cell(h).result);
            }
            fn destroy(h: *Header) void {
                h.allocator.destroy(cell(h));
            }
        };
        const c = try self.allocator.create(Cell);
        c.* = .{ .future = future, .header = .{
            .allocator = self.allocator,
            .io = self.io,
            .meta = self.meta orelse .{ .spawned = .{ .instant = .now(self.io, .awake) }, .return_address = @returnAddress() },
            .bound_thread = self.bound_thread,
            .destination = destination.clone(),
            .vtable = &.{ .poll = Cell.poll, .drop = Cell.drop, .drop_output = Cell.dropOutput, .destroy = Cell.destroy },
        } };
        c.header.meta.task_id = RunnableMeta.next_id.fetchAdd(1, .monotonic);
        return .{ .runnable = .{ .header = &c.header }, .task = .{ .spawned = &c.header } };
    }
};

/// A single-use timer registered at creation. Dropping the sender completes
/// the receiver. Dropping the receiver unregisters its waker immediately.
pub const Timer = struct {
    state: ?*State = null,
    pub const Output = void;
    const State = struct {
        allocator: Allocator,
        io: Io,
        mutex: Io.Mutex = .init,
        refs: Atomic(usize) = .init(2),
        ready: bool = false,
        waiter: ?Waker = null,
        node: List.Node = .{},
        expiration: Instant = .zero,
        fn release(self: *State) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
        }
    };
    pub const Sender = struct {
        state: *State,
        /// Consumes this sender. Use either signal or deinit exactly once.
        pub fn signal(self: Sender) void {
            const s = self.state;
            s.mutex.lockUncancelable(s.io);
            const waiter = s.waiter;
            s.waiter = null;
            s.ready = true;
            s.mutex.unlock(s.io);
            if (waiter) |w| w.wake();
            s.release();
        }
        pub fn deinit(self: Sender) void {
            self.signal();
        }
    };
    pub const Pair = struct { timer: Timer, sender: Sender };
    pub const Delayed = struct { timer: Timer, runnable: Runnable };

    /// Run or discard the returned runnable exactly once to signal the timer.
    pub fn runnable(a: Allocator, io: Io, comptime location: std.lang.SourceLocation) !Delayed {
        const Fire = struct {
            sender: Sender,
            pub const Output = void;
            pub fn poll(_: *@This(), _: Waker) Poll(void) {
                return .{ .ready = {} };
            }
            pub fn deinit(self: *@This()) void {
                self.sender.deinit();
            }
            fn enqueue(_: *anyopaque, r: Runnable, _: ScheduleInfo) void {
                r.run();
            }
        };
        var pair = try init(a, io);
        errdefer pair.timer.deinit();
        errdefer pair.sender.deinit();
        const builder = RunnableBuilder.init(a, io).metadata(.init(io, location));
        var job = try builder.spawn(Fire{ .sender = pair.sender }, .{ .context = pair.sender.state, .enqueue = Fire.enqueue });
        job.task.detach();
        return .{ .timer = pair.timer, .runnable = job.runnable };
    }

    pub fn init(allocator: Allocator, io: Io) !Pair {
        const s = try allocator.create(State);
        s.* = .{ .allocator = allocator, .io = io };
        return .{ .timer = .{ .state = s }, .sender = .{ .state = s } };
    }
    pub fn poll(self: *Timer, w: Waker) Poll(void) {
        const s = self.state orelse return .{ .ready = {} };
        const next = w.clone();
        s.mutex.lockUncancelable(s.io);
        const old = s.waiter;
        const ready = s.ready;
        if (!ready) s.waiter = next;
        s.mutex.unlock(s.io);
        if (old) |prev| prev.deinit();
        if (!ready) return .pending;
        next.deinit();
        return .{ .ready = {} };
    }
    pub fn deinit(self: *Timer) void {
        const s = self.state orelse return;
        self.state = null;
        s.mutex.lockUncancelable(s.io);
        const old = s.waiter;
        s.waiter = null;
        s.mutex.unlock(s.io);
        if (old) |w| w.deinit();
        s.release();
    }
};

/// Intrusive, stable deadline order. Remove under the queue lock and signal
/// outside it, since a wake can immediately reenter the scheduler.
pub const TimerQueue = struct {
    list: List = .{},
    len: usize = 0,
    fn state(node: *List.Node) *Timer.State {
        return @alignCast(@fieldParentPtr("node", node));
    }
    pub fn insert(self: *TimerQueue, sender: Timer.Sender, expiration: Instant) void {
        sender.state.expiration = expiration;
        self.len += 1;
        var cursor = self.list.last;
        while (cursor) |node| : (cursor = node.prev) {
            if (state(node).expiration.nanoseconds <= expiration.nanoseconds) {
                self.list.insertAfter(node, &sender.state.node);
                return;
            }
        }
        self.list.prepend(&sender.state.node);
    }
    pub fn first(self: *const TimerQueue) ?Instant {
        return state(self.list.first orelse return null).expiration;
    }
    pub fn pop(self: *TimerQueue) ?Timer.Sender {
        const node = self.list.popFirst() orelse return null;
        self.len -= 1;
        return .{ .state = state(node) };
    }
    pub fn expired(self: *TimerQueue, now: Instant) TimerQueue {
        var batch: TimerQueue = .{};
        while (self.first()) |time| {
            if (time.nanoseconds > now.nanoseconds) break;
            const sender = self.pop().?;
            batch.insert(sender, time);
        }
        return batch;
    }
    pub fn drain(self: *TimerQueue) void {
        while (self.pop()) |s| s.signal();
    }
};

pub const Yield = struct {
    remaining: usize = 1,
    pub const Output = void;
    pub fn poll(self: *Yield, w: Waker) Poll(void) {
        if (self.remaining == 0) return .{ .ready = {} };
        self.remaining -= 1;
        w.wakeByRef();
        return .pending;
    }
};

/// Single-consumer list. The active future keeps its own header alive until
/// this same consumer processes its next runnable. Tracking adds no wake source.
pub const Parked = struct {
    list: List = .{},

    pub fn remove(self: *Parked, r: Runnable) void {
        if (r.header.parked) {
            swapRemove(&self.list, &r.header.parked_node);
            r.header.parked = false;
        }
    }
    pub fn run(self: *Parked, r: Runnable, closing: *const bool) anyerror!void {
        self.remove(r);
        const weak = r.weakWaker();
        defer weak.deinit();
        try r.runChecked();
        const strong = weak.upgrade() orelse return;
        defer strong.deinit();
        if (closing.*) {
            weak.cancel();
        } else {
            r.header.parked = true;
            self.list.append(&r.header.parked_node);
        }
    }
    pub fn cancelSession(self: *Parked, session: SessionId) void {
        var cursor = self.list.first;
        while (cursor) |node| {
            cursor = node.next;
            const h: *Header = @alignCast(@fieldParentPtr("parked_node", node));
            if (h.info.session_id == session) h.notify(true);
        }
    }
    pub fn cancelAll(self: *Parked) void {
        var cursor = self.list.first;
        while (cursor) |node| {
            cursor = node.next;
            const h: *Header = @alignCast(@fieldParentPtr("parked_node", node));
            h.notify(true);
        }
    }
};
