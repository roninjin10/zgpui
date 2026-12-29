//! Zig rewrite under Apache-2.0 of FutureExt, WithTimeout and Timeout in
//! zed-industries/gpui crates/gpui/src/util.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const s = @import("../scheduler.zig");
const dropValue = @import("ownership.zig").dropValue;

/// The deadline expired while the inner future was pending.
pub const Timeout = struct {
    pub const message = "Timed out before future resolved";

    pub fn format(_: Timeout, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(message);
    }
};

/// A timeout is a completed result, including when the inner output is itself
/// an error union. This keeps it distinct from a failed or cancelled poll.
/// Use take to transfer the output or deinit to discard it. The destructor
/// also lets a detached task release an unobserved owned output.
pub fn TimeoutResult(comptime T: type) type {
    return union(enum) {
        success: T,
        timeout: Timeout,
        consumed,

        const Self = @This();

        /// The error to report when a task producing this result is detached.
        pub fn taskError(self: *const Self) ?anyerror {
            return switch (self.*) {
                .success => null,
                .timeout => error.Timeout,
                .consumed => error.AlreadyConsumed,
            };
        }

        /// Take the result once. An inner error remains part of T.
        pub fn take(self: *Self) error{ Timeout, AlreadyConsumed }!T {
            defer self.* = .consumed;
            return switch (self.*) {
                .success => |value| value,
                .timeout => error.Timeout,
                .consumed => error.AlreadyConsumed,
            };
        }

        pub fn deinit(self: *Self) void {
            var value = self.take() catch return;
            dropValue(&value);
        }
    };
}

/// Accept a future by value or a borrow of an already pinned future.
pub fn OutputOf(comptime F: type) type {
    return if (@typeInfo(F) == .pointer) std.meta.Child(F).Output else F.Output;
}

fn containsErrorUnion(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |opt| containsErrorUnion(opt.child),
        .error_union => true,
        else => false,
    };
}

/// The current scheduler drops optionals but skips error-union payloads.
/// Claim completed task results before relinquishing the handle so a
/// pre-poll cancellation also drops an already-produced owned success.
pub fn dropFuture(ptr: anytype) void {
    const F = @TypeOf(ptr.*);
    if (@typeInfo(F) == .pointer) return;
    const T = F.Output;
    if (comptime containsErrorUnion(T)) {
        if (F == s.Task(T) and ptr.* != .consumed and ptr.isReady()) {
            switch (ptr.poll(.noop)) {
                .ready => |result| {
                    var owned = result;
                    dropValue(&owned);
                },
                .cancelled, .failed => {},
                .pending => unreachable,
            }
            return;
        }
        if (@typeInfo(T) == .optional and F == s.FallibleTask(std.meta.Child(T)))
            return dropFuture(&ptr.task);
    }
    dropValue(ptr);
}

/// Moves a value future on successful timer registration. Passing a pointer
/// borrows its target instead, so the caller can resume it after a timeout.
/// The executor is only borrowed during construction.
pub const FutureExt = struct {
    pub fn withTimeout(future: anytype, timeout: std.Io.Duration, executor: anytype) !WithTimeout(@TypeOf(future)) {
        return .init(future, timeout, executor);
    }
};

/// Both arms are polled with the same borrowed waker. Once polling starts,
/// keep this value at a stable address until it completes or is deinitialized.
pub fn WithTimeout(comptime F: type) type {
    return struct {
        future: F,
        timer: s.Timer,
        finished: bool = false,

        const Self = @This();
        pub const Output = TimeoutResult(OutputOf(F));

        /// A failed timer registration leaves the input with the caller.
        pub fn init(future: F, timeout: std.Io.Duration, executor: anytype) !Self {
            return .{ .future = future, .timer = try executor.timer(timeout) };
        }

        /// Prefer the inner result even if the deadline has already elapsed.
        /// Release both registrations on every terminal path, including error.
        pub fn poll(self: *Self, waker: s.Waker) s.Poll(Output) {
            if (self.finished) return .{ .failed = error.AlreadyConsumed };
            const result: s.Poll(Output) = switch (self.future.poll(waker)) {
                .ready => |value| .{ .ready = .{ .success = value } },
                .cancelled => .cancelled,
                .failed => |err| .{ .failed = err },
                .pending => switch (self.timer.poll(waker)) {
                    .pending => return .pending,
                    .ready => .{ .ready = .{ .timeout = .{} } },
                    .cancelled => .cancelled,
                    .failed => |err| .{ .failed = err },
                },
            };
            self.deinit();
            return result;
        }

        /// Dropping a pending owned task requests cancellation. Timer.deinit
        /// releases its waker even when the scheduler still holds the sender.
        pub fn deinit(self: *Self) void {
            if (self.finished) return;
            self.finished = true;
            self.timer.deinit();
            dropFuture(&self.future);
        }
    };
}

const t = std.testing;
const ex = @import("../executor.zig");
const withTimeout = FutureExt.withTimeout;

test "virtual timeout starts at creation, advances exactly to the deadline and works before first poll" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const fg = ex.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    const start = bg.now();

    var ready = try withTimeout(s.Task(void).ready({}), .fromSeconds(1), &bg);
    defer ready.deinit();
    var ok = try fg.blockOn(&ready);
    try ok.take();
    try t.expectEqual(start, bg.now());
    try t.expectError(error.AlreadyConsumed, ok.take());

    var delayed = try withTimeout(try bg.timer(.fromSeconds(6000)), .fromSeconds(1), &bg);
    defer delayed.deinit();
    var expired = try fg.blockOn(&delayed);
    try t.expectEqual(std.time.ns_per_s, start.durationTo(bg.now()).nanoseconds);
    try t.expectFmt("Timed out before future resolved", "{f}", .{expired.timeout});
    try t.expectError(error.Timeout, expired.take());
    try t.expectEqual(error.AlreadyConsumed, delayed.poll(.noop).failed);

    var unpolled = try withTimeout(try bg.timer(.fromSeconds(6000)), .fromSeconds(1), bg);
    defer unpolled.deinit();
    try ts.advanceClock(.fromSeconds(2));
    var result = unpolled.poll(.noop).ready;
    try t.expectError(error.Timeout, result.take());
}

test "zero, negative, simultaneous and already elapsed deadlines always poll the future first" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    for ([_]std.Io.Duration{ .zero, .fromNanoseconds(-1) }) |timeout| {
        var ready = try withTimeout(s.Task(u32).ready(42), timeout, bg);
        defer ready.deinit();
        try t.expectEqual(42, ready.poll(.noop).ready.success);
        var pending = try withTimeout(s.Yield{}, timeout, bg);
        defer pending.deinit();
        try t.expect(pending.poll(.noop).ready == .timeout);
        try t.expect(!ts.hasPendingTasks());
    }
    var late = try withTimeout(try bg.timer(.fromSeconds(2)), .fromSeconds(1), bg);
    defer late.deinit();
    try ts.advanceClock(.fromSeconds(3));
    try t.expect(late.poll(.noop).ready == .success);

    var borrowed = try bg.timer(.fromSeconds(2));
    defer borrowed.deinit();
    var first = try withTimeout(&borrowed, .fromSeconds(1), bg);
    defer first.deinit();
    try t.expect((try bg.scheduler().blockOn(&first)) == .timeout);
    try t.expect(borrowed.poll(.noop) == .pending);
    try bg.scheduler().blockOn(&borrowed);
}

test "seeded races across foreground and background finish at the earlier virtual deadline, including ties" {
    var prng = std.Random.DefaultPrng.init(0x7e91_c498);
    const rng = prng.random();
    for (0..96) |seed| {
        var rt = try s.TestRuntime.init(t.allocator, t.io, .withSeed(seed));
        defer rt.deinit();
        const ts = rt.scheduler();
        const fg = ex.ForegroundExecutor.fromLocal(ts.foreground());
        defer fg.deinit();
        const bg = fg.backgroundExecutor();
        defer bg.deinit();
        const inner = rng.uintLessThan(u32, 32);
        const deadline = if (seed % 4 == 0) inner else rng.uintLessThan(u32, 32);
        const elapsed = @min(inner, deadline);
        const start = bg.now();
        var timed = try withTimeout(try bg.timer(.fromNanoseconds(inner)), .fromNanoseconds(deadline), bg);
        var task = (if (rng.boolean()) fg.spawn(timed) else bg.spawn(timed)) catch |err| {
            timed.deinit();
            return err;
        };
        defer task.deinit();
        try ts.run();
        if (elapsed != 0) {
            try ts.advanceClock(.fromNanoseconds(elapsed - 1));
            try t.expect(!task.isReady());
            try ts.advanceClock(.fromNanoseconds(1));
        }
        try t.expectEqual(elapsed, start.durationTo(bg.now()).nanoseconds);
        try t.expect(task.isReady());
        var result = task.poll(.noop).ready;
        defer result.deinit();
        try t.expectEqual(inner <= deadline, result == .success);
        try ts.runWithClockAdvancement();
        try t.expect(!ts.hasPendingTasks());
    }
}

const Tracked = struct {
    drops: *usize,
    polls: usize = 0,
    result: s.Poll(u8) = .pending,

    pub const Output = u8;
    pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
        self.polls += 1;
        return self.result;
    }
    pub fn deinit(self: *@This()) void {
        self.drops.* += 1;
    }
};

test "poll failure, cancellation and an ordinary output containing error.Timeout stay distinct" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var drops: usize = 0;
    var failed = try withTimeout(Tracked{ .drops = &drops, .result = .{ .failed = error.Rejected } }, .zero, bg);
    try t.expectError(error.Rejected, bg.scheduler().blockOn(&failed));
    failed.deinit();
    try t.expectEqual(1, drops);
    var cancelled = try withTimeout(Tracked{ .drops = &drops, .result = .cancelled }, .zero, bg);
    try t.expectError(error.TaskCancelled, bg.scheduler().blockOn(&cancelled));
    cancelled.deinit();
    try t.expectEqual(2, drops);

    const Inner = error{Timeout}!usize;
    var handled = try withTimeout(s.Task(Inner).ready(error.Timeout), .zero, bg);
    defer handled.deinit();
    var result = handled.poll(.noop).ready;
    try t.expect(result == .success);
    try t.expectError(error.Timeout, try result.take());

    var task = try bg.spawn(Tracked{ .drops = &drops });
    task.cancel();
    try ts.run();
    var fallible = try withTimeout(task.fallible(), .zero, bg);
    defer fallible.deinit();
    try t.expectEqual(null, fallible.poll(.noop).ready.success);
    try t.expectEqual(3, drops);
}

test "detached timeout reporting distinguishes an outer deadline from an inner error" {
    const discard = @import("ownership.zig").discardTaskResult;
    const Result = TimeoutResult(error{Timeout}!Owner);
    var drops: usize = 0;
    try t.expectEqual(error.Timeout, discard(Result{ .timeout = .{} }).?);
    try t.expectEqual(null, discard(Result{ .success = error.Timeout }));
    try t.expectEqual(null, discard(Result{ .success = Owner{ .drops = &drops } }));
    try t.expectEqual(1, drops);
}

test "a timeout or cancellation of its parent cancels a parked child and releases both wakers" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var drops: usize = 0;
    for (0..3) |mode| {
        const child = try bg.spawn(Tracked{ .drops = &drops });
        const timed = try withTimeout(child, .fromSeconds(2), bg);
        var parent = try bg.spawn(timed);
        defer parent.deinit();
        if (mode != 0) try ts.run();
        try t.expectEqual(mode, drops);
        if (mode == 2) {
            try ts.advanceClock(.fromSeconds(2));
            try t.expect(parent.poll(.noop).ready == .timeout);
        } else {
            parent.cancel();
            try ts.run();
            try t.expect(parent.poll(.noop) == .cancelled);
        }
        try t.expectEqual(mode + 1, drops);
        try ts.runWithClockAdvancement();
        try t.expect(!ts.hasPendingTasks());
    }
}

test "repoll replaces both wakers and deinit unregisters the loser before any later signal" {
    const Watch = struct {
        refs: usize = 0,
        wakes: usize = 0,
        fn asWaker(self: *@This()) s.Waker {
            return .{ .context = self, .vtable = &.{ .clone = clone, .drop = drop, .wake = wake } };
        }
        fn from(w: s.Waker) *@This() {
            return @ptrCast(@alignCast(w.context));
        }
        fn clone(w: s.Waker) s.Waker {
            from(w).refs += 1;
            return w;
        }
        fn drop(w: s.Waker) void {
            from(w).refs -= 1;
        }
        fn wake(w: s.Waker) void {
            from(w).wakes += 1;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    for (0..3) |mode| {
        var first: Watch = .{};
        var last: Watch = .{};
        var timed = try withTimeout(try bg.timer(.fromSeconds(if (mode == 0) 1 else 3)), .fromSeconds(2), bg);
        defer timed.deinit();
        try t.expect(timed.poll(first.asWaker()) == .pending);
        try t.expectEqual(2, first.refs);
        try t.expect(timed.poll(last.asWaker()) == .pending);
        try t.expectEqual(0, first.refs);
        try t.expectEqual(2, last.refs);
        if (mode == 2) {
            timed.deinit();
        } else {
            try ts.advanceClock(.fromSeconds(if (mode == 0) 1 else 2));
            try t.expectEqual(1, last.refs);
            try t.expectEqual(mode == 0, timed.poll(last.asWaker()).ready == .success);
        }
        try t.expectEqual(0, last.refs);
        try ts.runWithClockAdvancement();
        try t.expectEqual(0, first.wakes);
        try t.expectEqual(@intFromBool(mode != 2), last.wakes);
    }
}

const Owner = struct {
    drops: *usize,
    pub fn deinit(self: *@This()) void {
        self.drops.* += 1;
    }
};

test "owned successes transfer once or drop on abandonment, pre-poll cancellation and detach" {
    const Value = error{Invalid}!?Owner;
    const Job = struct {
        drops: *usize,
        cancel: ?*s.Task(TimeoutResult(Value)) = null,

        pub const Output = Value;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(Value) {
            if (self.cancel) |task| task.cancel();
            return .{ .ready = Owner{ .drops = self.drops } };
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ts.background();
    defer bg.deinit();
    var drops: usize = 0;
    const job = Job{ .drops = &drops };
    var detached = try bg.spawn(try withTimeout(job, .zero, bg));
    detached.detach();
    var cancelled: s.Task(TimeoutResult(Value)) = undefined;
    cancelled = try bg.spawn(try withTimeout(Job{ .drops = &drops, .cancel = &cancelled }, .zero, bg));
    defer cancelled.deinit();
    var ignored = try bg.spawn(try withTimeout(job, .zero, bg));
    defer ignored.deinit();
    var claimed = try bg.spawn(try withTimeout(job, .zero, bg));
    defer claimed.deinit();
    try ts.run();
    try t.expect(cancelled.poll(.noop) == .cancelled);
    try t.expectEqual(2, drops);
    ignored.deinit();
    try t.expectEqual(3, drops);
    var output = claimed.poll(.noop).ready;
    var value = (try try output.take()).?;
    output.deinit();
    try t.expectEqual(3, drops);
    value.deinit();
    try t.expectEqual(4, drops);

    var immediate = try withTimeout(s.Task(Value).ready(Owner{ .drops = &drops }), .zero, bg);
    immediate.deinit();
    immediate.deinit();
    try t.expectEqual(5, drops);

    var finished = try bg.spawn(job);
    try ts.run();
    var abandoned = try withTimeout(finished.fallible(), .zero, bg);
    abandoned.deinit();
    try t.expectEqual(6, drops);

    var failed = try withTimeout(s.Task(Value).ready(error.Invalid), .zero, bg);
    var failure_result = failed.poll(.noop).ready;
    failure_result.deinit();
    try t.expectEqual(6, drops);
}

test "runtime teardown cancels a detached timeout even if another wake outlives it" {
    const Pending = struct {
        retained: *?s.Waker,
        drops: *usize,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            if (self.retained.* == null) self.retained.* = w.clone();
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    var drops: usize = 0;
    var retained: ?s.Waker = null;
    defer if (retained) |w| w.deinit();
    {
        const bg = ts.background();
        defer bg.deinit();
        const pending = Pending{ .retained = &retained, .drops = &drops };
        var task = try bg.spawn(try withTimeout(pending, .fromSeconds(6000), bg));
        task.detach();
    }
    try ts.run();
    try t.expectEqual(0, drops);
    try rt.finish();
    try t.expectEqual(1, drops);
    retained.?.wakeByRef();
    try t.expectEqual(1, drops);
}

test "registration errors leave the future available and zero timeout requires no allocation" {
    const Reject = struct {
        pub fn timer(_: @This(), _: std.Io.Duration) !s.Timer {
            return error.TimerUnavailable;
        }
    };
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var rt = try s.TestRuntime.init(failing.allocator(), t.io, .{});
    defer rt.deinit();
    const ts = rt.scheduler();
    const bg = ex.BackgroundExecutor.fromScheduler(ts.background());
    defer bg.deinit();
    var drops: usize = 0;
    const input = Tracked{ .drops = &drops, .result = .{ .ready = 17 } };
    try t.expectError(error.TimerUnavailable, withTimeout(input, .fromSeconds(1), Reject{}));
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, withTimeout(input, .fromSeconds(1), &bg));
    try t.expectEqual(0, drops);
    try t.expect(!ts.hasPendingTasks());
    var retry = try withTimeout(input, .zero, &bg);
    defer retry.deinit();
    try t.expectEqual(17, retry.poll(.noop).ready.success);
    try t.expectEqual(1, drops);
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var rt = try s.TestRuntime.init(allocator, t.io, .{ .capture_pending_traces = false });
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var inner = try bg.timer(.fromSeconds(2));
    var timed = withTimeout(inner, .fromSeconds(1), bg) catch |err| {
        inner.deinit();
        return err;
    };
    var task = bg.spawn(timed) catch |err| {
        timed.deinit();
        return err;
    };
    defer task.deinit();
    var result = try bg.scheduler().blockOn(&task);
    try t.expectError(error.Timeout, result.take());
    try rt.finish();
}

test "all allocations in timer setup, submission and blocking unwind cleanly" {
    try t.checkAllAllocationFailures(t.allocator, allocationCase, .{});
}
