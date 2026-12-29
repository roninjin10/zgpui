//! Easing curves in normalized time. Inputs are deliberately left unclamped
//! to permit extrapolation. Stateful curves expose the same `sample` method.
const std = @import("std");

pub const EasingFn = *const fn (f32) f32;

/// Advance at a constant speed.
pub fn linear(delta: f32) f32 {
    return delta;
}

/// Accelerate from rest.
pub fn quadratic(delta: f32) f32 {
    return delta * delta;
}

/// Accelerate quadratically to the midpoint, then decelerate symmetrically.
pub fn easeInOut(delta: f32) f32 {
    if (delta < 0.5) return 2 * delta * delta;
    const x = -2 * delta + 2;
    return 1 - x * x / 2;
}

/// A fifth-degree polynomial that decelerates to a stop.
pub fn easeOutQuint(delta: f32) f32 {
    const x = 1 - delta;
    const square = x * x;
    return 1 - square * square * x;
}

fn beat(delta: f32, center: f32, width: f32, height: f32) f32 {
    const x = (delta - center) / width;
    return height * @exp(-x * x);
}

/// A strong pulse and a weaker one followed by a rest. The Gaussian tails
/// approach zero continuously, including at the ends of the interval.
pub fn heartbeat(delta: f32) f32 {
    return beat(delta, 0.2, 0.06, 1) + beat(delta, 0.4, 0.05, 0.58);
}

/// Evaluate either a plain easing function or a curve with a `sample` method.
pub fn sample(curve: anytype, delta: f32) f32 {
    return switch (@typeInfo(@TypeOf(curve))) {
        .@"fn" => curve(delta),
        .pointer => |ptr| if (@typeInfo(ptr.child) == .@"fn") curve(delta) else curve.sample(delta),
        else => curve.sample(delta),
    };
}

const evaluate = sample;

pub fn Bounce(comptime Curve: type) type {
    return struct {
        curve: if (@typeInfo(Curve) == .@"fn") EasingFn else Curve,

        pub fn sample(self: @This(), delta: f32) f32 {
            const t = if (delta < 0.5) delta * 2 else (1 - delta) * 2;
            return evaluate(self.curve, t);
        }
    };
}

/// Apply an easing function forward and then in reverse.
pub fn bounce(curve: anytype) Bounce(@TypeOf(curve)) {
    return .{ .curve = curve };
}

pub const Pulsating = struct {
    min: f32,
    range: f32,

    pub fn sample(self: Pulsating, delta: f32) f32 {
        const t = @sin(delta * 2 * std.math.pi);
        const breath = (t * t * t + t) / 2;
        return self.min + (breath + 1) / 2 * self.range;
    }
};

/// Blend sine and cubic curves to pulsate between two alpha values.
pub fn pulsatingBetween(min: f32, max: f32) Pulsating {
    return .{ .min = min, .range = max - min };
}

const testing = std.testing;

test "polynomial curves and extrapolation" {
    for ([_]EasingFn{ linear, quadratic, easeInOut, easeOutQuint }) |curve| {
        try testing.expectEqual(0, sample(curve, 0));
        try testing.expectEqual(1, sample(curve, 1));
    }
    try testing.expectEqual(-0.5, linear(-0.5));
    try testing.expectEqual(2.25, quadratic(1.5));
    try testing.expectEqual(0.125, easeInOut(0.25));
    try testing.expectEqual(0.5, easeInOut(0.5));
    try testing.expectEqual(0.875, easeInOut(0.75));
    try testing.expectEqual(0.96875, easeOutQuint(0.5));
    try testing.expectEqual(1.03125, easeOutQuint(1.5));
}

test "heartbeat uses two distinct Gaussian peaks" {
    try testing.expectApproxEqAbs(0.00001494534, heartbeat(0), 1e-9);
    try testing.expectApproxEqAbs(1, heartbeat(0.2), 1e-6);
    try testing.expectApproxEqAbs(0.58001495, heartbeat(0.4), 1e-6);
    try testing.expect(heartbeat(0.3) < 0.1);
    try testing.expect(heartbeat(1) < 1e-12);
}

test "bounce reverses the input before applying the curve" {
    const b = bounce(quadratic);
    try testing.expectEqual(0, b.sample(0));
    try testing.expectEqual(0.25, b.sample(0.25));
    try testing.expectEqual(1, b.sample(0.5));
    try testing.expectEqual(0.25, b.sample(0.75));
    try testing.expectEqual(0, b.sample(1));
    try testing.expectEqual(0.5, sample(linear, 0.5));
    try testing.expectEqual(0.5, bounce(&linear).sample(0.75));
}

test "pulsating alpha is periodic, reversible and composable" {
    const pulse = pulsatingBetween(0.04, 0.24);
    for ([_]f32{ 0.14, 0.24, 0.14, 0.04, 0.14 }, 0..) |expected, i| {
        const t = @as(f32, @floatFromInt(i)) / 4;
        try testing.expectApproxEqAbs(expected, pulse.sample(t), 1e-6);
        try testing.expectApproxEqAbs(expected, sample(&pulse, t + 1), 1e-6);
        try testing.expectApproxEqAbs(expected, bounce(pulse).sample(1 - t / 2), 1e-6);
    }
    try testing.expectEqual(0.5, pulsatingBetween(0.5, 0.5).sample(0.75));
    try testing.expectEqual(0, pulsatingBetween(1, 0).sample(0.25));
}
