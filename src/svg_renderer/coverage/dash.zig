//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Adapted from tiny-skia-path 0.12.0 src/dash.rs. Copyright 2014
//! Google Inc., 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
const g = @import("geometry.zig");
const Curve = g.Curve;
const Path = g.Path;
const max_t = 0x3fffffff;
const Segment = struct {
    index: usize,
    distance: f32,
    t: f32,
};

const Location = struct {
    index: usize,
    t: f32,
};

const Measure = struct {
    allocator: std.mem.Allocator,
    segments: std.ArrayList(Segment) = .empty,
    tolerance: f32,
    total: f32 = 0,

    fn add(self: *Measure, c: Curve, index: usize, min: u32, max: u32) g.Error!void {
        if (max - min >= 1024 and curvy(c, self.tolerance)) {
            const halves = c.split(0.5);
            const mid = (min + max) >> 1;
            try self.add(halves[0], index, min, mid);
            try self.add(halves[1], index, mid, max);
            return;
        }
        const distance = self.total + g.length(c.end() - c.p[0]);
        if (!std.math.isFinite(distance) or self.segments.items.len >= 1 << 22) return error.UnsupportedPath;
        if (distance > self.total) {
            try self.segments.append(self.allocator, .{
                .index = index,
                .distance = distance,
                .t = @as(f32, @floatFromInt(max)) * (1.0 / @as(f32, @floatFromInt(max_t))),
            });
            self.total = distance;
        }
    }

    fn locate(self: Measure, distance: f32) Location {
        const segs = self.segments.items;
        var lo: usize = 0;
        var hi = segs.len - 1;
        while (lo < hi) {
            const mid = (lo + hi) >> 1;
            if (segs[mid].distance < distance) lo = mid + 1 else hi = mid;
        }
        const seg = segs[lo];
        const prev_d = if (lo == 0) 0 else segs[lo - 1].distance;
        const prev_t = if (lo > 0 and segs[lo - 1].index == seg.index) segs[lo - 1].t else 0;
        const t = prev_t + (seg.t - prev_t) * (distance - prev_d) / (seg.distance - prev_d);
        return .{ .index = seg.index, .t = std.math.clamp(t, 0, 1) };
    }

    fn emit(self: Measure, path: *Path, curves: []const Curve, start: f32, stop: f32, move: bool) g.Error!void {
        if (self.segments.items.len == 0) return;
        const a = self.locate(start);
        const b = self.locate(@min(stop, self.total));
        if (move) try path.moveTo(curves[a.index].eval(a.t));
        for (a.index..b.index + 1) |i| {
            const from = if (i == a.index) a.t else 0;
            const to = if (i == b.index) b.t else 1;
            var piece = curves[i];
            if (from == to) {
                try path.lineTo(path.last());
            } else if (piece.degree == 1) {
                try path.lineTo(if (to == 1) piece.end() else piece.eval(to));
            } else {
                if (from != 0) piece = piece.split(from)[1];
                if (to != 1) piece = piece.split((to - from) / (1 - from))[0];
                piece.p[0] = path.last();
                try path.append(piece);
            }
        }
    }
};

fn curvy(c: Curve, tolerance: f32) bool {
    const p = c.p;
    if (c.degree == 1) return false;
    if (c.degree == 2) return @reduce(.Max, @abs(g.scale(p[1], 0.5) - g.scale(p[0] + p[2], 0.25))) > tolerance;
    const u = p[1] - g.lerp(p[0], p[3], 1.0 / 3.0);
    const v = p[2] - g.lerp(p[0], p[3], 2.0 / 3.0);
    return @reduce(.Max, @max(@abs(u), @abs(v))) > tolerance;
}

/// Dashes are measured in path space, before the outline transform. A
/// closed contour defers the first dash so it can continue the final one.
pub fn apply(out: *Path, path: []const Curve, intervals: []const f64, offset: f64, resolution: f32) g.Error!void {
    if (intervals.len < 2 or intervals.len % 2 != 0) return error.UnsupportedPath;
    var period: f32 = 0;
    for (intervals) |v| {
        if (!(v >= 0)) return error.UnsupportedPath;
        period += @floatCast(v);
    }
    var phase: f32 = @floatCast(offset);
    if (!(period > 0) or !std.math.isFinite(period) or !std.math.isFinite(phase)) return error.UnsupportedPath;
    phase = @mod(phase, period);
    if (phase == period) phase = 0;
    var first: usize = 0;
    var first_len: f32 = @floatCast(intervals[0]);
    for (intervals, 0..) |v, i| {
        const gap: f32 = @floatCast(v);
        if (phase > gap or (phase == gap and gap != 0)) {
            phase -= gap;
        } else {
            first = i;
            first_len = gap - phase;
            break;
        }
    }
    var measure = Measure{ .allocator = out.allocator, .tolerance = 0.5 * (1 / resolution) };
    defer measure.segments.deinit(out.allocator);
    var count: f32 = 0;
    var i: usize = 0;
    while (i < path.len) {
        if (path[i].degree != 0) return error.UnsupportedPath;
        i += 1;
        measure.segments.clearRetainingCapacity();
        measure.total = 0;
        const start = i;
        while (i < path.len and path[i].degree != 0) : (i += 1) try measure.add(path[i], i, 0, max_t);
        if (i == start or measure.total == 0) continue;
        count += measure.total * @as(f32, @floatFromInt(intervals.len / 2)) / period;
        if (count > 1000000) {
            // Like the reference, decline the whole stroke for a path that
            // would expand into more than one million dashes.
            out.curves.clearRetainingCapacity();
            return;
        }
        const closed = path[i - 1].close;
        var skip = closed;
        var added = false;
        var distance: f32 = 0;
        var index = first;
        var len = first_len;
        var stagnant: usize = 0;
        while (distance < measure.total) {
            added = index % 2 == 0 and !skip;
            if (added) try measure.emit(out, path, distance, distance + len, true);
            const next = distance + len;
            stagnant = if (next == distance) stagnant + 1 else 0;
            if (stagnant > intervals.len) return error.UnsupportedPath;
            distance = next;
            skip = false;
            index = (index + 1) % intervals.len;
            len = @floatCast(intervals[index]);
        }
        if (closed and first % 2 == 0) try measure.emit(out, path, 0, first_len, !added);
    }
}

test "negative phase wraps, and a subpath resets dash phase" {
    var path = Path.init(std.testing.allocator);
    defer path.deinit();
    for (0..2) |i| {
        const y: f32 = @floatFromInt(i);
        try path.moveTo(.{ 0, y });
        try path.lineTo(.{ 10, y });
    }
    var dashed = Path.init(std.testing.allocator);
    defer dashed.deinit();
    try apply(&dashed, path.curves.items, &.{ 2, 2 }, -1, 1);
    try std.testing.expectEqual(@as(usize, 12), dashed.curves.items.len);
    try std.testing.expect(g.equal(dashed.curves.items[0].end(), .{ 1, 0 }));
    try std.testing.expect(g.equal(dashed.curves.items[6].end(), .{ 1, 1 }));
    try std.testing.expect(g.equal(dashed.last(), .{ 10, 1 }));
}

test "closed seam continues the last dash through the initial vertex" {
    var path = Path.init(std.testing.allocator);
    defer path.deinit();
    try path.moveTo(.{ 0, 0 });
    try path.lineTo(.{ 4, 0 });
    try path.lineTo(.{ 4, 4 });
    try path.lineTo(.{ 0, 4 });
    try path.close();
    var dashed = Path.init(std.testing.allocator);
    defer dashed.deinit();
    try apply(&dashed, path.curves.items, &.{ 3, 4 }, 0, 1);
    const tail = dashed.curves.items[dashed.curves.items.len - 3 ..];
    try std.testing.expectEqual(@as(u8, 0), tail[0].degree);
    try std.testing.expect(g.equal(tail[0].end(), .{ 0, 2 }));
    try std.testing.expect(g.equal(tail[1].end(), .{ 0, 0 }));
    try std.testing.expectEqual(@as(u8, 1), tail[2].degree);
    try std.testing.expect(g.equal(tail[2].end(), .{ 3, 0 }));
}

test "dash expansion limit discards the complete stroke including earlier contours" {
    var path = Path.init(std.testing.allocator);
    defer path.deinit();
    try path.moveTo(.{ 0, 0 });
    try path.lineTo(.{ 2, 0 });
    try path.moveTo(.{ 0, 1 });
    try path.lineTo(.{ 2100000, 1 });
    var dashed = Path.init(std.testing.allocator);
    defer dashed.deinit();
    try apply(&dashed, path.curves.items, &.{ 1, 1 }, 0, 1);
    try std.testing.expectEqual(@as(usize, 0), dashed.curves.items.len);
}
