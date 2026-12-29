//! One-shot prompt replies for window/prompts.rs and app/async_context.rs
//! in crates/gpui/src, zed-industries/gpui 8033604e6b36. Zig rewrite under
//! Apache-2.0. An in-process Window needs no platform executor to reply.
const std = @import("std");
const scheduler = @import("../../scheduler.zig");
const Waker = scheduler.Waker;
const Poll = scheduler.Poll(usize);

/// One sender (the presenting window) and one receiver. Either may go away
/// first. The receiver can move to a worker, but has only one polling owner.
/// Never invoke waker hooks under the lock, including on replacement.
pub const Reply = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    lock: std.Io.Mutex = .init,
    waiter: ?Waker = null,
    result: Poll = .pending,
    receiver_alive: bool = true,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Reply {
        const self = try allocator.create(Reply);
        self.* = .{ .allocator = allocator, .io = io };
        return self;
    }

    /// Consumes the sender. Dropping the receiver never dismisses a prompt.
    pub fn finish(self: *Reply, index: ?usize) void {
        self.lock.lockUncancelable(self.io);
        std.debug.assert(self.result == .pending);
        self.result = if (index) |i| .{ .ready = i } else .cancelled;
        const waiter = self.waiter;
        self.waiter = null;
        const destroy = !self.receiver_alive;
        self.lock.unlock(self.io);
        if (destroy) self.allocator.destroy(self);
        if (waiter) |w| w.wake();
    }

    pub fn poll(self: *Reply, waker: Waker) Poll {
        const next = waker.clone();
        self.lock.lockUncancelable(self.io);
        const result = self.result;
        const old = self.waiter;
        if (result == .pending) self.waiter = next;
        self.lock.unlock(self.io);
        if (result != .pending) next.deinit();
        if (old) |w| w.deinit();
        return result;
    }

    pub fn dropReceiver(self: *Reply) void {
        self.lock.lockUncancelable(self.io);
        self.receiver_alive = false;
        const waiter = self.waiter;
        self.waiter = null;
        const destroy = self.result != .pending;
        self.lock.unlock(self.io);
        if (destroy) self.allocator.destroy(self);
        if (waiter) |w| w.deinit();
    }
};
