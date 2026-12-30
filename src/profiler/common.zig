//! Clocks and bounded storage for the Zig rewrite of crates/gpui/src/profiler.rs
//! and profiler/journal.rs (Apache-2.0).
const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
pub const enabled = if (@hasDecl(root, "gpui_profiler_enabled")) root.gpui_profiler_enabled else true;
const Allocator = std.mem.Allocator;
const Instant = std.Io.Timestamp;
const Duration = std.Io.Duration;

/// Zig permits atomics up to pointer width on wasm32. Serialize the
/// full sequence number and trace flag in shared-memory browser builds.
pub const AtomicU64 = if (!builtin.single_threaded and builtin.cpu.arch != .wasm32) std.atomic.Value(u64) else struct {
    raw: u64,
    guard: if (builtin.single_threaded) void else SpinLock = if (builtin.single_threaded) {} else .{},

    pub fn init(value: u64) @This() {
        return .{ .raw = value };
    }

    pub fn load(self: *const @This(), comptime order: std.builtin.AtomicOrder) u64 {
        _ = order;
        if (!builtin.single_threaded) @constCast(&self.guard).lock();
        defer if (!builtin.single_threaded) @constCast(&self.guard).unlock();
        return self.raw;
    }

    pub fn store(self: *@This(), value: u64, comptime order: std.builtin.AtomicOrder) void {
        _ = order;
        if (!builtin.single_threaded) self.guard.lock();
        defer if (!builtin.single_threaded) self.guard.unlock();
        self.raw = value;
    }
};

/// Borrowed clock. A scheduler clock must outlive every journal/monitor using
/// it, and allow cross-thread reads. Scheduler clocks that only supply now()
/// still use the native suspend clock. Simulations can supply suspendedTime()
/// for deterministic suspend detection, or return null to opt out.
pub const Clock = union(enum) {
    system: std.Io,
    custom: struct {
        context: *const anyopaque,
        read: *const fn (*const anyopaque) Instant,
        read_utc: ?*const fn (*const anyopaque) Instant = null,
        suspended: ?*const fn (*const anyopaque) ?Duration,
    },

    pub fn from(ptr: anytype) Clock {
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        const Adapter = struct {
            fn read(ctx: *const anyopaque) Instant {
                const p: *const T = @ptrCast(@alignCast(ctx));
                return p.now();
            }
            fn readUtc(ctx: *const anyopaque) Instant {
                const p: *const T = @ptrCast(@alignCast(ctx));
                return p.utcNow();
            }
            fn suspended(ctx: *const anyopaque) ?Duration {
                const p: *const T = @ptrCast(@alignCast(ctx));
                return p.suspendedTime();
            }
        };
        return .{ .custom = .{
            .context = ptr,
            .read = Adapter.read,
            .read_utc = if (@hasDecl(T, "utcNow")) Adapter.readUtc else null,
            .suspended = if (@hasDecl(T, "suspendedTime")) Adapter.suspended else null,
        } };
    }
    pub fn now(self: Clock) Instant {
        return switch (self) {
            .system => |io| .now(io, .awake),
            .custom => |c| c.read(c.context),
        };
    }
    /// Wall time for external correlation only. All profiling durations use now().
    pub fn utcNow(self: Clock) Instant {
        return switch (self) {
            .system => |io| .now(io, .real),
            .custom => |c| if (c.read_utc) |read| read(c.context) else .now(std.Io.Threaded.global_single_threaded.io(), .real),
        };
    }
    pub fn suspendedTime(self: Clock) ?Duration {
        return switch (self) {
            .system => |io| systemSuspendedTime(io),
            .custom => |c| if (c.suspended) |read| read(c.context) else systemSuspendedTime(std.Io.Threaded.global_single_threaded.io()),
        };
    }
};

pub fn systemClock(io: std.Io) Clock {
    return .{ .system = io };
}

/// The fallback for platform hooks that have no app scheduler. Only reads
/// timestamps, never submits work to the single-threaded Io implementation.
pub fn systemNow() Instant {
    return .now(std.Io.Threaded.global_single_threaded.io(), .awake);
}

const Windows = struct {
    extern "kernel32" fn QueryUnbiasedInterruptTime(time: *u64) callconv(.winapi) i32;
    extern "api-ms-win-core-realtime-l1-1-1" fn QueryInterruptTime(time: *u64) callconv(.winapi) void;
};

/// Read the suspend-excluding clock first. On Darwin and Linux Io maps
/// these to uptime/continuous time and monotonic/boottime respectively.
pub fn systemSuspendedTime(io: std.Io) ?Duration {
    switch (builtin.os.tag) {
        .macos, .linux => {
            const awake = Instant.now(io, .awake);
            return elapsed(awake, .now(io, .boot));
        },
        .windows => {
            var awake: u64 = undefined;
            var total: u64 = undefined;
            if (Windows.QueryUnbiasedInterruptTime(&awake) == 0) return null;
            Windows.QueryInterruptTime(&total);
            return .fromNanoseconds(@as(i96, total -| awake) * 100);
        },
        else => return null,
    }
}

pub fn elapsed(start: Instant, end: Instant) Duration {
    return .fromNanoseconds(@max(0, end.nanoseconds -| start.nanoseconds));
}
pub fn later(a: Instant, b: Instant) Instant {
    return .fromNanoseconds(@max(a.nanoseconds, b.nanoseconds));
}
pub fn earlier(a: Instant, b: Instant) Instant {
    return .fromNanoseconds(@min(a.nanoseconds, b.nanoseconds));
}
pub fn nanos(d: Duration) u64 {
    return std.math.lossyCast(u64, d.nanoseconds);
}

pub const SpinLock = struct {
    mutex: std.atomic.Mutex = .unlocked,
    pub fn lock(self: *SpinLock) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        self.mutex.unlock();
    }
};

/// Grows until its byte budget is full, then overwrites the oldest entry.
/// Logical sequence numbers are independent of the physical head.
pub fn TraceBuffer(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        items: std.ArrayList(T) = .empty,
        head: usize = 0,
        total_pushed: u64 = 0,

        pub fn clear(self: *Self, allocator: Allocator) void {
            self.items.deinit(allocator);
            self.* = .{};
        }
        pub fn push(self: *Self, allocator: Allocator, item: T) !void {
            if (self.items.items.len == capacity) {
                self.items.items[self.head] = item;
                self.head = (self.head + 1) % capacity;
            } else {
                if (self.items.capacity == self.items.items.len)
                    try self.items.ensureTotalCapacityPrecise(allocator, @min(capacity, @max(8, self.items.capacity * 2)));
                self.items.appendAssumeCapacity(item);
            }
            self.total_pushed += 1;
        }
        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }
        pub fn at(self: *const Self, index: usize) T {
            return self.items.items[(self.head + index) % self.len()];
        }
        /// Copy in logical order with at most two bulk transfers. Callers
        /// can release the worker's lock immediately after the snapshot.
        pub fn copyInto(self: *const Self, destination: []T) void {
            std.debug.assert(destination.len == self.len());
            const first = self.items.items[self.head..];
            @memcpy(destination[0..first.len], first);
            @memcpy(destination[first.len..], self.items.items[0..self.head]);
        }
        pub fn unseenStart(self: *const Self, cursor: u64) usize {
            return @intCast(@min(self.len(), cursor -| (self.total_pushed -| self.len())));
        }
    };
}

/// Deterministic, manually stepped clock for single-threaded scenarios.
pub const TestClock = struct {
    time: Instant = .zero,
    suspended: Duration = .zero,
    pub fn now(self: *const TestClock) Instant {
        return self.time;
    }
    pub fn suspendedTime(self: *const TestClock) ?Duration {
        return self.suspended;
    }
    pub fn advance(self: *TestClock, d: Duration) void {
        self.time = self.time.addDuration(d);
    }
    pub fn clock(self: *const TestClock) Clock {
        return .from(self);
    }
};

test "bounded traces retain chronological order after eviction and reset" {
    const a = std.testing.allocator;
    var ring: TraceBuffer(u32, 3) = .{};
    defer ring.clear(a);
    for (0..10) |i| try ring.push(a, @intCast(i));
    try std.testing.expectEqual(7, ring.at(0));
    try std.testing.expectEqual(9, ring.at(2));
    var copy: [3]u32 = undefined;
    ring.copyInto(&copy);
    try std.testing.expectEqualSlices(u32, &.{ 7, 8, 9 }, &copy);
    try std.testing.expectEqual(0, ring.unseenStart(3));
    try std.testing.expectEqual(2, ring.unseenStart(9));
    try std.testing.expectEqual(3, ring.unseenStart(15));
    ring.clear(a);
    try std.testing.expectEqual(0, ring.len());
}
