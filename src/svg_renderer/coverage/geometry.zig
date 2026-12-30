//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Geometry adapted from tiny-skia-path 0.12.0 src/{lib,path_geometry,
//! path_builder}.rs and tiny-skia 0.12.0 src/path_geometry.rs.
//! Copyright 2006 The Android Open Source Project, 2011 Google Inc.,
//! 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
pub const Point = @Vector(2, f32);
pub const zero: Point = @splat(0);
pub const epsilon: f32 = 1.0 / 4096.0;
pub const weight: f32 = 0.707106781;
pub const Error = std.mem.Allocator.Error || error{UnsupportedPath};

pub fn scale(p: Point, factor: f32) Point {
    return p * @as(Point, @splat(factor));
}
pub fn dot(a: Point, b: Point) f32 {
    const v = a * b;
    return v[0] + v[1];
}
pub fn cross(a: Point, b: Point) f32 {
    return a[0] * b[1] - a[1] * b[0];
}
pub fn perp(p: Point) Point {
    return .{ p[1], -p[0] };
}
pub fn equal(a: Point, b: Point) bool {
    return @reduce(.And, a == b);
}
pub fn finite(p: Point) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]);
}
pub fn length(p: Point) f32 {
    const n = dot(p, p);
    if (std.math.isFinite(n)) return @sqrt(n);
    return @floatCast(magnitude(p));
}
fn magnitude(p: Point) f64 {
    const x: f64 = p[0];
    const y: f64 = p[1];
    return @sqrt(x * x + y * y);
}
/// tiny-skia normalizes in double precision but rounds the scale before
/// multiplying. This affects which side of an edge a sample lands on.
pub fn withLength(p: Point, len: f32) ?Point {
    const v = scale(p, @floatCast(@as(f64, len) / magnitude(p)));
    return if (finite(v) and !equal(v, zero)) v else null;
}
pub fn lerp(a: Point, b: Point, t: f32) Point {
    return a + scale(b - a, t);
}

pub const Matrix = struct {
    x: Point = .{ 1, 0 },
    y: Point = .{ 0, 1 },
    translation: Point = zero,

    pub fn map(m: Matrix, p: Point) Point {
        return scale(m.x, p[0]) + scale(m.y, p[1]) + m.translation;
    }

    pub fn resolution(m: Matrix) f32 {
        const s = @max(length(.{ m.x[0], m.y[0] }), length(.{ m.x[1], m.y[1] }));
        return if (s > 0 and std.math.isFinite(s)) s else 1;
    }
};

/// Sorted, unique, open-interval roots. Endpoints are already path vertices.
pub const Roots = struct {
    values: [3]f32 = undefined,
    len: usize = 0,

    fn add(self: *Roots, t: f32) void {
        if (!(t > 0 and t < 1)) return;
        var i: usize = 0;
        while (i < self.len and self.values[i] < t) : (i += 1) {}
        if (i < self.len and self.values[i] == t) return;
        var j = self.len;
        while (j > i) : (j -= 1) self.values[j] = self.values[j - 1];
        self.values[i] = t;
        self.len += 1;
    }

    pub fn quadratic(a: f32, b: f32, c: f32) Roots {
        var roots: Roots = .{};
        if (a == 0) {
            roots.add(-c / b);
            return roots;
        }
        const disc = @as(f64, b) * b - 4 * @as(f64, a) * c;
        if (disc < 0) return roots;
        const r: f32 = @floatCast(@sqrt(disc));
        if (!std.math.isFinite(r)) return roots;
        const q = -0.5 * (if (b < 0) b - r else b + r);
        roots.add(q / a);
        roots.add(c / q);
        return roots;
    }
};

/// A degree-zero entry starts a contour. A closing edge carries the close
/// verb separately so that stroking can distinguish a join from two caps.
pub const Curve = struct {
    p: [4]Point,
    degree: u8,
    close: bool = false,

    pub fn line(a: Point, b: Point) Curve {
        return .{ .degree = 1, .p = .{ a, b, zero, zero } };
    }
    pub fn quad(a: Point, b: Point, c: Point) Curve {
        return .{ .degree = 2, .p = .{ a, b, c, zero } };
    }
    pub fn cubic(a: Point, b: Point, c: Point, d: Point) Curve {
        return .{ .degree = 3, .p = .{ a, b, c, d } };
    }
    pub fn end(self: Curve) Point {
        return self.p[self.degree];
    }
    pub fn reversed(self: Curve) Curve {
        var c = self;
        std.mem.reverse(Point, c.p[0 .. c.degree + 1]);
        return c;
    }
    pub fn eval(self: Curve, t: f32) Point {
        const p = self.p;
        const b = p[1] - p[0];
        if (self.degree == 1) return p[0] + scale(b, t);
        const a = p[2] - scale(p[1], 2) + p[0];
        if (self.degree == 2) return scale(scale(a, t) + scale(b, 2), t) + p[0];
        const c = p[3] + scale(p[1] - p[2], 3) - p[0];
        return scale(scale(scale(c, t) + scale(a, 3), t) + scale(b, 3), t) + p[0];
    }
    pub fn tangent(self: Curve, t: f32) Point {
        const p = self.p;
        const b = p[1] - p[0];
        if (self.degree == 1) return b;
        if ((t == 0 and equal(p[0], p[1])) or (t == 1 and equal(self.end(), p[self.degree - 1]))) {
            const v = if (t == 0) p[2] - p[0] else self.end() - p[self.degree - 2];
            return if (equal(v, zero)) self.end() - p[0] else v;
        }
        if (self.degree == 2) return scale(scale(p[2] - p[1] - b, t) + b, 2);
        const a = p[2] - scale(p[1], 2) + p[0];
        const c = p[3] + scale(p[1] - p[2], 3) - p[0];
        return scale(scale(c, t) + scale(a, 2), t) + b;
    }
    pub fn split(self: Curve, t: f32) [2]Curve {
        var left = self;
        var right = self;
        var row = self.p;
        for (1..self.degree + 1) |i| {
            for (0..self.degree + 1 - i) |j| row[j] = lerp(row[j], row[j + 1], t);
            left.p[i] = row[0];
            right.p[self.degree - i] = row[self.degree - i];
        }
        return .{ left, right };
    }
    pub fn extrema(self: Curve, comptime axis: usize) Roots {
        const a = self.p[0][axis];
        const b = self.p[1][axis];
        const c = self.p[2][axis];
        if (self.degree == 2) return Roots.quadratic(0, a - b - b + c, b - a);
        const d = self.p[3][axis];
        return Roots.quadratic(d - a + 3 * (b - c), 2 * (a - b - b + c), b - a);
    }
    pub fn inflections(self: Curve) Roots {
        if (self.degree != 3) return .{};
        const a = self.p[1] - self.p[0];
        const b = self.p[2] - scale(self.p[1], 2) + self.p[0];
        const c = self.p[3] + scale(self.p[1] - self.p[2], 3) - self.p[0];
        return Roots.quadratic(cross(b, c), cross(a, c), cross(a, b));
    }

    /// Zeros of the first derivative dotted with the second derivative.
    pub fn curvature(self: Curve) Roots {
        const a = self.p[1] - self.p[0];
        const b = self.p[2] - scale(self.p[1], 2) + self.p[0];
        if (self.degree == 2) return Roots.quadratic(0, dot(b, b), dot(a, b));
        const c = self.p[3] + scale(self.p[1] - self.p[2], 3) - self.p[0];
        const cc = dot(c, c);
        const bc = dot(scale(b, 3), c);
        const tmp = scale(b, 2) * b + c * a;
        const bb = tmp[0] + tmp[1];
        const ab = dot(a, b);
        if (cc <= epsilon) return Roots.quadratic(bc, bb, ab);
        const inv = 1 / cc;
        const x = bc * inv;
        const y = bb * inv;
        const z = ab * inv;
        const q = (x * x - 3 * y) / 9;
        const r = (2 * x * x * x - 9 * x * y + 27 * z) / 54;
        const disc = r * r - q * q * q;
        var roots: Roots = .{};
        if (disc < 0) {
            const theta = std.math.acos(std.math.clamp(r / @sqrt(q * q * q), -1, 1));
            inline for (.{ 0, 2 * std.math.pi, -2 * std.math.pi }) |delta| {
                roots.add(-2 * @sqrt(q) * @cos((theta + delta) / 3) - x / 3);
            }
        } else {
            var v = std.math.pow(f32, @abs(r) + @sqrt(disc), 0.3333333);
            if (r > 0) v = -v;
            if (v != 0) v += q / v;
            roots.add(v - x / 3);
        }
        return roots;
    }

    pub fn cusp(self: Curve) ?Point {
        const p = self.p;
        if (self.degree != 3 or equal(p[0], p[1]) or equal(p[2], p[3])) return null;
        inline for (.{ 0, 2 }) |i| {
            const v = p[i + 1] - p[i];
            if (cross(v, p[2 - i] - p[i]) * cross(v, p[3 - i] - p[i]) >= 0) return null;
        }
        var limit: f32 = 0;
        for (1..4) |i| limit += dot(p[i] - p[i - 1], p[i] - p[i - 1]);
        const roots = self.curvature();
        for (roots.values[0..roots.len]) |t| {
            const v = self.tangent(t);
            if (dot(v, v) < limit * 1e-8) return self.eval(t);
        }
        return null;
    }
};

pub const Path = struct {
    allocator: std.mem.Allocator,
    curves: std.ArrayList(Curve) = .empty,
    start: Point = zero,

    pub fn init(allocator: std.mem.Allocator) Path {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Path) void {
        self.curves.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn last(self: *const Path) Point {
        return self.curves.items[self.curves.items.len - 1].end();
    }
    pub fn replaceLast(self: *Path, p: Point) void {
        const c = &self.curves.items[self.curves.items.len - 1];
        c.p[c.degree] = p;
    }
    pub fn moveTo(self: *Path, p: Point) Error!void {
        self.start = p;
        try self.append(.{ .degree = 0, .p = .{ p, zero, zero, zero } });
    }
    pub fn lineTo(self: *Path, p: Point) Error!void {
        try self.append(.line(self.last(), p));
    }
    pub fn quadTo(self: *Path, b: Point, c: Point) Error!void {
        try self.append(.quad(self.last(), b, c));
    }
    pub fn close(self: *Path) Error!void {
        var edge = Curve.line(self.last(), self.start);
        edge.close = true;
        try self.append(edge);
    }
    pub fn append(self: *Path, c: Curve) Error!void {
        // Bound amplification from dash and stroke subdivision independently
        // of the SVG walk's input node budget.
        if (self.curves.items.len >= 1 << 22) return error.UnsupportedPath;
        try self.curves.append(self.allocator, c);
    }
    pub fn transform(self: *Path, matrix: Matrix) Error!void {
        for (self.curves.items) |*c| {
            for (c.p[0 .. c.degree + 1]) |*p| {
                p.* = matrix.map(p.*);
                if (!finite(p.*)) return error.UnsupportedPath;
            }
        }
    }

    pub fn conicTo(self: *Path, b: Point, c: Point, w: f32) Error!void {
        if (!(w > 0)) return self.lineTo(c);
        if (w == 1) return self.quadTo(b, c);
        const a = self.last();
        const k = (w - 1) / (4 * (2 + (w - 1)));
        var err = length(scale(a - scale(b, 2) + c, k));
        var level: u8 = 0;
        while (err > 0.25 and level < 4) : (level += 1) err *= 0.25;
        try self.subdivide(a, b, c, w, @max(level, 1));
    }

    fn subdivide(self: *Path, a: Point, b: Point, c: Point, w: f32, level: u8) Error!void {
        if (level == 0) return self.quadTo(b, c);
        const s = 1 / (1 + w);
        const wb = scale(b, w);
        var mid = scale(scale(a + scale(wb, 2) + c, s), 0.5);
        var left = scale(a + wb, s);
        var right = scale(wb + c, s);
        if (between(a[1], b[1], c[1])) {
            mid[1] = std.math.clamp(mid[1], @min(a[1], c[1]), @max(a[1], c[1]));
            if (!between(a[1], left[1], mid[1])) left[1] = a[1];
            if (!between(mid[1], right[1], c[1])) right[1] = c[1];
        }
        const half_w = @sqrt(0.5 + w * 0.5);
        try self.subdivide(a, left, mid, half_w, level - 1);
        try self.subdivide(mid, right, c, half_w, level - 1);
    }
};

pub fn between(a: f32, b: f32, c: f32) bool {
    return (a - b) * (c - b) <= 0;
}

test "extrema exclude endpoints and preserve double roots once" {
    const t = std.testing;
    const c = Curve.quad(.{ 0, 0 }, .{ 2, 4 }, .{ 4, 0 });
    try t.expectEqual(@as(usize, 0), c.extrema(0).len);
    const y = c.extrema(1);
    try t.expectEqual(@as(usize, 1), y.len);
    const halves = c.split(y.values[0]);
    try t.expect(equal(halves[0].end(), .{ 2, 2 }));
    try t.expect(equal(halves[1].p[0], halves[0].end()));
    try t.expectEqual(@as(usize, 1), Roots.quadratic(4, -4, 1).len);
}
