// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Easing functions: CSS Easing Functions 1 and 2.
//!
//! What `transition-timing-function` and `animation-timing-function` take:
//! the keywords, `cubic-bezier()`, `steps()` and Level 2's `linear()`. Read
//! into a value, and evaluated: `at(progress)` is the output progress for an
//! input one, which is what a consumer running a transition asks every frame.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const values = @import("../values.zig");
const split = @import("split.zig");

/// Where the jumps of `steps()` fall, CSS Easing 1 §2.3.
pub const StepPosition = enum { jump_start, jump_end, jump_none, jump_both };

/// The most control points one `linear()` may have. The grammar has no
/// limit; this is so that an `Easing` is a value rather than an allocation.
pub const max_points = 32;

pub const Point = struct {
    output: f64,
    /// Where along the input it is, 0 to 1 -- worked out, for the ones the
    /// function left to be spread evenly.
    input: f64,
};

pub const Easing = union(enum) {
    linear,
    cubic_bezier: [4]f64,
    steps: struct { count: u32, position: StepPosition },
    points: struct { at: [max_points]Point, len: u8 },

    pub const ease: Easing = .{ .cubic_bezier = .{ 0.25, 0.1, 0.25, 1 } };

    /// The output progress for an input one.
    ///
    /// Input outside 0 to 1 -- a transition's delay can make one -- is read
    /// as the specification says for each: a curve is extended along its
    /// end tangents, steps hold their end values, and `linear()` extends its
    /// end segments.
    pub fn at(self: Easing, input: f64) f64 {
        return switch (self) {
            .linear => input,
            .cubic_bezier => |c| cubic(c, input),
            .steps => |s| steps(s.count, s.position, input),
            .points => |p| piecewise(p.at[0..p.len], input),
        };
    }
};

/// The easing function `text` names, or null when it names none.
pub fn parse(text: []const u8) ?Easing {
    const t = std.mem.trim(u8, text, " \t\r\n\x0c");
    const keywords = [_]struct { []const u8, Easing }{
        .{ "linear", .linear },
        .{ "ease", .ease },
        .{ "ease-in", .{ .cubic_bezier = .{ 0.42, 0, 1, 1 } } },
        .{ "ease-out", .{ .cubic_bezier = .{ 0, 0, 0.58, 1 } } },
        .{ "ease-in-out", .{ .cubic_bezier = .{ 0.42, 0, 0.58, 1 } } },
        .{ "step-start", .{ .steps = .{ .count = 1, .position = .jump_start } } },
        .{ "step-end", .{ .steps = .{ .count = 1, .position = .jump_end } } },
    };
    for (keywords) |k| if (split.isKeyword(t, k[0])) return k[1];

    const f = split.function(t) orelse return null;
    if (tokenizer.eqlDecoded(t, f.name, "cubic-bezier", .ascii)) return cubicBezier(f.arguments);
    if (tokenizer.eqlDecoded(t, f.name, "steps", .ascii)) return stepsOf(f.arguments);
    if (tokenizer.eqlDecoded(t, f.name, "linear", .ascii)) return linearOf(f.arguments);
    return null;
}

fn number(text: []const u8) ?f64 {
    const v = values.parseNumber(std.mem.trim(u8, text, " \t\r\n\x0c")) orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

/// `cubic-bezier(x1, y1, x2, y2)`, whose x values have to stay within 0 to
/// 1 so that the curve is a function of time.
fn cubicBezier(arguments: []const u8) ?Easing {
    var items: split.Items = .init(arguments);
    var v: [4]f64 = undefined;
    for (&v) |*slot| slot.* = number(items.next() orelse return null) orelse return null;
    if (items.next() != null) return null;
    if (v[0] < 0 or v[0] > 1 or v[2] < 0 or v[2] > 1) return null;
    return .{ .cubic_bezier = v };
}

/// `steps(<integer>, <step-position>?)`.
fn stepsOf(arguments: []const u8) ?Easing {
    var items: split.Items = .init(arguments);
    const count_text = std.mem.trim(u8, items.next() orelse return null, " \t\r\n\x0c");
    const count = values.parseInteger(count_text) orelse return null;
    var position: StepPosition = .jump_end;
    if (items.next()) |p| {
        const word = std.mem.trim(u8, p, " \t\r\n\x0c");
        const table = [_]struct { []const u8, StepPosition }{
            .{ "jump-start", .jump_start },
            .{ "start", .jump_start },
            .{ "jump-end", .jump_end },
            .{ "end", .jump_end },
            .{ "jump-none", .jump_none },
            .{ "jump-both", .jump_both },
        };
        position = for (table) |e| {
            if (split.isKeyword(word, e[0])) break e[1];
        } else return null;
        if (items.next() != null) return null;
    }
    // `jump-none` needs two steps to have a jump between; everything else
    // needs one.
    const least: i64 = if (position == .jump_none) 2 else 1;
    if (count < least or count > std.math.maxInt(u32)) return null;
    return .{ .steps = .{ .count = @intCast(count), .position = position } };
}

/// `linear(<number> <percentage>{0,2}, ...)`, CSS Easing 2 §2.1: points
/// whose inputs are given, one or two each, or left to be spread evenly
/// between the ones that are.
fn linearOf(arguments: []const u8) ?Easing {
    var out: Easing = .{ .points = .{ .at = undefined, .len = 0 } };
    const p = &out.points;
    // Inputs not given are NaN until they are worked out.
    var items: split.Items = .init(arguments);
    while (items.next()) |item| {
        var parts: [3][]const u8 = undefined;
        const got = split.collect(item, &parts) orelse return null;
        if (got.len == 0) return null;
        const output = number(got[0]) orelse return null;
        if (got.len == 1) {
            if (p.len == max_points) return null;
            p.at[p.len] = .{ .output = output, .input = std.math.nan(f64) };
            p.len += 1;
            continue;
        }
        for (got[1..]) |pct| {
            const v = values.parsePercentage(pct) orelse return null;
            if (!std.math.isFinite(v.value)) return null;
            if (p.len == max_points) return null;
            p.at[p.len] = .{ .output = output, .input = v.value / 100 };
            p.len += 1;
        }
    }
    if (p.len < 2) return null;

    const pts = p.at[0..p.len];
    // The ends default to 0 and 1, an input is never less than one before
    // it, and a run left unspecified is spread evenly between its ends.
    if (std.math.isNan(pts[0].input)) pts[0].input = 0;
    if (std.math.isNan(pts[pts.len - 1].input)) pts[pts.len - 1].input = @max(1, pts[0].input);
    var largest = pts[0].input;
    for (pts[1..]) |*pt| {
        if (std.math.isNan(pt.input)) continue;
        pt.input = @max(pt.input, largest);
        largest = pt.input;
    }
    var i: usize = 1;
    while (i < pts.len) {
        if (!std.math.isNan(pts[i].input)) {
            i += 1;
            continue;
        }
        var j = i;
        while (std.math.isNan(pts[j].input)) j += 1;
        const from = pts[i - 1].input;
        const to = pts[j].input;
        const gaps: f64 = @floatFromInt(j - i + 1);
        for (i..j, 1..) |k, n| pts[k].input = from + (to - from) * @as(f64, @floatFromInt(n)) / gaps;
        i = j;
    }
    return out;
}

/// Where a cubic Bézier from (0, 0) to (1, 1) through two control points
/// is at `input` along x: solved for the parameter with Newton's method,
/// and by bisection where that does not settle.
fn cubic(c: [4]f64, input: f64) f64 {
    const x1 = c[0];
    const y1 = c[1];
    const x2 = c[2];
    const y2 = c[3];
    // Beyond the ends, the curve's tangent there, as CSS Easing 1 §2.2 says.
    if (input < 0) {
        const slope = if (x1 > 0) y1 / x1 else if (y1 == 0 and x2 > 0) y2 / x2 else 0;
        return slope * input;
    }
    if (input > 1) {
        const slope = if (x2 < 1) (y2 - 1) / (x2 - 1) else if (y2 == 1 and x1 < 1) (y1 - 1) / (x1 - 1) else 0;
        return 1 + slope * (input - 1);
    }
    const bez = struct {
        fn at(a: f64, b: f64, t: f64) f64 {
            const u = 1 - t;
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t;
        }
        fn slope(a: f64, b: f64, t: f64) f64 {
            const u = 1 - t;
            return 3 * u * u * a + 6 * u * t * (b - a) + 3 * t * t * (1 - b);
        }
    };
    var t = input;
    for (0..8) |_| {
        const err = bez.at(x1, x2, t) - input;
        if (@abs(err) < 1e-9) return bez.at(y1, y2, t);
        const d = bez.slope(x1, x2, t);
        if (@abs(d) < 1e-9) break;
        t -= err / d;
    }
    var lo: f64 = 0;
    var hi: f64 = 1;
    t = input;
    for (0..64) |_| {
        const x = bez.at(x1, x2, t);
        if (@abs(x - input) < 1e-9) break;
        if (x < input) lo = t else hi = t;
        t = (lo + hi) / 2;
    }
    return bez.at(y1, y2, t);
}

/// `steps()`, CSS Easing 1 §2.3's algorithm, less the before flag.
fn steps(count: u32, position: StepPosition, input: f64) f64 {
    const n: f64 = @floatFromInt(count);
    var step = @floor(input * n);
    if (position == .jump_start or position == .jump_both) step += 1;
    if (input >= 0 and step < 0) step = 0;
    const jumps: f64 = switch (position) {
        .jump_start, .jump_end => n,
        .jump_none => n - 1,
        .jump_both => n + 1,
    };
    if (input <= 1 and step > jumps) step = jumps;
    return step / jumps;
}

/// `linear()`: straight between the points, and along the end segments
/// beyond them.
fn piecewise(pts: []const Point, input: f64) f64 {
    var i: usize = 1;
    // The last point at or before the input, taking the later of two at
    // the same place so that a jump happens there.
    while (i < pts.len - 1 and pts[i].input <= input) i += 1;
    const a = pts[i - 1];
    const b = pts[i];
    if (b.input == a.input) return b.output;
    return a.output + (b.output - a.output) * (input - a.input) / (b.input - a.input);
}

/// A time, in seconds: `250ms`, `1.5s`. Null for anything else, including a
/// unitless zero, which CSS does not let a time be.
pub fn parseTime(text: []const u8) ?f64 {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .dimension) return null;
    const unit = tok.unit.slice(text);
    const v = tok.number(text);
    const seconds = if (std.ascii.eqlIgnoreCase(unit, "s"))
        v
    else if (std.ascii.eqlIgnoreCase(unit, "ms"))
        v / 1000
    else
        return null;
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) seconds else null;
}

// -- tests -------------------------------------------------------------------

fn expectAt(text: []const u8, input: f64, want: f64) !void {
    const e = parse(text) orelse {
        std.debug.print("\n  {s} is not an easing function\n", .{text});
        return error.TestUnexpectedResult;
    };
    testing.expectApproxEqAbs(want, e.at(input), 1e-6) catch |err| {
        std.debug.print("\n  {s} at {d}: {d}\n", .{ text, input, e.at(input) });
        return err;
    };
}

test "the keywords are the curves CSS Easing names" {
    try expectAt("linear", 0.3, 0.3);
    try expectAt("ease", 0, 0);
    try expectAt("ease", 1, 1);
    // `ease` at half-way, which every engine agrees on to three places.
    try expectAt("ease", 0.5, 0.8024033877399112);
    try expectAt("ease-in-out", 0.5, 0.5);
    try expectAt("cubic-bezier(0, 0, 1, 1)", 0.25, 0.25);
    try expectAt("cubic-bezier(0.25, 0.1, 0.25, 1)", 0.5, 0.8024033877399112);
    // The y values may overshoot; the x values may not.
    try testing.expect(parse("cubic-bezier(0.5, -1, 0.5, 2)") != null);
    try testing.expect(parse("cubic-bezier(1.5, 0, 0.5, 1)") == null);
    // Beyond the ends, along the tangent.
    try expectAt("cubic-bezier(0.5, 1, 0.5, 1)", -1, -2);
}

test "steps jump where their position says" {
    try expectAt("steps(4)", 0.3, 0.25);
    try expectAt("steps(4, end)", 0.99, 0.75);
    try expectAt("steps(4, jump-start)", 0.0, 0.25);
    try expectAt("steps(4, jump-both)", 0.0, 0.2);
    try expectAt("steps(4, jump-both)", 0.99, 0.8);
    try expectAt("steps(3, jump-none)", 0.5, 0.5);
    try expectAt("step-start", 0.1, 1);
    try expectAt("step-end", 0.9, 0);
    try expectAt("step-end", 1, 1);
    for ([_][]const u8{ "steps(0)", "steps(1, jump-none)", "steps(2.5)", "steps(2, middle)", "steps()" }) |bad| {
        testing.expect(parse(bad) == null) catch |err| {
            std.debug.print("\n  {s} should not be an easing function\n", .{bad});
            return err;
        };
    }
}

test "`linear()` spreads the points it was not told where to put" {
    try expectAt("linear(0, 1)", 0.4, 0.4);
    try expectAt("linear(0, 0.25, 1)", 0.25, 0.125);
    try expectAt("linear(0, 0.25 75%, 1)", 0.75, 0.25);
    try expectAt("linear(0, 0.25 75%, 1)", 0.375, 0.125);
    // Two inputs on one point hold it for that stretch.
    try expectAt("linear(0, 0.5 25% 75%, 1)", 0.5, 0.5);
    // An input smaller than one before it is raised to it.
    try expectAt("linear(0, 1 50%, 0 25%, 1)", 0.5, 0);
    // Beyond the ends, along the end segments.
    try expectAt("linear(0, 1)", 1.5, 1.5);
    try testing.expect(parse("linear(1)") == null);
    try testing.expect(parse("linear(0, 1 50% 60% 70%)") == null);
    try testing.expect(parse("linear(0, a)") == null);
}

test "a time is seconds or milliseconds" {
    try testing.expectEqual(@as(?f64, 0.25), parseTime("250ms"));
    try testing.expectEqual(@as(?f64, 1.5), parseTime(" 1.5S "));
    try testing.expectEqual(@as(?f64, null), parseTime("0"));
    try testing.expectEqual(@as(?f64, null), parseTime("1px"));
    try testing.expectEqual(@as(?f64, null), parseTime("1s 2s"));
}
