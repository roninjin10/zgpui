//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/dispatcher.rs.
//! The priority queues, dedicated workers, profiler and monotonic timer are
//! shared with ThreadedDispatcher. The pipe integrates its main queue with
//! the display fd. Both ends stay live through the last late executor wake.
const std = @import("std");
const builtin = @import("builtin");
const s = @import("../scheduler.zig");
const ps = @import("../platform_scheduler.zig");
const td = @import("../threaded_dispatcher.zig");
const posix = std.posix;
const sys = posix.system;
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;

pub fn close(fd: i32) void {
    _ = sys.close(fd);
}

pub fn setFlag(fd: i32, comptime get: i32, comptime set: i32, flag: u32) !void {
    const flags = sys.fcntl(fd, get, @as(usize, 0));
    if (posix.errno(flags) != .SUCCESS) return error.InvalidDescriptor;
    const result = sys.fcntl(fd, set, @as(usize, @intCast(flags)) | flag);
    if (posix.errno(result) != .SUCCESS) return error.CannotSetFlags;
}

fn nonblocking(fd: i32) !void {
    try setFlag(fd, posix.F.GETFL, posix.F.SETFL, @bitCast(posix.O{ .NONBLOCK = true }));
}

pub fn createPipe() ![2]i32 {
    var fds: [2]i32 = undefined;
    if (@import("unix.zig").desktop) {
        if (posix.errno(sys.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    } else {
        if (sys.pipe(&fds) != 0) return error.PipeFailed;
        errdefer for (fds) |fd| close(fd);
        for (fds) |fd| try setFlag(fd, posix.F.GETFD, posix.F.SETFD, 1);
    }
    return fds;
}

pub fn timeoutMs(timeout: ?Duration) i32 {
    const ns = @max((timeout orelse return -1).nanoseconds, 0);
    return @intCast(@min(@divTrunc(ns +| 999999, 1000000), std.math.maxInt(i32)));
}

pub const pipe_read_timeout: Duration = .fromSeconds(4);

pub const max_pipe_read_bytes = 512 * 1024 * 1024;

fn pipeNow() !std.Io.Timestamp {
    var ts: sys.timespec = undefined;
    if (sys.clock_gettime(.MONOTONIC, &ts) != 0) return error.ClockUnavailable;
    return .fromNanoseconds(@as(i96, ts.sec) * std.time.ns_per_s + ts.nsec);
}

/// Consume fd, including on error. The timeout covers the whole transfer.
pub fn readFdWithTimeout(a: Allocator, fd: i32, timeout: Duration) ![]u8 {
    const now = pipeNow() catch |err| {
        close(fd);
        return err;
    };
    return readFdWithDeadline(a, fd, now.addDuration(timeout), max_pipe_read_bytes);
}

/// Consume fd with an absolute CLOCK_MONOTONIC deadline shared by all
/// attempts. A ready descriptor cannot extend the deadline by trickling data.
pub fn readFdWithDeadline(a: Allocator, fd: i32, deadline: std.Io.Timestamp, limit: usize) ![]u8 {
    defer close(fd);
    try nonblocking(fd);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    var buf: [16384]u8 = undefined;
    while (true) {
        const remaining = (try pipeNow()).durationTo(deadline);
        if (remaining.nanoseconds <= 0) return error.Timeout;
        // Recompute remaining time after EINTR instead of retrying poll
        // with the same relative timeout.
        const ready = sys.poll(&fds, 1, timeoutMs(remaining));
        switch (posix.errno(ready)) {
            .INTR => continue,
            .SUCCESS => if (ready == 0) continue,
            else => return error.PollFailed,
        }
        const n = sys.read(fd, &buf, buf.len);
        switch (posix.errno(n)) {
            .INTR, .AGAIN => continue,
            .SUCCESS => {},
            else => return error.ReadFailed,
        }
        if (n == 0) return bytes.toOwnedSlice(a);
        const len: usize = @intCast(n);
        if (len > limit - bytes.items.len) return error.TransferTooLarge;
        try bytes.appendSlice(a, buf[0..len]);
    }
}

fn configure(_: []const u8, priority: s.ThreadPriority) void {
    if (priority != .high) return;
    if (builtin.os.tag == .freebsd) {
        // FreeBSD sys/sched.h. Match GPUI's best-effort request on this
        // worker only. A denied or out-of-range priority is non-fatal.
        const sched = struct {
            const fifo = 1;
            const Param = extern struct { sched_priority: c_int };
            extern "c" fn pthread_setschedparam(thread: std.c.pthread_t, policy: c_int, param: *const Param) c_int;
        };
        const rc = sched.pthread_setschedparam(std.c.pthread_self(), sched.fifo, &.{ .sched_priority = 65 });
        if (rc != 0) std.log.warn("could not set SCHED_FIFO priority 65 ({d})", .{rc});
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const rc = linux.sched_setscheduler(0, .{ .mode = .FIFO }, &.{ .priority = 65 });
        if (linux.errno(rc) != .SUCCESS) std.log.warn("could not set SCHED_FIFO priority 65 ({t})", .{linux.errno(rc)});
    }
}

pub const LinuxDispatcher = struct {
    pool: *td.ThreadedDispatcher,
    inner: ps.PlatformDispatcher,
    refs: std.atomic.Value(usize) = .init(1),
    pipe: [2]i32,
    stopped: std.atomic.Value(bool) = .init(false),

    pub fn init(a: Allocator, io: std.Io, options: td.Options) !*LinuxDispatcher {
        const self = try a.create(LinuxDispatcher);
        errdefer a.destroy(self);
        const pipe = try createPipe();
        errdefer for (pipe) |fd| close(fd);
        for (pipe) |fd| try nonblocking(fd);
        var opts = options;
        if (opts.configure_thread == null) opts.configure_thread = configure;
        const pool = try td.ThreadedDispatcher.initWithOptions(a, io, opts);
        self.* = .{ .pipe = pipe, .pool = pool, .inner = pool.dispatcher().clone() };
        return self;
    }

    pub fn deinit(self: *LinuxDispatcher) void {
        self.stop();
        self.pool.deinit();
        release(self);
    }

    pub fn stop(self: *LinuxDispatcher) void {
        self.stopped.store(true, .release);
        self.wakeup();
    }

    /// EAGAIN means an earlier ping is still pending. A producer publishes
    /// the runnable before writing, so draining can never lose that wake.
    pub fn wakeup(self: *LinuxDispatcher) void {
        while (posix.errno(sys.write(self.pipe[1], "!", 1)) == .INTR) {}
    }

    /// Wait for the foreground queue or the current display. Callers process
    /// ready display events before polling the snapshot of idle runnables.
    pub fn wait(self: *LinuxDispatcher, display_fd: i32, events: i16, timeout: ?Duration) !i16 {
        var fds = [_]posix.pollfd{
            .{ .fd = self.pipe[0], .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = display_fd, .events = events, .revents = 0 },
        };
        _ = try posix.poll(&fds, timeoutMs(timeout));
        if (fds[0].revents != 0) {
            var buf: [4096]u8 = undefined;
            // A bounded read avoids starving the display under continuous
            // submissions. Unconsumed bytes keep the next poll readable.
            _ = posix.read(self.pipe[0], &buf) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => return err,
            };
        }
        return fds[1].revents;
    }

    pub fn dispatcher(self: *LinuxDispatcher) ps.PlatformDispatcher {
        var result = self.inner;
        result.context = self;
        result.lifetime = .{ .retain = retain, .release = release };
        result.vtable = &.{
            .dispatch = background,
            .dispatch_blocking = blocking,
            .dispatch_on_main_thread = main,
            .dispatch_after = after,
            .is_main_thread = isMain,
            .spawn_dedicated_thread = dedicated,
        };
        return result;
    }

    fn from(ptr: *anyopaque) *LinuxDispatcher {
        return @ptrCast(@alignCast(ptr));
    }
    fn retain(ptr: *anyopaque) void {
        _ = from(ptr).refs.fetchAdd(1, .monotonic);
    }
    fn release(ptr: *anyopaque) void {
        const self = from(ptr);
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = self.inner.allocator;
        self.inner.deinit();
        for (self.pipe) |fd| close(fd);
        a.destroy(self);
    }
    fn isMain(ptr: *anyopaque) bool {
        return from(ptr).inner.isMainThread();
    }
    fn background(ptr: *anyopaque, r: s.Runnable, priority: s.Priority) void {
        from(ptr).inner.dispatch(r, priority);
    }
    fn blocking(ptr: *anyopaque, r: s.Runnable) void {
        from(ptr).inner.dispatchBlocking(r);
    }
    fn main(ptr: *anyopaque, r: s.Runnable, priority: s.Priority) void {
        const self = from(ptr);
        retain(ptr);
        defer release(ptr);
        self.inner.dispatchOnMainThread(r, priority);
        self.wakeup();
    }
    fn after(ptr: *anyopaque, duration: Duration, r: s.Runnable) !void {
        try from(ptr).inner.dispatchAfter(duration, r);
    }
    fn dedicated(ptr: *anyopaque, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) !void {
        try from(ptr).inner.spawnDedicatedThread(name, priority, body);
    }
};

test "linux pipe EOF and partial stalls" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "hello clipboard" }) |payload| {
        const fds = try createPipe();
        if (payload.len != 0) try std.testing.expectEqual(payload.len, @as(usize, @intCast(sys.write(fds[1], payload.ptr, payload.len))));
        close(fds[1]);
        const result = try readFdWithTimeout(a, fds[0], pipe_read_timeout);
        defer a.free(result);
        try std.testing.expectEqualStrings(payload, result);
        const stalled = try createPipe();
        defer close(stalled[1]);
        if (payload.len != 0) _ = sys.write(stalled[1], payload.ptr, payload.len);
        try std.testing.expectError(error.Timeout, readFdWithTimeout(a, stalled[0], .fromMilliseconds(1)));
    }
}

test "linux pipe transfer larger than kernel buffer" {
    const Writer = struct {
        fn run(fd: i32) void {
            defer close(fd);
            const data: [4096]u8 = @splat('z');
            var sent: usize = 0;
            while (sent < 1024 * 1024) {
                const n = sys.write(fd, &data, @min(data.len, 1024 * 1024 - sent));
                if (posix.errno(n) != .SUCCESS) return;
                sent += @intCast(n);
            }
        }
    };
    const fds = try createPipe();
    const writer = try std.Thread.spawn(.{}, Writer.run, .{fds[1]});
    defer writer.join();
    const bytes = try readFdWithTimeout(std.testing.allocator, fds[0], pipe_read_timeout);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(1024 * 1024, bytes.len);
    try std.testing.expect(std.mem.allEqual(u8, bytes, 'z'));
}

test "linux pipe progress cannot extend the overall timeout" {
    const Writer = struct {
        fn run(fd: i32) void {
            defer close(fd);
            for (0..12) |_| {
                std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch return;
                if (sys.write(fd, "x", 1) != 1) return;
            }
        }
    };
    const fds = try createPipe();
    // Keep a reader until the writer exits so a timed-out read cannot
    // send SIGPIPE to the test process.
    const spare = sys.dup(fds[0]);
    try std.testing.expect(posix.errno(spare) == .SUCCESS);
    defer close(@intCast(spare));
    const writer = try std.Thread.spawn(.{}, Writer.run, .{fds[1]});
    defer writer.join();
    const result = readFdWithTimeout(std.testing.allocator, fds[0], .fromMilliseconds(100));
    defer if (result) |bytes| std.testing.allocator.free(bytes) else |_| {};
    try std.testing.expectError(error.Timeout, result);
}

test "linux poll timeout rounds positive durations up and saturates" {
    try std.testing.expectEqual(-1, timeoutMs(null));
    try std.testing.expectEqual(0, timeoutMs(.fromNanoseconds(-1)));
    try std.testing.expectEqual(1, timeoutMs(.fromNanoseconds(1)));
    try std.testing.expectEqual(2, timeoutMs(.fromNanoseconds(1000001)));
    try std.testing.expectEqual(std.math.maxInt(i32), timeoutMs(.fromSeconds(1000000000)));
}

test "linux pipe rejects expired readable descriptors and only bytes beyond the limit" {
    const t = std.testing;
    const expired = try createPipe();
    close(expired[1]);
    try t.expectError(error.Timeout, readFdWithTimeout(t.allocator, expired[0], .zero));
    for ([_]usize{ 0, 3, 4 }) |limit| {
        const fds = try createPipe();
        try t.expectEqual(4, sys.write(fds[1], "four", 4));
        close(fds[1]);
        const result = readFdWithDeadline(t.allocator, fds[0], (try pipeNow()).addDuration(pipe_read_timeout), limit);
        defer if (result) |bytes| t.allocator.free(bytes) else |_| {};
        if (limit < 4) {
            try t.expectError(error.TransferTooLarge, result);
        } else {
            try t.expectEqualStrings("four", try result);
        }
    }
}
