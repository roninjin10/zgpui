//! Zig rewrite under Apache-2.0 of the stroke pipeline in crates/gpui/src/path.rs.
//! The offset, join, cap and dash algorithms in stroke.zig, offset.zig and
//! dash.zig are adapted from tiny-skia-path 0.12.0 under the following license.
// Copyright 2006 The Android Open Source Project
// Copyright 2020 Yevhenii Reizner
// Copyright (c) 2011 Google Inc. All rights reserved.
// Copyright (c) 2020 Yevhenii Reizner All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//   * Redistributions of source code must retain the above copyright
//     notice, this list of conditions and the following disclaimer.
//
//   * Redistributions in binary form must reproduce the above copyright
//     notice, this list of conditions and the following disclaimer in
//     the documentation and/or other materials provided with the
//     distribution.
//
//   * Neither the name of the copyright holder nor the names of its
//     contributors may be used to endorse or promote products derived
//     from this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

const std = @import("std");
const path = @import("../path.zig");
const curve = @import("curve.zig");
const dash = @import("dash.zig");
const offset = @import("offset.zig");
const Vec = curve.Vec;
const Segment = curve.Segment;
const List = std.ArrayList(Segment);
const Allocator = std.mem.Allocator;
const Outline = curve.Outline;
const Pixels = @import("../geometry.zig").Pixels;
const epsilon = offset.nearly_zero;
const quarter_weight: f32 = 0.707106781;

/// tiny-skia checks the bounds of all control points when each intermediate
/// path is finished. Two finite coordinates can still span more than f32.
const Extent = struct {
    const inf = std.math.inf(f32);
    min: Vec = .init(inf, inf),
    max: Vec = .init(-inf, -inf),

    fn include(self: *Extent, p: Vec) void {
        self.min = .init(@min(self.min.x, p.x), @min(self.min.y, p.y));
        self.max = .init(@max(self.max.x, p.x), @max(self.max.y, p.y));
    }
    fn accepts(self: *Extent, items: []const Segment) bool {
        for (items) |s| {
            if (s.verb == .close) continue;
            if (!s.isFinite()) return false;
            self.include(s.to);
            if (s.verb == .quad or s.verb == .cubic) self.include(s.c1);
            if (s.verb == .cubic) self.include(s.c2);
        }
        return @as(f64, self.max.x) - self.min.x < std.math.floatMax(f32) and
            @as(f64, self.max.y) - self.min.y < std.math.floatMax(f32);
    }
};

fn between(a: f32, b: f32, c: f32) bool {
    return (a - b) * (c - b) <= 0;
}

/// Each side starts with a move. Retain the final vertex so miter joins and
/// projecting square caps can extend a line instead of adding a new edge.
const Side = struct {
    allocator: Allocator,
    points: List = .empty,

    fn last(self: *Side) *Vec {
        return &self.points.items[self.points.items.len - 1].to;
    }
    fn begin(self: *Side, p: Vec) !void {
        self.points.clearRetainingCapacity();
        try self.points.append(self.allocator, .{ .verb = .move, .to = p });
    }
    fn line(self: *Side, to: Vec) !void {
        try self.points.append(self.allocator, .line(to));
    }
    fn corner(self: *Side, to: Vec, replace: bool) !void {
        if (replace) self.last().* = to else try self.line(to);
    }
    fn reverseInto(self: *Side, dest: *Side) !void {
        const points = self.points.items;
        var i = points.len - 1;
        while (i != 0) : (i -= 1) {
            const p = points[i - 1].to;
            const s = points[i];
            try dest.points.append(dest.allocator, if (s.verb == .quad) .quad(s.c1, p) else .line(p));
        }
    }
    fn flush(self: *Side, outline: *Outline, bounds: *Extent) !void {
        if (!bounds.accepts(self.points.items)) return error.NonFinitePoint;
        for (self.points.items) |s| try outline.push(s);
        try outline.close();
    }

    /// Floater's bound decreases fourfold per conic bisection. Round caps
    /// and joins use a fixed 0.25 logical pixel tolerance even at 2x.
    fn conic(self: *Side, ctrl: Vec, end: Vec, weight: f32) !void {
        const start = self.last().*;
        const a = weight - 1;
        const k = a / (4 * (2 + a));
        var err = start.sub(ctrl.mul(2)).add(end).mul(k).length();
        var power: u8 = 0;
        while (err > 0.25 and power < 4) : (power += 1) err *= 0.25;
        try self.chop(start, ctrl, end, weight, if (weight == 1) 0 else @max(power, 1));
    }
    fn chop(self: *Side, a: Vec, b: Vec, c: Vec, weight: f32, power: u8) Allocator.Error!void {
        if (power == 0) return self.points.append(self.allocator, .quad(b, c));
        const scale = 1 / (1 + weight);
        const w = @sqrt(0.5 + weight * 0.5);
        const wb = b.mul(weight);
        var mid = a.add(wb.mul(2)).add(c).mul(scale).mul(0.5);
        var left = a.add(wb).mul(scale);
        var right = wb.add(c).mul(scale);
        if (between(a.y, b.y, c.y)) {
            if (!between(a.y, mid.y, c.y)) mid.y = if (@abs(mid.y - a.y) < @abs(mid.y - c.y)) a.y else c.y;
            if (!between(a.y, left.y, mid.y)) left.y = a.y;
            if (!between(mid.y, right.y, c.y)) right.y = c.y;
        }
        try self.chop(a, left, mid, w, power - 1);
        try self.chop(mid, right, c, w, power - 1);
    }
    fn cap(self: *Side, style: path.LineCap, pivot: Vec, normal: Vec, stop: Vec, is_line: bool) !void {
        const parallel = normal.normal().neg();
        switch (style) {
            .butt => try self.line(stop),
            .square => {
                try self.corner(pivot.add(normal).add(parallel), is_line);
                try self.line(pivot.sub(normal).add(parallel));
                if (!is_line) try self.line(stop);
            },
            .round => {
                const center = pivot.add(parallel);
                try self.conic(center.add(normal), center, quarter_weight);
                try self.conic(center.sub(normal), stop, quarter_weight);
            },
        }
    }
    fn arc(self: *Side, pivot: Vec, radius: f32, from: Vec, to: Vec, clockwise: bool) !void {
        // Rotate to the starting normal, emit whole quadrants and then
        // the remaining arc with weight cos(theta/2).
        const x = from.dot(to);
        const y = @abs(from.cross(to));
        const stop = Vec.init(x, y);
        const quadrants: usize = if (y == 0 and x < 0) 2 else if (x <= 0) 1 else 0;
        const axes = [_]Vec{ .init(1, 0), .init(0, 1), .init(-1, 0) };
        const axis = from.mul(radius);
        const side = if (clockwise) axis.normal().neg() else axis.normal();
        for (0..quadrants) |i| {
            const start = if (i == 0) axis else side;
            const end = if (i == 0) side else axis.neg();
            try self.conic(pivot.add(start.add(end)), pivot.add(end), quarter_weight);
        }
        const last_axis = axes[quadrants];
        const dot = last_axis.dot(stop);
        if (dot < 1) {
            const weight = @sqrt((1 + dot) * 0.5);
            const ctrl = offset.withLength(last_axis.add(stop), 1 / weight) orelse return;
            if (ctrl.eql(last_axis)) return;
            try self.conic(axis.mul(ctrl.x).add(side.mul(ctrl.y)).add(pivot), axis.mul(x).add(side.mul(y)).add(pivot), weight);
        }
    }
};

/// Stroke an open contour by capping and reversing its second side. For
/// closed contours the two sides become oppositely oriented closed loops.
const Stroker = struct {
    options: path.StrokeOptions,
    radius: f32,
    outer: Side,
    inner: Side,
    bounds: Extent = .{},
    cusps: std.ArrayList(Vec) = .empty,
    first: Vec = .{},
    prev: Vec = .{},
    first_normal: Vec = .{},
    prev_normal: Vec = .{},
    prev_line: bool = false,
    started: bool = false,
    nonzero: bool = false,

    fn deinit(self: *Stroker) void {
        self.outer.points.deinit(self.outer.allocator);
        self.inner.points.deinit(self.inner.allocator);
        self.cusps.deinit(self.outer.allocator);
    }

    fn join(self: *Stroker, next: Vec, is_line: bool, join_style: path.LineJoin) !void {
        const r = self.radius;
        const pivot = self.prev;
        const dot = self.prev_normal.dot(next);
        const style = if (join_style == .miter and self.options.miter_limit <= 1) path.LineJoin.bevel else join_style;
        if (style != .bevel and @abs(1 - dot) <= epsilon) return;
        const miter = style == .miter or style == .miter_clip;
        const reverse = miter and @abs(1 + dot) <= epsilon;
        const cw = reverse or self.prev_normal.cross(next) > 0;
        const outer = if (cw) &self.outer else &self.inner;
        const inner = if (cw) &self.inner else &self.outer;
        const before = if (cw) self.prev_normal else self.prev_normal.neg();
        const after = if (cw) next else next.neg();
        const delta = after.mul(r);
        switch (style) {
            .bevel => try outer.line(pivot.add(delta)),
            .round => try outer.arc(pivot, r, before, after, cw),
            .miter, .miter_clip => {
                const inv_limit = 1 / self.options.miter_limit;
                const sin_half = @sqrt(@max(0, (1 + dot) * 0.5));
                const blunt = reverse or sin_half < inv_limit;
                var mid = if (reverse) after.sub(before).mul(r * 0.5) else if (dot < 0) after.sub(before).normal() else before.add(after);
                if (dot < 0 and !cw) mid = mid.neg();
                if (!blunt) {
                    const tip = if (dot == 0 and inv_limit <= quarter_weight) mid.mul(r) else offset.withLength(mid, r / sin_half) orelse Vec{};
                    try outer.corner(pivot.add(tip), self.prev_line);
                } else if (style == .miter_clip) {
                    mid = offset.withLength(mid, 1) orelse Vec{};
                    const sin = before.cross(mid);
                    const k = if (@abs(sin) <= epsilon) 1 / inv_limit else (1 / inv_limit - before.dot(mid)) / sin;
                    const first_delta = before.mul(r);
                    try outer.corner(pivot.add(first_delta).sub(first_delta.normal().mul(k)), self.prev_line);
                    try outer.line(pivot.add(delta).add(delta.normal().mul(k)));
                }
                if (blunt or !is_line) try outer.line(pivot.add(delta));
            },
        }
        // Routing through the pivot avoids exposing a diagonal on short edges.
        try inner.line(pivot);
        try inner.line(pivot.sub(delta));
    }

    fn begin(self: *Stroker, normal: Vec, is_line: bool, style: path.LineJoin) !void {
        if (!self.started) {
            self.first_normal = normal;
            try self.outer.begin(self.prev.add(normal.mul(self.radius)));
            try self.inner.begin(self.prev.sub(normal.mul(self.radius)));
            self.started = true;
        } else try self.join(normal, is_line, style);
        self.prev_line = is_line;
    }

    fn line(self: *Stroker, to: Vec, style: path.LineJoin, has_next: bool) !void {
        const d = to.sub(self.prev);
        const tiny = @max(@abs(d.x), @abs(d.y)) <= epsilon * 0.125;
        if (tiny and (self.options.line_cap == .butt or self.started or has_next)) return;
        const unit = offset.withLength(d.mul(2), 1);
        if (unit == null and self.options.line_cap == .butt) return;
        const normal = if (unit) |v| v.normal() else Vec.init(1, 0);
        try self.begin(normal, true, style);
        try self.outer.line(to.add(normal.mul(self.radius)));
        try self.inner.line(to.sub(normal.mul(self.radius)));
        self.nonzero = self.nonzero or !to.eql(self.prev);
        self.prev = to;
        self.prev_normal = normal;
    }

    fn bezier(self: *Stroker, s: Segment) !void {
        const e = dash.Edge{ .from = self.prev, .s = s };
        const style = self.options.line_join;
        const ab = self.prev.eql(s.c1);
        if (s.verb == .quad) {
            if (ab or s.c1.eql(s.to)) return self.line(s.to, style, false);
        } else {
            const bc = s.c1.eql(s.c2);
            const cd = s.c2.eql(s.to);
            if ((ab and bc) or (ab and cd) or (bc and cd)) return self.line(s.to, style, false);
        }
        if (offset.linear(e)) {
            // Collinear control polygons may double back one or more times.
            const roots = offset.curvature(e);
            var join_style = style;
            for (roots.items()) |t| {
                const p = e.at(t);
                if (p.eql(e.from) or p.eql(s.to)) continue;
                try self.line(p, join_style, false);
                join_style = .round;
            }
            return self.line(s.to, join_style, false);
        }
        const first = if (s.c1.eql(e.from)) s.c2 else s.c1;
        const last = if (s.verb == .quad or s.c2.eql(s.to)) s.c1 else s.c2;
        const unit = offset.withLength(first.sub(e.from).mul(2), 1) orelse return self.line(s.to, style, false);
        try self.begin(unit.normal(), false, style);
        try offset.append(self.outer.allocator, &self.outer.points, e, self.radius);
        try offset.append(self.inner.allocator, &self.inner.points, e, -self.radius);
        if (offset.cusp(e)) |p| try self.cusps.append(self.outer.allocator, p);
        self.nonzero = true;
        self.prev_normal = (offset.withLength(s.to.sub(last), 1) orelse unit).normal();
        self.prev = s.to;
    }

    fn contour(self: *Stroker, out: *Outline, c: dash.Contour, final: bool) !void {
        self.first = c.start;
        self.prev = c.start;
        self.started = false;
        self.nonzero = false;
        self.cusps.clearRetainingCapacity();
        const style = self.options.line_join;
        var last_line = false;
        var tangent: ?usize = null;
        for (c.segments, 0..) |s, i| {
            last_line = s.verb == .line;
            if (last_line) {
                if (!self.started and tangent == null and self.options.line_cap != .butt and
                    @abs(s.to.x - self.prev.x) <= epsilon * 0.125 and @abs(s.to.y - self.prev.y) <= epsilon * 0.125)
                    tangent = lastTangent(c.segments);
                try self.line(s.to, style, i < (tangent orelse 0));
            } else try self.bezier(s);
        }
        if (c.closed and (!self.prev.eql(c.start) or !self.started)) {
            try self.line(c.start, style, false);
            last_line = true;
        }
        if (!self.started) return;
        if (c.closed and self.nonzero) {
            try self.join(self.first_normal, last_line, style);
            try self.outer.flush(out, &self.bounds);
            try self.outer.begin(self.inner.last().*);
            try self.inner.reverseInto(&self.outer);
        } else {
            const cap = self.options.line_cap;
            try self.outer.cap(cap, self.prev, self.prev_normal.mul(self.radius), self.inner.last().*, final and (last_line or c.closed));
            try self.inner.reverseInto(&self.outer);
            const normal = self.first_normal.mul(self.radius);
            try self.outer.cap(cap, self.first, normal.neg(), self.first.add(normal), self.prev_line);
        }
        try self.outer.flush(out, &self.bounds);
        for (self.cusps.items) |p| {
            const x = Vec.init(self.radius, 0);
            const y = Vec.init(0, self.radius);
            try self.outer.begin(p.add(x));
            try self.outer.conic(p.add(x).add(y), p.add(y), quarter_weight);
            try self.outer.conic(p.sub(x).add(y), p.sub(x), quarter_weight);
            try self.outer.conic(p.sub(x).sub(y), p.sub(y), quarter_weight);
            try self.outer.conic(p.add(x).sub(y), p.add(x), quarter_weight);
            try self.outer.flush(out, &self.bounds);
        }
    }
};

/// The upstream iterator has already advanced its last point to the
/// segment's endpoint when checking for a noncoincident control point.
fn lastTangent(segments: []const Segment) usize {
    var i = segments.len;
    while (i != 0) {
        i -= 1;
        const s = segments[i];
        if ((s.verb == .quad or s.verb == .cubic) and !s.c1.eql(s.to)) return i;
        if (s.verb == .cubic and !s.c2.eql(s.to)) return i;
    }
    return 0;
}

pub fn expand(out: *Outline, segments: []const Segment, options: path.StrokeOptions, pattern: []const Pixels) curve.BuildError!void {
    if (!(options.line_width > 0 and std.math.isFinite(options.line_width)) or segments.len == 0) return;
    // The upstream stroke path builder rejects non-finite bounds as empty.
    var input: Extent = .{};
    if (!input.accepts(segments)) return;
    const allocator = out.allocator;
    var dashed: List = .empty;
    defer dashed.deinit(allocator);
    var filtered: Extent = .{};
    var rest = if (try dash.generate(allocator, segments, pattern, &dashed) and filtered.accepts(dashed.items)) dashed.items else segments;
    var stroker = Stroker{
        .options = options,
        .radius = options.line_width * 0.5,
        .outer = .{ .allocator = allocator },
        .inner = .{ .allocator = allocator },
    };
    defer stroker.deinit();
    while (dash.Contour.next(&rest)) |c| {
        stroker.contour(out, c, rest.len == 0) catch |err| switch (err) {
            // A rejected stroke is empty. Do not retain earlier contours.
            error.NonFinitePoint => {
                out.curves.clearRetainingCapacity();
                out.current = .{};
                out.start = .{};
                return;
            },
            else => return err,
        };
    }
}
