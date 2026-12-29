// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! One declaration block: the `style` attribute of SVG 1.1 §6.3.
//!
//! `style="fill:red;stroke:none"` is the same presentation properties the
//! attributes carry, written the other way and taking priority over them.
//! Every drawing program emits it: Inkscape, Illustrator and Figma all write
//! `style` where a hand-written document would use attributes, so a renderer
//! that does not read it renders a large part of the world's SVG in the wrong
//! colours.
//!
//! This file is the *block* and nothing more -- one element's declarations,
//! with no selectors, no cascade and no stylesheet. That is the half of CSS a
//! document can be read without, and it is useful on its own: a consumer that
//! only wants `style` attributes never has to touch `stylesheet.zig` or carry
//! a tree at all. `stylesheet.zig` is the other half, and reads its rules'
//! blocks with exactly this code, so a property means the same thing in both
//! places by construction rather than by two parsers agreeing.
//!
//! ## It reads tokens now
//!
//! The block used to be split on every `;` and cut at the first `:`, which is
//! right until a value contains one of them. A data URL contains both --
//! `url(data:image/png;base64,...)` -- and a quoted font stack contains a
//! semicolon whenever somebody puts one in a family name, so both fell apart
//! in the middle. `tokenizer.zig` is what stops that: a string is one token
//! and a url is one token, so a `;` inside either cannot be mistaken for the
//! end of a declaration, and neither can one inside brackets.
//!
//! `!important` moved with it, and that was the subtler half. It was found
//! with `endsWith`, which is wrong in both directions at once: it missed
//! `! important`, which is legal and which browsers honour, and it fired on
//! `content: "!important"`, where the text is a value rather than a shout.
//! Now it is what the grammar says -- a `!` delimiter and an identifier --
//! and the identifier is matched without regard to case, as CSS asks.
//!
//! **The rule scanner in `stylesheet.zig` has not moved across yet**, so it
//! still finds a block's `}` by scanning bytes, and still does not know what
//! a url is: `a { background: url(}) }` closes the rule inside the URL and is
//! refused. That is the same class of bug one level up, and it is the next
//! piece of work rather than something this fixed.
//!
//! ## Where this differs from resvg
//!
//! A malformed declaration -- one with no colon in it -- is skipped and the
//! ones after it are still read, which is what CSS 2.1 §4.2 says to do and
//! what browsers do. resvg stops at the first one instead, so
//! `style="nonsense;fill:blue"` is blue here and black there. Losing one
//! declaration of a broken document is better than losing all of them, and the
//! documents this actually matters for are the broken ones.
//!
//! Property *names* are matched with regard to case, which is what resvg does
//! and is not what CSS says. Values are left to the parsers that already read
//! them, so a colour keyword stays case-insensitive.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("tokenizer.zig");

/// A declaration as written: its value, and whether it carried `!important`.
pub const Declaration = struct {
    value: []const u8,
    /// Which band of CSS 2.1 §6.4.3's cascade this belongs to. Meaningless
    /// for a `style` attribute read on its own, and the whole of the ordering
    /// once there is a stylesheet to disagree with.
    important: bool,
};

/// The value of `name` in a declaration block, or null when it is not there.
///
/// `!important` is stripped, because a value being read has already won
/// whatever it was going to win. Use `declaration` where the cascade still has
/// to be decided.
pub fn property(block: []const u8, name: []const u8) ?[]const u8 {
    return (find(block, name) orelse return null).value;
}

/// The declaration of `name` in a block, with its importance -- which is what
/// the cascade in `stylesheet.zig` needs and a bare reader does not.
pub fn find(block: []const u8, name: []const u8) ?Declaration {
    // The *last* declaration of a name wins, which is what a cascade of one
    // block comes to -- so the whole block is read rather than stopping at the
    // first match.
    var found: ?Declaration = null;
    var s: Scanner = .init(block);
    while (s.next()) |decl| {
        // Property names are compared with regard to case, as resvg does and
        // as CSS does not. `eqlDecoded` is what makes `\66 ill` match `fill`
        // without an allocator to decode into.
        if (!tokenizer.eqlDecoded(block, decl.name, name, .exact)) continue;
        const value = decl.value orelse continue;
        found = .{ .value = value, .important = decl.important };
    }
    return found;
}

/// One pass over a declaration block, handing back each declaration in turn.
///
/// This is CSS Syntax Level 3 §5.4.4 with the parts a `style` attribute cannot
/// contain left out: there are no at-rules in one, and nothing here builds a
/// tree, so a declaration is a name, a span of source, and whether it shouted.
/// Every declaration of a block, in the order it was written.
///
/// `find` reads a block looking for one name, which is right for a consumer
/// that wants `fill` and nothing else. Anything computing a *whole* style
/// wants all of them and wants them once -- reading the block again per
/// property is the difference between one pass over a sheet and a hundred.
pub fn iterate(block: []const u8) Iterator {
    return .{ .scanner = .init(block) };
}

pub const Iterator = struct {
    scanner: Scanner,

    /// One declaration: its name as written, its value, and whether it
    /// shouted. Both slices point into the block.
    pub const Item = struct {
        /// The name exactly as the block spells it, escapes and all. Use
        /// `named` to compare it; this is for a caller that wants the text.
        name: []const u8,
        value: []const u8,
        important: bool,
        /// Whether the name holds an escape, so that `\66 ill` and `fill`
        /// are the same name spelled two ways.
        ///
        /// A caller looking a name up in a table can take the fast path on
        /// the text when this is false, which is every name anybody
        /// actually writes, and fall back to `named` over the table when it
        /// is true.
        escaped: bool,

        block: []const u8,
        span: tokenizer.Span,

        /// Whether this declaration's name is `want`, decoding as it
        /// compares -- which is how `find` reads a name and therefore how
        /// anything that must agree with `find` has to read one.
        pub fn named(self: Item, want: []const u8, fold: tokenizer.Fold) bool {
            return tokenizer.eqlDecoded(self.block, self.span, want, fold);
        }
    };

    pub fn next(self: *Iterator) ?Item {
        while (self.scanner.next()) |raw| {
            // A declaration with a name and no value says nothing, and must
            // not hide an earlier one that did -- which is why it is skipped
            // here rather than handed on with an empty value.
            const value = raw.value orelse continue;
            const text = raw.name.slice(self.scanner.block);
            return .{
                .name = text,
                .value = value,
                .important = raw.important,
                .escaped = std.mem.findScalar(u8, text, '\\') != null,
                .block = self.scanner.block,
                .span = raw.name,
            };
        }
        return null;
    }
};

const Scanner = struct {
    block: []const u8,
    t: tokenizer.Tokenizer,
    tok: tokenizer.Token,

    /// A declaration as the block wrote it. `value` is null when there was
    /// nothing after the colon but whitespace, which says nothing and must not
    /// hide an earlier declaration that did.
    const Raw = struct {
        name: tokenizer.Span,
        value: ?[]const u8,
        important: bool,
    };

    fn init(block: []const u8) Scanner {
        var s: Scanner = .{ .block = block, .t = .init(block), .tok = undefined };
        s.tok = s.t.next();
        return s;
    }

    fn bump(s: *Scanner) void {
        s.tok = s.t.next();
    }

    fn next(s: *Scanner) ?Raw {
        while (true) {
            while (s.tok.tag == .whitespace or s.tok.tag == .semicolon) s.bump();
            if (s.tok.tag == .eof) return null;

            // A declaration is a name, a colon, and a value. Anything else is
            // malformed, and CSS 2.1 §4.2 says to drop that one and read on
            // rather than to give up on the block -- which is why
            // `style="nonsense;fill:blue"` is blue. resvg stops at the first
            // one instead.
            if (s.tok.tag != .ident) {
                s.skipDeclaration();
                continue;
            }
            const name = s.tok.value;
            s.bump();
            while (s.tok.tag == .whitespace) s.bump();
            if (s.tok.tag != .colon) {
                s.skipDeclaration();
                continue;
            }
            s.bump();
            return s.value(name);
        }
    }

    /// Everything up to the next top-level `;`, trimmed, with a trailing
    /// `!important` taken off it.
    fn value(s: *Scanner, name: tokenizer.Span) Raw {
        // The last three tokens that were not whitespace. Three, because
        // `!important` is two of them and what is wanted is where the one
        // before them ended.
        var seen: [3]?tokenizer.Token = .{ null, null, null };
        var start: ?usize = null;
        // Depth of `(`, `[` and `{`. A `;` inside any of them belongs to
        // whatever is in there rather than ending the declaration.
        var depth: usize = 0;

        while (true) {
            switch (s.tok.tag) {
                .eof => break,
                .semicolon => if (depth == 0) break,
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -|= 1,
                else => {},
            }
            if (s.tok.tag != .whitespace) {
                seen[2] = seen[1];
                seen[1] = seen[0];
                seen[0] = s.tok;
                if (start == null) start = s.tok.loc.start;
            }
            s.bump();
        }

        var end: usize = if (seen[0]) |last| last.loc.end else 0;
        var important = false;
        if (seen[0]) |last| if (seen[1]) |bang| {
            // `!` and `important`, which the tokenizer hands over as a delim
            // and an identifier -- so `! important` is found where a search
            // for the text `!important` would miss it, and a `!important`
            // inside a string is not found where that search would trip on it.
            if (bang.tag == .delim and s.block[bang.loc.start] == '!' and
                last.tag == .ident and
                tokenizer.eqlDecoded(s.block, last.value, "important", .ascii))
            {
                important = true;
                end = if (seen[2]) |before| before.loc.end else 0;
            }
        };

        const body: ?[]const u8 = if (start) |from|
            if (end > from) s.block[from..end] else null
        else
            null;
        return .{ .name = name, .value = body, .important = important };
    }

    /// Past the rest of a malformed declaration, to just after the `;` that
    /// ends it -- counting brackets, so that one inside a block does not look
    /// like the end.
    fn skipDeclaration(s: *Scanner) void {
        // An at-rule is not a malformed declaration and does not end like
        // one: §5.4.2 ends a block at-rule at its block's `}`, where a
        // malformed declaration runs to the next `;`. Reading
        // `@media a { b{;} } c:d` as one malformed declaration takes `c:d`
        // down with it -- which is what this did until Servo's corpus said
        // otherwise. A `style` attribute cannot hold an at-rule, so nothing
        // here had ever met one.
        const at_rule = s.tok.tag == .at_keyword;
        var depth: usize = 0;
        while (s.tok.tag != .eof) {
            switch (s.tok.tag) {
                .semicolon => if (depth == 0) {
                    s.bump();
                    return;
                },
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => {
                    const curly = s.tok.tag == .close_curly;
                    depth -|= 1;
                    // The `)` that ends an `@media (...)` prelude closes
                    // nothing, which is why only a brace ends the rule.
                    if (at_rule and curly and depth == 0) {
                        s.bump();
                        return;
                    }
                },
                else => {},
            }
            s.bump();
        }
    }
};

test "a declaration block gives up its properties" {
    try testing.expectEqualStrings("red", property("fill:red", "fill").?);
    try testing.expectEqualStrings("red", property(" fill : red ; ", "fill").?);
    try testing.expectEqualStrings("red", property("stroke:blue;fill:red", "fill").?);
    try testing.expectEqualStrings("blue", property("stroke:blue;fill:red", "stroke").?);
    try testing.expectEqual(@as(?[]const u8, null), property("fill:red", "stroke"));
    try testing.expectEqual(@as(?[]const u8, null), property("", "fill"));

    // A value that is a function keeps its own punctuation, colons included --
    // which is why the *first* colon is what splits a declaration.
    try testing.expectEqualStrings("url(#g)", property("fill:url(#g)", "fill").?);

    // `!important` decides which of two declarations wins a cascade. There is
    // no cascade here, so a value being read has already won.
    try testing.expectEqualStrings("red", property("fill:red !important", "fill").?);
    try testing.expectEqualStrings("red", property("fill:red!important", "fill").?);

    // Names are matched with regard to case, as resvg does.
    try testing.expectEqual(@as(?[]const u8, null), property("FILL:red", "fill"));
    // Values are left to whoever reads them, so their case survives.
    try testing.expectEqualStrings("RED", property("fill:RED", "fill").?);
}

test "a malformed declaration is skipped and the rest are read" {
    // CSS 2.1 §4.2, and what browsers do. resvg stops at the first one
    // instead, which loses every declaration after it.
    try testing.expectEqualStrings("red", property("nonsense;fill:red", "fill").?);
    try testing.expectEqualStrings("red", property("fill:red;nonsense", "fill").?);
    try testing.expectEqualStrings("red", property(";;fill:red;;", "fill").?);
    try testing.expectEqualStrings("red", property("stroke;fill:red", "fill").?);

    // A declaration with a name and no value says nothing, and does not hide
    // a later one that does.
    try testing.expectEqualStrings("red", property("fill:;fill:red", "fill").?);
    try testing.expectEqual(@as(?[]const u8, null), property("fill:", "fill"));
    try testing.expectEqual(@as(?[]const u8, null), property("fill: ", "fill"));

    // The last declaration of a name wins, which is what a cascade of one
    // block comes to.
    try testing.expectEqualStrings("blue", property("fill:red;fill:blue", "fill").?);
}

test "a semicolon inside a string or a url does not end a declaration" {
    // The bug this file was moved onto the tokenizer for. A block was split
    // on every `;`, so a data URL and a quoted font stack each fell apart in
    // the middle -- while the brace scanner next door knew perfectly well
    // what a string was. Two hand-written scanners cannot be made to agree;
    // there is only one of them now.
    const url = "background:url(data:image/png;base64,iVBORw0KGgo=);fill:red";
    try testing.expectEqualStrings(
        "url(data:image/png;base64,iVBORw0KGgo=)",
        property(url, "background").?,
    );
    try testing.expectEqualStrings("red", property(url, "fill").?);

    const font = "font-family:\"Foo; Bar\", serif;fill:red";
    try testing.expectEqualStrings("\"Foo; Bar\", serif", property(font, "font-family").?);
    try testing.expectEqualStrings("red", property(font, "fill").?);

    // A single-quoted one, and one where the semicolon is the whole value.
    try testing.expectEqualStrings("';'", property("content:';';fill:red", "content").?);
    try testing.expectEqualStrings("red", property("content:';';fill:red", "fill").?);

    // Inside brackets, too: a `;` there belongs to whatever is in them.
    try testing.expectEqualStrings("a(1;2)", property("x:a(1;2);fill:red", "x").?);
    try testing.expectEqualStrings("red", property("x:a(1;2);fill:red", "fill").?);
}

test "`!important` is what the grammar says, not what the text looks like" {
    // It was found with `endsWith`, which is wrong in both directions.
    // Whitespace is allowed between the `!` and the word...
    try testing.expectEqualStrings("red", property("fill: red ! important", "fill").?);
    try testing.expect(find("fill: red ! important", "fill").?.important);
    try testing.expect(find("fill:red!important", "fill").?.important);
    try testing.expect(find("fill:red /* c */ ! /* c */ important", "fill").?.important);

    // ...it is matched without regard to case, which is what CSS says and
    // what every browser does...
    try testing.expect(find("fill:red!IMPORTANT", "fill").?.important);
    try testing.expect(find("fill:red!Important", "fill").?.important);

    // ...and a value that merely *ends with* the text is not important at
    // all, which is the direction that silently changed a picture.
    const quoted = "content:\"!important\"";
    try testing.expect(!find(quoted, "content").?.important);
    try testing.expectEqualStrings("\"!important\"", property(quoted, "content").?);

    // A value that is nothing but `!important` says nothing.
    try testing.expectEqual(@as(?[]const u8, null), property("fill:!important", "fill"));
    // And `!` on its own is part of the value, not a shout.
    try testing.expect(!find("fill:a!b", "fill").?.important);
}

test "a property name may be escaped, and still names the property" {
    // No allocator here to decode into, so the comparison decodes as it goes.
    try testing.expectEqualStrings("red", property("\\66 ill:red", "fill").?);
    try testing.expectEqualStrings("red", property("f\\69 ll:red", "fill").?);
    try testing.expectEqualStrings("red", property("\\66\\69\\6C\\6C:red", "fill").?);
    // And a name that decodes to something else still does not match.
    try testing.expectEqual(@as(?[]const u8, null), property("\\67 ill:red", "fill"));
}

test "a comment may sit anywhere a space may" {
    try testing.expectEqualStrings("red", property("fill/* c */:/* c */red", "fill").?);
    try testing.expectEqualStrings("red", property("/* c */fill:red", "fill").?);
    // A comment between two declarations does not join them.
    try testing.expectEqualStrings("blue", property("fill:red;/* c */fill:blue", "fill").?);
}

test "the value is the source, exactly, between the colon and the end" {
    // Every value handed back is a slice of the block it came from. The
    // library's whole bargain is that a value comes back as the document
    // wrote it, and a consumer parses it; a value that had been rebuilt
    // somewhere would be a different promise.
    const block = "  fill :  rgb( 1 , 2 )   ;stroke:none";
    const v = property(block, "fill").?;
    try testing.expectEqualStrings("rgb( 1 , 2 )", v);
    const inside = @intFromPtr(v.ptr) >= @intFromPtr(block.ptr) and
        @intFromPtr(v.ptr) + v.len <= @intFromPtr(block.ptr) + block.len;
    try testing.expect(inside);
}

test "a block gives up all of its declarations, in order" {
    // What `find` does a hundred times over, once.
    var it = iterate("fill:red;stroke:blue!important;--brand:#06c");
    const first = it.next().?;
    try testing.expectEqualStrings("fill", first.name);
    try testing.expectEqualStrings("red", first.value);
    try testing.expect(!first.important);

    const second = it.next().?;
    try testing.expectEqualStrings("stroke", second.name);
    try testing.expectEqualStrings("blue", second.value);
    try testing.expect(second.important);

    // A custom property is a declaration like any other here; what makes it
    // one is its name, and that is the caller's to notice.
    const third = it.next().?;
    try testing.expectEqualStrings("--brand", third.name);
    try testing.expectEqualStrings("#06c", third.value);

    try testing.expectEqual(@as(?Iterator.Item, null), it.next());
}

test "the iterator skips what `find` skips, and for the same reasons" {
    // A malformed declaration is dropped and the rest are read, CSS 2.1
    // §4.2 -- and a name with no value says nothing, so it is not handed on
    // as an empty one.
    var it = iterate("nonsense;fill:;fill:red;;stroke:none");
    const a = it.next().?;
    try testing.expectEqualStrings("fill", a.name);
    try testing.expectEqualStrings("red", a.value);
    const b = it.next().?;
    try testing.expectEqualStrings("stroke", b.name);
    try testing.expectEqual(@as(?Iterator.Item, null), it.next());

    // And it reads the same blocks `find` does, semicolons inside strings
    // and urls included.
    var url = iterate("background:url(data:image/png;base64,iVBOR=);fill:red");
    try testing.expectEqualStrings("url(data:image/png;base64,iVBOR=)", url.next().?.value);
    try testing.expectEqualStrings("red", url.next().?.value);

    var empty = iterate("");
    try testing.expectEqual(@as(?Iterator.Item, null), empty.next());
}

test "`find` and the iterator agree, because they are the same scanner" {
    // The property that makes exposing one safe: whatever `find` would have
    // answered for a name, the iterator's last declaration of that name is.
    const blocks = [_][]const u8{
        "fill:red",
        "fill:red;fill:blue",
        "nonsense;fill:blue",
        "content:';';fill:red",
        "fill: red ! important",
        "",
    };
    for (blocks) |block| {
        for ([_][]const u8{ "fill", "content", "stroke" }) |name| {
            var last: ?Iterator.Item = null;
            var it = iterate(block);
            while (it.next()) |item| {
                if (std.mem.eql(u8, item.name, name)) last = item;
            }
            const found = find(block, name);
            if (last) |l| {
                try testing.expectEqualStrings(l.value, found.?.value);
                try testing.expectEqual(l.important, found.?.important);
            } else {
                try testing.expectEqual(@as(?Declaration, null), found);
            }
        }
    }
}

test "the iterator compares a name the way `find` does" {
    // The text is what was written; `named` is what it *is*. Those differ
    // whenever a name is escaped, and a caller comparing `Item.name` to a
    // table would quietly disagree with `find` about `\66 ill`.
    var it = iterate("\\66 ill: red; COLOR: blue");

    const a = it.next().?;
    try testing.expectEqualStrings("\\66 ill", a.name);
    try testing.expect(a.escaped);
    try testing.expect(a.named("fill", .exact));
    try testing.expect(!a.named("fil", .exact));
    try testing.expect(!a.named("fille", .exact));

    const b = it.next().?;
    try testing.expectEqualStrings("COLOR", b.name);
    try testing.expect(!b.escaped);
    // With regard to case, as `find` reads it -- and without, for a caller
    // that wants what CSS actually says.
    try testing.expect(!b.named("color", .exact));
    try testing.expect(b.named("color", .ascii));

    try testing.expectEqual(@as(?Iterator.Item, null), it.next());

    // And `find` agrees with both, which is the whole point of sharing the
    // comparison rather than each having one.
    try testing.expectEqualStrings("red", find("\\66 ill: red", "fill").?.value);
    try testing.expectEqual(@as(?Declaration, null), find("COLOR: blue", "color"));
}

test "an at-rule ends at its block, not at the next semicolon" {
    // Not something a `style` attribute can hold, which is why this had
    // never been met: `skipDeclaration` ran a malformed declaration to the
    // next `;`, and §5.4.2 ends a *block* at-rule at its block instead. The
    // difference is what follows it -- reading the whole of
    // `@media a { b{;} } c:d` as one malformed declaration takes `c:d` down
    // with it. Servo's corpus found it.
    try testing.expectEqualStrings(
        "d",
        property("@media a { b{;} } c:d", "c").?,
    );
    // A statement at-rule still ends at its semicolon.
    try testing.expectEqualStrings(
        "d",
        property("@import url(x.css); c:d", "c").?,
    );
    // And the parentheses of a prelude close nothing, so only the brace of
    // the block itself ends the rule.
    try testing.expectEqualStrings(
        "d",
        property("@media (min-width:1px) { b{;} } c:d", "c").?,
    );
}
