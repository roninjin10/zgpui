// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Feature queries: whether `@supports (display: grid)` holds.
//!
//! CSS Conditional Rules Level 3 §5, read over the tokenizer. The grammar is
//! here; the answer is not. §5 says a `<supports-decl>` is true "if the UA
//! supports the declaration", and this library is not the user agent -- it
//! hands a value back for something else to interpret, and that something
//! else is the only thing that knows whether it can do anything with
//! `backdrop-filter` or `color(display-p3 1 1 1)`.
//!
//! So the declaration is put to the consumer, through `Implementation`, and
//! everything around it -- `not`, `and`, `or`, the parentheses and the
//! forward-compatible escape hatch -- is worked out here.
//!
//! ## Answering it from the property table would be worse than not answering
//!
//! It is tempting, since there *is* a table: 155 property names, and
//! `properties.shorthand.accepts` with real value rules for the longhands
//! that shorthand expansion needed. But that function ends in `else => true`,
//! and the comment on that line says why -- "everything else is still the
//! consumer's to judge". Answering from it would say yes to
//! `(color: color(display-p3 1 1 1))` and yes to `(display: banana)`, and an
//! `@supports` answered wrongly does not drop a declaration, it admits or
//! excludes a whole block of them.
//!
//! ## Why the default is no
//!
//! An `Implementation{}` supports nothing, and that is not a stub standing in
//! for something better. It is exactly the behaviour `@supports` was designed
//! to produce for an implementation that lacks a feature: the enhancement
//! inside the block is dropped and whatever the sheet said outside it stands,
//! and `@supports not (...)` correctly lets a fallback in. A default that
//! guessed yes would claim knowledge this library does not have, in precisely
//! the cases people write `@supports` for.
//!
//! ## Unknown is false here, unlike a media query
//!
//! §5 makes `<general-enclosed>` plainly false -- it exists so that a syntax
//! nobody has yet does not invalidate the whole condition -- where Media
//! Queries 4 gives an unknown feature a third value. So there is no Kleene
//! logic in this file, and the difference is the specifications' and not an
//! inconsistency to tidy up.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const declaration = @import("declaration.zig");
const selector = @import("selector.zig");
const tokenizer = @import("tokenizer.zig");

/// How deep a condition's parentheses may nest before it is called false.
///
/// A bound rather than a stack, because a prelude is a document somebody else
/// wrote and `((((((...))))))` is free to write.
pub const max_depth = 16;

/// What the thing being styled can actually do.
///
/// A context and a function rather than a plain value, because "is this
/// declaration supported" is a question about an open-ended pair of strings
/// and there is no table that answers it. The context is whatever the
/// consumer needs and is never looked at here.
pub const Implementation = struct {
    context: ?*const anyopaque = null,
    /// Whether the implementation supports `property: value`.
    ///
    /// `value` is what the document wrote, trimmed, with a trailing
    /// `!important` removed -- §5 allows one and says it does not change
    /// whether the declaration is valid.
    declaration: *const fn (
        context: ?*const anyopaque,
        property: []const u8,
        value: []const u8,
    ) bool = nothing,

    /// The default: an implementation that supports no declaration at all.
    pub fn nothing(_: ?*const anyopaque, _: []const u8, _: []const u8) bool {
        return false;
    }
};

/// What a `selector()` test is answered against.
///
/// The one part of a feature query this library *can* answer for itself, and
/// the one the consumer could not: whether a selector parses is a question
/// about the selector parser, at the level and with the namespaces the sheet
/// is being read under. Null leaves `selector()` to be read as something
/// nobody understands, which is false.
pub const Selectors = struct {
    options: selector.Options,
};

/// Whether a feature query holds.
///
/// `gpa` is scratch for the `selector()` tests and is given back before this
/// returns; nothing it allocates outlives the call.
pub fn matches(
    gpa: Allocator,
    condition: []const u8,
    impl: Implementation,
    selectors: ?Selectors,
) Allocator.Error!bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var p: Parser = .{
        .src = condition,
        .t = .init(condition),
        .impl = impl,
        .selectors = selectors,
        .arena = arena.allocator(),
    };
    p.bump();
    p.skipSpace();
    if (p.tok.tag == .eof) return false;

    const result = try p.condition();
    p.skipSpace();
    // Anything left over is a condition nobody could read. §5 makes that
    // false rather than letting the part that did parse decide.
    if (p.tok.tag != .eof) return false;
    return result;
}

const Parser = struct {
    src: []const u8,
    t: tokenizer.Tokenizer,
    tok: tokenizer.Token = undefined,
    impl: Implementation,
    selectors: ?Selectors,
    arena: Allocator,
    depth: u8 = 0,

    fn bump(p: *Parser) void {
        p.tok = p.t.next();
    }

    fn skipSpace(p: *Parser) void {
        while (p.tok.tag == .whitespace) p.bump();
    }

    fn word(p: *Parser, name: []const u8) bool {
        return p.tok.tag == .ident and
            tokenizer.eqlDecoded(p.src, p.tok.value, name, .ascii);
    }

    fn eat(p: *Parser, name: []const u8) bool {
        if (!p.word(name)) return false;
        p.bump();
        p.skipSpace();
        return true;
    }

    /// `not X`, `X and Y and ...`, `X or Y or ...`.
    ///
    /// CSS forbids mixing `and` with `or` without parentheses, and so does
    /// this: the precedence nobody agrees on is the one not to guess at.
    ///
    /// `not(` and `or(` are *function* tokens rather than an identifier and
    /// a parenthesis, so "the keyword has to be followed by a space" needs
    /// no rule of its own -- `eat` asks for an identifier and a function is
    /// not one.
    fn condition(p: *Parser) Allocator.Error!bool {
        p.skipSpace();
        if (p.eat("not")) return !(try p.inParens());

        var result = try p.inParens();
        p.skipSpace();
        if (p.word("and")) {
            while (p.eat("and")) {
                // Both sides are always read: a condition is text to step
                // over whether or not its answer is still wanted, and
                // stopping early would leave the parser inside it.
                const next = try p.inParens();
                result = result and next;
                p.skipSpace();
            }
            return result;
        }
        while (p.eat("or")) {
            const next = try p.inParens();
            result = result or next;
            p.skipSpace();
        }
        return result;
    }

    /// A nested condition, a declaration, a `selector()`, or something
    /// nobody here understands.
    fn inParens(p: *Parser) Allocator.Error!bool {
        p.skipSpace();

        // `selector(...)`, from Conditional 4. A function rather than a
        // parenthesis, so it is looked for first.
        if (p.tok.tag == .function and
            tokenizer.eqlDecoded(p.src, p.tok.value, "selector", .ascii))
        {
            const inside = p.enclosed() orelse return false;
            return p.supportsSelector(inside);
        }
        if (p.tok.tag != .open_paren) {
            // §5's `<general-enclosed>`: step over it and say no.
            _ = p.enclosed();
            return false;
        }
        if (p.depth >= max_depth) {
            _ = p.enclosed();
            return false;
        }

        // `(` then `(` is a nested condition, and so is `(` then `not` --
        // but only where the `not` is the keyword rather than a property.
        // `(not: x)` is a declaration of a property called `not`, and two
        // tokens of lookahead are what tell them apart.
        const save = p.*;
        p.bump();
        p.skipSpace();
        var nested = p.tok.tag == .open_paren;
        if (!nested and p.word("not")) {
            p.bump();
            p.skipSpace();
            nested = p.tok.tag == .open_paren or p.tok.tag == .function;
        }
        p.* = save;

        if (nested) {
            p.depth += 1;
            defer p.depth -= 1;
            p.bump();
            const inner = try p.condition();
            p.skipSpace();
            if (p.tok.tag != .close_paren) return false;
            p.bump();
            return inner;
        }

        const inside = p.enclosed() orelse return false;
        return p.supportsDeclaration(inside);
    }

    /// The text inside the brackets that start here, with the brackets
    /// consumed, or null where they never close.
    fn enclosed(p: *Parser) ?[]const u8 {
        const opens = switch (p.tok.tag) {
            .open_paren, .function, .open_square, .open_curly => true,
            else => false,
        };
        if (!opens) {
            // A bare token is the whole of it -- `@supports mumble` -- and
            // is stepped over so that the caller sees what follows.
            if (p.tok.tag != .eof) p.bump();
            return null;
        }

        const from = p.tok.loc.end;
        var open: usize = 0;
        while (p.tok.tag != .eof) {
            switch (p.tok.tag) {
                .open_paren, .function, .open_square, .open_curly => open += 1,
                .close_paren, .close_square, .close_curly => {
                    open -= 1;
                    if (open == 0) {
                        const to = p.tok.loc.start;
                        p.bump();
                        return p.src[from..to];
                    }
                },
                else => {},
            }
            p.bump();
        }
        return null;
    }

    /// `( <declaration> )`, put to the consumer.
    fn supportsDeclaration(p: *Parser, text: []const u8) bool {
        var it = declaration.iterate(text);
        const decl = it.next() orelse return false;
        // Exactly one, or it is not a declaration: `(a:b;c:d)` is two, and
        // a property called `a` that takes `b;c:d` is not what was asked.
        if (it.next() != null) return false;
        return p.impl.declaration(p.impl.context, decl.name, decl.value);
    }

    /// `selector( <complex-selector> )`, answered by reading it.
    fn supportsSelector(p: *Parser, text: []const u8) Allocator.Error!bool {
        const s = p.selectors orelse return false;
        var used: u32 = 0;
        var options = s.options;
        // A budget of its own: a `selector()` test is thrown away, so it
        // must not spend the budget the sheet's real selectors are held to
        // -- and must still be bounded, because the text is a document's.
        options.budget = .{ .used = &used, .limit = 64 };
        const list = selector.parseList(p.arena, text, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        // §5 asks about *one* complex selector, so a list is not one.
        return list.len == 1;
    }
};

// -- tests -------------------------------------------------------------------

/// A consumer that knows a few things, which is the shape a real one has.
const Renderer = struct {
    known: []const []const u8,

    fn supports(context: ?*const anyopaque, property: []const u8, value: []const u8) bool {
        const self: *const Renderer = @ptrCast(@alignCast(context.?));
        for (self.known) |pair| {
            var it = std.mem.splitScalar(u8, pair, ':');
            const name = it.next().?;
            const want = it.rest();
            if (!std.mem.eql(u8, name, property)) continue;
            if (want.len == 0 or std.mem.eql(u8, want, value)) return true;
        }
        return false;
    }

    fn implementation(self: *const Renderer) Implementation {
        return .{ .context = self, .declaration = supports };
    }
};

fn holds(condition: []const u8, impl: Implementation) !bool {
    return matches(testing.allocator, condition, impl, null);
}

test "a feature query is answered by the consumer and read here" {
    const renderer: Renderer = .{ .known = &.{ "display:flex", "color:", "gap:1rem" } };
    const impl = renderer.implementation();

    try testing.expect(try holds("(display: flex)", impl));
    try testing.expect(!try holds("(display: grid)", impl));
    // A property it knows, whatever the value.
    try testing.expect(try holds("(color: rebeccapurple)", impl));
    try testing.expect(!try holds("(backdrop-filter: blur(1px))", impl));

    // The whitespace and the case of the property are the document's, and
    // reach the consumer as written -- it is the one that decides whether
    // `COLOR` is `color`.
    try testing.expect(try holds("( display : flex )", impl));

    // §5 allows a trailing `!important` and says it changes nothing about
    // whether the declaration is valid.
    try testing.expect(try holds("(display: flex !important)", impl));

    // And extra parentheses are allowed, for commenting a term out.
    try testing.expect(try holds("((display: flex))", impl));
    try testing.expect(try holds("(((display: flex)))", impl));
}

test "the default implementation supports nothing, on purpose" {
    // Not a stub standing in for something better: it is what makes an
    // enhancement block drop and the fallback outside it stand, which is
    // what a feature query is for.
    try testing.expect(!try holds("(display: flex)", .{}));
    try testing.expect(!try holds("(display: block)", .{}));
    // And it makes the other idiom work too, which is the point.
    try testing.expect(try holds("not (display: grid)", .{}));
}

test "`not`, `and`, `or`, and the one thing CSS will not let you mix" {
    const renderer: Renderer = .{ .known = &.{ "a:1", "b:2" } };
    const impl = renderer.implementation();

    try testing.expect(try holds("(a: 1)", impl));
    try testing.expect(!try holds("not (a: 1)", impl));
    try testing.expect(try holds("not (a: 9)", impl));

    try testing.expect(try holds("(a: 1) and (b: 2)", impl));
    try testing.expect(!try holds("(a: 1) and (b: 9)", impl));
    try testing.expect(try holds("(a: 1) or (b: 9)", impl));
    try testing.expect(!try holds("(a: 9) or (b: 9)", impl));
    try testing.expect(try holds("(a: 1) and (b: 2) and ((a: 1))", impl));

    // Mixing without parentheses is not allowed, and nor is it guessed at.
    try testing.expect(!try holds("(a: 1) and (b: 2) or (a: 9)", impl));
    // With parentheses it is fine.
    try testing.expect(try holds("((a: 1) and (b: 2)) or (a: 9)", impl));

    // `not(` and `or(` are function tokens rather than a keyword and a
    // parenthesis, so "the keyword must be followed by a space" needs no
    // rule of its own.
    try testing.expect(!try holds("not(a: 1)", impl));
    try testing.expect(!try holds("(a: 1)or(b: 2)", impl));
}

test "a property called `not` is a property, not a negation" {
    const renderer: Renderer = .{ .known = &.{"not:1"} };
    const impl = renderer.implementation();

    // Two tokens of lookahead is what tells them apart: the keyword is
    // followed by a parenthesis and the property by a colon.
    try testing.expect(try holds("(not: 1)", impl));
    try testing.expect(!try holds("(not (not: 1))", impl));
    try testing.expect(try holds("(not (not: 9))", impl));
}

test "what nobody here understands is false, and does not spoil the rest" {
    const renderer: Renderer = .{ .known = &.{"a:1"} };
    const impl = renderer.implementation();

    // §5's `<general-enclosed>`: false, and *not* a third value -- Media
    // Queries 4 gives an unknown feature one and this specification does
    // not, which is the specifications differing rather than this library.
    try testing.expect(!try holds("mumble(3)", impl));
    try testing.expect(!try holds("(mumble 3)", impl));
    // So `not` over it is true, unlike in a media query.
    try testing.expect(try holds("not mumble(3)", impl));

    try testing.expect(try holds("(a: 1) or mumble(3)", impl));
    try testing.expect(!try holds("(a: 1) and mumble(3)", impl));

    // A condition nobody can read at all is false rather than half-read.
    try testing.expect(!try holds("(a: 1", impl));
    try testing.expect(!try holds("(a: 1) and", impl));
    try testing.expect(!try holds("", impl));
    try testing.expect(!try holds(")", impl));
    try testing.expect(!try holds("(a: 1) (a: 1)", impl));
    // Two declarations in one test is not one declaration.
    try testing.expect(!try holds("(a: 1; b: 2)", impl));
    // And a declaration with no value says nothing, which is the same rule
    // the cascade reads a block by: no property takes nothing.
    try testing.expect(!try holds("(a:)", impl));
}

test "nesting is bounded, because a prelude is somebody else's text" {
    const gpa = testing.allocator;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendNTimes(gpa, '(', max_depth + 4);
    try deep.appendSlice(gpa, "a: 1");
    try deep.appendNTimes(gpa, ')', max_depth + 4);

    const renderer: Renderer = .{ .known = &.{"a:1"} };
    try testing.expect(!try holds(deep.items, renderer.implementation()));
}

test "`selector()` is the one part this can answer for itself" {
    const gpa = testing.allocator;
    var used: u32 = 0;
    const four: Selectors = .{ .options = .{
        .budget = .{ .used = &used, .limit = 1024 },
        .level = .selectors4,
    } };
    const two: Selectors = .{ .options = .{
        .budget = .{ .used = &used, .limit = 1024 },
        .level = .css2,
    } };

    try testing.expect(try matches(gpa, "selector(a > b)", .{}, four));
    try testing.expect(try matches(gpa, "selector(.warm:hover)", .{}, four));
    try testing.expect(!try matches(gpa, "selector(a >)", .{}, four));
    try testing.expect(try matches(gpa, "selector(a:has(> b))", .{}, four));
    // `:nth-col()` is parsed and refused, which is a truthful no.
    try testing.expect(!try matches(gpa, "selector(a:nth-col(b))", .{}, four));
    // §5 asks about one complex selector, so a list is not one.
    try testing.expect(!try matches(gpa, "selector(a, b)", .{}, four));

    // The answer is the level the sheet is being read at, which is what
    // stops a query saying yes to a selector the same sheet would refuse.
    try testing.expect(try matches(gpa, "selector([a^=b])", .{}, four));
    try testing.expect(!try matches(gpa, "selector([a^=b])", .{}, two));

    // With nothing to ask, it is something nobody understands.
    try testing.expect(!try matches(gpa, "selector(a > b)", .{}, null));
}
