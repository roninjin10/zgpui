//! Owner-driven local sessions, ported from gpui_scheduler/local_session.rs.
//! The notifier can run on any producer thread. Its context must outlive all
//! submissions. Polling, cancellation and local destruction run on the owner.
const std = @import("std");
const c = @import("core.zig");
const e = @import("executor.zig");
const platform = @import("../platform_scheduler.zig");
const api = @import("../executor.zig");
pub const TurnKind = enum { normal, idle };
pub const NextIdleTurn = union(enum) { empty, untimed, deadline: c.Instant };
pub const WakeStatus = enum { rearmed, more_work };
pub const PerTurn = struct { context: *anyopaque, notify: *const fn (*anyopaque, c.LocalDispatch) void };
pub const Coalesced = struct { context: *anyopaque, wake: *const fn (*anyopaque) void };
pub const NotifyMode = union(enum) { per_turn: PerTurn, coalesced: Coalesced };
pub const LocalSession = Session(false);
pub const ForegroundSession = Session(true);

fn Session(comptime foreground: bool) type {
    return struct {
        const Self = @This();
        const Backend = if (foreground) platform.PlatformDispatcher else e.Scheduler;
        backend: e.Scheduler,
        id: c.SessionId,
        owner: std.Thread.Id,
        mode: NotifyMode,
        refs: std.atomic.Value(usize) = .init(1),
        mutex: std.Io.Mutex = .init,
        queue: std.DoublyLinkedList = .{},
        lanes: c.TurnLanes = .{},
        total: usize = 0,
        idle: usize = 0,
        signalled: bool = false,
        closed: bool = false,
        parked: c.Parked = .{},
        published: std.Io.Condition = .init,

        pub fn init(backend: Backend, notify: PerTurn) !*Self {
            return create(backend, .{ .per_turn = notify });
        }
        pub fn withWake(backend: Backend, wake: Coalesced) !*Self {
            return create(backend, .{ .coalesced = wake });
        }
        fn create(source: Backend, mode: NotifyMode) !*Self {
            const ps = if (foreground) try platform.PlatformScheduler.init(source) else {};
            defer if (foreground) ps.deinit();
            const backend = if (foreground) ps.scheduler() else source;
            const a = backend.allocator;
            const self = try a.create(Self);
            self.* = .{
                .backend = backend.clone(),
                .owner = c.currentThreadId(),
                .id = if (foreground) ps.nextSessionId() else if (backend.asTest()) |ts| ts.allocateSessionId() else .init(0),
                .mode = mode,
            };
            return self;
        }
        fn check(self: *Self) void {
            if (self.owner != c.currentThreadId()) @panic("session must be driven on its owner thread");
        }
        fn lock(self: *Self) void {
            self.mutex.lockUncancelable(self.backend.io);
        }
        fn unlock(self: *Self) void {
            self.mutex.unlock(self.backend.io);
        }
        fn cast(ptr: *anyopaque) *Self {
            return @ptrCast(@alignCast(ptr));
        }
        fn retain(ptr: *anyopaque) void {
            _ = cast(ptr).refs.fetchAdd(1, .monotonic);
        }
        fn release(ptr: *anyopaque) void {
            const self = cast(ptr);
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            const backend = self.backend;
            backend.allocator.destroy(self);
            backend.deinit();
        }
        pub fn executor(self: *Self) if (foreground) api.ForegroundExecutor else e.LocalExecutor {
            self.check();
            var local = e.LocalExecutor.init(self.id, self.backend, .{
                .context = self,
                .enqueue = enqueue,
                .lifetime = .{ .retain = retain, .release = release },
            });
            local.custom = false;
            return if (foreground) .fromLocal(local) else local;
        }
        fn enqueue(ptr: *anyopaque, r: c.Runnable, info: c.ScheduleInfo) void {
            const self = cast(ptr);
            const h = r.header;
            const policy: c.LocalDispatch = if (self.mode == .coalesced and info.policy == .when_idle) .{ .when_idle = null } else info.policy;
            const deadline = if (policy == .when_idle and policy.when_idle != null) c.deadline(self.backend.clock().now(), policy.when_idle.?) else null;
            self.lock();
            // A wake can have claimed a sleeping task before close but
            // still be publishing it. Return that task to the owner even
            // when the session has closed. Fresh sendable work can drop here.
            if (self.closed and !h.parked) {
                self.unlock();
                r.deinit();
                return;
            }
            h.info = info;
            h.info.policy = policy;
            h.idle_deadline = deadline;
            if (self.mode == .coalesced) {
                self.lanes.append(&self.queue, &h.queue_node, policy);
            } else self.queue.append(&h.queue_node);
            self.total += 1;
            if (self.closed) self.published.signal(self.backend.io);
            if (policy == .when_idle) self.idle += 1;
            const post = !self.closed and (self.mode == .per_turn or !self.signalled);
            self.signalled = true;
            self.unlock();
            if (post) switch (self.mode) {
                .per_turn => |n| n.notify(n.context, policy),
                .coalesced => |n| n.wake(n.context),
            };
        }
        pub fn pendingTurns(self: *Self) usize {
            self.lock();
            defer self.unlock();
            return self.total;
        }
        pub fn hasPendingTurns(self: *Self) bool {
            return self.pendingTurns() != 0;
        }
        pub fn pendingIdleTurns(self: *Self) usize {
            self.lock();
            defer self.unlock();
            return self.idle;
        }
        pub fn nextIdleTurn(self: *Self) NextIdleTurn {
            self.lock();
            defer self.unlock();
            var result: NextIdleTurn = if (self.idle == 0) .empty else .untimed;
            var it = self.queue.first;
            while (it) |node| : (it = node.next) {
                if (c.Runnable.fromNode(node).header.idle_deadline) |at| {
                    if (result != .deadline or at.nanoseconds < result.deadline.nanoseconds) result = .{ .deadline = at };
                }
            }
            return result;
        }
        pub fn rearmWake(self: *Self) WakeStatus {
            self.lock();
            defer self.unlock();
            if (self.total != 0 and !self.closed) return .more_work;
            self.signalled = false;
            return .rearmed;
        }
        pub fn rearmOrWake(self: *Self) void {
            const wake = self.mode.coalesced;
            if (self.rearmWake() == .more_work) wake.wake(wake.context);
        }
        fn take(self: *Self, kind: ?TurnKind) ?c.Runnable {
            self.check();
            const now = self.backend.clock().now();
            self.lock();
            defer self.unlock();
            if (self.mode == .coalesced) {
                const node = if (kind) |requested| switch (requested) {
                    .normal => self.queue.popFirst(),
                    .idle => self.lanes.idle.popFirst(),
                } else self.lanes.take(&self.queue);
                const r = c.Runnable.fromNode(node orelse return null);
                self.total -= 1;
                if (r.header.info.policy == .when_idle) self.idle -= 1;
                return r;
            }
            var choice: ?*std.DoublyLinkedList.Node = null;
            var earliest: ?c.Instant = null;
            var it = self.queue.first;
            while (it) |node| : (it = node.next) {
                const h = c.Runnable.fromNode(node).header;
                const idle = h.info.policy == .when_idle;
                if (kind) |k| if ((k == .idle) != idle) continue;
                if (choice == null) choice = node;
                if (kind != .idle) break;
                if (h.idle_deadline) |at| {
                    if (at.nanoseconds <= now.nanoseconds and (earliest == null or at.nanoseconds < earliest.?.nanoseconds)) {
                        earliest = at;
                        choice = node;
                    }
                }
            }
            const node = choice orelse return null;
            const r = c.Runnable.fromNode(node);
            self.queue.remove(node);
            self.total -= 1;
            if (r.header.info.policy == .when_idle) self.idle -= 1;
            return r;
        }
        fn drive(self: *Self, kind: ?TurnKind) bool {
            self.check();
            if (self.closed) return false;
            const r = self.take(kind) orelse return false;
            // A poll may drop the session itself.
            retain(self);
            defer release(self);
            self.parked.run(r, &self.closed) catch {};
            return true;
        }
        pub fn turn(self: *Self) bool {
            return self.drive(null);
        }
        pub fn turnKind(self: *Self, kind: TurnKind) bool {
            return self.drive(kind);
        }
        pub fn isClosed(self: *Self) bool {
            self.lock();
            defer self.unlock();
            return self.closed;
        }
        pub fn close(self: *Self) void {
            self.check();
            self.lock();
            if (self.closed) {
                self.unlock();
                return;
            }
            self.closed = true;
            self.unlock();
            self.parked.cancelAll();
            while (true) {
                while (self.take(null)) |r| {
                    self.parked.remove(r);
                    r.deinit();
                }
                if (self.parked.list.first == null) return;
                self.lock();
                while (self.total == 0) self.published.waitUncancelable(self.backend.io, &self.mutex);
                self.unlock();
            }
        }
        pub fn deinit(self: *Self) void {
            self.close();
            release(self);
        }
    };
}
