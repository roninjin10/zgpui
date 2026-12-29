//! Zig rewrite of crates/gpui/src/path.rs (Apache-2.0), including the
//! polynomial and monotone subdivision algorithms used by lyon_geom 1.0.20.
const std = @import("std");
const g = @import("../geometry.zig");
const Allocator = std.mem.Allocator;
const finite = std.math.isFinite;

/// A pair of f32s with a stable field order for the shader ABI. Logical and
/// scaled positions at the public API boundary use geometry's tagged units.
pub const Vec = extern struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn init(x: f32, y: f32) Vec {
        return .{ .x = x, .y = y };
    }
    pub fn fromPixels(p: g.Point(g.Pixels)) Vec {
        return .init(p.x.value, p.y.value);
    }
    pub fn toPixels(p: Vec) g.Point(g.Pixels) {
        return .init(.init(p.x), .init(p.y));
    }
    pub fn toScaled(p: Vec) g.Point(g.ScaledPixels) {
        return .init(.init(p.x), .init(p.y));
    }
    pub fn fromPoint(p: g.Point(f32)) Vec {
        return .init(p.x, p.y);
    }
    pub fn toPoint(p: Vec) g.Point(f32) {
        return .init(p.x, p.y);
    }
    pub fn eql(p: Vec, q: Vec) bool {
        return p.x == q.x and p.y == q.y;
    }
    pub fn isFinite(p: Vec) bool {
        return finite(p.x) and finite(p.y);
    }
    pub fn add(p: Vec, q: Vec) Vec {
        return .init(p.x + q.x, p.y + q.y);
    }
    pub fn sub(p: Vec, q: Vec) Vec {
        return .init(p.x - q.x, p.y - q.y);
    }
    pub fn mul(p: Vec, k: f32) Vec {
        return .init(p.x * k, p.y * k);
    }
    pub fn neg(p: Vec) Vec {
        return .init(-p.x, -p.y);
    }
    pub fn dot(p: Vec, q: Vec) f32 {
        return p.x * q.x + p.y * q.y;
    }
    pub fn cross(p: Vec, q: Vec) f32 {
        return p.x * q.y - p.y * q.x;
    }
    pub fn lenSq(p: Vec) f32 {
        return p.dot(p);
    }
    pub fn length(p: Vec) f32 {
        const l2 = p.lenSq();
        if (finite(l2)) return @sqrt(l2);
        return @floatCast(@sqrt(@as(f64, p.x) * p.x + @as(f64, p.y) * p.y));
    }
    pub fn normal(p: Vec) Vec {
        return .init(p.y, -p.x);
    }
    pub fn rotate(p: Vec, cos: f32, sin: f32) Vec {
        return .init(cos * p.x - sin * p.y, sin * p.x + cos * p.y);
    }
    pub fn lerp(p: Vec, q: Vec, t: f32) Vec {
        return p.mul(1 - t).add(q.mul(t));
    }
};

/// Absolute drawing commands in logical coordinates. For a quadratic only
/// c1 is used. Close returns to the preceding move.
pub const Segment = struct {
    verb: enum { move, line, quad, cubic, close },
    to: Vec = .{},
    c1: Vec = .{},
    c2: Vec = .{},

    pub fn line(to: Vec) Segment {
        return .{ .verb = .line, .to = to };
    }
    pub fn quad(c: Vec, to: Vec) Segment {
        return .{ .verb = .quad, .to = to, .c1 = c };
    }
    pub fn cubic(c1: Vec, c2: Vec, to: Vec) Segment {
        return .{ .verb = .cubic, .c1 = c1, .c2 = c2, .to = to };
    }
    pub fn isFinite(s: Segment) bool {
        return s.to.isFinite() and s.c1.isFinite() and s.c2.isFinite();
    }
};

/// An xy-monotone quadratic, evaluated as p0 + t * (b + t * a).
/// Endpoints are stored downward. Sign restores the contour direction.
pub const PathCurve = extern struct {
    p0: Vec align(8),
    p1: Vec,
    a: Vec,
    b: Vec,
    sign: f32,
    pad: u32 = 0,

    /// Lines always have exactly zero quadratic coefficients.
    pub fn line(from: Vec, to: Vec) PathCurve {
        const reverse = from.y > to.y;
        const p0 = if (reverse) to else from;
        const p1 = if (reverse) from else to;
        return .{ .p0 = p0, .p1 = p1, .a = .{}, .b = p1.sub(p0), .sign = if (reverse) -1 else 1 };
    }

    fn monotone(from: Vec, ctrl: Vec, to: Vec) PathCurve {
        var result = line(from, to);
        const p0 = result.p0;
        const p1 = result.p1;
        // A split at an extremum can round the control point outside the box.
        const c = Vec.init(std.math.clamp(ctrl.x, result.minX(), result.maxX()), std.math.clamp(ctrl.y, p0.y, p1.y));
        result.a = p0.sub(c.mul(2)).add(p1);
        result.b = c.sub(p0).mul(2);
        return result;
    }

    pub fn scaled(s: PathCurve, k: f32) PathCurve {
        return .{ .p0 = s.p0.mul(k), .p1 = s.p1.mul(k), .a = s.a.mul(k), .b = s.b.mul(k), .sign = s.sign };
    }
    pub fn minX(s: PathCurve) f32 {
        return if (s.p0.x < s.p1.x) s.p0.x else s.p1.x;
    }
    pub fn maxX(s: PathCurve) f32 {
        return if (s.p0.x > s.p1.x) s.p0.x else s.p1.x;
    }
    pub fn step(s: PathCurve) i32 {
        return if (s.sign < 0) -1 else 1;
    }
    /// Half-open so a shared vertex only contributes once.
    pub fn crosses(s: PathCurve, y: f32) bool {
        return s.p0.y <= y and y < s.p1.y;
    }
    pub fn sample(s: PathCurve, t: f32) Vec {
        return s.a.mul(t).add(s.b).mul(t).add(s.p0);
    }
    pub fn xAtY(s: PathCurve, y: f32) f32 {
        const t = if (s.a.y == 0) blk: {
            if (s.b.y == 0) return s.p0.x;
            break :blk (y - s.p0.y) / s.b.y;
        } else blk: {
            // Rationalized positive root avoids cancellation near t=0.
            const c = s.p0.y - y;
            const disc = s.b.y * s.b.y - 4 * s.a.y * c;
            const denom = s.b.y + @sqrt(if (disc > 0) disc else 0);
            break :blk if (denom == 0) 0 else -2 * c / denom;
        };
        const u = if (t > 0) @min(t, 1) else 0;
        return (s.a.x * u + s.b.x) * u + s.p0.x;
    }
    pub fn xRange(s: PathCurve, top: f32, bottom: f32) [2]f32 {
        const x0 = if (top <= s.p0.y) s.p0.x else s.xAtY(top);
        const x1 = if (bottom >= s.p1.y) s.p1.x else s.xAtY(bottom);
        return .{ @max(@min(x0, x1), s.minX()), @min(@max(x0, x1), s.maxX()) };
    }
};

/// GPU instance data. The curve range indexes PathTiles.curves().
pub const PathTile = extern struct {
    paint: u32 = 0,
    curve_start: u32,
    curve_count: u32,
    backdrop: i32,
    top_left: Vec align(8),
    bottom_right: Vec,
    reference: Vec,
    curves_top_left: Vec,
    curves_bottom_right: Vec,
};

comptime {
    // Keep the storage buffer strides and offsets identical across renderers.
    for (.{ Vec, PathCurve, PathTile }, .{ 8, 40, 56 }, .{ .{ 0, 4 }, .{ 0, 8, 16, 24, 32, 36 }, .{ 0, 4, 8, 12, 16, 24, 32, 40, 48 } }) |T, size, offsets| {
        if (@sizeOf(T) != size) @compileError("path shader stride mismatch");
        for (@typeInfo(T).@"struct".field_names, offsets) |name, offset| {
            if (@offsetOf(T, name) != offset) @compileError("path shader offset mismatch: " ++ name);
        }
    }
}

pub const BuildError = Allocator.Error || error{ NonFinitePoint, PathTooComplex };

/// Accumulates a closed chain, sharing every split endpoint bit for bit.
/// Any invalid point rejects the entire result, including prior contours.
pub const Outline = struct {
    allocator: Allocator,
    curves: std.ArrayList(PathCurve) = .empty,
    start: Vec = .{},
    current: Vec = .{},

    pub fn deinit(self: *Outline) void {
        self.curves.deinit(self.allocator);
    }
    pub fn moveTo(self: *Outline, to: Vec) BuildError!void {
        if (!to.isFinite()) return error.NonFinitePoint;
        try self.close();
        self.current = to;
        self.start = to;
    }
    pub fn lineTo(self: *Outline, to: Vec) BuildError!void {
        if (!to.isFinite()) return error.NonFinitePoint;
        if (!to.eql(self.current)) {
            try self.curves.append(self.allocator, .line(self.current, to));
            self.current = to;
        }
    }
    pub fn close(self: *Outline) BuildError!void {
        try self.lineTo(self.start);
    }
    pub fn push(self: *Outline, s: Segment) BuildError!void {
        switch (s.verb) {
            .move => try self.moveTo(s.to),
            .line => try self.lineTo(s.to),
            .quad => try self.curveTo(s.to, s.c1),
            .cubic => try self.cubicTo(s.to, s.c1, s.c2),
            .close => try self.close(),
        }
    }
    fn extremum(from: f32, ctrl: f32, to: f32) f32 {
        const div = from - 2 * ctrl + to;
        if (div != 0) {
            const t = (from - ctrl) / div;
            if (t > 0 and t < 1) return t;
        }
        return 1;
    }
    pub fn curveTo(self: *Outline, to: Vec, ctrl: Vec) BuildError!void {
        if (!to.isFinite() or !ctrl.isFinite()) return error.NonFinitePoint;
        const from = self.current;
        if (to.eql(from) and ctrl.eql(from)) return;
        const tx = extremum(from.x, ctrl.x, to.x);
        const ty = extremum(from.y, ctrl.y, to.y);
        var t0: f32 = 0;
        var p0 = from;
        for ([_]f32{ @min(tx, ty), @max(tx, ty), 1 }) |t| {
            if (t == t0) continue;
            const u = 1 - t;
            const p1 = if (t == 1) to else from.mul(u * u).add(ctrl.mul(2).mul(u).mul(t)).add(to.mul(t * t));
            if (!p0.eql(p1)) {
                const c = p0.add(ctrl.sub(from).lerp(to.sub(ctrl), t0).mul(t - t0));
                if (!p1.isFinite() or !c.isFinite()) return error.NonFinitePoint;
                try self.curves.append(self.allocator, .monotone(p0, c, p1));
            }
            p0 = p1;
            t0 = t;
        }
        self.current = to;
    }
    fn quadraticCount(err: f32) BuildError!usize {
        // Maximum error 0.25 logical pixels. The bound falls as n^-3.
        inline for (1..17) |n| if (err <= n * n * n * n * n * n) return n;
        if (!finite(err)) return 1;
        const count = @ceil(std.math.pow(f32, err, 1.0 / 6.0));
        if (count >= 4294967296.0) return 1;
        if (count > 1 << 24) return error.PathTooComplex; // Adjacent f32 parameters coincide.
        return @intFromFloat(count);
    }
    pub fn cubicTo(self: *Outline, to: Vec, c1: Vec, c2: Vec) BuildError!void {
        if (!to.isFinite() or !c1.isFinite() or !c2.isFinite()) return error.NonFinitePoint;
        const from = self.current;
        const delta = from.sub(c1.mul(3)).add(c2.mul(3)).sub(to);
        const n = try quadraticCount(delta.lenSq() / (432.0 * 0.25 * 0.25));
        if (n == 1) {
            const a = c1.mul(3).sub(from).mul(0.5);
            const b = c2.mul(3).sub(to).mul(0.5);
            return self.curveTo(to, a.add(b).mul(0.5));
        }
        const a = to.sub(from).add(c1.sub(c2).mul(3));
        const b = from.sub(c1.mul(2)).add(c2).mul(3);
        const c = c1.sub(from).mul(3);
        const h = 1 / @as(f32, @floatFromInt(n));
        var d0 = c;
        for (1..n + 1) |i| {
            const t = h * @as(f32, @floatFromInt(i));
            const p1 = if (i == n) to else from.add(c.add(b.add(a.mul(t)).mul(t)).mul(t));
            const d1 = if (i == n) to.sub(c2).mul(3) else c.add(b.mul(2).add(a.mul(3 * t)).mul(t));
            try self.curveTo(p1, self.current.lerp(p1, 0.5).add(d0.sub(d1).mul(h * 0.25)));
            d0 = d1;
        }
    }
};
