//! Dual-ray antialiasing for the WebGL2 fallback. Uses GPUI's binned
//! monotone curves and the reference winding rules in path/tests.zig.
const std = @import("std");
const path = @import("../path.zig");
const Vec = path.PathPoint;
const Curve = path.PathCurve;

fn rayHit(c: Curve, target: f32, horizontal: bool) f32 {
    const a = if (horizontal) c.a.y else c.a.x;
    const b = if (horizontal) c.b.y else c.b.x;
    const offset = target - if (horizontal) c.p0.y else c.p0.x;
    // b has the same sign as the monotone segment's derivative.
    const t = if (a == 0) offset / b else 2 * offset / (b + std.math.copysign(@sqrt(@max(0, b * b + 4 * a * offset)), b));
    const hit = c.sample(if (offset == 0) 0 else std.math.clamp(t, 0, 1));
    return if (horizontal) hit.x else hit.y;
}

const Rays = struct {
    winding: Vec = .{},
    weight: Vec = .{},

    fn crossRay(winding: *f32, weight: *f32, distance: f32, sign: f32) void {
        winding.* += sign * std.math.clamp(distance + 0.5, 0, 1);
        weight.* = @max(weight.*, 1 - 2 * @abs(distance));
    }
    fn add(self: *Rays, c: Curve, p: Vec) void {
        if (c.p0.y <= p.y and p.y < c.p1.y) {
            if (c.maxX() <= p.x - 0.5) {
                self.winding.x += c.sign;
            } else if (c.minX() < p.x + 0.5) {
                crossRay(&self.winding.x, &self.weight.x, p.x - rayHit(c, p.y, true), c.sign);
            }
        }
        if (c.minX() <= p.x and p.x < c.maxX()) {
            const sign = if (c.p1.x > c.p0.x) -c.sign else c.sign;
            if (c.p1.y <= p.y - 0.5) {
                self.winding.y += sign;
            } else if (c.p0.y < p.y + 0.5) {
                crossRay(&self.winding.y, &self.weight.y, p.y - rayHit(c, p.x, false), sign);
            }
        }
    }
    fn correct(self: *Rays, end: Vec, step: f32, ref: Vec, p: Vec) void {
        if (end.x <= ref.x) {
            if (end.y <= p.y) self.winding.x -= step;
            if (end.y <= ref.y) self.winding.x += step;
        }
        if (end.y <= ref.y and end.x <= p.x) self.winding.y += step;
    }
    fn coverage(self: Rays, even_odd: bool) f32 {
        const w = self.winding;
        const weighted = @abs(w.dot(self.weight)) / @max(self.weight.x + self.weight.y, 1.0 / 65536.0);
        const amount = @max(weighted, @min(@abs(w.x), @abs(w.y)));
        return if (even_odd) 1 - @abs(1 - @mod(amount, 2)) else @min(amount, 1);
    }
};

pub fn fill(tiles: *const path.PathTiles, tile: path.PathTile, even_odd: bool, x: i32, y: i32, width: usize, out: []u8) void {
    if (tile.curve_count == 0) {
        @memset(out, 255);
        return;
    }
    const curves = tiles.curves()[tile.curve_start..][0..tile.curve_count];
    const backdrop: f32 = @floatFromInt(tile.backdrop);
    for (out, 0..) |*alpha, i| {
        const p = Vec.init(@as(f32, @floatFromInt(x + @as(i32, @intCast(i % width)))) + 0.5, @as(f32, @floatFromInt(y + @as(i32, @intCast(i / width)))) + 0.5);
        var rays = Rays{ .winding = .init(backdrop, backdrop) };
        for (curves) |curve| {
            if (curve.minX() >= p.x + 0.5) break;
            if (curve.p0.y >= p.y + 0.5) continue;
            rays.add(curve, p);
            rays.correct(curve.p0, curve.sign, tile.reference, p);
            rays.correct(curve.p1, -curve.sign, tile.reference, p);
        }
        alpha.* = @intFromFloat(@round(255 * rays.coverage(even_odd)));
    }
}
