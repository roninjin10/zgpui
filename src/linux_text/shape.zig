//! Paragraph, grapheme, direction and script itemization. Apache-2.0 Zig
//! rewrite of crates/gpui_renderer_wgpu/src/cosmic_text_system.rs. The bidi
//! levels are per scalar, HarfBuzz clusters and GPUI indices are UTF-8 bytes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const n = @import("native.zig");
const fonts = @import("fonts.zig");
const Id = f.FontId;
const Loaded = fonts.Loaded;
const State = fonts.State;

fn separator(cp: u21) bool {
    return switch (cp) {
        10, 13, 0x1c...0x1e, 0x85, 0x2029 => true,
        else => false,
    };
}

/// Keep the current configured face until the primary covers again. Never
/// split the remaining scalars of a grapheme into independent fallback runs.
fn coveringSlot(db: anytype, base: Id, current: ?Id, chain: []const Id, cp: u21) ?Id {
    if (db.covers(base, cp)) return base;
    if (current) |id| if (db.covers(id, cp)) return id;
    for (chain) |id| if (db.covers(id, cp)) return id;
    return null;
}

const Item = struct {
    start: usize,
    end: usize,
    level: i8,
    script: u32,
    font: *Loaded,
    kind: enum { text, tab, line_break } = .text,
};

/// UAX #9 L2 at item granularity. Preserve HarfBuzz's cluster positions
/// while changing the visual order of complete shaping runs.
fn visualOrder(items: []Item) void {
    var max: i8 = 0;
    var lowest_odd: i8 = 127;
    for (items) |item| {
        max = @max(max, item.level);
        if (item.level & 1 != 0) lowest_odd = @min(lowest_odd, item.level);
    }
    while (max >= lowest_odd) : (max -= 1) {
        var i: usize = 0;
        while (i < items.len) {
            if (items[i].level < max) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < items.len and items[i].level >= max) i += 1;
            std.mem.reverse(Item, items[start..i]);
        }
    }
}

fn bidiLevels(a: Allocator, bidi: *const n.FriBidi, text: []const u8) !?[]i8 {
    if (isAscii(text)) return null;
    const count = try std.unicode.utf8CountCodepoints(text);
    const len: c_int = @intCast(count);
    const codes = try a.alloc(u32, count);
    const types = try a.alloc(u32, count);
    const brackets = try a.alloc(u32, count);
    const levels = try a.alloc(i8, count);
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    for (codes) |*cp| cp.* = it.nextCodepoint().?;
    bidi.get_bidi_types(codes.ptr, len, types.ptr);
    bidi.get_bracket_types(codes.ptr, len, types.ptr, brackets.ptr);
    var base: u32 = 0x40; // FRIBIDI_PAR_ON, first strong character.
    if (bidi.get_par_embedding_levels_ex(types.ptr, brackets.ptr, len, &base, levels.ptr) <= 0 or
        bidi.reorder_line(0, types.ptr, len, 0, base, levels.ptr, null, null) <= 0)
        return error.BidiFailed;
    return levels;
}

const RunCursor = struct {
    runs: []const l.FontRun,
    index: usize = 0,
    end: usize = 0,
    font: *Loaded,
    sticky: ?Id = null,

    fn advance(self: *RunCursor, state: *State, offset: usize) !void {
        while (offset >= self.end and self.index < self.runs.len) {
            const run = self.runs[self.index];
            self.index += 1;
            self.end += run.len;
            self.font = try state.get(run.font_id);
            self.sticky = null;
        }
    }
};

fn ignorable(cp: u21) bool {
    return switch (cp) {
        0xad, 0x34f, 0x61c, 0x180b...0x180f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff, 0xe0000...0xe0fff => true,
        else => false,
    };
}

const Layout = struct {
    a: Allocator,
    scratch: Allocator,
    state: *State,
    hb: *const n.HarfBuzz,
    buffer: n.Buffer,
    language: ?n.Language,
    text: []const u8,
    runs: RunCursor,
    result: *l.LineLayout,
    tab_width: f32,
    cluster_map: ?[]u32,
    report: bool,
    missing: std.ArrayList(usize) = .empty,
    items: std.ArrayList(Item) = .empty,

    fn shape(self: *Layout, item: Item) !void {
        const hb = self.hb;
        const buf = self.buffer;
        hb.buffer_reset(buf);
        // Supplying the surrounding text preserves joining context across a
        // font boundary. The item offset also makes glyph indices absolute.
        hb.buffer_add_utf8(buf, self.text.ptr, @intCast(self.text.len), @intCast(item.start), @intCast(item.end - item.start));
        hb.buffer_set_direction(buf, if (item.level & 1 != 0) 5 else 4);
        if (item.script != 0) hb.buffer_set_script(buf, item.script);
        if (self.language) |language| hb.buffer_set_language(buf, language);
        hb.buffer_guess_segment_properties(buf);
        const features = item.font.features;
        if (hb.shape_full(item.font.font, buf, features.ptr, @intCast(features.len), null) == 0 or hb.buffer_allocation_successful(buf) == 0)
            return error.ShapingFailed;
    }

    fn complete(self: *Layout, item: Item) !bool {
        try self.shape(item);
        var count: u32 = 0;
        const glyphs = self.hb.buffer_get_glyph_infos(self.buffer, &count);
        for (0..count) |i| if (glyphs[i].codepoint == 0) return false;
        return count != 0;
    }

    /// A combining mark missing from a cmap can still be composed by GSUB or
    /// normalization. Probe the cluster before trying a different whole face.
    fn clusterFont(self: *Layout, item: Item, cp: u21, cluster: []const u8) !*Loaded {
        var it = std.unicode.Utf8View.initUnchecked(cluster).iterator();
        _ = it.nextCodepoint();
        while (it.nextCodepoint()) |other| {
            if (ignorable(other) or self.state.covers(item.font.id, other)) continue;
            if (try self.complete(item)) break;
            var skip: std.ArrayList(Id) = .empty;
            try skip.append(self.scratch, item.font.id);
            while (try self.state.fallback(self.runs.font, other, skip.items)) |candidate| {
                const next = try self.state.get(candidate);
                if (self.state.covers(candidate, cp)) {
                    var trial = item;
                    trial.font = next;
                    if (try self.complete(trial)) return next;
                }
                try skip.append(self.scratch, candidate);
            }
            break;
        }
        return item.font;
    }

    fn paragraph(self: *Layout, start: usize, end: usize) !void {
        if (start == end) return;
        const text = self.text[start..end];
        const levels = try bidiLevels(self.scratch, &self.state.api.bidi, text);
        const unicode = self.hb.unicode_funcs_get_default();
        const items = &self.items;
        items.clearRetainingCapacity();
        var scalar: usize = 0;
        var graphemes = try f.GraphemeIterator.init(text);
        var prior_script: u32 = 0;
        while (graphemes.next()) |cluster| {
            const limit = start + graphemes.offset();
            const offset = limit - cluster.len;
            const first_len = try std.unicode.utf8ByteSequenceLength(cluster[0]);
            const cp = try std.unicode.utf8Decode(cluster[0..first_len]);
            const level = if (levels) |values| values[scalar] else 0;
            if (levels != null) scalar += if (first_len == cluster.len) 1 else try std.unicode.utf8CountCodepoints(cluster);
            if (self.cluster_map) |map| @memset(map[offset..limit], @intCast(offset));
            try self.runs.advance(self.state, offset);
            const primary = self.runs.font;
            try self.state.refresh(primary);
            var script = if (cp < 128)
                (if (std.ascii.isAlphabetic(@intCast(cp))) n.tag("Latn") else prior_script)
            else
                self.hb.unicode_script(unicode, cp);
            if (script == n.tag("Zyyy") or script == n.tag("Zinh") or script == n.tag("Zzzz")) script = prior_script;
            if (script != 0) prior_script = script;
            var item = Item{ .start = offset, .end = limit, .level = level, .script = script, .font = primary };
            if (cp == '\t') {
                item.kind = .tab;
            } else if (cp == 0x2028) {
                item.kind = .line_break;
            } else if (!ignorable(cp)) {
                const preferred = coveringSlot(self.state, primary.id, self.runs.sticky, primary.chain, cp);
                self.runs.sticky = if (preferred != null and !preferred.?.eql(primary.id)) preferred else null;
                const id = preferred orelse (try self.state.fallback(primary, cp, &.{})) orelse primary.id;
                item.font = try self.state.get(id);
                if (cluster.len > first_len and self.state.covers(id, cp))
                    item.font = try self.clusterFont(item, cp, cluster);
            }
            if (items.items.len != 0 and item.kind == .text) {
                const last = &items.items[items.items.len - 1];
                if (last.kind == .text and last.level == level and last.font == item.font and
                    (last.script == script or last.script == 0 or script == 0))
                {
                    last.end = limit;
                    if (last.script == 0) last.script = script;
                    continue;
                }
            }
            try items.append(self.scratch, item);
        }
        visualOrder(items.items);
        for (items.items) |item| try self.draw(item);
        self.runs.sticky = null;
    }

    fn push(self: *Layout, id: Id, glyph: l.ShapedGlyph) !void {
        const runs = &self.result.runs;
        if (runs.items.len == 0 or !runs.items[runs.items.len - 1].font_id.eql(id))
            try runs.append(self.a, .{ .font_id = id });
        try runs.items[runs.items.len - 1].glyphs.push(self.a, glyph);
    }

    fn draw(self: *Layout, item: Item) !void {
        const width = &self.result.width.value;
        switch (item.kind) {
            .line_break => return,
            .tab => {
                const space = self.state.glyph(item.font.id, ' ') orelse f.GlyphId.init(0);
                try self.push(item.font.id, .{ .index = item.start, .id = space, .position = .{ .x = g.px(width.*) } });
                if (self.tab_width > 0) width.* = self.tab_width * (@floor(width.* / self.tab_width) + 1);
                return;
            },
            .text => {},
        }
        try self.shape(item);
        var count: u32 = 0;
        const infos = self.hb.buffer_get_glyph_infos(self.buffer, &count);
        var positions_count: u32 = 0;
        const positions = self.hb.buffer_get_glyph_positions(self.buffer, &positions_count);
        if (count != positions_count or (count > 0 and (infos == null or positions == null))) return error.ShapingFailed;
        // Cosmic Text normalizes each glyph to ems before applying the
        // logical font size. Scaling the accumulated design-unit pen can
        // turn 12 full-width 16px advances into 192.000015px and wrap early.
        const em = item.font.em();
        const size = self.result.font_size.value;
        var pen = width.*;
        for (0..count) |i| {
            const info = infos[i];
            const pos = positions[i];
            if (info.cluster < item.start or info.cluster >= item.end) return error.InvalidCluster;
            const index = if (self.cluster_map) |map| map[info.cluster] else info.cluster;
            if (self.report and info.codepoint == 0) try self.missing.append(self.scratch, index);
            const glyph = f.GlyphId.init(info.codepoint);
            try self.push(item.font.id, .{
                .id = glyph,
                .index = index,
                .position = .{
                    .x = g.px(pen + (@as(f32, @floatFromInt(pos.x_offset)) / em) * size),
                    .y = g.px(-(@as(f32, @floatFromInt(pos.y_offset)) / em) * size),
                },
                .is_emoji = item.font.face.info.isColorGlyph(glyph),
            });
            pen += (@as(f32, @floatFromInt(pos.x_advance)) / em) * size;
        }
        // HarfBuzz reverses the glyph stream, including attached marks,
        // when finishing a backward run. GPUI consumes the base first
        // for hit testing. Reorder only after positioning in pen order.
        if (item.level & 1 != 0 and count > 1) {
            const runs = self.result.runs.items;
            const glyphs = runs[runs.len - 1].glyphs.buffer.items;
            var start = glyphs.len - count;
            while (start < glyphs.len) {
                var end = start + 1;
                while (end < glyphs.len and glyphs[end].index == glyphs[start].index) end += 1;
                if (end - start > 1) std.mem.reverse(l.ShapedGlyph, glyphs[start..end]);
                start = end;
            }
        }
        width.* = pen;
        if (!std.math.isFinite(width.*)) return error.InvalidFontSize;
    }
};

/// Shape a whole line under the backend write lock. A single forward run
/// cursor clips the input runs to paragraphs without rescanning from byte 0.
pub fn layoutLine(backend: anytype, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
    if (text.len > std.math.maxInt(c_int)) return error.TextTooLong;
    if (!std.math.isFinite(size.value) or size.value < 0) return error.InvalidFontSize;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    const state = &backend.state;
    var result: l.LineLayout = .{ .len = text.len, .font_size = size };
    errdefer result.deinit(a);
    var offset: usize = 0;
    for (runs) |run| {
        if (run.len > text.len - offset) return error.InvalidFontRun;
        offset += run.len;
        if (offset < text.len and text[offset] & 0xc0 == 0x80) return error.InvalidFontRun;
        const font = try state.get(run.font_id);
        const scale = size.value / font.em();
        result.ascent.value = @max(result.ascent.value, font.metrics.ascent * scale);
        result.descent.value = @max(result.descent.value, -font.metrics.descent * scale);
    }
    if (!std.math.isFinite(result.ascent.value) or !std.math.isFinite(result.descent.value)) return error.InvalidFontSize;
    if (text.len == 0) return result;
    // A short span list extends its last font. When there is no explicit
    // run, use the available default family, just as for unstyled text.
    const initial = if (runs.len > 0) try state.get(runs[0].font_id) else blk: {
        const name = state.generic(.sans_serif) orelse state.generic(.monospace) orelse state.system_font_fallback;
        const font = try state.get(try state.select(.init(name)));
        result.ascent = g.px(font.metrics.ascent * size.value / font.em());
        result.descent = g.px(-font.metrics.descent * size.value / font.em());
        break :blk font;
    };
    const hb = &state.api.hb;
    const space = state.glyph(initial.id, ' ') orelse f.GlyphId.init(0);
    const advance: f32 = @floatFromInt(hb.font_get_glyph_h_advance(initial.font, space.value));
    const scratch = backend.arena.allocator();
    defer _ = backend.arena.reset(.{ .retain_with_limit = 256 * 1024 });
    var layout = Layout{
        .a = a,
        .scratch = scratch,
        .state = state,
        .hb = hb,
        .buffer = backend.buffer,
        .language = backend.language,
        .text = text,
        .runs = .{ .runs = runs, .font = initial },
        .result = &result,
        .tab_width = advance * 4 * size.value / initial.em(),
        .cluster_map = if (isAscii(text)) null else try scratch.alloc(u32, text.len),
        .report = backend.sink != null,
    };
    var start: usize = 0;
    if (layout.cluster_map != null or std.mem.findAny(u8, text, "\n\r\x1c\x1d\x1e") != null) {
        while (it.nextCodepointSlice()) |bytes| {
            if (!separator(try std.unicode.utf8Decode(bytes))) continue;
            try layout.paragraph(start, it.i - bytes.len);
            start = it.i;
        }
    }
    try layout.paragraph(start, text.len);
    if (!std.math.isFinite(result.width.value)) return error.InvalidFontSize;
    if (backend.sink) |sink| {
        const reports = try f.MissingGlyph.forTextIndices(state.allocator, text, runs, layout.missing.items, state);
        sink.report(state.allocator, reports);
    }
    return result;
}

test "Linux paragraph detection covers all and only Bidi_Class B" {
    const t = std.testing;
    for ([_]u21{ 10, 13, 0x1c, 0x1d, 0x1e, 0x85, 0x2029 }) |cp| try t.expect(separator(cp));
    for ([_]u21{ 0, 'a', 9, 11, 12, 0x2028, 'א', '😀' }) |cp| try t.expect(!separator(cp));
}

test "Linux primary and sticky fallback coverage across randomized cascades" {
    const Db = struct {
        bits: u8,
        pub fn covers(self: @This(), id: Id, _: u21) bool {
            return self.bits & (@as(u8, 1) << @intCast(id.value)) != 0;
        }
    };
    var random = std.Random.DefaultPrng.init(0x8033604e);
    const chain = [_]Id{ .init(1), .init(2), .init(3) };
    for (0..512) |_| {
        const bits = random.random().int(u8);
        const db: Db = .{ .bits = bits };
        const expected: ?Id = if (bits & 1 != 0) .init(0) else if (bits & 8 != 0) .init(3) else if (bits & 2 != 0) .init(1) else if (bits & 4 != 0) .init(2) else null;
        try std.testing.expectEqual(expected, coveringSlot(db, .init(0), .init(3), &chain, '字'));
    }
    try std.testing.expect(coveringSlot(Db{ .bits = 14 }, .init(0), null, &.{}, '字') == null);
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 128) return false;
    return true;
}
