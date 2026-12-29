//! Single-thread test streams over the application's real subscription set.
//! Registration is synchronous, even for futures which have never been polled.
//! Releasing the entity drops the listener, closes the stream and wakes any
//! pending consumer. Dropping the stream unregisters its listeners.
const std = @import("std");
const Allocator = std.mem.Allocator;
const s = @import("../scheduler.zig");
const e = @import("../entity.zig");
const App = @import("../app.zig").App;
const Subscription = @import("../subscription.zig").Subscription;
const drop = @import("../platform/binding.zig").drop;

fn copy(comptime T: type, a: Allocator, value: *const T) !T {
    if (comptime std.meta.hasFn(T, "clone")) {
        if (comptime @typeInfo(@TypeOf(T.clone)).@"fn".param_types.len == 2) return value.clone(a);
        return value.clone();
    }
    if (comptime std.meta.hasFn(T, "deinit")) @compileError("a resource-bearing event needs clone()");
    return value.*;
}

/// A fused stream of observations. pollNext transfers each event to the
/// caller. Only one consumer may wait at a time. Values clone on delivery.
pub fn Observation(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Output = ?T;
        channel: *Channel,
        subscriptions: [2]Subscription = @splat(.{}),
        finished: bool = false,

        const Channel = struct {
            allocator: Allocator,
            refs: usize = 1,
            senders: usize = 0,
            pending: usize = 0,
            // Events use a single slot for nextEvent. Notification streams
            // count pulses and do not allocate per message.
            event: ?T = null,
            sent: bool = false,
            waiter: ?s.Waker = null,
            failure: ?anyerror = null,
            pulse_only: bool = false,

            fn release(self: *Channel) void {
                self.refs -= 1;
                if (self.refs == 0) {
                    if (self.event) |*item| drop(self.allocator, item);
                    if (self.waiter) |w| w.deinit();
                    self.allocator.destroy(self);
                }
            }
            fn wake(self: *Channel) void {
                const waiter = self.waiter;
                self.waiter = null;
                if (waiter) |w| w.wake();
            }
            fn pulse(self: *Channel) void {
                if (self.pulse_only) self.pending = 1 else self.pending +|= 1;
                self.wake();
            }
            fn add(self: *Channel) void {
                self.refs += 1;
                self.senders += 1;
            }
            fn remove(self: *Channel) void {
                self.senders -= 1;
                if (self.senders == 0) self.wake();
                self.release();
            }
        };

        fn Listener(comptime E: type, comptime notification: bool) type {
            return struct {
                channel: *Channel,
                pub fn deinit(self: *@This()) void {
                    self.channel.remove();
                }
                pub const call = if (notification) notify else event;
                fn notify(self: *@This(), _: anytype, _: *App) void {
                    self.channel.pulse();
                }
                fn event(self: *@This(), _: anytype, value: *const E, _: *App) void {
                    const ch = self.channel;
                    if (T == void) {
                        ch.pulse();
                    } else if (!ch.sent) {
                        ch.sent = true;
                        ch.event = copy(T, ch.allocator, value) catch |err| {
                            ch.failure = err;
                            ch.wake();
                            return;
                        };
                        ch.wake();
                    }
                }
            };
        }

        fn init(a: Allocator) !Self {
            const channel = try a.create(Channel);
            channel.* = .{ .allocator = a };
            return .{ .channel = channel };
        }
        fn listen(self: *Self, handle: anytype, app: *App, comptime E: type, comptime notification: bool) !void {
            const slot = self.channel.senders;
            const sender = Listener(E, notification){ .channel = self.channel };
            self.channel.add();
            errdefer self.channel.remove();
            self.subscriptions[slot] = if (notification)
                try app.observe(handle, sender)
            else
                try app.subscribe(handle, E, sender);
        }

        pub fn deinit(self: *Self) void {
            if (self.channel.waiter) |w| w.deinit();
            self.channel.waiter = null;
            for (&self.subscriptions) |*subscription| subscription.deinit();
            self.channel.release();
            self.* = undefined;
        }
        pub fn isTerminated(self: *const Self) bool {
            const ch = self.channel;
            return self.finished or (ch.senders == 0 and ch.event == null and ch.pending == 0 and ch.failure == null);
        }
        pub fn pollNext(self: *Self, w: s.Waker) s.Poll(?T) {
            const ch = self.channel;
            if (ch.failure) |err| {
                ch.failure = null;
                return .{ .failed = err };
            }
            if (T == void) {
                if (ch.pending != 0) {
                    ch.pending -= 1;
                    return .{ .ready = {} };
                }
            } else if (ch.event) |value| {
                ch.event = null;
                return .{ .ready = value };
            }
            if (ch.senders == 0) {
                self.finished = true;
                return .{ .ready = null };
            }
            const next = w.clone();
            if (ch.waiter) |old| old.deinit();
            ch.waiter = next;
            return .pending;
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(?T) {
            return self.pollNext(w);
        }
    };
}

pub fn observe(handle: anytype, app: *App) !Observation(void) {
    var stream = try Observation(void).init(app.allocator);
    errdefer stream.deinit();
    app.startUpdate();
    defer app.finishUpdate();
    try stream.listen(handle, app, void, true);
    return stream;
}

fn Next(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Output = T;
        stream: ?Observation(T),
        pub fn deinit(self: *Self) void {
            if (self.stream) |*stream| stream.deinit();
            self.stream = null;
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(T) {
            const stream = if (self.stream) |*stream| stream else return .{ .failed = error.AlreadyConsumed };
            const result = stream.pollNext(w);
            if (result == .pending) return .pending;
            defer self.deinit();
            return switch (result) {
                .ready => |optional| if (optional) |value| .{ .ready = value } else .{ .failed = error.EntityReleased },
                .failed => |err| .{ .failed = err },
                .cancelled => .cancelled,
                .pending => unreachable,
            };
        }
    };
}

pub fn nextEvent(handle: anytype, comptime Event: type, app: *App) !Next(Event) {
    var stream = try Observation(Event).init(app.allocator);
    errdefer stream.deinit();
    app.startUpdate();
    defer app.finishUpdate();
    try stream.listen(handle, app, Event, false);
    return .{ .stream = stream };
}

/// Register before moving the test clock, including when duration is zero.
pub fn nextNotification(handle: anytype, advance_by: s.Duration, app: *App, ts: *s.TestScheduler) !Next(void) {
    var stream = try observe(handle, app);
    errdefer stream.deinit();
    stream.channel.pulse_only = true;
    try ts.advanceClock(advance_by);
    return .{ .stream = stream };
}

fn Predicate(comptime T: type) type {
    return if (@typeInfo(T) == .@"fn") *const T else T;
}
fn Condition(comptime T: type, comptime F: type) type {
    return struct {
        const Self = @This();
        pub const Output = void;
        app: *App,
        target: e.WeakEntity(T),
        stream: Observation(void),
        predicate: F,
        check: bool = true,
        done: bool = false,
        pub fn deinit(self: *Self) void {
            if (self.done) return;
            self.done = true;
            self.stream.deinit();
            self.target.deinit();
        }
        fn fail(self: *Self, err: anyerror) s.Poll(void) {
            self.deinit();
            return .{ .failed = err };
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(void) {
            if (self.done) return .{ .failed = error.AlreadyConsumed };
            while (true) {
                if (self.check) {
                    self.check = false;
                    var target = (self.target.upgrade() catch |err| return self.fail(err)) orelse return self.fail(error.EntityReleased);
                    defer target.deinit();
                    const pred = if (@typeInfo(F) == .pointer) self.predicate else &self.predicate;
                    if (e.invoke(pred, .{ target.read(self.app), @as(*const App, self.app) })) {
                        self.deinit();
                        return .{ .ready = {} };
                    }
                }
                switch (self.stream.pollNext(w)) {
                    .pending => return .pending,
                    .cancelled => return self.fail(error.EntityReleased),
                    .failed => |err| return self.fail(err),
                    .ready => |item| if (item != null) {
                        self.check = true;
                    } else return self.fail(error.EntityReleased),
                }
            }
        }
    };
}

/// The stable App pointer and any predicate context are borrowed through
/// completion. The entity is weak. The first poll checks even without a signal.
pub fn condition(handle: anytype, comptime Event: type, app: *App, predicate: anytype) !Condition(@TypeOf(handle.*).Value, Predicate(@TypeOf(predicate))) {
    var stream = try Observation(void).init(app.allocator);
    errdefer stream.deinit();
    app.startUpdate();
    defer app.finishUpdate();
    try stream.listen(handle, app, void, true);
    try stream.listen(handle, app, Event, false);
    return .{ .target = handle.downgrade(), .app = app, .stream = stream, .predicate = predicate };
}

pub fn TestEntityExt(comptime T: type) type {
    return struct {
        const Self = @This();
        handle: *const e.Entity(T),
        app: *App,
        scheduler: *s.TestScheduler,
        pub fn init(handle: *const e.Entity(T), app: *App, ts: *s.TestScheduler) Self {
            return .{ .handle = handle, .app = app, .scheduler = ts };
        }
        pub fn nextEvent(self: Self, comptime Event: type) !Next(Event) {
            return @import("entity.zig").nextEvent(self.handle, Event, self.app);
        }
        pub fn nextNotification(self: Self, duration: s.Duration) !Next(void) {
            return @import("entity.zig").nextNotification(self.handle, duration, self.app, self.scheduler);
        }
        pub fn condition(self: Self, comptime Event: type, predicate: anytype) !Condition(T, Predicate(@TypeOf(predicate))) {
            return @import("entity.zig").condition(self.handle, Event, self.app, predicate);
        }
    };
}
