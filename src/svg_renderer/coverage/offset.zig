//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Adaptive stroke offsets from tiny-skia-path 0.12.0 src/stroker.rs
//! (SkStroke.cpp). Copyright 2008 The Android Open Source Project,
//! 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
const g = @import("geometry.zig");
const Point = g.Point;
const Curve = g.Curve;
const scale = g.scale;
const dot = g.dot;
const cross = g.cross;

fn distance2(a: Point, b: Point) f32 {
    return dot(a - b, a - b);
}
fn toLine(p: Point, a: Point, b: Point) f32 {
    const d = b - a;
    const t = dot(d, p - a) / dot(d, d);
    const projected = if (t >= 0 and t <= 1) scale(a, 1 - t) + scale(b, t) else a;
    return distance2(projected, p);
}

/// A flat curve can still double back. Split at its curvature extrema
/// before reducing it to lines so a reversal receives a round join.
pub fn linear(c: Curve) bool {
    const points = c.p[0 .. c.degree + 1];
    var a = points[0];
    var b = a;
    var maximum: f32 = -1;
    for (points, 0..) |p, i| {
        for (points[i + 1 ..]) |q| {
            const d = @reduce(.Max, @abs(q - p));
            if (d > maximum) {
                maximum = d;
                a = p;
                b = q;
            }
        }
    }
    const slop = maximum * maximum * @as(f32, if (c.degree == 2) 0.000005 else 0.00001);
    for (points) |p| {
        if (toLine(p, a, b) > slop) return false;
    }
    return true;
}

const Ray = struct {
    center: Point,
    edge: Point,
    tangent: Point,
};

const Fit = union(enum) { split, line: bool, quad: Point };

const Offset = struct {
    curve: Curve,
    radius: f32,
    side: f32,
    tolerance: f32,
    output: *g.Path,
    found_tangents: bool = false,

    fn ray(self: Offset, t: f32) Ray {
        const c = self.curve;
        const center = c.eval(t);
        var d = c.tangent(t);
        if (g.equal(d, g.zero) and c.degree == 3) {
            if (t <= g.epsilon) {
                d = c.p[2] - c.p[0];
            } else if (1 - t <= g.epsilon) {
                d = c.p[3] - c.p[1];
            } else {
                const left = c.split(t)[0];
                d = left.p[3] - left.p[2];
                if (g.equal(d, g.zero)) d = left.p[3] - left.p[1];
            }
        }
        if (g.equal(d, g.zero)) d = c.end() - c.p[0];
        const tangent = g.withLength(d, self.radius) orelse Point{ self.radius, 0 };
        const edge = center + scale(g.perp(tangent), self.side);
        return .{ .center = center, .edge = edge, .tangent = edge + tangent };
    }

    fn intersect(self: Offset, a: Ray, b: Ray) Fit {
        const u = a.tangent - a.edge;
        const v = b.tangent - b.edge;
        const denom = cross(u, v);
        if (denom == 0 or !std.math.isFinite(denom)) return .{ .line = dot(u, v) < 0 };
        const x = cross(v, a.edge - b.edge);
        const y = cross(u, a.edge - b.edge);
        if ((x >= 0) == (y >= 0)) {
            const d1 = toLine(a.edge, b.edge, b.tangent);
            const d2 = toLine(b.edge, a.edge, a.tangent);
            return if (@max(d1, d2) <= self.tolerance * self.tolerance) .{ .line = false } else .split;
        }
        const t = x / denom;
        if (!(t > t - 1)) return .{ .line = dot(u, v) < 0 };
        return .{ .quad = scale(a.edge, 1 - t) + scale(a.tangent, t) };
    }

    fn closeEnough(self: Offset, q: Curve, m: Ray) bool {
        var small = q.p[1] - q.p[0];
        var large = q.p[1] - q.p[2];
        if (dot(small, small) > dot(large, large)) std.mem.swap(Point, &small, &large);
        if (g.withLength(small, dot(large, large))) |v| {
            if (dot(v, large) > 0) return false;
        }
        const tol = self.tolerance;
        if (distance2(q.eval(0.5), m.edge) <= tol * tol) return true;
        const margin: Point = @splat(tol);
        if (@reduce(.Or, m.edge + margin < @min(q.p[0], @min(q.p[1], q.p[2])))) return false;
        if (@reduce(.Or, m.edge - margin > @max(q.p[0], @max(q.p[1], q.p[2])))) return false;
        const v = m.center - m.edge;
        const a = cross(v, q.p[0] - m.edge);
        const b = cross(v, q.p[1] - m.edge);
        const d = cross(v, q.p[2] - m.edge);
        const roots = g.Roots.quadratic(d + (a - 2 * b), 2 * (b - a), a);
        if (roots.len != 1) return false;
        const t = roots.values[0];
        const limit = tol * (1 - @abs(t - 0.5) * 2);
        return distance2(q.eval(t), m.edge) <= limit * limit;
    }

    fn fit(self: *Offset, start: f32, end: f32, a: Ray, b: Ray, depth: u8) g.Error!void {
        const mid = (start + end) * 0.5;
        const m = self.ray(mid);
        const result = self.intersect(a, b);
        const cubic = self.curve.degree == 3;
        if (cubic and !self.found_tangents) {
            if (result == .quad) {
                self.found_tangents = true;
            } else {
                const limit = self.tolerance * self.tolerance;
                if ((result == .line or distance2(a.edge, b.edge) <= limit) and
                    toLine(m.edge, a.edge, b.edge) < limit) return self.output.lineTo(b.edge);
            }
        }
        if (!cubic or self.found_tangents) switch (result) {
            .quad => |ctrl| {
                if (self.closeEnough(.quad(a.edge, ctrl, b.edge), m)) return self.output.quadTo(ctrl, b.edge);
            },
            .line => |opposite| if (!cubic or !opposite) return self.output.lineTo(b.edge),
            .split => {},
        };
        const limit: u8 = if (!cubic) 33 else if (self.found_tangents) 78 else 15;
        if (!g.finite(b.edge) or depth >= limit) return error.UnsupportedPath;
        const left = (start + mid) * 0.5;
        if (left <= start or left >= mid) return self.output.lineTo(b.edge);
        try self.fit(start, mid, a, m, depth + 1);
        const right = (mid + end) * 0.5;
        if (right <= mid or right >= end) return self.output.lineTo(b.edge);
        try self.fit(mid, end, m, b, depth + 1);
    }
};

/// Fit one side at a time. Once the first usable tangent intersection is
/// found, the remaining halves of that interval use the stricter test.
pub fn append(path: *g.Path, curve: Curve, radius: f32, side: f32, tolerance: f32) g.Error!void {
    var state = Offset{ .curve = curve, .radius = radius, .side = side, .tolerance = tolerance, .output = path };
    const roots = curve.inflections();
    var start: f32 = 0;
    for (0..roots.len + 1) |i| {
        const end = if (i == roots.len) 1 else roots.values[i];
        state.found_tangents = false;
        try state.fit(start, end, state.ray(start), state.ray(end), 0);
        start = end;
    }
}
