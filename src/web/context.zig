//! Browser text layout. One DOM range query pass per line gives us caret
//! positions after browser shaping and bidi resolution. Atlas masks retain
//! a bounded span of context so kerning, joining and ligatures survive paint.
const std = @import("std");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const classify = @import("canvas_fallback.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const px = g.px;

/// In/out records for op 38. The first half is supplied by Zig. The host
/// returns the second half in CSS pixels, relative to the left of the line.
pub const Cell = extern struct { end_utf16: u32, face: u32, left: f32 = 0, right: f32 = 0 };
const Face = struct { font: f.FontId, color: bool };
pub const replacement = "\u{fffd}";
const Cluster = struct { start: usize, end: usize, isolate: bool, missing: bool, word: usize = 0 };
const Word = struct { start: usize, end: usize, left: f32, right: f32, rtl: bool };
const max_word = 64;
fn fraction(x: f32, word: Word) u16 {
    return @intFromFloat(@round(65535 * std.math.clamp((x - word.left) / (word.right - word.left), 0, 1)));
}
fn before(cells: []const Cell, x: usize, y: usize) bool {
    return if (cells[x].left == cells[y].left) x < y else cells[x].left < cells[y].left;
}
/// Bound both the retained text and the cost of re-shaping it for each mask.
/// A direction change or a nonadjacent visual cell starts a fresh context.
fn partition(a: A, clusters: []Cluster, cells: []const Cell) ![]Word {
    var words: std.ArrayList(Word) = .empty;
    errdefer words.deinit(a);
    const overlap = 4;
    var i: usize = 0;
    while (i < clusters.len) {
        var j = i + 1;
        var dir: std.math.Order = .eq;
        if (!clusters[i].isolate) {
            var left = cells[i].left;
            var right = cells[i].right;
            while (j < clusters.len and !clusters[j].isolate and cells[j].face == cells[i].face) : (j += 1) {
                const cell = cells[j];
                const next = std.math.order(cell.left, cells[j - 1].left);
                if (next != .eq and dir != .eq and dir != next) break;
                if (cell.left > right + 0.5 or cell.right < left - 0.5) break;
                if (next != .eq) dir = next;
                left = @min(left, cell.left);
                right = @max(right, cell.right);
            }
        }

        // Keep the joining form of both letters that straddle a long-run
        // boundary. The context overlaps, but each output cell has one owner.
        var start = i;
        while (start < j) {
            const first = @max(i, start -| overlap);
            const limit = @min(j, first +| max_word);
            const end = if (limit == j) j else limit - overlap;
            var left = cells[first].left;
            var right = cells[first].right;
            for (cells[first..limit]) |cell| {
                left = @min(left, cell.left);
                right = @max(right, cell.right);
            }
            for (clusters[start..end]) |*cluster| cluster.word = words.items.len;
            try words.append(a, .{ .start = clusters[first].start, .end = clusters[limit - 1].end, .left = left, .right = right, .rtl = dir == .lt });
            start = end;
        }
        i = j;
    }
    return words.toOwnedSlice(a);
}
pub fn layout(system: anytype, a: A, text: Str, size: g.Pixels, fonts: []const l.FontRun) !l.LineLayout {
    if (!(size.value > 0) or !std.math.isFinite(size.value)) return error.InvalidFontSize;
    var total: usize = 0;
    for (fonts) |run| {
        if (run.len > text.len - total) return error.InvalidFontRuns;
        total += run.len;
        if (total < text.len and text[total] & 0xc0 == 0x80) return error.InvalidFontRuns;
    }
    if (total != text.len) return error.InvalidFontRuns;
    var line = l.LineLayout{ .font_size = size, .len = text.len };
    errdefer line.deinit(a);
    if (text.len == 0) return line;
    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(a);
    var faces: std.AutoArrayHashMapUnmanaged(Face, void) = .empty;
    defer faces.deinit(a);
    var cells: std.ArrayList(Cell) = .empty;
    defer cells.deinit(a);
    var clusters: std.ArrayList(Cluster) = .empty;
    defer clusters.deinit(a);
    var next: usize = 0;
    var end: usize = 0;
    // Only allocate alternative DOM text when a registered face is
    // missing a whole grapheme. The source offsets stay in the original
    // UTF-8 text, even if its replacement takes fewer UTF-16 code units.
    var display: std.ArrayList(u8) = .empty;
    defer display.deinit(a);
    var utf16: u32 = 0;
    var it = try f.GraphemeIterator.init(text);
    while (it.next()) |cluster| {
        const start = it.offset() - cluster.len;
        while (end <= start) : (next += 1) end += fonts[next].len;
        const eligible = classify.classifyCanvasFallback(cluster);
        const selected = try system.resolveCluster(fonts[next - 1].font_id, cluster, if (it.offset() <= end) eligible else null);
        const face = Face{ .font = selected.font, .color = selected.color };
        const slot = try faces.getOrPut(a, face);
        if (!slot.found_existing) {
            const name = try system.css(face.font, size.value, face.color);
            defer system.allocator.free(name);
            if (css.items.len != 0) try css.append(a, '\n');
            try css.appendSlice(a, name);
            const metrics = try system.fontMetrics(face.font);
            line.ascent = line.ascent.max(metrics.ascentPx(size));
            line.descent = line.descent.max(px(-metrics.descentPx(size).value));
        }
        const shown = if (selected.missing) replacement else cluster;
        if (selected.missing and display.items.len == 0) try display.appendSlice(a, text[0..start]);
        if (selected.missing or display.items.len != 0) try display.appendSlice(a, shown);
        utf16 = std.math.add(u32, utf16, @intCast(try std.unicode.calcUtf16LeLen(shown))) catch return error.LineTooLong;
        try cells.append(a, .{ .end_utf16 = utf16, .face = @intCast(slot.index) });
        try clusters.append(a, .{ .start = start, .end = it.offset(), .missing = selected.missing, .isolate = selected.missing or face.color or eligible != null or cluster[0] <= 32 });
    }
    // Embedders with a Canvas-only host may have no DOM. In that case each
    // grapheme is still measured and rendered intact, including ZWJ sequences.
    const shaped = cells.items.len > 1 and system.host.call(.shape, .{ .text = if (display.items.len != 0) display.items else text, .data = css.items, .out = std.mem.sliceAsBytes(cells.items) }) > 0;
    const order = try a.alloc(usize, cells.items.len);
    defer a.free(order);
    var visual = true;
    for (cells.items, clusters.items, 0..) |*cell, *cluster, i| {
        if (cell.face >= faces.count()) return error.InvalidFontMetrics;
        const face = faces.keys()[cell.face];
        if (!shaped) {
            const glyph = if (cluster.missing) f.GlyphId.init(0) else try system.glyphs.getOrInsert(system.allocator, face.font, text[cluster.start..cluster.end], face.color);
            cell.left = line.width.value;
            cell.right = cell.left + (try system.measure(face.font, glyph, size.value)).advance;
            cluster.isolate = true;
        }
        if (!std.math.isFinite(cell.left) or !std.math.isFinite(cell.right) or cell.left < 0 or cell.right < cell.left) return error.InvalidFontMetrics;
        line.width.value = @max(line.width.value, cell.right);
        order[i] = i;
        if (i > 0 and cell.left < cells.items[i - 1].left) visual = false;
    }
    const words = try partition(a, clusters.items, cells.items);
    defer a.free(words);
    if (!visual) std.mem.sortUnstable(usize, order, @as([]const Cell, cells.items), before);
    for (order, 0..) |index, vi| {
        const cell = cells.items[index];
        const cluster = clusters.items[index];
        const face = faces.keys()[cell.face];
        const word = words[cluster.word];
        if (line.runs.items.len == 0 or !line.runs.items[line.runs.items.len - 1].font_id.eql(face.font)) try line.runs.append(a, .{ .font_id = face.font });
        const glyph = if (cluster.missing) f.GlyphId.init(0) else if ((word.start == cluster.start and word.end == cluster.end) or word.right <= word.left)
            try system.glyphs.getOrInsert(system.allocator, face.font, text[cluster.start..cluster.end], face.color)
        else blk: {
            // DOM ranges for ligature components can overlap. Each pixel
            // belongs to precisely one of the visual neighbors.
            const next_left = if (vi + 1 < order.len) edge: {
                const neighbor = order[vi + 1];
                const other = clusters.items[neighbor];
                break :edge if (other.start >= word.start and other.end <= word.end) cells.items[neighbor].left else word.right;
            } else word.right;
            break :blk try system.glyphs.getDirectionalSlice(system.allocator, face.font, text[word.start..word.end], .{ .begin = fraction(cell.left, word), .end = fraction(next_left, word) }, word.rtl);
        };
        try line.runs.items[line.runs.items.len - 1].glyphs.push(a, .{ .id = glyph, .position = .init(px(cell.left), .{}), .index = cluster.start, .is_emoji = face.color });
    }
    return line;
}
