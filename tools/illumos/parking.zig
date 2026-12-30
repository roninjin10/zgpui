//! illumos thread parking for Zig 0.17.1's Io.Threaded. The caller has
//! already published the wake flag with release ordering. Synchronize the
//! flag check and wait with the notifier to prevent a lost pre-wait signal.
//! A collision can wake peers. Only the intended thread consumes its flag.
const std = @import("std");
const c = std.c;
const Io = std.Io;

const Bucket = struct {
    mutex: c.pthread_mutex_t = .{},
    condition: c.pthread_cond_t = .{},

    fn lock(self: *Bucket) void {
        if (c.pthread_mutex_lock(&self.mutex) != .SUCCESS) @panic("illumos park lock failed");
    }
    fn unlock(self: *Bucket) void {
        if (c.pthread_mutex_unlock(&self.mutex) != .SUCCESS) @panic("illumos park unlock failed");
    }
};
var buckets: [64]Bucket = @splat(.{});

extern "c" fn pthread_cond_reltimedwait_np(
    cond: *c.pthread_cond_t,
    mutex: *c.pthread_mutex_t,
    remaining: *const c.timespec,
) c.E;

pub fn park(timeout: Io.Timeout, flag: *std.atomic.Value(bool), comptime now: anytype, comptime timespec: anytype) error{Timeout}!void {
    // Compute the deadline just once, including lock contention and any
    // spurious wakeups. The OS wait takes a relative time.
    const end: ?Io.Clock.Timestamp = switch (timeout) {
        .none => null,
        .deadline => |d| d,
        .duration => |d| .{ .raw = now(d.clock).addDuration(d.raw), .clock = d.clock },
    };
    const bucket = &buckets[std.Thread.getCurrentId() % buckets.len];
    bucket.lock();
    defer bucket.unlock();
    while (!flag.swap(false, .acquire)) {
        const err = if (end) |deadline| timed: {
            const ns = now(deadline.clock).durationTo(deadline.raw).nanoseconds;
            if (ns <= 0) return error.Timeout;
            const ts = timespec(ns);
            break :timed pthread_cond_reltimedwait_np(&bucket.condition, &bucket.mutex, &ts);
        } else c.pthread_cond_wait(&bucket.condition, &bucket.mutex);
        switch (err) {
            .SUCCESS, .INTR, .TIMEDOUT => continue,
            else => @panic("illumos park wait failed"),
        }
    }
}

pub fn unpark(tids: []const std.Thread.Id) void {
    for (tids) |tid| {
        const bucket = &buckets[tid % buckets.len];
        bucket.lock();
        defer bucket.unlock();
        if (c.pthread_cond_broadcast(&bucket.condition) != .SUCCESS) @panic("illumos unpark failed");
    }
}
