// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The syntax a registered custom property takes: CSS Properties and Values
//! API Level 1 §5.
//!
//! `@property --gap { syntax: "<length>+"; ... }` says that `--gap` holds one
//! or more lengths and nothing else, so `--gap: red` is not a value it can
//! have. That is checked after substitution, where a value that does not fit
//! is *invalid at computed-value time* -- which for a registered property is
//! its initial value, or its parent's if it inherits -- rather than being
//! carried around as text that means nothing.
//!
//! A syntax string is `*`, which accepts anything, or alternatives separated
//! by `|`: a data type in angle brackets, or an identifier standing for
//! itself, either followed by `+` for a space-separated list of them or `#`
//! for a comma-separated one. `<transform-list>` is a list already and takes
//! neither.
//!
//! This is the grammar alone, which the stylesheet parser needs in order to
//! know whether an `@property` rule is valid at all. Whether a value fits
//! one is `values.registered.accepts`, which reads it with the parsers the
//! rest of the library reads values with -- and which the parser does not
//! import, because nothing below the values layer does.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("tokenizer.zig");

/// A data type a syntax string may name.
pub const Type = enum {
    length,
    number,
    percentage,
    length_percentage,
    color,
    image,
    url,
    integer,
    angle,
    time,
    resolution,
    transform_function,
    custom_ident,
    string,
    transform_list,

    fn named(text: []const u8) ?Type {
        const names = [_]struct { []const u8, Type }{
            .{ "length", .length },
            .{ "number", .number },
            .{ "percentage", .percentage },
            .{ "length-percentage", .length_percentage },
            .{ "color", .color },
            .{ "image", .image },
            .{ "url", .url },
            .{ "integer", .integer },
            .{ "angle", .angle },
            .{ "time", .time },
            .{ "resolution", .resolution },
            .{ "transform-function", .transform_function },
            .{ "custom-ident", .custom_ident },
            .{ "string", .string },
            .{ "transform-list", .transform_list },
        };
        for (names) |n| if (std.mem.eql(u8, text, n[0])) return n[1];
        return null;
    }
};

pub const Multiplier = enum {
    one,
    /// `+`: one or more, separated by whitespace.
    space,
    /// `#`: one or more, separated by commas.
    comma,
};

pub const Component = struct {
    kind: union(enum) {
        type: Type,
        /// An identifier that stands for itself, compared exactly.
        ident: []const u8,
    },
    multiplier: Multiplier = .one,
};

/// How many alternatives one syntax string may hold. The grammar has no
/// limit; this is so that a `Syntax` is a value rather than an allocation,
/// and no registration anybody writes comes near it.
pub const max_components = 16;

pub const Syntax = struct {
    /// `*`, which accepts any value at all.
    universal: bool = false,
    components: [max_components]Component = undefined,
    len: u8 = 0,

    pub const any: Syntax = .{ .universal = true };

    pub fn alternatives(self: *const Syntax) []const Component {
        return self.components[0..self.len];
    }
};

/// The syntax `text` describes -- the contents of the descriptor's string,
/// without its quotes -- or null when it is not a syntax string, which makes
/// the whole `@property` rule invalid.
pub fn parse(text: []const u8) ?Syntax {
    const whole = std.mem.trim(u8, text, " \t\r\n\x0c");
    if (std.mem.eql(u8, whole, "*")) return .any;

    var out: Syntax = .{};
    var rest = whole;
    while (true) {
        const bar = std.mem.findScalar(u8, rest, '|');
        const piece = std.mem.trim(u8, if (bar) |b| rest[0..b] else rest, " \t\r\n\x0c");
        if (out.len == max_components) return null;
        out.components[out.len] = component(piece) orelse return null;
        out.len += 1;
        rest = rest[(bar orelse break) + 1 ..];
    }
    return out;
}

fn component(piece: []const u8) ?Component {
    if (piece.len == 0) return null;
    var body = piece;
    var multiplier: Multiplier = .one;
    switch (body[body.len - 1]) {
        '+' => multiplier = .space,
        '#' => multiplier = .comma,
        else => {},
    }
    if (multiplier != .one) body = body[0 .. body.len - 1];

    if (body.len >= 2 and body[0] == '<' and body[body.len - 1] == '>') {
        const t = Type.named(body[1 .. body.len - 1]) orelse return null;
        // A list of lists is not a thing the grammar has.
        if (t == .transform_list and multiplier != .one) return null;
        return .{ .kind = .{ .type = t }, .multiplier = multiplier };
    }

    // An identifier standing for itself: one token, and not a word CSS
    // already means something by.
    var t: tokenizer.Tokenizer = .init(body);
    const tok = t.next();
    if (tok.tag != .ident or tok.needs_decode or tok.loc.end != body.len) return null;
    if (isReserved(body)) return null;
    return .{ .kind = .{ .ident = body }, .multiplier = multiplier };
}

/// The CSS-wide keywords and `default`, which no identifier in a syntax or a
/// `<custom-ident>` may be.
pub fn isReserved(word: []const u8) bool {
    for ([_][]const u8{ "initial", "inherit", "unset", "revert", "revert-layer", "default" }) |k| {
        if (std.ascii.eqlIgnoreCase(word, k)) return true;
    }
    return false;
}

/// Whether `value` can be an `initial-value`: CSS Properties and Values §3.3
/// wants it *computationally independent*, the same everywhere, so it may
/// hold no `var()` and no length that depends on a font or a viewport.
///
/// Read off the tokens, so that the parser can ask it without the values
/// layer: a `var(` function, or a dimension in a relative unit, is enough to
/// say no.
pub fn isComputationallyIndependent(value: []const u8) bool {
    const relative = [_][]const u8{
        "em",  "ex",    "ch",    "cap",   "ic",    "lh",    "rem",
        "rlh", "vw",    "vh",    "vmin",  "vmax",  "vi",    "vb",
        "svw", "svh",   "svi",   "svb",   "svmin", "svmax", "lvw",
        "lvh", "lvi",   "lvb",   "lvmin", "lvmax", "dvw",   "dvh",
        "dvi", "dvb",   "dvmin", "dvmax", "cqw",   "cqh",   "cqi",
        "cqb", "cqmin", "cqmax",
    };
    var t: tokenizer.Tokenizer = .init(value);
    while (true) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return true,
            .function => if (std.ascii.eqlIgnoreCase(tok.value.slice(value), "var")) return false,
            .dimension => for (relative) |u| {
                if (std.ascii.eqlIgnoreCase(tok.unit.slice(value), u)) return false;
            },
            else => {},
        }
    }
}

// -- tests -------------------------------------------------------------------

test "what is not a syntax string" {
    for ([_][]const u8{
        "",
        "<nonsense>",
        "<length",
        "length>",
        "<length> <color>",
        "<length>++",
        "<transform-list>+",
        "inherit",
        "default | <length>",
        "<length> |",
        "| <length>",
        "* | <length>",
    }) |text| {
        testing.expect(parse(text) == null) catch |err| {
            std.debug.print("\n  `{s}` should not be a syntax\n", .{text});
            return err;
        };
    }
}

test "an initial value is the same everywhere" {
    try testing.expect(isComputationallyIndependent("10px"));
    try testing.expect(isComputationallyIndependent("1in 50%"));
    try testing.expect(isComputationallyIndependent("red"));
    try testing.expect(!isComputationallyIndependent("2em"));
    try testing.expect(!isComputationallyIndependent("calc(1px + 1vw)"));
    try testing.expect(!isComputationallyIndependent("var(--x)"));
}
