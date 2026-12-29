//! Touch recognition and scrolling. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/gestures.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Keep one TouchGestureRecognizer per window. Pass raw input to handleEvent.
//! On contact start, call offerTouchDrag and resolveTouchDrag with the
//! listener's claim. Dispatch the returned batch in order using batch.slice().
//! A tap supplies a mouse down/up pair. Schedule the remaining pendingLongPress
//! delay. Call offerLongPress for that id when the timer fires, then
//! resolveLongPress with the listener's claim if the offer is still current.
//! While hasMomentum is true call tickMomentum on each frame. The At variants
//! take explicit dispatch timestamps on the same clock as hardware samples.
//!
//! The portable recognizer follows one contact. Additional contacts are
//! ignored and pinch events come from the platform. All gesture state, samples
//! and results are stored by value. No allocator or cleanup is required.

const std = @import("std");
const geo = @import("geometry.zig");
const input = @import("interactive.zig");
const Axis = geo.Axis;
const Pixels = geo.Pixels;
const Position = geo.Point(Pixels);
const Vector = geo.Point(f32);
const px = geo.px;
const TouchEvent = input.TouchEvent;
const TouchId = input.TouchId;
const TouchPhase = input.TouchPhase;
pub const Instant = std.Io.Timestamp;
const Duration = std.Io.Duration;

const scroll_event_separation: Duration = .fromMilliseconds(28);
const max_fling_velocity: f32 = 8000;
const momentum_stop_velocity: f32 = 10;
const velocity_window: Duration = .fromMilliseconds(100);
const stopped_gap: Duration = .fromMilliseconds(40);
const max_samples = 20;

/// Match monotonic, saturating elapsed times even for skewed platform clocks.
fn since(now: Instant, earlier: Instant) Duration {
    return .fromNanoseconds(@max(now.nanoseconds -| earlier.nanoseconds, 0));
}

fn seconds(comptime Float: type, duration: Duration) Float {
    const whole: Float = @floatFromInt(@divTrunc(duration.nanoseconds, std.time.ns_per_s));
    const fraction: Float = @floatFromInt(@rem(duration.nanoseconds, std.time.ns_per_s));
    return whole + fraction / std.time.ns_per_s;
}

fn fromSeconds(value: f64) Duration {
    // Invalid platform tuning must not create an endless fling.
    if (!(value > 0 and value * std.time.ns_per_s < @as(f64, @floatFromInt(std.math.maxInt(i96))))) return .zero;
    // Duration::from_secs_f32/f64 rounds a half nanosecond to even. Keep
    // the integer seconds separate so large values retain their precision.
    const whole = @floor(value);
    const fraction = value - whole;
    const lower = @floor(fraction * std.time.ns_per_s);
    const remainder = @mulAdd(f64, fraction, std.time.ns_per_s, -lower);
    var ns: i96 = @intFromFloat(lower);
    if (remainder > 0.5 or (remainder == 0.5 and ns & 1 != 0)) ns += 1;
    return .fromNanoseconds(@as(i96, @intFromFloat(whole)) * std.time.ns_per_s + ns);
}

fn dominantAxis(delta: Position) Axis {
    return if (@abs(delta.x.value) <= @abs(delta.y.value)) .vertical else .horizontal;
}

fn locked(delta: Position, axis: Axis) Position {
    return switch (axis) {
        .vertical => .{ .y = delta.y },
        .horizontal => .{ .x = delta.x },
    };
}

fn oppose(left: Position, right: Position) bool {
    return left.x.value * right.x.value + left.y.value * right.y.value < 0;
}

fn beyondSlop(movement: Pixels, slop: Pixels) Pixels {
    const beyond = @abs(movement.value) - slop.value;
    return if (beyond > 0) px(beyond * movement.signum()) else px(0);
}

/// Axis filtering for wheels and trackpads, including moved-only platforms.
/// A strong change of direction unlocks both axes for the rest of the gesture.
pub const OngoingScroll = struct {
    last_event: ?Instant = null,
    axis: ?Axis = null,

    pub fn filter(self: *OngoingScroll, delta: *Position, touch_phase: TouchPhase, io: std.Io) void {
        self.filterAt(delta, touch_phase, .now(io, .awake));
    }

    pub fn filterAt(self: *OngoingScroll, delta: *Position, touch_phase: TouchPhase, now: Instant) void {
        if (touch_phase == .ended or touch_phase == .cancelled) {
            self.* = .{};
            return;
        }
        if (delta.isZero()) {
            if (touch_phase == .started) self.* = .{};
            return;
        }
        if (touch_phase == .started or self.last_event == null or
            since(now, self.last_event.?).nanoseconds >= scroll_event_separation.nanoseconds)
        {
            self.axis = dominantAxis(delta.*);
        } else if (self.axis) |axis| {
            const along = @abs(delta.along(axis).value);
            const across = @abs(delta.along(axis.invert()).value);
            if (across >= 6 and across > along and across >= along * 1.9) self.axis = null;
        }
        self.last_event = now;
        if (self.axis) |axis| delta.* = locked(delta.*, axis);
    }
};

/// Per-window platform feel, in logical pixels and pixels per second.
pub const GestureTuning = struct {
    /// Radial threshold for leaving the tap candidate state. The first
    /// pan step withholds this distance along the selected axis.
    touch_slop: Pixels = px(8),
    /// Inclusive time and distance limits between successive releases.
    multi_tap_interval: Duration = .fromMilliseconds(400),
    multi_tap_slop: Pixels = px(16),
    /// Measured from dispatch of the contact's started phase.
    long_press_duration: Duration = .fromMilliseconds(500),
    scroll_physics: ScrollPhysics = .ios(),
    /// Inclusive threshold before the 8000 px/s cap is applied.
    min_fling_velocity: f32 = 50,
};

/// Free-flight deceleration only. The container decides how to handle edges.
pub const ScrollPhysics = union(enum) {
    /// Normal UIScrollView velocity decay per millisecond.
    exponential: struct { decay_per_ms: f32 },
    /// Android OverScroller friction and density in the fling's own units.
    friction_spline: struct { friction: f32, pixels_per_inch: f32 },

    pub fn ios() ScrollPhysics {
        return .{ .exponential = .{ .decay_per_ms = 0.998 } };
    }

    pub fn android() ScrollPhysics {
        return .{ .friction_spline = .{ .friction = 0.015, .pixels_per_inch = 160 } };
    }

    /// Duration of free travel for a positive release speed in pixels/s.
    pub fn flingDuration(self: ScrollPhysics, speed: f32) Duration {
        if (!std.math.isFinite(speed)) return .zero;
        switch (self) {
            .exponential => |p| {
                if (speed <= momentum_stop_velocity or !(p.decay_per_ms > 0 and p.decay_per_ms < 1)) return .zero;
                const milliseconds = @log(momentum_stop_velocity / speed) / @log(p.decay_per_ms);
                return fromSeconds(milliseconds / 1000);
            },
            .friction_spline => |p| {
                if (speed <= 0 or !(p.friction > 0 and p.pixels_per_inch > 0)) return .zero;
                const deceleration = Spline.deceleration(speed, p.friction, p.pixels_per_inch);
                return fromSeconds(@exp(deceleration / (Spline.rate - 1)));
            },
        }
    }

    /// Closed form displacement along the fling direction, capped at rest.
    pub fn flingDistance(self: ScrollPhysics, speed: f32, elapsed: Duration) f32 {
        const duration = self.flingDuration(speed);
        if (duration.nanoseconds == 0) return 0;
        const t = Duration.fromNanoseconds(std.math.clamp(elapsed.nanoseconds, 0, duration.nanoseconds));
        switch (self) {
            .exponential => |p| {
                const milliseconds = seconds(f32, t) * 1000;
                return (speed / 1000) * (std.math.pow(f32, p.decay_per_ms, milliseconds) - 1) / @log(p.decay_per_ms);
            },
            .friction_spline => |p| {
                const deceleration = Spline.deceleration(speed, p.friction, p.pixels_per_inch);
                const total = @as(f64, p.friction) * Spline.physicalCoefficient(p.pixels_per_inch) *
                    @exp(Spline.rate / (Spline.rate - 1) * deceleration);
                const progress = seconds(f64, t) / seconds(f64, duration);
                return @as(f32, @floatCast(total)) * Spline.distanceCoefficient(@floatCast(progress));
            },
        }
    }
};

/// Fling portion of AOSP OverScroller.SplineOverScroller (Apache-2.0).
/// Build SPLINE_POSITION once at compile time using AOSP's f32 bisection.
const Spline = struct {
    const count = 100;
    const inflexion: f32 = 0.35;
    const start_tension: f32 = 0.5;
    const end_tension: f32 = 1;
    const p1: f32 = start_tension * inflexion;
    const p2: f32 = 1 - end_tension * (1 - inflexion);
    const rate: f64 = @log(@as(f64, 0.78)) / @log(@as(f64, 0.9));

    const positions = blk: {
        @setEvalBranchQuota(20000);
        var table: [count + 1]f32 = undefined;
        var low: f32 = 0;
        for (table[0..count], 0..) |*sample, i| {
            const alpha = @as(f32, @floatFromInt(i)) / count;
            var high: f32 = 1;
            while (true) {
                const x = low + (high - low) / 2;
                const coefficient = 3 * x * (1 - x);
                const time = coefficient * ((1 - x) * p1 + x * p2) + x * x * x;
                if (@abs(time - alpha) < 1e-5) {
                    sample.* = coefficient * ((1 - x) * start_tension + x) + x * x * x;
                    break;
                }
                if (time > alpha) high = x else low = x;
            }
        }
        table[count] = 1;
        break :blk table;
    };

    fn physicalCoefficient(pixels_per_inch: f32) f64 {
        return @as(f64, 9.80665) * 39.37 * @as(f64, pixels_per_inch) * 0.84;
    }

    fn deceleration(speed: f32, friction: f32, pixels_per_inch: f32) f64 {
        return @log(@as(f64, inflexion) * @as(f64, speed) /
            (@as(f64, friction) * physicalCoefficient(pixels_per_inch)));
    }

    fn distanceCoefficient(time: f32) f32 {
        if (time >= 1) return 1;
        const i = @min(@as(usize, @intFromFloat(count * time)), count - 1);
        const lower = @as(f32, @floatFromInt(i)) / count;
        const upper = @as(f32, @floatFromInt(i + 1)) / count;
        const slope = (positions[i + 1] - positions[i]) / (upper - lower);
        return positions[i] + (time - lower) * slope;
    }
};

pub const GestureKinds = struct {
    tap: bool = false,
    long_press: bool = false,
    pan: bool = false,
    pinch: bool = false,

    pub const none: GestureKinds = .{};
    pub const all: GestureKinds = .{ .tap = true, .long_press = true, .pan = true, .pinch = true };
};

/// A borrowed platform adapter. init accepts a pointer to a provider with
/// optional tuning() and nativeRecognizers() methods. Providers must outlive
/// the adapter. An empty adapter supplies the desktop defaults.
pub const PlatformGestures = struct {
    context: ?*const anyopaque = null,
    tuning_fn: ?*const fn (*const anyopaque) GestureTuning = null,
    native_fn: ?*const fn (*const anyopaque) GestureKinds = null,

    pub fn init(provider: anytype) PlatformGestures {
        const T = @typeInfo(@TypeOf(provider)).pointer.child;
        const Adapter = struct {
            fn getTuning(ctx: *const anyopaque) GestureTuning {
                const p: *const T = @ptrCast(@alignCast(ctx));
                return p.tuning();
            }

            fn getNative(ctx: *const anyopaque) GestureKinds {
                const p: *const T = @ptrCast(@alignCast(ctx));
                return p.nativeRecognizers();
            }
        };
        return .{
            .context = provider,
            .tuning_fn = if (@hasDecl(T, "tuning")) Adapter.getTuning else null,
            .native_fn = if (@hasDecl(T, "nativeRecognizers")) Adapter.getNative else null,
        };
    }

    pub fn tuning(self: PlatformGestures) GestureTuning {
        return if (self.tuning_fn) |get| get(self.context.?) else .{};
    }

    pub fn nativeRecognizers(self: PlatformGestures) GestureKinds {
        return if (self.native_fn) |get| get(self.context.?) else .none;
    }
};

/// Default platform services for desktop platforms and tests.
pub const NullPlatformGestures = PlatformGestures;

/// Bounded ring of raw samples, oldest overwritten first. Timestamps
/// increase monotonically even when reports arrive out of order.
const VelocityTracker = struct {
    const Sample = struct { time: Instant, position: Position };
    samples: [max_samples]Sample = undefined,
    next: usize = 0,
    len: usize = 0,

    fn newest(self: *const VelocityTracker, offset: usize) Sample {
        std.debug.assert(offset < self.len);
        return self.samples[(self.next + max_samples - 1 - offset) % max_samples];
    }

    fn latestSampleTime(self: *const VelocityTracker) ?Instant {
        return if (self.len == 0) null else self.newest(0).time;
    }

    fn push(self: *VelocityTracker, time: Instant, position: Position) void {
        const last = self.latestSampleTime() orelse time;
        self.samples[self.next] = .{
            .time = .fromNanoseconds(@max(time.nanoseconds, last.nanoseconds)),
            .position = position,
        };
        self.next = (self.next + 1) % max_samples;
        self.len = @min(self.len + 1, max_samples);
    }

    /// Fit the newest uninterrupted part of the trajectory. The derivative
    /// at lift-off captures acceleration that a window average would miss.
    fn velocity(self: *const VelocityTracker) Vector {
        const latest = self.latestSampleTime() orelse return .{};
        var times: [max_samples]f64 = undefined;
        var xs: [max_samples]f64 = undefined;
        var ys: [max_samples]f64 = undefined;
        var previous = latest;
        var count: usize = 0;
        while (count < self.len) : (count += 1) {
            const sample = self.newest(count);
            const age = since(latest, sample.time);
            if (age.nanoseconds > velocity_window.nanoseconds or
                since(previous, sample.time).nanoseconds > stopped_gap.nanoseconds) break;
            previous = sample.time;
            times[count] = -seconds(f64, age);
            xs[count] = sample.position.x.value;
            ys[count] = sample.position.y.value;
        }
        return .init(estimate(times[0..count], xs[0..count]), estimate(times[0..count], ys[0..count]));
    }

    fn estimate(times: []const f64, values: []const f64) f32 {
        if (times.len >= 3) {
            if (quadraticVelocityAtNewest(times, values)) |v| return @floatCast(v);
        }
        const elapsed = -times[times.len - 1];
        if (elapsed <= std.math.floatEps(f64)) return 0;
        return @floatCast((values[0] - values[values.len - 1]) / elapsed);
    }
};

/// Solve only for the linear coefficient of a + bt + ct² via Cramer's
/// rule. The newest sample is t=0. Degenerate fits use endpoint velocity.
fn quadraticVelocityAtNewest(times: []const f64, values: []const f64) ?f64 {
    const n: f64 = @floatFromInt(times.len);
    var t1: f64 = 0;
    var t2: f64 = 0;
    var t3: f64 = 0;
    var t4: f64 = 0;
    var v: f64 = 0;
    var vt: f64 = 0;
    var vt2: f64 = 0;
    for (times, values) |time, value| {
        const squared = time * time;
        t1 += time;
        t2 += squared;
        t3 += squared * time;
        t4 += squared * squared;
        v += value;
        vt += value * time;
        vt2 += value * squared;
    }
    const determinant = n * (t2 * t4 - t3 * t3) - t1 * (t1 * t4 - t3 * t2) + t2 * (t1 * t3 - t2 * t2);
    if (@abs(determinant) < 1e-12) return null;
    const linear = n * (vt * t4 - t3 * vt2) - v * (t1 * t4 - t3 * t2) + t2 * (t1 * vt2 - vt * t2);
    return linear / determinant;
}

/// Dispatch taps as two mouse events, with fresh propagation for each.
pub const RecognizedTouchGesture = union(enum) {
    scroll: input.ScrollEvent,
    tap: input.MouseClickEvent,
    touch_drag: input.TouchDragEvent,
    long_press: input.LongPressEvent,
};

/// At most two events can occur together, when a new contact closes an
/// existing fling and opens a pan. slice borrows this batch, never the recognizer.
pub const GestureBatch = struct {
    storage: [2]RecognizedTouchGesture = undefined,
    len: usize = 0,

    pub fn slice(self: *const GestureBatch) []const RecognizedTouchGesture {
        return self.storage[0..self.len];
    }

    pub fn isEmpty(self: *const GestureBatch) bool {
        return self.len == 0;
    }

    fn one(event: RecognizedTouchGesture) GestureBatch {
        return .{ .storage = .{ event, undefined }, .len = 1 };
    }
};

fn scroll(position: Position, delta: Position, phase: TouchPhase) RecognizedTouchGesture {
    return .{ .scroll = .{
        .position = position,
        .delta = .{ .pixels = delta },
        .touch_phase = phase,
        .source = .touch,
    } };
}

const ActiveTouch = struct {
    id: TouchId,
    start_position: Position,
    last_position: Position,
    /// May run ahead of the finger. The release targets the raw position.
    emitted_position: Position,
    /// Retain direction over repeated integer coordinates.
    last_movement: Position = .{},
    velocity_tracker: VelocityTracker = .{},
    state: union(enum) {
        pending: struct {
            deadline: Instant,
            long_press_offered: bool = false,
            touch_drag_offered: bool = false,
        },
        panning: Axis,
        /// The contact stopped a fling. Its first nonzero move picks an axis.
        caught,
        long_pressing,
        touch_dragging,
    },

    fn record(self: *ActiveTouch, position: Position, sampled_at: Instant) void {
        self.last_position = position;
        self.velocity_tracker.push(sampled_at, position);
    }

    fn claimedEvent(self: *const ActiveTouch, phase: TouchPhase) RecognizedTouchGesture {
        return switch (self.state) {
            .long_pressing => self.longPress(phase),
            .touch_dragging => self.touchDrag(phase),
            else => unreachable,
        };
    }

    fn longPress(self: *const ActiveTouch, phase: TouchPhase) RecognizedTouchGesture {
        return .{ .long_press = .{
            .phase = phase,
            .start_position = self.start_position,
            .position = self.last_position,
        } };
    }

    fn touchDrag(self: *const ActiveTouch, phase: TouchPhase) RecognizedTouchGesture {
        return .{ .touch_drag = .{
            .phase = phase,
            .start_position = self.start_position,
            .position = self.last_position,
        } };
    }

    fn move(self: *ActiveTouch, event: *const TouchEvent, sampled_at: Instant, slop: Pixels) GestureBatch {
        switch (self.state) {
            .pending => {
                self.record(event.position, sampled_at);
                const accumulated = event.position.sub(self.start_position);
                if (!(accumulated.magnitude() > slop.toF64())) return .{};
                const axis = dominantAxis(accumulated);
                self.state = .{ .panning = axis };
                self.last_movement = locked(accumulated, axis);
                var target = event.predicted_position orelse event.position;
                var delta = locked(target.sub(self.start_position), axis);
                if (oppose(delta, self.last_movement)) {
                    target = event.position;
                    delta = self.last_movement;
                }
                self.emitted_position = target;
                // Cross the radial threshold first, then withhold slop only
                // along the chosen axis. A diagonal start can emit zero.
                delta.x = beyondSlop(delta.x, slop);
                delta.y = beyondSlop(delta.y, slop);
                return .one(scroll(self.start_position, delta, .started));
            },
            .caught => {
                const accumulated = event.position.sub(self.start_position);
                if (accumulated.isZero()) return .{};
                self.state = .{ .panning = dominantAxis(accumulated) };
            },
            .panning => {},
            .long_pressing, .touch_dragging => {
                self.last_position = event.position;
                return .one(self.claimedEvent(.moved));
            },
        }

        const axis = self.state.panning;
        const raw_delta = locked(event.position.sub(self.last_position), axis);
        if (!raw_delta.isZero()) self.last_movement = raw_delta;
        self.record(event.position, sampled_at);
        var target = event.predicted_position orelse event.position;
        var delta = locked(target.sub(self.emitted_position), axis);
        // Never reverse because a prediction was too optimistic. Retry the
        // raw position, then hold still if the finger has yet to catch up.
        if (oppose(delta, self.last_movement)) {
            target = event.position;
            delta = locked(target.sub(self.emitted_position), axis);
            if (oppose(delta, self.last_movement)) {
                target = self.emitted_position;
                delta = .{};
            }
        }
        self.emitted_position = target;
        return .one(scroll(self.start_position, delta, .moved));
    }
};

const CompletedTap = struct { position: Position, time: Instant, count: usize };

const Momentum = struct {
    position: Position,
    direction: Vector,
    speed: f32,
    started_at: Instant,
    duration: Duration,
    emitted_distance: f32,
};

/// A timer request keyed to the original contact, with remaining delay.
pub const PendingLongPress = struct { id: TouchId, duration: Duration };

/// Per-window recognizer. A null active touch means idle. Momentum can
/// exist only while idle, and is interrupted by the next contact.
pub const TouchGestureRecognizer = struct {
    tuning: GestureTuning,
    active: ?ActiveTouch = null,
    momentum: ?Momentum = null,
    last_tap: ?CompletedTap = null,

    pub fn init(tuning: GestureTuning) TouchGestureRecognizer {
        return .{ .tuning = tuning };
    }

    pub fn handleEvent(self: *TouchGestureRecognizer, event: *const TouchEvent, io: std.Io) GestureBatch {
        return self.handleEventAt(event, .now(io, .awake));
    }

    /// The input is borrowed only during this call. Hardware time controls
    /// velocity alone. Tap intervals, deadlines and fling launch use now.
    pub fn handleEventAt(self: *TouchGestureRecognizer, event: *const TouchEvent, now: Instant) GestureBatch {
        const sampled_at = Instant.fromNanoseconds(@min((event.timestamp orelse now).nanoseconds, now.nanoseconds));
        if (event.phase == .started) {
            if (self.active != null) return .{};
            const deadline = Instant.fromNanoseconds(now.nanoseconds +| self.tuning.long_press_duration.nanoseconds);
            self.active = .{
                .id = event.id,
                .start_position = event.position,
                .last_position = event.position,
                .emitted_position = event.position,
                .state = .{ .pending = .{ .deadline = deadline } },
            };
            self.active.?.velocity_tracker.push(sampled_at, event.position);
            if (self.momentum) |fling| {
                self.momentum = null;
                self.active.?.state = .caught;
                return .{ .storage = .{
                    scroll(fling.position, .{}, .ended),
                    scroll(event.position, .{}, .started),
                }, .len = 2 };
            }
            return .{};
        }
        const touch = if (self.active) |*active| active else return .{};
        if (event.id != touch.id) return .{};
        if (event.phase == .moved) return touch.move(event, sampled_at, self.tuning.touch_slop);

        // Only the original contact may terminate this interaction.
        defer self.active = null;
        switch (touch.state) {
            .pending => {
                if (event.phase == .cancelled) return .{};
                return .one(self.tap(event.position, now));
            },
            .caught => return .one(scroll(touch.start_position, .{}, event.phase)),
            .panning => |axis| {
                if (event.phase == .cancelled) return .one(scroll(touch.start_position, .{}, .cancelled));
                const delta = self.releasePan(touch, axis, event.position, sampled_at, now);
                return .one(scroll(touch.start_position, delta, .ended));
            },
            .long_pressing, .touch_dragging => {
                touch.last_position = event.position;
                return .one(touch.claimedEvent(event.phase));
            },
        }
    }

    fn tap(self: *TouchGestureRecognizer, position: Position, now: Instant) RecognizedTouchGesture {
        var count: usize = 1;
        if (self.last_tap) |last| {
            if (since(now, last.time).nanoseconds <= self.tuning.multi_tap_interval.nanoseconds and
                position.sub(last.position).magnitude() <= self.tuning.multi_tap_slop.toF64())
            {
                count = last.count +| 1;
            }
        }
        self.last_tap = .{ .position = position, .time = now, .count = count };
        return .{ .tap = .{
            .down = .{ .position = position, .click_count = count },
            .up = .{ .position = position, .click_count = count },
        } };
    }

    fn releasePan(self: *TouchGestureRecognizer, touch: *const ActiveTouch, axis: Axis, position: Position, sampled_at: Instant, now: Instant) Position {
        var delta = locked(position.sub(touch.emitted_position), axis);
        // A release often repeats a movement's position with a later time.
        // Check for a pause but never dilute the fit with this extra sample.
        const latest = touch.velocity_tracker.latestSampleTime() orelse return delta;
        if (since(sampled_at, latest).nanoseconds > stopped_gap.nanoseconds) return delta;
        var velocity = touch.velocity_tracker.velocity();
        switch (axis) {
            .horizontal => velocity.y = 0,
            .vertical => velocity.x = 0,
        }
        const raw_speed = @sqrt(velocity.x * velocity.x + velocity.y * velocity.y);
        if (!(raw_speed >= self.tuning.min_fling_velocity) or raw_speed == 0) return delta;
        const direction = Vector.init(velocity.x / raw_speed, velocity.y / raw_speed);
        const speed = @min(raw_speed, max_fling_velocity);
        const physics = self.tuning.scroll_physics;
        const duration = physics.flingDuration(speed);
        if (duration.nanoseconds == 0) return delta;

        // Charge a forward prediction to the fling when it can absorb it.
        // Otherwise correct the entire discrepancy on release.
        const overshoot = -(delta.x.value * direction.x + delta.y.value * direction.y);
        var emitted: f32 = 0;
        if (overshoot > 0 and overshoot < physics.flingDistance(speed, duration)) {
            delta = delta.add(.init(px(direction.x * overshoot), px(direction.y * overshoot)));
            emitted = overshoot;
        }
        self.momentum = .{
            .position = touch.start_position,
            .direction = direction,
            .speed = speed,
            .started_at = now,
            .duration = duration,
            .emitted_distance = emitted,
        };
        return delta;
    }

    pub fn pendingLongPress(self: *const TouchGestureRecognizer, io: std.Io) ?PendingLongPress {
        return self.pendingLongPressAt(.now(io, .awake));
    }

    /// A due timer has zero remaining delay. No pending offer means the
    /// caller may dispose of any scheduled timer.
    pub fn pendingLongPressAt(self: *const TouchGestureRecognizer, now: Instant) ?PendingLongPress {
        const touch = if (self.active) |*active| active else return null;
        if (touch.state != .pending or touch.state.pending.long_press_offered) return null;
        return .{ .id = touch.id, .duration = since(touch.state.pending.deadline, now) };
    }

    /// The caller drives the deadline. A stale or repeated timer is harmless.
    pub fn offerLongPress(self: *TouchGestureRecognizer, id: TouchId) ?RecognizedTouchGesture {
        const touch = if (self.active) |*active| active else return null;
        if (touch.id != id or touch.state != .pending or touch.state.pending.long_press_offered) return null;
        touch.state.pending.long_press_offered = true;
        return touch.longPress(.started);
    }

    /// A declined offer leaves this contact eligible for pan or tap.
    pub fn resolveLongPress(self: *TouchGestureRecognizer, claimed: bool) void {
        const touch = if (self.active) |*active| active else return;
        if (claimed and touch.state == .pending and touch.state.pending.long_press_offered) touch.state = .long_pressing;
    }

    /// Offer once, before ordinary recognition, to the target under the finger.
    pub fn offerTouchDrag(self: *TouchGestureRecognizer, id: TouchId) ?RecognizedTouchGesture {
        const touch = if (self.active) |*active| active else return null;
        if (touch.id != id or touch.state != .pending or touch.state.pending.touch_drag_offered) return null;
        touch.state.pending.touch_drag_offered = true;
        return touch.touchDrag(.started);
    }

    /// Only an offered, still-pending direct drag can capture the touch.
    pub fn resolveTouchDrag(self: *TouchGestureRecognizer, claimed: bool) void {
        const touch = if (self.active) |*active| active else return;
        if (claimed and touch.state == .pending and touch.state.pending.touch_drag_offered) touch.state = .touch_dragging;
    }

    pub fn hasMomentum(self: *const TouchGestureRecognizer) bool {
        return self.momentum != null;
    }

    pub fn tickMomentum(self: *TouchGestureRecognizer, io: std.Io) ?RecognizedTouchGesture {
        return self.tickMomentumAt(.now(io, .awake));
    }

    /// Evaluate the trajectory at this frame's elapsed time and emit just
    /// the increment. The last step carries ended, subsequent ticks return null.
    pub fn tickMomentumAt(self: *TouchGestureRecognizer, now: Instant) ?RecognizedTouchGesture {
        const fling = if (self.momentum) |*current| current else return null;
        const elapsed = since(now, fling.started_at);
        const distance = self.tuning.scroll_physics.flingDistance(fling.speed, elapsed);
        // Hold while the curve catches up with any prediction overshoot.
        const step = @max(distance - fling.emitted_distance, 0);
        fling.emitted_distance = @max(fling.emitted_distance, distance);
        const delta = Position.init(px(fling.direction.x * step), px(fling.direction.y * step));
        const position = fling.position;
        if (elapsed.nanoseconds >= fling.duration.nanoseconds) {
            self.momentum = null;
            return scroll(position, delta, .ended);
        }
        return scroll(position, delta, .moved);
    }
};

const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const near = testing.expectApproxEqAbs;

fn ms(value: i64) Instant {
    return Instant.zero.addDuration(.fromMilliseconds(value));
}

fn pos(x: f32, y: f32) Position {
    return .init(px(x), px(y));
}

fn send(r: *TouchGestureRecognizer, id: u64, phase: TouchPhase, position: Position, time: i64) GestureBatch {
    return r.handleEventAt(&.{ .id = .init(id), .phase = phase, .position = position }, ms(time));
}

fn predict(r: *TouchGestureRecognizer, raw: Position, predicted: Position, time: i64) GestureBatch {
    return r.handleEventAt(&.{ .id = .init(1), .phase = .moved, .position = raw, .predicted_position = predicted }, ms(time));
}

fn single(batch: GestureBatch) !RecognizedTouchGesture {
    try equal(1, batch.len);
    return batch.storage[0];
}

fn checkScroll(event: RecognizedTouchGesture, phase: TouchPhase, origin: Position, delta: Position) !void {
    try expect(event == .scroll);
    const step = event.scroll;
    try equal(input.ScrollSource.touch, step.source);
    try equal(phase, step.touch_phase);
    try equal(origin, step.position);
    try expect(!step.modifiers.modified() and step.delta.precise());
    try equal(delta, step.delta.pixelDelta(px(16), .init(px(100), px(80))));
}

fn checkFilter(filter: *OngoingScroll, raw: Position, phase: TouchPhase, time: i64, axis: ?Axis, result: Position) !void {
    var delta = raw;
    filter.filterAt(&delta, phase, ms(time));
    try equal(axis, filter.axis);
    try equal(result, delta);
}

test "axis filtering locks, unlocks at magnitude and ratio boundaries, and stays unlocked" {
    var filter: OngoingScroll = .{};
    try checkFilter(&filter, pos(-10, 2), .started, 0, .horizontal, pos(-10, 0));
    try checkFilter(&filter, pos(3, -2), .moved, 1, .horizontal, pos(3, 0));
    try checkFilter(&filter, pos(1, 5.99), .moved, 2, .horizontal, pos(1, 0));
    try checkFilter(&filter, pos(5, 9.49), .moved, 3, .horizontal, pos(5, 0));
    try checkFilter(&filter, pos(5, -9.5), .moved, 4, null, pos(5, -9.5));
    try checkFilter(&filter, pos(40, 2), .moved, 5, null, pos(40, 2));
    try checkFilter(&filter, pos(4, -4), .started, 6, .vertical, pos(0, -4));
    try checkFilter(&filter, pos(5, 1), .moved, 7, .vertical, pos(0, 1));
    try checkFilter(&filter, pos(-6, 1), .moved, 8, null, pos(-6, 1));
}

test "moved-only timeouts, zero movement, start resets and unfiltered terminal deltas" {
    var filter: OngoingScroll = .{};
    try checkFilter(&filter, pos(10, 2), .moved, 0, .horizontal, pos(10, 0));
    try checkFilter(&filter, pos(2, 3), .moved, 27, .horizontal, pos(2, 0));
    try checkFilter(&filter, .{}, .moved, 55, .horizontal, .{});
    try equal(ms(27), filter.last_event.?);
    try checkFilter(&filter, pos(2, 10), .moved, 55, .vertical, pos(0, 10));
    try checkFilter(&filter, .{}, .started, 56, null, .{});
    try expect(filter.last_event == null);
    for ([_]TouchPhase{ .ended, .cancelled }) |phase| {
        try checkFilter(&filter, pos(10, 2), .moved, 57, .horizontal, pos(10, 0));
        try checkFilter(&filter, pos(1, 3), phase, 58, null, pos(1, 3));
        try expect(filter.last_event == null);
    }
    var d = pos(2, -3);
    filter.filter(&d, .started, testing.io);
    try equal(pos(0, -3), d);
}

test "platform defaults, partial adapters and borrowed tuning" {
    const none: NullPlatformGestures = .{};
    try testing.expectEqualDeep(GestureKinds.none, none.nativeRecognizers());
    const defaults = none.tuning();
    try equal(px(8), defaults.touch_slop);
    try equal(px(16), defaults.multi_tap_slop);
    try equal(Duration.fromMilliseconds(400), defaults.multi_tap_interval);
    try equal(Duration.fromMilliseconds(500), defaults.long_press_duration);
    try equal(50, defaults.min_fling_velocity);
    try testing.expectEqualDeep(ScrollPhysics.ios(), defaults.scroll_physics);
    const Provider = struct {
        slop: f32,
        pub fn tuning(self: *const @This()) GestureTuning {
            return .{ .touch_slop = px(self.slop), .scroll_physics = .android() };
        }
    };
    var provider: Provider = .{ .slop = 9 };
    const adapter = PlatformGestures.init(&provider);
    try equal(px(9), adapter.tuning().touch_slop);
    provider.slop = 3;
    try equal(px(3), adapter.tuning().touch_slop);
    try testing.expectEqualDeep(GestureKinds.none, adapter.nativeRecognizers());
    const Native = struct {
        pub fn nativeRecognizers(_: *const @This()) GestureKinds {
            return .all;
        }
    };
    const native = PlatformGestures.init(&Native{});
    try testing.expectEqualDeep(defaults, native.tuning());
    const kinds = native.nativeRecognizers();
    try expect(kinds.tap and kinds.pan and kinds.pinch and kinds.long_press);
}

test "all 101 Android spline samples match an independent cubic inversion" {
    try expect(@abs(Spline.positions[0]) < 1e-4);
    try equal(1, Spline.positions[100]);
    for (Spline.positions[0..100], 0..) |stored, i| {
        try expect(stored < Spline.positions[i + 1]);
        const target = @as(f64, @floatFromInt(i)) / 100;
        var lower: f64 = 0;
        var upper: f64 = 1;
        for (0..50) |_| {
            const t = (lower + upper) / 2;
            const time = 3 * t * (1 - t) * ((1 - t) * 0.175 + t * 0.35) + t * t * t;
            if (time > target) upper = t else lower = t;
        }
        const t = (lower + upper) / 2;
        const distance = 3 * t * (1 - t) * ((1 - t) * 0.5 + t) + t * t * t;
        try near(distance, @as(f64, stored), 1e-4);
        const midpoint = (@as(f32, @floatFromInt(i)) + 0.5) / 100;
        try near((stored + Spline.positions[i + 1]) / 2, Spline.distanceCoefficient(midpoint), 1e-6);
    }
    try equal(1, Spline.distanceCoefficient(1.1));
}

test "fling models match reference durations and distances, clamp at rest and respect density" {
    const ios = ScrollPhysics.ios();
    const android = ScrollPhysics.android();
    try near(@as(f64, 2.992774), seconds(f64, ios.flingDuration(4000)), 1e-5);
    try near(@as(f64, 1.540680), seconds(f64, android.flingDuration(4000)), 1e-5);
    try near(@as(f32, 1993.030), ios.flingDistance(4000, .fromSeconds(10)), 0.01);
    try near(@as(f32, 2156.952), android.flingDistance(4000, .fromSeconds(10)), 0.01);
    for ([_]ScrollPhysics{ ios, android }) |physics| {
        const slow = physics.flingDuration(500);
        const fast = physics.flingDuration(4000);
        try expect(fast.nanoseconds > slow.nanoseconds and slow.nanoseconds > 0);
        const half = physics.flingDistance(4000, .fromNanoseconds(@divTrunc(fast.nanoseconds, 2)));
        const total = physics.flingDistance(4000, fast);
        try expect(half > 0 and half < total);
        try equal(total, physics.flingDistance(4000, .fromNanoseconds(fast.nanoseconds * 2)));
        try expect(total > physics.flingDistance(500, slow));
        try equal(Duration.zero, physics.flingDuration(0));
        try equal(0, physics.flingDistance(-100, slow));
        try equal(Duration.zero, physics.flingDuration(std.math.nan(f32)));
    }
    var dense = android;
    dense.friction_spline.pixels_per_inch = 320;
    try near(android.flingDistance(1000, .fromSeconds(2)) * 2, dense.flingDistance(2000, .fromSeconds(2)), 0.001);
    try equal(Duration.zero, ios.flingDuration(10));
    try expect(ios.flingDuration(10.1).nanoseconds > 0);
    try expect(android.flingDuration(1).nanoseconds > 0);
    for ([_]ScrollPhysics{
        .{ .exponential = .{ .decay_per_ms = 1 } },                          .{ .exponential = .{ .decay_per_ms = 0 } },
        .{ .friction_spline = .{ .friction = -1, .pixels_per_inch = 160 } }, .{ .friction_spline = .{ .friction = 0.015, .pixels_per_inch = 0 } },
    }) |bad| try equal(Duration.zero, bad.flingDuration(1000));
}

test "tap uses release position, ignores prediction and includes exact slop" {
    var r = TouchGestureRecognizer.init(.{});
    try expect(send(&r, 1, .started, pos(10, 10), 0).isEmpty());
    try expect(predict(&r, pos(18, 10), pos(500, 800), 20).isEmpty());
    const click = (try single(send(&r, 1, .ended, pos(12, 11), 60))).tap;
    try equal(1, click.down.click_count);
    try equal(1, click.up.click_count);
    try equal(pos(12, 11), click.up.position);
    try equal(click.up.position, click.down.position);
    try expect(click.down.button == .left and click.up.button == .left and !click.down.first_mouse);
    try expect(!click.up.modifiers.modified() and !click.down.modifiers.modified());
    try expect(!r.hasMomentum() and r.active == null);
}

test "multi-tap count uses last release time and distance inclusively" {
    var r = TouchGestureRecognizer.init(.{});
    const times = [_]i64{ 40, 240, 640, 1041, 1050, 1100 };
    const positions = [_]f32{ 10, 14, 30, 30, 47, 48 };
    const counts = [_]usize{ 1, 2, 3, 1, 1, 2 };
    for (times, positions, counts, 1..) |time, x, count, id| {
        _ = send(&r, id, .started, pos(x, 10), time - 3);
        const tap = (try single(send(&r, id, .ended, pos(x, 10), time))).tap;
        try equal(count, tap.down.click_count);
        try equal(count, tap.up.click_count);
    }
}

test "all four pan directions hold slop back exactly once, retain origin and lock axis" {
    const origin = pos(100, 100);
    for ([_]Position{ pos(1, 0), pos(-1, 0), pos(0, 1), pos(0, -1) }) |unit| {
        var r = TouchGestureRecognizer.init(.{});
        const across = Position.init(unit.y, unit.x);
        _ = send(&r, 1, .started, origin, 0);
        try expect(send(&r, 1, .moved, origin.add(unit.mul(7)), 8).isEmpty());
        const start = origin.add(unit.mul(20)).add(across.mul(4));
        try checkScroll(try single(send(&r, 1, .moved, start, 16)), .started, origin, unit.mul(12));
        const end = origin.add(unit.mul(35)).add(across.mul(80));
        try checkScroll(try single(send(&r, 1, .moved, end, 32)), .moved, origin, unit.mul(15));
        try checkScroll(try single(send(&r, 1, .ended, end, 48)), .ended, origin, .{});
    }
}

test "radial slop can start with a zero step and vertical wins ties" {
    for ([_]f32{ 1, -1 }) |sign| {
        var r = TouchGestureRecognizer.init(.{});
        _ = send(&r, 1, .started, .{}, 0);
        try checkScroll(try single(send(&r, 1, .moved, pos(6 * sign, 6 * sign), 16)), .started, .{}, .{});
        try checkScroll(try single(send(&r, 1, .moved, pos(6 * sign, 20 * sign), 32)), .moved, .{}, pos(0, 14 * sign));
        try checkScroll(try single(send(&r, 1, .moved, pos(6 * sign, 35 * sign), 48)), .moved, .{}, pos(0, 15 * sign));
        try checkScroll(try single(send(&r, 1, .ended, pos(6 * sign, 35 * sign), 64)), .ended, .{}, .{});
    }
    var r = TouchGestureRecognizer.init(.{});
    _ = send(&r, 1, .started, .{}, 0);
    try checkScroll(try single(send(&r, 1, .moved, pos(9, 10), 16)), .started, .{}, pos(0, 2));
    try checkScroll(try single(send(&r, 1, .moved, pos(9, 25), 32)), .moved, .{}, pos(0, 15));
}

test "prediction may lead a pan but a stopped release converges on raw travel" {
    var r = TouchGestureRecognizer.init(.{});
    const origin = pos(100, 100);
    _ = send(&r, 1, .started, origin, 0);
    try checkScroll(try single(predict(&r, pos(100, 120), pos(106, 128), 16)), .started, origin, pos(0, 20));
    try checkScroll(try single(predict(&r, pos(100, 130), pos(104, 134), 32)), .moved, origin, pos(0, 6));
    try checkScroll(try single(send(&r, 1, .ended, pos(100, 130), 120)), .ended, origin, pos(0, -4));
    try expect(!r.hasMomentum());
}

test "opposing and repeated predictions cannot reverse output but a real reversal does" {
    var r = TouchGestureRecognizer.init(.{});
    const origin = pos(100, 100);
    _ = send(&r, 1, .started, origin, 0);
    try checkScroll(try single(predict(&r, pos(100, 120), pos(100, 130), 16)), .started, origin, pos(0, 22));
    try checkScroll(try single(predict(&r, pos(100, 125), pos(100, 127), 32)), .moved, origin, .{});
    try checkScroll(try single(predict(&r, pos(100, 125), pos(100, 126), 40)), .moved, origin, .{});
    try checkScroll(try single(predict(&r, pos(100, 132), pos(100, 136), 48)), .moved, origin, pos(0, 6));
    try checkScroll(try single(predict(&r, pos(100, 124), pos(100, 140), 64)), .moved, origin, pos(0, -12));
    _ = send(&r, 1, .cancelled, origin, 80);
    _ = send(&r, 1, .started, origin, 90);
    try checkScroll(try single(predict(&r, pos(120, 102), pos(70, 800), 106)), .started, origin, pos(12, 0));
}

fn launch(r: *TouchGestureRecognizer, origin: Position, step: Position) !void {
    try expect(send(r, 1, .started, origin, 0).isEmpty());
    for (1..6) |i| {
        const p = origin.add(step.mul(@as(f32, @floatFromInt(i))));
        const gesture = try single(send(r, 1, .moved, p, @intCast(i * 16)));
        try expect(gesture == .scroll);
    }
    try checkScroll(try single(send(r, 1, .ended, origin.add(step.mul(5)), 96)), .ended, origin, .{});
    try expect(r.hasMomentum());
}

test "diagonal fast release stays locked and coasts to one terminal event" {
    var r = TouchGestureRecognizer.init(.{});
    const origin = pos(100, 300);
    try launch(&r, origin, pos(3, -20));
    try near(@as(f32, 1250), r.momentum.?.speed, 0.01);
    var time: i64 = 96;
    var last_step: f32 = 21;
    while (r.hasMomentum()) {
        time += 16;
        try expect(time < 16000);
        const event = r.tickMomentumAt(ms(time)).?;
        const delta = event.scroll.delta.pixels;
        try checkScroll(event, if (r.hasMomentum()) .moved else .ended, origin, delta);
        try equal(0, delta.x.value);
        try expect(delta.y.value < 0 and -delta.y.value <= last_step);
        last_step = -delta.y.value;
    }
    try expect(r.tickMomentumAt(ms(time)) == null);
}

test "fling launch uses inclusive minimum, stop cutoff, velocity cap and release gap" {
    for ([_]i64{ 40, 41 }) |gap| {
        var r = TouchGestureRecognizer.init(.{ .min_fling_velocity = 1000 });
        _ = send(&r, 1, .started, .{}, 0);
        _ = send(&r, 1, .moved, pos(20, 0), 20);
        try checkScroll(try single(send(&r, 1, .ended, pos(24, 55), 20 + gap)), .ended, .{}, pos(4, 0));
        try equal(gap == 40, r.hasMomentum());
    }
    for ([_]f32{ 0, 9, 49, 50, 10000 }) |speed| {
        var r = TouchGestureRecognizer.init(.{ .touch_slop = px(0), .min_fling_velocity = if (speed < 10) 0 else 50 });
        _ = send(&r, 1, .started, .{}, 0);
        const point = pos(if (speed == 0) 1 else speed / 50, 0);
        _ = send(&r, 1, .moved, point, if (speed == 0) 0 else 20);
        _ = send(&r, 1, .ended, point, 21);
        try equal(speed >= 50, r.hasMomentum());
        if (r.momentum) |fling| {
            try near(@min(speed, @as(f32, 8000)), fling.speed, 0.01);
            try equal(Vector.init(1, 0), fling.direction);
        }
    }
    var slow = TouchGestureRecognizer.init(.{});
    _ = send(&slow, 1, .started, pos(100, 300), 0);
    _ = send(&slow, 1, .moved, pos(100, 280), 16);
    _ = send(&slow, 1, .moved, pos(100, 279), 500);
    _ = send(&slow, 1, .ended, pos(100, 279), 600);
    try expect(!slow.hasMomentum());
}

fn flingTravel(physics: ScrollPhysics, prediction: f32, tick_ms: i64) !f32 {
    var r = TouchGestureRecognizer.init(.{ .scroll_physics = physics });
    const origin = pos(100, 500);
    _ = send(&r, 1, .started, origin, 0);
    var total: f32 = 0;
    for (1..6) |i| {
        const y = 500 - @as(f32, @floatFromInt(i)) * 40;
        const batch = predict(&r, pos(100, y), pos(100, y - prediction), @intCast(i * 16));
        const delta = (try single(batch)).scroll.delta.pixels.y.value;
        try expect(delta < 0);
        total += delta;
    }
    try checkScroll(try single(send(&r, 1, .ended, pos(100, 300), 90)), .ended, origin, .{});
    try expect(r.hasMomentum());
    try equal(prediction, r.momentum.?.emitted_distance);
    try near(@as(f32, 2500), r.momentum.?.speed, 0.01);
    if (prediction > 0) try checkScroll(r.tickMomentumAt(ms(91)).?, .moved, origin, .{});
    var time: i64 = 90;
    while (r.hasMomentum()) {
        time += tick_ms;
        try expect(time < 20000);
        const tick = r.tickMomentumAt(ms(time)).?.scroll;
        try expect(tick.delta.pixels.y.value <= 0);
        total += tick.delta.pixels.y.value;
    }
    return total;
}

test "prediction overshoot folds into both curves with frame-rate independent total travel" {
    for ([_]ScrollPhysics{ .ios(), .android() }) |physics| {
        const smooth = try flingTravel(physics, 0, 16);
        const stalled = try flingTravel(physics, 0, 10000);
        const predicted = try flingTravel(physics, 25, 16);
        try near(stalled, smooth, 0.01);
        try near(stalled, predicted, 0.01);
        try near(-192 - physics.flingDistance(2500, .fromSeconds(10)), smooth, 0.01);
    }
}

test "overshoot beyond the entire fling is corrected immediately, backwards frames cannot retract a step" {
    var r = TouchGestureRecognizer.init(.{});
    _ = send(&r, 1, .started, .{}, 0);
    _ = predict(&r, pos(16, 0), pos(1016, 0), 16);
    try checkScroll(try single(send(&r, 1, .ended, pos(16, 0), 20)), .ended, .{}, pos(-1000, 0));
    try equal(0, r.momentum.?.emitted_distance);
    try checkScroll(r.tickMomentumAt(ms(10)).?, .moved, .{}, .{});
    try expect(r.tickMomentumAt(ms(100)).?.scroll.delta.pixels.x.value > 0);
    try checkScroll(r.tickMomentumAt(ms(90)).?, .moved, .{}, .{});
    const deadline = r.momentum.?.started_at.addDuration(r.momentum.?.duration);
    try equal(TouchPhase.ended, r.tickMomentumAt(deadline).?.scroll.touch_phase);
    try expect(!r.hasMomentum());
}

fn catchFling(r: *TouchGestureRecognizer) !void {
    const origin = pos(300, 300);
    try launch(r, origin, pos(-20, 0));
    const catch_at = pos(200, 300);
    const batch = send(r, 2, .started, catch_at, 200);
    try equal(2, batch.slice().len);
    try checkScroll(batch.slice()[0], .ended, origin, .{});
    try checkScroll(batch.slice()[1], .started, catch_at, .{});
    try expect(!r.hasMomentum());
    try expect(r.pendingLongPressAt(ms(200)) == null);
    try expect(r.offerLongPress(.init(2)) == null and r.offerTouchDrag(.init(2)) == null);
}

test "catch opens a new pan, picks its own axis on first motion and withholds no slop" {
    for ([_]f32{ 3, 20 }) |travel| {
        var r = TouchGestureRecognizer.init(.{});
        try catchFling(&r);
        const origin = pos(200, 300);
        try expect(send(&r, 2, .moved, origin, 208).isEmpty());
        try checkScroll(try single(send(&r, 2, .moved, pos(201, 300 - travel), 216)), .moved, origin, pos(0, -travel));
        try checkScroll(try single(send(&r, 2, .moved, pos(260, 285 - travel), 232)), .moved, origin, pos(0, -15));
        try checkScroll(try single(send(&r, 2, .ended, pos(260, 285 - travel), 248)), .ended, origin, .{});
    }
}

test "stationary catches end or cancel without a tap or new fling" {
    for ([_]TouchPhase{ .ended, .cancelled }) |phase| {
        var r = TouchGestureRecognizer.init(.{});
        try catchFling(&r);
        try expect(send(&r, 3, phase, .{}, 205).isEmpty());
        try checkScroll(try single(send(&r, 2, phase, pos(201, 300), 220)), phase, pos(200, 300), .{});
        try expect(!r.hasMomentum() and r.active == null and r.last_tap == null);
    }
}

test "quadratic velocity tracks accelerating flicks on both axes" {
    var tracker: VelocityTracker = .{};
    for (0..7) |i| {
        const t = @as(f32, @floatFromInt(i)) * 0.016;
        tracker.push(ms(@intCast(16 * i)), pos(50 - 500 * t * t, 1000 * t * t));
    }
    const velocity = tracker.velocity();
    try near(@as(f32, -96), velocity.x, 0.1);
    try near(@as(f32, 192), velocity.y, 0.1);
}

test "empty, simultaneous and singular fits, stopped motion, exact sample gap and trailing window" {
    var tracker: VelocityTracker = .{};
    try expect(tracker.latestSampleTime() == null);
    try equal(Vector{}, tracker.velocity());
    tracker.push(ms(0), .{});
    try equal(Vector{}, tracker.velocity());
    tracker.push(ms(0), pos(20, 30));
    tracker.push(ms(-30), pos(100, 200));
    try equal(ms(0), tracker.latestSampleTime().?);
    try equal(Vector{}, tracker.velocity());
    tracker.push(ms(40), pos(4, -2));
    // Two distinct timestamps yield a singular fit, so use the endpoints.
    try equal(Vector.init(100, -50), tracker.velocity());
    tracker.push(ms(81), pos(10, 50));
    try equal(Vector{}, tracker.velocity());
    tracker.push(ms(97), pos(10, 52));
    try equal(Vector.init(0, 125), tracker.velocity());
    tracker = .{};
    tracker.push(ms(-1), pos(-10000, -10000));
    for ([_]i64{ 0, 20, 40, 80, 100 }) |time| {
        const n: f32 = @floatFromInt(time);
        tracker.push(ms(time), pos(n, -n));
    }
    try near(@as(f32, 1000), tracker.velocity().x, 0.01);
    try near(@as(f32, -1000), tracker.velocity().y, 0.01);
    // A point precisely 100ms old still affects the derivative.
    tracker = .{};
    for ([_]i64{ 0, 20, 40, 80, 100 }) |time| {
        tracker.push(ms(time), pos(if (time == 0) 100 else 0, 0));
    }
    try expect(@abs(tracker.velocity().x) > 10);
}

test "ring overwrites the oldest samples at capacity and preserves newest order" {
    var tracker: VelocityTracker = .{};
    for (0..83) |i| {
        const x: f32 = @floatFromInt(i);
        tracker.push(ms(@intCast(i * 2)), pos(if (i < 63) 30000 else x, 0));
    }
    try equal(max_samples, tracker.len);
    try equal(ms(164), tracker.newest(0).time);
    try equal(ms(126), tracker.newest(max_samples - 1).time);
    try near(@as(f32, 500), tracker.velocity().x, 0.01);
}

fn stamped(r: *TouchGestureRecognizer, phase: TouchPhase, y: f32, sampled: i64, dispatched: i64) GestureBatch {
    return r.handleEventAt(&.{
        .id = .init(1),
        .phase = phase,
        .position = pos(50, y),
        .timestamp = ms(sampled),
    }, ms(dispatched));
}

test "hardware sample times survive bunched arrivals and a late older report" {
    for ([_]bool{ false, true }) |repeat| {
        var r = TouchGestureRecognizer.init(.{});
        _ = stamped(&r, .started, 400, 0, 0);
        for (1..7) |i| {
            const sampled: i64 = @intCast(i * 16);
            const arrival = if (i >= 2 and i <= 5) 82 else sampled + 1;
            _ = stamped(&r, .moved, 400 - @as(f32, @floatFromInt(sampled)), sampled, arrival);
        }
        if (repeat) _ = stamped(&r, .moved, 304, 46, 97);
        try equal(ms(96), r.active.?.velocity_tracker.latestSampleTime().?);
        _ = stamped(&r, .ended, 304, 97, 300);
        try near(@as(f32, 1000), r.momentum.?.speed, 0.01);
        try equal(ms(300), r.momentum.?.started_at);
    }
}

test "future samples clamp to dispatch, release age saturates and tap deadlines follow dispatch" {
    var r = TouchGestureRecognizer.init(.{});
    _ = stamped(&r, .started, 10, -200, 100);
    try equal(Duration.fromMilliseconds(500), r.pendingLongPressAt(ms(100)).?.duration);
    _ = stamped(&r, .ended, 10, -199, 110);
    _ = stamped(&r, .started, 10, -198, 600);
    const tap = (try single(stamped(&r, .ended, 10, -197, 610))).tap;
    try equal(1, tap.down.click_count);
    _ = stamped(&r, .started, 0, 900, 700);
    _ = stamped(&r, .moved, 16, 1200, 716);
    try equal(ms(716), r.active.?.velocity_tracker.latestSampleTime().?);
    _ = stamped(&r, .ended, 16, 600, 735);
    try equal(1000, r.momentum.?.speed);
    try equal(ms(735), r.momentum.?.started_at);
    try equal(Duration.zero, since(ms(-1), ms(0)));
    try equal(Duration.max, since(.fromNanoseconds(std.math.maxInt(i96)), .fromNanoseconds(std.math.minInt(i96))));
}

fn unrelated(r: *TouchGestureRecognizer) !void {
    for ([_]TouchPhase{ .started, .moved, .ended, .cancelled }) |phase| {
        try expect(send(r, 999, phase, pos(300, 400), 10).isEmpty());
    }
    try expect(r.offerLongPress(.init(999)) == null and r.offerTouchDrag(.init(999)) == null);
}

test "unrelated contacts cannot claim, end or cancel pending touches or pans" {
    var r = TouchGestureRecognizer.init(.{});
    for ([_]TouchPhase{ .moved, .ended, .cancelled }) |phase| try expect(send(&r, 1, phase, .{}, 0).isEmpty());
    try expect(r.offerLongPress(.init(1)) == null and r.offerTouchDrag(.init(1)) == null);
    r.resolveLongPress(true);
    r.resolveTouchDrag(true);
    _ = send(&r, 1, .started, pos(100, 100), 0);
    try unrelated(&r);
    try expect(send(&r, 1, .started, pos(9, 9), 11).isEmpty());
    try equal(TouchId.init(1), r.pendingLongPressAt(ms(11)).?.id);
    try checkScroll(try single(send(&r, 1, .moved, pos(100, 150), 32)), .started, pos(100, 100), pos(0, 42));
    try unrelated(&r);
    try expect(r.offerLongPress(.init(1)) == null and r.offerTouchDrag(.init(1)) == null);
    r.resolveLongPress(true);
    r.resolveTouchDrag(true);
    try checkScroll(try single(send(&r, 1, .cancelled, pos(200, 200), 40)), .cancelled, pos(100, 100), .{});
    try expect(!r.hasMomentum() and r.last_tap == null);
    _ = send(&r, 2, .started, .{}, 50);
    try expect(send(&r, 2, .cancelled, pos(1, 1), 60).isEmpty());
    try expect(r.last_tap == null and r.active == null);
}

test "pending offers are one shot, due delays saturate, and stale timers do not capture replacements" {
    var r = TouchGestureRecognizer.init(.{ .long_press_duration = .fromMilliseconds(300) });
    try expect(r.pendingLongPressAt(.zero) == null);
    _ = send(&r, 1, .started, .{}, 100);
    r.resolveLongPress(true);
    r.resolveTouchDrag(true);
    const pending = r.pendingLongPressAt(ms(150)).?;
    try equal(TouchId.init(1), pending.id);
    try equal(Duration.fromMilliseconds(250), pending.duration);
    try equal(Duration.zero, r.pendingLongPressAt(ms(401)).?.duration);
    _ = send(&r, 1, .cancelled, .{}, 402);
    _ = send(&r, 2, .started, pos(5, 5), 420);
    try expect(r.offerLongPress(pending.id) == null and r.offerTouchDrag(pending.id) == null);
    try expect(r.offerTouchDrag(.init(2)) != null);
    try expect(r.offerTouchDrag(.init(2)) == null);
    r.resolveTouchDrag(false);
    try expect(r.pendingLongPressAt(ms(450)) != null);
    try expect(r.offerLongPress(.init(2)) != null);
    try expect(r.offerLongPress(.init(2)) == null and r.pendingLongPressAt(ms(450)) == null);
    r.resolveLongPress(false);
    const tap = try single(send(&r, 2, .ended, pos(6, 6), 940));
    try expect(tap == .tap);
    try expect(r.offerLongPress(.init(2)) == null and r.offerTouchDrag(.init(2)) == null);
}

test "declined drag and long press preserve both tap and pan eligibility" {
    for ([_]bool{ false, true }) |drag| {
        for ([_]bool{ false, true }) |pan| {
            var r = TouchGestureRecognizer.init(.{});
            _ = send(&r, 1, .started, .{}, 0);
            if (drag) {
                try expect(r.offerTouchDrag(.init(1)) != null);
                r.resolveTouchDrag(false);
            } else {
                try expect(r.offerLongPress(.init(1)) != null);
                r.resolveLongPress(false);
            }
            if (pan) {
                try checkScroll(try single(send(&r, 1, .moved, pos(20, 0), 510)), .started, .{}, pos(12, 0));
            } else {
                try expect((try single(send(&r, 1, .ended, .{}, 510))) == .tap);
            }
            try expect(r.offerLongPress(.init(1)) == null and r.offerTouchDrag(.init(1)) == null);
        }
    }
}

fn checkClaim(gesture: RecognizedTouchGesture, drag: bool, phase: TouchPhase, position: Position) !void {
    try equal(drag, gesture == .touch_drag);
    try equal(!drag, gesture == .long_press);
    switch (gesture) {
        inline .touch_drag, .long_press => |event| {
            try equal(phase, event.phase);
            try equal(pos(10, 20), event.start_position);
            try equal(position, event.position);
        },
        else => return error.UnexpectedGesture,
    }
}

test "claimed drag and long press each own moved, ended and cancelled phases exclusively" {
    for ([_]bool{ true, false }) |drag| {
        for ([_]TouchPhase{ .ended, .cancelled }) |terminal| {
            var r = TouchGestureRecognizer.init(.{});
            _ = send(&r, 1, .started, pos(10, 20), 0);
            _ = send(&r, 1, .moved, pos(12, 21), 5);
            const started = if (drag) r.offerTouchDrag(.init(1)) else r.offerLongPress(.init(1));
            try checkClaim(started.?, drag, .started, pos(12, 21));
            if (drag) r.resolveTouchDrag(true) else r.resolveLongPress(true);
            try unrelated(&r);
            try expect(r.pendingLongPressAt(ms(510)) == null);
            try expect(r.offerLongPress(.init(1)) == null and r.offerTouchDrag(.init(1)) == null);
            r.resolveLongPress(true);
            r.resolveTouchDrag(true);
            try checkClaim(try single(send(&r, 1, .moved, pos(40, 50), 510)), drag, .moved, pos(40, 50));
            try checkClaim(try single(send(&r, 1, terminal, pos(45, 55), 520)), drag, terminal, pos(45, 55));
            try expect(!r.hasMomentum() and r.active == null and r.last_tap == null);
            try expect(send(&r, 1, .ended, pos(45, 55), 530).isEmpty());
        }
    }
}

test "clock-driven entry points share monotonic dispatch time" {
    var r = TouchGestureRecognizer.init(.{});
    const id: TouchId = .init(4);
    try expect(r.handleEvent(&.{ .id = id, .phase = .started }, testing.io).isEmpty());
    const pending = r.pendingLongPress(testing.io).?;
    try equal(id, pending.id);
    try expect(pending.duration.nanoseconds >= 0 and pending.duration.nanoseconds <= r.tuning.long_press_duration.nanoseconds);
    try expect(r.handleEvent(&.{ .id = id, .phase = .cancelled }, testing.io).isEmpty());
    try expect(r.tickMomentum(testing.io) == null);
}

test "randomized pan paths conserve travel through reversals, repeated samples and noisy predictions" {
    var generator = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const random = generator.random();
    for (0..512) |_| {
        const horizontal = random.boolean();
        const sign: f32 = if (random.boolean()) 1 else -1;
        const unit = if (horizontal) pos(sign, 0) else pos(0, sign);
        const across = Position.init(unit.y, unit.x);
        const origin = pos(@floatFromInt(random.int(i8)), @floatFromInt(random.int(i8)));
        const slop: f32 = @floatFromInt(random.intRangeAtMost(u8, 0, 24));
        var r = TouchGestureRecognizer.init(.{ .touch_slop = px(slop) });
        _ = send(&r, 1, .started, origin, 0);
        var displacement = slop + 1;
        var raw = origin.add(unit.mul(displacement));
        const first = try single(send(&r, 1, .moved, raw, 8));
        try checkScroll(first, .started, origin, unit);
        var total = first.scroll.delta.pixels;
        var time: i64 = 8;
        var last_sign: f32 = 1;
        const n = random.intRangeAtMost(usize, 1, 60);
        for (0..n) |_| {
            const movement: f32 = @floatFromInt(random.intRangeAtMost(i8, -15, 15));
            if (movement != 0) last_sign = px(movement).signum();
            displacement += movement;
            raw = origin.add(unit.mul(displacement)).add(across.mul(@as(f32, @floatFromInt(random.int(i8)))));
            const predicted = raw.add(pos(@floatFromInt(random.int(i8)), @floatFromInt(random.int(i8))));
            time += random.intRangeAtMost(i64, 0, 24);
            const step = (try single(predict(&r, raw, predicted, time))).scroll;
            try equal(TouchPhase.moved, step.touch_phase);
            try equal(origin, step.position);
            const d = step.delta.pixels;
            try equal(0, if (horizontal) d.y.value else d.x.value);
            try expect((if (horizontal) d.x.value else d.y.value) * sign * last_sign >= 0);
            total = total.add(d);
        }
        const release = (try single(send(&r, 1, .ended, raw, time + 41))).scroll;
        try equal(TouchPhase.ended, release.touch_phase);
        try equal(unit.mul(displacement - slop), total.add(release.delta.pixels));
        try expect(!r.hasMomentum() and r.active == null);
    }
}

test "randomized frame schedules conserve both fling trajectories across velocity clamping" {
    var generator = std.Random.DefaultPrng.init(0xd0091d824ff37);
    const random = generator.random();
    for (0..256) |_| {
        const physics: ScrollPhysics = if (random.boolean()) .ios() else .android();
        const sign: f32 = if (random.boolean()) -1 else 1;
        const travel: f32 = @floatFromInt(random.intRangeAtMost(u16, 9, 240));
        const period = random.intRangeAtMost(i64, 1, 40);
        const raw_speed = travel * 1000 / @as(f32, @floatFromInt(period));
        const speed = @min(raw_speed, max_fling_velocity);
        var r = TouchGestureRecognizer.init(.{ .scroll_physics = physics });
        const end = pos(0, sign * travel);
        _ = send(&r, 1, .started, .{}, 0);
        _ = send(&r, 1, .moved, end, period);
        _ = send(&r, 1, .ended, end, period);
        try expect(r.hasMomentum());
        try near(speed, r.momentum.?.speed, 0.001);
        var total: f64 = 0;
        var time = period;
        while (r.hasMomentum()) {
            time += random.intRangeAtMost(i64, 1, 150);
            try expect(time < 10000);
            const step = r.tickMomentumAt(ms(time)).?.scroll;
            const d = step.delta.pixels;
            try equal(0, d.x.value);
            try expect(d.y.value * sign >= 0);
            try equal(if (r.hasMomentum()) TouchPhase.moved else TouchPhase.ended, step.touch_phase);
            total += d.y.value;
        }
        try near(@as(f64, sign * physics.flingDistance(speed, .fromSeconds(10))), total, 0.01);
    }
}

test "duration conversion rounds exact half nanoseconds to even and carries whole seconds" {
    try equal(Duration.fromNanoseconds(976562), fromSeconds(1.0 / 1024.0));
    try equal(Duration.fromNanoseconds(2929688), fromSeconds(3.0 / 1024.0));
    try equal(Duration.fromSeconds(2), fromSeconds(1.9999999999));
    try equal(Duration.zero, fromSeconds(std.math.inf(f64)));
    try equal(Duration.zero, fromSeconds(-0.01));
}
