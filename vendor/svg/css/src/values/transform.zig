// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Transforms: CSS Transforms 1 and 2.
//!
//! `transform: translate(50%, 10px) rotate(30deg)`, the individual
//! `translate`, `rotate` and `scale` properties, and `transform-origin`,
//! read and made into a 4x4 matrix.
//!
//! ## Read from the text, not into a struct
//!
//! A transform function's arguments may be math functions --
//! `translate(calc(50% - 1em))` is ordinary -- and a parsed `Calc` is a
//! couple of kilobytes, which a list of a dozen functions of up to sixteen
//! arguments cannot hold as values. So a transform list is checked once,
//! with `parse`, and read again from its text by `matrix`, which is what a
//! consumer wants of it anyway: one matrix, given what a percentage is of
//! and what a relative length needs. Nothing here allocates.
//!
//! ## The matrix
//!
//! Column-major, which is the order `matrix3d()` writes its sixteen numbers
//! in, so `Matrix.m` is exactly what `matrix3d(...)` of it would say. A
//! point is a column vector and a list applies left to right as written:
//! `translate(10px) rotate(90deg)` rotates about the translated origin,
//! which is the matrix product in that order.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const values = @import("../values.zig");
const angle = @import("angle.zig");
const calc = @import("calc.zig");
const split = @import("split.zig");
const position = @import("position.zig");

/// A 4x4 matrix, column-major: `m[column * 4 + row]`.
pub const Matrix = struct {
    m: [16]f64,

    pub const identity: Matrix = .{ .m = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };

    /// `self * other`: `other` applied first, then `self`.
    pub fn mul(self: Matrix, other: Matrix) Matrix {
        var out: Matrix = undefined;
        for (0..4) |col| {
            for (0..4) |row| {
                var sum: f64 = 0;
                for (0..4) |k| sum += self.m[k * 4 + row] * other.m[col * 4 + k];
                out.m[col * 4 + row] = sum;
            }
        }
        return out;
    }

    fn translation(x: f64, y: f64, z: f64) Matrix {
        var t = identity;
        t.m[12] = x;
        t.m[13] = y;
        t.m[14] = z;
        return t;
    }

    fn scaling(x: f64, y: f64, z: f64) Matrix {
        var s = identity;
        s.m[0] = x;
        s.m[5] = y;
        s.m[10] = z;
        return s;
    }

    /// A rotation by `degrees` about the axis `(x, y, z)`, which need not
    /// be of unit length: Rodrigues' formula, which is what CSS Transforms 2
    /// §16's matrix for `rotate3d()` is written out from. An axis of no
    /// length is no rotation, as the specification says.
    fn rotation(x: f64, y: f64, z: f64, degrees: f64) Matrix {
        const len = @sqrt(x * x + y * y + z * z);
        if (len == 0) return identity;
        const ux = x / len;
        const uy = y / len;
        const uz = z / len;
        const a = degrees * std.math.pi / 180;
        const s = @sin(a);
        const c = @cos(a);
        const t = 1 - c;
        // Written as rows, stored as columns.
        const r = [3][3]f64{
            .{ t * ux * ux + c, t * ux * uy - s * uz, t * ux * uz + s * uy },
            .{ t * ux * uy + s * uz, t * uy * uy + c, t * uy * uz - s * ux },
            .{ t * ux * uz - s * uy, t * uy * uz + s * ux, t * uz * uz + c },
        };
        var out = identity;
        for (0..3) |row| {
            for (0..3) |col| out.m[col * 4 + row] = r[row][col];
        }
        return out;
    }

    /// Whether it is a 2D transform, which `affine` can say as six numbers.
    pub fn is2d(self: Matrix) bool {
        const m = self.m;
        return m[2] == 0 and m[3] == 0 and m[6] == 0 and m[7] == 0 and
            m[8] == 0 and m[9] == 0 and m[10] == 1 and m[11] == 0 and
            m[14] == 0 and m[15] == 1;
    }

    /// `a b c d e f`, as `matrix()` and SVG's `transform` attribute write a
    /// 2D transform, or null for one that is not.
    pub fn affine(self: Matrix) ?[6]f64 {
        if (!self.is2d()) return null;
        return .{ self.m[0], self.m[1], self.m[4], self.m[5], self.m[12], self.m[13] };
    }

    /// Where a point goes, perspective divide and all.
    pub fn apply(self: Matrix, x: f64, y: f64, z: f64) [3]f64 {
        const m = self.m;
        const w = m[3] * x + m[7] * y + m[11] * z + m[15];
        return .{
            (m[0] * x + m[4] * y + m[8] * z + m[12]) / w,
            (m[1] * x + m[5] * y + m[9] * z + m[13]) / w,
            (m[2] * x + m[6] * y + m[10] * z + m[14]) / w,
        };
    }
};

/// The box a percentage in a transform is of: the reference box
/// `transform-box` chose, which is layout's to know.
pub const Box = struct {
    width: f64 = 0,
    height: f64 = 0,
};

const Kind = enum {
    matrix,
    matrix3d,
    translate,
    translate_x,
    translate_y,
    translate_z,
    translate3d,
    scale,
    scale_x,
    scale_y,
    scale_z,
    scale3d,
    rotate,
    rotate_x,
    rotate_y,
    rotate_z,
    rotate3d,
    skew,
    skew_x,
    skew_y,
    perspective,
};

const names = std.StaticStringMapWithEql(Kind, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "matrix", .matrix },
    .{ "matrix3d", .matrix3d },
    .{ "translate", .translate },
    .{ "translatex", .translate_x },
    .{ "translatey", .translate_y },
    .{ "translatez", .translate_z },
    .{ "translate3d", .translate3d },
    .{ "scale", .scale },
    .{ "scalex", .scale_x },
    .{ "scaley", .scale_y },
    .{ "scalez", .scale_z },
    .{ "scale3d", .scale3d },
    .{ "rotate", .rotate },
    .{ "rotatex", .rotate_x },
    .{ "rotatey", .rotate_y },
    .{ "rotatez", .rotate_z },
    .{ "rotate3d", .rotate3d },
    .{ "skew", .skew },
    .{ "skewx", .skew_x },
    .{ "skewy", .skew_y },
    .{ "perspective", .perspective },
});

/// What one argument has to be.
const Arg = enum {
    number,
    /// A number or a percentage, which `scale()` takes: `50%` is `0.5`.
    number_percentage,
    /// A length or a percentage of the box along that function's axis.
    length_percentage,
    /// A length alone: the z axis, which a box has no depth along.
    length,
    angle,
};

/// The most arguments a function has, which is `matrix3d()`'s sixteen.
const max_args = 16;

fn signature(kind: Kind) struct { args: []const Arg, min: usize } {
    const n = Arg.number;
    const np = Arg.number_percentage;
    const lp = Arg.length_percentage;
    const a = Arg.angle;
    return switch (kind) {
        .matrix => .{ .args = &.{ n, n, n, n, n, n }, .min = 6 },
        .matrix3d => .{ .args = &@as([16]Arg, @splat(n)), .min = 16 },
        .translate => .{ .args = &.{ lp, lp }, .min = 1 },
        .translate_x, .translate_y => .{ .args = &.{lp}, .min = 1 },
        .translate_z => .{ .args = &.{.length}, .min = 1 },
        .translate3d => .{ .args = &.{ lp, lp, .length }, .min = 3 },
        .scale => .{ .args = &.{ np, np }, .min = 1 },
        .scale_x, .scale_y, .scale_z => .{ .args = &.{np}, .min = 1 },
        .scale3d => .{ .args = &.{ np, np, np }, .min = 3 },
        .rotate, .rotate_x, .rotate_y, .rotate_z => .{ .args = &.{a}, .min = 1 },
        .rotate3d => .{ .args = &.{ n, n, n, a }, .min = 4 },
        .skew => .{ .args = &.{ a, a }, .min = 1 },
        .skew_x, .skew_y => .{ .args = &.{a}, .min = 1 },
        // `perspective(none)` is read separately.
        .perspective => .{ .args = &.{.length}, .min = 1 },
    };
}

/// One argument's value: a number, pixels, or degrees. Null when it is not
/// what `want` asks for.
fn argument(text: []const u8, want: Arg, ctx: values.Context, whole: f64) ?f64 {
    const t = std.mem.trim(u8, text, " \t\r\n\x0c");
    switch (want) {
        .number => return values.parseNumber(t) orelse mathOf(t, .number, ctx, whole),
        .number_percentage => {
            if (values.parseNumber(t)) |v| return v;
            if (values.parsePercentage(t)) |p| return p.value / 100;
            return mathOf(t, .number, ctx, whole);
        },
        .length_percentage => {
            const m = values.parseMeasure(t) orelse return null;
            return m.resolve(ctx, whole);
        },
        .length => {
            const m = values.parseMeasure(t) orelse return null;
            if (m == .percentage) return null;
            if (m == .calc and m.calc.has_percentage) return null;
            return m.resolve(ctx, 0);
        },
        .angle => {
            // A bare zero stands for `0deg` in a transform function, which
            // CSS Transforms keeps for compatibility.
            if (angle.parse(t, .allow)) |a| return a.degrees;
            return mathOf(t, .angle, ctx, whole);
        },
    }
}

fn mathOf(text: []const u8, kind: calc.Type, ctx: values.Context, whole: f64) ?f64 {
    if (!calc.looksLikeCalc(text)) return null;
    const c = calc.parse(text) catch return null;
    if (c.kind() != kind) return null;
    return c.resolve(ctx, whole);
}

/// The transform functions of a list, one at a time: each name and the
/// text of its arguments.
const Functions = struct {
    text: []const u8,
    t: tokenizer.Tokenizer,

    fn init(text: []const u8) Functions {
        return .{ .text = text, .t = .init(text) };
    }

    const Item = struct { kind: Kind, arguments: []const u8 };

    /// The next function, null at the end, or an error for anything that
    /// is not one.
    fn next(self: *Functions) error{Invalid}!?Item {
        var tok = self.t.next();
        while (tok.tag == .whitespace) tok = self.t.next();
        if (tok.tag == .eof) return null;
        if (tok.tag != .function) return error.Invalid;
        const kind = names.get(tok.value.slice(self.text)) orelse return error.Invalid;
        const open = self.t.pos;
        var depth: usize = 1;
        while (true) {
            const inner = self.t.next();
            switch (inner.tag) {
                .eof => return error.Invalid,
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => {
                    depth -= 1;
                    if (depth == 0) return .{ .kind = kind, .arguments = self.text[open..inner.loc.start] };
                },
                else => {},
            }
        }
    }
};

/// Whether `text` is a `<transform-list>`, or `none`.
pub fn parse(text: []const u8) bool {
    return matrix(text, .{}, .{}) != null;
}

/// The matrix a `transform` value comes to, given what its relative
/// lengths need and the box its percentages are of. `none` is the
/// identity; null is a value that is not a transform.
pub fn matrix(text: []const u8, ctx: values.Context, box: Box) ?Matrix {
    if (split.isKeyword(text, "none")) return .identity;
    var it: Functions = .init(text);
    var out: Matrix = .identity;
    var any = false;
    while (it.next() catch return null) |f| {
        out = out.mul(function(f.kind, f.arguments, ctx, box) orelse return null);
        any = true;
    }
    return if (any) out else null;
}

fn function(kind: Kind, arguments: []const u8, ctx: values.Context, box: Box) ?Matrix {
    if (kind == .perspective and split.isKeyword(arguments, "none")) return .identity;
    const sig = signature(kind);
    var v: [max_args]f64 = undefined;
    var n: usize = 0;
    var items: split.Items = .init(arguments);
    while (items.next()) |item| {
        if (n == sig.args.len) return null;
        // A percentage in `translate()` is of the box along its own axis.
        const whole = switch (kind) {
            .translate, .translate3d => if (n == 0) box.width else box.height,
            .translate_x => box.width,
            .translate_y => box.height,
            else => 0,
        };
        v[n] = argument(item, sig.args[n], ctx, whole) orelse return null;
        n += 1;
    }
    if (n < sig.min) return null;

    return switch (kind) {
        .matrix => .{ .m = .{ v[0], v[1], 0, 0, v[2], v[3], 0, 0, 0, 0, 1, 0, v[4], v[5], 0, 1 } },
        .matrix3d => .{ .m = v },
        .translate => Matrix.translation(v[0], if (n > 1) v[1] else 0, 0),
        .translate_x => Matrix.translation(v[0], 0, 0),
        .translate_y => Matrix.translation(0, v[0], 0),
        .translate_z => Matrix.translation(0, 0, v[0]),
        .translate3d => Matrix.translation(v[0], v[1], v[2]),
        .scale => Matrix.scaling(v[0], if (n > 1) v[1] else v[0], 1),
        .scale_x => Matrix.scaling(v[0], 1, 1),
        .scale_y => Matrix.scaling(1, v[0], 1),
        .scale_z => Matrix.scaling(1, 1, v[0]),
        .scale3d => Matrix.scaling(v[0], v[1], v[2]),
        .rotate, .rotate_z => Matrix.rotation(0, 0, 1, v[0]),
        .rotate_x => Matrix.rotation(1, 0, 0, v[0]),
        .rotate_y => Matrix.rotation(0, 1, 0, v[0]),
        .rotate3d => Matrix.rotation(v[0], v[1], v[2], v[3]),
        .skew, .skew_x, .skew_y => blk: {
            const ax = if (kind == .skew_y) 0 else v[0];
            const ay = if (kind == .skew_y) v[0] else if (kind == .skew and n > 1) v[1] else 0;
            var s = Matrix.identity;
            s.m[4] = @tan(ax * std.math.pi / 180);
            s.m[1] = @tan(ay * std.math.pi / 180);
            break :blk s;
        },
        .perspective => blk: {
            if (v[0] < 0) return null;
            // CSS Transforms 2 §12.2: a distance under a pixel is a pixel,
            // so that a zero cannot divide.
            var p = Matrix.identity;
            p.m[11] = -1 / @max(v[0], 1);
            break :blk p;
        },
    };
}

/// `translate: <x> [<y> [<z>]]`, CSS Transforms 2 §5.
pub fn translate(text: []const u8, ctx: values.Context, box: Box) ?Matrix {
    if (split.isKeyword(text, "none")) return .identity;
    var parts: [4][]const u8 = undefined;
    const n = (split.collect(text, &parts) orelse return null).len;
    if (n == 0 or n > 3) return null;
    const x = argument(parts[0], .length_percentage, ctx, box.width) orelse return null;
    const y = if (n > 1) argument(parts[1], .length_percentage, ctx, box.height) orelse return null else 0;
    const z = if (n > 2) argument(parts[2], .length, ctx, 0) orelse return null else 0;
    return Matrix.translation(x, y, z);
}

/// `rotate: <angle> | [x | y | z | <number>{3}] && <angle>`, §5.
pub fn rotate(text: []const u8, ctx: values.Context) ?Matrix {
    if (split.isKeyword(text, "none")) return .identity;
    var parts: [5][]const u8 = undefined;
    const got = split.collect(text, &parts) orelse return null;
    const n = got.len;
    if (n == 0) return null;
    if (n == 1) return Matrix.rotation(0, 0, 1, argument(parts[0], .angle, ctx, 0) orelse return null);
    // The angle may come first or last.
    const angle_first = argument(parts[0], .angle, ctx, 0) != null;
    const a = argument(if (angle_first) parts[0] else parts[n - 1], .angle, ctx, 0) orelse return null;
    const axis = if (angle_first) parts[1..n] else parts[0 .. n - 1];
    if (axis.len == 1) {
        if (split.isKeyword(axis[0], "x")) return Matrix.rotation(1, 0, 0, a);
        if (split.isKeyword(axis[0], "y")) return Matrix.rotation(0, 1, 0, a);
        if (split.isKeyword(axis[0], "z")) return Matrix.rotation(0, 0, 1, a);
        return null;
    }
    if (axis.len != 3) return null;
    var xyz: [3]f64 = undefined;
    for (axis, 0..) |part, i| xyz[i] = argument(part, .number, ctx, 0) orelse return null;
    return Matrix.rotation(xyz[0], xyz[1], xyz[2], a);
}

/// `scale: [<number> | <percentage>]{1,3}`, §5. One value scales both
/// axes of the plane; the z axis is 1 unless it is given.
pub fn scale(text: []const u8, ctx: values.Context) ?Matrix {
    if (split.isKeyword(text, "none")) return .identity;
    var parts: [4][]const u8 = undefined;
    const n = (split.collect(text, &parts) orelse return null).len;
    if (n == 0 or n > 3) return null;
    const x = argument(parts[0], .number_percentage, ctx, 0) orelse return null;
    const y = if (n > 1) argument(parts[1], .number_percentage, ctx, 0) orelse return null else x;
    const z = if (n > 2) argument(parts[2], .number_percentage, ctx, 0) orelse return null else 1;
    return Matrix.scaling(x, y, z);
}

/// `transform-origin: <position> <length>?`, as a point in the box, the
/// z axis included.
pub fn origin(text: []const u8, ctx: values.Context, box: Box) ?[3]f64 {
    var parts: [4][]const u8 = undefined;
    const got = split.collect(text, &parts) orelse return null;
    if (got.len == 0) return null;
    // A third value is a length along z; two may be the position alone or,
    // in the grammar's one-value-and-z form, not -- the position parser is
    // what says which.
    var z: f64 = 0;
    var plane = got;
    if (got.len == 3) {
        z = argument(got[2], .length, ctx, 0) orelse return null;
        plane = got[0..2];
    }
    const p = position.fromParts(plane, .value) orelse return null;
    const at = p.resolve(ctx, box.width, box.height);
    return .{ at.x, at.y, z };
}

/// What each of the transform properties says, as written.
pub const Parts = struct {
    transform: []const u8 = "none",
    translate: []const u8 = "none",
    rotate: []const u8 = "none",
    scale: []const u8 = "none",
    origin: []const u8 = "50% 50%",
};

/// The whole transform of an element, CSS Transforms 2 §6: moved to the
/// origin, then translated, rotated, scaled and transformed as the
/// properties say in that order, and moved back. Null when any of them is
/// not a value its property takes.
pub fn compose(parts: Parts, ctx: values.Context, box: Box) ?Matrix {
    const o = origin(parts.origin, ctx, box) orelse return null;
    return Matrix.translation(o[0], o[1], o[2])
        .mul(translate(parts.translate, ctx, box) orelse return null)
        .mul(rotate(parts.rotate, ctx) orelse return null)
        .mul(scale(parts.scale, ctx) orelse return null)
        .mul(matrix(parts.transform, ctx, box) orelse return null)
        .mul(Matrix.translation(-o[0], -o[1], -o[2]));
}

// -- tests -------------------------------------------------------------------

fn expectAffine(text: []const u8, box: Box, want: [6]f64) !void {
    const m = matrix(text, .{ .font_size = 10 }, box) orelse {
        std.debug.print("\n  {s} is not a transform\n", .{text});
        return error.TestUnexpectedResult;
    };
    const got = m.affine() orelse {
        std.debug.print("\n  {s} is not 2D\n", .{text});
        return error.TestUnexpectedResult;
    };
    for (want, got, 0..) |w, g, i| {
        testing.expectApproxEqAbs(w, g, 1e-9) catch |err| {
            std.debug.print("\n  {s}: [{d}] is {d}\n", .{ text, i, g });
            return err;
        };
    }
}

test "each transform function is the matrix CSS Transforms says" {
    const box: Box = .{ .width = 200, .height = 100 };
    try expectAffine("none", box, .{ 1, 0, 0, 1, 0, 0 });
    try expectAffine("matrix(1, 2, 3, 4, 5, 6)", box, .{ 1, 2, 3, 4, 5, 6 });
    try expectAffine("translate(10px)", box, .{ 1, 0, 0, 1, 10, 0 });
    // A percentage is of the box along its own axis.
    try expectAffine("translate(50%, 50%)", box, .{ 1, 0, 0, 1, 100, 50 });
    try expectAffine("translateY(2em)", box, .{ 1, 0, 0, 1, 0, 20 });
    try expectAffine("translateX(calc(50% - 10px))", box, .{ 1, 0, 0, 1, 90, 0 });
    try expectAffine("scale(2)", box, .{ 2, 0, 0, 2, 0, 0 });
    try expectAffine("scale(2, 50%)", box, .{ 2, 0, 0, 0.5, 0, 0 });
    try expectAffine("scaleY(3)", box, .{ 1, 0, 0, 3, 0, 0 });
    // Rotation is clockwise on a screen, whose y axis points down.
    try expectAffine("rotate(90deg)", box, .{ 0, 1, -1, 0, 0, 0 });
    try expectAffine("rotate(0.25turn)", box, .{ 0, 1, -1, 0, 0, 0 });
    try expectAffine("rotate(0)", box, .{ 1, 0, 0, 1, 0, 0 });
    try expectAffine("skewX(45deg)", box, .{ 1, 0, 1, 1, 0, 0 });
    try expectAffine("skew(0, 45deg)", box, .{ 1, 1, 0, 1, 0, 0 });
    // A list applies left to right as written.
    try expectAffine("translate(10px, 0) scale(2)", box, .{ 2, 0, 0, 2, 10, 0 });
    try expectAffine("scale(2) translate(10px, 0)", box, .{ 2, 0, 0, 2, 20, 0 });
    // Case does not matter to a function's name.
    try expectAffine("TRANSLATEX(1px)", box, .{ 1, 0, 0, 1, 1, 0 });
}

test "the 3D functions, and when a matrix stops being 2D" {
    try testing.expect(!matrix("translateZ(10px)", .{}, .{}).?.is2d());
    try testing.expect(!matrix("rotateX(10deg)", .{}, .{}).?.is2d());
    try testing.expect(matrix("rotateZ(10deg)", .{}, .{}).?.is2d());
    try testing.expect(matrix("rotate3d(0, 0, 1, 10deg)", .{}, .{}).?.is2d());
    // rotate3d about z is rotate.
    const a = matrix("rotate3d(0, 0, 2, 30deg)", .{}, .{}).?;
    const b = matrix("rotate(30deg)", .{}, .{}).?;
    for (a.m, b.m) |x, y| try testing.expectApproxEqAbs(x, y, 1e-12);
    // A point in front of the plane, seen through a perspective, is bigger.
    const p = matrix("perspective(100px) translateZ(50px)", .{}, .{}).?;
    const at = p.apply(10, 0, 0);
    try testing.expectApproxEqAbs(@as(f64, 20), at[0], 1e-9);
    try testing.expect(matrix("perspective(none)", .{}, .{}).?.is2d());
    try testing.expectEqual(@as(f64, 5), matrix("matrix3d(1,0,0,0,0,1,0,0,0,0,1,0,5,6,7,1)", .{}, .{}).?.m[12]);
}

test "what is not a transform" {
    for ([_][]const u8{
        "",
        "translate()",
        "translate(1px, 2px, 3px)",
        "translateZ(50%)",
        "rotate(45)",
        "scale(1px)",
        "matrix(1, 2, 3)",
        "skew(1deg, 2deg, 3deg)",
        "perspective(-1px)",
        "wobble(1deg)",
        "translate(1px) red",
        "translate(1px",
    }) |text| {
        testing.expect(!parse(text)) catch |err| {
            std.debug.print("\n  `{s}` should not be a transform\n", .{text});
            return err;
        };
    }
}

test "the individual transform properties, and composing them about the origin" {
    const box: Box = .{ .width = 100, .height = 100 };
    try testing.expectEqual(@as(f64, 50), translate("50% 10px", .{}, box).?.m[12]);
    try testing.expectEqual(@as(f64, 7), translate("0 0 7px", .{}, box).?.m[14]);
    const r = rotate("z 90deg", .{}).?.affine().?;
    try testing.expectApproxEqAbs(@as(f64, 1), r[1], 1e-12);
    try testing.expect(!rotate("x 30deg", .{}).?.is2d());
    try testing.expect(rotate("1 0 0 30deg", .{}) != null);
    try testing.expect(rotate("30deg 1 0 0", .{}) != null);
    try testing.expectEqual(@as(?Matrix, null), rotate("x y 30deg", .{}));
    // Nothing at all is none of them; the fuzzer found `rotate` reading
    // past an empty list here.
    try testing.expectEqual(@as(?Matrix, null), rotate("", .{}));
    try testing.expectEqual(@as(?Matrix, null), translate("", .{}, box));
    try testing.expectEqual(@as(?Matrix, null), scale(" ", .{}));
    try testing.expectEqual(@as(f64, 0.5), scale("50%", .{}).?.m[5]);
    try testing.expectEqual(@as(f64, 3), scale("1 2 3", .{}).?.m[10]);

    // `rotate: 90deg` about the centre of a 100px box takes its top left
    // corner to its top right.
    const m = compose(.{ .rotate = "90deg" }, .{}, box).?;
    const corner = m.apply(0, 0, 0);
    try testing.expectApproxEqAbs(@as(f64, 100), corner[0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), corner[1], 1e-9);
    // And the order is translate, rotate, scale, then `transform`.
    const both = compose(.{ .translate = "10px", .scale = "2", .origin = "0 0" }, .{}, box).?.affine().?;
    try testing.expectEqual([6]f64{ 2, 0, 0, 2, 10, 0 }, both);
    try testing.expectEqual([3]f64{ 100, 0, 5 }, origin("right top 5px", .{}, box).?);
}
