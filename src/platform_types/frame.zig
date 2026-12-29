//! Zig rewrite under Apache-2.0 of platform frame signaling in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const testing = std.testing;

/// All producers and the consumer must use the same monotonic clock.
pub const Instant = std.Io.Timestamp;

pub const FrameRequestSource = enum(u1) {
    native_callback = 0,
    local_schedule = 1,

    pub const default: FrameRequestSource = .native_callback;
};

/// A mandatory presentation bypasses all throttles. The inactive bypass
/// alone still observes power, thermal and animation limits.
pub const RequestFrameOptions = struct {
    bypass_inactive_throttling: bool = false,
    require_presentation: bool = false,
    force_render: bool = false,
    signal_at: ?Instant = null,
    signal_source: FrameRequestSource = .native_callback,
};

pub const FrameSignal = struct {
    at: Instant,
    source: FrameRequestSource,
};

/// Select the profiler feature at compile time. The disabled accumulator
/// has no storage and never calls its clock. Producers share a single
/// atomic (elapsed nanoseconds, source) pair with the draining UI thread.
/// This is a timestamp channel only and does not publish other frame data.
pub fn PlatformFrameSignal(comptime profiler: bool) type {
    return struct {
        const Self = @This();
        const empty = std.math.maxInt(u64);
        const max_offset = (empty >> 1) - 1;

        origin: if (profiler) Instant else void,
        first_signal: if (profiler) std.atomic.Value(u64) else void,

        pub fn init(io: std.Io) Self {
            return initAt(if (profiler) .now(io, .awake) else .zero);
        }

        /// Allows a simulated clock or an application-wide time origin.
        pub fn initAt(origin: Instant) Self {
            return .{
                .origin = if (profiler) origin else {},
                .first_signal = if (profiler) .init(empty) else {},
            };
        }

        /// Evaluate a zero-argument timestamp provider only when profiling.
        pub inline fn capture(clock: anytype) ?Instant {
            return if (profiler) clock() else null;
        }

        pub inline fn captureNow(io: std.Io) ?Instant {
            return if (profiler) .now(io, .awake) else null;
        }

        /// Out-of-order signals retain the earliest time. A tie favors
        /// native callbacks, even when the local signal arrived first.
        pub fn record(self: *Self, at: Instant, source: FrameRequestSource) void {
            if (!profiler) return;
            const delta = at.nanoseconds -| self.origin.nanoseconds;
            const ns: u64 = @intCast(std.math.clamp(delta, 0, max_offset));
            _ = self.first_signal.fetchMin((ns << 1) | @backingInt(source), .monotonic);
        }

        /// Drain exactly once before dispatch. Racing producers publish
        /// either into this batch or the next one.
        pub fn take(self: *Self) ?FrameSignal {
            if (!profiler) return null;
            const signal = self.first_signal.swap(empty, .monotonic);
            if (signal == empty) return null;
            return .{
                .at = self.origin.addDuration(.fromNanoseconds(signal >> 1)),
                .source = @fromBackingInt(@truncate(signal)),
            };
        }
    };
}

test "coalesced signals retain the earliest source and timestamp until drained" {
    const S = PlatformFrameSignal(true);
    const clock = struct {
        fn now() Instant {
            return .fromNanoseconds(100);
        }
    };
    const first = S.capture(clock.now).?;
    for ([_]FrameRequestSource{ .native_callback, .local_schedule }) |source| {
        const later: FrameRequestSource = if (source == .native_callback) .local_schedule else .native_callback;
        var signal = S.initAt(.zero);
        try testing.expect(signal.take() == null);
        signal.record(first.addDuration(.fromMilliseconds(16)), later);
        signal.record(first, source);
        signal.record(first.addDuration(.fromMilliseconds(32)), later);
        try testing.expectEqual(FrameSignal{ .at = first, .source = source }, signal.take().?);
        try testing.expect(signal.take() == null);
        const next = first.addDuration(.fromMilliseconds(48));
        signal.record(next, later);
        try testing.expectEqual(FrameSignal{ .at = next, .source = later }, signal.take().?);
    }
    var real = S.init(testing.io);
    real.record(S.captureNow(testing.io).?, .native_callback);
    try testing.expect(real.take().?.at.nanoseconds >= real.origin.nanoseconds);
}

test "disabled profiler is storage free and never evaluates the callback" {
    const S = PlatformFrameSignal(false);
    try testing.expectEqual(0, @sizeOf(S));
    try testing.expect(S.capture(struct {
        fn fail() Instant {
            unreachable;
        }
    }.fail) == null);
    var signal = S.init(testing.io);
    signal.record(.zero, .local_schedule);
    try testing.expect(signal.take() == null);
    try testing.expect(S.captureNow(testing.io) == null);
}

test "equal timestamps, earlier than origin and sentinel saturation" {
    const origin = Instant.fromNanoseconds(42);
    var signal = PlatformFrameSignal(true).initAt(origin);
    signal.record(.zero, .local_schedule);
    signal.record(origin, .native_callback);
    try testing.expectEqual(FrameSignal{ .at = origin, .source = .native_callback }, signal.take().?);
    signal.record(.fromNanoseconds(std.math.maxInt(i96)), .local_schedule);
    const result = signal.take().?;
    try testing.expectEqual(origin.nanoseconds + (std.math.maxInt(u64) >> 1) - 1, result.at.nanoseconds);
    try testing.expectEqual(FrameRequestSource.local_schedule, result.source);
    try testing.expect(signal.take() == null);
}

test "concurrent platform producers never tear source and timestamp" {
    const S = PlatformFrameSignal(true);
    const Producer = struct {
        fn run(signal: *S, offset: u32, source: FrameRequestSource) void {
            var i: u32 = 10_000;
            while (i > 0) {
                i -= 1;
                signal.record(.fromNanoseconds(i * 4 + offset), source);
            }
        }
    };
    var signal = S.initAt(.zero);
    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &signal, 1, .local_schedule });
    Producer.run(&signal, 2, .native_callback);
    producer.join();
    try testing.expectEqual(FrameSignal{ .at = .fromNanoseconds(1), .source = .local_schedule }, signal.take().?);
}

test "randomized out-of-order batches agree with independent earliest-time selection" {
    var rng = std.Random.DefaultPrng.init(0xd15_91a7);
    const random = rng.random();
    const origin: i96 = 500;
    var signals = PlatformFrameSignal(true).initAt(.fromNanoseconds(origin));
    for (0..500) |_| {
        var earliest: ?FrameSignal = null;
        for (0..random.uintLessThan(usize, 32)) |_| {
            const instant: Instant = .fromNanoseconds(random.uintLessThan(u32, 2000));
            const source = random.enumValue(FrameRequestSource);
            signals.record(instant, source);
            const at = @max(instant.nanoseconds, origin);
            if (earliest == null or at < earliest.?.at.nanoseconds or
                (at == earliest.?.at.nanoseconds and source == .native_callback))
            {
                earliest = .{ .at = .fromNanoseconds(at), .source = source };
            }
        }
        try testing.expectEqual(earliest, signals.take());
        try testing.expect(signals.take() == null);
    }
}
