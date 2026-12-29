// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Media queries: whether `@media (min-width: 600px)` holds.
//!
//! Media Queries Level 4, read over the tokenizer and evaluated against an
//! `Environment` the consumer supplies. Nothing here allocates and nothing
//! here reads a document -- a media query is a question about the *device*,
//! which is precisely the thing a library performing no I/O cannot find out
//! for itself. So it is asked of the caller, once, and the answer is a
//! parameter rather than a guess.
//!
//! ## Unknown is a third value, and it is not `false`
//!
//! §3 gives a query three outcomes rather than two: true, false, and unknown
//! -- the last for a feature this implementation has never heard of, which is
//! every feature CSS adds after today. `not (mumble: 3)` must not be *true*,
//! which is what it would be if unknown were simply false and `not` flipped
//! it; a query written for a feature we do not have must not start applying
//! its rules by accident. So unknown propagates through `not`, `and` and
//! `or`, and only the whole query being unknown is finally read as false.
//! That is three lines of truth table and the reason this returns `?bool`
//! internally.
//!
//! ## What it understands
//!
//! The media types `all`, `screen` and `print`; `not`, `only`, `and`, `or`
//! and the comma; and these features, in the `min-`/`max-` form, the plain
//! form, the boolean form and Level 4's range form alike:
//!
//! - `width`, `height`, `device-width`, `device-height`
//! - `aspect-ratio`, `orientation`
//! - `resolution`
//! - `color`, `monochrome`
//! - `prefers-color-scheme`, `prefers-reduced-motion`
//!
//! Anything else is *unknown*, which is the honest answer and the one that
//! keeps its rules out rather than letting them in.
//!
//! ## Container queries
//!
//! `@container (inline-size > 30em)` is the same grammar asked of a
//! different thing: an ancestor's box rather than the device, CSS
//! Conditional 5 §5. So the one parser reads both, and `containerMatches`
//! is it with a `Container` in place of the `Environment` -- the size
//! features (`width`, `height`, `inline-size`, `block-size`,
//! `aspect-ratio`, `orientation`) read off the container, an axis the
//! container does not make queryable is unknown rather than zero, and
//! `style(--name: value)` asks about its custom properties. There are no
//! media types in one.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("tokenizer.zig");
const values = @import("values.zig");
const custom = @import("custom.zig");

/// How deep a query's parentheses may nest before it is called unknown.
///
/// A bound rather than a stack, because a media query is a prelude in a
/// document somebody else wrote and `((((((...))))))` is free to write.
pub const max_depth = 16;

/// The media type, §2.1. `all` matches everything and is the default.
pub const Type = enum { all, screen, print };

pub const ColorScheme = enum { light, dark };

pub const ReducedMotion = enum { no_preference, reduce };

/// What the device is, as far as a stylesheet is concerned.
///
/// The defaults describe an ordinary 800x600 screen rather than nothing,
/// because a zeroed viewport makes every `min-width` query false and a
/// consumer that forgot to fill this in would see a page with no styles and
/// no error. A wrong answer that looks like a page is easier to notice than
/// a blank one.
pub const Environment = struct {
    type: Type = .screen,
    /// The viewport, in CSS pixels. Should be the same numbers the
    /// `computed.Environment` is given, since they are the same viewport --
    /// they are separate fields because they are wanted at different times,
    /// one while parsing and one while resolving lengths.
    width: f64 = 800,
    height: f64 = 600,
    /// The device's own screen, which is not the viewport: a maximised
    /// window differs from the screen by whatever the browser's own
    /// furniture takes.
    device_width: f64 = 800,
    device_height: f64 = 600,
    /// Device pixels per CSS pixel. 2 on the screens everything has now.
    resolution: f64 = 1,
    /// Bits per colour component; 0 means it cannot show colour.
    color_bits: u8 = 8,
    /// Bits per pixel on a greyscale device, and 0 on a colour one.
    monochrome_bits: u8 = 0,
    color_scheme: ColorScheme = .light,
    reduced_motion: ReducedMotion = .no_preference,
};

/// A query container, as the consumer found it: what a container query
/// is asked of.
///
/// Finding it is layout's business -- the nearest ancestor whose
/// `container-type` makes it one, with the name asked for if one was --
/// and so is measuring it. This is only what the answer is.
pub const Container = struct {
    /// Its content box in CSS pixels, along the physical axes. Null for an
    /// axis its `container-type` does not make queryable: `inline-size`
    /// gives the inline axis alone, and a size feature on the other is
    /// then unknown.
    width: ?f64 = null,
    height: ?f64 = null,
    /// Whether its writing mode is vertical, which is what makes its
    /// `inline-size` its height.
    vertical: bool = false,
    /// Its custom properties, which `style()` asks about.
    custom: custom.Map = .{},
};

/// Whether a `<container-query>` holds of `c`. An empty one -- a container
/// named with nothing asked of it -- holds.
pub fn containerMatches(condition: []const u8, c: Container) bool {
    var p: Parser = .{ .src = condition, .t = .init(condition), .env = .{}, .container = c };
    p.bump();
    p.skipSpace();
    if (p.tok.tag == .eof) return true;
    const result = p.condition();
    p.skipSpace();
    if (p.tok.tag != .eof) return false;
    return result orelse false;
}

/// Whether a media query list holds. An empty list is `all`, and holds.
///
/// Unknown is resolved to false here and nowhere earlier: inside the query
/// it has to stay a third value, and at the edge it has to become an answer.
pub fn matches(query_list: []const u8, env: Environment) bool {
    return queryList(query_list, env) orelse false;
}

/// §3.1: a comma-separated list is a disjunction, and one that is unknown
/// does not spoil one that is true -- `screen, (mumble)` still holds on a
/// screen.
fn queryList(text: []const u8, env: Environment) ?bool {
    var p: Parser = .{ .src = text, .t = .init(text), .env = env };
    p.bump();
    if (p.tok.tag == .eof) return true;

    var result: ?bool = false;
    while (true) {
        const one = p.query();
        result = or3(result, one);
        p.skipSpace();
        if (p.tok.tag != .comma) break;
        p.bump();
    }
    // Anything left over is a query nobody could read, which §3.1 says to
    // treat as `not all` -- false, rather than letting the part that did
    // parse decide.
    p.skipSpace();
    if (p.tok.tag != .eof) return false;
    return result;
}

/// Kleene's three-valued logic, which is what §3 describes in prose.
fn and3(a: ?bool, b: ?bool) ?bool {
    if (a == false or b == false) return false;
    if (a == null or b == null) return null;
    return true;
}

fn or3(a: ?bool, b: ?bool) ?bool {
    if (a == true or b == true) return true;
    if (a == null or b == null) return null;
    return false;
}

fn not3(a: ?bool) ?bool {
    return if (a) |v| !v else null;
}

const Parser = struct {
    src: []const u8,
    t: tokenizer.Tokenizer,
    tok: tokenizer.Token = undefined,
    env: Environment,
    /// Set when this is a container query rather than a media query.
    container: ?Container = null,
    depth: u8 = 0,

    fn bump(p: *Parser) void {
        p.tok = p.t.next();
    }

    fn skipSpace(p: *Parser) void {
        while (p.tok.tag == .whitespace) p.bump();
    }

    /// Whether the current token is the identifier `word`.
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

    /// One media query: either a bare condition, or a type with an optional
    /// `not`/`only` in front and an optional `and` chain after.
    fn query(p: *Parser) ?bool {
        p.skipSpace();

        // `only` exists to hide a query from a parser too old to know what
        // `only` is, which then read the whole thing as an unknown media
        // type. Nothing to do here but step over it.
        const negated = if (p.word("not")) blk: {
            // `not (...)` is a condition, not a type -- the difference is
            // what comes after, so look before committing.
            const save = p.*;
            p.bump();
            p.skipSpace();
            if (p.tok.tag == .open_paren) {
                p.* = save;
                break :blk false;
            }
            break :blk true;
        } else if (p.eat("only")) false else false;

        if (p.tok.tag == .ident) {
            const t = p.mediaType();
            p.skipSpace();
            var result = t;
            while (p.eat("and")) {
                result = and3(result, p.inParens());
                p.skipSpace();
            }
            return if (negated) not3(result) else result;
        }

        return p.condition();
    }

    /// §2.1. A type this does not know is *false* rather than unknown: the
    /// list of media types is closed and has been deprecated down to three,
    /// so `tv` is a type that will never match rather than one we might not
    /// have heard of.
    fn mediaType(p: *Parser) ?bool {
        const matched: bool = if (p.word("all"))
            true
        else if (p.word("screen"))
            p.env.type == .screen
        else if (p.word("print"))
            p.env.type == .print
        else
            false;
        p.bump();
        return matched;
    }

    /// `not X`, `X and Y and ...`, `X or Y or ...`. CSS forbids mixing `and`
    /// with `or` without parentheses, and so does this: the precedence
    /// nobody agrees on is the one not to guess at.
    fn condition(p: *Parser) ?bool {
        p.skipSpace();
        if (p.eat("not")) return not3(p.inParens());

        var result = p.inParens();
        p.skipSpace();
        if (p.word("and")) {
            while (p.eat("and")) {
                result = and3(result, p.inParens());
                p.skipSpace();
            }
            return result;
        }
        while (p.eat("or")) {
            result = or3(result, p.inParens());
            p.skipSpace();
        }
        return result;
    }

    /// Either a nested condition or one feature, both inside parentheses.
    fn inParens(p: *Parser) ?bool {
        p.skipSpace();
        if (p.container != null and p.tok.tag == .function and
            tokenizer.eqlDecoded(p.src, p.tok.value, "style", .ascii))
        {
            return p.styleQuery();
        }
        if (p.tok.tag != .open_paren) {
            // Something that is not a parenthesis where one belongs: a
            // function, an identifier, whatever. Step over it as
            // `<general-enclosed>` and call it unknown.
            p.skipEnclosed();
            return null;
        }
        if (p.depth >= max_depth) {
            p.skipEnclosed();
            return null;
        }

        // Look inside: `(` followed by `(` or by `not` is a condition, and
        // anything else is a feature. Both end at the matching `)`.
        const save = p.*;
        p.bump();
        p.skipSpace();
        const nested = p.tok.tag == .open_paren or p.word("not");
        p.* = save;

        p.depth += 1;
        defer p.depth -= 1;

        if (nested) {
            p.bump();
            const inner = p.condition();
            p.skipSpace();
            if (p.tok.tag != .close_paren) return null;
            p.bump();
            return inner;
        }
        return p.feature();
    }

    /// One `(...)` feature, from the `(` to the `)` that closes it.
    ///
    /// Four shapes, and they are four rather than one because CSS grew them
    /// in that order: the boolean `(color)`, the plain `(width: 600px)`, the
    /// prefixed `(min-width: 600px)`, and Level 4's range `(width >= 600px)`
    /// and `(600px <= width <= 900px)`. The prefixed form is the range form
    /// with the comparison written into the name, which is why `bound` comes
    /// out of the name table rather than being a case of its own.
    fn feature(p: *Parser) ?bool {
        std.debug.assert(p.tok.tag == .open_paren);
        p.bump();
        p.skipSpace();

        // `(600px <= width)` puts the value first. Nothing else can start
        // with something that is not an identifier, so one look decides.
        if (p.tok.tag != .ident) {
            const left = p.value() orelse return p.bail();
            const first = p.cmp() orelse return p.bail();
            const named = p.featureName() orelse return p.bail();
            if (named.bound != .eq) return p.bail();
            p.skipSpace();

            // `a < width` is `width > a`: the comparison has to be turned
            // round with the operands, not merely copied across.
            var result = p.holds(named.feature, flip(first), left);
            if (p.cmp()) |second| {
                const right = p.value() orelse return p.bail();
                result = and3(result, p.holds(named.feature, second, right));
            }
            return p.close(result);
        }

        const named = p.featureName() orelse return p.bail();
        p.skipSpace();

        // The boolean form: nothing after the name.
        if (p.tok.tag == .close_paren) {
            p.bump();
            return p.truthy(named.feature);
        }

        if (p.tok.tag == .colon) {
            p.bump();
            p.skipSpace();
            const v = p.value() orelse return p.bail();
            return p.close(p.holds(named.feature, named.bound, v));
        }

        // The range form, which a prefixed name may not use: `min-width`
        // already says which way it compares and `(min-width > 3px)` is not
        // a thing CSS allows anyone to write.
        const op = p.cmp() orelse return p.bail();
        if (named.bound != .eq) return p.bail();
        const v = p.value() orelse return p.bail();
        return p.close(p.holds(named.feature, op, v));
    }

    /// `style(--name)` and `style(--name: value)`, with `p.tok` on the
    /// function: whether the container has the custom property at all, or
    /// has it with that value. Compared as text with its whitespace
    /// collapsed, which is what two ways of writing one value of a custom
    /// property that is not registered differ by. A standard property, or
    /// anything else inside, is unknown.
    fn styleQuery(p: *Parser) ?bool {
        const c = p.container.?;
        p.bump();
        p.skipSpace();
        if (p.tok.tag != .ident) return p.bail();
        const name = p.tok.value.slice(p.src);
        if (!custom.isCustomName(name)) return p.bail();
        p.bump();
        p.skipSpace();
        const had = c.custom.get(name);
        if (p.tok.tag == .close_paren) {
            p.bump();
            return had != null;
        }
        if (p.tok.tag != .colon) return p.bail();
        const from = p.tok.loc.end;
        var depth: usize = 1;
        var to = from;
        while (true) {
            p.bump();
            switch (p.tok.tag) {
                .eof => return null,
                .open_paren, .function => depth += 1,
                .close_paren => {
                    depth -= 1;
                    if (depth == 0) {
                        to = p.tok.loc.start;
                        p.bump();
                        break;
                    }
                },
                else => {},
            }
        }
        const want = p.src[from..to];
        return if (had) |v| sameText(v, want) else false;
    }

    /// Consume the `)` that ends a feature, or give up on the whole thing.
    fn close(p: *Parser, result: ?bool) ?bool {
        p.skipSpace();
        if (p.tok.tag != .close_paren) return p.bail();
        p.bump();
        return result;
    }

    /// A feature this could not read: step to the end of it and say so.
    ///
    /// Unknown rather than false, and the distinction is the whole reason
    /// for the three-valued logic -- `not (mumble: 3)` must not turn into
    /// `true` and let in rules written for a feature nobody here has.
    fn bail(p: *Parser) ?bool {
        var open: usize = 1;
        while (p.tok.tag != .eof) : (p.bump()) {
            switch (p.tok.tag) {
                .open_paren, .function => open += 1,
                .close_paren => {
                    open -= 1;
                    if (open == 0) {
                        p.bump();
                        return null;
                    }
                },
                else => {},
            }
        }
        return null;
    }

    fn featureName(p: *Parser) ?Named {
        if (p.tok.tag != .ident) return null;
        const table: []const Spelling = if (p.container != null) &container_feature_names else &feature_names;
        for (table) |entry| {
            if (!tokenizer.eqlDecoded(p.src, p.tok.value, entry.name, .ascii)) continue;
            p.bump();
            return .{ .feature = entry.feature, .bound = entry.bound };
        }
        return null;
    }

    fn cmp(p: *Parser) ?Cmp {
        p.skipSpace();
        if (p.tok.tag != .delim) return null;
        const first: Cmp = switch (p.src[p.tok.loc.start]) {
            '<' => .lt,
            '>' => .gt,
            '=' => .eq,
            else => return null,
        };
        const ended = p.tok.loc.end;
        p.bump();

        // `<=` is two delimiter tokens, because the tokenizer has no
        // operator tokens and §4 gives it none. What makes them one operator
        // is that nothing is between them -- `< =` is not `<=` -- so the
        // test is on the offsets rather than on the tags.
        if (first != .eq and p.tok.tag == .delim and
            p.tok.loc.start == ended and p.src[p.tok.loc.start] == '=')
        {
            p.bump();
            p.skipSpace();
            return if (first == .lt) .le else .ge;
        }
        p.skipSpace();
        return first;
    }

    /// A length, a number, a ratio or a keyword.
    fn value(p: *Parser) ?Value {
        p.skipSpace();
        switch (p.tok.tag) {
            .ident => {
                const at = p.tok.loc;
                p.bump();
                return .{ .ident = at };
            },
            .number => {
                const n = p.tok.number(p.src);
                p.bump();
                p.skipSpace();
                // `16/9`, which is the only place a ratio appears.
                if (p.tok.tag == .delim and p.src[p.tok.loc.start] == '/') {
                    p.bump();
                    p.skipSpace();
                    if (p.tok.tag != .number) return null;
                    const d = p.tok.number(p.src);
                    p.bump();
                    if (d == 0) return null;
                    return .{ .ratio = n / d };
                }
                return .{ .number = n };
            },
            .dimension => {
                const text = p.tok.text(p.src);
                const unit = p.tok.unit.slice(p.src);
                const n = p.tok.number(p.src);
                p.bump();
                if (resolutionInDppx(n, unit)) |dppx| return .{ .resolution = dppx };
                const length = values.parseLength(text) orelse return null;
                // A media query has no element, so a font-relative unit has
                // nothing to be relative *to*. CSS says to resolve it
                // against the initial values; saying unknown instead keeps
                // this from inventing a font size nobody chose.
                return .{ .length = length.toPx() };
            },
            else => return null,
        }
    }

    /// Whether the feature holds, given the comparison and the written value.
    fn holds(p: *Parser, f: Feature, op: Cmp, written: Value) ?bool {
        const mine = p.environmentValue(f) orelse return null;
        return switch (mine) {
            .ident => |name| switch (written) {
                // A keyword feature only ever compares for equality; the
                // range form on one is meaningless and is not allowed.
                .ident => |at| if (op != .eq)
                    null
                else
                    tokenizer.eqlDecoded(p.src, at, name, .ascii),
                else => null,
            },
            else => switch (written) {
                .ident => null,
                .length => |maybe| if (maybe) |px| compare(op, numberOf(mine), px) else null,
                .number => |n| compare(op, numberOf(mine), n),
                .ratio => |r| compare(op, numberOf(mine), r),
                .resolution => |r| compare(op, numberOf(mine), r),
            },
        };
    }

    /// The boolean form: `(color)` asks whether the device has any.
    ///
    /// §2.4.3 makes it false for a value of zero or `none`, which for the
    /// preference features means the one that expresses no preference.
    fn truthy(p: *Parser, f: Feature) ?bool {
        const mine = p.environmentValue(f) orelse return null;
        return switch (mine) {
            .ident => |name| !std.mem.eql(u8, name, "no-preference"),
            .number, .length, .ratio, .resolution => numberOf(mine) != 0,
        };
    }

    /// What the device -- or the container -- says a feature is, or null
    /// where it cannot say: an axis a container does not make queryable.
    fn environmentValue(p: *Parser, f: Feature) ?Measured {
        if (p.container) |c| {
            const inline_size = if (c.vertical) c.height else c.width;
            const block_size = if (c.vertical) c.width else c.height;
            return switch (f) {
                .width => .{ .length = c.width orelse return null },
                .height => .{ .length = c.height orelse return null },
                .inline_size => .{ .length = inline_size orelse return null },
                .block_size => .{ .length = block_size orelse return null },
                .aspect_ratio => blk: {
                    const w = c.width orelse return null;
                    const h = c.height orelse return null;
                    break :blk .{ .ratio = if (h == 0) 0 else w / h };
                },
                .orientation => blk: {
                    const w = c.width orelse return null;
                    const h = c.height orelse return null;
                    break :blk .{ .ident = if (h >= w) "portrait" else "landscape" };
                },
                else => null,
            };
        }
        const e = p.env;
        return switch (f) {
            .width => .{ .length = e.width },
            .height => .{ .length = e.height },
            .device_width => .{ .length = e.device_width },
            .device_height => .{ .length = e.device_height },
            .aspect_ratio => .{ .ratio = if (e.height == 0) 0 else e.width / e.height },
            .orientation => .{ .ident = if (e.height >= e.width) "portrait" else "landscape" },
            .resolution => .{ .resolution = e.resolution },
            .color => .{ .number = @floatFromInt(e.color_bits) },
            .monochrome => .{ .number = @floatFromInt(e.monochrome_bits) },
            .prefers_color_scheme => .{ .ident = @tagName(e.color_scheme) },
            .prefers_reduced_motion => .{ .ident = switch (e.reduced_motion) {
                .no_preference => "no-preference",
                .reduce => "reduce",
            } },
            // A container's alone; a media query that names one has
            // asked about something a device does not have.
            .inline_size, .block_size => null,
        };
    }

    /// Step over a `<general-enclosed>`: whatever is there, up to and
    /// including the paren that closes it.
    fn skipEnclosed(p: *Parser) void {
        var open: usize = 0;
        while (p.tok.tag != .eof) {
            switch (p.tok.tag) {
                .open_paren, .function => open += 1,
                .close_paren => {
                    // A `)` with nothing open is not this query's to eat:
                    // leave it where it is and let whatever is reading the
                    // list find it and call the whole thing unreadable.
                    if (open == 0) return;
                    open -= 1;
                    if (open == 0) {
                        p.bump();
                        return;
                    }
                },
                .comma => if (open == 0) return,
                else => {},
            }
            p.bump();
            // A single token that opened nothing is the whole of it.
            if (open == 0) return;
        }
    }
};

/// A value as the query wrote it.
///
/// An identifier is kept as a span rather than a slice because it may hold
/// an escape, and `eqlDecoded` is what compares one without an allocator to
/// decode into.
const Value = union(enum) {
    number: f64,
    /// A length already in CSS pixels, or null where it used a unit that
    /// needs a font -- which a media query has no element to ask.
    length: ?f64,
    ratio: f64,
    resolution: f64,
    ident: tokenizer.Span,
};

const Named = struct { feature: Feature, bound: Cmp };

/// What the environment says a feature is, ready to compare against what the
/// query wrote.
const Measured = union(enum) {
    number: f64,
    length: f64,
    ratio: f64,
    resolution: f64,
    ident: []const u8,
};

/// The features this knows. Anything else is unknown, which is the honest
/// answer and the one that keeps its rules out rather than letting them in.
const Feature = enum {
    width,
    height,
    device_width,
    device_height,
    aspect_ratio,
    orientation,
    resolution,
    color,
    monochrome,
    prefers_color_scheme,
    prefers_reduced_motion,
    inline_size,
    block_size,
};

const Spelling = struct { name: []const u8, feature: Feature, bound: Cmp };

/// A container query's features: CSS Conditional 5 §6.1, the size ones.
const container_feature_names = [_]Spelling{
    .{ .name = "width", .feature = .width, .bound = .eq },
    .{ .name = "min-width", .feature = .width, .bound = .ge },
    .{ .name = "max-width", .feature = .width, .bound = .le },
    .{ .name = "height", .feature = .height, .bound = .eq },
    .{ .name = "min-height", .feature = .height, .bound = .ge },
    .{ .name = "max-height", .feature = .height, .bound = .le },
    .{ .name = "inline-size", .feature = .inline_size, .bound = .eq },
    .{ .name = "min-inline-size", .feature = .inline_size, .bound = .ge },
    .{ .name = "max-inline-size", .feature = .inline_size, .bound = .le },
    .{ .name = "block-size", .feature = .block_size, .bound = .eq },
    .{ .name = "min-block-size", .feature = .block_size, .bound = .ge },
    .{ .name = "max-block-size", .feature = .block_size, .bound = .le },
    .{ .name = "aspect-ratio", .feature = .aspect_ratio, .bound = .eq },
    .{ .name = "min-aspect-ratio", .feature = .aspect_ratio, .bound = .ge },
    .{ .name = "max-aspect-ratio", .feature = .aspect_ratio, .bound = .le },
    .{ .name = "orientation", .feature = .orientation, .bound = .eq },
};

/// Two values of a custom property with their whitespace collapsed, the
/// way `style()` compares them.
fn sameText(a: []const u8, b: []const u8) bool {
    var x = std.mem.tokenizeAny(u8, a, " \t\r\n\x0c");
    var y = std.mem.tokenizeAny(u8, b, " \t\r\n\x0c");
    while (true) {
        const l = x.next();
        const r = y.next();
        if (l == null or r == null) return l == null and r == null;
        if (!std.mem.eql(u8, l.?, r.?)) return false;
    }
}

/// Every spelling, with the comparison the `min-`/`max-` prefix means.
///
/// Written out rather than derived, because the prefixed forms are not
/// uniform: `orientation` and the `prefers-` features have none, since there
/// is no order on their values to take a minimum of.
const feature_names = [_]Spelling{
    .{ .name = "width", .feature = .width, .bound = .eq },
    .{ .name = "min-width", .feature = .width, .bound = .ge },
    .{ .name = "max-width", .feature = .width, .bound = .le },
    .{ .name = "height", .feature = .height, .bound = .eq },
    .{ .name = "min-height", .feature = .height, .bound = .ge },
    .{ .name = "max-height", .feature = .height, .bound = .le },
    .{ .name = "device-width", .feature = .device_width, .bound = .eq },
    .{ .name = "min-device-width", .feature = .device_width, .bound = .ge },
    .{ .name = "max-device-width", .feature = .device_width, .bound = .le },
    .{ .name = "device-height", .feature = .device_height, .bound = .eq },
    .{ .name = "min-device-height", .feature = .device_height, .bound = .ge },
    .{ .name = "max-device-height", .feature = .device_height, .bound = .le },
    .{ .name = "aspect-ratio", .feature = .aspect_ratio, .bound = .eq },
    .{ .name = "min-aspect-ratio", .feature = .aspect_ratio, .bound = .ge },
    .{ .name = "max-aspect-ratio", .feature = .aspect_ratio, .bound = .le },
    .{ .name = "resolution", .feature = .resolution, .bound = .eq },
    .{ .name = "min-resolution", .feature = .resolution, .bound = .ge },
    .{ .name = "max-resolution", .feature = .resolution, .bound = .le },
    .{ .name = "color", .feature = .color, .bound = .eq },
    .{ .name = "min-color", .feature = .color, .bound = .ge },
    .{ .name = "max-color", .feature = .color, .bound = .le },
    .{ .name = "monochrome", .feature = .monochrome, .bound = .eq },
    .{ .name = "min-monochrome", .feature = .monochrome, .bound = .ge },
    .{ .name = "max-monochrome", .feature = .monochrome, .bound = .le },
    .{ .name = "orientation", .feature = .orientation, .bound = .eq },
    .{ .name = "prefers-color-scheme", .feature = .prefers_color_scheme, .bound = .eq },
    .{ .name = "prefers-reduced-motion", .feature = .prefers_reduced_motion, .bound = .eq },
};

/// A resolution in dots per CSS pixel, or null when the unit is not one.
fn resolutionInDppx(n: f64, unit: []const u8) ?f64 {
    if (std.ascii.eqlIgnoreCase(unit, "dppx")) return n;
    // CSS Values 4 renamed `dppx` to `x`, and kept both.
    if (std.ascii.eqlIgnoreCase(unit, "x")) return n;
    if (std.ascii.eqlIgnoreCase(unit, "dpi")) return n / 96.0;
    if (std.ascii.eqlIgnoreCase(unit, "dpcm")) return n / (96.0 / 2.54);
    return null;
}

/// Turn `a < width` round into `width > a`.
fn flip(c: Cmp) Cmp {
    return switch (c) {
        .lt => .gt,
        .le => .ge,
        .gt => .lt,
        .ge => .le,
        .eq => .eq,
    };
}

fn numberOf(v: Measured) f64 {
    return switch (v) {
        .number => |n| n,
        .length => |px| px,
        .ratio => |r| r,
        .resolution => |r| r,
        .ident => unreachable,
    };
}

/// Which way a range feature compares.
const Cmp = enum { lt, le, gt, ge, eq };

fn compare(cmp: Cmp, a: f64, b: f64) bool {
    return switch (cmp) {
        .lt => a < b,
        .le => a <= b,
        .gt => a > b,
        .ge => a >= b,
        .eq => a == b,
    };
}

// -- tests -------------------------------------------------------------------

const phone: Environment = .{
    .width = 400,
    .height = 800,
    .device_width = 400,
    .device_height = 800,
    .resolution = 3,
};

const desk: Environment = .{
    .width = 1200,
    .height = 800,
    .device_width = 1920,
    .device_height = 1080,
};

test "a media type, and the two words in front of one" {
    try testing.expect(matches("", desk));
    try testing.expect(matches("all", desk));
    try testing.expect(matches("screen", desk));
    try testing.expect(!matches("print", desk));
    try testing.expect(matches("print", .{ .type = .print }));

    // `only` exists to hide a query from a parser too old to know the word,
    // and means nothing to one that does.
    try testing.expect(matches("only screen", desk));
    try testing.expect(!matches("only print", desk));

    try testing.expect(!matches("not screen", desk));
    try testing.expect(matches("not print", desk));

    // A type nobody uses any more is false rather than unknown: the list is
    // closed, so `tv` is a type that will never match rather than one that
    // might mean something later.
    try testing.expect(!matches("tv", desk));
    try testing.expect(matches("not tv", desk));
}

test "the comma is a disjunction and `and` is a conjunction" {
    try testing.expect(matches("print, screen", desk));
    try testing.expect(!matches("print, tv", desk));
    try testing.expect(matches("screen and (min-width: 1000px)", desk));
    try testing.expect(!matches("screen and (min-width: 1000px)", phone));
    try testing.expect(matches("screen and (min-width: 1000px), (min-resolution: 2dppx)", phone));
    try testing.expect(matches("(min-width: 300px) and (max-width: 500px)", phone));
    try testing.expect(!matches("(min-width: 300px) and (max-width: 500px)", desk));
    try testing.expect(matches("(min-width: 1000px) or (min-resolution: 2x)", phone));
}

test "every shape a feature can be written in" {
    const cases = [_]struct { q: []const u8, want: bool }{
        // The plain form, which is an equality.
        .{ .q = "(width: 400px)", .want = true },
        .{ .q = "(width: 401px)", .want = false },
        // The prefixed form, which is the range form with the comparison
        // written into the name.
        .{ .q = "(min-width: 400px)", .want = true },
        .{ .q = "(min-width: 401px)", .want = false },
        .{ .q = "(max-width: 400px)", .want = true },
        .{ .q = "(max-width: 399px)", .want = false },
        // The boolean form, which asks whether there is any of it at all.
        .{ .q = "(width)", .want = true },
        .{ .q = "(color)", .want = true },
        .{ .q = "(monochrome)", .want = false },
        // Level 4's range form, with the name on either side.
        .{ .q = "(width >= 400px)", .want = true },
        .{ .q = "(width > 400px)", .want = false },
        .{ .q = "(width <= 400px)", .want = true },
        .{ .q = "(width = 400px)", .want = true },
        .{ .q = "(400px <= width)", .want = true },
        .{ .q = "(401px <= width)", .want = false },
        .{ .q = "(300px <= width <= 500px)", .want = true },
        .{ .q = "(300px <= width <= 399px)", .want = false },
        // A space between the two delimiters makes them two things and not
        // one operator, which is what the offsets are compared for.
        .{ .q = "(width < = 400px)", .want = false },
        // Keywords.
        .{ .q = "(orientation: portrait)", .want = true },
        .{ .q = "(orientation: landscape)", .want = false },
        .{ .q = "(prefers-color-scheme: light)", .want = true },
        .{ .q = "(prefers-color-scheme: dark)", .want = false },
        .{ .q = "(prefers-reduced-motion: no-preference)", .want = true },
        .{ .q = "(prefers-reduced-motion)", .want = false },
        // Ratios and resolutions.
        .{ .q = "(aspect-ratio: 1/2)", .want = true },
        .{ .q = "(min-aspect-ratio: 1/1)", .want = false },
        .{ .q = "(min-resolution: 2dppx)", .want = true },
        .{ .q = "(min-resolution: 2x)", .want = true },
        .{ .q = "(min-resolution: 192dpi)", .want = true },
        .{ .q = "(min-resolution: 300dpi)", .want = false },
        // Nesting, and `not` inside it.
        .{ .q = "((min-width: 300px))", .want = true },
        .{ .q = "(not (min-width: 1000px))", .want = true },
        .{ .q = "((min-width: 300px) and (orientation: portrait))", .want = true },
    };

    for (cases) |c| {
        testing.expectEqual(c.want, matches(c.q, phone)) catch |err| {
            std.debug.print("\n  `{s}` should be {}\n", .{ c.q, c.want });
            return err;
        };
    }
}

test "unknown is a third value, and `not` does not turn it into true" {
    // The reason this is not two-valued. A feature nobody here has heard of
    // must not let its rules in through a `not`, and must not throw out the
    // rules of a query that also says something we do understand.
    try testing.expect(!matches("(mumble: 3)", desk));
    try testing.expect(!matches("not (mumble: 3)", desk));
    try testing.expect(!matches("(hover: hover)", desk));
    try testing.expect(!matches("not (hover: hover)", desk));

    // `false and unknown` is false, so the rest of the query still decides.
    try testing.expect(!matches("(min-width: 5000px) and (mumble: 3)", desk));
    // `true or unknown` is true, likewise.
    try testing.expect(matches("(min-width: 100px), (mumble: 3)", desk));
    // But `true and unknown` is unknown, which comes out false at the edge.
    try testing.expect(!matches("(min-width: 100px) and (mumble: 3)", desk));

    // A unit with no font to measure it against is unknown rather than a
    // guess -- a media query has no element, so `em` has nothing to be
    // relative to.
    try testing.expect(!matches("(min-width: 10em)", desk));
    try testing.expect(!matches("not (min-width: 10em)", desk));
    // An absolute unit is fine, because it needs nothing.
    try testing.expect(matches("(min-width: 10cm)", desk));

    // A keyword feature has no order on its values, so the range form on
    // one is meaningless rather than false.
    try testing.expect(!matches("(orientation > portrait)", desk));
    try testing.expect(!matches("not (orientation > portrait)", desk));
}

test "a query nobody can read is `not all`" {
    // §3.1: the part that did parse does not get to decide.
    try testing.expect(!matches("screen and", desk));
    try testing.expect(!matches("(min-width: 100px) garbage", desk));
    try testing.expect(!matches("((((", desk));
    try testing.expect(!matches(")", desk));
    try testing.expect(!matches("and (min-width: 100px)", desk));
    // A prefixed name may not take the range form: `min-width` already says
    // which way it compares.
    try testing.expect(!matches("(min-width > 100px)", desk));
}

test "nesting is bounded, because a prelude is somebody else's text" {
    const gpa = testing.allocator;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendNTimes(gpa, '(', max_depth + 4);
    try deep.appendSlice(gpa, "min-width: 100px");
    try deep.appendNTimes(gpa, ')', max_depth + 4);

    // Unknown rather than a stack overflow, and unknown reads as false.
    try testing.expect(!matches(deep.items, desk));
}

test "the comparison is turned round with the operands" {
    // `400px < width` is `width > 400px` and not `width < 400px`, which is
    // the mistake `flip` exists to make impossible.
    try testing.expect(matches("(300px < width)", phone));
    try testing.expect(!matches("(500px < width)", phone));
    try testing.expect(!matches("(300px > width)", phone));
    try testing.expect(matches("(500px > width)", phone));
}

test "a container query asks about the container, not the device" {
    const box: Container = .{ .width = 500, .height = 300 };
    try testing.expect(containerMatches("(width > 400px)", box));
    try testing.expect(!containerMatches("(width > 600px)", box));
    try testing.expect(containerMatches("(min-width: 500px) and (max-height: 300px)", box));
    try testing.expect(containerMatches("(400px < width <= 500px)", box));
    try testing.expect(containerMatches("(inline-size > 400px)", box));
    try testing.expect(containerMatches("(block-size < 400px)", box));
    try testing.expect(containerMatches("(orientation: landscape)", box));
    try testing.expect(containerMatches("(aspect-ratio > 1)", box));
    try testing.expect(containerMatches("not (width < 100px)", box));
    try testing.expect(containerMatches("(width < 100px) or (height < 400px)", box));
    // A vertical writing mode turns the logical axes round.
    const tall: Container = .{ .width = 500, .height = 300, .vertical = true };
    try testing.expect(containerMatches("(inline-size: 300px)", tall));
    try testing.expect(containerMatches("(block-size: 500px)", tall));

    // An axis the container does not make queryable is unknown, and so is
    // its negation.
    const inline_only: Container = .{ .width = 500 };
    try testing.expect(containerMatches("(inline-size > 100px)", inline_only));
    try testing.expect(!containerMatches("(height > 100px)", inline_only));
    try testing.expect(!containerMatches("not (height > 100px)", inline_only));
    try testing.expect(!containerMatches("(orientation: portrait)", inline_only));

    // The device's features are not a container's, and there are no types.
    try testing.expect(!containerMatches("(resolution > 0)", box));
    try testing.expect(!containerMatches("screen", box));
    // Nor are a container's the device's.
    try testing.expect(!matches("(inline-size > 0px)", desk));

    // Nothing asked of it: a container named and nothing more.
    try testing.expect(containerMatches("", box));
    try testing.expect(!containerMatches("(width > 1px) trailing", box));
}

test "`style()` asks about a container's custom properties" {
    const entries = [_]custom.Map.Entry{
        .{ .name = "--theme", .value = " dark " },
        .{ .name = "--pad", .value = "1px  2px" },
    };
    const box: Container = .{ .custom = .{ .entries = &entries } };
    try testing.expect(containerMatches("style(--theme: dark)", box));
    try testing.expect(!containerMatches("style(--theme: light)", box));
    try testing.expect(containerMatches("style(--theme)", box));
    try testing.expect(!containerMatches("style(--missing)", box));
    try testing.expect(containerMatches("style(--pad: 1px 2px)", box));
    try testing.expect(containerMatches("not style(--theme: light)", box));
    try testing.expect(containerMatches("style(--theme: dark) and style(--pad)", box));
    // A standard property is not asked about here: unknown.
    try testing.expect(!containerMatches("style(color: red)", box));
    try testing.expect(!containerMatches("not style(color: red)", box));
    // And a media query has no `style()`.
    try testing.expect(!matches("style(--theme)", desk));
}
