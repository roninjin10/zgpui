//! Analytic damped springs and typed animation coordinates.
//!
//!     const config = SpringConfig.init(100, 10, 1);
//!     const anim = SpringAnimation(void).init(config).to(true).from(false);
//!     var state = SpringElementState.init(anim);
//!     const done = state.update(anim, 1.0 / 60.0, false);
//!     const phase = anim.resolve(state.spring.position);
//!     const opacity = phase.interpolateClamped(0.1, 1.0);
//!
//! Time steps are in seconds. Velocity is in animated units per second.
const std = @import("std");
const math = std.math;
const testing = std.testing;
const color = @import("color.zig");
const units = @import("geometry/units.zig");
const Duration = std.Io.Duration;

const critical_damping_tolerance = 1e-4;
pub const default_spring_epsilon: f32 = 0.001;

pub const SpringState = struct {
    position: f32 = 0,
    velocity: f32 = 0,
};

pub const Propagator = [2][2]f32;

/// Physical coefficients of a damped harmonic oscillator. Stiffness and mass
/// must be finite and positive. Damping must be finite and non-negative.
pub const SpringConfig = struct {
    stiffness: f32,
    damping: f32,
    mass: f32,

    pub fn init(stiffness: f32, damping: f32, mass: f32) SpringConfig {
        return .{ .stiffness = stiffness, .damping = damping, .mass = mass };
    }

    /// Natural angular frequency and dimensionless damping ratio, respectively.
    pub fn canonical(self: SpringConfig) struct { f32, f32 } {
        return .{
            @sqrt(self.stiffness / self.mass),
            self.damping / (2 * @sqrt(self.stiffness * self.mass)),
        };
    }

    /// Advance toward a fixed target while preserving velocity across retargets.
    pub fn step(self: SpringConfig, state: SpringState, target: f32, delta_time: f32) SpringState {
        const m = self.propagator(delta_time);
        const x = state.position - target;
        return .{
            .position = target + m[0][0] * x + m[0][1] * state.velocity,
            .velocity = m[1][0] * x + m[1][1] * state.velocity,
        };
    }

    /// Track a linearly moving target using its position at the start of the
    /// step. Subtract steady-state lag to solve in the moving frame.
    pub fn stepRamp(self: SpringConfig, state: SpringState, target: f32, target_velocity: f32, delta_time: f32) SpringState {
        const frequency, const ratio = self.canonical();
        const lag = -2 * ratio * target_velocity / frequency;
        const x = state.position - target - lag;
        const v = state.velocity - target_velocity;
        const m = self.propagator(delta_time);
        const end = target + target_velocity * delta_time;
        return .{
            .position = end + lag + m[0][0] * x + m[0][1] * v,
            .velocity = target_velocity + m[1][0] * x + m[1][1] * v,
        };
    }

    /// Exact transition matrix for [displacement, velocity]. It may be reused
    /// across springs sharing both the physical configuration and frame delta.
    pub fn propagator(self: SpringConfig, delta_time: f32) Propagator {
        const frequency, const ratio = self.canonical();
        if (ratio < 1 - critical_damping_tolerance) {
            const decay = ratio * frequency;
            const damped = frequency * @sqrt(1 - ratio * ratio);
            const e = decayFactor(-decay * delta_time);
            const angle = damped * delta_time;
            const cosine = @cos(angle);
            const sine_over_frequency = @sin(angle) / damped;
            return .{
                .{ e * (cosine + decay * sine_over_frequency), e * sine_over_frequency },
                .{ -e * frequency * frequency * sine_over_frequency, e * (cosine - decay * sine_over_frequency) },
            };
        }
        if (ratio > 1 + critical_damping_tolerance) {
            const slow, const fast = realRoots(frequency, ratio);
            const gap = slow - fast;
            const s = decayFactor(slow * delta_time);
            const f = decayFactor(fast * delta_time);
            return .{
                .{ (-fast * s + slow * f) / gap, (s - f) / gap },
                .{ slow * fast * (f - s) / gap, (slow * s - fast * f) / gap },
            };
        }
        // The repeated root has a polynomial times an exponential as its limit.
        const e = decayFactor(-frequency * delta_time);
        return .{
            .{ e * (1 + frequency * delta_time), e * delta_time },
            .{ -e * frequency * frequency * delta_time, e * (1 - frequency * delta_time) },
        };
    }

    /// Test both instantaneous error and motion, scaling the velocity
    /// tolerance by the frequency to keep dimensions consistent.
    pub fn isSettled(self: SpringConfig, state: SpringState, target: f32, epsilon: f32) bool {
        const frequency, _ = self.canonical();
        return math.isFinite(epsilon) and epsilon >= 0 and
            @abs(state.position - target) <= epsilon and @abs(state.velocity) <= epsilon * frequency;
    }

    /// Conservative bound on when the spring will remain settled. Returns
    /// Duration.max if an undamped or invalid spring has no finite bound.
    pub fn settleTime(self: SpringConfig, state: SpringState, target: f32, epsilon: f32) Duration {
        const x = state.position - target;
        const v = state.velocity;
        if (x == 0 and v == 0) return .zero;
        const frequency, const ratio = self.canonical();
        if (!math.isFinite(frequency) or frequency <= 0 or !math.isFinite(ratio) or ratio <= 0 or
            !math.isFinite(epsilon) or epsilon <= 0) return .max;

        if (ratio < 1 - critical_damping_tolerance) {
            const decay = ratio * frequency;
            const damped = frequency * @sqrt(1 - ratio * ratio);
            const sine = (v + decay * x) / damped;
            const velocity_cos = damped * sine - decay * x;
            const velocity_sin = -damped * x - decay * sine;
            return findSettleTime(epsilon, 0, frequency, Oscillating{
                .decay = decay,
                .position = math.hypot(x, sine),
                .velocity = math.hypot(velocity_cos, velocity_sin),
            });
        }
        if (ratio > 1 + critical_damping_tolerance) {
            const slow, const fast = realRoots(frequency, ratio);
            return findSettleTime(epsilon, 0, frequency, Overdamped{
                .slow = slow,
                .fast = fast,
                .slow_weight = @abs((v - fast * x) / (slow - fast)),
                .fast_weight = @abs((slow * x - v) / (slow - fast)),
            });
        }
        const coefficient = v + frequency * x;
        const envelope = Critical{
            .frequency = frequency,
            .position = @abs(x),
            .position_rate = @abs(coefficient),
            .velocity = @abs(coefficient - frequency * x),
            .velocity_rate = frequency * @abs(coefficient),
        };
        const start = @max(
            decayStart(envelope.position, envelope.position_rate, frequency),
            decayStart(envelope.velocity, envelope.velocity_rate, frequency),
        );
        return findSettleTime(epsilon, start, frequency, envelope);
    }
};

// Subtracting nearly equal exponentials near critical damping amplifies
// small rounding errors in velocity. Evaluate the exponential in f64 and
// round once to the same f32 precision as the rest of the transition.
fn decayFactor(exponent: f32) f32 {
    return @floatCast(@exp(@as(f64, exponent)));
}

// Use the reciprocal expression for the slow root to avoid catastrophic
// cancellation when the damping ratio is large.
fn realRoots(frequency: f32, ratio: f32) struct { f32, f32 } {
    const sum = ratio + @sqrt(ratio * ratio - 1);
    return .{ -frequency / sum, -frequency * sum };
}

const Oscillating = struct {
    decay: f32,
    position: f32,
    velocity: f32,

    fn bounds(self: Oscillating, time: f32) SpringState {
        const e = decayFactor(-self.decay * time);
        return .{ .position = self.position * e, .velocity = self.velocity * e };
    }
};

const Overdamped = struct {
    slow: f32,
    fast: f32,
    slow_weight: f32,
    fast_weight: f32,

    fn bounds(self: Overdamped, time: f32) SpringState {
        const s = self.slow_weight * decayFactor(self.slow * time);
        const f = self.fast_weight * decayFactor(self.fast * time);
        return .{ .position = s + f, .velocity = @abs(self.slow) * s + @abs(self.fast) * f };
    }
};

const Critical = struct {
    frequency: f32,
    position: f32,
    position_rate: f32,
    velocity: f32,
    velocity_rate: f32,

    fn bounds(self: Critical, time: f32) SpringState {
        const e = decayFactor(-self.frequency * time);
        return .{
            .position = (self.position + self.position_rate * time) * e,
            .velocity = (self.velocity + self.velocity_rate * time) * e,
        };
    }
};

fn decayStart(constant: f32, linear: f32, decay: f32) f32 {
    return if (linear == 0) 0 else @max(1 / decay - constant / linear, 0);
}

fn within(bound: SpringState, position_threshold: f32, velocity_threshold: f32) bool {
    return bound.position <= position_threshold and bound.velocity <= velocity_threshold;
}

// Bracket the threshold crossing, then bisect only on the decaying part of
// the envelope. An instantaneous tolerance test can miss later overshoot.
fn findSettleTime(epsilon: f32, start: f32, frequency: f32, envelope: anytype) Duration {
    const velocity_threshold = epsilon * frequency;
    if (within(envelope.bounds(start), epsilon, velocity_threshold)) return durationFromSeconds(start);
    var lower = start;
    var upper = @max(start, 1 / frequency);
    while (!within(envelope.bounds(upper), epsilon, velocity_threshold)) {
        lower = upper;
        upper *= 2;
        if (!math.isFinite(upper)) return .max;
    }
    for (0..32) |_| {
        const midpoint = (lower + upper) / 2;
        if (within(envelope.bounds(midpoint), epsilon, velocity_threshold)) {
            upper = midpoint;
        } else {
            lower = midpoint;
        }
    }
    return durationFromSeconds(upper);
}

fn durationFromSeconds(seconds: f32) Duration {
    if (!math.isFinite(seconds) or seconds >= 0x1p64) return .max;
    if (seconds <= 0) return .zero;
    // Preserve nanosecond precision with round-to-even at half-nanosecond ties.
    const ns = @as(f64, seconds) * std.time.ns_per_s;
    const integer: i96 = @intFromFloat(ns);
    const fraction = ns - @floor(ns);
    const round_up = fraction > 0.5 or (fraction == 0.5 and integer & 1 != 0);
    return .fromNanoseconds(integer + @as(i96, @intFromBool(round_up)));
}

fn secondsFromDuration(duration: Duration) f32 {
    if (duration.nanoseconds == Duration.max.nanoseconds) return 0x1p64;
    const whole: f32 = @floatFromInt(@divTrunc(duration.nanoseconds, std.time.ns_per_s));
    const part: f32 = @floatFromInt(@rem(duration.nanoseconds, std.time.ns_per_s));
    return whole + part / std.time.ns_per_s;
}

/// The coordinates of two interpolation endpoints. Reversed and equal
/// endpoints are valid.
pub const PhaseRange = [2]f32;

fn phaseType(comptime T: type) type {
    return if (T == comptime_float or T == comptime_int) f32 else T;
}

fn clampBetween(x: f32, lo: f32, hi: f32) f32 {
    return if (x < lo) lo else if (x > hi) hi else x;
}

/// An unbounded coordinate. Boolean targets project to this type so a
/// transition can overshoot or animate several properties at different times.
pub const AnimationPhase = struct {
    value: f32 = 0,

    pub fn init(value: f32) AnimationPhase {
        return .{ .value = value };
    }

    pub fn from(value: anytype) AnimationPhase {
        if (@TypeOf(value) == bool) return .init(if (value) 1 else 0);
        return .init(value);
    }

    pub fn target(self: AnimationPhase) f32 {
        return self.value;
    }

    pub fn resolve(_: AnimationPhase, value: f32) AnimationPhase {
        return .init(value);
    }

    pub fn clamp(self: AnimationPhase, range: PhaseRange) AnimationPhase {
        return .init(clampBetween(self.value, @min(range[0], range[1]), @max(range[0], range[1])));
    }

    fn relative(self: AnimationPhase, range: PhaseRange) AnimationPhase {
        const start, const end = range;
        if (start == end) return .init(if (self.value < start) 0 else 1);
        return .init((self.value - start) / (end - start));
    }

    /// Interpolate with possible overshoot. Numeric literals infer f32.
    pub fn interpolate(self: AnimationPhase, from_value: anytype, to: phaseType(@TypeOf(from_value))) phaseType(@TypeOf(from_value)) {
        return Interpolate(@TypeOf(to)).interpolate(from_value, to, self.value);
    }

    pub fn interpolateClamped(self: AnimationPhase, from_value: anytype, to: phaseType(@TypeOf(from_value))) phaseType(@TypeOf(from_value)) {
        return self.clamp(.{ 0, 1 }).interpolate(from_value, to);
    }

    /// Equal range endpoints switch from the first value to the second at
    /// that coordinate. A reversed range runs the interpolation backwards.
    pub fn interpolateBetween(self: AnimationPhase, range: PhaseRange, from_value: anytype, to: phaseType(@TypeOf(from_value))) phaseType(@TypeOf(from_value)) {
        return self.relative(range).interpolate(from_value, to);
    }

    pub fn interpolateBetweenClamped(self: AnimationPhase, range: PhaseRange, from_value: anytype, to: phaseType(@TypeOf(from_value))) phaseType(@TypeOf(from_value)) {
        return self.relative(range).interpolateClamped(from_value, to);
    }
};

fn lerp(a: f32, b: f32, phase: f32) f32 {
    return a + (b - a) * phase;
}

/// Linear interpolation and extrapolation. Custom types supply a static
/// interpolate(from: T, to: T, phase: f32) T method.
pub fn Interpolate(comptime T: type) type {
    return struct {
        pub fn interpolate(from: T, to: T, phase: f32) T {
            if (T == f32) return lerp(from, to, phase);
            if (T == units.Pixels or T == units.Rems) return T.init(lerp(from.asF32(), to.asF32(), phase));
            if (T == color.Rgba) return .{
                .r = lerp(from.r, to.r, phase),
                .g = lerp(from.g, to.g, phase),
                .b = lerp(from.b, to.b, phase),
                .a = lerp(from.a, to.a, phase),
            };
            if (T == color.Hsla) {
                const hue_delta = @mod(to.h - from.h + 0.5, 1) - 0.5;
                return .{
                    .h = @mod(from.h + hue_delta * phase, 1),
                    .s = lerp(from.s, to.s, phase),
                    .l = lerp(from.l, to.l, phase),
                    .a = lerp(from.a, to.a, phase),
                };
            }
            return T.interpolate(from, to, phase);
        }
    };
}

/// Spring coordinate adapter. To animate a custom path, define
/// target(self) f32 and resolve(self, coordinate: f32) Output on the type.
/// The optional Output declaration otherwise defaults to the result type.
pub fn SpringTarget(comptime T: type) type {
    return struct {
        pub const Output = if (T == bool)
            AnimationPhase
        else if (T == f32 or T == units.Pixels or T == units.Rems or T == AnimationPhase)
            T
        else if (@hasDecl(T, "Output"))
            T.Output
        else
            @TypeOf(@as(T, undefined).resolve(@as(f32, undefined)));

        pub fn target(value: T) f32 {
            if (T == f32) return value;
            if (T == bool) return if (value) 1 else 0;
            if (T == units.Pixels or T == units.Rems) return value.asF32();
            return value.target();
        }

        pub fn resolve(value: T, coordinate: f32) Output {
            if (T == f32) return coordinate;
            if (T == bool) return .init(coordinate);
            if (T == units.Pixels or T == units.Rems) return .init(coordinate);
            return value.resolve(coordinate);
        }
    };
}

pub const SpringPlayback = enum {
    /// Keep velocity across target changes.
    running,
    /// Hold both position and velocity.
    paused,
    /// Hold position and clear velocity.
    stopped,
    /// Snap to the latest target and clear velocity.
    completed,
    /// Return to the original starting value and clear velocity.
    cancelled,
};

/// Build a typed spring using SpringAnimation(void).init(config).to(value).
pub fn SpringAnimation(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Output = if (T == void) void else SpringTarget(T).Output;

        config: SpringConfig,
        target: T,
        epsilon: f32 = default_spring_epsilon,
        initial: ?f32 = null,
        mode: SpringPlayback = .running,

        pub fn init(config: SpringConfig) Self {
            if (T != void) @compileError("use SpringAnimation(void).init(config).to(target)");
            return .{ .config = config, .target = {} };
        }

        pub fn to(self: Self, goal: anytype) SpringAnimation(phaseType(@TypeOf(goal))) {
            if (T != void) @compileError("the spring already has a target");
            return .{
                .config = self.config,
                .target = goal,
                .epsilon = self.epsilon,
                .initial = self.initial,
                .mode = self.mode,
            };
        }

        pub fn withEpsilon(self: Self, epsilon: f32) Self {
            var result = self;
            result.epsilon = epsilon;
            return result;
        }

        pub fn playback(self: Self, mode: SpringPlayback) Self {
            var result = self;
            result.mode = mode;
            return result;
        }

        pub fn from(self: Self, initial: T) Self {
            var result = self;
            result.initial = SpringTarget(T).target(initial);
            return result;
        }

        /// Releases an owned custom target after the final sample.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            @import("element/common.zig").drop(allocator, &self.target);
        }

        pub fn scalarTarget(self: Self) f32 {
            return SpringTarget(T).target(self.target);
        }

        pub fn resolve(self: Self, coordinate: f32) Output {
            return SpringTarget(T).resolve(self.target, coordinate);
        }
    };
}

/// Persistent per-element spring state. Keep it across frames and retargets.
/// The window supplies elapsed seconds since the last update.
pub const SpringElementState = struct {
    spring: SpringState,
    target: f32,
    config: SpringConfig,
    initial: f32,
    mode: SpringPlayback,

    pub fn init(animation: anytype) SpringElementState {
        const target = animation.scalarTarget();
        const initial = animation.initial orelse target;
        return .{
            .spring = .{ .position = initial },
            .target = target,
            .config = animation.config,
            .initial = initial,
            .mode = animation.mode,
        };
    }

    /// Advance using the previous target before accepting a new one. Returns
    /// true if no more frames are needed until the animation changes.
    pub fn update(self: *SpringElementState, animation: anytype, elapsed_seconds: f32, reduce_motion: bool) bool {
        if (self.mode == .running) {
            self.spring = self.config.step(self.spring, self.target, elapsed_seconds);
        }
        self.config = animation.config;
        self.target = animation.scalarTarget();
        self.mode = animation.mode;
        switch (self.mode) {
            .running => {
                if (!reduce_motion and !self.config.isSettled(self.spring, self.target, animation.epsilon)) return false;
                self.spring = .{ .position = self.target };
            },
            .paused => {},
            .stopped => self.spring.velocity = 0,
            .completed => self.spring = .{ .position = self.target },
            .cancelled => self.spring = .{ .position = self.initial },
        }
        return true;
    }
};

pub const SampledEasing = struct {
    duration: Duration,
    config: SpringConfig,

    /// Progress is normalized, with exact endpoints and possible overshoot.
    pub fn sample(self: SampledEasing, progress: f32) f32 {
        if (progress <= 0) return 0;
        if (progress >= 1) return 1;
        return self.config.step(.{}, 1, progress * secondsFromDuration(self.duration)).position;
    }
};

/// Adapt a unit step from rest to duration-based easing. Use a stateful
/// spring when retargeting needs to preserve velocity.
pub fn sampledEasing(config: SpringConfig, epsilon: f32) SampledEasing {
    return .{ .config = config, .duration = config.settleTime(.{}, 1, epsilon) };
}

test "typed spring targets and projection onto a custom path" {
    try testing.expectEqual(12, SpringTarget(f32).target(12));
    try testing.expectEqual(14, SpringTarget(f32).resolve(12, 14));
    inline for (.{ units.Pixels, units.Rems }) |Unit| {
        try testing.expectEqual(12, SpringTarget(Unit).target(Unit.init(12)));
        try testing.expectEqual(Unit.init(14), SpringTarget(Unit).resolve(Unit.init(12), 14));
        try testing.expectEqual(Unit.init(13), AnimationPhase.init(0.5).interpolate(Unit.init(12), Unit.init(14)));
    }
    try testing.expectEqual(0, SpringTarget(bool).target(false));
    try testing.expectEqual(1, SpringTarget(bool).target(true));
    try testing.expectEqual(AnimationPhase.init(1.25), SpringTarget(bool).resolve(true, 1.25));
    try testing.expectEqual(AnimationPhase.init(1), AnimationPhase.from(true));
    try testing.expectEqual(0.5, SpringTarget(AnimationPhase).target(.from(0.5)));
    try testing.expectEqual(AnimationPhase.init(0.25), SpringTarget(AnimationPhase).resolve(.{}, 0.25));

    const Path = struct {
        pub const Output = [2]f32;
        end: f32,

        pub fn target(self: @This()) f32 {
            return self.end;
        }

        pub fn resolve(_: @This(), x: f32) Output {
            return .{ x, x * x };
        }
    };
    const path = SpringAnimation(void).init(.init(100, 10, 1)).to(Path{ .end = 2 }).from(.{ .end = -1 });
    try testing.expectEqual(-1, path.initial.?);
    try testing.expectEqual(2, path.scalarTarget());
    try testing.expectEqual([2]f32{ 1.5, 2.25 }, path.resolve(1.5));
}

test "phases interpolate and extrapolate over arbitrary ranges" {
    const phase = AnimationPhase.init(1.5);
    try testing.expectEqual(15, phase.interpolateBetween(.{ 1, 2 }, 10.0, 20.0));
    try testing.expectEqual(10, phase.interpolateBetweenClamped(.{ 2, 3 }, 10.0, 20.0));
    try testing.expectEqual(25, AnimationPhase.init(3.5).interpolateBetween(.{ 2, 3 }, 10, 20));
    try testing.expectEqual(15, phase.interpolateBetween(.{ 2, 1 }, 10, 20));
    try testing.expectEqual(10, phase.interpolateBetween(.{ 2, 2 }, 10, 20));
    try testing.expectEqual(20, phase.interpolateBetweenClamped(.{ 1.5, 1.5 }, 10, 20));
    try testing.expectEqual(1, phase.clamp(.{ 1, 0 }).value);
    try testing.expectEqual(20, phase.interpolateClamped(10, 20));
    const Unbounded = struct {
        x: f32,

        pub fn interpolate(from: @This(), to: @This(), coordinate: f32) @This() {
            return .{ .x = lerp(from.x, to.x, coordinate) };
        }
    };
    try testing.expectEqual(25, phase.interpolate(Unbounded{ .x = 10 }, .{ .x = 20 }).x);
}

test "interpolate RGBA channels directly and HSLA along the shortest hue path" {
    const phase = AnimationPhase.init(0.5);
    const start = color.hsla(0.9, 0.5, 0.5, 1);
    const end = color.hsla(0.1, 1, 0.75, 0.5);
    const result = phase.interpolate(start, end);
    try testing.expect(result.h < 1e-4 or 1 - result.h < 1e-4);
    try testing.expectApproxEqAbs(0.75, result.s, 1e-4);
    try testing.expectApproxEqAbs(0.625, result.l, 1e-4);
    try testing.expectApproxEqAbs(0.75, result.a, 1e-4);
    const reverse = phase.interpolate(end, start);
    try testing.expect(reverse.h < 1e-4 or 1 - reverse.h < 1e-4);
    const halfway = phase.interpolate(color.rgba(0xff0000ff), color.rgba(0x0000ff00));
    try testing.expectEqual(color.Rgba{ .r = 0.5, .b = 0.5, .a = 0.5 }, halfway);
    try testing.expectEqual(1.5, AnimationPhase.init(1.5).interpolate(color.rgba(0), color.rgb(0)).a);
}

test "propagators compose and have the expected determinant" {
    for ([_]f32{ 0.4, 1, 1.5 }) |ratio| {
        const frequency: f32 = 12;
        const config = SpringConfig.init(frequency * frequency, 2 * ratio * frequency, 1);
        const first = config.propagator(0.013);
        const second = config.propagator(0.021);
        const direct = config.propagator(0.034);
        for (0..2) |r| {
            for (0..2) |c| {
                const combined = second[r][0] * first[0][c] + second[r][1] * first[1][c];
                try testing.expectApproxEqAbs(direct[r][c], combined, 2e-4);
            }
        }
        const determinant = direct[0][0] * direct[1][1] - direct[0][1] * direct[1][0];
        try testing.expectApproxEqAbs(@exp(-2 * ratio * frequency * 0.034), determinant, 2e-4);
    }
}

test "fixed target steps obey the semigroup law in all damping regimes" {
    const state = SpringState{ .position = -3, .velocity = 5 };
    for ([_]f32{ 4, 20, 40 }) |damping| {
        const config = SpringConfig.init(100, damping, 1);
        const stepped = config.step(config.step(state, 7, 0.013), 7, 0.021);
        const direct = config.step(state, 7, 0.034);
        try testing.expectApproxEqAbs(direct.position, stepped.position, 2e-4);
        try testing.expectApproxEqAbs(direct.velocity, stepped.velocity, 2e-4);
    }
}

test "near-critical velocity matches the reference at 144 Hz" {
    // A ratio of 1.0002 falls just outside the repeated-root branch.
    const config = SpringConfig.init(378.59576, 53.1972, 1.8679621);
    const state = SpringState{ .position = 57.040077, .velocity = 125.52359 };
    const target = -24.381859;
    const next = config.step(state, target, 1.0 / 144.0);
    const ramp = config.stepRamp(state, target, 18.983315, 1.0 / 144.0);
    try testing.expectApproxEqAbs(-1.3503342, next.velocity, 2e-4);
    try testing.expectApproxEqAbs(-1.2634506, ramp.velocity, 2e-4);
}

test "ramp tracks steady-state lag and composes with a moving target" {
    const config = SpringConfig.init(100, 16, 1);
    const speed = 3;
    const lag = -2.0 * 0.8 * speed / 10.0;
    const state = SpringState{ .position = lag, .velocity = speed };
    const next = config.stepRamp(state, 0, speed, 0.25);
    try testing.expectApproxEqAbs(speed * 0.25 + lag, next.position, 1e-4);
    try testing.expectApproxEqAbs(speed, next.velocity, 1e-4);
    const first = config.stepRamp(.{}, 0, speed, 0.1);
    const second = config.stepRamp(first, 0.1 * speed, speed, 0.15);
    const direct = config.stepRamp(.{}, 0, speed, 0.25);
    try testing.expectApproxEqAbs(direct.position, second.position, 1e-4);
    try testing.expectApproxEqAbs(direct.velocity, second.velocity, 1e-4);
}

test "settling requires low velocity and a finite tolerance" {
    const config = SpringConfig.init(100, 10, 1);
    try testing.expect(!config.isSettled(.{ .position = 1, .velocity = 1 }, 1, 0.01));
    try testing.expect(config.isSettled(.{ .position = 1.005, .velocity = 0.05 }, 1, 0.01));
    try testing.expect(config.isSettled(.{}, 0, 0));
    for ([_]f32{ -1, math.nan(f32), math.inf(f32) }) |invalid| {
        try testing.expect(!config.isSettled(.{}, 0, invalid));
        try testing.expectEqual(Duration.max, config.settleTime(.{}, 1, invalid));
    }
}

test "settling time is conservative in every damping regime" {
    const state = SpringState{ .position = -2, .velocity = 4 };
    for ([_]f32{ 4, 20, 40 }) |damping| {
        const config = SpringConfig.init(100, damping, 1);
        const duration = config.settleTime(state, 3, 0.001);
        try testing.expect(duration.nanoseconds < Duration.max.nanoseconds);
        for ([_]f32{ 0, 0.1, 1 }) |additional| {
            const next = config.step(state, 3, secondsFromDuration(duration) + additional);
            try testing.expect(config.isSettled(next, 3, 0.001));
        }
    }
}

test "instantaneous settlement may be followed by further motion" {
    const config = SpringConfig.init(100, 2, 1);
    const state = SpringState{ .position = 1.125, .velocity = 1.25 };
    try testing.expect(config.isSettled(state, 1, 0.125));
    const duration = config.settleTime(state, 1, 0.125);
    try testing.expect(duration.nanoseconds > 0);
    try testing.expect(config.isSettled(config.step(state, 1, secondsFromDuration(duration)), 1, 0.125));
}

test "an undamped spring has no finite settling time unless already at rest" {
    const config = SpringConfig.init(100, 0, 1);
    try testing.expectEqual(Duration.max, config.settleTime(.{}, 1, 0.001));
    try testing.expectEqual(Duration.zero, config.settleTime(.{}, 0, 0.001));
    try testing.expectEqual(Duration.max, SpringConfig.init(0, 1, 1).settleTime(.{}, 1, 0.001));
    try testing.expectEqual(Duration.max, durationFromSeconds(math.inf(f32)));
    try testing.expectEqual(Duration.zero, durationFromSeconds(-1));
    try testing.expectEqual(Duration.fromMilliseconds(500), durationFromSeconds(0.5));
}

test "sampled easing has exact endpoints and can overshoot" {
    const ease = sampledEasing(.init(100, 6, 1), 0.001);
    try testing.expect(ease.duration.nanoseconds < Duration.max.nanoseconds);
    try testing.expectEqual(0, ease.sample(0));
    try testing.expectEqual(1, ease.sample(1));
    try testing.expectEqual(0, ease.sample(-1));
    try testing.expectEqual(1, ease.sample(2));
    var overshoots = false;
    for (1..100) |step| {
        if (ease.sample(@as(f32, @floatFromInt(step)) / 100) > 1) overshoots = true;
    }
    try testing.expect(overshoots);
}

test "mount, retarget, pause, resume and stop preserve the expected momentum" {
    const config = SpringConfig.init(100, 2, 1);
    const builder = SpringAnimation(void).init(config).withEpsilon(0.01);
    const start = builder.to(units.px(0));
    const goal = builder.to(units.px(100));
    var state = SpringElementState.init(start);
    try testing.expect(state.update(start, 0, false));
    try testing.expectEqual(units.px(0), start.resolve(state.spring.position));
    try testing.expect(!state.update(goal, 0.016, false));
    try testing.expectEqual(SpringState{}, state.spring);
    try testing.expect(!state.update(goal, 0.016, false));
    const first = config.step(.{}, 100, 0.016);
    try testing.expectEqual(first, state.spring);
    try testing.expect(first.velocity > 0);

    // The old target remains in effect for the interval before a retarget.
    const pause = start.playback(.paused);
    try testing.expect(state.update(pause, 0.016, false));
    const paused = config.step(first, 100, 0.016);
    try testing.expectEqual(paused, state.spring);
    try testing.expect(state.update(pause, 5, false));
    try testing.expectEqual(paused, state.spring);
    try testing.expect(!state.update(start, 5, false));
    try testing.expectEqual(paused, state.spring);
    try testing.expect(!state.update(start, 0.005, false));
    try testing.expectEqual(config.step(paused, 0, 0.005), state.spring);
    try testing.expect(state.spring.position > paused.position);

    try testing.expect(state.update(start.playback(.stopped), 0.01, false));
    const stopped = state.spring;
    try testing.expectEqual(0, stopped.velocity);
    try testing.expect(!state.update(start, 1, false));
    try testing.expectEqual(stopped, state.spring);
    try testing.expect(!state.update(start, 0.005, false));
    try testing.expect(state.spring.position < stopped.position);
}

test "cancel restores the mounted value, completion and reduced motion snap to target" {
    const builder = SpringAnimation(void).init(.init(100, 10, 1));
    const animation = builder.to(100.0).from(20);
    try testing.expectEqual(default_spring_epsilon, animation.epsilon);
    var state = SpringElementState.init(animation);
    try testing.expectEqual(20, state.spring.position);
    try testing.expect(!state.update(animation, 0.1, false));
    try testing.expect(state.spring.position > 20);
    try testing.expect(state.update(animation.from(80).playback(.cancelled), 0.1, false));
    try testing.expectEqual(SpringState{ .position = 20 }, state.spring);
    try testing.expect(state.update(animation.playback(.completed), 0.1, false));
    try testing.expectEqual(SpringState{ .position = 100 }, state.spring);
    try testing.expect(state.update(builder.to(5.0), 0, true));
    try testing.expectEqual(SpringState{ .position = 5 }, state.spring);
    const near = builder.to(5.0001);
    try testing.expect(state.update(near, 0, false));
    try testing.expectEqual(near.target, state.spring.position);
}

test "boolean spring builder and easing adapters compose" {
    const config = SpringConfig.init(100, 10, 1);
    const anim = SpringAnimation(void).init(config).playback(.paused).to(true).from(false);
    var state = SpringElementState.init(anim);
    try testing.expect(state.update(anim, 1, false));
    try testing.expectEqual(0, anim.resolve(state.spring.position).value);
    try testing.expect(!state.update(anim.playback(.running), 1, false));
    try testing.expect(!state.update(anim.playback(.running), 1.0 / 60.0, false));
    const phase = anim.resolve(state.spring.position);
    const alpha = phase.interpolateClamped(0.1, 1.0);
    try testing.expect(alpha > 0.1 and alpha < 1);
    const curve = @import("easing.zig").bounce(sampledEasing(config, 0.001));
    try testing.expectEqual(1, curve.sample(0.5));
    try testing.expectEqual(0, curve.sample(1));
}
