//! Zig rewrite under Apache-2.0 of dash handling in crates/gpui/src/path.rs.
//! The measurement and subdivision algorithm follows tiny-skia-path 0.12.0
//! (BSD notice in stroke.zig). Only measurement uses chords. The emitted
//! pieces are subranges of the original Béziers.
const std = @import("std");
const curve = @import("curve.zig");
const Vec = curve.Vec;
const Segment = curve.Segment;
const Pixels = @import("../geometry.zig").Pixels;
const Allocator = std.mem.Allocator;
const Segments = std.ArrayList(Segment);
const max_t = 0x3fffffff;
const tolerance = 0.5 / 2.0;

pub const Contour = struct {
    start: Vec,
    segments: []const Segment,
    closed: bool,

    pub fn next(rest: *[]const Segment) ?Contour {
        if (rest.len == 0) return null;
        const start = rest.*[0].to;
        var end: usize = 1;
        while (end < rest.len and rest.*[end].verb != .move) end += 1;
        const closed = rest.*[end - 1].verb == .close;
        const segments = rest.*[1 .. end - @as(usize, @intFromBool(closed))];
        rest.* = rest.*[end..];
        return .{ .start = start, .segments = segments, .closed = closed };
    }
    fn edge(self: Contour, index: usize) Edge {
        const p = if (index == 0) self.start else self.segments[index - 1].to;
        return .{ .from = p, .s = if (index == self.segments.len) .line(self.start) else self.segments[index] };
    }
};

fn interp(a: Vec, b: Vec, t: f32) Vec {
    return a.add(b.sub(a).mul(t));
}
fn exceeds(v: Vec) bool {
    return @max(@abs(v.x), @abs(v.y)) > tolerance;
}

pub const Edge = struct {
    from: Vec,
    s: Segment,

    pub fn at(e: Edge, t: f32) Vec {
        const p = e.from;
        const s = e.s;
        switch (s.verb) {
            .quad => {
                const a = s.to.sub(s.c1.mul(2)).add(p);
                return a.mul(t).add(s.c1.sub(p).mul(2)).mul(t).add(p);
            },
            .cubic => {
                const a = s.to.add(s.c1.sub(s.c2).mul(3)).sub(p);
                const b = s.c2.sub(s.c1.mul(2)).add(p).mul(3);
                return a.mul(t).add(b).mul(t).add(s.c1.sub(p).mul(3)).mul(t).add(p);
            },
            else => return interp(p, s.to, t),
        }
    }

    pub fn split(e: Edge, t: f32) [2]Edge {
        const s = e.s;
        const ab = interp(e.from, s.c1, t);
        if (s.verb == .quad) {
            const bc = interp(s.c1, s.to, t);
            const mid = interp(ab, bc, t);
            return .{ .{ .from = e.from, .s = .quad(ab, mid) }, .{ .from = mid, .s = .quad(bc, s.to) } };
        }
        const bc = interp(s.c1, s.c2, t);
        const cd = interp(s.c2, s.to, t);
        const abc = interp(ab, bc, t);
        const bcd = interp(bc, cd, t);
        const mid = interp(abc, bcd, t);
        return .{ .{ .from = e.from, .s = .cubic(ab, abc, mid) }, .{ .from = mid, .s = .cubic(bcd, cd, s.to) } };
    }
    fn range(e: Edge, start: f32, stop: f32) Segment {
        if (e.s.verb == .line) return .line(if (stop == 1) e.s.to else e.at(stop));
        const tail = if (start == 0) e else e.split(start)[1];
        if (stop == 1) return tail.s;
        return tail.split((stop - start) / (1 - start))[0].s;
    }
    fn tooCurvy(e: Edge) bool {
        const s = e.s;
        return switch (s.verb) {
            .quad => exceeds(s.c1.mul(0.5).sub(e.from.add(s.to).mul(0.25))),
            .cubic => exceeds(interp(e.from, s.to, 1.0 / 3.0).sub(s.c1)) or exceeds(interp(e.from, s.to, 2.0 / 3.0).sub(s.c2)),
            else => false,
        };
    }
};

const Sample = struct { index: usize, t: f32, distance: f32 };
const Position = struct { sample: usize, t: f32 };
const Measure = struct {
    allocator: Allocator,
    samples: std.ArrayList(Sample) = .empty,
    length: f32 = 0,

    fn add(self: *Measure, edge: Edge, index: usize, lo: u32, hi: u32) Allocator.Error!void {
        if (hi - lo >= 1024 and edge.tooCurvy()) {
            const mid = (hi + lo) >> 1;
            const halves = edge.split(0.5);
            try self.add(halves[0], index, lo, mid);
            try self.add(halves[1], index, mid, hi);
            return;
        }
        const next = self.length + edge.s.to.sub(edge.from).length();
        if (next > self.length) {
            try self.samples.append(self.allocator, .{
                .index = index,
                .t = @as(f32, @floatFromInt(hi)) * (1.0 / @as(f32, @floatFromInt(max_t))),
                .distance = next,
            });
        }
        self.length = next;
    }
    fn locate(self: *const Measure, distance: f32) Position {
        const samples = self.samples.items;
        var lo: usize = 0;
        var hi = samples.len - 1;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (samples[mid].distance < distance) lo = mid + 1 else hi = mid;
        }
        const s = samples[lo];
        const d = if (lo > 0) samples[lo - 1].distance else 0;
        const t = if (lo > 0 and samples[lo - 1].index == s.index) samples[lo - 1].t else 0;
        return .{ .sample = lo, .t = std.math.clamp(t + (s.t - t) * (distance - d) / (s.distance - d), 0, 1) };
    }
    fn emit(self: *const Measure, contour: Contour, out: *Segments, start: f32, stop: f32, move: bool) !void {
        if (self.samples.items.len == 0) return;
        const a = self.locate(start);
        const b = self.locate(@min(stop, self.length));
        const samples = self.samples.items;
        var i = a.sample;
        var t = a.t;
        if (move) try out.append(self.allocator, .{ .verb = .move, .to = contour.edge(samples[i].index).at(t) });
        while (true) {
            const index = samples[i].index;
            const last = index == samples[b.sample].index;
            const end = if (last) b.t else 1;
            const piece = if (t == end) Segment.line(out.items[out.items.len - 1].to) else contour.edge(index).range(t, end);
            try out.append(self.allocator, piece);
            if (last) return;
            while (samples[i].index == index) i += 1;
            t = 0;
        }
    }
};

/// False requests GPUI's undashed fallback, including invalid patterns, an
/// empty result or an excessive number of dashes. Allocation errors propagate.
pub fn generate(allocator: Allocator, commands: []const Segment, pattern: []const Pixels, out: *Segments) !bool {
    if (pattern.len < 2 or pattern.len % 2 != 0) return false;
    var period: f32 = 0;
    for (pattern) |interval| {
        if (interval.value < 0) return false;
        period += interval.value;
    }
    if (!(period > 0 and std.math.isFinite(period))) return false;
    var measure = Measure{ .allocator = allocator };
    defer measure.samples.deinit(allocator);
    var rest = commands;
    var estimate: f32 = 0;
    while (Contour.next(&rest)) |contour| {
        measure.samples.clearRetainingCapacity();
        measure.length = 0;
        const n = contour.segments.len + @as(usize, @intFromBool(contour.closed));
        for (0..n) |i| try measure.add(contour.edge(i), i, 0, max_t);
        estimate += measure.length * @as(f32, @floatFromInt(pattern.len / 2)) / period;
        if (!(estimate <= 1_000_000)) return false;
        var skip = contour.closed;
        var added = false;
        var index: usize = 0;
        var distance: f32 = 0;
        var cycle: f32 = 0;
        while (distance < measure.length) {
            const next = distance + pattern[index].value;
            added = !skip and index % 2 == 0;
            if (added) try measure.emit(contour, out, distance, next, true);
            skip = false;
            distance = next;
            index += 1;
            if (index == pattern.len) {
                // Even a positive period can eventually round to zero.
                if (distance == cycle) return false;
                cycle = distance;
                index = 0;
            }
        }
        // A dash crossing the seam has a join, not two end caps.
        if (contour.closed) try measure.emit(contour, out, 0, pattern[0].value, !added);
    }
    return out.items.len != 0;
}
