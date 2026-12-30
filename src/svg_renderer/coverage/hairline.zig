//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Adapted from tiny-skia 0.12.0 src/{painter,scan/hairline,
//! scan/hairline_aa}.rs. Copyright 2006, 2011 The Android Open Source
//! Project, 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
const g = @import("geometry.zig");
const clip = @import("clip.zig");
const tile_limit = @import("scan.zig").tile_limit;
const Point = g.Point;
const Curve = g.Curve;
const Fixed = [2]i32;

fn fastLength(p: Point) f32 {
    const v = @abs(p);
    return @reduce(.Max, v) + @reduce(.Min, v) * 0.5;
}

/// The modulation is applied to the shader once, before line coverage.
/// Explicit zero-width hairlines retain full opacity even without AA.
pub fn opacity(width: f32, matrix: g.Matrix, aa: bool) ?u8 {
    if (width == 0) return 255;
    if (!aa) return null;
    const x = fastLength(g.scale(matrix.x, width));
    const y = fastLength(g.scale(matrix.y, width));
    if (!(x <= 1 and y <= 1)) return null;
    const level: u32 = @intFromFloat((x + y) * 128);
    return @intCast((level * 255) >> 8);
}

const Tile = struct {
    ox: i32,
    oy: i32,
    width: i32,
    height: i32,
    aa: bool,

    fn plot(self: Tile, sink: anytype, major: usize, u: i32, v: i32, alpha: i32) void {
        const x = if (major == 0) u else v;
        const y = if (major == 0) v else u;
        if (alpha > 0 and x >= 0 and x < self.width and y >= 0 and y < self.height) {
            sink.pixel(self.ox + x, self.oy + y, @intCast(alpha));
        }
    }

    /// Project onto the major axis and distribute coverage across the
    /// nearest two minor-axis pixels. Composite each segment in path order.
    fn raster(self: Tile, sink: anytype, a: Fixed, b: Fixed) void {
        const dx = @abs(b[0] - a[0]);
        const dy = @abs(b[1] - a[1]);
        if (dx == 0 and dy == 0) return;
        if (self.aa and @max(dx, dy) > 511 * 64) {
            const m: Fixed = .{ (a[0] >> 1) + (b[0] >> 1), (a[1] >> 1) + (b[1] >> 1) };
            self.raster(sink, a, m);
            self.raster(sink, m, b);
            return;
        }
        const u: usize = @intFromBool(dx <= dy);
        const v = 1 - u;
        const p = if (a[u] < b[u]) a else b;
        const q = if (a[u] < b[u]) b else a;
        const slope: i32 = @intCast(@divTrunc(@as(i64, q[v] - p[v]) << 16, q[u] - p[u]));
        var minor = p[v] << 10;
        if (!self.aa) {
            var i = (p[u] + 32) >> 6;
            const stop = (q[u] + 32) >> 6;
            minor += (slope * ((32 - p[u]) & 63)) >> 6;
            while (i < stop) : (i += 1) {
                self.plot(sink, u, i, minor >> 16, 255);
                minor += slope;
            }
            return;
        }
        var i = p[u] >> 6;
        const stop = (q[u] + 63) >> 6;
        minor += ((slope * (32 - (p[u] & 63)) + 32) >> 6) + 32768;
        while (i < stop) : (i += 1) {
            defer minor += slope;
            if (i < 0) continue;
            const fraction = @min(q[u], (i + 1) * 64) - @max(p[u], i * 64);
            minor = @max(0, minor);
            const j = minor >> 16;
            const alpha = (minor >> 8) & 255;
            const a0 = ((255 - alpha) * fraction) >> 6;
            const a1 = (alpha * fraction) >> 6;
            if (p[v] == q[v]) {
                self.plot(sink, u, i, j, a1);
                self.plot(sink, u, i, if (u == 0) j - 1 else @max(1, j) - 1, a0);
            } else {
                const lower = @max(1, j);
                self.plot(sink, u, i, lower - 1, a0);
                self.plot(sink, u, i, lower, a1);
            }
        }
    }

    fn line(self: Tile, sink: anytype, from: Point, to: Point) void {
        if (!g.finite(from) or !g.finite(to)) return;
        const margin: f32 = if (self.aa) 1 else 0;
        const size: Point = .{ @floatFromInt(self.width), @floatFromInt(self.height) };
        var a = from;
        var b = to;
        if (!intersect(&a, &b, @splat(-32767), @splat(32767))) return;
        if (!intersect(&a, &b, @splat(-margin), size + @as(Point, @splat(margin)))) return;
        self.raster(sink, .{ @intFromFloat(a[0] * 64), @intFromFloat(a[1] * 64) }, .{ @intFromFloat(b[0] * 64), @intFromFloat(b[1] * 64) });
    }

    fn piece(self: Tile, sink: anytype, c: Curve) void {
        const n = segments(c);
        var prev = c.p[0];
        const dt = 1 / @as(f32, @floatFromInt(n));
        for (1..n) |i| {
            const next = c.eval(dt * @as(f32, @floatFromInt(i)));
            self.line(sink, prev, next);
            prev = next;
        }
        self.line(sink, prev, c.end());
    }

    fn curve(self: Tile, sink: anytype, c: Curve) void {
        if (c.degree > 1) {
            var min = c.p[0];
            var max = min;
            for (c.p[1 .. c.degree + 1]) |p| {
                min = @min(min, p);
                max = @max(max, p);
            }
            const far: Point = .{ @floatFromInt(self.width + 1), @floatFromInt(self.height + 1) };
            if (@reduce(.Min, max) <= -1 or @reduce(.Or, min >= far)) return;
        }
        if (c.degree == 3 and !nice(c)) {
            const roots = c.curvature();
            var rest = c;
            var last: f32 = 0;
            for (roots.values[0..roots.len]) |t| {
                const halves = rest.split((t - last) / (1 - last));
                self.piece(sink, halves[0]);
                rest = halves[1];
                last = t;
            }
            self.piece(sink, rest);
        } else {
            self.piece(sink, c);
        }
    }
};

fn intersect(a: *Point, b: *Point, min: Point, max: Point) bool {
    const start = a.*;
    const end = b.*;
    inline for (.{ 1, 0 }) |i| {
        if (@max(a.*[i], b.*[i]) < min[i] or @min(a.*[i], b.*[i]) > max[i]) return false;
        if (a.*[i] < min[i]) a.* = clip.intersection(start, end, i, min[i]);
        if (b.*[i] < min[i]) b.* = clip.intersection(start, end, i, min[i]);
        if (a.*[i] > max[i]) a.* = clip.intersection(start, end, i, max[i]);
        if (b.*[i] > max[i]) b.* = clip.intersection(start, end, i, max[i]);
    }
    a.* = @max(min, @min(a.*, max));
    b.* = @max(min, @min(b.*, max));
    return true;
}

fn nice(c: Curve) bool {
    const chord = c.p[3] - c.p[0];
    for (c.p[1..3]) |p| {
        if (g.dot(p - c.p[0], chord) < 0 or g.dot(p - c.p[3], -chord) < 0) return false;
    }
    return true;
}

fn segments(c: Curve) usize {
    if (c.degree == 1) return 1;
    const p = c.p;
    if (c.degree == 2) {
        const diff = @ceil(@abs(g.scale(p[0] + p[2], 0.5) - p[1]));
        if (!g.finite(diff) or @reduce(.Max, diff) > 1024) return 32;
        const a: u32 = @intFromFloat(@reduce(.Max, diff));
        const b: u32 = @intFromFloat(@reduce(.Min, diff));
        const level: u5 = @intCast(@min(5, (33 - @clz(a + (b >> 1))) >> 1));
        return @as(usize, 1) << level;
    }
    const p13 = g.scale(p[3], 1.0 / 3.0) + g.scale(p[0], 2.0 / 3.0);
    const p23 = g.scale(p[0], 1.0 / 3.0) + g.scale(p[3], 2.0 / 3.0);
    const diff = @reduce(.Max, @max(@abs(p[1] - p13), @abs(p[2] - p23)));
    var n: usize = 1;
    var tolerance: f32 = 0.125;
    while (n < 512 and diff >= tolerance) : (n *= 2) tolerance *= 4;
    return n;
}

fn extend(c: *Curve, outset: f32, at_end: bool) void {
    const origin = if (at_end) c.end() else c.p[0];
    var count: usize = 1;
    var direction: Point = .{ if (at_end) -1 else 1, 0 };
    while (count <= c.degree) : (count += 1) {
        const p = c.p[if (at_end) c.degree - count else count];
        if (g.withLength(origin - p, 1)) |t| {
            direction = t;
            break;
        }
    }
    if (count > c.degree) count = 1;
    for (0..count) |i| c.p[if (at_end) c.degree - i else i] += g.scale(direction, outset);
}

pub fn stroke(path: []const Curve, width: i32, height: i32, cap: anytype, aa: bool, sink: anytype) void {
    if (path.len == 0) return;
    const outset: f32 = switch (cap) {
        .butt => 0,
        .round => std.math.pi / 8.0,
        .square => 0.5,
    };
    var min = path[0].p[0];
    var max = min;
    for (path) |c| {
        for (c.p[0 .. c.degree + 1]) |p| {
            min = @min(min, p);
            max = @max(max, p);
        }
    }
    const margin: Point = @splat(if (cap == .butt) 1 else 2);
    min = @floor(min - margin);
    max = @ceil(max + margin);
    var oy: i32 = 0;
    while (oy < height) : (oy += tile_limit) {
        var ox: i32 = 0;
        while (ox < width) : (ox += tile_limit) {
            const tile = Tile{ .ox = ox, .oy = oy, .width = @min(tile_limit, width - ox), .height = @min(tile_limit, height - oy), .aa = aa };
            const origin: Point = .{ @floatFromInt(ox), @floatFromInt(oy) };
            const far = origin + Point{ @floatFromInt(tile.width), @floatFromInt(tile.height) };
            if (@reduce(.Or, max <= origin) or @reduce(.Or, min >= far)) continue;
            // The reference needs a nonempty one-pixel inset to clip a
            // hairline whose expanded bounds escape the destination.
            if ((tile.width <= 2 or tile.height <= 2) and
                (@reduce(.Or, min < origin) or @reduce(.Or, max > far))) continue;
            var first = g.zero;
            var at_start = true;
            for (path, 0..) |source, i| {
                if (source.degree == 0) {
                    first = source.p[0] - origin;
                    at_start = true;
                    continue;
                }
                var c = source;
                for (c.p[0 .. c.degree + 1]) |*p| p.* -= origin;
                if (c.close) c.p[1] = first;
                if (outset > 0 and (!c.close or at_start)) {
                    if (at_start) {
                        extend(&c, outset, false);
                        first = c.p[0];
                    }
                    if (i + 1 == path.len or path[i + 1].degree == 0 or path[i + 1].close) extend(&c, outset, true);
                }
                tile.curve(sink, c);
                at_start = c.close;
            }
        }
    }
}

test "hairline shader attenuation uses 8-bit truncation and both axes" {
    const t = std.testing;
    try t.expectEqual(@as(?u8, 191), opacity(0.75, .{}, true));
    try t.expectEqual(@as(?u8, 255), opacity(0, .{}, false));
    try t.expectEqual(@as(?u8, null), opacity(1, .{ .y = .{ 0, 1.001 } }, true));
    try t.expectEqual(@as(?u8, null), opacity(0.75, .{}, false));
}
