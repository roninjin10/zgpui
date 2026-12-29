//! Merge browser fallback clusters into a shaped line. Byte ranges refer to
//! source text, while replacement ranges refer to the original paint order.
const std = @import("std");
const A = std.mem.Allocator;
const f = @import("../font.zig");
const l = @import("../line_layout.zig");
const g = @import("../geometry.zig");
const classify = @import("canvas_fallback.zig").classifyCanvasFallback;
pub const Range = struct { start: usize, end: usize };
pub const GlyphSpan = struct {
    range: Range,
    position: g.Point(g.Pixels),
    end_x: g.Pixels,
    contiguous: bool = true,
    missing: bool = false,
    native_color: bool = true,
};
pub const Candidate = struct { source: Range, font_id: f.FontId, is_emoji: bool, color: bool, glyphs: ?GlyphSpan = null };
pub const Replacement = struct {
    glyph_range: Range,
    font_id: f.FontId,
    glyph: l.ShapedGlyph,
    width_delta: g.Pixels,
    pub fn less(_: void, x: Replacement, y: Replacement) bool {
        return x.glyph_range.start < y.glyph_range.start;
    }
};
pub fn collectCandidates(a: A, text: []const u8, runs: []const l.FontRun, line: *const l.LineLayout) !std.ArrayList(Candidate) {
    var out: std.ArrayList(Candidate) = .empty;
    errdefer out.deinit(a);
    var run: usize = 0;
    var end: usize = 0;
    var it = try f.GraphemeIterator.init(text);
    while (it.next()) |cluster| {
        const start = it.offset() - cluster.len;
        while (start >= end and run < runs.len) : (run += 1) end += runs[run].len;
        if (start >= end) break;
        const id = runs[run - 1].font_id;
        while (run < runs.len and id.eql(runs[run].font_id)) : (run += 1) end += runs[run].len;
        if (it.offset() > end) continue;
        const choice = classify(cluster) orelse continue;
        try out.append(a, .{ .source = .{ .start = start, .end = it.offset() }, .font_id = id, .is_emoji = choice.is_emoji, .color = choice.emoji_presentation });
    }
    if (out.items.len == 0) return out;
    var previous: ?*GlyphSpan = null;
    var ix: usize = 0;
    for (line.runs.items) |r| for (r.glyphs.items()) |glyph| {
        defer ix += 1;
        if (previous) |p| p.end_x = glyph.position.x;
        previous = null;
        var lo: usize = 0;
        var hi = out.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (out.items[mid].source.end <= glyph.index) lo = mid + 1 else hi = mid;
        }
        if (lo == out.items.len or out.items[lo].source.start > glyph.index) continue;
        const c = &out.items[lo];
        if (c.glyphs == null) c.glyphs = .{ .range = .{ .start = ix, .end = ix }, .position = glyph.position, .end_x = line.width };
        const span = &c.glyphs.?;
        span.contiguous = span.contiguous and span.range.end == ix;
        span.range.end = ix + 1;
        span.end_x = line.width;
        span.missing = span.missing or glyph.id.value == 0;
        span.native_color = span.native_color and glyph.is_emoji;
        previous = span;
    };
    return out;
}

/// Allocate only for split runs and scratch space. Validate every range
/// and reserve all capacity before changing any glyph in the caller's line.
pub fn applyReplacements(a: A, line: *l.LineLayout, edits: []const Replacement) !void {
    if (edits.len == 0) return;
    var total: usize = 0;
    for (line.runs.items) |run| total += run.glyphs.items().len;
    var last: usize = 0;
    for (edits) |edit| {
        const span = edit.glyph_range;
        if (span.start < last or span.start >= span.end or span.end > total) return error.InvalidGlyphRange;
        last = span.end;
    }
    const Segment = struct { run: usize, id: f.FontId, len: usize, buffer: l.ShapedGlyphs.Buffer = .empty };
    var parts: std.ArrayList(Segment) = .empty;
    defer {
        for (parts.items) |*part| part.buffer.deinit(a);
        parts.deinit(a);
    }
    var ix: usize = 0;
    var consumed: usize = 0;
    var next: usize = 0;
    for (line.runs.items, 0..) |run, ri| for (run.glyphs.items()) |_| {
        defer ix += 1;
        if (ix < consumed) continue;
        var id = run.font_id;
        if (next < edits.len and ix == edits[next].glyph_range.start) {
            id = edits[next].font_id;
            consumed = edits[next].glyph_range.end;
            next += 1;
        }
        if (parts.getLastOrNull()) |prev| {
            if (prev.run == ri and prev.id.eql(id)) {
                parts.items[parts.items.len - 1].len += 1;
                continue;
            }
        }
        try parts.append(a, .{ .run = ri, .id = id, .len = 1 });
    };
    const original_len = line.runs.items.len;
    try line.runs.ensureTotalCapacity(a, parts.items.len);
    // Allocate for pieces after each prefix. A fully consumed run's buffer
    // can supply a suffix without copying its old glyphs.
    var spare: usize = 0;
    var occupied: usize = 0;
    for (parts.items, 0..) |*part, pi| {
        if (pi == 0 or part.run != parts.items[pi - 1].run) continue;
        while (spare < original_len) {
            while (occupied < parts.items.len and parts.items[occupied].run < spare) occupied += 1;
            if (occupied == parts.items.len or parts.items[occupied].run != spare) break;
            spare += 1;
        }
        if (spare < original_len and line.runs.items[spare].glyphs.buffer.capacity >= part.len) {
            // Capacity is already sufficient, but defer the actual move
            // until every potentially failing allocation has succeeded.
            spare += 1;
        } else part.buffer = try .initCapacity(a, part.len);
    }
    spare = 0;
    occupied = 0;
    for (parts.items, 0..) |*part, pi| {
        if (pi == 0 or part.run != parts.items[pi - 1].run or part.buffer.capacity != 0) continue;
        while (true) : (spare += 1) {
            while (occupied < parts.items.len and parts.items[occupied].run < spare) occupied += 1;
            if (occupied == parts.items.len or parts.items[occupied].run != spare) break;
        }
        const data = &line.runs.items[spare].glyphs;
        part.buffer = data.buffer;
        part.buffer.clearRetainingCapacity();
        spare += 1;
    }
    ix = 0;
    consumed = 0;
    next = 0;
    var shift: f32 = 0;
    var cursor: usize = 0;
    for (line.runs.items, 0..) |*run, ri| {
        const data = run.glyphs.items();
        if (cursor == parts.items.len or parts.items[cursor].run != ri) {
            ix += data.len;
            const donated = ri < spare;
            if (!donated) run.deinit(a);
            continue;
        }
        parts.items[cursor].buffer = run.glyphs.intoVec();
        parts.items[cursor].buffer.items.len = 0;
        for (data) |source| {
            defer ix += 1;
            if (ix < consumed) continue;
            var glyph = source;
            var delta: f32 = 0;
            if (next < edits.len and edits[next].glyph_range.start == ix) {
                const edit = edits[next];
                glyph = edit.glyph;
                delta = edit.width_delta.value;
                consumed = edit.glyph_range.end;
                next += 1;
            }
            glyph.position.x.value += shift;
            shift += delta;
            const part = &parts.items[cursor];
            part.buffer.appendAssumeCapacity(glyph);
            if (part.buffer.items.len == part.len) cursor += 1;
        }
    }
    line.runs.clearRetainingCapacity();
    for (parts.items) |*part| {
        line.runs.appendAssumeCapacity(.{ .font_id = part.id, .glyphs = .fromVec(part.buffer) });
        part.buffer = .empty;
    }
    line.width.value += shift;
}

test "web: fallback spans cross paint-only boundaries and detect noncontiguous coverage" {
    const t = std.testing;
    const a = t.allocator;
    const text = "👩‍💻a中";
    var line = l.LineLayout{ .len = text.len, .width = g.px(9) };
    defer line.deinit(a);
    try line.runs.append(a, .{ .font_id = .init(1) });
    const buf = &line.runs.items[0].glyphs;
    for ([_]usize{ 12, 0, 11, 4 }, 0..) |index, i| try buf.push(a, .{ .index = index, .position = .init(g.px(@floatFromInt(i * 2)), .{}), .is_emoji = i == 1 });
    var candidates = try collectCandidates(a, text, &.{ .{ .font_id = .init(1), .len = 4 }, .{ .font_id = .init(1), .len = text.len - 4 } }, &line);
    defer candidates.deinit(a);
    try t.expectEqual(2, candidates.items.len);
    try t.expect(!candidates.items[0].glyphs.?.contiguous);
    try t.expectEqual(2, candidates.items[1].glyphs.?.end_x.value);
    try t.expect(candidates.items[1].glyphs.?.missing);
}
test "web: glyph stream replacements preserve split prefixes, reuse buffers and shift subsequent runs" {
    const t = std.testing;
    const a = t.allocator;
    for (0..8) |i| for (i + 1..9) |end| {
        var line = l.LineLayout{ .len = 8, .width = g.px(8) };
        defer line.deinit(a);
        for (0..2) |run| {
            try line.runs.append(a, .{ .font_id = .init(run) });
            for (0..4) |j| {
                const x = run * 4 + j;
                try line.runs.items[run].glyphs.push(a, .{ .index = x, .position = .init(g.px(@floatFromInt(x)), .{}) });
            }
        }
        const ptr = line.runs.items[0].glyphs.items().ptr;
        try applyReplacements(a, &line, &.{.{ .glyph_range = .{ .start = i, .end = end }, .font_id = .init(3), .glyph = .{ .index = i, .id = .init(1), .position = .init(g.px(@floatFromInt(i)), .{}) }, .width_delta = g.px(2) }});
        try t.expectEqual(ptr, line.runs.items[0].glyphs.items().ptr);
        try t.expectEqual(10, line.width.value);
        var ix: usize = 0;
        for (line.runs.items) |run| for (run.glyphs.items()) |glyph| {
            try t.expectEqual(ix, glyph.index);
            try t.expectEqual(@as(f32, @floatFromInt(ix + @as(usize, if (ix > i) 2 else 0))), glyph.position.x.value);
            ix = if (ix == i) end else ix + 1;
        };
        try t.expectEqual(8, ix);
    };
}

test "web: every small fallback stream agrees with a flat reference including empty runs" {
    const t = std.testing;
    const a = t.allocator;
    // Same 15 partitions x 256 edit plans as the upstream exhaustive test.
    for (0..5) |first| for (0..5 - first) |second| for (0..256) |choices| {
        const sizes = [_]usize{ first, 0, second, 4 - first - second };
        var line = l.LineLayout{ .len = 4, .width = g.px(20) };
        defer line.deinit(a);
        var fonts: [4]usize = undefined;
        var index: usize = 0;
        for (sizes, 0..) |n, ri| {
            try line.runs.append(a, .{ .font_id = .init(ri) });
            for (0..n) |_| {
                fonts[index] = ri;
                try line.runs.items[ri].glyphs.push(a, .{ .id = .init(@intCast(index)), .index = index, .position = .init(g.px(@floatFromInt(index * 5)), .{}) });
                index += 1;
            }
        }
        var plans: [4]Replacement = undefined;
        var count: usize = 0;
        for (0..4) |i| {
            const choice = (choices >> @intCast(i * 2)) & 3;
            if (choice == 0) continue;
            if (choice == 3) {
                if (count != 0 and plans[count - 1].glyph_range.end == i) plans[count - 1].glyph_range.end += 1;
                continue;
            }
            plans[count] = .{ .glyph_range = .{ .start = i, .end = i + 1 }, .font_id = .init(if (choice == 1) 0 else 9), .width_delta = g.px(if (choice == 1) 2 else -3), .glyph = .{ .id = .init(999), .index = i, .is_emoji = true, .position = .init(g.px(@floatFromInt(i * 5 + 1)), g.px(7)) } };
            count += 1;
        }
        const old = line.runs.items.ptr;
        try applyReplacements(a, &line, plans[0..count]);
        if (count == 0) {
            try t.expectEqual(old, line.runs.items.ptr);
            try t.expectEqual(4, line.runs.items.len);
        }
        var shift: f32 = 0;
        index = 0;
        var current: usize = 0;
        for (line.runs.items) |run| for (run.glyphs.items()) |glyph| {
            try t.expectEqual(index, glyph.index);
            const x: f32 = @floatFromInt(index * 5);
            if (current < count and plans[current].glyph_range.start == index) {
                const edit = plans[current];
                try t.expectEqual(edit.font_id, run.font_id);
                try t.expectEqual(999, glyph.id.value);
                try t.expectEqual(g.Point(g.Pixels).init(g.px(x + 1 + shift), g.px(7)), glyph.position);
                try t.expect(glyph.is_emoji);
                shift += edit.width_delta.value;
                index = edit.glyph_range.end;
                current += 1;
            } else {
                try t.expectEqual(fonts[index], run.font_id.value);
                try t.expectEqual(index, glyph.id.value);
                try t.expectEqual(x + shift, glyph.position.x.value);
                try t.expect(!glyph.is_emoji);
                index += 1;
            }
        };
        try t.expectEqual(4, index);
        try t.expectEqual(20 + shift, line.width.value);
    };
}
