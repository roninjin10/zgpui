//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Stroke outlines, joins and caps adapted from tiny-skia-path 0.12.0
//! src/{stroker,path_builder,path_geometry}.rs. Copyright 2006, 2008
//! The Android Open Source Project, 2011 Google Inc., 2020 Yevhenii
//! Reizner. BSD-3-Clause, see LICENSE.

const std = @import("std");
const z2d = @import("z2d");
const g = @import("geometry.zig");
const offset = @import("offset.zig");
const Point = g.Point;
const Curve = g.Curve;
const Path = g.Path;
const scale = g.scale;
const Join = z2d.options.JoinMode;
const Cap = z2d.options.CapMode;

/// Produce winding contours in user space. The caller transforms the
/// completed outline, preserving the pen through shear and anisotropic scale.
pub fn outline(output: *Path, curves: []const Curve, opts: z2d.painter.StrokeOptions, resolution: f32) g.Error!void {
    const limit: f32 = @floatCast(opts.miter_limit);
    const radius: f32 = @floatCast(opts.line_width * 0.5);
    if (!(radius > 0) or !std.math.isFinite(radius)) return error.UnsupportedPath;
    var state = Stroker{
        .outer = output,
        .inner = .init(output.allocator),
        .cusps = .init(output.allocator),
        .radius = radius,
        .resolution = resolution,
        .tolerance = 1 / (resolution * 4),
        .inv_limit = if (limit > 0) 1 / limit else 1,
        .cap = opts.line_cap_mode,
        .join = if (opts.line_join_mode == .miter and limit <= 1) .bevel else opts.line_join_mode,
    };
    defer state.inner.deinit();
    defer state.cusps.deinit();
    var i: usize = 0;
    while (i < curves.len) {
        const start = i;
        if (curves[i].degree != 0) return error.UnsupportedPath;
        i += 1;
        while (i < curves.len and curves[i].degree != 0) i += 1;
        try state.contour(curves[start..i]);
    }
}

const Stroker = struct {
    outer: *Path,
    inner: Path,
    cusps: Path,
    radius: f32,
    resolution: f32,
    tolerance: f32,
    inv_limit: f32,
    cap: Cap,
    join: Join,
    first: Point = g.zero,
    previous: Point = g.zero,
    first_normal: Point = g.zero,
    prev_normal: Point = g.zero,
    prev_line: bool = false,
    started: bool = false,

    fn contour(self: *Stroker, curves: []const Curve) g.Error!void {
        if (curves.len == 1) return;
        self.inner.curves.clearRetainingCapacity();
        self.cusps.curves.clearRetainingCapacity();
        self.started = false;
        self.first = curves[0].p[0];
        self.previous = self.first;
        const closed = curves[curves.len - 1].close;
        var last_nonzero: usize = 0;
        for (curves[1..], 1..) |c, idx| {
            for (c.p[1 .. c.degree + 1]) |p| {
                if (!g.equal(p, c.p[0])) last_nonzero = idx;
            }
        }
        for (curves[1..], 1..) |c, idx| {
            if (c.close and g.equal(c.p[0], c.end()) and self.started) continue;
            if (c.degree == 1) {
                try self.line(c.end(), idx < last_nonzero);
            } else if (offset.linear(c)) {
                const roots = c.curvature();
                const saved = self.join;
                for (roots.values[0..roots.len]) |t| {
                    const p = c.eval(t);
                    if (g.equal(p, c.p[0]) or g.equal(p, c.end())) continue;
                    try self.line(p, false);
                    self.join = .round;
                }
                try self.line(c.end(), false);
                self.join = saved;
            } else {
                try self.curve(c);
            }
        }
        if (!self.started) return;
        if (closed and last_nonzero != 0) {
            try self.joinAt(self.first_normal, self.prev_line);
            try self.outer.close();
            try self.outer.moveTo(self.inner.last());
            try self.reverseInner();
        } else {
            try self.capAt(self.previous, scale(self.prev_normal, self.radius), self.inner.last());
            try self.reverseInner();
            try self.capAt(self.first, scale(self.first_normal, -self.radius), self.outer.start);
        }
        try self.outer.close();
        for (self.cusps.curves.items) |c| try self.outer.append(c);
    }

    fn reverseInner(self: *Stroker) g.Error!void {
        var n = self.inner.curves.items.len;
        while (n > 1) {
            n -= 1;
            var reverse = self.inner.curves.items[n].reversed();
            reverse.p[0] = self.outer.last();
            try self.outer.append(reverse);
        }
    }

    fn begin(self: *Stroker, normal: Point, is_line: bool) g.Error!void {
        if (self.started) {
            try self.joinAt(normal, is_line);
        } else {
            self.first_normal = normal;
            const v = scale(normal, self.radius);
            try self.outer.moveTo(self.first + v);
            try self.inner.moveTo(self.first - v);
            self.started = true;
        }
        self.prev_line = is_line;
    }

    fn line(self: *Stroker, p: Point, more: bool) g.Error!void {
        const d = p - self.previous;
        if (@reduce(.Max, @abs(d)) <= g.epsilon * self.tolerance and
            (self.cap == .butt or self.started or more)) return;
        const normal = g.withLength(g.perp(scale(d, self.resolution)), 1) orelse
            if (self.cap == .butt) return else Point{ 1, 0 };
        try self.begin(normal, true);
        const v = scale(normal, self.radius);
        try self.outer.lineTo(p + v);
        try self.inner.lineTo(p - v);
        self.prev_normal = normal;
        self.previous = p;
    }

    fn curve(self: *Stroker, c: Curve) g.Error!void {
        const tangent = if (g.equal(c.p[0], c.p[1])) c.p[2] else c.p[1];
        const normal = g.withLength(g.perp(scale(tangent - self.previous, self.resolution)), 1) orelse return self.line(c.end(), false);
        try self.begin(normal, false);
        try offset.append(self.outer, c, self.radius, 1, self.tolerance);
        try offset.append(&self.inner, c, self.radius, -1, self.tolerance);
        if (c.cusp()) |p| try self.circle(p);
        var d = c.end() - c.p[c.degree - 1];
        if (c.degree == 2) {
            d = scale(d, self.resolution);
        } else if (g.equal(d, g.zero) and !g.equal(c.p[0], c.p[1])) {
            d = c.end() - c.p[1];
        }
        self.prev_normal = g.withLength(g.perp(d), 1) orelse normal;
        self.previous = c.end();
    }

    fn circle(self: *Stroker, p: Point) g.Error!void {
        const x: Point = .{ self.radius, 0 };
        const y: Point = .{ 0, self.radius };
        try self.cusps.moveTo(p + x);
        try self.cusps.conicTo(p + x + y, p + y, g.weight);
        try self.cusps.conicTo(p - x + y, p - x, g.weight);
        try self.cusps.conicTo(p - x - y, p - y, g.weight);
        try self.cusps.conicTo(p + x - y, p + x, g.weight);
        try self.cusps.close();
    }

    fn capAt(self: *Stroker, pivot: Point, normal: Point, stop: Point) g.Error!void {
        const along = -g.perp(normal);
        switch (self.cap) {
            .butt => try self.outer.lineTo(stop),
            .round => {
                const center = pivot + along;
                try self.outer.conicTo(center + normal, center, g.weight);
                try self.outer.conicTo(center - normal, stop, g.weight);
            },
            .square => {
                const a = pivot + normal + along;
                if (self.prev_line) self.outer.replaceLast(a) else try self.outer.lineTo(a);
                try self.outer.lineTo(pivot - normal + along);
                if (!self.prev_line) try self.outer.lineTo(stop);
            },
        }
    }

    fn joinAt(self: *Stroker, next: Point, current_line: bool) g.Error!void {
        const pivot = self.previous;
        const dot = g.dot(self.prev_normal, next);
        if (self.join != .bevel and @abs(1 - dot) <= g.epsilon) return;
        const miter = self.join == .miter or self.join == .miter_clip;
        const reversed = miter and @abs(1 + dot) <= g.epsilon;
        const ccw = !reversed and g.cross(self.prev_normal, next) <= 0;
        const outside = if (ccw) &self.inner else self.outer;
        const inside = if (ccw) self.outer else &self.inner;
        const before = if (ccw) -self.prev_normal else self.prev_normal;
        const after = if (ccw) -next else next;
        const r = self.radius;
        const v = scale(after, r);
        switch (self.join) {
            .round => try roundJoin(outside, pivot, before, after, ccw, r),
            .bevel => try outside.lineTo(pivot + v),
            .miter, .miter_clip => {
                const sine = @sqrt(@max(0, (1 + dot) * 0.5));
                var mid = if (dot < 0) g.perp(after - before) else before + after;
                if (dot < 0 and ccw) mid = -mid;
                if (!reversed and sine >= self.inv_limit) {
                    const delta = if (dot == 0 and self.inv_limit <= g.weight) scale(before + after, r) else g.withLength(mid, r / sine) orelse g.zero;
                    if (self.prev_line) outside.replaceLast(pivot + delta) else try outside.lineTo(pivot + delta);
                    if (!current_line) try outside.lineTo(pivot + v);
                } else {
                    if (self.join == .miter_clip) {
                        if (reversed) mid = scale(after - before, r / 2);
                        const unit = g.withLength(mid, 1) orelse g.zero;
                        const sin_beta = g.cross(before, unit);
                        const cos_beta = g.dot(before, unit);
                        const x = if (@abs(sin_beta) <= g.epsilon) 1 / self.inv_limit else (1 / self.inv_limit - cos_beta) / sin_beta;
                        const u = scale(before, r);
                        const a = pivot + u - scale(g.perp(u), x);
                        const b = pivot + v + scale(g.perp(v), x);
                        if (self.prev_line) outside.replaceLast(a) else try outside.lineTo(a);
                        try outside.lineTo(b);
                    }
                    try outside.lineTo(pivot + v);
                }
            },
        }
        try inside.lineTo(pivot);
        try inside.lineTo(pivot - v);
    }
};

fn roundJoin(path: *Path, pivot: Point, before: Point, after: Point, ccw: bool, r: f32) g.Error!void {
    const x = g.dot(before, after);
    const y = @abs(g.cross(before, after));
    const matrix = g.Matrix{
        .x = scale(before, r),
        .y = scale(g.perp(before), if (ccw) r else -r),
        .translation = pivot,
    };
    const quadrant: usize = if (y == 0) 2 else if (x <= 0) 1 else 0;
    const points = [_]Point{ .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 }, .{ -1, 1 }, .{ -1, 0 } };
    for (0..quadrant) |i| {
        try path.conicTo(matrix.map(points[2 * i + 1]), matrix.map(points[2 * i + 2]), g.weight);
    }
    const last = points[2 * quadrant];
    const end: Point = .{ x, y };
    const dot = g.dot(last, end);
    if (dot < 1) {
        const w = @sqrt((1 + dot) * 0.5);
        const ctrl = g.withLength(last + end, 1 / w) orelse return;
        if (!g.equal(ctrl, last)) try path.conicTo(matrix.map(ctrl), matrix.map(end), w);
    }
}
