//! Queued event observations and notification-driven mutable conditions.
//! Zig rewrite of crates/gpui/src/app/test_context.rs under Apache-2.0.
const std = @import("std");
const testing = @import("../testing.zig");
const s = @import("../scheduler.zig");
const e = @import("../entity.zig");
const app = @import("../app.zig");
const sub = @import("../subscription.zig");
const common = @import("../element/common.zig");
const Bound = @import("session.zig").Bound;
const Allocator = std.mem.Allocator;

/// Unlike nextEvent, every event arriving between polls is retained. The
/// listener and consumer each hold one reference so either can close first.
pub fn Events(comptime E: type) type {
    return struct {
        const Self = @This();
        pub const Output = ?E;
        subscription: sub.Subscription,
        channel: *Channel,

        const Channel = struct {
            a: Allocator,
            refs: usize = 2,
            closed: bool = false,
            queue: std.Deque(E) = .empty,
            pulses: usize = 0,
            waiter: ?s.Waker = null,
            failure: ?anyerror = null,

            fn wake(self: *Channel) void {
                const waiter = self.waiter;
                self.waiter = null;
                if (waiter) |w| w.wake();
            }
            fn release(self: *Channel) void {
                self.refs -= 1;
                if (self.refs != 0) return;
                while (self.queue.popFront()) |v| {
                    var item = v;
                    common.drop(self.a, &item);
                }
                self.queue.deinit(self.a);
                self.a.destroy(self);
            }
            fn append(self: *Channel, value: *const E) !void {
                if (E == void) {
                    self.pulses = try std.math.add(usize, self.pulses, 1);
                    return;
                }
                try self.queue.ensureUnusedCapacity(self.a, 1);
                const item: E = if (comptime std.meta.hasFn(E, "clone"))
                    if (@typeInfo(@TypeOf(E.clone)).@"fn".param_types.len == 2)
                        try common.unwrap(value.clone(self.a))
                    else
                        try common.unwrap(value.clone())
                else if (comptime std.meta.hasFn(E, "deinit"))
                    @compileError("an owning event must implement clone")
                else
                    value.*;
                self.queue.pushBackAssumeCapacity(item);
            }
        };
        const Sender = struct {
            channel: *Channel,
            pub fn call(self: *Sender, _: anytype, value: *const E, _: *app.App) void {
                const ch = self.channel;
                if (ch.closed) return;
                ch.append(value) catch |err| {
                    // A gap would violate stream ordering. Drain the prefix
                    // and report the first failed clone/allocation exactly once.
                    ch.closed = true;
                    ch.failure = err;
                };
                ch.wake();
            }
            pub fn deinit(self: *Sender) void {
                self.channel.closed = true;
                self.channel.wake();
                self.channel.release();
            }
        };
        pub fn init(cx: *app.App, handle: anytype) !Self {
            const ch = try cx.allocator.create(Channel);
            errdefer cx.allocator.destroy(ch);
            ch.* = .{ .a = cx.allocator };
            return .{ .channel = ch, .subscription = try cx.subscribe(handle, E, Sender{ .channel = ch }) };
        }
        pub fn deinit(self: *Self) void {
            if (self.channel.waiter) |w| w.deinit();
            self.channel.waiter = null;
            self.subscription.deinit();
            self.channel.release();
            self.* = undefined;
        }
        pub fn isTerminated(self: *const Self) bool {
            const ch = self.channel;
            return ch.closed and ch.queue.len == 0 and ch.pulses == 0 and ch.failure == null;
        }
        /// Transfers ownership of each ready event to the caller.
        pub fn pollNext(self: *Self, w: s.Waker) s.Poll(?E) {
            const ch = self.channel;
            if (E == void) {
                if (ch.pulses != 0) {
                    ch.pulses -= 1;
                    return .{ .ready = {} };
                }
            } else if (ch.queue.popFront()) |v| return .{ .ready = v };
            if (ch.failure) |err| {
                ch.failure = null;
                return .{ .failed = err };
            }
            if (ch.closed) return .{ .ready = null };
            const next = w.clone();
            if (ch.waiter) |old| old.deinit();
            ch.waiter = next;
            return .pending;
        }
        pub const poll = pollNext;
    };
}

/// A pending condition borrows no App or entity storage. Closing the app,
/// releasing the entity, timeout and cancellation all release the listener.
pub fn Condition(comptime T: type, comptime F: type) type {
    return struct {
        const Self = @This();
        pub const Output = void;
        weak: app.AsyncApp,
        target: e.WeakEntity(T),
        stream: testing.Observation(void),
        ts: *s.TestScheduler,
        timer: ?s.Timer = null,
        predicate: Bound(F),
        allocator: Allocator,
        check: bool = true,
        done: bool = false,

        pub fn deinit(self: *Self) void {
            if (self.done) return;
            self.done = true;
            self.stream.deinit();
            if (self.timer) |*timer| timer.deinit();
            self.ts.deinit();
            self.target.deinit();
            self.weak.deinit();
            common.drop(self.allocator, &self.predicate);
        }
        fn finish(self: *Self, result: s.Poll(void)) s.Poll(void) {
            self.deinit();
            return result;
        }
        fn wait(self: *Self, w: s.Waker) s.Poll(void) {
            return switch (self.timer.?.poll(w)) {
                .pending => .pending,
                .ready => self.finish(.{ .failed = error.Timeout }),
                else => |result| self.finish(result),
            };
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(void) {
            if (self.done) return .{ .failed = error.AlreadyConsumed };
            if (self.timer == null) self.timer = self.ts.timer(.fromSeconds(3)) catch |err| return self.finish(.{ .failed = err });
            var checked = false;
            while (true) {
                if (self.check) {
                    checked = true;
                    self.check = false;
                    const pred = if (@typeInfo(Bound(F)) == .pointer) self.predicate else &self.predicate;
                    const ready = self.target.update(&self.weak, pred) catch |err| return self.finish(.{ .failed = err });
                    if (ready) return self.finish(.{ .ready = {} });
                }
                switch (self.stream.pollNext(w)) {
                    .pending => return self.wait(w),
                    .ready => |value| if (value != null) {
                        self.check = true;
                        // A predicate may notify itself. Yield between calls
                        // so it cannot monopolize a poll or starve the timer.
                        if (checked) {
                            const waiting = self.wait(w);
                            if (waiting == .pending) w.wakeByRef();
                            return waiting;
                        }
                    } else return self.finish(.{ .failed = error.EntityReleased }),
                    .failed => |err| return self.finish(.{ .failed = err }),
                    .cancelled => return self.finish(.cancelled),
                }
            }
        }
    };
}
