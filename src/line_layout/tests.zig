const std = @import("std");
const l = @import("../line_layout.zig");
const g = @import("../geometry.zig");
const font = @import("../font.zig");
const t = std.testing;
const a = t.allocator;
const px = g.px;
const point = g.point;

fn glyph(x: f32, index: usize) l.ShapedGlyph {
    return .{ .position = point(px(x), px(0)), .index = index };
}

fn fixture(allocator: std.mem.Allocator, len: usize, indices: []const usize, advance: f32) !l.LineLayout {
    var result = l.LineLayout{ .len = len, .font_size = px(14), .ascent = px(10), .descent = px(2) };
    errdefer result.deinit(allocator);
    try result.runs.append(allocator, .{ .font_id = .init(7) });
    for (indices) |index| {
        try result.runs.items[0].glyphs.push(allocator, glyph(result.width.value, index));
        result.width.value += advance;
    }
    return result;
}

const Platform = struct {
    calls: usize = 0,
    pub fn layoutLine(self: *@This(), allocator: std.mem.Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
        self.calls += 1;
        var result = l.LineLayout{ .len = text.len, .font_size = size };
        errdefer result.deinit(allocator);
        var start: usize = 0;
        for (runs) |run| {
            try result.runs.append(allocator, .{ .font_id = run.font_id });
            const dest = &result.runs.items[result.runs.items.len - 1].glyphs;
            var iter = try font.GraphemeIterator.init(text[start..][0..run.len]);
            while (iter.next()) |group| {
                try dest.push(allocator, glyph(result.width.value, start + iter.offset() - group.len));
                result.width.value += 10;
            }
            start += run.len;
        }
        return result;
    }
};

test "layout word wrapping, placement and row metrics" {
    var line = try fixture(a, 7, &.{ 0, 1, 2, 3, 4, 5, 6 }, 10);
    defer line.deinit(a);
    var wrapped = try line.wrapped(a, "one two", px(40), null);
    defer wrapped.deinit(a);
    try t.expectEqual(2, wrapped.rowCount());
    try t.expectEqual(px(40), wrapped.contentWidth());
    try t.expectEqual(7, wrapped.len());
    try t.expectEqual(px(10), wrapped.ascent());
    try t.expectEqual(px(2), wrapped.descent());
    try t.expectEqual(px(14), wrapped.fontSize());
    try t.expectEqual(px(12), line.baselineOffset(px(16)));
    try t.expectEqual(1, wrapped.runs().len);
    try t.expectEqual(1, wrapped.wrapBoundaries().len);
    try t.expectEqual(g.size(px(40), px(32)), wrapped.size(px(16)));
    const breaks = try wrapped.sourceBreaks(a);
    defer a.free(breaks);
    try t.expectEqualSlices(usize, &.{4}, breaks);
    const placed = wrapped.placed(px(16), .center, px(100)).at(point(px(5), px(10)));
    try t.expectEqual(point(px(75), px(10)), placed.positionForIndex(4, .upstream).?);
    try t.expectEqual(point(px(40), px(26)), placed.positionForIndex(4, .downstream).?);
    try t.expectEqual(l.Hit{ .inside = 4 }, placed.indexForPosition(point(px(40), px(26))));
    try t.expectEqual(l.Hit{ .outside = 7 }, placed.closestIndexForPosition(point(px(70), px(26))));
    try t.expectEqual(l.Hit{ .outside = 0 }, wrapped.indexForPosition(point(px(-1), px(1)), px(16)));
    try t.expectEqual(l.Hit{ .inside = 1 }, wrapped.closestIndexForPosition(point(px(6), px(1)), px(16)));
    try t.expectEqual(point(px(40), px(0)), wrapped.positionForIndex(4, px(16)).?);
    try t.expectEqual(null, wrapped.positionForIndex(8, px(16)));
    var rows = placed.rows();
    try t.expectEqual(2, rows.len());
    try t.expectEqual(px(35), rows.next().?.origin.x);
}

test "successive layout lookups compare owned text and runs through mutation, frame eviction and generation changes" {
    var gen = std.atomic.Value(usize).init(0);
    var platform: Platform = .{};
    var cache = l.LineLayoutCache.init(a, &platform, &gen);
    defer cache.deinit();
    var bytes = "label".*;
    var runs = [_]l.FontRun{.{ .font_id = .init(1), .len = bytes.len }};
    const w = px(24);
    for (0..2) |_| {
        const line = try cache.layoutWrappedLine(&bytes, px(14), &runs, w, null);
        line.release();
    }
    try t.expectEqual(1, platform.calls);
    try t.expectEqual(2, cache.layoutIndex().wrapped_lines_index);
    bytes[0] = 'L';
    (try cache.layoutWrappedLine(&bytes, px(14), &runs, w, null)).release();
    try t.expectEqual(2, platform.calls);
    runs[0].font_id = .init(2);
    (try cache.layoutWrappedLine(&bytes, px(14), &runs, w, null)).release();
    try t.expectEqual(3, platform.calls);
    cache.finishFrame();
    cache.finishFrame();
    (try cache.layoutWrappedLine(&bytes, px(14), &runs, w, null)).release();
    try t.expectEqual(4, platform.calls);
    gen.store(1, .release);
    (try cache.layoutWrappedLine(&bytes, px(14), &runs, w, null)).release();
    try t.expectEqual(5, platform.calls);
}

test "layout lazy cache and generation" {
    var gen = std.atomic.Value(usize).init(0);
    var platform: Platform = .{};
    var cache = l.LineLayoutCache.init(a, &platform, &gen);
    defer cache.deinit();
    const text = "one café two three four";
    const runs = [_]l.FontRun{.{ .font_id = .init(1), .len = text.len }};
    const start = cache.layoutIndex();
    const unwrapped = try cache.layoutLine(text, px(14), &runs, null);
    defer unwrapped.release();
    const wide = try cache.layoutWrappedLine(text, px(14), &runs, px(1000), null);
    defer wide.release();
    try t.expectEqual(null, unwrapped.plan);
    const clamped = try cache.layoutWrappedLine(text, px(14), &runs, px(30), 1);
    defer clamped.release();
    try t.expectEqual(null, unwrapped.plan);
    const narrow = try cache.layoutWrappedLine(text, px(14), &runs, px(30), null);
    defer narrow.release();
    const plan = unwrapped.plan.?.ptr;
    try t.expect(narrow.line == unwrapped);
    try t.expect(narrow.layout.rowCount() > 1);
    const end = cache.layoutIndex();
    cache.finishFrame();
    try t.expectEqual(3, cache.lastFrameWrappedLineCount());
    try cache.reuseLayouts(start, end);
    cache.truncateLayouts(start);
    const again = try cache.layoutWrappedLine(text, px(14), &runs, px(70), null);
    defer again.release();
    try t.expect(again.line.plan.?.ptr == plan);
    try t.expect(again.layout.rowCount() < narrow.layout.rowCount());
    try t.expectEqual(1, platform.calls);
    gen.store(1, .release);
    try cache.reuseLayouts(start, end);
    try t.expectEqual(0, cache.layoutIndex().lines_index);
    const fresh = try cache.layoutWrappedLine(text, px(14), &runs, px(30), null);
    defer fresh.release();
    try t.expect(fresh.line != unwrapped);
    try t.expectEqual(2, platform.calls);
}

test "glyph order survives joins, translations, splits and buffer reuse" {
    const order = l.GlyphIndexOrder;
    for ([_][4]usize{ .{ 1, 1, 1, 1 }, .{ 0, 0, 2, 3 }, .{ 3, 1, 1, 0 }, .{ 1, 3, 0, 2 }, .{ 0, 2, 1, 0 } }, [_]order{ .constant, .ascending, .descending, .unordered, .unordered }) |indices, expected_order| {
        var source: [4]l.ShapedGlyph = undefined;
        for (&source, indices, 0..) |*item, index, i| item.* = glyph(@floatFromInt(i), index);
        for (0..source.len + 1) |join| {
            var left = try l.ShapedGlyphs.fromSlice(a, source[0..join]);
            defer left.deinit(a);
            var right = try l.ShapedGlyphs.withCapacity(a, source.len - join);
            defer right.deinit(a);
            for (source[join..]) |item| try right.push(a, item);
            try left.append(a, &right);
            try t.expectEqual(expected_order, left.order);
            try t.expectEqual(order.constant, right.order);
            try t.expectEqual(0, right.items().len);
            for (0..5) |split| {
                var halves = try left.splitAtIndex(a, split, px(10));
                defer for (&halves) |*half| half.deinit(a);
                halves[1].translate(split, px(10));
                for (&halves, 0..) |*half, side| {
                    const before = half.order;
                    half.* = l.ShapedGlyphs.fromVec(half.intoVec());
                    try t.expectEqual(before, half.order);
                    var count: usize = 0;
                    for (source) |item| {
                        if (@intFromBool(item.index >= split) != side) continue;
                        try t.expectEqual(item, half.items()[count]);
                        count += 1;
                    }
                    try t.expectEqual(count, half.items().len);
                }
            }
        }
    }
}

test "logical split rebases and compacts mixed-direction visual positions" {
    for ([_][4]usize{ .{ 0, 1, 2, 3 }, .{ 3, 2, 1, 0 }, .{ 1, 3, 0, 2 }, .{ 0, 3, 2, 1 } }) |indices| {
        var line = try fixture(a, 4, &indices, 10);
        defer line.deinit(a);
        for (0..5) |split| {
            var halves = try line.splitAt(a, split);
            defer for (&halves) |*half| half.deinit(a);
            for (&halves, 0..) |*half, side| {
                try t.expectEqual(if (side == 0) split else 4 - split, half.len);
                try t.expectEqual(px(@as(f32, @floatFromInt(half.len)) * 10), half.width);
                try t.expectEqual(line.font_size, half.font_size);
                if (half.len == 0) continue;
                var i: usize = 0;
                for (indices) |index| {
                    if (@intFromBool(index >= split) != side) continue;
                    const item = half.runs.items[0].glyphs.items()[i];
                    try t.expectEqual(if (side == 0) index else index - split, item.index);
                    try t.expectEqual(px(@as(f32, @floatFromInt(i)) * 10), item.position.x);
                    i += 1;
                }
            }
        }
        try t.expectError(error.InvalidBoundary, line.splitAt(a, 5));
    }
}

test "RTL and mixed-direction source lookup, logical breaks and visual hit testing" {
    const Case = struct { []const u8, [7]usize, []const usize, []const usize };
    for ([_]Case{
        .{ "אבג דהו", .{ 11, 9, 7, 6, 4, 2, 0 }, &.{4}, &.{6} },
        .{ "a אבג b", .{ 0, 1, 6, 4, 2, 8, 9 }, &.{ 2, 6 }, &.{ 2, 9 } },
    }) |case| {
        var line = try fixture(a, case[0].len, &case[1], 10);
        defer line.deinit(a);
        try t.expect(!line.isByteOrdered());
        var wrapped = try line.wrapped(a, case[0], px(40), null);
        defer wrapped.deinit(a);
        try t.expectEqual(case[2].len, wrapped.wrap_boundaries.len);
        for (wrapped.wrap_boundaries, case[2]) |b, i| try t.expectEqual(i, b.glyph_ix);
        const logical = try wrapped.sourceBreaks(a);
        defer a.free(logical);
        try t.expectEqualSlices(usize, case[3], logical);
        for (case[1], 0..) |ix, i| {
            try t.expectEqual(px(@as(f32, @floatFromInt(i)) * 10), line.xForIndex(ix));
            try t.expectEqual(font.FontId.init(7), line.fontIdForIndex(ix).?);
            const placed = wrapped.placed(px(17), .right, px(100));
            const pos = placed.positionForIndex(ix, .downstream).?;
            try t.expectEqual(ix, placed.indexForPosition(pos).inside);
        }
        try t.expectEqual(null, line.fontIdForIndex(line.len));
    }
}

test "indivisible shaping clusters, graphemes and ligatures in either direction" {
    for ([_][3]usize{ .{ 0, 2, 4 }, .{ 4, 2, 0 } }) |indices| {
        const text = "fi\u{301}x";
        var line = try fixture(a, text.len, &indices, 10);
        defer line.deinit(a);
        var wrapped = try line.wrapped(a, text, px(1), null);
        defer wrapped.deinit(a);
        const logical = try wrapped.sourceBreaks(a);
        defer a.free(logical);
        try t.expectEqualSlices(usize, &.{4}, logical);
        try t.expectEqual(2, wrapped.rowCount());
    }
    const Case = struct { []const u8, []const usize, f32, usize };
    for ([_]Case{
        .{ "你好", &.{ 0, 0, 3, 3 }, 15, 2 },
        .{ "a", &.{ 0, 0 }, 10, 0 },
        .{ "x a-bcde", &.{ 0, 1, 2, 5, 6, 7 }, 60, 2 },
        .{ "👩‍💻x", &.{ 0, 4, 7, 11 }, 1, 3 },
        .{ "🇯🇵a", &.{ 0, 4, 8 }, 0, 2 },
    }) |case| {
        var line = try fixture(a, case[0].len, case[1], if (case[2] == 15) 5 else 10);
        defer line.deinit(a);
        if (case[2] == 60) {
            for (line.runs.items[0].glyphs.buffer.items) |*item| item.position.x = px(@as(f32, @floatFromInt(item.index)) * 10);
            line.width = px(80);
        }
        var wrapped = try line.wrapped(a, case[0], px(case[2]), null);
        defer wrapped.deinit(a);
        if (case[3] == 0) try t.expectEqual(1, wrapped.rowCount()) else try t.expectEqual(case[3], wrapped.wrap_boundaries[0].glyph_ix);
    }
}

test "caret ties, duplicated cluster indices and visual fragments across fonts" {
    var line = try fixture(a, 6, &.{ 0, 0 }, 10);
    defer line.deinit(a);
    try line.runs.append(a, .{ .font_id = .init(8) });
    try line.runs.append(a, .{ .font_id = .init(9), .glyphs = try l.ShapedGlyphs.fromSlice(a, &.{ glyph(20, 3), glyph(30, 4), glyph(40, 5) }) });
    line.width = px(50);
    try t.expectEqual(0, line.closestIndexForX(px(10)));
    try t.expectEqual(3, line.closestIndexForX(px(11)));
    try t.expectEqual(5, line.closestIndexForX(px(45)));
    try t.expectEqual(6, line.closestIndexForX(px(46)));
    try t.expectEqual(3, line.indexForX(px(20)).?);
    try t.expectEqual(null, line.indexForX(px(50)));
    try t.expectEqual(px(20), line.xForIndex(2));
    try t.expectEqual(font.FontId.init(9), line.fontIdForIndex(1).?);
    var wrapped = try line.wrapped(a, "a\u{301}bcd", px(30), null);
    defer wrapped.deinit(a);
    var runs = wrapped.row(0).runs();
    try t.expectEqual(2, runs.next().?.glyphs.len);
    try t.expectEqual(1, runs.nextBack().?.glyphs.len);
    try t.expectEqual(null, runs.next());
    try t.expectEqual(point(px(30), px(0)), wrapped.positionForIndex(4, px(16)).?);
    try t.expectEqual(point(px(0), px(16)), wrapped.placed(px(16), .left, px(30)).positionForIndex(4, .downstream).?);
}

test "fractional row edges and zero-advance glyph drift use half-open positions" {
    var line = try fixture(a, 12, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 }, 10);
    defer line.deinit(a);
    var wrapped = try line.wrapped(a, "aaaaaaaaaaaa", px(10), null);
    defer wrapped.deinit(a);
    for (100..201) |tenths| {
        const height = px(@as(f32, @floatFromInt(tenths)) / 10);
        for (1..13) |row| {
            const edge = height.value * @as(f32, @floatFromInt(row));
            const before: f32 = @bitCast(@as(u32, @bitCast(edge)) - 1);
            try t.expectEqual(row - 1, wrapped.indexForPosition(point(px(1), px(before)), height).inside);
            const hit = wrapped.indexForPosition(point(px(1), px(edge)), height);
            try t.expectEqual(row, hit.index());
            try t.expectEqual(row == 12, hit == .outside);
        }
    }
    try t.expectEqual(0, wrapped.indexForPosition(point(px(1), px(-1)), px(16)).outside);
    var drift = try fixture(a, 6, &.{ 0, 1, 2, 3 }, 10);
    defer drift.deinit(a);
    drift.width = px(30);
    drift.runs.items[0].glyphs.buffer.items[3].position.x = px(@bitCast(@as(u32, @bitCast(@as(f32, 30))) + 1));
    const zero = l.WrappedLineLayout{ .unwrapped_layout = &drift, .wrap_boundaries = &.{ .{ .glyph_ix = 2 }, .{ .glyph_ix = 3 } }, .wrap_width = px(10) };
    for ([_]font.TextAlign{ .left, .center, .right }, [_]f32{ 10, 15, 20 }) |alignment, end| {
        const placed = zero.placed(px(20), alignment, px(20));
        const edge = point(px(end), px(20));
        try t.expectEqual(3, placed.indexForPosition(edge).outside);
        try t.expectEqual(edge, placed.positionForIndex(3, .upstream).?);
        try t.expectEqual(placed.positionForIndex(3, .downstream), placed.positionForIndex(6, .upstream));
    }
}

test "empty and oversized rows and repeated emergency wrapping with clamping" {
    var empty: l.LineLayout = .{};
    var one = try empty.wrapped(a, "", px(0), null);
    defer one.deinit(a);
    try t.expectEqual(1, one.rowCount());
    try t.expectEqual(px(0), one.contentWidth());
    try t.expectEqual(point(px(0), px(0)), one.positionForIndex(0, px(16)).?);
    var line = try fixture(a, 4, &.{ 0, 1, 2, 3 }, 1);
    defer line.deinit(a);
    line.width = px(6);
    for ([_]?usize{ null, 2, 1, 0 }, [_]usize{ 2, 1, 0, 0 }) |limit, count| {
        var wrapped = try line.wrapped(a, "a aa", px(3), limit);
        defer wrapped.deinit(a);
        try t.expectEqual(count, wrapped.wrap_boundaries.len);
        for (wrapped.wrap_boundaries, 0..) |b, i| try t.expectEqual(i + 2, b.glyph_ix);
        if (count == 0) try t.expectEqual(px(6), wrapped.contentWidth());
        try t.expectEqual(px(3), wrapped.width());
    }
}

test "forced-width marks track their base even across run boundaries" {
    var line = try fixture(a, 5, &.{ 0, 1 }, 0);
    defer line.deinit(a);
    line.runs.items[0].glyphs.buffer.items[0].position.x = px(0.5);
    line.runs.items[0].glyphs.buffer.items[1].position.x = px(0.5);
    try line.runs.append(a, .{ .font_id = .init(2), .glyphs = try l.ShapedGlyphs.fromSlice(a, &.{ glyph(0.75, 2), glyph(10.2, 3), glyph(19.8, 4) }) });
    var copy = try line.clone(a);
    defer copy.deinit(a);
    copy.applyForceWidth(px(8));
    for ([_]f32{ 0.5, 0.5, 0.75, 8, 16 }, 0..) |expected, index| try t.expectEqual(px(expected), copy.xForIndex(index));
    try t.expectEqual(px(10.2), line.xForIndex(3));
}

test "replay keeps duplicate uses outside the original insertion range until the next idle frame" {
    var gen = std.atomic.Value(usize).init(0);
    var p: Platform = .{};
    var cache = l.LineLayoutCache.init(a, &p, &gen);
    defer cache.deinit();
    const text = "abcdefgh";
    const runs = [_]l.FontRun{.{ .font_id = .init(1), .len = text.len }};
    for ([_]bool{ false, true }) |retry| {
        const checkpoint = cache.layoutIndex();
        (try cache.layoutLine(text, px(14), &runs, px(6))).release();
        (try cache.layoutWrappedLine(text, px(14), &runs, px(24), null)).release();
        if (retry) cache.truncateLayouts(checkpoint);
        const start = cache.layoutIndex();
        (try cache.layoutLine(text, px(14), &runs, px(6))).release();
        (try cache.layoutWrappedLine(text, px(14), &runs, px(24), null)).release();
        const end = cache.layoutIndex();
        cache.finishFrame();
        try cache.reuseLayouts(start, end);
        try t.expectError(error.InvalidLayoutRange, cache.reuseLayouts(end, start));
        cache.finishFrame();
        try t.expectEqual(2, cache.lines.entries.count());
        try t.expectEqual(1, cache.wrapped_lines.entries.count());
        cache.finishFrame();
        try t.expectEqual(0, cache.lines.entries.count());
        try t.expectEqual(0, cache.wrapped_lines.entries.count());
    }
}

test "cache owns transient inputs, keeps live identities and distinguishes line limits and fonts" {
    var gen = std.atomic.Value(usize).init(0);
    var p: Platform = .{};
    var cache = l.LineLayoutCache.init(a, &p, &gen);
    var bytes = "abc".*;
    var runs = [_]l.FontRun{.{ .len = 3, .font_id = .init(1) }};
    const held = try cache.layoutWrappedLine(&bytes, px(14), &runs, px(-0.0), null);
    defer held.release();
    bytes[0] = 'z';
    runs[0].font_id = .init(2);
    const other = try cache.layoutWrappedLine("abc", px(14), &runs, px(0), null);
    try t.expect(held != other);
    other.release();
    for (0..3) |_| cache.finishFrame();
    try t.expectEqual(1, cache.lines.entries.count());
    try t.expectEqual(1, cache.wrapped_lines.entries.count());
    runs[0].font_id = .init(1);
    const hit = try cache.layoutWrappedLine("abc", px(14), &runs, px(0), null);
    try t.expect(hit == held);
    hit.release();
    const limited = try cache.layoutWrappedLine("abc", px(14), &runs, px(0), 1);
    try t.expect(limited != held and limited.line == held.line);
    try t.expectEqual(1, limited.layout.rowCount());
    try t.expectEqual(3, held.layout.rowCount());
    limited.release();
    const different_size = try cache.layoutLine("abc", px(16), &runs, null);
    try t.expect(different_size != held.line);
    different_size.release();
    cache.deinit();
    try t.expectEqualStrings("abc", held.line.text);
    try t.expectEqual(font.FontId.init(1), held.line.runs[0].font_id);
    try t.expectEqual(3, held.layout.rowCount());
}

test "frame buffers shrink after a burst of unique layouts" {
    var gen = std.atomic.Value(usize).init(0);
    var p: Platform = .{};
    var cache = l.LineLayoutCache.init(a, &p, &gen);
    defer cache.deinit();
    const runs = [_]l.FontRun{.{ .font_id = .init(1), .len = 4 }};
    for ([_]usize{ 2048, 32, 32, 32 }) |count| {
        for (0..count) |i| {
            var buf: [4]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{d:0>4}", .{i});
            (try cache.layoutWrappedLine(text, px(14), &runs, px(24), null)).release();
        }
        cache.finishFrame();
    }
    inline for (.{ &cache.lines, &cache.wrapped_lines }) |store| {
        try t.expectEqual(32, store.entries.count());
        try t.expect(store.entries.capacity() <= 1024);
        try t.expect(store.previous.capacity <= 1024 and store.current.capacity <= 1024);
    }
}

test "generated word advances match greedy preferred and emergency boundaries" {
    var generator = std.Random.DefaultPrng.init(0xd2b1f7);
    const rng = generator.random();
    var scratch: l.WrapScratch = .{};
    defer scratch.deinit(a);
    for (0..128) |_| {
        var text: [32]u8 = undefined;
        var steps: [32]u8 = undefined;
        var line = l.LineLayout{ .len = text.len };
        defer line.deinit(a);
        try line.runs.append(a, .{ .font_id = .init(1) });
        for (0..text.len) |i| {
            const space = i > 0 and i + 1 < text.len and text[i - 1] != ' ' and rng.uintLessThan(u8, 5) == 0;
            text[i] = if (space) ' ' else 'a';
            steps[i] = if (space) 1 else rng.uintLessThan(u8, 12) + 1;
            try line.runs.items[0].glyphs.push(a, glyph(line.width.value, i));
            line.width.value += @floatFromInt(steps[i]);
        }
        const plan = try line.wrapPlan(a, &text, &scratch);
        defer a.free(plan);
        for ([_]usize{ 1, 5, 12, 23, 46 }) |width| {
            const actual = try line.wrap(a, plan, px(@floatFromInt(width)), null);
            defer a.free(actual);
            var start: usize = 0;
            var i: usize = 0;
            while (start < text.len) {
                var fits = start;
                var used: usize = 0;
                while (fits < text.len and used + steps[fits] <= width) : (fits += 1) used += steps[fits];
                fits = @max(start + 1, fits);
                if (fits == text.len) break;
                var split = fits;
                while (split > start and text[split - 1] != ' ') split -= 1;
                if (split == start) split = fits;
                try t.expect(i < actual.len);
                try t.expectEqual(split, actual[i].glyph_ix);
                start = split;
                i += 1;
            }
            try t.expectEqual(i, actual.len);
        }
    }
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var gen = std.atomic.Value(usize).init(0);
    var p: Platform = .{};
    var cache = l.LineLayoutCache.init(allocator, &p, &gen);
    defer cache.deinit();
    const text = "one café two";
    const runs = [_]l.FontRun{ .{ .font_id = .init(1), .len = 4 }, .{ .font_id = .init(2), .len = text.len - 4 } };
    const start = cache.layoutIndex();
    const wrapped = try cache.layoutWrappedLine(text, px(14), &runs, px(24), null);
    defer wrapped.release();
    const end = cache.layoutIndex();
    cache.finishFrame();
    try cache.reuseLayouts(start, end);
    var halves = try wrapped.line.layout.splitAt(allocator, 6);
    defer for (&halves) |*half| half.deinit(allocator);
    var copy = try wrapped.line.layout.clone(allocator);
    defer copy.deinit(allocator);
}

test "partial cache, wrap, split and clone allocations are released" {
    try t.checkAllAllocationFailures(a, allocationExercise, .{});
}

test "invalid shaping indices and inconsistent text sizes fail safely" {
    var line = try fixture(a, 2, &.{1}, 10);
    defer line.deinit(a);
    var scratch: l.WrapScratch = .{};
    defer scratch.deinit(a);
    try t.expectError(error.InvalidTextLength, line.wrapPlan(a, "a", &scratch));
    try t.expectError(error.InvalidGlyphIndex, line.wrapPlan(a, "é", &scratch));
    try t.expectError(error.InvalidUtf8, line.wrapPlan(a, "\xffa", &scratch));
}

test "caret partition hints match a linear walk for variable rows, affinities and byte gaps" {
    var rng = std.Random.DefaultPrng.init(0x0aba_5e2d);
    const random = rng.random();
    var indices: [520]usize = undefined;
    var boundaries: [15]l.WrapBoundary = undefined;
    for (0..48) |trial| {
        var byte: usize = trial % 3;
        for (&indices, 0..) |*index, i| {
            index.* = byte;
            byte += if (trial % 2 == 0 or i % 4 == 3) 1 else random.uintLessThan(usize, 4);
        }
        var line = try fixture(a, byte + 1, &indices, 6.75);
        defer line.deinit(a);
        var stop: usize = 0;
        for (&boundaries) |*edge| {
            stop += if (trial % 3 == 0) 26 else random.intRangeAtMost(usize, 10, 30);
            // Skip any additional members of this byte's cluster.
            while (indices[stop] == indices[stop - 1]) stop += 1;
            edge.* = .{ .glyph_ix = stop };
        }
        const placed = l.PlacedLine.init(&line, &boundaries, px(11.25), .left, px(180)).at(point(px(-5.25), px(1)));
        var ix: usize = 0;
        for (0..line.len + 1) |want| {
            while (ix < indices.len and indices[ix] < want) ix += 1;
            for ([_]l.WrapAffinity{ .upstream, .downstream }) |affinity| {
                var row: usize = 0;
                for (boundaries) |edge| {
                    if (edge.glyph_ix > ix or (edge.glyph_ix == ix and affinity == .upstream)) break;
                    row += 1;
                }
                const start = if (row == 0) 0 else boundaries[row - 1].glyph_ix;
                const x = -5.25 + 6.75 * @as(f32, @floatFromInt(ix - start));
                const y = 1 + 11.25 * @as(f32, @floatFromInt(row));
                try t.expectEqual(point(px(x), px(y)), placed.positionForIndex(want, affinity).?);
            }
        }
    }
}

test "binary-searched row hit testing matches linear scan across duplicate clusters, ties, multi-run and RTL" {
    const Linear = struct {
        fn indexForX(row: l.PlacedRow, x: g.Pixels) usize {
            var fragments = row.row.runs();
            while (fragments.nextBack()) |run| {
                var i = run.glyphs.len;
                while (i > 0) {
                    i -= 1;
                    if (row.glyphX(&run.glyphs[i]).value <= x.value) return run.glyphs[i].index;
                }
            }
            return if (row.row.start) |at| row.row.line.glyph(at).index else 0;
        }
        fn closestIndexForX(row: l.PlacedRow, x: g.Pixels) usize {
            var previous: ?usize = null;
            var previous_x: f32 = 0;
            var fragments = row.row.runs();
            while (fragments.next()) |run| {
                for (run.glyphs) |*item| {
                    const next_x = row.glyphX(item).value;
                    if (previous) |ix| {
                        if (ix == item.index) continue;
                        if (next_x >= x.value) return if (next_x - x.value < x.value - previous_x) item.index else ix;
                    }
                    previous = item.index;
                    previous_x = next_x;
                }
            }
            if (previous) |ix| {
                if (row.endX().value - x.value >= x.value - previous_x) return ix;
            }
            return row.row.endIndex();
        }
    };
    var prng = std.Random.DefaultPrng.init(0x7e57_b5ea);
    const rng = prng.random();
    for (0..128) |trial| {
        var line = l.LineLayout{ .len = 256, .font_size = px(14), .ascent = px(10), .descent = px(2) };
        defer line.deinit(a);
        const run_count = rng.intRangeAtMost(usize, 1, 3);
        var x_pos: f32 = 0;
        var byte_ix: usize = 0;
        for (0..run_count) |ri| {
            try line.runs.append(a, .{ .font_id = .init(ri + 1) });
            const dest = &line.runs.items[ri].glyphs;
            const n = rng.intRangeAtMost(usize, 1, 96);
            for (0..n) |gi| {
                // Mix duplicate cluster indices (including across run boundaries),
                // tied x positions, occasional combining-mark negative offsets, and RTL.
                const dup = rng.uintLessThan(u8, 4) == 0;
                if (!dup and (ri != 0 or gi != 0)) byte_ix += rng.intRangeAtMost(usize, 1, 3);
                const idx = if (trial % 4 == 3) 255 -| byte_ix else @min(byte_ix, 255);
                const step: f32 = if (trial % 5 == 4 and gi == 5) -1.5 else @floatFromInt(rng.uintLessThan(u8, 12));
                x_pos += step;
                try dest.push(a, glyph(x_pos, idx));
            }
        }
        line.width = px(@max(0, x_pos + 8));
        // Verify O(1) fits agrees with full scan.
        for ([_]f32{ -1, 0, x_pos - 0.5, x_pos, line.width.value, line.width.value + 10 }) |w| {
            var expected_fits = line.width.value <= w;
            if (expected_fits) {
                outer: for (line.runs.items) |*run| {
                    for (run.glyphs.items()) |item| {
                        if (!(item.position.x.value <= w)) {
                            expected_fits = false;
                            break :outer;
                        }
                    }
                }
            }
            try t.expectEqual(expected_fits, line.fits(px(w)));
        }
        const row = l.PlacedRow.unwrapped(&line, point(px(12.5), px(4)));
        for ([_]f32{ -10, 0, 12.5, 13, 25.5, 100, x_pos + 12.5, x_pos + 16.5, x_pos + 30, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |qx| {
            try t.expectEqual(Linear.indexForX(row, px(qx)), row.indexForX(px(qx)));
            try t.expectEqual(Linear.closestIndexForX(row, px(qx)), row.closestIndexForX(px(qx)));
        }
        for (0..64) |_| {
            const qx = rng.float(f32) * (line.width.value + 30) - 5;
            try t.expectEqual(Linear.indexForX(row, px(qx)), row.indexForX(px(qx)));
            try t.expectEqual(Linear.closestIndexForX(row, px(qx)), row.closestIndexForX(px(qx)));
        }
    }
}

test "single-fragment hit and nearest caret agree with a forced linear walk at wrapped paint coordinates" {
    const Check = struct {
        fn at(fast: l.PlacedLine, slow: l.PlacedLine, wrapped: l.WrappedLineLayout, pos: g.Point(g.Pixels)) !void {
            const hit = slow.indexForPosition(pos);
            const closest = slow.closestIndexForPosition(pos);
            try t.expectEqual(hit, fast.indexForPosition(pos));
            try t.expectEqual(closest, fast.closestIndexForPosition(pos));
            if (fast.alignment == .left) {
                try t.expectEqual(hit, wrapped.indexForPosition(pos, fast.line_height));
                try t.expectEqual(closest, wrapped.closestIndexForPosition(pos, fast.line_height));
            }
        }
    };
    // Lengths either side of the ordered search threshold, a row spanning
    // the run boundary, and a trailing fragment ending at the line edge.
    const boundaries = [_]l.WrapBoundary{
        .{ .glyph_ix = 15 },              .{ .glyph_ix = 31 },
        .{ .glyph_ix = 48 },              .{ .run_ix = 1, .glyph_ix = 8 },
        .{ .run_ix = 1, .glyph_ix = 30 }, .{ .run_ix = 1, .glyph_ix = 47 },
    };
    var generator = std.Random.DefaultPrng.init(0xba55_8e71);
    const rng = generator.random();
    for (0..16) |trial| {
        var line = l.LineLayout{ .len = 512, .font_size = px(13), .ascent = px(9), .descent = px(3) };
        defer line.deinit(a);
        var x: f32 = if (trial % 2 == 0) 0 else 1.375;
        for (0..2) |ri| {
            try line.runs.append(a, .{ .font_id = .init(ri + 1) });
            const dest = &line.runs.items[ri].glyphs;
            for (0..64) |gi| {
                const i = ri * 64 + gi;
                const index = switch (trial % 4) {
                    0 => i * 2,
                    1 => 511 - (i / 5) * 3,
                    2 => (i / 3) % 5,
                    else => 7,
                };
                try dest.push(a, glyph(x, index));
                x += switch (trial / 4) {
                    0 => 6.75,
                    1 => if (gi % 4 == 0) 17.25 else @as(f32, 0),
                    2 => if (gi % 3 == 0) 0 else rng.float(f32) * 11,
                    else => rng.float(f32) * 7.625,
                };
            }
        }
        line.width = px(x + 7.5);
        var linear = try line.clone(a);
        defer linear.deinit(a);
        // Borrowing mutable positions invalidates the ordering hint without
        // changing a single coordinate. Both reference lookups scan by glyph.
        for (linear.runs.items) |*run| _ = run.glyphs.positionsMut();
        const wrapped = l.WrappedLineLayout{ .unwrapped_layout = &line, .wrap_boundaries = &boundaries, .wrap_width = px(187) };
        const height = px(13.25);
        for ([_]font.TextAlign{ .left, .center, .right }) |alignment| {
            const origin = switch (alignment) {
                .left => point(px(0), px(0)),
                .center => point(px(-11.75), px(4.125)),
                .right => point(px(0x1p24), px(-3.5)),
            };
            const fast = wrapped.placed(height, alignment, px(187)).at(origin);
            const slow = l.PlacedLine.init(&linear, &boundaries, height, alignment, px(187)).at(origin);
            var rows = fast.rows();
            while (rows.next()) |row| {
                const y = row.origin.y;
                for ([_]f32{ row.origin.x.value - 1, row.origin.x.value, row.endX().value - 0.125, row.endX().value, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |qx| {
                    try Check.at(fast, slow, wrapped, point(px(qx), y));
                }
                var fragments = row.row.runs();
                while (fragments.next()) |run| {
                    for (run.glyphs) |*item| {
                        const start = row.glyphX(item).value;
                        for ([_]f32{ -0.125, 0, 0.125, 3.375 }) |delta| {
                            try Check.at(fast, slow, wrapped, point(px(start + delta), y));
                        }
                    }
                }
            }
        }
    }
}
