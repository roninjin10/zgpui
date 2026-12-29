const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../text.zig");
const ts = @import("../text_system.zig");
const lay = @import("../layout.zig");
const g = @import("../geometry.zig");
const f = @import("../font.zig");
const style = @import("../style.zig");
const elem = @import("../element.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const px = g.px;
const expect = t.expect;
const eq = t.expectEqual;
const strEq = t.expectEqualStrings;

test "text: measured text, hard breaks and clamping" {
    var backend: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    var layout = try api.TextLayout.init(a);
    defer layout.deinit();
    const input = SharedString.newStatic("abc\ndef");
    var key = try api.TextMeasure.init(layout, &input, null, .{ .line_clamp = 1, .white_space = .nowrap, .text_overflow = .{ .truncate = "…" } }, px(10), px(16), 1, 0);
    defer key.deinit();
    const result = try key.measure(.{}, lay.AvailableSpace.maxSize(), true, &window);
    try eq(g.size(px(24), px(16)), result.size);
    const text = try layout.text(a);
    defer a.free(text);
    try strEq("abc…", text);
}
test {
    _ = @import("integration.zig");
}

const point = g.point;
const l = @import("../line_layout.zig");
const Fixture = struct {
    backend: ts.NoopTextSystem = .{},
    system: ts.TextSystem = undefined,
    window: ts.WindowTextSystem = undefined,

    fn start(self: *Fixture, allocator: std.mem.Allocator) !void {
        self.system = try .init(allocator, t.io, .init(&self.backend));
        self.window = .init(allocator, &self.system);
    }
    fn deinit(self: *Fixture) void {
        self.window.deinit();
        self.system.deinit();
    }
    fn build(self: *Fixture, bytes: []const u8, s: style.TextStyle, runs: ?[]const f.TextRun, width: f32) !api.TextLayout {
        var layout = try api.TextLayout.init(a);
        errdefer layout.deinit();
        var input = try SharedString.init(a, bytes);
        defer input.deinit();
        var key = try api.TextMeasure.init(layout, &input, runs, s, px(20), px(32), 1, 0);
        defer key.deinit();
        _ = try key.measure(.{}, spaceFor(width), true, &self.window);
        try layout.prepaint(.{ .origin = point(px(13), px(23)), .size = g.size(px(width), px(150)) }, s.text_align);
        return layout;
    }
};

fn spaceFor(width: f32) lay.Constraints {
    return .{ .width = .fromPixels(px(width)), .height = .max_content };
}

fn stableText(value: []const u8) api.Text {
    return api.text(@src(), value);
}

test "text: call-site identity, explicit identity and shared text ownership" {
    var original = stableText("happy");
    defer original.deinit();
    var changed = stableText("sad");
    defer changed.deinit();
    var other = api.text(@src(), "happy");
    defer other.deinit();
    try expect(original.id().?.eql(changed.id().?));
    try expect(!original.id().?.eql(other.id().?));
    try strEq("happy", original.text());
    var inaccessible = api.Text.newInaccessible("child");
    defer inaccessible.deinit();
    try expect(inaccessible.a11yRole() == null);
    var derived = inaccessible.clone().withId("accessible");
    defer derived.deinit();
    try expect(derived.id().?.eql(.from("accessible")));
    const bytes = "value longer than inline storage";
    var owned = api.Text.init(10, try SharedString.init(a, bytes));
    var copy = owned.clone();
    defer copy.deinit();
    owned.deinit();
    try strEq(bytes, copy.asStr());
}

test "text: alignment, outside row edges, retained line references, and hard-line byte hit testing" {
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    for ([_]f.TextAlign{ .center, .right }) |alignment| {
        var layout = try fixture.build("AB", .{ .text_align = alignment }, null, 160);
        defer layout.deinit();
        const left: f32 = if (alignment == .center) 13 + 68 else 13 + 136;
        try eq(point(px(left + 12), px(23)), layout.positionForIndex(1).?);
        try eq(l.Hit{ .inside = 1 }, layout.indexForPosition(point(px(left + 13), px(24))));
        try eq(l.Hit{ .outside = 0 }, layout.indexForPosition(point(px(14), px(24))));
        try eq(l.Hit{ .outside = 2 }, layout.indexForPosition(point(px(left + 24), px(24))));
        try eq(@as(usize, 1), layout.closestIndexForPosition(point(px(left + 9), px(24))).index());
    }
    for ([_][]const u8{ "AB\nWXYZ", "é\n\n β \n" }) |source| {
        var layout = try fixture.build(source, .{}, null, 160);
        const refs = try layout.lineLayouts(a);
        defer api.TextLayout.freeLineLayouts(a, refs);
        var iter = std.mem.splitScalar(u8, source, '\n');
        var y: f32 = 23;
        var base: usize = 0;
        var n: usize = 0;
        while (iter.next()) |line| {
            const ref = layout.lineLayoutForIndex(base).?;
            defer ref.release();
            try expect(ref == refs[n]);
            try strEq(line, ref.line.text);
            try eq(point(px(13), px(y)), layout.positionForIndex(base).?);
            try eq(l.Hit{ .outside = base }, layout.indexForPosition(point(px(12), px(y))));
            try eq(l.Hit{ .outside = base + line.len }, layout.indexForPosition(point(px(163), px(y + 1))));
            var chars = std.unicode.Utf8View.initUnchecked(line).iterator();
            while (chars.nextCodepointSlice()) |bytes| {
                const index = base + chars.i - bytes.len;
                const pos = layout.positionForIndex(index).?;
                try eq(l.Hit{ .inside = index }, layout.indexForPosition(point(px(pos.x.value + 1), px(pos.y.value + 1))));
            }
            y += layout.lineHeight().?.value;
            base += line.len + 1;
            n += 1;
        }
        try eq(refs.len, n);
        try eq(l.Hit{ .outside = source.len }, layout.indexForPosition(point(px(14), px(y))));
        try eq(l.Hit{ .outside = 0 }, layout.indexForPosition(point(px(14), px(22))));
        try expect(layout.positionForIndex(source.len + 1) == null);
        try expect(layout.lineLayoutForIndex(source.len + 1) == null);
        layout.deinit();
        try expect(refs[0].line.text.len != 0);
    }
}

test "text: full nowrap hard-clamp matrix, CRLF, blank line and progressive overflow" {
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    const Case = struct { []const u8, usize, f32, []const u8 };
    const cases = [_]Case{
        .{ "a\nb", 1, 160, "a…" },
        .{ "a\r\nb", 1, 160, "a…" },
        .{ "a\nb", 0, 160, "" },
        .{ "a\nb", 2, 160, "a\nb" },
        .{ "a\nb\nc", 2, 160, "a\nb…" },
        .{ "a\n\nc", 2, 160, "a\n…" },
        .{ "long first row\nbbbb\nc", 2, 25, "long first row\nb…" },
        .{ "a\nbbbb\nc", 2, 13, "a\n…" },
    };
    for (cases) |case| {
        var layout = try fixture.build(case[0], .{ .white_space = .nowrap, .line_clamp = case[1], .text_overflow = .{ .truncate = "…" } }, null, case[2]);
        defer layout.deinit();
        const bytes = try layout.text(a);
        defer a.free(bytes);
        try strEq(case[3], bytes);
        try eq(case[3].len, layout.len());
        try eq(case[1], layout.lines().len);
        for (layout.lines()) |line| try eq(@as(usize, 1), line.layout.rowCount());
    }
}

test "text: wrapped clamps, affix inherits first hidden style, start and middle truncation" {
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    const red = f.Hsla.red();
    const blue = f.Hsla.blue();
    const runs = [_]f.TextRun{ .{ .len = "α\nβ".len, .color = red }, .{ .len = "\nγ".len, .color = blue } };
    for ([_]style.WhiteSpace{ .normal, .nowrap }) |white_space| {
        for ([_]bool{ false, true }) |ellipsis| {
            var layout = try fixture.build("α\nβ\nγ", .{ .white_space = white_space, .line_clamp = 2, .text_overflow = if (ellipsis) .{ .truncate = "…" } else null }, &runs, 160);
            defer layout.deinit();
            const bytes = try layout.text(a);
            defer a.free(bytes);
            try strEq(if (ellipsis) "α\nβ…" else "α\nβ", bytes);
            try eq(@as(usize, 2), layout.lines().len);
            try eq(l.Hit{ .outside = bytes.len }, layout.indexForPosition(point(px(14), px(87))));
            try expect(layout.positionForIndex(bytes.len + 1) == null);
            try eq(red, layout.lines()[0].decoration_runs[0].color);
            if (ellipsis) {
                const last = layout.lines()[1].decoration_runs;
                try eq(@as(usize, 2), last.len);
                try eq(@as(u32, 2), last[0].len);
                try eq(@as(u32, 3), last[1].len);
                try eq(red, last[0].color);
                try eq(blue, last[1].color);
            }
        }
    }
    for ([_]style.TextOverflow{ .{ .truncate = "…" }, .{ .truncate_start = "…" }, .{ .truncate_middle = "…" } }, [_][]const u8{ "abc…", "…def", "ab…f" }) |overflow, expected| {
        var layout = try fixture.build("abcdef", .{ .white_space = .nowrap, .text_overflow = overflow }, null, 49);
        defer layout.deinit();
        const bytes = try layout.text(a);
        defer a.free(bytes);
        try strEq(expected, bytes);
    }
}

test "text: sizing probes preserve final layout, cache keys include styles, scale and font generation" {
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    const input = SharedString.newStatic("Several words that wrap in a narrow parent");
    var layout = try api.TextLayout.init(a);
    defer layout.deinit();
    try expect(!layout.isMeasured() and !layout.isPlaced());
    try t.expectError(error.NotMeasured, layout.prepaint(.{}, .left));
    var key = try api.TextMeasure.init(layout, &input, null, .{}, px(10), px(16), 1, 0);
    defer key.deinit();
    const narrow = try key.measure(.{}, spaceFor(60), true, &fixture.window);
    const probe = try key.measure(.{}, lay.AvailableSpace.maxSize(), false, &fixture.window);
    try expect(probe.size.width.value > narrow.size.width.value);
    try eq(px(16), probe.size.height);
    try eq(px(11.75), probe.first_baseline.?);
    try eq(narrow.size, layout.lines()[0].layout.size(px(16)));
    const wide = try key.measure(.{}, spaceFor(2000), true, &fixture.window);
    try eq(wide.size, layout.lines()[0].layout.size(px(16)));
    try layout.prepaint(.{ .origin = point(px(12), px(15)), .size = wide.size }, .left);
    var next_layout = try api.TextLayout.init(a);
    defer next_layout.deinit();
    var next = try api.TextMeasure.init(next_layout, &input, null, .{}, px(10), px(16), 1, 0);
    defer next.deinit();
    try expect(next.reuseMeasurement(&key));
    try expect(!next_layout.isPlaced());
    try expect(layout.isPlaced());
    try expect(next_layout.lines()[0].owner == layout.lines()[0].owner);
    try eq(narrow, try next.measure(.{ .width = px(60) }, spaceFor(2000), true, &fixture.window));
    try eq(wide.size, layout.lines()[0].layout.size(px(16)));
    try eq(narrow.size, next_layout.lines()[0].layout.size(px(16)));
    for (0..6) |change| {
        var changed = try api.TextMeasure.init(layout, &input, null, .{}, px(10), px(16), 1, 0);
        defer changed.deinit();
        switch (change) {
            0 => changed.scale_factor = 2,
            1 => changed.font_generation = 3,
            2 => changed.runs[0].color = f.Hsla.blue(),
            3 => changed.text_style.text_align = .center,
            4 => changed.line_height = px(17),
            5 => changed.font_size = px(12),
            else => unreachable,
        }
        try expect(!changed.reuseMeasurement(&key));
    }
    var different = try api.TextMeasure.init(layout, &SharedString.newStatic("Other"), null, .{}, px(10), px(16), 1, 0);
    defer different.deinit();
    try expect(!different.reuseMeasurement(&key));
}

test "text: wrapping maintains source order and caret affinity" {
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    var layout = try fixture.build("abcd\nef", .{}, null, 24);
    defer layout.deinit();
    const bytes = try layout.wrappedText(a);
    defer a.free(bytes);
    try strEq("ab\ncd\nef", bytes);
    try eq(point(px(37), px(23)), layout.positionForIndex(2).?);
    try eq(point(px(13), px(55)), layout.positionForIndexWithAffinity(2, .downstream).?);
    try eq(px(24), layout.bounds().?.size.width);
}

test "text: font overrides split styled runs, inherit and preserve empty spans" {
    const base = style.TextStyle{ .font_family = "Base", .color = f.Hsla.red() };
    const spans = [_]style.HighlightSpan{.init(4, 8, f.Hsla.blue())};
    const overrides = [_]api.FontFamilyOverride{ .{ .start = 2, .end = 6, .family = "A" }, .{ .start = 6, .end = 8, .family = "B" }, .{ .start = 9, .end = 9, .family = "ignored" } };
    var styled = try (try (try api.StyledText.init(a, "0123456789")).withHighlights(&spans)).withFontFamilyOverrides(&overrides);
    defer styled.deinit();
    const runs = try styled.resolveRuns(a, base);
    defer a.free(runs);
    try eq(@as(usize, 5), runs.len);
    for (runs, [_][]const u8{ "Base", "A", "A", "B", "Base" }, 0..) |run, family, i| {
        try strEq(family, run.font.family);
        try eq(@as(usize, 2), run.len);
        try eq(if (i == 2 or i == 3) f.Hsla.blue() else f.Hsla.red(), run.color);
    }
    var fixed = try (try api.StyledText.init(a, "0123456789")).withDefaultHighlights(base, &spans);
    defer fixed.deinit();
    const fixed_runs = try fixed.resolveRuns(a, .{ .font_family = "Later" });
    defer a.free(fixed_runs);
    try strEq("Base", fixed_runs[0].font.family);
    var empty = try (try api.StyledText.init(a, "")).withRuns(&.{base.toRun(0)});
    defer empty.deinit();
    const empty_runs = try empty.resolveRuns(a, base);
    defer a.free(empty_runs);
    try eq(@as(usize, 1), empty_runs.len);
    try eq(@as(usize, 0), empty_runs[0].len);
    try t.expectError(error.InvalidTextRun, (try api.StyledText.init(a, "é")).withRuns(&.{ base.toRun(1), base.toRun(1) }));
    try t.expectError(error.InvalidTextRun, (try api.StyledText.init(a, "abcd")).withRuns(&.{base.toRun(1)}));
    try t.expectError(error.InvalidTextRange, (try api.StyledText.init(a, "é")).withHighlights(&.{.init(1, 2, f.Hsla.red())}));
    try t.expectError(error.InvalidTextRange, (try api.StyledText.init(a, "abc")).withFontFamilyOverrides(&.{ .{ .start = 0, .end = 2, .family = "A" }, .{ .start = 1, .end = 3, .family = "B" } }));
    try t.expectError(error.ConflictingStyles, (try (try api.StyledText.init(a, "abc")).withHighlights(&.{})).withRuns(&.{base.toRun(3)}));
}

test "text: reshaping the same retained layout at equal widths cannot reuse changed content" {
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    var layout = try api.TextLayout.init(a);
    defer layout.deinit();
    var first = try api.TextMeasure.init(layout, &SharedString.newStatic("before"), null, .{}, px(10), px(16), 1, 0);
    defer first.deinit();
    _ = try first.measure(.{}, spaceFor(50), true, &fixture.window);
    var second = try api.TextMeasure.init(layout, &SharedString.newStatic("after"), null, .{}, px(10), px(16), 1, 0);
    defer second.deinit();
    try expect(!second.reuseMeasurement(&first));
    _ = try second.measure(.{}, spaceFor(50), true, &fixture.window);
    try strEq("after", layout.lines()[0].text);
    var third = try api.TextMeasure.init(layout, &SharedString.newStatic("before"), null, .{}, px(10), px(16), 1, 0);
    defer third.deinit();
    try expect(!third.reuseMeasurement(&first));
}

test "text: reordered glyphs wrap in source order, kerning wins over isolated widths, unsupported text is empty" {
    const Backend = struct {
        fn shape(raw: *anyopaque, allocator: std.mem.Allocator, bytes: []const u8, size: g.Pixels, runs: []const l.FontRun) anyerror!l.LineLayout {
            const noop: *ts.NoopTextSystem = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, bytes, "missing")) return error.ShapeFailed;
            var layout = try noop.layoutLine(allocator, bytes, size, runs);
            errdefer layout.deinit(allocator);
            if (std.mem.eql(u8, bytes, "AV")) layout.width = px(20);
            if (std.mem.eql(u8, bytes, "אבגדהו")) {
                const glyphs = &layout.runs.items[0].glyphs;
                const buffer = glyphs.intoVec();
                for (buffer.items) |*glyph| glyph.index = 10 - glyph.index;
                glyphs.* = .fromVec(buffer);
            }
            return layout;
        }
    };
    var fixture: Fixture = .{};
    try fixture.start(a);
    defer fixture.deinit();
    var vtable = fixture.system.backend.vtable.*;
    vtable.layoutLine = Backend.shape;
    fixture.system.backend.vtable = &vtable;
    var rtl = try fixture.build("אבגדהו", .{}, null, 24);
    defer rtl.deinit();
    const logical = try rtl.wrappedText(a);
    defer a.free(logical);
    try strEq("אב\nגד\nהו", logical);
    var kerned = try fixture.build("AV", .{ .white_space = .nowrap, .text_overflow = .{ .truncate = "…" } }, null, 20);
    defer kerned.deinit();
    try strEq("AV", kerned.lines()[0].text);
    var missing = try fixture.build("missing", .{}, null, 24);
    defer missing.deinit();
    try eq(@as(usize, 0), missing.len());
    try expect(missing.lines().len == 0);
}

fn faultInjection(allocator: std.mem.Allocator) !void {
    var fixture: Fixture = .{};
    try fixture.start(allocator);
    defer fixture.deinit();
    var styled = try api.StyledText.init(allocator, "A long UTF-8 label ä with shared storage");
    styled = try styled.withHighlights(&.{.init(2, 6, f.Hsla.red())});
    styled = try styled.withFontFamilyOverrides(&.{ .{ .start = 1, .end = 5, .family = "Title" }, .{ .start = 6, .end = 7, .family = "Extra" } });
    defer styled.deinit();
    const base = style.TextStyle{ .font_family = "Fallback", .font_fallbacks = .fromFonts(&.{ "Helvetica", "Noto Sans" }), .text_overflow = .{ .truncate = "…" } };
    const runs = try styled.resolveRuns(allocator, base);
    defer allocator.free(runs);
    var layout = styled.layout().clone();
    defer layout.deinit();
    var key = try api.TextMeasure.init(layout, &styled.content, runs, base, px(10), px(16), 1, 0);
    defer key.deinit();
    _ = try key.measure(.{}, lay.AvailableSpace.maxSize(), true, &fixture.window);
    const result = try layout.wrappedText(allocator);
    defer allocator.free(result);
    try strEq(styled.asStr(), result);
    var replacement = try api.TextLayout.init(allocator);
    defer replacement.deinit();
    var next = try api.TextMeasure.init(replacement, &styled.content, runs, base, px(10), px(16), 1, 0);
    defer next.deinit();
    try expect(next.reuseMeasurement(&key));
    const refs = try replacement.lineLayouts(allocator);
    defer api.TextLayout.freeLineLayouts(allocator, refs);
}

test "text: allocation failures release styled bytes, fallback families, measurements and retained references" {
    try t.checkAllAllocationFailures(a, faultInjection, .{});
}
