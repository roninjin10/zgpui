//! Generation-independent callbacks for browser promises. JS owns only IDs.
//! Owners detach before releasing memory, so queued resolutions become no-ops.
const std = @import("std");
const h = @import("host.zig");
const s = @import("../scheduler.zig");
const A = std.mem.Allocator;
pub const Pending = struct {
    context: *anyopaque,
    deliver: *const fn (*anyopaque, h.Event, h.Packet) anyerror!bool,
    failed: ?anyerror = null,
    waiter: ?s.Waker = null,
    owner: ?*Hub = null,
    id: u32 = 0,
    pub fn deinit(self: *Pending) void {
        if (self.owner) |hub| {
            hub.lock();
            _ = hub.items.remove(self.id);
            hub.unlock();
        }
        self.owner = null;
        if (self.waiter) |w| w.deinit();
        self.waiter = null;
    }
    pub fn wake(self: *Pending) void {
        const prev = self.waiter orelse return;
        self.waiter = null;
        prev.wake();
    }
    pub fn wait(self: *Pending, w: s.Waker) void {
        if (self.waiter) |prev| prev.deinit();
        self.waiter = w.clone();
    }
};
pub const Hub = struct {
    a: A,
    host: h.Host,
    items: std.AutoHashMapUnmanaged(u32, *Pending) = .empty,
    serial: u32 = 1,
    // Browser callbacks run on the document thread. A worker may remove a
    // request or poll its stream concurrently. The platform outlives every
    // worker. Never call a task's wake operation inside the critical section.
    mutex: std.atomic.Mutex = .unlocked,
    pub fn lock(self: *Hub) void {
        if (@import("heap.zig").enabled) while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *Hub) void {
        if (@import("heap.zig").enabled) self.mutex.unlock();
    }
    pub fn deinit(self: *Hub) void {
        var it = self.items.valueIterator();
        while (it.next()) |ptr| {
            ptr.*.owner = null;
            ptr.*.failed = error.PlatformClosed;
            ptr.*.wake();
        }
        self.items.deinit(self.a);
        self.items = .empty;
    }
    pub fn contains(self: *Hub, id: u32) bool {
        self.lock();
        defer self.unlock();
        return self.items.contains(id);
    }
    pub fn add(self: *Hub, p: *Pending) !u32 {
        self.lock();
        defer self.unlock();
        var id = self.serial;
        while (id == 0 or self.items.contains(id)) id +%= 1;
        self.serial = id +% 1;
        try self.items.putNoClobber(self.a, id, p);
        p.owner = self;
        p.id = id;
        return id;
    }
    pub fn complete(self: *Hub, op: h.Event, packet: h.Packet) bool {
        var waiter: ?s.Waker = null;
        self.lock();
        defer {
            self.unlock();
            if (waiter) |w| w.wake();
        }
        const target = self.items.get(packet.id) orelse return false;
        if (target.failed != null) return false;
        const more = target.deliver(target.context, op, packet) catch |err| blk: {
            target.failed = err;
            break :blk false;
        };
        waiter = target.waiter;
        target.waiter = null;
        return more;
    }
};
