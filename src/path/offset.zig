//! Zig rewrite under Apache-2.0 of the stroke expansion used by
//! crates/gpui/src/path.rs. Follows tiny-skia-path 0.12.0's tangent
//! intersection and error tests (BSD notice in stroke.zig).
const std = @import("std");
const curve = @import("curve.zig");
const Vec = curve.Vec;
const Edge = @import("dash.zig").Edge;
const math = std.math;
const Allocator = std.mem.Allocator;
const List = std.ArrayList(curve.Segment);
pub const nearly_zero: f32 = 1.0 / 4096.0;
const tolerance: f32 = 0.25 / 2.0;
const tolerance_sq = tolerance * tolerance;

pub fn withLength(v: Vec, length: f32) ?Vec {
    const x: f64 = v.x;
    const y: f64 = v.y;
    const mag = @sqrt(x * x + y * y);
    if (mag == 0) return null;
    const result = v.mul(@floatCast(@as(f64, length) / mag));
    if (!result.isFinite() or result.eql(.{})) return null;
    return result;
}

const Roots = struct {
    data: [3]f32 = undefined,
    len: usize = 0,

    fn add(self: *Roots, t: f32) void {
        if (!(0 < t and t < 1)) return;
        var i: usize = 0;
        while (i < self.len and self.data[i] < t) i += 1;
        if (i < self.len and self.data[i] == t) return;
        var end = self.len;
        while (end > i) : (end -= 1) self.data[end] = self.data[end - 1];
        self.data[i] = t;
        self.len += 1;
    }
    pub fn items(self: *const Roots) []const f32 {
        return self.data[0..self.len];
    }
};

fn quadRoots(a: f32, b: f32, c: f32) Roots {
    var result: Roots = .{};
    if (a == 0) {
        if (b != 0) result.add(-c / b);
        return result;
    }
    const d = @as(f64, b) * b - 4 * @as(f64, a) * c;
    if (!(d >= 0)) return result;
    const r: f32 = @floatCast(@sqrt(d));
    const q = -(b + if (b < 0) -r else r) * 0.5;
    result.add(q / a);
    if (q != 0) result.add(c / q);
    return result;
}

fn cubicRoots(leading: f32, x: f32, y: f32, z: f32) Roots {
    if (@abs(leading) <= nearly_zero) return quadRoots(x, y, z);
    const inv = 1 / leading;
    const a = x * inv;
    const b = y * inv;
    const c = z * inv;
    const q = (a * a - 3 * b) / 9;
    const r = (2 * a * a * a - 9 * a * b + 27 * c) / 54;
    const disc = r * r - q * q * q;
    var result: Roots = .{};
    if (disc < 0) {
        const theta = math.acos(math.clamp(r / @sqrt(q * q * q), -1, 1));
        for ([_]f32{ 0, math.tau, -math.tau }) |phase| result.add(-2 * @sqrt(q) * @cos((theta + phase) / 3) - a / 3);
    } else {
        var u = math.pow(f32, @abs(r) + @sqrt(disc), 0.3333333);
        if (r > 0) u = -u;
        if (u != 0) u += q / u;
        result.add(u - a / 3);
    }
    return result;
}

const Derivative = struct {
    a: Vec,
    b: Vec,
    c: Vec,

    fn init(e: Edge) Derivative {
        return .{
            .a = e.s.c1.sub(e.from),
            .b = e.s.c2.sub(e.s.c1.mul(2)).add(e.from),
            .c = e.s.to.add(e.s.c1.sub(e.s.c2).mul(3)).sub(e.from),
        };
    }
    fn at(d: Derivative, t: f32) Vec {
        return d.c.mul(t).add(d.b.mul(2)).mul(t).add(d.a);
    }
};

/// A cubic changes turning direction where its first and second derivatives
/// are parallel. Fit each uninterrupted range independently.
fn inflections(e: Edge) Roots {
    if (e.s.verb != .cubic) return .{};
    const d = Derivative.init(e);
    return quadRoots(d.b.cross(d.c), d.a.cross(d.c), d.a.cross(d.b));
}
pub fn curvature(e: Edge) Roots {
    if (e.s.verb == .quad) {
        const a = e.s.c1.sub(e.from);
        const b = e.from.sub(e.s.c1).sub(e.s.c1).add(e.s.to);
        var roots: Roots = .{};
        if (b.lenSq() > 0) roots.add(-a.dot(b) / b.lenSq());
        return roots;
    }
    const d = Derivative.init(e);
    const x = 2 * d.b.x * d.b.x + d.c.x * d.a.x;
    const y = 2 * d.b.y * d.b.y + d.c.y * d.a.y;
    return cubicRoots(d.c.lenSq(), d.b.mul(3).dot(d.c), x + y, d.a.dot(d.b));
}

/// A genuine interior cusp needs a circular patch at the turning point.
pub fn cusp(e: Edge) ?Vec {
    if (e.s.verb != .cubic) return null;
    const ab = e.s.c1.sub(e.from);
    const cd = e.s.to.sub(e.s.c2);
    if (ab.cross(e.s.c2.sub(e.from)) * ab.cross(e.s.to.sub(e.from)) >= 0 or
        cd.cross(e.from.sub(e.s.c2)) * cd.cross(e.s.c1.sub(e.s.c2)) >= 0) return null;
    const limit = (ab.lenSq() + e.s.c2.sub(e.s.c1).lenSq() + cd.lenSq()) * 1e-8;
    const roots = curvature(e);
    const d = Derivative.init(e);
    for (roots.items()) |t| if (d.at(t).lenSq() < limit) return e.at(t);
    return null;
}

fn distanceSq(p: Vec, a: Vec, b: Vec) f32 {
    const v = b.sub(a);
    const t = v.dot(p.sub(a)) / v.lenSq();
    if (t >= 0 and t <= 1) return a.lerp(b, t).sub(p).lenSq();
    return p.sub(a).lenSq();
}

/// Use the two most distant control points as the baseline, so reversals
/// and coincident endpoints also reduce correctly.
pub fn linear(e: Edge) bool {
    const s = e.s;
    const points = [_]Vec{ e.from, s.c1, if (s.verb == .quad) s.to else s.c2, s.to };
    const n: usize = if (s.verb == .quad) 3 else 4;
    var a: usize = 0;
    var b: usize = 1;
    var extent: f32 = -1;
    for (0..n - 1) |i| {
        for (i + 1..n) |j| {
            const delta = points[i].sub(points[j]);
            const size = @max(@abs(delta.x), @abs(delta.y));
            if (size > extent) {
                extent = size;
                a = i;
                b = j;
            }
        }
    }
    const slop = extent * extent * @as(f32, if (n == 3) 0.000005 else 0.00001);
    for (points[0..n], 0..) |p, i| {
        if (i != a and i != b and !(distanceSq(p, points[a], points[b]) <= slop)) return false;
    }
    return true;
}

fn tangent(e: Edge, t: f32) Vec {
    const s = e.s;
    const a = s.c1.sub(e.from);
    if (s.verb == .quad) {
        const v = s.to.sub(s.c1).sub(a).mul(t).add(a).mul(2);
        return if (v.eql(.{})) s.to.sub(e.from) else v;
    }
    var v = Derivative.init(e).at(t);
    if (v.eql(.{}) or (t == 1 and s.c2.eql(s.to))) {
        if (t <= nearly_zero) {
            v = s.c2.sub(e.from);
        } else if (1 - t <= nearly_zero) {
            v = s.to.sub(s.c1);
        } else {
            const left = e.split(t)[0];
            v = left.s.to.sub(left.s.c2);
            if (v.eql(.{})) v = left.s.to.sub(left.s.c1);
        }
    }
    return if (v.eql(.{})) s.to.sub(e.from) else v;
}

const Ray = struct {
    base: Vec,
    p: Vec,
    tip: Vec,

    fn at(e: Edge, t: f32, radius: f32) Ray {
        const base = e.at(t);
        const v = withLength(tangent(e, t), @abs(radius)) orelse Vec.init(@abs(radius), 0);
        const p = if (radius > 0) base.add(v.normal()) else base.sub(v.normal());
        return .{ .base = base, .p = p, .tip = p.add(v) };
    }
};
const Intersection = union(enum) { line: bool, split, quad: Vec };
fn intersect(start: Ray, end: Ray) Intersection {
    const u = start.tip.sub(start.p);
    const v = end.tip.sub(end.p);
    const denom = u.cross(v);
    if (denom == 0 or !math.isFinite(denom)) return .{ .line = u.dot(v) < 0 };
    const delta = start.p.sub(end.p);
    const num = v.cross(delta);
    if ((num >= 0) == (u.cross(delta) >= 0)) {
        if (@max(distanceSq(start.p, end.p, end.tip), distanceSq(end.p, start.p, start.tip)) <= tolerance_sq) return .{ .line = false };
        return .split;
    }
    const t = num / denom;
    if (!(t > t - 1)) return .{ .line = u.dot(v) < 0 };
    return .{ .quad = start.p.lerp(start.tip, t) };
}

/// Accept the tangent fit if its midpoint or its intersection with the
/// midpoint normal is close enough. Tighten tolerance near the endpoints.
fn closeEnough(a: Vec, b: Vec, c: Vec, mid: Ray) bool {
    // Normalize the shorter leg before testing the angle, as done by the
    // upstream fitter when one end of a quadratic nearly collapses.
    var short = b.sub(a);
    var long = b.sub(c);
    if (short.lenSq() > long.lenSq()) std.mem.swap(Vec, &short, &long);
    if (withLength(short, long.lenSq())) |v| {
        if (v.dot(long) > 0) return false;
    }
    const q = Edge{ .from = a, .s = .quad(b, c) };
    if (q.at(0.5).sub(mid.p).lenSq() <= tolerance_sq) return true;
    if (mid.p.x + tolerance < @min(a.x, b.x, c.x) or mid.p.x - tolerance > @max(a.x, b.x, c.x) or
        mid.p.y + tolerance < @min(a.y, b.y, c.y) or mid.p.y - tolerance > @max(a.y, b.y, c.y)) return false;
    const ray = mid.base.sub(mid.p);
    const x = ray.cross(a.sub(mid.p));
    const y = ray.cross(b.sub(mid.p));
    const z = ray.cross(c.sub(mid.p));
    const roots = quadRoots(z + (x - 2 * y), 2 * (y - x), x);
    if (roots.len != 1) return false;
    const t = roots.data[0];
    const limit = tolerance * (1 - @abs(t - 0.5) * 2);
    return q.at(t).sub(mid.p).lenSq() <= limit * limit;
}

const Fit = struct {
    allocator: Allocator,
    out: *List,
    edge: Edge,
    radius: f32,
    found_tangents: bool = false,

    fn range(self: *Fit, lo: f32, hi: f32, start: Ray, end: Ray, depth: usize) curve.BuildError!void {
        if (!start.p.isFinite() or !end.p.isFinite()) return error.NonFinitePoint;
        const cubic = self.edge.s.verb == .cubic;
        const t = (lo + hi) * 0.5;
        const mid = Ray.at(self.edge, t, self.radius);
        const hit = intersect(start, end);
        if (cubic and !self.found_tangents) {
            if (hit == .quad) {
                self.found_tangents = true;
            } else if ((hit == .line or start.p.sub(end.p).lenSq() <= tolerance_sq) and distanceSq(mid.p, start.p, end.p) < tolerance_sq) {
                return self.out.append(self.allocator, .line(end.p));
            }
        }
        switch (hit) {
            .quad => |ctrl| if (closeEnough(start.p, ctrl, end.p, mid)) return self.out.append(self.allocator, .quad(ctrl, end.p)),
            .line => |opposite| if (!cubic or (self.found_tangents and !opposite)) return self.out.append(self.allocator, .line(end.p)),
            .split => {},
        }
        const limit: usize = if (!cubic) 33 else if (self.found_tangents) 78 else 15;
        if (t <= lo or t >= hi or depth >= limit) return self.out.append(self.allocator, .line(end.p));
        try self.range(lo, t, start, mid, depth + 1);
        try self.range(t, hi, mid, end, depth + 1);
    }
};

pub fn append(allocator: Allocator, out: *List, e: Edge, radius: f32) curve.BuildError!void {
    const roots = inflections(e);
    var start: f32 = 0;
    for (0..roots.len + 1) |i| {
        const end = if (i == roots.len) 1 else roots.data[i];
        var fit = Fit{ .allocator = allocator, .out = out, .edge = e, .radius = radius };
        try fit.range(start, end, Ray.at(e, start, radius), Ray.at(e, end, radius), 0);
        start = end;
    }
}
