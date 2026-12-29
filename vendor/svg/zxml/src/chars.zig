// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
//
// SPDX-License-Identifier: MIT

//! The byte-level predicates the document scanner and the DTD scanner share.
//!
//! They are split out because the two scanners disagree about what ends a
//! name and agree about everything else: inside a start tag a name runs until
//! whitespace, `/` or `>`, while inside a markup declaration it must also stop
//! at the punctuation a content model is built from. Keeping both here makes
//! the difference visible rather than leaving it to be rediscovered.

const std = @import("std");

/// The four characters XML calls white space. Notably not a vertical tab or a
/// form feed, which are ordinary characters.
pub const whitespace = " \t\r\n";

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// True when the slice is nothing but XML whitespace, i.e. the indentation
/// between elements rather than content.
pub fn isWhitespace(s: []const u8) bool {
    return std.mem.indexOfNone(u8, s, whitespace) == null;
}

/// Ends a name inside a start or end tag.
pub fn isNameEnd(c: u8) bool {
    return isSpace(c) or c == '/' or c == '>';
}

/// Ends a name inside a markup declaration, where a content model's
/// punctuation delimits as well: `(a|b)*` is three names and five delimiters,
/// with no whitespace anywhere in it.
pub fn isDeclNameEnd(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n', '(', ')', '|', ',', '?', '*', '+', '%', ';', '\'', '"', '[', ']', '<', '>', '=' => true,
        else => false,
    };
}

/// Index of the first non-whitespace byte at or after `i`, or `s.len`.
pub fn skipSpace(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and isSpace(s[j])) : (j += 1) {}
    return j;
}

test "the two name terminators differ where a content model needs them to" {
    try std.testing.expect(!isNameEnd('|'));
    try std.testing.expect(isDeclNameEnd('|'));
    try std.testing.expect(isNameEnd('/'));
    // A dot and a hyphen are ordinary name characters to both, which is what
    // lets `EAN.UCCPrefixes` through.
    try std.testing.expect(!isNameEnd('.') and !isDeclNameEnd('.'));
    try std.testing.expect(!isNameEnd('-') and !isDeclNameEnd('-'));
}

test "skipSpace" {
    try std.testing.expectEqual(@as(usize, 3), skipSpace("  \tx", 0));
    try std.testing.expectEqual(@as(usize, 4), skipSpace("  \t ", 0));
    try std.testing.expectEqual(@as(usize, 0), skipSpace("x", 0));
}

test "isWhitespace" {
    try std.testing.expect(isWhitespace(" \t\r\n"));
    try std.testing.expect(isWhitespace(""));
    try std.testing.expect(!isWhitespace(" x "));
}
