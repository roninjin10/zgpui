// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Writing CSS back out: a token stream, and a selector.
//!
//! Not a pretty-printer. What this is for is the invariant that catches more
//! parser bugs than any table of cases: **read it, write it, read it again,
//! and the second reading must be the first**. A parser that reads `a|b=c`
//! as something it did not mean will usually write that meaning back out as
//! text that reads a third way, and a round-trip says so on the first
//! stylesheet the fuzzer makes rather than on a document somebody has.
//!
//! It is also the honest way to put a selector in a diagnostic. A message
//! naming the text a document wrote can name text that was never a selector;
//! one naming what was *understood* says which of the two is wrong.
//!
//! ## Where the comments come from
//!
//! Re-serializing a token stream is not concatenating the tokens' text. A
//! comment leaves no token -- §4 consumes it and emits nothing -- so `a/**/-b`
//! is two identifiers with nothing between them, and writing their text back
//! out gives `a-b`, which is *one* identifier. CSS Syntax §9 says to put a
//! comment back in exactly where one is needed, and `tokenizer.wouldMerge` is
//! the table that says where.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const dom = @import("dom.zig");
const selector = @import("selector.zig");
const tokenizer = @import("tokenizer.zig");

/// Write `src`'s token stream back out, so that reading it gives that stream.
///
/// The text of each token verbatim, which keeps escapes and the exact
/// spelling of a number, with `/**/` wherever two tokens would otherwise be
/// read as one.
pub fn tokens(gpa: Allocator, src: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    var t: tokenizer.Tokenizer = .init(src);
    var previous: ?tokenizer.Token = null;
    while (true) {
        const tok = t.next();
        if (tok.tag == .eof) break;
        if (previous) |p| {
            // Two whitespace tokens run together into one, and §9's table
            // does not mention it because that table is about the tokens
            // that *mean* something. Here it matters: `a /**/ b` is two
            // whitespace tokens, and writing their text back out gives
            // `a  b`, which is one. The only way to have two in a row is a
            // comment between them, so putting the comment back is both
            // the fix and what was there.
            const runs_together = p.tag == .whitespace and tok.tag == .whitespace;
            if (runs_together or tokenizer.wouldMerge(src, p, src, tok)) {
                try out.appendSlice(gpa, "/**/");
            }
        }
        try out.appendSlice(gpa, tok.text(src));
        previous = tok;
    }
}

/// The prefixes a serialized selector uses for its namespaces, and the
/// `@namespace` rules that declare them.
///
/// A selector holds a namespace as a **URI**, because the prefix a document
/// wrote is a name for one and the matcher compares the thing named. Writing
/// the URI back where the prefix was does not give a selector: a prefix is an
/// identifier, and `http://www.w3.org/2000/svg|rect` is not one. Nor can the
/// original prefix be recovered -- it is not kept, deliberately, since two
/// sheets may spell one namespace differently and mean the same thing.
///
/// So a selector with a namespace round-trips only alongside the rules that
/// declare it, which is what this is: collect the URIs, write the
/// declarations, and write the selectors with prefixes that match.
///
/// Passing null instead writes the URI where the prefix would be. That reads
/// well in a diagnostic, where the question is *which* namespace, and it is
/// not a selector -- so it is the right thing for a message and the wrong
/// thing for a round-trip.
pub const Namespaces = struct {
    uris: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Namespaces, gpa: Allocator) void {
        self.uris.deinit(gpa);
    }

    /// Every namespace URI the rules mention, once each.
    pub fn collect(
        gpa: Allocator,
        rules: []const selector.Selector,
        into: *Namespaces,
    ) Allocator.Error!void {
        for (rules) |sel| try into.fromSelector(gpa, sel);
    }

    fn fromSelector(self: *Namespaces, gpa: Allocator, sel: selector.Selector) Allocator.Error!void {
        for (sel.compounds) |c| {
            try self.add(gpa, c.namespace);
            for (c.conditions) |cond| switch (cond) {
                .attribute => |a| try self.add(gpa, a.namespace),
                // A nested list is selectors, and its namespaces are as
                // real as any other's.
                .logical => |l| for (l.of) |sub| try self.fromSelector(gpa, sub),
                .has => |list| for (list) |r| try self.fromSelector(gpa, r.selector),
                .nth => |n| for (n.filter) |sub| try self.fromSelector(gpa, sub),
                .host, .host_context => |arg| for (arg) |sub| try self.fromSelector(gpa, sub),
                else => {},
            };
        }
    }

    fn add(self: *Namespaces, gpa: Allocator, ns: dom.Namespace) Allocator.Error!void {
        const uri = switch (ns) {
            .uri => |u| u,
            else => return,
        };
        if (self.indexOf(uri) != null) return;
        try self.uris.append(gpa, uri);
    }

    fn indexOf(self: Namespaces, uri: []const u8) ?usize {
        for (self.uris.items, 0..) |had, i| {
            if (std.mem.eql(u8, had, uri)) return i;
        }
        return null;
    }

    /// The `@namespace` rules, which have to come before every style rule.
    pub fn declare(self: Namespaces, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        for (self.uris.items, 0..) |uri, i| {
            try out.appendSlice(gpa, "@namespace ");
            try prefix(gpa, i, out);
            try out.appendSlice(gpa, " ");
            try quoted(gpa, uri, out);
            try out.appendSlice(gpa, ";");
        }
    }

    fn prefix(gpa: Allocator, i: usize, out: *std.ArrayList(u8)) Allocator.Error!void {
        try out.appendSlice(gpa, "ns");
        try number(gpa, @intCast(i), out);
    }
};

/// Write a selector list back out, comma-separated.
///
/// `ns` decides how a namespace is written; see `Namespaces`.
pub fn selectorList(
    gpa: Allocator,
    list: []const selector.Selector,
    ns: ?*const Namespaces,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    for (list, 0..) |sel, i| {
        if (i > 0) try out.appendSlice(gpa, ",");
        try selectorOne(gpa, sel, ns, out);
    }
}

/// Write one selector back out.
///
/// The compounds are stored **subject first**, because that is the order the
/// matcher walks them in, so writing one means walking the list backwards.
/// Each compound carries the combinator joining it to the one after it in
/// the array, which is the one to its *left* in the text -- so the
/// combinator written before a compound is the one belonging to the compound
/// that follows it in storage.
pub fn selectorOne(
    gpa: Allocator,
    sel: selector.Selector,
    ns: ?*const Namespaces,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    var i = sel.compounds.len;
    while (i > 0) {
        i -= 1;
        try compound(gpa, sel.compounds[i], ns, out);
        if (i > 0) try combinator(gpa, sel.compounds[i - 1].combinator, out);
    }
    for (0..sel.pseudoLen()) |at| {
        const pc = sel.pseudoAt(at);
        try out.appendSlice(gpa, "::");
        try out.appendSlice(gpa, pc.element.cssName());
        switch (pc.element) {
            .slotted => {
                try out.appendSlice(gpa, "(");
                try selectorOne(gpa, sel.slotted[0], ns, out);
                try out.appendSlice(gpa, ")");
            },
            .part => {
                try out.appendSlice(gpa, "(");
                for (sel.parts, 0..) |name, j| {
                    if (j > 0) try out.appendSlice(gpa, " ");
                    try out.appendSlice(gpa, name);
                }
                try out.appendSlice(gpa, ")");
            },
            .highlight => {
                try out.appendSlice(gpa, "(");
                try out.appendSlice(gpa, sel.highlight);
                try out.appendSlice(gpa, ")");
            },
            else => {},
        }
        for (pc.conditions) |c| try condition(gpa, c, ns, out);
    }
}

fn combinator(gpa: Allocator, c: selector.Combinator, out: *std.ArrayList(u8)) Allocator.Error!void {
    // `--` is a type selector, and `-- > a` written without spaces is
    // `-->a`, which the tokenizer reads as `-->` -- the CDC token -- and
    // then `a`. A space after anything ending in `-` keeps them apart.
    if (c == .child and out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        try out.append(gpa, ' ');
    }
    try out.appendSlice(gpa, switch (c) {
        .descendant => " ",
        .child => ">",
        .adjacent => "+",
        .sibling => "~",
    });
}

fn compound(
    gpa: Allocator,
    c: selector.Compound,
    ns: ?*const Namespaces,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    // A namespace is written even where the name is `*`, because `svg|*`
    // and `*` are different selectors and only one of them says so.
    try namespace(gpa, c.namespace, ns, "", out);

    // The universal selector is written out only where nothing else in the
    // compound would stand in for it: `*.warm` and `.warm` select the same
    // elements and CSS says to write the shorter. Except after a namespace,
    // where `svg|.warm` is not a selector at all.
    if (c.name) |name| {
        try out.appendSlice(gpa, name);
    } else if (c.conditions.len == 0 or c.namespace != .any) {
        try out.appendSlice(gpa, "*");
    }

    for (c.conditions) |cond| try condition(gpa, cond, ns, out);
}

/// A namespace, as a declared prefix where there is one and as the URI
/// itself where there is not. `any_form` is what `*|` is written as, which
/// differs between a type name and an attribute.
fn namespace(
    gpa: Allocator,
    which: dom.Namespace,
    ns: ?*const Namespaces,
    any_form: []const u8,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    switch (which) {
        .any => try out.appendSlice(gpa, any_form),
        .none => try out.appendSlice(gpa, "|"),
        .uri => |uri| {
            if (ns) |table| {
                if (table.indexOf(uri)) |i| {
                    try Namespaces.prefix(gpa, i, out);
                    try out.appendSlice(gpa, "|");
                    return;
                }
            }
            try out.appendSlice(gpa, uri);
            try out.appendSlice(gpa, "|");
        },
    }
}

fn condition(
    gpa: Allocator,
    c: selector.Condition,
    ns: ?*const Namespaces,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    switch (c) {
        .class => |name| {
            try out.appendSlice(gpa, ".");
            try out.appendSlice(gpa, name);
        },
        .id => |name| {
            try out.appendSlice(gpa, "#");
            try out.appendSlice(gpa, name);
        },
        .root => try out.appendSlice(gpa, ":root"),
        .scope => try out.appendSlice(gpa, ":scope"),
        .host => |arg| {
            try out.appendSlice(gpa, ":host");
            if (arg.len > 0) {
                try out.appendSlice(gpa, "(");
                try selectorOne(gpa, arg[0], ns, out);
                try out.appendSlice(gpa, ")");
            }
        },
        .host_context => |arg| {
            try out.appendSlice(gpa, ":host-context(");
            try selectorOne(gpa, arg[0], ns, out);
            try out.appendSlice(gpa, ")");
        },
        .empty => try out.appendSlice(gpa, ":empty"),
        .nth => |n| try nth(gpa, n, ns, out),
        .dir => |d| try out.appendSlice(gpa, if (d) |which| switch (which) {
            .ltr => ":dir(ltr)",
            .rtl => ":dir(rtl)",
        } else
            // Any other word, which matches nothing -- and reads back as
            // the same nothing.
            ":dir(auto)"),
        .has => |list| {
            try out.appendSlice(gpa, ":has(");
            for (list, 0..) |r, i| {
                if (i > 0) try out.appendSlice(gpa, ",");
                if (r.combinator != .descendant) try combinator(gpa, r.combinator, out);
                try selectorOne(gpa, r.selector, ns, out);
            }
            try out.appendSlice(gpa, ")");
        },
        .only => |of| try out.appendSlice(gpa, switch (of) {
            .any_type => ":only-child",
            .same_type => ":only-of-type",
        }),
        .logical => |l| try logical(gpa, l, ns, out),
        .state => |s| try state(gpa, s, out),
        .lang => |tag| {
            // Quoted, always. A language tag is kept as the document wrote
            // it, and `:lang('en-:B')` is a perfectly good selector whose
            // tag is not an identifier -- writing it bare gives `en-` and
            // then a colon, which is not a selector at all. A string is
            // legal wherever the identifier is.
            try out.appendSlice(gpa, ":lang(");
            try quoted(gpa, tag, out);
            try out.appendSlice(gpa, ")");
        },
        .attribute => |a| try attribute(gpa, a, ns, out),
    }
}

fn nth(gpa: Allocator, n: selector.Nth, ns: ?*const Namespaces, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.appendSlice(gpa, ":nth-");
    if (n.from == .end) try out.appendSlice(gpa, "last-");
    try out.appendSlice(gpa, switch (n.of) {
        .any_type => "child(",
        .same_type => "of-type(",
    });
    try number(gpa, n.a, out);
    try out.appendSlice(gpa, "n");
    if (n.b >= 0) try out.appendSlice(gpa, "+");
    try number(gpa, n.b, out);
    if (n.filter.len > 0) {
        try out.appendSlice(gpa, " of ");
        try selectorList(gpa, n.filter, ns, out);
    }
    try out.appendSlice(gpa, ")");
}

fn number(gpa: Allocator, value: i32, out: *std.ArrayList(u8)) Allocator.Error!void {
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
    try out.appendSlice(gpa, text);
}

fn logical(
    gpa: Allocator,
    l: selector.Logical,
    ns: ?*const Namespaces,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    // `:where()` is `:is()` that counts for nothing, and the difference is
    // not visible in what it selects -- only in how strongly. Writing one
    // as the other would round-trip to a selector that matches the same
    // elements and loses every cascade it was in.
    try out.appendSlice(gpa, if (l.negated)
        ":not("
    else if (l.counts)
        ":is("
    else
        ":where(");
    try selectorList(gpa, l.of, ns, out);
    try out.appendSlice(gpa, ")");
}

fn state(gpa: Allocator, s: dom.State, out: *std.ArrayList(u8)) Allocator.Error!void {
    // Every bit the mask sets, in the order the packed struct declares them,
    // which is the order `dom.State` is written in and therefore the one a
    // reader of that file expects to see here.
    const info = @typeInfo(dom.State).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        // The padding the packed struct ends with is not a state.
        if (T != bool) continue;
        if (@field(s, name)) {
            try out.appendSlice(gpa, ":");
            // A field is named as CSS spells the pseudo-class with its
            // hyphens turned into underscores, so turning them back is the
            // whole of the mapping.
            for (name) |ch| {
                try out.append(gpa, if (ch == '_') '-' else ch);
            }
        }
    }
}

fn attribute(
    gpa: Allocator,
    a: @FieldType(selector.Condition, "attribute"),
    ns: ?*const Namespaces,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    try out.appendSlice(gpa, "[");
    // An unprefixed attribute already means the no-namespace one, so `|`
    // would be noise -- unlike on a type name, where it is the difference
    // between "no namespace" and "any". `*|` is the one that has to be
    // written out here and not there.
    switch (a.namespace) {
        .none => {},
        else => try namespace(gpa, a.namespace, ns, "*|", out),
    }
    try out.appendSlice(gpa, a.name);
    if (a.op != .present) {
        try out.appendSlice(gpa, switch (a.op) {
            .present => unreachable,
            .exact => "=",
            .word => "~=",
            .prefix_dash => "|=",
            .prefix => "^=",
            .suffix => "$=",
            .substring => "*=",
        });
        // Always quoted, because a value that was written bare may not be
        // an identifier -- `[a=1]` is legal and `1` is not a name -- and a
        // string is legal wherever a bare value is.
        try quoted(gpa, a.value, out);
        if (a.fold == .ascii) try out.appendSlice(gpa, " i");
    }
    try out.appendSlice(gpa, "]");
}

/// The text as a CSS string.
///
/// **Escapes already in the text are left alone**, which is the whole of the
/// care this needs. What is stored is the source as the document wrote it,
/// undecoded -- a class may be `\\31 a` and a language tag `\\65 n` -- so a
/// backslash here is the start of an escape and not a character to escape.
/// Escaping it would turn `\\65 n` into a literal backslash followed by
/// `65 n`, which is a different value and one that re-reads differently
/// again the next time round.
///
/// What does have to be escaped is a quote, which would otherwise end the
/// string, and a newline, which §4.3.5 makes a `bad_string` ending the token
/// where it stands.
fn quoted(gpa: Allocator, text: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => {
                try out.append(gpa, '\\');
                // The byte an escape escapes goes with it, whatever it is
                // -- including a quote, which is then already escaped.
                if (i + 1 < text.len) {
                    i += 1;
                    try out.append(gpa, text[i]);
                } else {
                    // A backslash with nothing after it would escape the
                    // quote that ends the string, so it is written as an
                    // escaped backslash instead.
                    try out.append(gpa, '\\');
                }
            },
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\a "),
            else => try out.append(gpa, text[i]),
        }
    }
    try out.append(gpa, '"');
}

// -- tests -------------------------------------------------------------------

const stylesheet = @import("stylesheet.zig");

fn roundTrip(gpa: Allocator, text: []const u8) ![]u8 {
    const rule = try std.fmt.allocPrint(gpa, "{s}{{a:1}}", .{text});
    defer gpa.free(rule);
    var sheet = try stylesheet.parseWith(gpa, &.{rule}, .{ .profile = .html });
    defer sheet.deinit();
    if (sheet.rules.len == 0) {
        std.debug.print("\n  `{s}` did not parse at all\n", .{text});
        return error.DidNotParse;
    }

    var once: std.ArrayList(u8) = .empty;
    defer once.deinit(gpa);
    try selectorList(gpa, sheet.rules[0].selectors, null, &once);

    // Written, read, written again: the second writing must be the first.
    // That is what a round-trip is for -- not that the text comes back as
    // it went in, which it need not, but that what was understood of it is
    // stable.
    const again = try std.fmt.allocPrint(gpa, "{s}{{a:1}}", .{once.items});
    defer gpa.free(again);
    var twice = try stylesheet.parseWith(gpa, &.{again}, .{ .profile = .html });
    defer twice.deinit();
    if (twice.rules.len == 0) {
        std.debug.print("\n  `{s}` wrote out as `{s}`, which does not parse\n", .{ text, once.items });
        return error.DidNotParse;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try selectorList(gpa, twice.rules[0].selectors, null, &out);

    try testing.expectEqualStrings(once.items, out.items);
    try testing.expectEqual(
        sheet.rules[0].selectors[0].specificity.rank(),
        twice.rules[0].selectors[0].specificity.rank(),
    );
    return out.toOwnedSlice(gpa);
}

test "a selector written back out reads as the same selector" {
    const gpa = testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "rect", .want = "rect" },
        .{ .in = "*", .want = "*" },
        .{ .in = ".warm", .want = ".warm" },
        .{ .in = "#logo", .want = "#logo" },
        // `*` is dropped where something else stands in for it, which is
        // what CSS says to write and what every serializer does.
        .{ .in = "*.warm", .want = ".warm" },
        .{ .in = "g rect", .want = "g rect" },
        .{ .in = "g > rect", .want = "g>rect" },
        .{ .in = "text + rect", .want = "text+rect" },
        .{ .in = "text ~ rect", .want = "text~rect" },
        .{ .in = "a b c d", .want = "a b c d" },
        .{ .in = "a > b c + d", .want = "a>b c+d" },
        // `-->` is a token of its own, so `--` before a `>` keeps a space.
        .{ .in = "-- > a", .want = "-- >a" },
        // Selectors 4's newer ones.
        .{ .in = "a:has(> b, c ~ d)", .want = "a:has(>b,c~d)" },
        .{ .in = ":nth-child(odd of .x, p)", .want = ":nth-child(2n+1 of .x,p)" },
        .{ .in = ":dir(RTL)", .want = ":dir(rtl)" },
        .{ .in = ":dir(sideways)", .want = ":dir(auto)" },
        .{ .in = "p:before", .want = "p::before" },
        .{ .in = "a > p::first-line", .want = "a>p::first-line" },
        .{ .in = "p::before:hover:not(:focus, :active)", .want = "p::before:hover:not(:focus,:active)" },
        .{ .in = ":host", .want = ":host" },
        .{ .in = ":host(.dark) > span", .want = ":host(.dark)>span" },
        .{ .in = ":host-context(body.x)", .want = ":host-context(body.x)" },
        .{ .in = "slot::slotted(img.a)", .want = "slot::slotted(img.a)" },
        .{ .in = "p::highlight( hit ):hover", .want = "p::highlight(hit):hover" },
        .{ .in = "::search-text", .want = "*::search-text" },
        .{ .in = "li::before:hover::marker:focus", .want = "li::before:hover::marker:focus" },
        .{ .in = "x::part(a b):active::first-letter::prefix", .want = "x::part(a b):active::first-letter::prefix" },
        .{ .in = "slot::slotted(li)::marker", .want = "slot::slotted(li)::marker" },
        .{ .in = "x::part(a)::highlight(h)", .want = "x::part(a)::highlight(h)" },
        .{ .in = "x-foo::part(label  big)", .want = "x-foo::part(label big)" },
        .{ .in = "rect.a.b#c", .want = "rect.a.b#c" },
        .{ .in = "a, b, c", .want = "a,b,c" },
        // Attributes: the value is always quoted, because a value written
        // as a string need not be an identifier -- `[a="1 2"]` is legal --
        // and a string is legal wherever a bare identifier is.
        .{ .in = "[data-x]", .want = "[data-x]" },
        .{ .in = "[data-x=one]", .want = "[data-x=\"one\"]" },
        .{ .in = "[data-x=\"1 2\"]", .want = "[data-x=\"1 2\"]" },
        .{ .in = "[a~=b]", .want = "[a~=\"b\"]" },
        .{ .in = "[a|=b]", .want = "[a|=\"b\"]" },
        .{ .in = "[a^=b]", .want = "[a^=\"b\"]" },
        .{ .in = "[a$=b]", .want = "[a$=\"b\"]" },
        .{ .in = "[a*=b]", .want = "[a*=\"b\"]" },
        .{ .in = "[a=b i]", .want = "[a=\"b\" i]" },
        .{ .in = "[*|a=b]", .want = "[*|a=\"b\"]" },
        // Pseudo-classes.
        .{ .in = ":root", .want = ":root" },
        .{ .in = ":empty", .want = ":empty" },
        .{ .in = ":hover", .want = ":hover" },
        .{ .in = ":focus-visible", .want = ":focus-visible" },
        .{ .in = ":lang(en)", .want = ":lang(\"en\")" },
        .{ .in = ":lang('en-GB')", .want = ":lang(\"en-GB\")" },
        // A tag that is not an identifier, which is why it is quoted.
        .{ .in = ":lang('en-:B')", .want = ":lang(\"en-:B\")" },
        // Every positional form is one question with different numbers, so
        // they all come back as the `an+b` they are.
        .{ .in = ":first-child", .want = ":nth-child(0n+1)" },
        .{ .in = ":last-child", .want = ":nth-last-child(0n+1)" },
        .{ .in = ":nth-child(2n+1)", .want = ":nth-child(2n+1)" },
        .{ .in = ":nth-child(odd)", .want = ":nth-child(2n+1)" },
        .{ .in = ":nth-child(-n+3)", .want = ":nth-child(-1n+3)" },
        .{ .in = ":nth-of-type(2)", .want = ":nth-of-type(0n+2)" },
        .{ .in = ":nth-last-of-type(2)", .want = ":nth-last-of-type(0n+2)" },
        // `:only-child` is one condition, not two, which is what keeps it
        // worth one class rather than the two that writing it as a pair of
        // `:nth-*` would make it.
        .{ .in = ":only-child", .want = ":only-child" },
        .{ .in = ":only-of-type", .want = ":only-of-type" },
        // The logical ones, and the difference between the two that select
        // the same elements.
        .{ .in = ":is(a, b)", .want = ":is(a,b)" },
        .{ .in = ":where(a, b)", .want = ":where(a,b)" },
        .{ .in = ":not(.a)", .want = ":not(.a)" },
        .{ .in = ":is(a > b)", .want = ":is(a>b)" },
    };

    for (cases) |c| {
        const got = roundTrip(gpa, c.in) catch |err| {
            std.debug.print("\n  `{s}` did not survive being written out\n", .{c.in});
            return err;
        };
        defer gpa.free(got);
        testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("\n  from `{s}`\n", .{c.in});
            return err;
        };
    }
}

test "`:where` is not written as `:is`, because they cascade differently" {
    // They select the same elements, so a round-trip that compared only
    // what matched would call this right. The difference is the strength,
    // and losing it silently is the failure worth having a test for.
    const gpa = testing.allocator;
    var sheet = try stylesheet.parseWith(gpa, &.{
        ":is(#a) p{c:1}:where(#a) p{c:2}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    try testing.expect(
        sheet.rules[0].selectors[0].specificity.rank() >
            sheet.rules[1].selectors[0].specificity.rank(),
    );

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try selectorOne(gpa, sheet.rules[1].selectors[0], null, &out);
    try testing.expectEqualStrings(":where(#a) p", out.items);
}

test "a namespaced selector round-trips only with the rules that declare it" {
    const gpa = testing.allocator;
    var sheet = try stylesheet.parseWith(gpa, &.{
        "@namespace svg url(http://www.w3.org/2000/svg);" ++
            "@namespace x url(urn:x);" ++
            "svg|rect x|text[svg|a=b]{c:1}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    var ns: Namespaces = .{};
    defer ns.deinit(gpa);
    try Namespaces.collect(gpa, sheet.rules[0].selectors, &ns);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try ns.declare(gpa, &text);
    try selectorList(gpa, sheet.rules[0].selectors, &ns, &text);

    // A URI is not an identifier, so writing it where the prefix was does
    // not give a selector -- the declarations have to come with it, and a
    // prefix of this serializer's own choosing is what ties the two.
    // Which URI gets which number is arbitrary -- compounds are stored
    // subject first, so they are met in the order the matcher walks them
    // rather than the order they were written. Nothing depends on it and
    // nobody should make anything depend on it.
    try testing.expectEqualStrings(
        "@namespace ns0 \"urn:x\";" ++
            "@namespace ns1 \"http://www.w3.org/2000/svg\";" ++
            "ns1|rect ns0|text[ns1|a=\"b\"]",
        text.items,
    );

    const wrapped = try std.fmt.allocPrint(gpa, "{s}{{c:1}}", .{text.items});
    defer gpa.free(wrapped);
    var again = try stylesheet.parseWith(gpa, &.{wrapped}, .{ .profile = .html });
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.rules.len);

    // And the namespaces it came back with are the ones it went out with,
    // which is the whole of what round-tripping one means.
    const before = sheet.rules[0].selectors[0].compounds;
    const after = again.rules[0].selectors[0].compounds;
    try testing.expectEqual(before.len, after.len);
    for (before, after) |a, b| {
        try testing.expectEqualDeep(a.namespace, b.namespace);
    }
}

test "namespaces survive, including the one that means `no namespace`" {
    const gpa = testing.allocator;
    var sheet = try stylesheet.parseWith(gpa, &.{
        "@namespace svg url(http://www.w3.org/2000/svg);" ++
            "svg|rect{a:1}|rect{a:2}*|rect{a:3}svg|*{a:4}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    const want = [_][]const u8{
        "http://www.w3.org/2000/svg|rect",
        "|rect",
        "rect",
        "http://www.w3.org/2000/svg|*",
    };
    for (sheet.rules, want) |rule, expected| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try selectorOne(gpa, rule.selectors[0], null, &out);
        try testing.expectEqualStrings(expected, out.items);
    }
}

test "a token stream written back out reads as the same stream" {
    const gpa = testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "rect{fill:red}", .want = "rect{fill:red}" },
        // The whole reason this is not concatenation: a comment leaves no
        // token, so writing the text back out would weld `a` to `-b`.
        .{ .in = "a/**/-b", .want = "a/**/-b" },
        .{ .in = "a/**/b", .want = "a/**/b" },
        .{ .in = "1/**/2", .want = "1/**/2" },
        .{ .in = "#a/**/b", .want = "#a/**/b" },
        .{ .in = "@a/**/b", .want = "@a/**/b" },
        .{ .in = "1/**/%", .want = "1/**/%" },
        // An identifier welded to a paren is a function, which is the pair
        // that cost an afternoon in `custom.zig`.
        .{ .in = "var/**/(", .want = "var/**/(" },
        // And where nothing would merge, nothing is inserted.
        .{ .in = "a/**/{", .want = "a{" },
        .{ .in = "a/**/ b", .want = "a b" },
        .{ .in = "a/**/,b", .want = "a,b" },
        .{ .in = "/**/a", .want = "a" },
        // Two whitespace tokens are only ever made by a comment between
        // them, and writing their text back out would make them one.
        .{ .in = "a /**/ b", .want = "a /**/ b" },
        .{ .in = "a\t/**/\nb", .want = "a\t/**/\nb" },
        // A hex escape takes one whitespace after it, so an identifier
        // ending in one welds to the space that follows and eats it --
        // `\a` and a space would come back as the single token `\a `.
        .{ .in = "\\a/**/ b", .want = "\\a/**/ b" },
        .{ .in = "\\61 /**/ b", .want = "\\61  b" },
        // But not after a string the source cut short with a newline: a
        // comment there is not between the token and the newline that
        // ended it, it is *inside* the string.
        .{ .in = "\"a\\6\nb", .want = "\"a\\6\nb" },
        // `-->` is one token, so a name ending in a hyphen welds to a `>`.
        // The tokenizer cannot make that pair; a serializer can, which is
        // how the selector `--\u{3e}x` came back as a CDC and a name.
        .{ .in = "--/**/>x", .want = "--/**/>x" },
    };

    for (cases) |c| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try tokens(gpa, c.in, &out);
        testing.expectEqualStrings(c.want, out.items) catch |err| {
            std.debug.print("\n  from `{s}`\n", .{c.in});
            return err;
        };
    }
}
