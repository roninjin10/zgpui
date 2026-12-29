//! Zig rewrite under Apache-2.0 of the SVG builder behavior used in
//! crates/gpui/src/path.rs, with standalone SVG path-data parsing.
//! Arc conversion follows SVG F.6 and lyon_geom 1.0.20 / lyon_path 1.0.19.
const std = @import("std");
const curve = @import("curve.zig");
const Vec = curve.Vec;
const math = std.math;
const Builder = @import("../path.zig").PathBuilder;
pub const SvgError = curve.BuildError || error{InvalidSvgPath};

/// Euclid's polynomial is significant near multiples of 45 degrees, where
/// the number of quadratics changes.
fn fastAngle(p: Vec) f32 {
    const x = @abs(p.x);
    const y = @abs(p.y);
    const a = @min(x, y) / @max(x, y);
    const s = a * a;
    var result = ((-0.0464964749 * s + 0.15931422) * s - 0.327622764) * s * a + a;
    if (y > x) result = math.pi / 2.0 - result;
    if (p.x < 0) result = math.pi - result;
    return if (p.y < 0) -result else result;
}
const Ellipse = struct {
    center: Vec,
    rx: f32,
    ry: f32,
    cos: f32,
    sin: f32,

    fn point(self: Ellipse, a: f32) Vec {
        return self.center.add(Vec.init(self.rx * @cos(a), self.ry * @sin(a)).rotate(self.cos, self.sin));
    }
    fn tangent(self: Ellipse, a: f32) Vec {
        return Vec.init(-self.rx * @sin(a), self.ry * @cos(a)).rotate(self.cos, self.sin);
    }
};

/// Lyon's center-form builder recomputes the angle from the current point.
pub fn arc(builder: *Builder, radii: Vec, degrees: f32, large: bool, sweep: bool, to: Vec) curve.BuildError!void {
    const from = builder.current;
    if (!from.isFinite() or !radii.isFinite() or !to.isFinite() or !math.isFinite(degrees)) return error.NonFinitePoint;
    var rx = @abs(radii.x);
    var ry = @abs(radii.y);
    if (rx <= 1e-4 or ry <= 1e-4 or from.eql(to)) return builder.push(.line(to));
    const rotation = degrees * (math.pi / 180.0);
    const phi = @rem(rotation, @as(f32, math.tau));
    const cos = @cos(phi);
    const sin = @sin(phi);
    const p = from.sub(to).mul(0.5).rotate(cos, -sin);
    const rf = p.x * p.x / (rx * rx) + p.y * p.y / (ry * ry);
    if (rf > 1) {
        const factor = @sqrt(rf);
        rx *= factor;
        ry *= factor;
    }
    const product = rx * ry;
    const rxpy = rx * p.y;
    const rypx = ry * p.x;
    const sum = rxpy * rxpy + rypx * rypx;
    const ratio = (product * product - sum) / sum;
    const sign: f32 = if (large == sweep) -1 else 1;
    const k = sign * @sqrt(@abs(ratio));
    const c = Vec.init(k * rxpy / ry, -k * rypx / rx);
    const center = c.rotate(cos, sin).add(from.add(to).mul(0.5));
    if (!center.isFinite() or !math.isFinite(rx) or !math.isFinite(ry)) return error.NonFinitePoint;
    const u = Vec.init((p.x - c.x) / rx, (p.y - c.y) / ry);
    const v = Vec.init((-p.x - c.x) / rx, (-p.y - c.y) / ry);
    const delta = from.sub(center);
    if (@abs(delta.x) < 1e-6 and @abs(delta.y) < 1e-6) return;
    const start = fastAngle(delta) - rotation;
    var angle = @rem(fastAngle(v) - fastAngle(u), @as(f32, math.tau));
    if (sweep and angle < 0) angle += math.tau;
    if (!sweep and angle > 0) angle -= math.tau;
    if (!math.isFinite(start) or !math.isFinite(angle)) return error.NonFinitePoint;
    const ellipse = Ellipse{ .center = center, .rx = rx, .ry = ry, .cos = @cos(rotation), .sin = @sin(rotation) };
    const count: usize = @intFromFloat(@ceil(@abs(angle) / (math.pi / 4.0)));
    // Prepare the complete arc before modifying the builder.
    var pieces: [9]curve.Segment = undefined;
    var n: usize = 0;
    const first = ellipse.point(start);
    if (!builder.open or first.sub(from).lenSq() > 0.01) {
        pieces[n] = .{ .verb = if (builder.open) .line else .move, .to = first };
        n += 1;
    }
    if (count != 0) {
        const step = angle / @as(f32, @floatFromInt(count));
        const alpha = @tan(step * 0.5);
        for (0..count) |i| {
            const a = start + step * @as(f32, @floatFromInt(i));
            const b = start + step * @as(f32, @floatFromInt(i + 1));
            const ctrl = ellipse.point(a).add(ellipse.tangent(a).mul(alpha));
            pieces[n] = .quad(ctrl, ellipse.point(b));
            n += 1;
        }
    }
    for (pieces[0..n]) |piece| if (!piece.isFinite()) return error.NonFinitePoint;
    try builder.commands.ensureUnusedCapacity(builder.allocator, n + 1);
    for (pieces[0..n]) |piece| try builder.push(piece);
}

/// Convert SVG endpoint notation in the unit circle. Normalize the half
/// chord in f64 so squaring even the smallest/largest f32 ratios is safe.
/// Sample relative to the first point to avoid subtracting a distant center
/// from a large radius when the sweep is very small.
fn svgArc(builder: *Builder, radii: Vec, degrees: f32, large: bool, sweep: bool, to: Vec) SvgError!void {
    const from = builder.current;
    if (!to.isFinite()) return error.NonFinitePoint;
    if (from.eql(to)) return;
    if (radii.x == 0 or radii.y == 0) return builder.push(.line(to));
    var rx: f64 = @abs(radii.x);
    var ry: f64 = @abs(radii.y);
    const phi = @rem(@as(f64, degrees), 360) * (math.pi / 180.0);
    const cos = @cos(phi);
    const sin = @sin(phi);
    const dx = (@as(f64, from.x) - to.x) * 0.5;
    const dy = (@as(f64, from.y) - to.y) * 0.5;
    const x = (cos * dx + sin * dy) / rx;
    const y = (cos * dy - sin * dx) / ry;
    const length = @sqrt(x * x + y * y);
    const d = @min(1, length);
    if (length > 1) {
        rx *= length;
        ry *= length;
    }
    const h = @sqrt((1 - d) * (1 + d));
    const signed_h = if (large == sweep) -h else h;
    const ux = (x * d - y * signed_h) / length;
    const uy = (y * d + x * signed_h) / length;
    const minor = 2 * math.atan2(d, h);
    const angle = if (large) math.tau - minor else minor;
    // The half-chord of a quadrant may round by one ulp.
    const count: usize = @intFromFloat(@max(1, @ceil(angle / (math.pi / 4.0) - 1e-14)));
    const step = (if (sweep) angle else -angle) / @as(f64, @floatFromInt(count));
    const alpha = @tan(step * 0.5);
    var px: f64 = from.x;
    var py: f64 = from.y;
    var vx = ux;
    var vy = uy;
    for (1..count + 1) |i| {
        const ctrl = Vec.init(@floatCast(px - alpha * (cos * rx * vy + sin * ry * vx)), @floatCast(py + alpha * (cos * ry * vx - sin * rx * vy)));
        const theta = step * @as(f64, @floatFromInt(i));
        const half_sin = @sin(theta * 0.5);
        const cos_minus_one = -2 * half_sin * half_sin;
        const sx = cos_minus_one * ux - @sin(theta) * uy;
        const sy = cos_minus_one * uy + @sin(theta) * ux;
        px = from.x + (cos * rx * sx - sin * ry * sy);
        py = from.y + (sin * rx * sx + cos * ry * sy);
        vx = ux + sx;
        vy = uy + sy;
        const end = if (i == count) to else Vec.init(@floatCast(px), @floatCast(py));
        if (!ctrl.isFinite() or !end.isFinite()) return error.NonFinitePoint;
        try builder.push(.quad(ctrl, end));
    }
}

const Scanner = struct {
    data: []const u8,
    i: usize = 0,
    comma_allowed: bool = false,

    fn peek(s: *const Scanner) u8 {
        return if (s.i < s.data.len) s.data[s.i] else 0;
    }
    fn space(s: *Scanner) void {
        while (switch (s.peek()) {
            ' ', '\t', '\r', '\n' => true,
            else => false,
        }) s.i += 1;
    }
    fn separator(s: *Scanner) void {
        s.space();
        if (s.comma_allowed and s.peek() == ',') {
            s.i += 1;
            s.space();
        }
        s.comma_allowed = true;
    }
    fn digits(s: *Scanner) usize {
        const start = s.i;
        while (std.ascii.isDigit(s.peek())) s.i += 1;
        return s.i - start;
    }
    fn number(s: *Scanner) SvgError!f32 {
        s.separator();
        const start = s.i;
        if (s.peek() == '-' or s.peek() == '+') s.i += 1;
        var n = s.digits();
        if (s.peek() == '.') {
            s.i += 1;
            n += s.digits();
        }
        if (n == 0) return error.InvalidSvgPath;
        if (s.peek() == 'e' or s.peek() == 'E') {
            s.i += 1;
            if (s.peek() == '-' or s.peek() == '+') s.i += 1;
            if (s.digits() == 0) return error.InvalidSvgPath;
        }
        const value = std.fmt.parseFloat(f32, s.data[start..s.i]) catch return error.InvalidSvgPath;
        return if (math.isFinite(value)) value else error.NonFinitePoint;
    }
    fn flag(s: *Scanner) SvgError!bool {
        s.separator();
        const ch = s.peek();
        if (ch != '0' and ch != '1') return error.InvalidSvgPath;
        s.i += 1;
        return ch == '1';
    }
    fn pair(s: *Scanner, origin: Vec) SvgError!Vec {
        const x = try s.number();
        const y = try s.number();
        return origin.add(.init(x, y));
    }
};

/// All SVG path commands, including implied repetitions, adjacent signs and
/// decimals, compressed arc flags, and smooth reflection by command family.
pub fn parse(builder: *Builder, data: []const u8) SvgError!void {
    var s = Scanner{ .data = data };
    var cmd: u8 = 0;
    var prev: u8 = 0;
    var control: Vec = .{};
    while (true) {
        s.space();
        if (s.i == data.len) return;
        if (std.ascii.isAlphabetic(s.peek())) {
            cmd = s.peek();
            s.i += 1;
            s.comma_allowed = false;
        }
        const op = std.ascii.toUpper(cmd);
        if (prev == 0 and op != 'M') return error.InvalidSvgPath;
        const p = if (prev == 0) Vec{} else builder.current;
        const relative = std.ascii.isLower(cmd);
        const origin = if (relative) p else Vec{};
        switch (op) {
            'M' => {
                try builder.push(.{ .verb = .move, .to = try s.pair(origin) });
                cmd = if (relative) 'l' else 'L';
            },
            'L' => try builder.push(.line(try s.pair(origin))),
            'H' => try builder.push(.line(.init(origin.x + try s.number(), p.y))),
            'V' => try builder.push(.line(.init(p.x, origin.y + try s.number()))),
            'Q', 'T' => {
                control = if (op == 'Q') try s.pair(origin) else if (prev == 'Q' or prev == 'T') p.mul(2).sub(control) else p;
                try builder.push(.quad(control, try s.pair(origin)));
            },
            'C', 'S' => {
                const first = if (op == 'C') try s.pair(origin) else if (prev == 'C' or prev == 'S') p.mul(2).sub(control) else p;
                control = try s.pair(origin);
                try builder.push(.cubic(first, control, try s.pair(origin)));
            },
            'A' => {
                const radii = try s.pair(.{});
                const degrees = try s.number();
                const large = try s.flag();
                const sweep = try s.flag();
                const end = try s.pair(origin);
                try svgArc(builder, radii, degrees, large, sweep, end);
            },
            'Z' => {
                try builder.close();
                cmd = 0;
            },
            else => return error.InvalidSvgPath,
        }
        if (!builder.current.isFinite() or !control.isFinite() or !builder.commands.items[builder.commands.items.len - 1].isFinite()) return error.NonFinitePoint;
        prev = op;
    }
}
