//! Duration conversions shared by the Zig rewrite of
//! crates/gpui/src/elements/animation.rs and spring.rs (Apache-2.0).
const std = @import("std");
const Duration = std.Io.Duration;
const Instant = std.Io.Timestamp;

pub fn since(now: Instant, earlier: Instant) Duration {
    return .fromNanoseconds(@max(0, now.nanoseconds -| earlier.nanoseconds));
}

/// Keep the same rounding as Rust's Duration::as_secs_f32.
pub fn seconds(duration: Duration) f32 {
    const ns = duration.nanoseconds;
    const whole: f32 = @floatFromInt(@divTrunc(ns, std.time.ns_per_s));
    const fraction: f32 = @floatFromInt(@rem(ns, std.time.ns_per_s));
    return whole + fraction / 1e9;
}

/// Round the binary32 seconds to the nearest nanosecond, ties to even.
pub fn fromSeconds(s: f32) Duration {
    if (s <= 0) return .zero;
    const ns = @as(f64, s) * 1e9;
    if (!std.math.isFinite(ns) or ns >= @as(f64, @floatFromInt(Duration.max.nanoseconds))) return .max;
    const n: i96 = @intFromFloat(ns);
    const fraction = ns - @floor(ns);
    return .fromNanoseconds(n + @as(i96, @intFromBool(fraction > 0.5 or (fraction == 0.5 and n & 1 == 1))));
}
