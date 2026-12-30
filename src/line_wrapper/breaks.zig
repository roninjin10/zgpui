//! Strict, locale-independent line breaking, equivalent to ICU4X 2.4.0's
//! LineSegmenter.new_for_non_complex_scripts with default options.
//! Adapted from ICU4X's src/line/v1.rs under UNICODE-LICENSE.txt.
//! The input and all returned offsets are UTF-8. No allocation is required.
const std = @import("std");
const data = @import("data.zig");

const cm = 14;
const zwj = 54;
const split = 253;
const no_match = 254;
const keep = 255;
const intermediate = 120;

const fast_limit = 0x400;

fn searchProperty(cp: u21) u8 {
    if (cp < 128) return data.ascii[cp];
    var low: usize = 0;
    var high: usize = data.ranges.len;
    while (low + 1 < high) {
        const i = low + (high - low) / 2;
        if (data.ranges[i] >> 8 <= cp) low = i else high = i;
    }
    return @truncate(data.ranges[low]);
}

const fast_property: [fast_limit]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var table: [fast_limit]u8 = undefined;
    for (0..128) |cp| table[cp] = data.ascii[cp];
    for (128..fast_limit) |cp| table[cp] = searchProperty(@intCast(cp));
    break :blk table;
};

// A page with no internal range start has one class for all 256
// scalars. Mixed pages keep the original search. Generate this from
// the pinned data so future Unicode changes do not need new fast paths.
const mixed = 255;
const uniform_pages = blk: {
    @setEvalBranchQuota(200_000);
    var pages: [0x1100]u8 = @splat(mixed);
    var index: usize = 0;
    for (1..pages.len) |page| {
        const low = page << 8;
        while (index + 1 < data.ranges.len and data.ranges[index + 1] >> 8 <= low) index += 1;
        if (index + 1 == data.ranges.len or data.ranges[index + 1] >> 8 >= low + 256)
            pages[page] = @truncate(data.ranges[index]);
    }
    break :blk pages;
};

inline fn property(cp: u21) u8 {
    if (cp < fast_limit) return fast_property[cp];
    const value = uniform_pages[cp >> 8];
    if (value != mixed) return value;
    return searchProperty(cp);
}

fn transition(left: u8, right: u8) u8 {
    return data.transitions[@as(usize, left) * data.stride + right];
}

fn state(value: u8) u8 {
    return if (value >= intermediate) value - intermediate else value;
}

// LB9 attaches marks and joiners to the preceding base except after
// mandatory breaks, spaces and zero-width spaces.
fn attaches(left: u8, right: u8) bool {
    if (right != cm and right != zwj) return false;
    return switch (left) {
        10, 16, 32, 33, 47, 53 => false,
        else => true,
    };
}

// Only consulted for code points whose line break property is SA. ICU4X
// without a dictionary keeps each contiguous script run together.
fn script(cp: u21) enum { thai, lao, myanmar, khmer, other } {
    return switch (cp) {
        0x0e01...0x0e3a, 0x0e40...0x0e4e => .thai,
        0x0e81...0x0e82, 0x0e84, 0x0e86...0x0e8a, 0x0e8c...0x0ea2, 0x0ea5, 0x0ea7...0x0ebd, 0x0ec0...0x0ec4, 0x0ec6, 0x0ec8...0x0ece, 0x0edc...0x0edf => .lao,
        0x1000...0x103f, 0x1050...0x108f, 0x109a...0x109f, 0xa9e0...0xa9ef, 0xa9fa...0xa9fe, 0xaa60...0xaa7f => .myanmar,
        0x1780...0x17d3, 0x17d7, 0x17dc, 0x17dd => .khmer,
        else => .other,
    };
}

const Symbol = struct {
    offset: usize,
    cp: u21,
    class: u8,
};

const Cursor = struct {
    iter: std.unicode.Utf8Iterator,
    current: ?Symbol = null,

    inline fn advance(self: *Cursor) ?Symbol {
        const offset = self.iter.i;
        if (offset >= self.iter.bytes.len) {
            self.current = null;
            return null;
        }
        const b0 = self.iter.bytes[offset];
        const cp: u21 = if (b0 < 0x80) blk: {
            self.iter.i = offset + 1;
            break :blk b0;
        } else if (b0 < 0xe0) blk: {
            const b1 = self.iter.bytes[offset + 1];
            self.iter.i = offset + 2;
            break :blk (@as(u21, b0 & 0x1f) << 6) | @as(u21, b1 & 0x3f);
        } else if (b0 < 0xf0) blk: {
            // init validates the complete string before iteration.
            const bytes = self.iter.bytes[offset..][0..3];
            self.iter.i = offset + 3;
            break :blk (@as(u21, b0 & 0xf) << 12) | (@as(u21, bytes[1] & 0x3f) << 6) | (bytes[2] & 0x3f);
        } else self.iter.nextCodepoint().?;
        self.current = .{ .offset = offset, .cp = cp, .class = property(cp) };
        return self.current;
    }
};

pub const BreakIterator = struct {
    cursor: Cursor,
    started: bool = false,

    pub fn init(text: []const u8) !BreakIterator {
        return .{ .cursor = .{ .iter = (try std.unicode.Utf8View.init(text)).iterator() } };
    }

    /// Use only when the caller has already validated UTF-8.
    pub fn initUnchecked(text: []const u8) BreakIterator {
        return .{ .cursor = .{ .iter = std.unicode.Utf8View.initUnchecked(text).iterator() } };
    }

    /// Include both endpoints. The empty string has the sole boundary zero.
    pub fn next(self: *BreakIterator) ?usize {
        const cursor = &self.cursor;
        if (!self.started) {
            _ = cursor.advance();
            self.started = true;
            return 0;
        }
        var base: ?u8 = null;
        var joined = false;
        scan: while (cursor.current) |left| {
            const right = cursor.advance() orelse return cursor.iter.bytes.len;
            if (left.class == data.complex and right.class == data.complex) {
                if (script(left.cp) != script(right.cp)) return right.offset;
                continue;
            }
            const prev = base orelse left.class;
            const after_joiner = joined or (base == null and prev == zwj);
            if (attaches(prev, right.class)) {
                base = prev;
                joined = right.class == zwj;
                continue;
            }
            base = null;
            joined = false;
            const action = transition(prev, right.class);
            switch (action) {
                split, no_match => if (!after_joiner) return right.offset else continue,
                keep => continue,
                else => {},
            }

            // Contextual rules can read ahead. Save a cursor so a failed
            // match can resume at the most recent candidate boundary.
            var pending = state(action);
            var saved = cursor.*;
            var saved_joined = after_joiner;
            var last = right.class;
            const conditional = pending > data.last_simple;
            while (true) {
                const symbol = cursor.advance() orelse {
                    if (transition(pending, data.end) != no_match) return cursor.iter.bytes.len;
                    cursor.* = saved;
                    if (saved_joined) continue :scan;
                    return saved.current.?.offset;
                };
                const follows_joiner = last == zwj;
                if (attaches(last, symbol.class)) {
                    last = symbol.class;
                    continue;
                }
                const result = transition(pending, symbol.class);
                switch (result) {
                    keep => continue :scan,
                    split => if (follows_joiner) continue :scan else return symbol.offset,
                    no_match => {
                        cursor.* = saved;
                        if (saved_joined or (follows_joiner and !conditional)) continue :scan;
                        return saved.current.?.offset;
                    },
                    else => {
                        if (result >= intermediate or pending <= data.last_simple) {
                            saved = cursor.*;
                            saved_joined = follows_joiner;
                        }
                        pending = state(result);
                    },
                }
                last = symbol.class;
            }
        }
        return null;
    }
};

test "line break cursor and uniform pages agree with the range search for every Unicode scalar" {
    const t = std.testing;
    var bytes: [5]u8 = undefined;
    bytes[0] = 'a';
    for (0..0x110000) |value| {
        if (value >= 0xd800 and value < 0xe000) continue;
        const cp: u21 = @intCast(value);
        const len = try std.unicode.utf8Encode(cp, bytes[1..]);
        var cursor = BreakIterator.initUnchecked(bytes[0 .. 1 + @as(usize, len)]).cursor;
        cursor.iter.i = 1;
        const symbol = cursor.advance().?;
        try t.expectEqual(1, symbol.offset);
        try t.expectEqual(cp, symbol.cp);
        try t.expectEqual(searchProperty(cp), symbol.class);
        try t.expectEqual(cursor.iter.bytes.len, cursor.iter.i);
        try t.expect(cursor.advance() == null);
    }
}

test "strict line breaking, complex runs, regional indicators, joiners and mandatory boundaries" {
    const Case = struct { []const u8, []const usize };
    for ([_]Case{
        .{ "", &.{0} },
        .{ "one two", &.{ 0, 4, 7 } },
        .{ "a\r\n\nb", &.{ 0, 3, 4, 5 } },
        .{ "ภาษาไทย", &.{ 0, 21 } },
        .{ "ကกກខ", &.{ 0, 3, 6, 9, 12 } },
        .{ "你好世界", &.{ 0, 3, 6, 9, 12 } },
        .{ "🇯🇵🇫🇷", &.{ 0, 8, 16 } },
        .{ "a\u{200d}b", &.{ 0, 5 } },
        .{ "$1,234.00", &.{ 0, 9 } },
        .{ "a\u{a0}b", &.{ 0, 4 } },
    }) |case| {
        var it = try BreakIterator.init(case[0]);
        for (case[1]) |expected| try std.testing.expectEqual(expected, it.next().?);
        try std.testing.expect(it.next() == null);
    }
    try std.testing.expectError(error.InvalidUtf8, BreakIterator.init("\xff"));
}
