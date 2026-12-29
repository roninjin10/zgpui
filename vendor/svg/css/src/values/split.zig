// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Cutting a value into its top-level parts, and asking what a part says.
//!
//! Top-level because a function is one part however much is inside it:
//! `rgb(0 0 0) 10%` is two parts, and `linear-gradient(red, blue), url(a)`
//! is two items, the commas inside the gradient separating nothing out
//! here. The tokenizer is what makes that cheap -- a `(` is a token and so is
//! its `)` -- and a slice of the text is what every part comes back as.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");

/// The whitespace-separated parts of a value, in order.
pub const Parts = struct {
    text: []const u8,
    t: tokenizer.Tokenizer,

    pub fn init(text: []const u8) Parts {
        return .{ .text = text, .t = .init(text) };
    }

    pub fn next(self: *Parts) ?[]const u8 {
        var depth: usize = 0;
        var start: ?usize = null;
        var end: usize = 0;
        while (true) {
            const tok = self.t.next();
            switch (tok.tag) {
                .eof => break,
                .whitespace => if (depth == 0) {
                    if (start != null) break;
                    continue;
                },
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -|= 1,
                else => {},
            }
            if (start == null) start = tok.loc.start;
            end = tok.loc.end;
        }
        const from = start orelse return null;
        return self.text[from..end];
    }
};

/// Every part of `text` into `out`, or null when there are more than fit.
///
/// More than fit is "not a value this takes" rather than a truncated read,
/// so a caller sizes `out` one past the most it accepts only if it wants to
/// tell the two apart; most do not.
pub fn collect(text: []const u8, out: [][]const u8) ?[]const []const u8 {
    var parts: Parts = .init(text);
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        if (n == out.len) return null;
        out[n] = part;
    }
    return out[0..n];
}

/// The comma-separated items of a list, in order.
///
/// An empty value is one empty item, and `a,,b` has an empty one in the
/// middle: every reader of an item refuses an empty one, which is what makes
/// a stray comma an invalid value rather than one quietly skipped.
pub const Items = struct {
    text: []const u8,
    t: tokenizer.Tokenizer,
    from: usize = 0,
    done: bool = false,

    pub fn init(text: []const u8) Items {
        return .{ .text = text, .t = .init(text) };
    }

    pub fn next(self: *Items) ?[]const u8 {
        if (self.done) return null;
        var depth: usize = 0;
        while (true) {
            const tok = self.t.next();
            switch (tok.tag) {
                .eof => {
                    self.done = true;
                    return self.text[self.from..];
                },
                .comma => if (depth == 0) {
                    const item = self.text[self.from..tok.loc.start];
                    self.from = tok.loc.end;
                    return item;
                },
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -|= 1,
                else => {},
            }
        }
    }

    /// Everything after the items taken so far, or null when there is
    /// nothing after them -- not even an empty item, which a trailing comma
    /// would make.
    pub fn rest(self: *const Items) ?[]const u8 {
        return if (self.done) null else self.text[self.from..];
    }
};

/// Whether `text` is the one keyword `want`, ignoring ASCII case and
/// reading escapes -- `\74 o` is `to` -- as every keyword in CSS is read.
pub fn isKeyword(text: []const u8, want: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .ident) return false;
    const word = tok.value;
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .eof) return false;
    return tokenizer.eqlDecoded(text, word, want, .ascii);
}

/// Which of `E`'s tags `text` is the keyword for, with `_` read as `-`:
/// `.closest_side` is `closest-side`.
pub fn keyword(comptime E: type, text: []const u8) ?E {
    const info = @typeInfo(E).@"enum";
    inline for (info.field_names, info.field_values) |field_name, value| {
        const spelled = comptime blk: {
            var name: [field_name.len]u8 = field_name[0..field_name.len].*;
            std.mem.replaceScalar(u8, &name, '_', '-');
            break :blk name;
        };
        if (isKeyword(text, &spelled)) return @fromBackingInt(@intCast(value));
    }
    return null;
}

/// The function `text` is, when it is exactly one call and nothing else:
/// its name as written and the text between its parentheses.
///
/// One that the source ran out inside of is not one. `rgb(1, 2, 3` at the
/// end of a sheet would be closed by the parser, but a value is read here
/// without the rest of the sheet, and guessing where it was meant to end is
/// what gets a half-read value drawn.
pub fn function(text: []const u8) ?struct { name: tokenizer.Span, arguments: []const u8 } {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .function) return null;
    const name = tok.value;
    const open = tok.loc.end;

    var depth: usize = 1;
    var close: usize = undefined;
    while (depth > 0) {
        tok = t.next();
        switch (tok.tag) {
            .eof => return null,
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -= 1,
            else => {},
        }
        close = tok.loc.start;
    }
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .eof) return null;
    return .{ .name = name, .arguments = text[open..close] };
}

test "a function is one part, and its commas separate nothing" {
    var buf: [8][]const u8 = undefined;
    const parts = collect("  rgb(0 0 0)   10%  calc(1px + 2px) ", &buf).?;
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings("rgb(0 0 0)", parts[0]);
    try testing.expectEqualStrings("10%", parts[1]);
    try testing.expectEqualStrings("calc(1px + 2px)", parts[2]);
    try testing.expectEqual(@as(usize, 0), collect("   ", &buf).?.len);
    try testing.expectEqual(@as(?[]const []const u8, null), collect("a b c", buf[0..2]));

    var items: Items = .init("linear-gradient(red, blue), url(a) ,b");
    try testing.expectEqualStrings("linear-gradient(red, blue)", items.next().?);
    try testing.expectEqualStrings(" url(a) ,b", items.rest().?);
    try testing.expectEqualStrings(" url(a) ", items.next().?);
    try testing.expectEqualStrings("b", items.next().?);
    try testing.expectEqual(@as(?[]const u8, null), items.next());
    try testing.expectEqual(@as(?[]const u8, null), items.rest());

    // A trailing comma is an empty item, not the end.
    var trailing: Items = .init("a,");
    try testing.expectEqualStrings("a", trailing.next().?);
    try testing.expectEqualStrings("", trailing.rest().?);
}

test "a keyword is read with escapes and without regard to case" {
    try testing.expect(isKeyword(" TO ", "to"));
    try testing.expect(isKeyword("\\74 o", "to"));
    try testing.expect(!isKeyword("to right", "to"));
    try testing.expect(!isKeyword("'to'", "to"));

    const Extent = enum { closest_side, farthest_corner };
    try testing.expectEqual(Extent.closest_side, keyword(Extent, "Closest-Side").?);
    try testing.expectEqual(@as(?Extent, null), keyword(Extent, "closest_side"));
}

test "a function is the whole value, closed" {
    const f = function(" linear-gradient(red, rgb(1 2 3)) ").?;
    try testing.expectEqualStrings("red, rgb(1 2 3)", f.arguments);
    try testing.expectEqual(@as(?@TypeOf(f), null), function("f(a) b"));
    try testing.expectEqual(@as(?@TypeOf(f), null), function("f(a"));
    try testing.expectEqual(@as(?@TypeOf(f), null), function("f"));
    try testing.expectEqualStrings("", function("f()").?.arguments);
}
