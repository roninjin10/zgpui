// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Custom properties and `var()`: CSS Custom Properties Level 1.
//!
//! `--brand: #06c` is a declaration like any other -- it cascades, it
//! inherits, `!important` works on it -- and `color: var(--brand)` is a
//! declaration whose value is not known until that one has been resolved.
//!
//! ## The first thing here that has to allocate
//!
//! Everything else in this library hands back slices of what it was given.
//! Substitution cannot: `border: var(--w) solid var(--c)` becomes text that
//! exists nowhere in the document, assembled from three places. So this is
//! the one module that builds a string, and it takes the buffer to build it
//! in rather than owning one.
//!
//! ## It is also the first with a shape that can be made to explode
//!
//! ```css
//! --a: var(--b) var(--b);
//! --b: var(--c) var(--c);
//! --c: var(--d) var(--d);
//! ```
//!
//! Each level doubles, so thirty of them is a gigabyte from a stylesheet that
//! fits on a screen. Depth alone does not bound it and neither does the
//! number of declarations, so the *output* is what is bounded -- and a
//! document that reaches the bound is refused rather than served slowly.
//!
//! ## What a failure means
//!
//! CSS calls it invalid at computed-value time, and it is not the same as a
//! syntax error. The declaration parsed; it simply cannot be resolved. The
//! property ends up as though it had been set to `unset` -- inherited if it
//! inherits, initial if it does not -- rather than the declaration being
//! dropped and an earlier one winning. That distinction is the computed
//! layer's to act on, and this reports which happened.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const tokenizer = @import("tokenizer.zig");

pub const Error = error{
    /// A `var()` that refers to itself, directly or through others.
    ///
    /// CSS makes every custom property in the cycle invalid at
    /// computed-value time, not just the one that closed it.
    Cycle,
    /// A `var()` naming a property that is not set, with no fallback.
    Unresolved,
    /// More nesting than `max_depth`.
    TooDeep,
    /// A result longer than `max_length`. See the note above on why length
    /// is the bound that matters.
    TooLong,
    /// A `var()` whose first argument is not a custom property name.
    Malformed,
    /// An `attr()` whose value would reach a url: inside `url()`, `src()` or
    /// an image function, or typed as one. CSS Values 5 §8.7 makes such a
    /// value *attr-tainted*, since a document's attributes are not its
    /// author's to point a fetch at.
    Tainted,
    /// A value holding a token that cannot be concatenated safely: a string
    /// or a url the source ran out inside of.
    ///
    /// Substitution copies token text, and an unbalanced quote changes what
    /// the text *around* it means -- a `var()` that was inside a string
    /// becomes a live one, or the other way about. There is no serialisation
    /// of such a token that avoids it, so it is refused instead.
    Unserialisable,
} || Allocator.Error;

/// How deeply one `var()` may refer through others.
pub const max_depth = 32;

/// How long a substituted value may get.
///
/// The bound that actually holds, because a doubling chain reaches a
/// gigabyte in thirty levels and `max_depth` alone would let it.
pub const max_length = 64 * 1024;

/// Whether a name is a custom property's.
///
/// Two hyphens and then anything, including nothing: `--` is a valid custom
/// property name, which looks like a mistake and is in the specification.
pub fn isCustomName(name: []const u8) bool {
    return name.len >= 2 and name[0] == '-' and name[1] == '-';
}

/// The custom properties in force on one element.
///
/// A slice rather than a map because there are usually a handful and the
/// cascade has already put them in order; the computed layer owns it and
/// this only reads it.
pub const Map = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        /// With the leading `--`, as the document wrote it.
        name: []const u8,
        value: []const u8,
        /// Whether the value was made with an `attr()` -- directly, or by
        /// substituting another value that was. CSS Values 5 §8.7 calls it
        /// *attr-tainted*, and it stays so wherever the value goes: through
        /// `var()`, into another custom property, and down to the children
        /// that inherit it. A tainted value cannot reach a url.
        tainted: bool = false,
    };

    /// Custom property names are **case-sensitive**, unlike every other
    /// property name in CSS -- `--Brand` and `--brand` are two properties.
    /// That is the specification's rule and not an oversight here.
    pub fn get(self: Map, name: []const u8) ?[]const u8 {
        const e = self.find(name) orelse return null;
        return e.value;
    }

    /// The whole entry, taint and all.
    pub fn find(self: Map, name: []const u8) ?Entry {
        // Backwards, so a later declaration of a name wins -- which is what
        // a cascade of one block comes to.
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.entries[i].name, name)) return self.entries[i];
        }
        return null;
    }
};

/// Whether a value holds a substitution function -- `var()`, `env()` or
/// `attr()` -- anywhere in it, including inside another function: CSS
/// Values 5's *arbitrary substitution functions*, which a value cannot be
/// read as anything until they have been replaced.
pub fn holdsVar(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag != .eof) : (tok = t.next()) {
        if (tok.tag != .function) continue;
        if (substitution(tok.value.slice(text)) != null) return true;
    }
    return false;
}

const Function = enum { variable, environment, attribute };

fn substitution(name: []const u8) ?Function {
    if (std.ascii.eqlIgnoreCase(name, "var")) return .variable;
    if (std.ascii.eqlIgnoreCase(name, "env")) return .environment;
    if (std.ascii.eqlIgnoreCase(name, "attr")) return .attribute;
    return null;
}

/// What `env()` and `attr()` substitute from, which a stylesheet does not
/// hold and the one calling does.
pub const Sources = struct {
    /// `env()`'s variables, by name without `--`: `safe-area-inset-top`
    /// and its relatives, which only the thing drawing knows.
    environment: Map = .{},
    /// The element's attributes, for `attr()`. Null answers no attribute
    /// at all, and every `attr()` falls back.
    attributes: ?Attributes = null,
    /// Whether a value fits a syntax string, for `attr(name type(...))`:
    /// the values layer's question, which this layer does not import.
    /// Null answers no, so a typed `attr()` falls back.
    accepts: ?*const fn (syntax: []const u8, value: []const u8) bool = null,
    /// Set to whether what was substituted is attr-tainted: whether an
    /// `attr()` or a tainted custom property went into it. What a caller
    /// keeping a custom property's value needs, to keep its taint with it.
    tainted: ?*bool = null,
};

/// An element's attributes, as `attr()` asks for them.
pub const Attributes = struct {
    ctx: ?*const anyopaque = null,
    get: *const fn (ctx: ?*const anyopaque, name: []const u8) ?[]const u8,
};

/// Write `text` into `out` with every `var()` replaced.
///
/// The buffer is the caller's, and is appended to rather than cleared, so a
/// caller assembling several values into one arena can do so without a
/// copy between them.
pub fn substitute(
    gpa: Allocator,
    text: []const u8,
    map: Map,
    out: *std.ArrayList(u8),
) Error!void {
    return substituteWith(gpa, text, map, .{}, out);
}

/// `substitute`, with what `env()` and `attr()` read from.
pub fn substituteWith(
    gpa: Allocator,
    text: []const u8,
    map: Map,
    sources: Sources,
    out: *std.ArrayList(u8),
) Error!void {
    var seen: [max_depth][]const u8 = undefined;
    var o: Out = .{ .gpa = gpa, .buf = out, .sources = sources };
    try expandWith(&o, text, map, seen[0..0], false);
    if (sources.tainted) |t| t.* = o.tainted;
}

/// Where the substituted text is being built, and what was last put there.
///
/// The last token matters because two tokens written next to each other are
/// not always the two tokens: `-` and `1` are `-1`, `#` and `abc` are a hash,
/// `/` and `*` open a comment. Substitution is exactly the operation that
/// puts tokens next to each other that were never written that way, so it is
/// the operation that has to know.
const Out = struct {
    gpa: Allocator,
    buf: *std.ArrayList(u8),
    prev: ?tokenizer.Token = null,
    prev_src: []const u8 = "",
    sources: Sources = .{},
    /// Whether anything attr-tainted has gone in.
    tainted: bool = false,

    /// Take the token written at `start` as the last one, reading it back
    /// out of the buffer -- for text built here rather than sliced from a
    /// source, which has nowhere else to be read from. The buffer is only
    /// read before anything more is appended to it, so it cannot have moved.
    fn rememberFrom(o: *Out, start: usize) void {
        var t: tokenizer.Tokenizer = .init(o.buf.items);
        t.pos = start;
        o.prev = t.next();
        o.prev_src = o.buf.items;
    }

    /// Every token of `text`, as it stands.
    fn pushAll(o: *Out, text: []const u8) Error!void {
        var t: tokenizer.Tokenizer = .init(text);
        var tok = t.next();
        while (tok.tag != .eof) : (tok = t.next()) try o.push(text, tok);
    }

    fn push(o: *Out, src: []const u8, tok: tokenizer.Token) Error!void {
        // A bad string or url is a span of whatever went wrong, and one the
        // source ran out inside of has an opening quote or paren and no
        // closing one. Either way the text cannot be put beside other text
        // without the quote pairing with something it was never meant to.
        switch (tok.tag) {
            .bad_string, .bad_url => return error.Unserialisable,
            else => if (tok.unterminated) return error.Unserialisable,
        }
        if (o.prev) |p| {
            // CSS Syntax §9 says to insert a comment between two tokens that
            // would otherwise be read as one. A comment is the right filler
            // because whatever reads this next consumes it where it stands,
            // so the value means what it was assembled to mean.
            if (tokenizer.wouldMerge(o.prev_src, p, src, tok)) try o.raw("/**/");
        }
        try o.raw(src[tok.loc.start..tok.loc.end]);
        o.prev = tok;
        o.prev_src = src;
    }

    fn raw(o: *Out, text: []const u8) Error!void {
        if (o.buf.items.len + text.len > max_length) return error.TooLong;
        try o.buf.appendSlice(o.gpa, text);
    }
};

/// The functions a url or an image is made by, inside which an `attr()` is
/// tainted.
fn fetches(name: []const u8) bool {
    for ([_][]const u8{ "url", "src", "image", "image-set", "-webkit-image-set", "cross-fade" }) |f| {
        if (std.ascii.eqlIgnoreCase(name, f)) return true;
    }
    return false;
}

/// The arguments of the function `t` is just past: its first argument's
/// tokens up to a top-level comma or the close, and the fallback after the
/// comma, if there is one. Leaves `t` past the `)`.
fn arguments(text: []const u8, t: *tokenizer.Tokenizer) Error!struct { head: []const u8, fallback: ?[]const u8 } {
    const from = t.pos;
    var depth: usize = 0;
    var head_end: ?usize = null;
    var comma_end: usize = 0;
    var end = from;
    while (true) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return error.Malformed,
            .comma => if (depth == 0 and head_end == null) {
                head_end = tok.loc.start;
                comma_end = tok.loc.end;
                continue;
            },
            .close_paren => if (depth == 0) {
                end = tok.loc.start;
                break;
            },
            else => {},
        }
        switch (tok.tag) {
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            else => {},
        }
    }
    const trim = " \t\r\n\x0c";
    if (head_end) |h| return .{
        .head = std.mem.trim(u8, text[from..h], trim),
        .fallback = std.mem.trim(u8, text[comma_end..end], trim),
    };
    return .{ .head = std.mem.trim(u8, text[from..end], trim), .fallback = null };
}

/// `in_url` is whether this text is being put inside a url or an image
/// function, where an `attr()` is tainted.
fn expandWith(
    out: *Out,
    text: []const u8,
    map: Map,
    seen: [][]const u8,
    in_url: bool,
) Error!void {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    // Which open brackets and functions are a url's, so that an `attr()`
    // knows whether it is inside one.
    var open: [max_depth * 2]bool = undefined;
    var depth: usize = 0;
    var urls: usize = 0;

    while (tok.tag != .eof) {
        const kind: ?Function = if (tok.tag == .function) substitution(tok.value.slice(text)) else null;
        const inside = in_url or urls > 0;
        if (kind == null) {
            // Everything that is not a substitution goes through, which is
            // what keeps `calc(1px + 2px)` the same string it was.
            switch (tok.tag) {
                .function, .open_paren, .open_square, .open_curly => {
                    if (depth == open.len) return error.TooDeep;
                    const is_url = tok.tag == .function and fetches(tok.value.slice(text));
                    open[depth] = is_url;
                    depth += 1;
                    if (is_url) urls += 1;
                },
                .close_paren, .close_square, .close_curly => if (depth > 0) {
                    depth -= 1;
                    if (open[depth]) urls -= 1;
                },
                else => {},
            }
            try out.push(text, tok);
            tok = t.next();
            continue;
        }

        switch (kind.?) {
            .variable => try variable(out, text, &t, map, seen, inside),
            .environment => try environment(out, text, &t, map, seen, inside),
            .attribute => {
                if (inside) return error.Tainted;
                try attribute(out, text, &t, map, seen);
            },
        }
        tok = t.next();
    }
}

/// `var(--name, fallback)`, with `t` just past the function token.
fn variable(out: *Out, text: []const u8, t: *tokenizer.Tokenizer, map: Map, seen: [][]const u8, inside: bool) Error!void {
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .ident) return error.Malformed;
    const name = tok.value.slice(text);
    if (!isCustomName(name)) return error.Malformed;
    if (tok.needs_decode) return error.Malformed;

    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();

    var fallback: ?[]const u8 = null;
    if (tok.tag == .comma) {
        // Everything to the matching `)` is the fallback, commas and
        // all: `var(--f, Arial, serif)` falls back to two families.
        const from = t.pos;
        var depth: usize = 0;
        var end = from;
        tok = t.next();
        while (true) : (tok = t.next()) {
            if (tok.tag == .eof) return error.Malformed;
            if (tok.tag == .close_paren and depth == 0) break;
            switch (tok.tag) {
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -|= 1,
                else => {},
            }
            end = tok.loc.end;
        }
        fallback = std.mem.trim(u8, text[from..end], " \t\r\n\x0c");
    } else if (tok.tag != .close_paren) return error.Malformed;

    const found = map.find(name);
    const replacement = if (found) |e| e.value else fallback orelse return error.Unresolved;
    if (found) |e| if (e.tainted) {
        // A value an attribute made cannot be put where a url is made,
        // however many custom properties it came through on the way.
        if (inside) return error.Tainted;
        out.tainted = true;
    };

    // A custom property is expanded with its own name on the stack, so
    // a reference back to it -- however far around -- is a cycle rather
    // than a recursion that stops when it runs out of depth.
    if (map.get(name) != null) {
        for (seen) |had| {
            if (std.mem.eql(u8, had, name)) return error.Cycle;
        }
        if (seen.len == max_depth) return error.TooDeep;
        const stack = seen.ptr[0 .. seen.len + 1];
        stack[seen.len] = name;
        try expandWith(out, replacement, map, stack, inside);
    } else {
        // A fallback is expanded without the name on the stack, because
        // it was not this property's value -- but it may hold a `var()`
        // of its own, so it still goes through.
        if (seen.len == max_depth) return error.TooDeep;
        try expandWith(out, replacement, map, seen, inside);
    }
}

/// `env(name, fallback)`, CSS Environment Variables 1 §3, with `t` just
/// past the function token. The integers a multi-dimensional variable is
/// indexed with name one that is not here, and fall back.
fn environment(out: *Out, text: []const u8, t: *tokenizer.Tokenizer, map: Map, seen: [][]const u8, inside: bool) Error!void {
    const args = try arguments(text, t);
    var nt: tokenizer.Tokenizer = .init(args.head);
    const name_tok = nt.next();
    if (name_tok.tag != .ident or name_tok.needs_decode) return error.Malformed;
    var indexed = false;
    while (true) {
        const rest = nt.next();
        switch (rest.tag) {
            .eof => break,
            .whitespace => {},
            .number => indexed = true,
            else => return error.Malformed,
        }
    }
    const found = if (indexed) null else out.sources.environment.get(name_tok.value.slice(args.head));
    if (found) |v| return out.pushAll(v);
    const fallback = args.fallback orelse return error.Unresolved;
    if (seen.len == max_depth) return error.TooDeep;
    try expandWith(out, fallback, map, seen, inside);
}

/// `attr(name <attr-type>?, fallback)`, CSS Values 5 §8.7, with `t` just
/// past the function token.
///
/// With no type, or `raw-string`, the attribute's value is a CSS string.
/// `number` reads it as a number, and a unit -- `px`, `%` -- as a number
/// of that unit. `type(<syntax>)` reads it as tokens that have to fit the
/// syntax, `type(*)` any tokens at all. What does not fit, or an attribute
/// that is not there, is the fallback. The value is never substituted in
/// its turn: an attribute is the document's text, not a stylesheet's.
fn attribute(out: *Out, text: []const u8, t: *tokenizer.Tokenizer, map: Map, seen: [][]const u8) Error!void {
    const args = try arguments(text, t);
    var at: tokenizer.Tokenizer = .init(args.head);
    const name_tok = at.next();
    if (name_tok.tag != .ident or name_tok.needs_decode) return error.Malformed;
    const name = name_tok.value.slice(args.head);

    // The type, if there is one.
    const Kind = union(enum) { string, number, unit: []const u8, syntax: []const u8 };
    var kind: Kind = .string;
    var tok = at.next();
    while (tok.tag == .whitespace) tok = at.next();
    switch (tok.tag) {
        .eof => {},
        .ident => {
            const word = tok.value.slice(args.head);
            kind = if (std.ascii.eqlIgnoreCase(word, "raw-string"))
                .string
            else if (std.ascii.eqlIgnoreCase(word, "number"))
                .number
            else
                .{ .unit = word };
            tok = at.next();
        },
        .delim => {
            if (args.head[tok.loc.start] != '%') return error.Malformed;
            kind = .{ .unit = "%" };
            tok = at.next();
        },
        .function => {
            if (!std.ascii.eqlIgnoreCase(tok.value.slice(args.head), "type")) return error.Malformed;
            const inner = try arguments(args.head, &at);
            if (inner.fallback != null or inner.head.len == 0) return error.Malformed;
            kind = .{ .syntax = inner.head };
            tok = at.next();
        },
        else => return error.Malformed,
    }
    while (tok.tag == .whitespace) tok = at.next();
    if (tok.tag != .eof) return error.Malformed;

    const got: ?[]const u8 = if (out.sources.attributes) |a| a.get(a.ctx, name) else null;
    if (got) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n\x0c");
        switch (kind) {
            .string => {
                out.tainted = true;
                return pushString(out, value);
            },
            .number => if (onlyNumber(trimmed)) {
                out.tainted = true;
                return out.pushAll(trimmed);
            },
            .unit => |u| if (onlyNumber(trimmed)) {
                // `<number><unit>`, as one dimension, built where the rest
                // of the value is being built.
                var buf: [64]u8 = undefined;
                if (trimmed.len + u.len <= buf.len) {
                    @memcpy(buf[0..trimmed.len], trimmed);
                    @memcpy(buf[trimmed.len..][0..u.len], u);
                    const made = buf[0 .. trimmed.len + u.len];
                    var mt: tokenizer.Tokenizer = .init(made);
                    const one = mt.next();
                    if ((one.tag == .dimension or one.tag == .percentage) and mt.next().tag == .eof) {
                        if (out.prev) |p| {
                            if (tokenizer.wouldMerge(out.prev_src, p, made, one)) try out.raw("/**/");
                        }
                        const start = out.buf.items.len;
                        try out.raw(made);
                        out.rememberFrom(start);
                        out.tainted = true;
                        return;
                    }
                }
            },
            .syntax => |syn| blk: {
                if (trimmed.len == 0) break :blk;
                const universal = std.mem.eql(u8, std.mem.trim(u8, syn, " "), "*");
                const fits = universal or if (out.sources.accepts) |f| f(syn, trimmed) else false;
                if (!fits) break :blk;
                // A url reached through an attribute is tainted however it
                // was typed.
                if (holdsUrl(trimmed)) return error.Tainted;
                out.tainted = true;
                return out.pushAll(trimmed);
            },
        }
    }
    const fallback = args.fallback orelse return error.Unresolved;
    if (seen.len == max_depth) return error.TooDeep;
    try expandWith(out, fallback, map, seen, false);
}

fn onlyNumber(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    const tok = t.next();
    return tok.tag == .number and t.next().tag == .eof;
}

fn holdsUrl(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    while (true) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return false,
            .url, .bad_url => return true,
            .function => if (fetches(tok.value.slice(text))) return true,
            else => {},
        }
    }
}

/// `value` as a CSS string: in double quotes, with the quote, the
/// backslash and the line breaks escaped, CSSOM §2.1's serialization.
fn pushString(out: *Out, value: []const u8) Error!void {
    const start = out.buf.items.len;
    try out.raw("\"");
    for (value) |c| switch (c) {
        '"' => try out.raw("\\\""),
        '\\' => try out.raw("\\\\"),
        '\n' => try out.raw("\\a "),
        '\r' => try out.raw("\\d "),
        0 => try out.raw("\u{FFFD}"),
        else => try out.raw(&.{c}),
    };
    try out.raw("\"");
    out.rememberFrom(start);
}

// -- tests -------------------------------------------------------------------

fn expectSubstituted(entries: []const Map.Entry, text: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    substitute(gpa, text, .{ .entries = entries }, &out) catch |err| {
        std.debug.print("\n  {s}: {t}\n", .{ text, err });
        return err;
    };
    testing.expectEqualStrings(want, out.items) catch |err| {
        std.debug.print("\n  {s}\n", .{text});
        return err;
    };
}

test "a `var()` is replaced and everything else goes through untouched" {
    const brand = [_]Map.Entry{.{ .name = "--brand", .value = "#06c" }};
    try expectSubstituted(&brand, "var(--brand)", "#06c");
    try expectSubstituted(&brand, "1px solid var(--brand)", "1px solid #06c");
    try expectSubstituted(&brand, "var(--brand) var(--brand)", "#06c #06c");
    // Whitespace inside the `var()` is not part of the name.
    try expectSubstituted(&brand, "var( --brand )", "#06c");
    // Anything that is not a `var()` is the same string it was.
    try expectSubstituted(&brand, "calc(1px + 2px)", "calc(1px + 2px)");
    try expectSubstituted(&brand, "", "");
    try expectSubstituted(&brand, "red", "red");
}

test "a custom property may hold a `var()` of its own" {
    const chain = [_]Map.Entry{
        .{ .name = "--a", .value = "var(--b)" },
        .{ .name = "--b", .value = "var(--c)" },
        .{ .name = "--c", .value = "blue" },
    };
    try expectSubstituted(&chain, "var(--a)", "blue");
    try expectSubstituted(&chain, "1px var(--a) 2px", "1px blue 2px");

    // And one may be built from several.
    const parts = [_]Map.Entry{
        .{ .name = "--w", .value = "2px" },
        .{ .name = "--s", .value = "dashed" },
        .{ .name = "--c", .value = "red" },
        .{ .name = "--all", .value = "var(--w) var(--s) var(--c)" },
    };
    try expectSubstituted(&parts, "var(--all)", "2px dashed red");
}

test "a fallback is what a name that is not set falls back to" {
    const empty = [_]Map.Entry{};
    try expectSubstituted(&empty, "var(--missing, red)", "red");
    // Commas and all: `var(--f, Arial, serif)` falls back to two families.
    try expectSubstituted(&empty, "var(--f, Arial, serif)", "Arial, serif");
    // An empty fallback is valid and substitutes nothing, which is how a
    // document says "this, or nothing".
    try expectSubstituted(&empty, "var(--x,)", "");
    try expectSubstituted(&empty, "a var(--x,) b", "a  b");
    // A fallback may hold a `var()` of its own.
    const one = [_]Map.Entry{.{ .name = "--set", .value = "green" }};
    try expectSubstituted(&one, "var(--missing, var(--set))", "green");
    try expectSubstituted(&one, "var(--missing, var(--also-missing, blue))", "blue");
    // A name that *is* set ignores its fallback.
    try expectSubstituted(&one, "var(--set, red)", "green");

    // Without a fallback there is nothing to fall back to.
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expectError(
        error.Unresolved,
        substitute(gpa, "var(--missing)", .{ .entries = &empty }, &out),
    );
}

test "a cycle is refused rather than recursed to the bound" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    // Direct, and around three.
    const direct = [_]Map.Entry{.{ .name = "--a", .value = "var(--a)" }};
    try testing.expectError(error.Cycle, substitute(gpa, "var(--a)", .{ .entries = &direct }, &out));

    const round = [_]Map.Entry{
        .{ .name = "--a", .value = "var(--b)" },
        .{ .name = "--b", .value = "var(--c)" },
        .{ .name = "--c", .value = "var(--a)" },
    };
    out.clearRetainingCapacity();
    try testing.expectError(error.Cycle, substitute(gpa, "var(--a)", .{ .entries = &round }, &out));

    // A name used twice in sequence is not a cycle: `--a` refers to `--b`
    // twice and neither refers back.
    const twice = [_]Map.Entry{
        .{ .name = "--a", .value = "var(--b) var(--b)" },
        .{ .name = "--b", .value = "x" },
    };
    try expectSubstituted(&twice, "var(--a)", "x x");
}

test "the bound that holds is the length, not the depth" {
    // Each level doubles, so a handful of declarations that fit on a screen
    // would otherwise come to a gigabyte. Depth alone does not bound that
    // and neither does the number of declarations.
    const gpa = testing.allocator;
    var entries: std.ArrayList(Map.Entry) = .empty;
    defer entries.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var vals: std.ArrayList([]u8) = .empty;
    defer {
        for (vals.items) |v| gpa.free(v);
        vals.deinit(gpa);
    }

    const levels = 24;
    for (0..levels) |i| {
        const name = try std.fmt.allocPrint(gpa, "--v{d}", .{i});
        try names.append(gpa, name);
        const value = if (i + 1 == levels)
            try gpa.dupe(u8, "x")
        else
            try std.fmt.allocPrint(gpa, "var(--v{d}) var(--v{d})", .{ i + 1, i + 1 });
        try vals.append(gpa, value);
        try entries.append(gpa, .{ .name = name, .value = value });
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expectError(
        error.TooLong,
        substitute(gpa, "var(--v0)", .{ .entries = entries.items }, &out),
    );
    // And it stopped at the bound rather than after it.
    try testing.expect(out.items.len <= max_length);
}

test "a `var()` that is not one is malformed" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for ([_][]const u8{
        "var()",
        "var(x)", // not a custom property name
        "var(-x)", // one hyphen is not two
        "var(--a", // never closed
        "var(--a, ", // nor with a fallback
        "var(1px)",
        "var(--a b)", // something other than a comma after the name
    }) |text| {
        out.clearRetainingCapacity();
        const result = substitute(gpa, text, .{ .entries = &.{} }, &out);
        testing.expect(std.meta.isError(result)) catch |err| {
            std.debug.print("\n  {s} should not have substituted\n", .{text});
            return err;
        };
    }
}

test "a custom property name is case-sensitive, unlike every other one" {
    // The specification's rule, and the opposite of how `COLOR` and `color`
    // are treated -- so `--Brand` and `--brand` are two properties.
    const both = [_]Map.Entry{
        .{ .name = "--brand", .value = "blue" },
        .{ .name = "--Brand", .value = "red" },
    };
    try expectSubstituted(&both, "var(--brand)", "blue");
    try expectSubstituted(&both, "var(--Brand)", "red");

    try testing.expect(isCustomName("--x"));
    // `--` on its own is a valid name, which looks like a mistake and is in
    // the specification.
    try testing.expect(isCustomName("--"));
    try testing.expect(!isCustomName("-x"));
    try testing.expect(!isCustomName("x"));
    try testing.expect(!isCustomName(""));

    // The last declaration of a name wins, which is what a cascade of one
    // block comes to.
    const twice = [_]Map.Entry{
        .{ .name = "--a", .value = "first" },
        .{ .name = "--a", .value = "second" },
    };
    try expectSubstituted(&twice, "var(--a)", "second");
}

test "two tokens written next to each other are not always the two tokens" {
    // Substitution is exactly the operation that puts tokens beside each
    // other that were never written that way, so it is the operation that
    // has to know they can merge. A comment is the separator CSS Syntax §9
    // names, and whatever reads the value next consumes it where it stands.
    const merging = [_]Map.Entry{
        .{ .name = "--minus", .value = "-" },
        .{ .name = "--one", .value = "1" },
        .{ .name = "--hash", .value = "#" },
        .{ .name = "--word", .value = "abc" },
        .{ .name = "--slash", .value = "/" },
        .{ .name = "--star", .value = "*" },
        .{ .name = "--num", .value = "12" },
        .{ .name = "--px", .value = "px" },
    };
    // `-` then `1` would be the number -1.
    try expectSubstituted(&merging, "var(--minus)var(--one)", "-/**/1");
    // `#` then `abc` would be a hash.
    try expectSubstituted(&merging, "var(--hash)var(--word)", "#/**/abc");
    // `/` then `*` would open a comment and swallow the rest.
    try expectSubstituted(&merging, "var(--slash)var(--star)", "//**/*");
    // `12` then `px` would be one dimension rather than a number and a name.
    try expectSubstituted(&merging, "var(--num)var(--px)", "12/**/px");
    try expectSubstituted(&merging, "var(--word)var(--num)", "abc/**/12");

    // The pair this function exists for, and the one the fuzzer found: an
    // identifier welded to a paren is a *function*. A `var()` whose
    // fallback is the bare word `var`, substituted in front of a `(`,
    // builds a live `var(` out of two things that were never one -- and the
    // result would hold an unresolved `var()` that nothing had looked at.
    const word = [_]Map.Entry{.{ .name = "--v", .value = "var" }};
    try expectSubstituted(&word, "var(--v)(--x)", "var/**/(--x)");
    try expectSubstituted(&word, "var(--missing, var)(--x)", "var/**/(--x)");
    // An at-keyword is not one of those: `@` needs a *name* after it, so
    // `@` and a number stay two tokens and nothing is inserted.
    const at = [_]Map.Entry{
        .{ .name = "--at", .value = "@" },
        .{ .name = "--five", .value = "5" },
        .{ .name = "--name", .value = "media" },
    };
    try expectSubstituted(&at, "var(--at)var(--five)", "@5");
    try expectSubstituted(&at, "var(--at)var(--name)", "@/**/media");

    // Where they cannot merge, nothing is inserted -- a separator that is
    // not needed is still a change to the value.
    try expectSubstituted(&merging, "var(--word) var(--num)", "abc 12");
    try expectSubstituted(&merging, "var(--num),var(--num)", "12,12");
    try expectSubstituted(&merging, "var(--word);var(--word)", "abc;abc");
}

test "a token that cannot be concatenated safely is refused" {
    // An unbalanced quote changes what the text *around* it means. In the
    // input below the `var(--x)` sits inside an unterminated string and is
    // not a `var()` at all; substituting a value that carries another quote
    // flips the parity and turns it into one. There is no serialisation of
    // such a token that avoids that, so it is refused.
    //
    // The fuzzer found this, in exactly that shape.
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const bad = [_]Map.Entry{.{ .name = "--q", .value = "a\"b" }};
    try testing.expectError(
        error.Unserialisable,
        substitute(gpa, "var(--q)", .{ .entries = &bad }, &out),
    );
    out.clearRetainingCapacity();
    // And in the text being substituted into, not only in a value.
    try testing.expectError(
        error.Unserialisable,
        substitute(gpa, "\"unterminated", .{ .entries = &.{} }, &out),
    );
    out.clearRetainingCapacity();
    try testing.expectError(
        error.Unserialisable,
        substitute(gpa, "url(a\"b)", .{ .entries = &.{} }, &out),
    );

    // A *terminated* string is fine, because its quotes balance.
    const good = [_]Map.Entry{.{ .name = "--s", .value = "\"a b\"" }};
    try expectSubstituted(&good, "var(--s)", "\"a b\"");
}

fn expectWith(sources: Sources, text: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    substituteWith(gpa, text, .{}, sources, &out) catch |err| {
        std.debug.print("\n  {s}: {t}\n", .{ text, err });
        return err;
    };
    testing.expectEqualStrings(want, out.items) catch |err| {
        std.debug.print("\n  {s}\n", .{text});
        return err;
    };
}

fn expectFails(sources: Sources, text: []const u8, want: Error) !void {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    testing.expectError(want, substituteWith(gpa, text, .{}, sources, &out)) catch |err| {
        std.debug.print("\n  {s}\n", .{text});
        return err;
    };
}

test "`env()` substitutes what the caller says the environment is" {
    const vars = [_]Map.Entry{.{ .name = "safe-area-inset-top", .value = "20px" }};
    const sources: Sources = .{ .environment = .{ .entries = &vars } };
    try expectWith(sources, "env(safe-area-inset-top)", "20px");
    try expectWith(sources, "calc(env(safe-area-inset-top) + 1px)", "calc(20px + 1px)");
    try expectWith(sources, "env(safe-area-inset-left, 0px)", "0px");
    // Indexed variables are not here, and fall back.
    try expectWith(sources, "env(viewport-segment-width 0 0, 5px)", "5px");
    try expectFails(sources, "env(nothing)", error.Unresolved);
    try expectFails(sources, "env(--x)", error.Unresolved);
    try expectFails(sources, "env(1px)", error.Malformed);
    try testing.expect(holdsVar("1px env(x)"));
    try testing.expect(holdsVar("attr(x)"));
}

test "`attr()` substitutes the element's attribute, as the type it asks for" {
    const Attrs = struct {
        fn get(_: ?*const anyopaque, name: []const u8) ?[]const u8 {
            const table = [_][2][]const u8{
                .{ "title", "Say \"hi\"\\" },
                .{ "size", " 12 " },
                .{ "color", "red" },
                .{ "link", "url(evil.png)" },
                .{ "empty", "" },
            };
            for (table) |t| if (std.mem.eql(u8, t[0], name)) return t[1];
            return null;
        }
        fn accepts(syn: []const u8, value: []const u8) bool {
            if (std.mem.eql(u8, syn, "<color>")) return std.mem.eql(u8, value, "red");
            return std.mem.eql(u8, syn, "<url>");
        }
    };
    const sources: Sources = .{ .attributes = .{ .get = Attrs.get }, .accepts = Attrs.accepts };

    // A string by default, quoted and escaped.
    try expectWith(sources, "attr(title)", "\"Say \\\"hi\\\"\\\\\"");
    try expectWith(sources, "attr(color raw-string)", "\"red\"");
    try expectWith(sources, "attr(empty)", "\"\"");
    // A number, or one of a unit.
    try expectWith(sources, "attr(size number)", "12");
    try expectWith(sources, "attr(size px)", "12px");
    try expectWith(sources, "calc(attr(size %) * 2)", "calc(12% * 2)");
    try expectWith(sources, "attr(color px, 3px)", "3px");
    // A syntax the value has to fit.
    try expectWith(sources, "attr(color type(<color>))", "red");
    try expectWith(sources, "attr(title type(<color>), blue)", "blue");
    try expectWith(sources, "attr(color type(*))", "red");
    // Missing, and falling back.
    try expectWith(sources, "attr(nope, fallback)", "fallback");
    try expectFails(sources, "attr(nope)", error.Unresolved);
    try expectFails(sources, "attr(nope number)", error.Unresolved);
    try expectFails(.{}, "attr(title)", error.Unresolved);

    // What reaches a url through an attribute is tainted.
    try expectFails(sources, "image-set(attr(title))", error.Tainted);
    try expectFails(sources, "src(attr(title))", error.Tainted);
    // Unquoted, `url(` is one token, and a `(` inside it makes a bad one:
    // there is no `attr()` there to taint, and nothing to substitute.
    try expectFails(sources, "url(attr(title))", error.Unserialisable);
    try expectFails(sources, "attr(link type(<url>))", error.Tainted);
    try expectFails(sources, "cross-fade(attr(color type(*)), red)", error.Tainted);
    // And outside one it is not.
    try expectWith(sources, "linear-gradient(attr(color type(<color>)), blue)", "linear-gradient(red, blue)");

    try expectFails(sources, "attr()", error.Malformed);
    try expectFails(sources, "attr(title nonsense(1))", error.Malformed);
}

test "a value an attribute made stays tainted through a custom property" {
    const gpa = testing.allocator;
    const map: Map = .{ .entries = &.{
        .{ .name = "--label", .value = "\"hi\"", .tainted = true },
        .{ .name = "--relay", .value = "var(--label)" },
        .{ .name = "--clean", .value = "\"a.png\"" },
    } };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    // Where it cannot go.
    try testing.expectError(error.Tainted, substituteWith(gpa, "image-set(var(--label))", map, .{}, &out));
    out.clearRetainingCapacity();
    try testing.expectError(error.Tainted, substituteWith(gpa, "image-set(var(--relay))", map, .{}, &out));
    out.clearRetainingCapacity();
    // And where it can, saying that it is.
    var tainted = false;
    try substituteWith(gpa, "var(--relay) x", map, .{ .tainted = &tainted }, &out);
    try testing.expectEqualStrings("\"hi\" x", out.items);
    try testing.expect(tainted);
    // What no attribute made is clean, in or out of a url.
    out.clearRetainingCapacity();
    try substituteWith(gpa, "image-set(var(--clean))", map, .{ .tainted = &tainted }, &out);
    try testing.expect(!tainted);
    // An `attr()` itself taints what it goes into.
    const Attrs = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return "7";
        }
    };
    out.clearRetainingCapacity();
    try substituteWith(gpa, "calc(attr(n number) * 2)", map, .{ .attributes = .{ .get = Attrs.get }, .tainted = &tainted }, &out);
    try testing.expect(tainted);
    // But its fallback, taken, is not an attribute's.
    out.clearRetainingCapacity();
    try substituteWith(gpa, "attr(n px, 1px)", map, .{ .tainted = &tainted }, &out);
    try testing.expectEqualStrings("1px", out.items);
    try testing.expect(!tainted);
}
