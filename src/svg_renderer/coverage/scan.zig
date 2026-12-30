//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Scan conversion adapted from tiny-skia 0.12.0 src/{edge,fixed_point,
//! alpha_runs,scan/path,scan/path_aa,painter}.rs.
//! Copyright 2006 The Android Open Source Project, 2011 Google Inc.,
//! 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
const g = @import("geometry.zig");
const clip = @import("clip.zig");
const Curve = g.Curve;
const Point = g.Point;
const Allocator = std.mem.Allocator;
const Fixed = [2]i64;
pub const tile_limit = 8191;

/// An edge's x and dx are 16.16. Top is inclusive, bottom exclusive.
/// Widen intermediate arithmetic to keep the full signed slope at the
/// extreme edges of a tile representable even in checked builds.
const Edge = struct {
    x: i64,
    dx: i64,
    top: i32,
    bottom: i32,
    winding: i32,
    vertical: bool,

    fn byTop(_: void, a: Edge, b: Edge) bool {
        return a.top < b.top or (a.top == b.top and a.x < b.x);
    }
    fn byX(_: void, a: Edge, b: Edge) bool {
        return a.x < b.x;
    }
};

fn diffShift(dx: i64, dy: i64, aa: u6) u6 {
    const x = @abs(dx);
    const y = @abs(dy);
    const distance = @max(x, y) + (@min(x, y) >> 1);
    const steps = (distance + (@as(u64, 4) << aa)) >> (3 + aa);
    return @intCast((64 - @clz(steps)) >> 1);
}

fn cubicDelta(a: i64, b: i64, c: i64, d: i64) i64 {
    const u = ((8 * a - 15 * b + 6 * c + d) * 19) >> 9;
    const v = ((a + 6 * b - 15 * c + 8 * d) * 19) >> 9;
    return @intCast(@max(@abs(u), @abs(v)));
}

const Builder = struct {
    allocator: Allocator,
    aa: u6,
    edges: std.ArrayList(Edge) = .empty,
    tile_start: usize = 0,

    // Coalesce adjacent boundary lines and cancel exactly retraced ranges.
    // Segments from the curve steppers are separate edges in this port and
    // must never be combined with an original vertical line.
    fn combineVertical(self: *Builder, edge: Edge) bool {
        if (self.edges.items.len == self.tile_start) return false;
        const last = &self.edges.items[self.edges.items.len - 1];
        if (!last.vertical or edge.x != last.x) return false;
        if (edge.winding == last.winding) {
            if (edge.bottom == last.top) {
                last.top = edge.top;
            } else if (edge.top == last.bottom) {
                last.bottom = edge.bottom;
            } else return false;
        } else if (edge.top == last.top) {
            if (edge.bottom == last.bottom) {
                _ = self.edges.pop();
            } else if (edge.bottom < last.bottom) {
                last.top = edge.bottom;
            } else {
                last.top = last.bottom;
                last.bottom = edge.bottom;
                last.winding = edge.winding;
            }
        } else if (edge.bottom == last.bottom) {
            if (edge.top > last.top) {
                last.bottom = edge.top;
            } else {
                last.bottom = last.top;
                last.top = edge.top;
                last.winding = edge.winding;
            }
        } else return false;
        return true;
    }

    fn emit(self: *Builder, a: Fixed, b: Fixed, winding: i32, line: bool) g.Error!void {
        const top: i32 = @intCast((a[1] + 32) >> 6);
        const bottom: i32 = @intCast((b[1] + 32) >> 6);
        if (top >= bottom) return;
        const slope = std.math.clamp(@divTrunc((b[0] - a[0]) << 16, b[1] - a[1]), std.math.minInt(i32), std.math.maxInt(i32));
        const dy = (@as(i64, top) << 6) + 32 - a[1];
        const x = (a[0] + ((slope * dy) >> 16)) << 10;
        const edge = Edge{ .x = x, .dx = slope, .top = top, .bottom = bottom, .winding = winding, .vertical = line and slope == 0 };
        if (edge.vertical and self.combineVertical(edge)) return;
        if (self.edges.items.len >= 1 << 22) return error.UnsupportedPath;
        try self.edges.append(self.allocator, edge);
    }

    /// Forward differences use a shared dyadic step for x and y. Keep
    /// the endpoint exact even when low bits were lost during stepping.
    pub fn push(self: *Builder, c: Curve) g.Error!void {
        const factor: f32 = if (self.aa == 2) 256 else 64;
        var p: [4]Fixed = undefined;
        for (c.p[0 .. c.degree + 1], 0..) |v, i| {
            if (!g.finite(v) or @reduce(.Max, @abs(v)) > 4194304) return error.UnsupportedPath;
            p[i] = .{ @intFromFloat(v[0] * factor), @intFromFloat(v[1] * factor) };
        }
        const reverse = p[0][1] > p[c.degree][1];
        if (reverse) std.mem.reverse(Fixed, p[0 .. c.degree + 1]);
        const winding: i32 = if (reverse) -1 else 1;
        if (c.degree == 1) return self.emit(p[0], p[1], winding, true);
        if ((p[0][1] + 32) >> 6 == (p[c.degree][1] + 32) >> 6) return;

        var delta: Fixed = undefined;
        const cubic = c.degree == 3;
        inline for (0..2) |i| {
            delta[i] = if (cubic) cubicDelta(p[0][i], p[1][i], p[2][i], p[3][i]) else (2 * p[1][i] - p[0][i] - p[2][i]) >> 2;
        }
        const shift: u6 = if (cubic) @min(diffShift(delta[0], delta[1], 2) + 1, 6) else std.math.clamp(diffShift(delta[0], delta[1], self.aa), 1, 6);
        const up: u6 = @max(6, 10 - shift);
        const down: u6 = if (cubic) shift + up - 10 else shift - 1;
        var pos: Fixed = undefined;
        var d1: Fixed = undefined;
        var d2: Fixed = undefined;
        var d3: Fixed = .{ 0, 0 };
        inline for (0..2) |i| {
            const a = p[0][i];
            const b = p[1][i];
            const d = p[2][i];
            pos[i] = a << 10;
            if (cubic) {
                const u = 3 * (b - a) << up;
                const v = 3 * (a - b - b + d) << up;
                const w = (p[3][i] + 3 * (b - d) - a) << up;
                d1[i] = u + (v >> shift) + (w >> (2 * shift));
                d3[i] = (3 * w) >> (shift - 1);
                d2[i] = 2 * v + d3[i];
            } else {
                const u = (a - b - b + d) << 9;
                d1[i] = ((b - a) << 10) + (u >> shift);
                d2[i] = u >> (shift - 1);
            }
        }
        var prev = p[0];
        var remaining: u64 = @as(u64, 1) << shift;
        while (remaining > 0) {
            remaining -= 1;
            var next = p[c.degree];
            if (remaining > 0) {
                inline for (0..2) |i| {
                    pos[i] += d1[i] >> down;
                    d1[i] += if (cubic) d2[i] >> shift else d2[i];
                    d2[i] += d3[i];
                    next[i] = pos[i] >> 10;
                }
            }
            next[1] = @max(next[1], prev[1]);
            try self.emit(prev, next, winding, false);
            prev = next;
        }
    }
};

/// One dense row replaces the sparse AlphaRuns list. Only touched columns
/// are flushed. A full last subrow contributes 63, partials always 16 per
/// subpixel. These differ by one at many common antialiased boundaries.
const Row = struct {
    bytes: []u8,
    left: usize,
    right: usize = 0,

    fn span(self: *Row, x0: i32, x1: i32, y: i32, aa: u6) void {
        if (x0 >= x1) return;
        const a: usize = @intCast(x0);
        const b: usize = @intCast(x1);
        if (aa == 0) {
            self.left = @min(self.left, a);
            self.right = @max(self.right, b);
            @memset(self.bytes[a..b], 255);
            return;
        }
        const lo = a >> 2;
        const hi = (b + 3) >> 2;
        self.left = @min(self.left, lo);
        self.right = @max(self.right, hi);
        for (lo..hi) |i| {
            const samples = @min(b, i * 4 + 4) - @max(a, i * 4);
            const amount: u8 = if (samples == 4 and y & 3 == 3) 63 else @intCast(samples * 16);
            self.bytes[i] +|= amount;
        }
    }

    fn flush(self: *Row, sink: anytype, ox: i32, y: i32) void {
        if (self.right <= self.left) return;
        const bytes = self.bytes[self.left..self.right];
        for (bytes, self.left..) |alpha, i| {
            if (alpha != 0) sink.pixel(ox + @as(i32, @intCast(i)), y, alpha);
        }
        @memset(bytes, 0);
        self.left = self.bytes.len;
        self.right = 0;
    }
};

fn walk(edges: []Edge, row: *Row, sink: anytype, ox: i32, oy: i32, height: i32, even_odd: bool, aa: u6) void {
    if (edges.len < 2) return;
    std.mem.sort(Edge, edges, {}, Edge.byTop);
    const shift: u5 = @intCast(aa);
    const right = @as(i32, @intCast(row.bytes.len)) << shift;
    const mask: i32 = if (even_odd) 1 else -1;
    var lo: usize = 0;
    var hi: usize = 0;
    var y: i32 = @max(0, edges[0].top);
    var iy = y >> shift;
    while (lo < edges.len and y < height << shift) : (y += 1) {
        if (lo == hi) y = @max(y, edges[lo].top);
        if (y >= height << shift) break;
        if (iy != y >> shift) {
            row.flush(sink, ox, oy + iy);
            iy = y >> shift;
        }
        while (hi < edges.len and edges[hi].top <= y) : (hi += 1) {
            edges[hi].x += edges[hi].dx * (y - edges[hi].top);
        }
        const active = edges[lo..hi];
        if (!std.sort.isSorted(Edge, active, {}, Edge.byX)) std.mem.sort(Edge, active, {}, Edge.byX);
        var winding: i32 = 0;
        var left: i32 = 0;
        for (active) |edge| {
            if (edge.bottom <= y) continue;
            const x: i32 = @intCast(std.math.clamp((edge.x + 32768) >> 16, 0, @as(i64, right)));
            if (winding & mask == 0) left = x;
            winding += edge.winding;
            if (winding & mask == 0) row.span(left, x, y, aa);
        }
        if (winding & mask != 0) row.span(left, right, y, aa);
        // Compact backwards. Pending edges remain in ascending top order,
        // and the active slice needs no secondary allocation.
        var i = hi;
        var dst = hi;
        while (i > lo) {
            i -= 1;
            if (edges[i].bottom > y + 1) {
                dst -= 1;
                edges[dst] = edges[i];
                edges[dst].x += edges[dst].dx;
            }
        }
        lo = dst;
    }
    row.flush(sink, ox, oy + iy);
}

/// The sink borrows premultiplied storage and exposes pixel(x, y, alpha).
/// Build every tile before writing so a rejected path can safely fall back.
pub fn fill(allocator: Allocator, path: []const Curve, width: i32, height: i32, even_odd: bool, antialias: bool, sink: anytype) g.Error!void {
    if (path.len == 0 or width <= 0 or height <= 0) return;
    if (width > 8192 or height > 8192) return error.UnsupportedPath;
    var min: Point = @splat(std.math.floatMax(f32));
    var max: Point = -min;
    for (path) |c| {
        for (c.p[0 .. c.degree + 1]) |p| {
            if (!g.finite(p)) return error.UnsupportedPath;
            min = @min(min, p);
            max = @max(max, p);
        }
    }
    if (@reduce(.Min, max - min) <= g.epsilon) return;
    const aa: u6 = if (antialias) 2 else 0;
    var builder = Builder{ .allocator = allocator, .aa = aa };
    defer builder.edges.deinit(allocator);
    const Tile = struct { ox: i32, oy: i32, w: i32, h: i32, start: usize, end: usize };
    var tiles: [4]Tile = undefined;
    var count: usize = 0;
    var oy: i32 = 0;
    while (oy < height) : (oy += tile_limit) {
        var ox: i32 = 0;
        while (ox < width) : (ox += tile_limit) {
            const w = @min(width - ox, tile_limit);
            const h = @min(height - oy, tile_limit);
            const size: Point = .{ @floatFromInt(w), @floatFromInt(h) };
            const origin: Point = .{ @floatFromInt(ox), @floatFromInt(oy) };
            if (@reduce(.Or, max <= origin) or @reduce(.Or, min >= origin + size)) continue;
            // Crisp edges conservatively round to the nearest pixel with
            // 1.5 units of 26.6 slack for accumulated slope error. AA uses
            // the enclosing integer bounds instead.
            const slack: Point = @splat(0.5 - 1.5 / 64.0);
            const clipped = if (antialias)
                @reduce(.Or, min < origin) or @reduce(.Or, max > origin + size)
            else
                @reduce(.Or, min <= origin - slack) or @reduce(.Or, max >= origin + size + slack);
            const start = builder.edges.items.len;
            builder.tile_start = start;
            var first = g.zero;
            var last = g.zero;
            for (path) |source| {
                if (source.degree == 0) {
                    if (!g.equal(first, last)) try clip.add(&builder, .line(last, first), size, clipped);
                    first = source.p[0] - origin;
                    last = first;
                } else {
                    var c = source;
                    for (c.p[0 .. c.degree + 1]) |*p| p.* -= origin;
                    try clip.add(&builder, c, size, clipped);
                    last = c.end();
                }
            }
            if (!g.equal(first, last)) try clip.add(&builder, .line(last, first), size, clipped);
            tiles[count] = .{ .ox = ox, .oy = oy, .w = w, .h = h, .start = start, .end = builder.edges.items.len };
            count += 1;
        }
    }
    if (builder.edges.items.len == 0) return;
    const bytes = try allocator.alloc(u8, @intCast(@min(width, tile_limit)));
    defer allocator.free(bytes);
    @memset(bytes, 0);
    for (tiles[0..count]) |tile| {
        var row = Row{ .bytes = bytes[0..@intCast(tile.w)], .left = bytes.len };
        walk(builder.edges.items[tile.start..tile.end], &row, sink, tile.ox, tile.oy, tile.h, even_odd, aa);
    }
}
