//! Deterministic executor extensions. These wrappers borrow the executor.
//! As in GPUI, applying a test extension to a native executor is a bug.
const std = @import("std");
const builtin = @import("builtin");
const s = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const invoke = @import("../entity.zig").invoke;

pub const TestBackgroundExecutorExt = struct {
    scheduler: *s.TestScheduler,
    pub fn init(bg: executor.BackgroundExecutor) TestBackgroundExecutorExt {
        return .{ .scheduler = bg.scheduler().asTest() orelse @panic("expected a test executor") };
    }
    pub fn simulateRandomDelay(self: TestBackgroundExecutorExt) s.Yield {
        return self.scheduler.yieldRandom();
    }
    pub fn advanceClock(self: TestBackgroundExecutorExt, duration: s.Duration) !void {
        try self.scheduler.advanceClock(duration);
    }
    pub fn tick(self: TestBackgroundExecutorExt) !bool {
        return self.scheduler.tick();
    }
    pub fn runUntilParked(self: TestBackgroundExecutorExt) !void {
        try self.scheduler.run();
    }
    pub fn allowBlockingThreads(self: TestBackgroundExecutorExt) void {
        self.scheduler.allowBlockingThreads();
    }
    pub fn forbidBlockingThreads(self: TestBackgroundExecutorExt) void {
        self.scheduler.forbidBlockingThreads();
    }
    pub fn allowParking(self: TestBackgroundExecutorExt) void {
        self.scheduler.allowParking();
        const log = if (builtin.link_libc) blk: {
            break :blk if (std.c.getenv("GPUI_RUN_UNTIL_PARKED_LOG")) |z| std.mem.span(z) else "";
        } else if (builtin.is_test and std.process.Environ.Block == std.process.Environ.PosixBlock)
            std.testing.environ.getPosix("GPUI_RUN_UNTIL_PARKED_LOG") orelse ""
        else
            "";
        if (@import("../env_flag.zig").enabled(log)) std.log.warn("GPUI test executor enabled parking", .{});
    }
    pub fn forbidParking(self: TestBackgroundExecutorExt) void {
        self.scheduler.forbidParking();
    }
    pub fn setBlockOnTicks(self: TestBackgroundExecutorExt, range: s.TickRange) void {
        self.scheduler.setTimeoutTicks(range);
    }
    pub fn rng(self: TestBackgroundExecutorExt) s.SharedRng {
        return self.scheduler.rng();
    }
    pub fn setNumCpus(self: TestBackgroundExecutorExt, count: usize) void {
        self.scheduler.setNumCpus(count);
    }
};

pub const TestForegroundExecutorExt = struct {
    foreground: executor.ForegroundExecutor,
    pub fn init(fg: executor.ForegroundExecutor) TestForegroundExecutorExt {
        return .{ .foreground = fg };
    }
    /// The scheduler is blocked without excluding the caller's own session.
    pub fn blockTest(self: TestForegroundExecutorExt, future: anytype) !@TypeOf(future.*).Output {
        return self.foreground.scheduler().blockOn(future);
    }
};

fn Callback(comptime T: type) type {
    return if (@typeInfo(T) == .@"fn") *const T else T;
}

fn Wait(comptime Predicate: type) type {
    return struct {
        const Self = @This();
        pub const Output = void;
        scheduler: *s.TestScheduler,
        timeout: s.Duration,
        start: ?s.Instant = null,
        timer: ?s.Timer = null,
        predicate: Predicate,
        pub fn deinit(self: *Self) void {
            if (self.timer) |*timer| timer.deinit();
            self.scheduler.deinit();
            self.* = undefined;
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(void) {
            const ts = self.scheduler;
            if (self.start == null) self.start = ts.clock().now();
            if (self.timer) |*timer| {
                if (timer.poll(w) == .pending) return .pending;
                timer.deinit();
                self.timer = null;
            }
            while (true) {
                // Run work due at the deadline before deciding that it expired.
                ts.run() catch |err| return .{ .failed = err };
                const callback = if (@typeInfo(Predicate) == .pointer) self.predicate else &self.predicate;
                if (invoke(callback, .{})) return .{ .ready = {} };
                const elapsed = @max(0, self.start.?.durationTo(ts.clock().now()).nanoseconds);
                const remaining = self.timeout.nanoseconds -| elapsed;
                if (remaining <= 0) return .{ .failed = error.Timeout };
                const duration: s.Duration = .fromNanoseconds(@min(remaining, 10 * std.time.ns_per_ms));
                self.timer = ts.timer(duration) catch |err| return .{ .failed = err };
                if (self.timer.?.poll(w) == .pending) return .pending;
                self.timer.?.deinit();
                self.timer = null;
            }
        }
    };
}

/// Poll immediately and at most every ten virtual milliseconds. Deinit the
/// returned future even after timeout. Pointer predicate captures are borrowed.
pub fn waitFor(ts: *s.TestScheduler, timeout: s.Duration, ready: anytype) Wait(Callback(@TypeOf(ready))) {
    return .{ .scheduler = ts.clone(), .timeout = timeout, .predicate = ready };
}
