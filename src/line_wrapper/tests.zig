const std = @import("std");
const w = @import("../line_wrapper.zig");
const font = @import("../font.zig");
const g = @import("../geometry.zig");
const px = g.px;
const t = std.testing;
const a = t.allocator;
const Metrics = struct {
    calls: usize = 0,
    width: f32 = 1,
    pub fn layoutWidth(self: *@This(), _: font.FontId, _: g.Pixels, _: u21) g.Pixels {
        self.calls += 1;
        return px(self.width);
    }

    fn wrapper(self: *@This()) w.LineWrapper {
        return .init(a, .init(1), px(14), self);
    }
};

test "wrapping, measurement cache and truncation" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    var iter = try wrapper.wrapLine(&.{.{ .text = "one two" }}, px(4), .no_indent);
    try t.expectEqual(4, (try iter.next()).?.ix);
    try t.expectEqual(null, try iter.next());
    var single = try wrapper.truncateLine("one two", px(5), "…", &.{.{ .len = 7 }}, .end);
    defer single.deinit(a);
    try t.expectEqualStrings("one…", single.text);
    var multi = try wrapper.truncateWrappedLine("one two", px(4), 1, "…", &.{}, .end);
    defer multi.deinit(a);
    try t.expectEqualStrings("one…", multi.text);
    var hard = try wrapper.truncateAtHardBreak("one\ntwo", 3, px(3), "…", &.{});
    defer hard.deinit(a);
    try t.expectEqualStrings("on…", hard.text);
}

fn expectWrap(wrapper: *w.LineWrapper, fragments: []const w.LineFragment, width: f32, adjustment: w.IndentAdjustment, expected: []const [2]usize) !void {
    var it = try wrapper.wrapLine(fragments, px(width), adjustment);
    for (expected) |b| {
        const got = try it.next() orelse return error.MissingBreak;
        try t.expectEqual(b[0], got.ix);
        try t.expectEqual(b[1], got.next_indent);
    }
    try t.expectEqual(null, try it.next());
}

test "greedy breaks, indentation, repeated overflow and inline fragments" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    const Case = struct { []const u8, []const [2]usize };
    for ([_]Case{
        .{ "aa bbb cccc ddddd eeee", &.{ .{ 7, 0 }, .{ 12, 0 }, .{ 18, 0 } } },
        .{ "aaa aaaaaaaaaaaaaaaaaa", &.{ .{ 4, 0 }, .{ 11, 0 }, .{ 18, 0 } } },
        .{ "     aaaaaaa", &.{ .{ 7, 5 }, .{ 9, 5 }, .{ 11, 5 } } },
        .{ "                            ", &.{ .{ 7, 0 }, .{ 14, 0 }, .{ 21, 0 } } },
        .{ "          aaaaaaaaaaaaaa", &.{ .{ 7, 0 }, .{ 14, 3 }, .{ 18, 3 }, .{ 22, 3 } } },
        .{ "a\u{202f}b\u{a0}c\u{2011}d e", &.{.{ 12, 0 }} },
    }) |case| try expectWrap(&wrapper, &.{.fromText(case[0])}, 7, .same_indent, case[1]);
    try expectWrap(&wrapper, &.{ .fromText("aa bbb "), .fromText("cccc ddddd eeee") }, 7, .same_indent, &.{ .{ 7, 0 }, .{ 12, 0 }, .{ 18, 0 } });
    try expectWrap(&wrapper, &.{ .fromText("aa "), .fromElement(px(2), 1), .fromText(" bbb "), .fromElement(px(3), 1), .fromText(" cccc") }, 7, .same_indent, &.{ .{ 5, 0 }, .{ 9, 0 }, .{ 11, 0 } });
    try expectWrap(&wrapper, &.{ .fromText("short text "), .fromElement(px(10), 1), .fromText(" more text") }, 7, .same_indent, &.{ .{ 6, 0 }, .{ 11, 0 }, .{ 12, 0 }, .{ 18, 0 } });
    try expectWrap(&wrapper, &.{.fromText("      ab cd ef gh")}, 10, .{ .extra_columns = 8 }, &.{.{ 9, 0 }});
    try expectWrap(&wrapper, &.{.fromText("      ab cd ef gh")}, 10, .{ .extra_columns = std.math.maxInt(u32) }, &.{.{ 9, 0 }});
    try expectWrap(&wrapper, &.{}, 10, .same_indent, &.{});
}

test "line break opportunities use words, glue and CJK punctuation" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    const Case = struct { []const u8, f32, usize };
    for ([_]Case{
        .{ "aaa required!", 12, 4 },
        .{ "aaa foo/bar", 8, 8 },
        .{ "aaa (hello)", 10, 4 },
        .{ "aaa αβγδε", 8, 4 },
        .{ "aaa a\u{a0}b", 6, 4 },
        .{ "aaa 你好！", 6, 7 },
    }) |case| try expectWrap(&wrapper, &.{.fromText(case[0])}, case[1], .same_indent, &.{.{ case[2], 0 }});
}

test "emergency wrapping preserves graphemes across fragments and inline objects" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    try expectWrap(&wrapper, &.{ .fromText("xe"), .fromText("\u{301}y") }, 1, .no_indent, &.{ .{ 1, 0 }, .{ 4, 0 } });
    try expectWrap(&wrapper, &.{.fromText("  xe\u{301}yze\u{301}q")}, 5, .same_indent, &.{ .{ 6, 2 }, .{ 8, 2 } });
    try expectWrap(&wrapper, &.{.fromText("  xe\u{301}yze\u{301}q")}, 5, .{ .extra_columns = 1 }, &.{ .{ 6, 3 }, .{ 8, 3 }, .{ 11, 3 } });
    for ([_]usize{ 1, 3, 32 }) |n| {
        try expectWrap(&wrapper, &.{ .fromText("xe\u{301}"), .fromElement(px(4), n), .fromText("e\u{301}yz") }, 2, .no_indent, &.{ .{ 1, 0 }, .{ 4, 0 }, .{ 4 + n, 0 }, .{ 7 + n, 0 } });
    }
    for ([_][]const u8{ "👍🏽", "👩‍💻", "1\u{fe0f}\u{20e3}", "🇯🇵", "か\u{3099}", "س\u{64e}", "\r\n" }) |cluster| {
        try expectWrap(&wrapper, &.{ .fromText("x"), .fromText(cluster), .fromText("y") }, 0, .no_indent, &.{ .{ 1, 0 }, .{ 1 + cluster.len, 0 } });
    }
}

test "hard breaks, empty rows, CRLF and trailing whitespace" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    const Case = struct { []const u8, usize, []const u8 };
    for ([_]Case{
        .{ "abc", 0, "" },
        .{ "a\nb", 1, "a…" },
        .{ "ab\r\nc", 1, "ab…" },
        .{ "abc\ndef", 2, "abc\ndef" },
        .{ "abc\ndef\n", 2, "abc\ndef" },
        .{ "abc\n\ndef", 2, "abc…" },
        .{ "a\nbcde", 2, "a\nbc…" },
        .{ "abc\r\n \n\t", 1, "abc" },
    }) |case| {
        var result = try wrapper.truncateWrappedLine(case[0], px(3), case[1], "…", &.{.{ .len = case[0].len }}, .end);
        defer result.deinit(a);
        try t.expectEqualStrings(case[2], result.text);
        var total: usize = 0;
        for (result.runs) |run| total += run.len;
        try t.expectEqual(result.text.len, total);
    }
    var hard = try wrapper.truncateAtHardBreak("first\nabc\r\nrest", 10, px(3), "…", &.{});
    defer hard.deinit(a);
    try t.expectEqualStrings("first\nab…", hard.text);
    var unbounded = try wrapper.truncateAtHardBreak("first\nabc\r\nrest", 10, null, "…", &.{});
    defer unbounded.deinit(a);
    try t.expectEqualStrings("first\nabc…", unbounded.text);
}

test "start, middle and end ranges, fractional budgets and borrowed output" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    const Case = struct { w.TruncateFrom, []const u8 };
    for ([_]Case{ .{ .start, "…hij" }, .{ .end, "abc…" }, .{ .middle, "ab…j" } }) |case| {
        var result = try wrapper.truncateLine("abcdefghij", px(4.5), "…", &.{.{ .len = 10 }}, case[0]);
        defer result.deinit(a);
        try t.expectEqualStrings(case[1], result.text);
        try t.expect(result.owned);
    }
    const original = "abc";
    var fits = try wrapper.truncateLine(original, px(3), "…", &.{}, .middle);
    defer fits.deinit(a);
    try t.expect(!fits.owned and fits.text.ptr == original.ptr);
    try t.expectEqual(w.ByteRange{ .start = 0, .end = 3 }, (try wrapper.truncationRange(original, px(1), "…", .middle)).?);
    try t.expectEqual(w.ByteRange{ .start = 3, .end = 10 }, (try wrapper.truncationRange("abc.,  xyz", px(8), "…", .end)).?);
    var start = try wrapper.truncateWrappedLine("abcdefghij", px(2), 2, "…", &.{}, .start);
    defer start.deinit(a);
    try t.expectEqualStrings("…ij", start.text);
    var middle = try wrapper.truncateWrappedLine("abcdefghij", px(4), 2, "…", &.{}, .middle);
    defer middle.deinit(a);
    try t.expectEqualStrings("ab…j", middle.text);
}

test "truncation never separates a combining mark or emoji sequence" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    for ([_][]const u8{ "👩‍💻", "e\u{301}", "👍🏽", "🇯🇵", "1\u{fe0f}\u{20e3}" }) |cluster| {
        const text = try std.mem.concat(a, u8, &.{ "x", cluster, "abc", cluster, "y" });
        defer a.free(text);
        var valid: [128]bool = @splat(false);
        valid[0] = true;
        var graphemes = try font.GraphemeIterator.init(text);
        while (graphemes.next() != null) valid[graphemes.offset()] = true;
        for ([_]w.TruncateFrom{ .start, .end, .middle }) |direction| {
            for (0..12) |width| {
                if (try wrapper.truncationRange(text, px(@floatFromInt(width)), "…", direction)) |range| {
                    try t.expect(valid[range.start] and valid[range.end] and range.start <= range.end);
                }
            }
        }
    }
}

test "style of the removed side is applied to the affix at exact run boundaries" {
    const color = @import("../color.zig");
    const runs = [_]font.TextRun{
        .{ .len = 2, .color = color.red() }, .{ .len = 3, .color = color.blue() }, .{ .len = 4, .color = color.green() },
    };
    for ([_]w.TruncateFrom{ .start, .end, .middle }) |direction| {
        const removed = w.ByteRange{ .start = if (direction == .start) 0 else 2, .end = if (direction == .end) 9 else 5 };
        const result = try w.truncateRuns(a, &runs, removed, "…", direction);
        defer a.free(result);
        const affix = result[@intFromBool(direction != .start)];
        try t.expectEqual(3, affix.len);
        try t.expect(affix.color.eql(color.blue()));
    }
}

test "deduplicate ASCII and non-ASCII measurements, cap reusable width caches" {
    var m: Metrics = .{};
    var wrapper = m.wrapper();
    try t.expectEqual(px(4), try wrapper.widthForGrapheme("aéaé"));
    try t.expectEqual(2, m.calls);
    var pooled = wrapper.intoPoolableWidths().?;
    defer pooled.deinit(a);
    try t.expectEqual(px(1), pooled.other.get('é').?);
    var big = m.wrapper();
    for (128..128 + w.LineWrapper.MAX_POOLED_NON_ASCII_WIDTHS + 1) |cp| _ = try big.widthForChar(@intCast(cp));
    try t.expectEqual(w.LineWrapper.MAX_POOLED_NON_ASCII_WIDTHS + 1, big.char_widths.other.count());
    try t.expectEqual(null, big.intoPoolableWidths());
}

test "invalid UTF-8 and failed measurements propagate errors" {
    const Invalid = struct {
        pub fn layoutWidth(_: *const @This(), _: font.FontId, _: g.Pixels, _: u21) !g.Pixels {
            return error.MissingFont;
        }
    };
    const metric: Invalid = .{};
    var wrapper = w.LineWrapper.init(a, .init(0), px(12), &metric);
    defer wrapper.deinit();
    try t.expectError(error.MissingFont, wrapper.widthForChar('x'));
    try t.expectEqual(null, wrapper.char_widths.ascii['x']);
    try t.expectError(error.InvalidUtf8, wrapper.wrapLine(&.{.fromText("\xff")}, px(5), .no_indent));
    try t.expectError(error.InvalidUtf8, wrapper.truncationRange("\xff", px(3), "", .end));
}

fn allocated(allocator: std.mem.Allocator) !void {
    var m: Metrics = .{};
    var wrapper = w.LineWrapper.init(allocator, .init(1), px(14), &m);
    defer wrapper.deinit();
    var iter = try wrapper.wrapLine(&.{ .fromText("e"), .fromText("\u{301}"), .fromElement(px(4), 3), .fromText(" 文") }, px(3), .same_indent);
    while (try iter.next() != null) {}
    const text = "abc你好def";
    const runs = [_]font.TextRun{ .{ .len = 3 }, .{ .len = text.len - 3 } };
    var truncated = try wrapper.truncateLine(text, px(4), "…", &runs, .middle);
    defer truncated.deinit(allocator);
    var wrapped = try wrapper.truncateWrappedLine(text, px(2), 2, "…", &runs, .end);
    defer wrapped.deinit(allocator);
}

test "fragment joins, measurements and edited runs unwind every allocation failure" {
    try t.checkAllAllocationFailures(a, allocated, .{});
}

test "long fractional-width rows reset their measured origin" {
    var m = Metrics{ .width = 0.1 };
    var wrapper = m.wrapper();
    defer wrapper.deinit();
    const bytes: [10000]u8 = @splat('x');
    var iter = try wrapper.wrapLine(&.{.fromText(&bytes)}, px(1.01), .no_indent);
    var rows: usize = 0;
    while (try iter.next()) |b| {
        rows += 1;
        try t.expectEqual(rows * 10, b.ix);
    }
    try t.expectEqual(999, rows);
}
