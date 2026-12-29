//! SVG transforms and repeating animation clocks. Zig rewrite of
//! crates/gpui/src/transformation.rs, licensed under Apache-2.0.
const std = @import("std");
const g = @import("geometry.zig");
const curves = @import("easing.zig");
const Duration = std.Io.Duration;
const Logical = g.Point(g.Pixels);
const Scaled = g.Point(g.ScaledPixels);
const Rect = g.Bounds(g.ScaledPixels);
const Scale = g.Size(f32);

/// Row-major affine matrix. The layout is shared with the GPU.
pub const TransformationMatrix = extern struct {
    rotation_scale: [2][2]f32 = .{ .{ 1, 0 }, .{ 0, 1 } },
    translation: [2]f32 = .{ 0, 0 },

    const Matrix = @This();

    pub fn unit() Matrix {
        return .{};
    }

    pub fn eql(a: Matrix, b: Matrix) bool {
        inline for (0..2) |i| {
            if (g.canonicalFloatBits(a.translation[i]) != g.canonicalFloatBits(b.translation[i])) return false;
            inline for (0..2) |j| {
                if (g.canonicalFloatBits(a.rotation_scale[i][j]) != g.canonicalFloatBits(b.rotation_scale[i][j])) return false;
            }
        }
        return true;
    }

    pub fn translate(self: Matrix, delta: Scaled) Matrix {
        return self.compose(.{ .translation = .{ delta.x.value, delta.y.value } });
    }

    /// Positive angles turn clockwise in the screen's downward-positive Y axis.
    pub fn rotate(self: Matrix, angle: g.Radians) Matrix {
        const c = @cos(angle.value);
        const s = @sin(angle.value);
        return self.compose(.{ .rotation_scale = .{ .{ c, -s }, .{ s, c } } });
    }

    pub fn scale(self: Matrix, factors: Scale) Matrix {
        return self.compose(.{ .rotation_scale = .{ .{ factors.width, 0 }, .{ 0, factors.height } } });
    }

    /// Applies other first, then self. Preserve the reference operation order.
    pub fn compose(self: Matrix, other: Matrix) Matrix {
        if (other.eql(unit())) return self;
        var result: Matrix = undefined;
        inline for (self.rotation_scale, 0..) |row, i| {
            inline for (0..2) |j| {
                result.rotation_scale[i][j] = row[0] * other.rotation_scale[0][j] + row[1] * other.rotation_scale[1][j];
            }
            result.translation[i] = self.translation[i] + row[0] * other.translation[0] + row[1] * other.translation[1];
        }
        return result;
    }

    /// Debug projection in matrix coordinates.
    pub fn apply(self: Matrix, pt: Logical) Logical {
        var xy = self.translation;
        inline for (self.rotation_scale, 0..) |row, i| {
            xy[i] += row[0] * pt.x.value;
            xy[i] += row[1] * pt.y.value;
        }
        return g.point(g.px(xy[0]), g.px(xy[1]));
    }

    fn corner(self: Matrix, pt: Scaled) Scaled {
        const rows = self.rotation_scale;
        return .init(
            .init(rows[0][0] * pt.x.value + rows[0][1] * pt.y.value + self.translation[0]),
            .init(rows[1][0] * pt.x.value + rows[1][1] * pt.y.value + self.translation[1]),
        );
    }

    /// Tight axis-aligned envelope, including for negative scales and rotation.
    pub fn transformBounds(self: Matrix, bounds: Rect) Rect {
        if (self.eql(unit())) return bounds;
        var lo = self.corner(bounds.origin);
        var hi = lo;
        for ([_]Scaled{ bounds.topRight(), bounds.bottomLeft(), bounds.bottomRight() }) |p| {
            const v = self.corner(p);
            lo = lo.min(v);
            hi = hi.max(v);
        }
        return .fromCorners(lo, hi);
    }
};

/// An SVG pose. Opacity affects this SVG only and is separate from its matrix.
pub const Transformation = struct {
    scaling: Scale = .{ .width = 1, .height = 1 },
    translation: Logical = .{},
    angle: g.Radians = .{},
    opacity: f32 = 1,

    pub fn scale(factors: Scale) Transformation {
        return .{ .scaling = factors };
    }

    pub fn translate(offset: Logical) Transformation {
        return .{ .translation = offset };
    }

    pub fn rotate(angle: g.Radians) Transformation {
        return .{ .angle = angle };
    }

    pub fn alpha(factor: f32) Transformation {
        return .{ .opacity = factor };
    }

    pub fn withAlpha(self: Transformation, factor: f32) Transformation {
        var result = self;
        result.opacity = factor;
        return result;
    }

    pub fn alphaFactor(self: Transformation) f32 {
        return self.opacity;
    }

    pub fn withScaling(self: Transformation, factors: Scale) Transformation {
        var result = self;
        result.scaling = factors;
        return result;
    }

    pub fn withTranslation(self: Transformation, offset: Logical) Transformation {
        var result = self;
        result.translation = offset;
        return result;
    }

    pub fn withRotation(self: Transformation, angle: g.Radians) Transformation {
        var result = self;
        result.angle = angle;
        return result;
    }

    /// Scale about the center, turn, then offset in logical pixels.
    pub fn intoMatrix(self: Transformation, center: Logical, scale_factor: f32) TransformationMatrix {
        return TransformationMatrix.unit()
            .translate(center.scale(scale_factor).add(self.translation.scale(scale_factor)))
            .rotate(self.angle)
            .scale(self.scaling)
            .translate(center.scale(-scale_factor));
    }

    pub fn eql(a: Transformation, b: Transformation) bool {
        return a.scaling.eql(b.scaling) and a.translation.eql(b.translation) and a.angle.eql(b.angle) and a.opacity == b.opacity;
    }
};

pub const Easing = enum {
    linear,
    quadratic,
    ease_in_out,
    ease_out_quint,
    heartbeat,

    pub fn apply(self: Easing, delta: f32) f32 {
        return switch (self) {
            .linear => curves.linear(delta),
            .quadratic => curves.quadratic(delta),
            .ease_in_out => curves.easeInOut(delta),
            .ease_out_quint => curves.easeOutQuint(delta),
            .heartbeat => curves.heartbeat(delta),
        };
    }
};

/// A looping pose with independent clocks for scale, translation, rotation
/// and opacity. Nonpositive periods stay at the initial pose.
pub const TimedTransformation = struct {
    period: Duration,
    start: Transformation = .{},
    end: Transformation = .{},
    scale_easing: Easing = .linear,
    translation_easing: Easing = .linear,
    rotation_easing: Easing = .linear,
    alpha_easing: Easing = .linear,
    alternating: bool = false,
    min_frame_interval: ?Duration = null,

    const Timed = @This();

    pub fn init(period: Duration) Timed {
        return .{ .period = period };
    }

    pub fn rotation(period: Duration, pose: Transformation) Timed {
        return init(period).from(pose).to(pose.withRotation(pose.angle.add(g.turns(1))));
    }

    pub fn constant(pose: Transformation) Timed {
        return init(.zero).from(pose).to(pose);
    }

    pub fn initial(self: Timed) Transformation {
        return self.start;
    }

    pub fn isAnimated(self: Timed) bool {
        return self.period.nanoseconds > 0 and !self.start.eql(self.end);
    }

    pub fn from(self: Timed, pose: Transformation) Timed {
        var result = self;
        result.start = pose;
        return result;
    }

    pub fn to(self: Timed, pose: Transformation) Timed {
        var result = self;
        result.end = pose;
        return result;
    }

    pub fn withEasing(self: Timed, easing: Easing) Timed {
        return self.withScaleEasing(easing).withTranslationEasing(easing).withRotationEasing(easing).withAlphaEasing(easing);
    }

    pub fn withScaleEasing(self: Timed, easing: Easing) Timed {
        var result = self;
        result.scale_easing = easing;
        return result;
    }

    pub fn withTranslationEasing(self: Timed, easing: Easing) Timed {
        var result = self;
        result.translation_easing = easing;
        return result;
    }

    pub fn withRotationEasing(self: Timed, easing: Easing) Timed {
        var result = self;
        result.rotation_easing = easing;
        return result;
    }

    pub fn withAlphaEasing(self: Timed, easing: Easing) Timed {
        var result = self;
        result.alpha_easing = easing;
        return result;
    }

    /// Complete both directions during one period.
    pub fn alternate(self: Timed) Timed {
        var result = self;
        result.alternating = true;
        return result;
    }

    /// Invalid rates leave any previously set limit intact.
    pub fn withMaxFps(self: Timed, fps: f32) Timed {
        if (!std.math.isFinite(fps) or fps <= 0) return self;
        var result = self;
        const ns = @round(@as(f64, 1e9) / @as(f64, fps));
        result.min_frame_interval = if (ns >= @as(f64, @floatFromInt(std.math.maxInt(i96))))
            .max
        else
            .fromNanoseconds(@intFromFloat(ns));
        return result;
    }

    pub fn minFrameInterval(self: Timed) ?Duration {
        return self.min_frame_interval;
    }

    fn seconds(ns: i96) f32 {
        const whole: f32 = @floatFromInt(@divTrunc(ns, std.time.ns_per_s));
        const fraction: f32 = @floatFromInt(@rem(ns, std.time.ns_per_s));
        return whole + fraction / 1e9;
    }

    fn mix(a: f32, b: f32, t: f32) f32 {
        return a + (b - a) * t;
    }

    pub fn at(self: Timed, elapsed: Duration) Transformation {
        const period = self.period.nanoseconds;
        if (period <= 0) return self.start;
        const progress = seconds(@mod(@max(0, elapsed.nanoseconds), period)) / seconds(period);
        const t = if (self.alternating) 1.0 - @abs(2 * progress - 1) else progress;
        const a = self.start;
        const b = self.end;
        const s = self.scale_easing.apply(t);
        const p = self.translation_easing.apply(t);
        return .{
            .scaling = .init(mix(a.scaling.width, b.scaling.width, s), mix(a.scaling.height, b.scaling.height, s)),
            .translation = .init(g.px(mix(a.translation.x.value, b.translation.x.value, p)), g.px(mix(a.translation.y.value, b.translation.y.value, p))),
            .angle = g.radians(mix(a.angle.value, b.angle.value, self.rotation_easing.apply(t))),
            .opacity = mix(a.opacity, b.opacity, self.alpha_easing.apply(t)),
        };
    }
};

const expect = std.testing.expect;
const near = std.testing.expectApproxEqAbs;
const TestMatrix = TransformationMatrix;
const Pose = Transformation;
const Clock = TimedTransformation;

test "shader ABI and canonical comparison" {
    try expect(@sizeOf(TestMatrix) == 24 and @alignOf(TestMatrix) == 4 and @offsetOf(TestMatrix, "translation") == 16);
    var matrix = TestMatrix.unit();
    matrix.translation[0] = -0.0;
    try expect(matrix.eql(.{}));
    matrix.translation[1] = std.math.nan(f32);
    try expect(matrix.eql(matrix));
    try expect(matrix.compose(.{}).eql(matrix));
}

test "composition order, negative scale and the bounding box of a quarter turn" {
    const center = g.point(g.px(10), g.px(6));
    const translation = g.point(g.px(2), g.px(-1));
    const matrix = Pose.translate(translation).withScaling(.init(-2, 3)).withRotation(g.turns(0.25)).intoMatrix(center, 2);
    const result = matrix.apply(.init(g.px(20), g.px(12)));
    try near(@as(f32, 24), result.x.value, 0.00001);
    try near(@as(f32, 10), result.y.value, 0.00001);
    const box = g.bounds(center, g.size(g.px(2), g.px(4))).scale(2);
    const transformed = matrix.transformBounds(box);
    try near(@as(f32, 0), transformed.origin.x.value, 0.00001);
    try near(@as(f32, 2), transformed.origin.y.value, 0.00001);
    try near(@as(f32, 24), transformed.size.width.value, 0.00001);
    try near(@as(f32, 8), transformed.size.height.value, 0.00001);
    try expect(TestMatrix.unit().transformBounds(box).eql(box));
}

test "clock wraps, alternates, and independently samples channels" {
    const to = Pose.scale(.init(5, 3)).withAlpha(0).withTranslation(.init(g.px(20), g.px(-4))).withRotation(g.radians(2));
    const timed = Clock.init(.fromSeconds(1)).to(to).withEasing(.quadratic).withTranslationEasing(.linear).withAlphaEasing(.ease_out_quint);
    const pose = timed.at(.fromMilliseconds(1500));
    try expect(pose.scaling.width == 2 and pose.scaling.height == 1.5);
    try expect(pose.translation.x.value == 10 and pose.translation.y.value == -2);
    try expect(pose.angle.value == 0.5 and pose.alphaFactor() == 0.03125);
    try expect(timed.at(.fromSeconds(1)).eql(timed.initial()));
    try expect(timed.alternate().at(.fromMilliseconds(500)).eql(to));
    try expect(timed.alternate().at(.fromMilliseconds(250)).eql(timed.alternate().at(.fromMilliseconds(750))));
    const turn = Clock.rotation(.fromSeconds(2), Pose.rotate(g.turns(0.25)));
    try near(g.turns(0.75).value, turn.at(.fromSeconds(1)).angle.value, 0.000001);
    try expect(turn.isAnimated());
    try expect(!Clock.constant(to).isAnimated());
    try expect(Clock.init(.zero).from(to).at(.max).eql(to));
    try expect(Clock.constant(Pose.alpha(0.3)).at(.max).opacity == 0.3);
}

test "frame limit ignores invalid rates and handles sub-nanosecond intervals" {
    const timed = Clock.init(.fromSeconds(1)).withMaxFps(60);
    try expect(timed.minFrameInterval().?.nanoseconds == 16_666_667);
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |fps|
        try expect(timed.withMaxFps(fps).minFrameInterval().?.nanoseconds == 16_666_667);
    try expect(timed.withMaxFps(std.math.floatMax(f32)).minFrameInterval().?.nanoseconds == 0);
    try expect(timed.withMaxFps(std.math.floatMin(f32)).minFrameInterval().?.nanoseconds == Duration.max.nanoseconds);
}
