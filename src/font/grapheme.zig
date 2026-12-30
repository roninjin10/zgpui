//! Extended grapheme boundaries for missing-glyph reports in
//! crates/gpui/src/text_system.rs. Zig rewrite under Apache-2.0.
//! Uses Unicode 18, matching GPUI's unicode-segmentation 1.14.0.
const std = @import("std");
const data = @import("grapheme_data.zig");
const Category = data.Category;

const fast_limit = 0x400;

fn searchCategory(cp: u21) Category {
    if (cp < 0x7f) return switch (cp) {
        '\r' => .cr,
        '\n' => .lf,
        else => if (cp < 0x20) .control else .any,
    };
    if (cp >= 0xac00 and cp <= 0xd7a3) return if ((cp - 0xac00) % 28 == 0) .lv else .lvt;
    var low: usize = 0;
    var high: usize = data.ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const first, const last, const cat = data.ranges[mid];
        if (cp < first) {
            high = mid;
        } else if (cp > last) {
            low = mid + 1;
        } else return cat;
    }
    return .any;
}

const fast_category: [fast_limit]Category = blk: {
    @setEvalBranchQuota(200_000);
    var table: [fast_limit]Category = undefined;
    for (0..fast_limit) |cp| table[cp] = searchCategory(@intCast(cp));
    break :blk table;
};

// Mark only pages that can contain a non-default grapheme category.
// The generated table excludes algorithmic Hangul syllables. Keep those
// pages on the full classifier too. No script-specific rules are inferred.
const classified_pages = blk: {
    @setEvalBranchQuota(100_000);
    var pages: [0x1100]bool = @splat(false);
    for (data.ranges) |range| {
        @memset(pages[range[0] >> 8 .. (range[1] >> 8) + 1], true);
    }
    @memset(pages[0xac .. 0xd7 + 1], true);
    break :blk pages;
};

inline fn category(cp: u21) Category {
    if (cp < fast_limit) return fast_category[cp];
    if (!classified_pages[cp >> 8]) return .any;
    return searchCategory(cp);
}

inline fn nextCp(iter: *std.unicode.Utf8Iterator) ?u21 {
    if (iter.i >= iter.bytes.len) return null;
    const b0 = iter.bytes[iter.i];
    if (b0 < 0x80) {
        iter.i += 1;
        return b0;
    }
    if (b0 < 0xe0) {
        const b1 = iter.bytes[iter.i + 1];
        iter.i += 2;
        return (@as(u21, b0 & 0x1f) << 6) | @as(u21, b1 & 0x3f);
    }
    if (b0 < 0xf0) {
        const b1 = iter.bytes[iter.i + 1];
        const b2 = iter.bytes[iter.i + 2];
        iter.i += 3;
        return (@as(u21, b0 & 0xf) << 12) | (@as(u21, b1 & 0x3f) << 6) | @as(u21, b2 & 0x3f);
    }
    return iter.nextCodepoint();
}

fn control(cat: Category) bool {
    return cat == .cr or cat == .lf or cat == .control;
}

/// Context for UAX #29 GB9c, GB11 and GB12/13. Track suffixes incrementally
/// so long runs of regional indicators and combining marks take linear time.
const Boundary = struct {
    prev: Category = .any,
    linker: bool = false,
    pictographic: bool = false,
    emoji_zwj: bool = false,
    odd_ri: bool = false,

    fn consume(self: *Boundary, cp: u21, cat: Category) void {
        if (data.isLinker(cp)) {
            self.linker = true;
        } else if ((cat != .extend and cat != .zwj) or cp == 0x200c) {
            self.linker = false;
        }
        self.emoji_zwj = cat == .zwj and self.pictographic;
        if (cat != .extend) self.pictographic = cat == .pictographic;
        self.odd_ri = cat == .regional_indicator and !self.odd_ri;
        self.prev = cat;
    }

    fn joins(self: Boundary, next: Category) bool {
        const prev = self.prev;
        if (prev == .cr and next == .lf) return true;
        if (control(prev) or control(next)) return false;
        if (prev == .l and (next == .l or next == .v or next == .lv or next == .lvt)) return true;
        if ((prev == .lv or prev == .v) and (next == .v or next == .t)) return true;
        if ((prev == .lvt or prev == .t) and next == .t) return true;
        if (next == .extend or next == .zwj or next == .spacing_mark or prev == .prepend) return true;
        return switch (next) {
            .consonant => self.linker,
            .pictographic => self.emoji_zwj,
            .regional_indicator => self.odd_ri,
            else => false,
        };
    }
};

/// Segments a borrowed UTF-8 slice. The cursor is a byte offset.
pub const GraphemeIterator = struct {
    utf8: std.unicode.Utf8Iterator,

    pub fn init(text: []const u8) !GraphemeIterator {
        return .{ .utf8 = (try std.unicode.Utf8View.init(text)).iterator() };
    }

    /// Use only when the caller has already validated UTF-8.
    pub fn initUnchecked(text: []const u8) GraphemeIterator {
        return .{ .utf8 = std.unicode.Utf8View.initUnchecked(text).iterator() };
    }

    pub fn offset(self: GraphemeIterator) usize {
        return self.utf8.i;
    }

    pub fn next(self: *GraphemeIterator) ?[]const u8 {
        const start = self.offset();
        const bytes = self.utf8.bytes;
        // CRLF is the sole pair of ASCII code points without a break.
        // A non-ASCII lookahead can still extend an ASCII base.
        if (start + 1 < bytes.len and bytes[start] < 0x80 and bytes[start + 1] < 0x80 and bytes[start] != '\r') {
            self.utf8.i += 1;
            return bytes[start..self.utf8.i];
        }
        const first = nextCp(&self.utf8) orelse return null;
        const initial = category(first);
        // GB999 breaks between two ordinary scalars without consulting
        // the Indic, emoji or regional-indicator state. Always inspect the
        // next category, including at an ASCII / non-ASCII boundary.
        if (initial == .any) {
            var lookahead = self.utf8;
            const cp = nextCp(&lookahead) orelse return bytes[start..self.utf8.i];
            if (category(cp) == .any) return bytes[start..self.utf8.i];
        }
        var boundary: Boundary = .{};
        boundary.consume(first, initial);
        while (self.utf8.i < self.utf8.bytes.len) {
            var lookahead = self.utf8;
            const cp = nextCp(&lookahead).?;
            const cat = category(cp);
            if (!boundary.joins(cat)) break;
            self.utf8 = lookahead;
            boundary.consume(cp, cat);
        }
        return self.utf8.bytes[start..self.offset()];
    }
};

test "Unicode 18 extended GraphemeBreakTest" {
    try checkBreaks(@embedFile("fixtures/grapheme_break.txt"), 853);
}

test "grapheme conformance reader accepts CRLF and mixed checkout line endings" {
    try checkBreaks("# ignored\r\n61+308 62\r\n\r\nd+a\n63\r\n", 3);
}

fn checkBreaks(input: []const u8, expected: usize) !void {
    var lines = std.mem.tokenizeAny(u8, input, "\r\n");
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var text: [256]u8 = undefined;
        var ends: [64]usize = undefined;
        var len: usize = 0;
        var groups: usize = 0;
        var clusters = std.mem.tokenizeScalar(u8, line, ' ');
        while (clusters.next()) |cluster| {
            var codes = std.mem.tokenizeScalar(u8, cluster, '+');
            while (codes.next()) |hex| {
                len += try std.unicode.utf8Encode(try std.fmt.parseInt(u21, hex, 16), text[len..]);
            }
            ends[groups] = len;
            groups += 1;
        }
        var it = try GraphemeIterator.init(text[0..len]);
        for (ends[0..groups]) |end| {
            const start = it.offset();
            try std.testing.expectEqualStrings(text[start..end], it.next() orelse return error.MissingCluster);
        }
        try std.testing.expect(it.next() == null);
        count += 1;
    }
    try std.testing.expectEqual(expected, count);
}

test "grapheme page summary matches the full Unicode classifier and every three-byte UTF-8 scalar" {
    const t = std.testing;
    for (0..0x110000) |value| {
        if (value >= 0xd800 and value < 0xe000) continue;
        const cp: u21 = @intCast(value);
        try t.expectEqual(searchCategory(cp), category(cp));
        if (value < 0x800 or value >= 0x10000) continue;
        var bytes: [3]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &bytes);
        var iter = std.unicode.Utf8View.initUnchecked(bytes[0..len]).iterator();
        try t.expectEqual(cp, nextCp(&iter).?);
        try t.expectEqual(3, iter.i);
        try t.expect(nextCp(&iter) == null);
    }
}

test "grapheme iterator agrees with the full boundary state across mixed UTF-8 encodings" {
    const alphabet = [_]u21{ 'A', 'z', ' ', '\r', '\n', 0x301, 0x94d, 0x915, 0x93e, 0x600, 0x200c, 0x200d, 0x1f600, 0x1f1e7, 0xfe0f, 0x65e5, 0x3105, 0x20001, 0x1100, 0x1161, 0x11a8, 0xac00 };
    var rng = std.Random.DefaultPrng.init(0xb3b0_1489);
    const random = rng.random();
    var bytes: [1024]u8 = undefined;
    for (0..256) |_| {
        var len: usize = 0;
        while (bytes.len - len >= 4) {
            len += try std.unicode.utf8Encode(alphabet[random.uintLessThan(usize, alphabet.len)], bytes[len..]);
        }
        var reference = std.unicode.Utf8View.initUnchecked(bytes[0..len]).iterator();
        var actual = GraphemeIterator.initUnchecked(bytes[0..len]);
        while (reference.i < len) {
            const start = reference.i;
            const first = reference.nextCodepoint().?;
            var state: Boundary = .{};
            state.consume(first, searchCategory(first));
            while (reference.i < len) {
                var ahead = reference;
                const cp = ahead.nextCodepoint().?;
                const cat = searchCategory(cp);
                if (!state.joins(cat)) break;
                state.consume(cp, cat);
                reference = ahead;
            }
            try std.testing.expectEqualStrings(bytes[start..reference.i], actual.next() orelse return error.MissingCluster);
        }
        try std.testing.expectEqual(len, actual.offset());
        try std.testing.expect(actual.next() == null);
    }
}
