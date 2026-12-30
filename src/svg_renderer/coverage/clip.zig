//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Monotone splitting and clipping adapted from tiny-skia 0.12.0
//! src/{edge_builder,edge_clipper,line_clipper,path_geometry,path64/cubic64}.rs.
//! Copyright 2006, 2009 The Android Open Source Project, 2011, 2012 Google Inc.,
//! 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
const g = @import("geometry.zig");
const Curve = g.Curve;
const Point = g.Point;

/// Preserve winding outside either vertical boundary by projecting the
/// discarded intervals onto the boundary. Y clipping needs no such edges.
pub fn add(builder: anytype, source: Curve, size: Point, needs_clip: bool) g.Error!void {
    if (source.degree == 1) {
        if (!needs_clip) return builder.push(source);
        return clipLine(builder, source, size);
    }
    if (needs_clip and source.degree == 3) {
        for (source.p) |p| {
            if (@reduce(.Max, @abs(p)) > 4194304) return clipLine(builder, .line(source.p[0], source.end()), size);
        }
    }
    var ys: [3]Curve = undefined;
    for (monotone(source, 1, &ys)) |y| {
        if (!needs_clip) {
            try builder.push(y);
        } else {
            var xs: [3]Curve = undefined;
            for (monotone(y, 0, &xs)) |x| try clipMonotone(builder, x, size);
        }
    }
}

fn monotone(source: Curve, comptime axis: usize, out: *[3]Curve) []const Curve {
    const roots = source.extrema(axis);
    var rest = source;
    var last: f32 = 0;
    var n: usize = 0;
    for (roots.values[0..roots.len]) |t| {
        const rel = (t - last) / (1 - last);
        if (!(rel > 0 and rel < 1)) break;
        const halves = rest.split(rel);
        out[n] = halves[0];
        rest = halves[1];
        last = t;
        n += 1;
    }
    out[n] = rest;
    for (0..n) |i| {
        const v = out[i].end()[axis];
        out[i].p[source.degree - 1][axis] = v;
        out[i + 1].p[1][axis] = v;
    }
    if (source.degree == 2 and n == 0) {
        const a = source.p[0][axis];
        const b = source.p[1][axis];
        const c = source.p[2][axis];
        if (!g.between(a, b, c)) out[0].p[1][axis] = if (@abs(a - b) < @abs(b - c)) a else c;
    }
    return out[0 .. n + 1];
}

/// tiny-skia first solves the cubic in double precision, then checks the
/// candidate in Bernstein form. On an inexact hit it searches along the
/// curve, and finally uses the quarter-pixel f32 search below. Merely
/// finding the most accurate intersection changes fixed-point scan edges.
fn preciseIntercept(c: Curve, comptime axis: usize, target: f32) ?f64 {
    const p: f64 = c.p[0][axis];
    const q: f64 = c.p[1][axis];
    const r: f64 = c.p[2][axis];
    const s: f64 = c.p[3][axis];
    const a = s - (p - 3 * q + 3 * r);
    const b = 3 * r + (3 * p - 6 * q);
    const cc = 3 * q - 3 * p;
    const d = p - target;
    const eps = std.math.floatEps(f64);
    var ts: [3]f64 = @splat(-1);
    if (@abs(a) < eps) {
        if (b == 0) {
            if (cc == 0) return null;
            ts[0] = -d / cc;
        } else {
            const delta = cc * cc - 4 * b * d;
            if (delta < 0) return null;
            const root = -0.5 * (cc + std.math.copysign(@sqrt(delta), cc));
            ts[0] = root / b;
            if (root != 0) ts[1] = d / root;
        }
    } else {
        const inv = 1 / a;
        const u = b * inv;
        const v = cc * inv;
        const w = d * inv;
        const u_squared = u * u;
        const h = (u_squared - 3 * v) / 9;
        const k = (2 * u_squared * u - 9 * u * v + 27 * w) / 54;
        const h3 = h * h * h;
        const delta = k * k - h3;
        if (delta < 0) {
            const angle = std.math.acos(std.math.clamp(k / @sqrt(h3), -1, 1));
            const factor = -2 * @sqrt(h);
            for (&ts, [_]f64{ 0, 2 * std.math.pi, -2 * std.math.pi }) |*t, offset| {
                t.* = factor * @cos((angle + offset) / 3) - u / 3;
            }
        } else {
            const value = @abs(k) + @sqrt(delta);
            var base: f64 = 0;
            // Halley's iteration, with the same starting exponent as path64.
            if (value >= 0x1p-69 and std.math.isFinite(value)) {
                const bits: u64 = @bitCast(value);
                base = @bitCast(((bits >> 32) / 3 + 715094163) << 32);
                for (0..3) |_| {
                    const b3 = base * base * base;
                    base = base * (b3 + value + value) / (b3 + b3 + value);
                }
            }
            if (k > 0) base = -base;
            if (base != 0) base += h / base;
            ts[0] = base - u / 3;
        }
    }
    for (ts) |t| {
        if (!(t >= 0 and t <= 1)) continue;
        const z = 1 - t;
        const v = (z * z * z) * p + (3 * (z * z) * t) * q + (3 * z * (t * t)) * r + (t * t * t) * s;
        if (@abs(v - target) < eps) return t;
        break;
    }
    // path64's directional progress check stops when both coordinates
    // of a backward step fall below half an f32 epsilon of the last point.
    const other = 1 - axis;
    if (c.p[0][other] <= c.p[3][other]) return null;
    var t: f64 = 0.5;
    var step: f64 = 0.25;
    for (0..56) |_| {
        const z = 1 - t;
        const v = (z * z * z) * p + (3 * (z * z) * t) * q + (3 * z * (t * t)) * r + (t * t * t) * s;
        if (@abs(v - target) < eps) return t;
        if (step * 3 * (c.p[0][other] - c.p[3][other]) < 0x1p-24) break;
        t += if (v < target) step else -step;
        step *= 0.5;
    }
    return null;
}

fn nearestIntercept(c: Curve, comptime axis: usize, target: f32) f32 {
    const p = c.p[0][axis];
    const q = c.p[1][axis];
    const r = c.p[2][axis];
    const a = c.p[3][axis] + 3 * (q - r) - p;
    const b = 3 * (r - q - q + p);
    const d = 3 * (q - p);
    const bound = target - p;
    var best: f32 = 0.5;
    var distance = std.math.floatMax(f32);
    var t = best;
    var step: f32 = 0.25;
    while (true) {
        const v = ((a * t + b) * t + d) * t;
        const delta = @abs(v - bound);
        if (delta < distance) {
            best = t;
            distance = delta;
        }
        const next = if (v < bound) t + step else t - step;
        if (distance <= 0.25 or next == t) break;
        t = next;
        step *= 0.5;
    }
    return best;
}

/// Intersect an increasing coordinate, then snap the cut to the clip.
fn cut(c: Curve, comptime axis: usize, target: f32, keep_end: bool) Curve {
    const n = c.degree;
    const index: usize = if (keep_end) 0 else n;
    const a = c.p[0][axis];
    const b = c.p[1][axis];
    const d = c.p[2][axis];
    var result = if (n == 2) blk: {
        const roots = g.Roots.quadratic(a - b - b + d, 2 * (b - a), a - target);
        if (roots.len == 0) {
            var out = c;
            for (out.p[0..3]) |*p| p.*[axis] = if (keep_end) @max(p.*[axis], target) else @min(p.*[axis], target);
            return out;
        }
        break :blk c.split(roots.values[0])[@intFromBool(keep_end)];
    } else blk: {
        const hit = preciseIntercept(c, axis, target) orelse
            break :blk c.split(nearestIntercept(c, axis, target))[@intFromBool(keep_end)];
        // Round the resulting control points only once. Rounding t first
        // can move a clipped endpoint across a fixed-point threshold.
        const DoublePoint = @Vector(2, f64);
        const t: DoublePoint = @splat(hit);
        var row: [4]DoublePoint = undefined;
        for (&row, c.p) |*p, q| p.* = @floatCast(q);
        var out = c;
        for (1..4) |i| {
            for (0..4 - i) |j| row[j] += (row[j + 1] - row[j]) * t;
            if (keep_end) out.p[3 - i] = @floatCast(row[3 - i]) else out.p[i] = @floatCast(row[0]);
        }
        break :blk out;
    };
    result.p[index][axis] = target;
    if (keep_end) {
        result.p[1][axis] = @max(target, result.p[1][axis]);
    } else {
        result.p[n - 1][axis] = @min(target, result.p[n - 1][axis]);
    }
    return result;
}

// Both cuts on an axis use the same source endpoints. Reusing an already
// rounded first cut can displace the second on long, almost vertical lines.
fn clipLine(builder: anytype, source: Curve, size: Point) g.Error!void {
    const a = source.p[0];
    const b = source.p[1];
    if (@max(a[1], b[1]) <= 0 or @min(a[1], b[1]) >= size[1]) return;
    const p = if (a[1] < 0) intersection(a, b, 1, 0) else if (a[1] > size[1]) intersection(a, b, 1, size[1]) else a;
    const q = if (b[1] < 0) intersection(a, b, 1, 0) else if (b[1] > size[1]) intersection(a, b, 1, size[1]) else b;
    if (@max(p[0], q[0]) <= 0) return vertical(builder, 0, p[1], q[1], false);
    if (@min(p[0], q[0]) >= size[0]) return vertical(builder, size[0], p[1], q[1], false);
    var start = p;
    var end = q;
    if (p[0] < 0 or p[0] > size[0]) {
        start = intersection(p, q, 0, std.math.clamp(p[0], 0, size[0]));
        try vertical(builder, start[0], p[1], start[1], false);
    }
    if (q[0] < 0 or q[0] > size[0]) end = intersection(p, q, 0, std.math.clamp(q[0], 0, size[0]));
    try builder.push(.line(start, end));
    if (q[1] != end[1]) try vertical(builder, end[0], end[1], q[1], false);
}

pub fn intersection(a: Point, b: Point, comptime axis: usize, value: f32) Point {
    const other = 1 - axis;
    const x0: f64 = a[axis];
    const x1: f64 = b[axis];
    const y0: f64 = a[other];
    const y1: f64 = b[other];
    const y = if (@abs(x0 - x1) <= g.epsilon) (y0 + y1) * 0.5 else y0 + (value - x0) * (y1 - y0) / (x1 - x0);
    var p: Point = undefined;
    p[axis] = value;
    p[other] = @floatCast(std.math.clamp(y, @min(y0, y1), @max(y0, y1)));
    return p;
}

fn clipMonotone(builder: anytype, source: Curve, size: Point) g.Error!void {
    var reverse = source.p[0][1] > source.end()[1];
    var c = if (reverse) source.reversed() else source;
    if (c.end()[1] <= 0 or c.p[0][1] >= size[1]) return;
    if (c.p[0][1] < 0) c = cut(c, 1, 0, true);
    if (c.end()[1] > size[1]) c = cut(c, 1, size[1], false);
    if (c.p[0][0] > c.end()[0]) {
        c = c.reversed();
        reverse = !reverse;
    }
    if (c.end()[0] <= 0 or c.p[0][0] >= size[0]) {
        const x: f32 = if (c.end()[0] <= 0) 0 else size[0];
        return vertical(builder, x, c.p[0][1], c.end()[1], reverse);
    }
    if (c.p[0][0] < 0) {
        const y = c.p[0][1];
        c = cut(c, 0, 0, true);
        try vertical(builder, 0, y, c.p[0][1], reverse);
    }
    if (c.end()[0] > size[0]) {
        const y = c.end()[1];
        c = cut(c, 0, size[0], false);
        try builder.push(if (reverse) c.reversed() else c);
        return vertical(builder, size[0], c.end()[1], y, reverse);
    }
    try builder.push(if (reverse) c.reversed() else c);
}

fn vertical(builder: anytype, x: f32, a: f32, b: f32, reverse: bool) g.Error!void {
    const line = Curve.line(.{ x, a }, .{ x, b });
    try builder.push(if (reverse) line.reversed() else line);
}
