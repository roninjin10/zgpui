// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Angles: CSS Values §7.1.
//!
//! Kept in degrees, whatever they were written in, for the reason absolute
//! lengths are kept in pixels: the ratios between `deg`, `grad`, `rad` and
//! `turn` are fixed by the specification, so folding them as they are read
//! loses nothing and spares every later reader the table.
//!
//! A math function is read here when it comes to an angle and depends on
//! nothing: `calc(45deg + 1turn)` and `atan2(1, 1)` are angles like any
//! other. One that waits on the context -- `calc(90deg * sign(1em - 10px))`
//! -- has no answer an `Angle` can hold, and is refused.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const calc = @import("calc.zig");

/// An angle, in degrees, as it was written: not reduced to one turn, since
/// `450deg` and `90deg` are the same direction but a conic gradient's stops
/// at 90 and at 450 are a turn apart.
pub const Angle = struct {
    degrees: f64,

    pub const zero: Angle = .{ .degrees = 0 };

    pub fn radians(self: Angle) f64 {
        return self.degrees * std.math.pi / 180;
    }
};

/// Whether a bare `0` may stand for an angle.
///
/// Only where the grammar says `<zero>` beside `<angle>`: a gradient's
/// direction, and a conic gradient's `from` and stops, where CSS Images 4
/// says the unit may be left off an angle of zero. Elsewhere a unitless zero
/// is a number and not an angle, unlike a length, where `0` always means
/// `0px`.
pub const Zero = enum { refuse, allow };

/// One turn's worth of each unit, as degrees.
pub fn degreesPer(unit: []const u8) ?f64 {
    if (std.ascii.eqlIgnoreCase(unit, "deg")) return 1;
    if (std.ascii.eqlIgnoreCase(unit, "grad")) return 360.0 / 400.0;
    if (std.ascii.eqlIgnoreCase(unit, "rad")) return 180.0 / std.math.pi;
    if (std.ascii.eqlIgnoreCase(unit, "turn")) return 360;
    return null;
}

pub fn fromToken(src: []const u8, tok: tokenizer.Token, zero: Zero) ?Angle {
    switch (tok.tag) {
        .dimension => {
            if (tok.needs_decode) return null;
            const per = degreesPer(tok.unit.slice(src)) orelse return null;
            return .{ .degrees = tok.number(src) * per };
        },
        .number => {
            if (zero == .refuse or tok.number(src) != 0) return null;
            return Angle.zero;
        },
        else => return null,
    }
}

/// The angle `text` is, or null when it is not one on its own.
pub fn parse(text: []const u8, zero: Zero) ?Angle {
    if (calc.looksLikeCalc(text)) {
        const c = calc.parse(text) catch return null;
        if (c.kind() != .angle) return null;
        return .{ .degrees = c.constant() orelse return null };
    }
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    const only = tok;
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .eof) return null;
    return fromToken(text, only, zero);
}

test "an angle is degrees, whatever it was written in" {
    try testing.expectEqual(@as(f64, 90), parse("90deg", .refuse).?.degrees);
    try testing.expectEqual(@as(f64, 90), parse("100grad", .refuse).?.degrees);
    try testing.expectEqual(@as(f64, 90), parse("0.25turn", .refuse).?.degrees);
    try testing.expectApproxEqAbs(@as(f64, 90), parse("1.5707963267948966rad", .refuse).?.degrees, 1e-9);
    try testing.expectEqual(@as(f64, -45), parse(" -45DEG ", .refuse).?.degrees);
    // Not reduced: a conic gradient's stops a turn apart are different.
    try testing.expectEqual(@as(f64, 450), parse("450deg", .refuse).?.degrees);

    // A bare zero only where the grammar says so, and no other number ever.
    try testing.expectEqual(@as(?Angle, null), parse("0", .refuse));
    try testing.expectEqual(@as(f64, 0), parse("0", .allow).?.degrees);
    try testing.expectEqual(@as(?Angle, null), parse("1", .allow));
    try testing.expectEqual(@as(?Angle, null), parse("10px", .allow));
    try testing.expectEqual(@as(?Angle, null), parse("10deg 20deg", .allow));
}

test "a math function is an angle when it comes to one and depends on nothing" {
    try testing.expectEqual(@as(f64, 10), parse("calc(10deg)", .refuse).?.degrees);
    try testing.expectEqual(@as(f64, 405), parse("calc(45deg + 1turn)", .refuse).?.degrees);
    try testing.expectApproxEqAbs(@as(f64, 45), parse("atan2(1, 1)", .refuse).?.degrees, 1e-9);
    // Not an angle, or not one yet.
    try testing.expectEqual(@as(?Angle, null), parse("calc(10px)", .allow));
    try testing.expectEqual(@as(?Angle, null), parse("calc(1)", .allow));
    try testing.expectEqual(@as(?Angle, null), parse("calc(90deg * sign(1em - 10px))", .allow));
}
