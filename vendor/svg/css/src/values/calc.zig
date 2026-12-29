// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The math functions: CSS Values Level 4 §10, `calc()` and everything
//! beside it -- `min()`, `max()`, `clamp()`, `round()`, `mod()`, `rem()`,
//! the trigonometric functions, `pow()`, `sqrt()`, `hypot()`, `log()`,
//! `exp()`, `abs()` and `sign()`.
//!
//! ## A sum where it can be, a tree where it cannot
//!
//! Everything `calc()` alone can say about a length is *linear*. CSS forbids
//! multiplying two lengths -- there is no such thing as a square pixel in a
//! box model -- so every such expression reduces to a coefficient per unit,
//! a percentage, and a plain number:
//!
//!     calc(100% - 2em + 10px)   ->   100% - 2em + 10px
//!     calc(2 * (3em + 1em))     ->   8em
//!     calc((100% - 10px) / 2)   ->   50% - 5px
//!
//! That is a `Sum`, and the arithmetic that makes one happens once, while
//! reading. An expression a thousand terms long collapses to the same
//! struct as `calc(1px)`.
//!
//! `min()` does not reduce that way. Which of `min(10vw, 2em)` wins depends
//! on the viewport and the font size, and neither is known while reading --
//! so that one has to be kept as a tree and decided at `resolve`. The tree
//! lives inside the `Calc` itself, in two fixed arrays: one of `Sum`s for
//! the leaves and one of small nodes for the operations between them. There
//! is still no allocator anywhere, and a tree too big for the arrays is
//! refused with `TooComplex` rather than grown.
//!
//! The tree is kept as small as the expression allows. Two leaves combined
//! linearly become one leaf, so `calc()` on its own never has more than
//! one; and any function whose arguments depend on nothing -- `pow(2, 3)`,
//! `min(10px, 1in)`, `sin(30deg)` -- is worked out while reading and becomes
//! a leaf too. Only what genuinely waits on the context stays a node.
//!
//! ## Types
//!
//! Each part of an expression is a number, a length (which a percentage
//! counts as, since what it is a percentage *of* is a length), or an angle,
//! and that is settled while reading: `calc(1px + 2)` and `calc(1px * 2px)`
//! are refused rather than resolved to something. The angles are what the
//! trigonometric functions take and give back; `sin(30deg)` is a number and
//! `atan(1)` is an angle.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const values = @import("../values.zig");
const angle = @import("angle.zig");

const Unit = values.Unit;
const unit_count = @typeInfo(Unit).@"enum".field_names.len;

/// What a part of an expression is, as CSS Values §10.8 types it -- as much
/// of the type system as lengths and angles need.
pub const Type = enum {
    number,
    /// A length, a percentage, or a sum of both.
    length,
    angle,
};

/// A linear expression: a number, a percentage, a coefficient per unit, and
/// an angle. Only the parts of one type are ever non-zero.
pub const Sum = struct {
    /// The dimensionless part.
    number: f64 = 0,
    /// The percentage part, as written: `50%` is fifty.
    percentage: f64 = 0,
    /// One coefficient per unit; `lengths[@backingInt(Unit.em)]` is how many
    /// `em` the expression comes to.
    lengths: [unit_count]f64 = @splat(0),
    /// The angle part, in degrees whatever it was written in.
    degrees: f64 = 0,

    /// Whether a percentage appeared at all, which is not the same as its
    /// coefficient being zero: `calc(0% + 1px)` is a length-percentage and
    /// `calc(1px)` is a length, and a property may take one and not the
    /// other.
    has_percentage: bool = false,
    /// Likewise for lengths.
    has_length: bool = false,
    /// Likewise for angles.
    has_angle: bool = false,

    pub fn kind(self: Sum) Type {
        if (self.has_angle) return .angle;
        if (self.has_length or self.has_percentage) return .length;
        return .number;
    }

    /// Whether it comes to the same thing in every context: no percentage,
    /// and no unit but `px`.
    fn isConstant(self: Sum) bool {
        if (self.has_percentage) return false;
        for (self.lengths[1..]) |c| if (c != 0) return false;
        return true;
    }

    /// Its value: pixels for a length, with a percentage taken of `whole`;
    /// degrees for an angle; itself for a number.
    pub fn resolve(self: Sum, ctx: values.Context, whole: f64) f64 {
        var total = self.number + self.degrees;
        if (self.percentage != 0) total += whole * self.percentage / 100;
        for (self.lengths, 0..) |coefficient, i| {
            if (coefficient == 0) continue;
            const unit: Unit = @fromBackingInt(@intCast(i));
            total += (values.Length{ .value = coefficient, .unit = unit }).resolve(ctx);
        }
        return total;
    }

    fn of(t: Type, v: f64) Sum {
        return switch (t) {
            .number => .{ .number = v },
            .length => blk: {
                var s: Sum = .{ .has_length = true };
                s.lengths[@backingInt(Unit.px)] = v;
                break :blk s;
            },
            .angle => .{ .degrees = v, .has_angle = true },
        };
    }

    fn add(a: Sum, b: Sum, sign: f64) Sum {
        var out: Sum = .{
            .number = a.number + sign * b.number,
            .percentage = a.percentage + sign * b.percentage,
            .degrees = a.degrees + sign * b.degrees,
            .has_percentage = a.has_percentage or b.has_percentage,
            .has_length = a.has_length or b.has_length,
            .has_angle = a.has_angle or b.has_angle,
        };
        for (&out.lengths, a.lengths, b.lengths) |*slot, x, y| slot.* = x + sign * y;
        return out;
    }

    /// Every part multiplied by `by` -- except the parts that are absent,
    /// which stay absent. Without that, `calc(1px / 0)` would make every
    /// unit it never mentioned `0 * inf`, which is NaN.
    fn scaled(self: Sum, by: f64) Sum {
        var out = self;
        inline for (.{ "number", "percentage", "degrees" }) |f| {
            if (@field(out, f) != 0) @field(out, f) *= by;
        }
        for (&out.lengths) |*slot| {
            if (slot.* != 0) slot.* *= by;
        }
        return out;
    }
};

/// How `round()` rounds.
pub const Rounding = enum { nearest, up, down, to_zero };

const Op = enum {
    leaf,
    add,
    sub,
    mul,
    div,
    min,
    max,
    round,
    mod,
    rem,
    abs,
    sign,
    hypot,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    pow,
    sqrt,
    ln,
    exp,

    fn isBinary(self: Op) bool {
        return switch (self) {
            .add, .sub, .mul, .div, .min, .max, .round, .mod, .rem, .hypot, .atan2, .pow => true,
            else => false,
        };
    }
};

const Node = struct {
    op: Op,
    /// The leaf's index for `.leaf`, the first operand otherwise.
    a: u8 = 0,
    /// The second operand, where there is one.
    b: u8 = 0,
    type: Type,
    /// What the first operand is, for the functions whose meaning depends
    /// on it: `sin(1)` is of a radian, `sin(1deg)` of a degree.
    arg: Type = .number,
    rounding: Rounding = .nearest,
    /// Whether the subtree depends on nothing: no percentage and no unit but
    /// `px` anywhere under it.
    constant: bool,
};

/// How many leaves one expression may hold.
pub const max_leaves = 12;
/// How many operations one expression may hold.
pub const max_nodes = 32;

/// A math function, reduced as far as reading it can reduce it.
pub const Calc = struct {
    leaves: [max_leaves]Sum = undefined,
    leaf_count: u8 = 0,
    nodes: [max_nodes]Node = undefined,
    node_count: u8 = 0,
    root: u8 = 0,

    /// Whether a percentage appeared anywhere in it.
    has_percentage: bool = false,
    /// Whether a length appeared anywhere in it.
    has_length: bool = false,

    /// What the whole comes to: a number, a length or an angle.
    pub fn kind(self: *const Calc) Type {
        return self.nodes[self.root].type;
    }

    /// Whether this is a plain number -- which is what decides whether it
    /// may be multiplied by something.
    pub fn isNumber(self: *const Calc) bool {
        return self.kind() == .number;
    }

    /// The whole of it as one linear sum, or null when it holds a function
    /// that has to wait for the context.
    pub fn linear(self: *const Calc) ?Sum {
        const n = self.nodes[self.root];
        return if (n.op == .leaf) self.leaves[n.a] else null;
    }

    /// Its value when that depends on nothing -- no percentage, no relative
    /// unit -- or null when it does.
    pub fn constant(self: *const Calc) ?f64 {
        if (!self.nodes[self.root].constant) return null;
        return self.resolve(.{}, 0);
    }

    /// Pixels for a length, degrees for an angle, or the number itself,
    /// given what the relative units need and what a percentage would be
    /// of.
    ///
    /// A result that is NaN comes back as zero, which is what CSS Values
    /// §10.9 says a top-level calculation does with one. An infinity comes
    /// back as it is: what it is clamped to is the property's range, which
    /// is the caller's to know.
    pub fn resolve(self: *const Calc, ctx: values.Context, whole: f64) f64 {
        const v = self.eval(self.root, ctx, whole);
        return if (std.math.isNan(v)) 0 else v;
    }

    fn eval(self: *const Calc, i: u8, ctx: values.Context, whole: f64) f64 {
        const n = self.nodes[i];
        if (n.op == .leaf) return self.leaves[n.a].resolve(ctx, whole);
        const a = self.eval(n.a, ctx, whole);
        const b = if (n.op.isBinary()) self.eval(n.b, ctx, whole) else 0;
        return apply(n, a, b);
    }

    fn push(self: *Calc, node: Node) Error!u8 {
        if (self.node_count == max_nodes) return error.TooComplex;
        self.nodes[self.node_count] = node;
        self.node_count += 1;
        return self.node_count - 1;
    }

    fn pushLeaf(self: *Calc, s: Sum) Error!u8 {
        if (self.leaf_count == max_leaves) return error.TooComplex;
        self.leaves[self.leaf_count] = s;
        self.leaf_count += 1;
        self.has_percentage = self.has_percentage or s.has_percentage;
        self.has_length = self.has_length or s.has_length;
        return self.push(.{
            .op = .leaf,
            .a = self.leaf_count - 1,
            .type = s.kind(),
            .constant = s.isConstant(),
        });
    }

    fn leafOf(self: *const Calc, i: u8) ?Sum {
        const n = self.nodes[i];
        return if (n.op == .leaf) self.leaves[n.a] else null;
    }
};

const Mark = struct { nodes: u8, leaves: u8 };

fn apply(n: Node, a: f64, b: f64) f64 {
    const deg = std.math.pi / 180.0;
    return switch (n.op) {
        .leaf => unreachable,
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        // CSS Values §10.9: a NaN argument makes the whole thing NaN, which
        // `@min` and `@max` do not promise.
        .min => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f64) else @min(a, b),
        .max => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f64) else @max(a, b),
        .round => round(n.rounding, a, b),
        .mod => modulo(a, b),
        .rem => remainder(a, b),
        .abs => @abs(a),
        .sign => if (a > 0) 1 else if (a < 0) -1 else a,
        .hypot => @sqrt(a * a + b * b),
        .sin => @sin(if (n.arg == .angle) a * deg else a),
        .cos => @cos(if (n.arg == .angle) a * deg else a),
        .tan => tangent(if (n.arg == .angle) a else a / deg),
        .asin => std.math.asin(a) / deg,
        .acos => std.math.acos(a) / deg,
        .atan => std.math.atan(a) / deg,
        .atan2 => std.math.atan2(a, b) / deg,
        .pow => std.math.pow(f64, a, b),
        .sqrt => @sqrt(a),
        .ln => @log(a),
        .exp => @exp(a),
    };
}

/// `tan()` of an angle in degrees, with the asymptotes CSS Values §10.4
/// says to answer as infinities rather than as the huge finite number a
/// radian that is not quite pi/2 gives.
fn tangent(degrees: f64) f64 {
    if (std.math.isFinite(degrees)) {
        const r = @mod(degrees, 360);
        if (r == 90) return std.math.inf(f64);
        if (r == 270) return -std.math.inf(f64);
    }
    return @tan(degrees * std.math.pi / 180.0);
}

/// `round()`, CSS Values §10.3. The sign of the step is ignored: the
/// multiples of `-5` are the multiples of `5`.
fn round(how: Rounding, a: f64, b_signed: f64) f64 {
    const b = @abs(b_signed);
    if (std.math.isNan(a) or std.math.isNan(b) or b == 0) return std.math.nan(f64);
    if (std.math.isInf(a)) return if (std.math.isInf(b)) std.math.nan(f64) else a;
    if (std.math.isInf(b)) return switch (how) {
        .nearest, .to_zero => if (a < 0 or (a == 0 and std.math.signbit(a))) -0.0 else 0.0,
        .up => if (a > 0) std.math.inf(f64) else if (a == 0) a else -0.0,
        .down => if (a < 0) -std.math.inf(f64) else if (a == 0) a else 0.0,
    };
    const lower = @floor(a / b) * b;
    const upper = lower + b;
    return switch (how) {
        .up => if (lower == a) a else upper,
        .down => lower,
        .to_zero => @trunc(a / b) * b,
        // Halfway goes up, towards positive infinity.
        .nearest => if (a - lower < upper - a) lower else upper,
    };
}

/// `mod()`: the result takes the sign of `b`.
fn modulo(a: f64, b: f64) f64 {
    if (b == 0 or std.math.isInf(a) or std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (std.math.isInf(b)) {
        // CSS Values §10.3: an infinite step leaves `a` alone when the two
        // agree in sign, and is NaN when they do not.
        return if (std.math.signbit(a) == std.math.signbit(b)) a else std.math.nan(f64);
    }
    return a - b * @floor(a / b);
}

/// `rem()`: the result takes the sign of `a`.
fn remainder(a: f64, b: f64) f64 {
    if (b == 0 or std.math.isInf(a) or std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (std.math.isInf(b)) return a;
    return a - b * @trunc(a / b);
}

pub const Error = error{
    /// Not a math function at all, or one whose syntax is wrong.
    BadCalc,
    /// Arithmetic CSS does not define: two lengths multiplied, or anything
    /// divided by something that is not a plain number.
    ///
    /// Separate from `BadCalc` because it is the interesting one -- the
    /// expression parsed and means nothing, rather than not parsing.
    NotLinear,
    /// Two things of different types where one type is wanted: a length
    /// added to a number, or `min()` of a length and an angle.
    TypeMismatch,
    /// More nesting than `max_depth`.
    TooDeep,
    /// More leaves or operations than a `Calc` has room for.
    TooComplex,
};

/// How deep the parentheses may go.
///
/// `calc((((...))))` makes the parser recurse, and the parser is handed
/// documents by whoever supplied them -- so it is bounded here, once, rather
/// than guarded at each level.
pub const max_depth = 32;

const Function = enum {
    calc,
    min,
    max,
    clamp,
    round,
    mod,
    rem,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    pow,
    sqrt,
    hypot,
    log,
    exp,
    abs,
    sign,
};

const functions = std.StaticStringMapWithEql(Function, std.static_string_map.eqlAsciiIgnoreCase)
    .initComptime(blk: {
    const info = @typeInfo(Function).@"enum";
    var pairs: [info.field_names.len]struct { []const u8, Function } = undefined;
    for (info.field_names, info.field_values, 0..) |name, value, i| pairs[i] = .{ name, @fromBackingInt(@intCast(value)) };
    break :blk pairs;
});

/// Whether `name` is one of the math functions.
pub fn isMathFunction(name: []const u8) bool {
    return functions.get(name) != null;
}

/// A name an expression may use for a number, beside the constants.
///
/// What a relative color's channel keywords are: in `rgb(from red r g
/// calc(b + 10))`, `b` is the origin color's blue channel, a number known by
/// the time the expression is read.
pub const Variable = struct {
    name: []const u8,
    value: f64,
};

/// The math function `text` holds, or an error.
///
/// Returns `BadCalc` when the text is not one at all, which is what lets a
/// caller try this and then try something else.
pub fn parse(text: []const u8) Error!Calc {
    return parseWith(text, &.{});
}

/// `parse`, with names that stand for numbers. A variable is matched
/// without regard to ASCII case, as a keyword is.
pub fn parseWith(text: []const u8, variables: []const Variable) Error!Calc {
    var out: Calc = .{};
    var p: Parser = .{ .text = text, .t = .init(text), .tok = undefined, .out = &out, .variables = variables };
    p.tok = p.t.next();
    p.skipSpace();

    if (p.tok.tag != .function or !isMathFunction(p.tok.value.slice(text))) return error.BadCalc;
    out.root = try p.term(0);
    p.skipSpace();
    // Anything after the `)` means the value was not a math function on its
    // own.
    if (p.tok.tag != .eof) return error.BadCalc;
    return out;
}

/// Whether `text` begins with a math function, so a caller can tell "not a
/// calc" from "a calc that is wrong" without catching an error for the
/// common case.
pub fn looksLikeCalc(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return tok.tag == .function and isMathFunction(tok.value.slice(text));
}

const Parser = struct {
    text: []const u8,
    t: tokenizer.Tokenizer,
    tok: tokenizer.Token,
    out: *Calc,
    variables: []const Variable = &.{},

    fn bump(self: *Parser) void {
        self.tok = self.t.next();
    }

    fn skipSpace(self: *Parser) void {
        while (self.tok.tag == .whitespace) self.bump();
    }

    fn isDelim(self: *const Parser, c: u8) bool {
        return self.tok.tag == .delim and self.text[self.tok.loc.start] == c;
    }

    fn mark(self: *const Parser) Mark {
        return .{ .nodes = self.out.node_count, .leaves = self.out.leaf_count };
    }

    fn node(self: *const Parser, i: u8) Node {
        return self.out.nodes[i];
    }

    /// Replaces everything since `m` with one leaf. Everything since `m` is
    /// the subtree being folded: the parser is recursive descent, so an
    /// operand's nodes are all allocated after the ones before it and none
    /// after it until it returns.
    fn fold(self: *Parser, m: Mark, s: Sum) Error!u8 {
        self.out.node_count = m.nodes;
        self.out.leaf_count = m.leaves;
        return self.out.pushLeaf(s);
    }

    /// An operation on nodes already read, folded to a leaf at once when
    /// nothing under it depends on the context.
    fn op(self: *Parser, m: Mark, n: Node) Error!u8 {
        var full = n;
        full.constant = self.node(n.a).constant and (!n.op.isBinary() or self.node(n.b).constant);
        if (full.constant) {
            const a = self.out.eval(n.a, .{}, 0);
            const b = if (n.op.isBinary()) self.out.eval(n.b, .{}, 0) else 0;
            return self.fold(m, Sum.of(full.type, apply(full, a, b)));
        }
        return self.out.push(full);
    }

    /// `product (('+' | '-') product)*`.
    ///
    /// CSS requires whitespace on both sides of `+` and `-` here, and that
    /// falls out of the tokenizer rather than being checked: `1px+1px` is a
    /// dimension followed by *another dimension* whose value is `+1`,
    /// because a sign starts a number. So it arrives as two terms with no
    /// operator between them, which is what the loop below refuses.
    fn sum(self: *Parser, depth: u32) Error!u8 {
        const m = self.mark();
        var acc = try self.product(depth);
        while (true) {
            self.skipSpace();
            const sign: f64 = if (self.isDelim('+'))
                1
            else if (self.isDelim('-'))
                -1
            else
                return acc;
            self.bump();
            self.skipSpace();
            const rhs = try self.product(depth);
            if (self.node(acc).type != self.node(rhs).type) return error.TypeMismatch;
            if (self.out.leafOf(acc)) |x| {
                if (self.out.leafOf(rhs)) |y| {
                    acc = try self.fold(m, Sum.add(x, y, sign));
                    continue;
                }
            }
            acc = try self.op(m, .{
                .op = if (sign > 0) .add else .sub,
                .a = acc,
                .b = rhs,
                .type = self.node(acc).type,
                .constant = false,
            });
        }
    }

    /// `term (('*' | '/') term)*`.
    fn product(self: *Parser, depth: u32) Error!u8 {
        const m = self.mark();
        var acc = try self.term(depth);
        while (true) {
            self.skipSpace();
            const dividing = if (self.isDelim('*'))
                false
            else if (self.isDelim('/'))
                true
            else
                return acc;
            self.bump();
            self.skipSpace();
            const rhs = try self.term(depth);
            const lt = self.node(acc).type;
            const rt = self.node(rhs).type;

            if (dividing) {
                // Only by a plain number: a length divided by a length is a
                // ratio, and there is nowhere in a box model to put one.
                if (rt != .number) return error.NotLinear;
                if (self.out.leafOf(acc)) |x| {
                    if (self.out.leafOf(rhs)) |y| {
                        acc = try self.fold(m, x.scaled(1 / y.number));
                        continue;
                    }
                }
                acc = try self.op(m, .{ .op = .div, .a = acc, .b = rhs, .type = lt, .constant = false });
                continue;
            }
            // Multiplication needs one side to be a plain number, because
            // two lengths multiplied is an area and CSS has no such thing.
            if (lt != .number and rt != .number) return error.NotLinear;
            if (self.out.leafOf(acc)) |x| {
                if (self.out.leafOf(rhs)) |y| {
                    acc = try self.fold(m, if (rt == .number) x.scaled(y.number) else y.scaled(x.number));
                    continue;
                }
            }
            acc = try self.op(m, .{
                .op = .mul,
                .a = acc,
                .b = rhs,
                .type = if (lt == .number) rt else lt,
                .constant = false,
            });
        }
    }

    /// A term: a number, a dimension, a percentage, a constant, a
    /// parenthesised sum, or a function.
    fn term(self: *Parser, depth: u32) Error!u8 {
        self.skipSpace();
        if (depth >= max_depth) return error.TooDeep;

        switch (self.tok.tag) {
            .number => {
                const v = self.tok.number(self.text);
                self.bump();
                return self.out.pushLeaf(.{ .number = v });
            },
            .percentage => {
                const v = self.tok.number(self.text);
                self.bump();
                return self.out.pushLeaf(.{ .percentage = v, .has_percentage = true });
            },
            .dimension => {
                if (values.lengthFromToken(self.text, self.tok)) |length| {
                    var s: Sum = .{ .has_length = true };
                    s.lengths[@backingInt(length.unit)] = length.value;
                    self.bump();
                    return self.out.pushLeaf(s);
                }
                if (angle.fromToken(self.text, self.tok, .refuse)) |a| {
                    self.bump();
                    return self.out.pushLeaf(.{ .degrees = a.degrees, .has_angle = true });
                }
                return error.BadCalc;
            },
            .ident => {
                // CSS Values §10.7.1's constants, and whatever the caller
                // named -- first, since a relative color's channels are
                // what it is for.
                const word = self.tok.value.slice(self.text);
                for (self.variables) |variable| {
                    if (std.ascii.eqlIgnoreCase(word, variable.name)) {
                        self.bump();
                        return self.out.pushLeaf(.{ .number = variable.value });
                    }
                }
                const v: f64 = if (std.ascii.eqlIgnoreCase(word, "e"))
                    std.math.e
                else if (std.ascii.eqlIgnoreCase(word, "pi"))
                    std.math.pi
                else if (std.ascii.eqlIgnoreCase(word, "infinity"))
                    std.math.inf(f64)
                else if (std.ascii.eqlIgnoreCase(word, "-infinity"))
                    -std.math.inf(f64)
                else if (std.ascii.eqlIgnoreCase(word, "nan"))
                    std.math.nan(f64)
                else
                    return error.BadCalc;
                self.bump();
                return self.out.pushLeaf(.{ .number = v });
            },
            .open_paren => {
                self.bump();
                const inner = try self.sum(depth + 1);
                self.skipSpace();
                if (self.tok.tag != .close_paren) return error.BadCalc;
                self.bump();
                return inner;
            },
            .function => {
                const f = functions.get(self.tok.value.slice(self.text)) orelse return error.BadCalc;
                self.bump();
                const out = try self.function(f, depth + 1);
                self.skipSpace();
                if (self.tok.tag != .close_paren) return error.BadCalc;
                self.bump();
                return out;
            },
            else => return error.BadCalc,
        }
    }

    /// The comma between two arguments.
    fn comma(self: *Parser) Error!void {
        self.skipSpace();
        if (self.tok.tag != .comma) return error.BadCalc;
        self.bump();
    }

    fn more(self: *Parser) bool {
        self.skipSpace();
        if (self.tok.tag != .comma) return false;
        self.bump();
        return true;
    }

    fn want(self: *Parser, i: u8, t: Type) Error!void {
        if (self.node(i).type != t) return error.TypeMismatch;
    }

    fn same(self: *Parser, a: u8, b: u8) Error!void {
        if (self.node(a).type != self.node(b).type) return error.TypeMismatch;
    }

    fn unary(self: *Parser, m: Mark, o: Op, a: u8, t: Type) Error!u8 {
        return self.op(m, .{ .op = o, .a = a, .type = t, .arg = self.node(a).type, .constant = false });
    }

    fn binary(self: *Parser, m: Mark, o: Op, a: u8, b: u8, t: Type) Error!u8 {
        return self.op(m, .{ .op = o, .a = a, .b = b, .type = t, .arg = self.node(a).type, .constant = false });
    }

    /// The arguments of one function and the `)` after them are the
    /// caller's; this reads what is between.
    fn function(self: *Parser, f: Function, depth: u32) Error!u8 {
        const m = self.mark();
        switch (f) {
            // A nested `calc()` is just parentheses with a word in front,
            // which is what CSS says it is.
            .calc => return self.sum(depth),

            // Any number of arguments of one type, folded pairwise:
            // `min(a, b, c)` is `min(min(a, b), c)`, which is the same
            // thing and needs no list.
            .min, .max, .hypot => {
                const o: Op = switch (f) {
                    .min => .min,
                    .max => .max,
                    else => .hypot,
                };
                var acc = try self.sum(depth);
                while (self.more()) {
                    const next = try self.sum(depth);
                    try self.same(acc, next);
                    acc = try self.binary(m, o, acc, next, self.node(acc).type);
                }
                return acc;
            },

            // `clamp(MIN, VAL, MAX)` is `max(MIN, min(VAL, MAX))`, which is
            // also what makes MIN win when it is larger than MAX.
            .clamp => {
                const lo = try self.sum(depth);
                try self.comma();
                const inner = self.mark();
                const val = try self.sum(depth);
                try self.comma();
                const hi = try self.sum(depth);
                try self.same(lo, val);
                try self.same(val, hi);
                const t = self.node(lo).type;
                const upper = try self.binary(inner, .min, val, hi, t);
                return self.binary(m, .max, lo, upper, t);
            },

            .round => {
                var how: Rounding = .nearest;
                self.skipSpace();
                if (self.tok.tag == .ident) {
                    const word = self.tok.value.slice(self.text);
                    const strategy: ?Rounding = if (std.ascii.eqlIgnoreCase(word, "nearest"))
                        .nearest
                    else if (std.ascii.eqlIgnoreCase(word, "up"))
                        .up
                    else if (std.ascii.eqlIgnoreCase(word, "down"))
                        .down
                    else if (std.ascii.eqlIgnoreCase(word, "to-zero"))
                        .to_zero
                    else
                        null;
                    if (strategy) |s| {
                        how = s;
                        self.bump();
                        try self.comma();
                    }
                }
                const a = try self.sum(depth);
                const b = if (self.more()) try self.sum(depth) else blk: {
                    // The step may be left out only when rounding a number,
                    // and is then one.
                    try self.want(a, .number);
                    break :blk try self.out.pushLeaf(.{ .number = 1 });
                };
                try self.same(a, b);
                return self.op(m, .{
                    .op = .round,
                    .a = a,
                    .b = b,
                    .type = self.node(a).type,
                    .rounding = how,
                    .constant = false,
                });
            },

            .mod, .rem, .atan2 => {
                const a = try self.sum(depth);
                try self.comma();
                const b = try self.sum(depth);
                try self.same(a, b);
                const o: Op = switch (f) {
                    .mod => .mod,
                    .rem => .rem,
                    else => .atan2,
                };
                return self.binary(m, o, a, b, if (f == .atan2) .angle else self.node(a).type);
            },

            .sin, .cos, .tan => {
                const a = try self.sum(depth);
                if (self.node(a).type == .length) return error.TypeMismatch;
                const o: Op = switch (f) {
                    .sin => .sin,
                    .cos => .cos,
                    else => .tan,
                };
                return self.unary(m, o, a, .number);
            },

            .asin, .acos, .atan => {
                const a = try self.sum(depth);
                try self.want(a, .number);
                const o: Op = switch (f) {
                    .asin => .asin,
                    .acos => .acos,
                    else => .atan,
                };
                return self.unary(m, o, a, .angle);
            },

            .pow => {
                const a = try self.sum(depth);
                try self.comma();
                const b = try self.sum(depth);
                try self.want(a, .number);
                try self.want(b, .number);
                return self.binary(m, .pow, a, b, .number);
            },

            .sqrt, .exp => {
                const a = try self.sum(depth);
                try self.want(a, .number);
                return self.unary(m, if (f == .sqrt) .sqrt else .exp, a, .number);
            },

            // `log(x, b)` is `ln(x) / ln(b)`.
            .log => {
                const x = try self.sum(depth);
                try self.want(x, .number);
                const lx = try self.unary(m, .ln, x, .number);
                if (!self.more()) return lx;
                const inner = self.mark();
                const base = try self.sum(depth);
                try self.want(base, .number);
                const lb = try self.unary(inner, .ln, base, .number);
                return self.binary(m, .div, lx, lb, .number);
            },

            .abs => {
                const a = try self.sum(depth);
                return self.unary(m, .abs, a, self.node(a).type);
            },

            .sign => {
                const a = try self.sum(depth);
                return self.unary(m, .sign, a, .number);
            },
        }
    }
};

// -- tests -------------------------------------------------------------------

fn expectTerms(text: []const u8, want: Sum) !void {
    const c = parse(text) catch |err| {
        std.debug.print("\n  {s}: {t}\n", .{ text, err });
        return err;
    };
    const got = c.linear() orelse {
        std.debug.print("\n  {s}: not a single sum\n", .{text});
        return error.TestUnexpectedResult;
    };
    testing.expectApproxEqAbs(want.number, got.number, 1e-9) catch |e| {
        std.debug.print("\n  {s}: number\n", .{text});
        return e;
    };
    testing.expectApproxEqAbs(want.percentage, got.percentage, 1e-9) catch |e| {
        std.debug.print("\n  {s}: percentage\n", .{text});
        return e;
    };
    testing.expectApproxEqAbs(want.degrees, got.degrees, 1e-9) catch |e| {
        std.debug.print("\n  {s}: degrees\n", .{text});
        return e;
    };
    for (want.lengths, got.lengths, 0..) |w, g, i| {
        testing.expectApproxEqAbs(w, g, 1e-9) catch |e| {
            std.debug.print("\n  {s}: {s}\n", .{ text, @tagName(@as(Unit, @fromBackingInt(@intCast(i)))) });
            return e;
        };
    }
}

fn withPx(px: f64) Sum {
    return Sum.of(.length, px);
}

fn expectValue(text: []const u8, ctx: values.Context, whole: f64, want: f64) !void {
    const c = parse(text) catch |err| {
        std.debug.print("\n  {s}: {t}\n", .{ text, err });
        return err;
    };
    testing.expectApproxEqAbs(want, c.resolve(ctx, whole), 1e-9) catch |e| {
        std.debug.print("\n  {s}: {d}\n", .{ text, c.resolve(ctx, whole) });
        return e;
    };
}

test "a calc reduces to a sum while it is being read" {
    // There is no tree afterwards: the arithmetic happens once, and what
    // comes out is one leaf however long the expression was.
    try expectTerms("calc(1px)", withPx(1));
    try expectTerms("calc(1px + 2px)", withPx(3));
    try expectTerms("calc(3px - 1px)", withPx(2));
    try expectTerms("calc(2 * 3px)", withPx(6));
    try expectTerms("calc(3px * 2)", withPx(6));
    try expectTerms("calc(6px / 2)", withPx(3));
    try expectTerms("calc(1in)", withPx(96));
    // Absolute units were folded to pixels before they got here, so they
    // add up with each other without the sum having to know the table.
    try expectTerms("calc(1in - 48px)", withPx(48));

    // Precedence, and parentheses.
    try expectTerms("calc(1px + 2 * 3px)", withPx(7));
    try expectTerms("calc((1px + 2px) * 3)", withPx(9));
    try expectTerms("calc(2 * (3px + 1px))", withPx(8));
    // Nesting one inside another is parentheses with a word in front.
    try expectTerms("calc(calc(1px + 1px) * 2)", withPx(4));

    var mixed: Sum = .{ .percentage = 100, .has_percentage = true, .has_length = true };
    mixed.lengths[@backingInt(Unit.em)] = -2;
    mixed.lengths[@backingInt(Unit.px)] = 10;
    try expectTerms("calc(100% - 2em + 10px)", mixed);

    var halved: Sum = .{ .percentage = 50, .has_percentage = true, .has_length = true };
    halved.lengths[@backingInt(Unit.px)] = -5;
    try expectTerms("calc((100% - 10px) / 2)", halved);

    // Unlike terms stay apart, because nothing can add them until the
    // context is known.
    var two: Sum = .{ .has_length = true };
    two.lengths[@backingInt(Unit.em)] = 1;
    two.lengths[@backingInt(Unit.px)] = 1;
    try expectTerms("calc(1em + 1px)", two);

    // Angles are a sum of their own, in degrees.
    try expectTerms("calc(90deg + 0.25turn)", .{ .degrees = 180, .has_angle = true });
}

test "what a calc cannot mean" {
    // Nowhere in a sum of lengths to put an area.
    try testing.expectError(error.NotLinear, parse("calc(1px * 2px)"));
    try testing.expectError(error.NotLinear, parse("calc(1px / 1em)"));
    try testing.expectError(error.NotLinear, parse("calc(100% * 50%)"));
    // And types that do not add.
    try testing.expectError(error.TypeMismatch, parse("calc(1px + 2)"));
    try testing.expectError(error.TypeMismatch, parse("calc(1px + 10deg)"));
    try testing.expectError(error.TypeMismatch, parse("min(1px, 2)"));
    try testing.expectError(error.TypeMismatch, parse("clamp(1px, 2deg, 3px)"));
    try testing.expectError(error.TypeMismatch, parse("sin(1px)"));
    try testing.expectError(error.TypeMismatch, parse("pow(2px, 2)"));
    // The step of `round()` may be left out only for a number.
    try testing.expectError(error.TypeMismatch, parse("round(1.5px)"));

    // Syntax.
    for ([_][]const u8{
        "calc()",
        "calc(1px +)",
        "calc(+ 1px)",
        "calc(1px 2px)",
        "calc((1px)",
        "calc(1px))",
        "calc(1px) 2px",
        "1px",
        "",
        "notcalc(1px)",
        "min()",
        "min(1px,)",
        "clamp(1px, 2px)",
        "mod(1px)",
        "round(sideways, 1px, 2px)",
        "calc(foo)",
        "calc(1px + unknown(2px))",
        // CSS wants whitespace on both sides of `+` and `-`, and the
        // tokenizer enforces it for free: `1px+1px` is a dimension followed
        // by another dimension whose value is `+1`, which is two terms with
        // no operator between them.
        "calc(1px+1px)",
        "calc(1px-1px)",
    }) |t| {
        testing.expect(std.meta.isError(parse(t))) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }
    // Multiplication and division need no space, and do not get this wrong.
    try expectTerms("calc(2*3px)", withPx(6));
    try expectTerms("calc(6px/2)", withPx(3));
}

test "dividing by zero is an infinity, not an error" {
    // CSS Values §10.9. The units the expression never mentioned stay
    // absent rather than becoming `0 * inf`.
    const c = try parse("calc(1px / 0)");
    try testing.expect(std.math.isPositiveInf(c.resolve(.{}, 0)));
    const n = try parse("calc(-1px / 0)");
    try testing.expect(std.math.isNegativeInf(n.resolve(.{}, 0)));
    // NaN at the top comes back as zero.
    try expectValue("calc(0px / 0)", .{}, 0, 0);
    try expectValue("calc(1px * NaN)", .{}, 0, 0);
}

test "min, max and clamp wait for the context when they have to" {
    const ctx: values.Context = .{
        .font_size = 20,
        .viewport_width = 1000,
        .viewport_height = 500,
    };
    // 10vw is 100px and 2em is 40px here.
    try expectValue("min(10vw, 2em)", ctx, 0, 40);
    try expectValue("max(10vw, 2em)", ctx, 0, 100);
    try expectValue("min(10vw, 2em, 30px)", ctx, 0, 30);
    try expectValue("clamp(1rem, 2.5vw, 3rem)", ctx, 0, 25);
    try expectValue("clamp(1rem, 1vw, 3rem)", ctx, 0, 16);
    try expectValue("clamp(1rem, 10vw, 3rem)", ctx, 0, 48);
    // MIN wins when it is larger than MAX.
    try expectValue("clamp(50px, 10px, 20px)", ctx, 0, 50);
    // A percentage in one is of the same whole as anywhere else.
    try expectValue("min(50%, 300px)", ctx, 400, 200);
    try expectValue("min(50%, 300px)", ctx, 800, 300);
    // Arithmetic around one, and inside one.
    try expectValue("calc(min(10vw, 2em) * 2 + 5px)", ctx, 0, 85);
    try expectValue("max(1em + 10px, 25px)", ctx, 0, 30);
    try expectValue("calc(100% - clamp(10px, 5%, 50px))", ctx, 400, 380);

    // Depending on nothing, it is worked out while reading and is one leaf.
    const folded = try parse("min(10px, 1in, 2cm)");
    try testing.expect(folded.linear() != null);
    try testing.expectEqual(@as(?f64, 10), folded.constant());
    // Depending on the context, it is not.
    const kept = try parse("min(10vw, 2em)");
    try testing.expect(kept.linear() == null);
    try testing.expectEqual(@as(?f64, null), kept.constant());
}

test "the stepped functions" {
    const ctx: values.Context = .{ .font_size = 10 };
    try expectValue("round(2.5)", ctx, 0, 3);
    try expectValue("round(-2.5)", ctx, 0, -2);
    try expectValue("round(17px, 5px)", ctx, 0, 15);
    try expectValue("round(18px, 5px)", ctx, 0, 20);
    try expectValue("round(up, 11px, 5px)", ctx, 0, 15);
    try expectValue("round(down, 14px, 5px)", ctx, 0, 10);
    try expectValue("round(to-zero, -14px, 5px)", ctx, 0, -10);
    try expectValue("round(nearest, 1.4em, 5px)", ctx, 0, 15);
    // The sign of the step does not matter.
    try expectValue("round(17px, -5px)", ctx, 0, 15);

    // `mod()` takes the sign of the step and `rem()` that of the value.
    try expectValue("mod(-7px, 3px)", ctx, 0, 2);
    try expectValue("rem(-7px, 3px)", ctx, 0, -1);
    try expectValue("mod(7, -3)", ctx, 0, -2);
    try expectValue("rem(1em, 3px)", ctx, 0, 1);
}

test "the trigonometric and exponential functions" {
    try expectValue("sin(30deg)", .{}, 0, 0.5);
    try expectValue("cos(0.5turn)", .{}, 0, -1);
    try expectValue("sin(pi / 2)", .{}, 0, 1);
    try expectValue("tan(45deg)", .{}, 0, 1);
    try testing.expect(std.math.isPositiveInf((try parse("tan(90deg)")).resolve(.{}, 0)));
    try expectValue("asin(1)", .{}, 0, 90);
    try expectValue("acos(-1)", .{}, 0, 180);
    try expectValue("atan(1)", .{}, 0, 45);
    try expectValue("atan2(1px, -1px)", .{}, 0, 135);
    try testing.expectEqual(Type.angle, (try parse("atan(1)")).kind());
    try testing.expectEqual(Type.number, (try parse("sin(1deg)")).kind());

    try expectValue("pow(2, 10)", .{}, 0, 1024);
    try expectValue("sqrt(16)", .{}, 0, 4);
    try expectValue("hypot(3px, 4px)", .{}, 0, 5);
    try expectValue("hypot(3px)", .{}, 0, 3);
    try expectValue("log(e)", .{}, 0, 1);
    try expectValue("log(8, 2)", .{}, 0, 3);
    try expectValue("exp(0)", .{}, 0, 1);
    try expectValue("abs(-3px)", .{}, 0, 3);
    try expectValue("sign(-3px)", .{}, 0, -1);
    try testing.expectEqual(Type.number, (try parse("sign(-3px)")).kind());

    // Scaling by what only the context can say.
    const ctx: values.Context = .{ .font_size = 20 };
    try expectValue("calc(10px * sign(1em - 30px))", ctx, 0, -10);
    try expectValue("calc(1em * pow(2, 3))", ctx, 0, 160);
}

test "a variable is a number the caller named" {
    const vars = [_]Variable{ .{ .name = "r", .value = 200 }, .{ .name = "alpha", .value = 0.5 } };
    try testing.expectEqual(@as(?f64, 100), (try parseWith("calc(r / 2)", &vars)).constant());
    try testing.expectEqual(@as(?f64, 0.25), (try parseWith("calc(ALPHA * 0.5)", &vars)).constant());
    try testing.expectEqual(@as(?f64, 200), (try parseWith("max(r, 10)", &vars)).constant());
    // Without it, the name is nothing.
    try testing.expectError(error.BadCalc, parse("calc(r / 2)"));
}

test "nesting is bounded, so the parser cannot be driven off the stack" {
    const gpa = testing.allocator;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, "calc(");
    for (0..max_depth + 2) |_| try deep.append(gpa, '(');
    try deep.appendSlice(gpa, "1px");
    for (0..max_depth + 2) |_| try deep.append(gpa, ')');
    try deep.append(gpa, ')');
    try testing.expectError(error.TooDeep, parse(deep.items));
}

test "a tree too big for the arrays is refused, not grown" {
    const gpa = testing.allocator;
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(gpa);
    try wide.appendSlice(gpa, "min(");
    for (0..max_leaves + 1) |i| {
        if (i > 0) try wide.appendSlice(gpa, ", ");
        try wide.print(gpa, "{d}em + 1vw", .{i});
    }
    try wide.append(gpa, ')');
    try testing.expectError(error.TooComplex, parse(wide.items));

    // The same number of arguments that depend on nothing folds as it goes
    // and never runs out of room.
    wide.clearRetainingCapacity();
    try wide.appendSlice(gpa, "min(");
    for (0..100) |i| {
        if (i > 0) try wide.appendSlice(gpa, ", ");
        try wide.print(gpa, "{d}px", .{i + 1});
    }
    try wide.append(gpa, ')');
    try testing.expectEqual(@as(?f64, 1), (try parse(wide.items)).constant());
}

test "resolving one needs the same things a length does" {
    const ctx: values.Context = .{
        .font_size = 20,
        .viewport_width = 1000,
        .viewport_height = 500,
    };
    // `calc(100% - 2em)` of a 400px box, with a 20px font.
    const c = try parse("calc(100% - 2em)");
    try testing.expectApproxEqAbs(@as(f64, 360), c.resolve(ctx, 400), 1e-9);

    const v = try parse("calc(50vw + 10px)");
    try testing.expectApproxEqAbs(@as(f64, 510), v.resolve(ctx, 0), 1e-9);

    // A plain number stays a plain number, which is what lets one be
    // multiplied by something.
    const n = try parse("calc(2 + 3)");
    try testing.expect(n.isNumber());
    try testing.expectApproxEqAbs(@as(f64, 5), n.resolve(ctx, 0), 1e-9);
    try testing.expect(!(try parse("calc(1px)")).isNumber());

    // A percentage that cancels is still a percentage: `calc(0% + 1px)` is a
    // length-percentage and `calc(1px)` is a length, and a property may take
    // one and not the other.
    const cancelled = try parse("calc(50% - 50% + 1px)");
    try testing.expect(cancelled.has_percentage);
    try testing.expectApproxEqAbs(@as(f64, 0), cancelled.linear().?.percentage, 1e-9);
    try testing.expect(!(try parse("calc(1px)")).has_percentage);
}

test "`looksLikeCalc` tells `not a calc` from `a calc that is wrong`" {
    // So a caller can try a plain length first and only then reach for this,
    // without catching an error on every ordinary value.
    try testing.expect(looksLikeCalc("calc(1px)"));
    try testing.expect(looksLikeCalc("  CALC( anything at all"));
    try testing.expect(looksLikeCalc("min(1px,2px)"));
    try testing.expect(looksLikeCalc("Clamp(1px, 2px, 3px)"));
    try testing.expect(!looksLikeCalc("1px"));
    try testing.expect(!looksLikeCalc("var(--x)"));
    try testing.expect(!looksLikeCalc(""));
}
