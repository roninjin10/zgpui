//! Paragraph, grapheme, direction and script itemization. Apache-2.0 Zig
//! rewrite of crates/gpui_renderer_wgpu/src/cosmic_text_system.rs. The bidi
//! levels are per scalar, HarfBuzz clusters and GPUI indices are UTF-8 bytes.
//! Word shaping, cluster fallback, tab advances and unhinted positioning
//! follow cosmic-text 0.19.0 src/shape.rs at the pinned GPUI revision.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const n = @import("native.zig");
const fonts = @import("fonts.zig");
const BreakIterator = @import("word_break.zig").BreakIterator;
const isWhitespace = @import("../keymap/unicode.zig").isWhitespace;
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

/// Glyphs remain in em units until layout. Offsets are signed, in the
/// font's y-up coordinate system. Glyphs and words borrow arena storage.
const Glyph = struct {
    font: *Loaded,
    index: usize,
    id: f.GlyphId,
    advance: f32,
    y_advance: f32,
    x: f32,
    y: f32,
};

const Word = struct {
    start: usize,
    end: usize,
    level: i8,

    fn slice(self: Word, glyphs: []Glyph) []Glyph {
        return glyphs[self.start..self.end];
    }
};

/// UAX #9 L2 at word granularity. Preserve HarfBuzz's cluster positions
/// while changing the visual order of complete shaping runs.
fn visualOrder(items: []Word) void {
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
            std.mem.reverse(Word, items[start..i]);
        }
    }
}

const Paragraph = struct { levels: ?[]i8 = null, rtl: bool = false };

fn bidiLevels(a: Allocator, bidi: *const n.FriBidi, text: []const u8) !Paragraph {
    if (isAscii(text)) return .{};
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
    return .{ .levels = levels, .rtl = base & 1 != 0 };
}

const RunCursor = struct {
    runs: []const l.FontRun,
    index: usize = 0,
    end: usize = 0,
    font: *Loaded,
    default_font: ?*Loaded = null,
    sticky: ?Id = null,

    fn advance(self: *RunCursor, state: *State, offset: usize) !void {
        while (offset >= self.end and self.index < self.runs.len) {
            const run = self.runs[self.index];
            self.index += 1;
            self.end += run.len;
            self.font = try state.get(run.font_id);
            self.sticky = null;
        }
        if (offset >= self.end) {
            if (self.default_font) |font| self.font = font;
            self.sticky = null;
        }
    }
};

fn includeMetrics(result: *l.LineLayout, state: *State, runs: []const l.FontRun) !bool {
    var ascent: f32 = 0;
    var descent: f32 = 0;
    var previous: ?Id = null;
    for (runs) |run| {
        if (previous) |id| if (id.eql(run.font_id)) continue;
        previous = run.font_id;
        const font = try state.get(run.font_id);
        ascent = @max(ascent, result.font_size.value * (font.line_metrics.ascent / font.em()));
        descent = @max(descent, result.font_size.value * (-font.line_metrics.descent / font.em()));
    }
    if (!std.math.isFinite(ascent) or !std.math.isFinite(descent)) return error.InvalidFontSize;
    result.ascent.value = @max(result.ascent.value, ascent);
    result.descent.value = @max(result.descent.value, descent);
    return ascent > 0 or descent > 0;
}

fn scalarAt(text: []const u8, index: usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch unreachable;
    return std.unicode.utf8Decode(text[index..][0..len]) catch unreachable;
}

fn clusterEnd(glyphs: []const Glyph, start: usize) usize {
    var end = start + 1;
    while (end < glyphs.len and glyphs[end].index == glyphs[start].index) end += 1;
    return end;
}

fn missingGlyph(glyphs: []const Glyph) bool {
    for (glyphs) |glyph| if (glyph.id.value == 0) return true;
    return false;
}

/// Merge two runs ordered by source index. Use the next boundary shared by
/// both shapes. Either face can combine several graphemes into a ligature
/// or Indic syllable. Never replace only part of one. A linear merge avoids
/// a vector insertion per missing CJK glyph.
fn mergeFallback(a: Allocator, dest: *std.ArrayList(Glyph), original: []const Glyph, candidate: []const Glyph, end: usize) !void {
    dest.clearRetainingCapacity();
    var i: usize = 0;
    var j: usize = 0;
    while (i < original.len) {
        const start = original[i].index;
        const next = clusterEnd(original, i);
        while (j < candidate.len and candidate[j].index < start) j += 1;
        if (j < candidate.len and candidate[j].index == start and missingGlyph(original[i..next])) {
            var after = next;
            var limit = clusterEnd(candidate, j);
            while (true) {
                const left = if (after == original.len) end else original[after].index;
                const right = if (limit == candidate.len) end else candidate[limit].index;
                if (left == right) break;
                if (left < right) after = clusterEnd(original, after) else limit = clusterEnd(candidate, limit);
            }
            const replacement = candidate[j..limit];
            try dest.appendSlice(a, if (missingGlyph(replacement)) original[i..after] else replacement);
            i = after;
            j = limit;
            continue;
        }
        try dest.appendSlice(a, original[i..next]);
        i = next;
    }
}

/// A shaped word may cover several metadata spans with the same attributes.
const Span = struct { start: usize, font: *Loaded };

const Run = struct {
    start: usize,
    bytes: []const u8,
    backward: bool,
    script: u32,
    features: []const n.Feature,
};

const Layout = struct {
    a: Allocator,
    scratch: Allocator,
    state: *State,
    hb: *const n.HarfBuzz,
    buffer: n.Buffer,
    text: []const u8,
    runs: RunCursor,
    result: *l.LineLayout,
    cluster_map: ?[]u32,
    report: bool,
    measure_fallback: bool = false,
    rtl: bool = false,
    missing: std.ArrayList(usize) = .empty,
    clipped: std.ArrayList(l.FontRun) = .empty,
    batches: std.ArrayList([]f.MissingGlyph) = .empty,
    words: std.ArrayList(Word) = .empty,
    glyphs: std.ArrayList(Glyph) = .empty,
    spans: std.ArrayList(Span) = .empty,
    scripts: std.ArrayList(u32) = .empty,
    uncovered: std.ArrayList(u21) = .empty,
    tried: std.ArrayList(Id) = .empty,
    trial: std.ArrayList(Glyph) = .empty,
    merged: std.ArrayList(Glyph) = .empty,
    tab_buffer: std.ArrayList(u8) = .empty,

    fn clusterStart(self: *const Layout, offset: usize) usize {
        return if (self.cluster_map) |map| map[offset] else offset;
    }

    fn nextCluster(self: *const Layout, offset: usize, end: usize) usize {
        var next = offset + 1;
        if (self.cluster_map) |map| {
            while (next < end and map[next] == offset) next += 1;
        }
        return next;
    }

    /// HarfRust guesses the first strong script in each compatible run.
    /// The fallback iterator additionally uses every non-Latin script in
    /// first occurrence order. Neither inherits a preceding word's script.
    fn runScripts(self: *Layout, bytes: []const u8) !u32 {
        self.scripts.clearRetainingCapacity();
        var first: u32 = 0;
        const unicode = self.hb.unicode_funcs_get_default();
        var iter = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        while (iter.nextCodepoint()) |cp| {
            const script = if (cp < 128) blk: {
                if (!std.ascii.isAlphabetic(@intCast(cp))) continue;
                break :blk n.tag("Latn");
            } else self.hb.unicode_script(unicode, cp);
            if (script == n.tag("Zyyy") or script == n.tag("Zinh") or script == n.tag("Zzzz")) continue;
            if (first == 0) first = script;
            if (script != n.tag("Latn") and std.mem.findScalar(u32, self.scripts.items, script) == null)
                try self.scripts.append(self.scratch, script);
        }
        return first;
    }

    /// Supplying exactly one substring is intentional. HarfRust's push_str
    /// receives no pre/post context or language, and gets its script from
    /// guess_segment_properties. hb_buffer_guess_segment_properties would
    /// also install the process locale and change language-specific forms.
    fn shape(self: *Layout, font: *Loaded, run: Run) !void {
        const hb = self.hb;
        const buf = self.buffer;
        hb.buffer_reset(buf);
        const len: c_int = @intCast(run.bytes.len);
        hb.buffer_add_utf8(buf, run.bytes.ptr, len, 0, len);
        hb.buffer_set_direction(buf, if (run.backward) 5 else 4);
        if (run.script != 0) hb.buffer_set_script(buf, run.script);
        const features = run.features;
        if (hb.shape_full(font.font, buf, features.ptr, @intCast(features.len), null) == 0 or hb.buffer_allocation_successful(buf) == 0)
            return error.ShapingFailed;
    }

    /// Copy before reusing the HarfBuzz buffer for a fallback. Keep both
    /// sides in logical cluster order until the whole word has been shaped.
    fn shapeInto(self: *Layout, dest: *std.ArrayList(Glyph), font: *Loaded, run: Run) !void {
        try self.shape(font, run);
        var count: u32 = 0;
        const infos = self.hb.buffer_get_glyph_infos(self.buffer, &count);
        var positions_count: u32 = 0;
        const positions = self.hb.buffer_get_glyph_positions(self.buffer, &positions_count);
        if (count != positions_count or (count > 0 and (infos == null or positions == null))) return error.ShapingFailed;
        const em = font.em();
        const out = try dest.addManyAsSlice(self.scratch, count);
        for (out, 0..) |*glyph, i| {
            const j = if (run.backward) out.len - 1 - i else i;
            const info = infos[j];
            const pos = positions[j];
            if (info.cluster >= run.bytes.len or run.bytes[info.cluster] & 0xc0 == 0x80) return error.InvalidCluster;
            glyph.* = .{
                .font = font,
                // Graphemes delimit font selection, but one grapheme can
                // contain several shaped clusters (e.g. an Indic conjunct).
                // Keep their UTF-8 offsets for fallback and hit testing.
                .index = run.start + info.cluster,
                .id = .init(info.codepoint),
                .advance = @as(f32, @floatFromInt(pos.x_advance)) / em,
                .y_advance = @as(f32, @floatFromInt(pos.y_advance)) / em,
                .x = @as(f32, @floatFromInt(pos.x_offset)) / em,
                .y = @as(f32, @floatFromInt(pos.y_offset)) / em,
            };
        }
    }

    fn shapeRun(self: *Layout, start: usize, end: usize, font: *Loaded, backward: bool) !void {
        var bytes = self.text[start..end];
        if (std.mem.findScalar(u8, bytes, '\t') != null) {
            // A tab can be internal to a word, e.g. before punctuation.
            // Replacing bytes one for one preserves HarfBuzz cluster indices.
            try self.tab_buffer.resize(self.scratch, bytes.len);
            for (self.tab_buffer.items, bytes) |*out, in| out.* = if (in == '\t') ' ' else in;
            bytes = self.tab_buffer.items;
        }
        const run: Run = .{ .bytes = bytes, .start = start, .backward = backward, .script = try self.runScripts(bytes), .features = font.features };
        const first = self.glyphs.items.len;
        try self.shapeInto(&self.glyphs, font, run);
        self.tried.clearRetainingCapacity();
        while (true) {
            // The first scalar may be present but its mark missing. Ask
            // for a face covering the base and test the *shaped* cluster.
            self.uncovered.clearRetainingCapacity();
            for (self.glyphs.items[first..]) |glyph| {
                if (glyph.id.value != 0) continue;
                const cp = scalarAt(bytes, glyph.index - start);
                if (self.uncovered.getLastOrNull() != cp) try self.uncovered.append(self.scratch, cp);
            }
            if (self.uncovered.items.len == 0) break;
            const id = try self.state.automatic(font, self.uncovered.items, self.scripts.items, self.tried.items) orelse break;
            try self.tried.append(self.scratch, id);
            self.trial.clearRetainingCapacity();
            try self.shapeInto(&self.trial, try self.state.get(id), run);
            try mergeFallback(self.scratch, &self.merged, self.glyphs.items[first..], self.trial.items, end);
            self.glyphs.shrinkRetainingCapacity(first);
            try self.glyphs.appendSlice(self.scratch, self.merged.items);
        }
    }

    fn selectCluster(self: *Layout, cursor: *RunCursor, offset: usize) !*Loaded {
        try cursor.advance(self.state, offset);
        const primary = cursor.font;
        try self.state.refresh(primary);
        if (primary.chain.len == 0) return primary;
        const cp = scalarAt(self.text, offset);
        const preferred = coveringSlot(self.state, primary.id, cursor.sticky, primary.chain, cp);
        cursor.sticky = if (preferred != null and !preferred.?.eql(primary.id)) preferred else null;
        return self.state.get(preferred orelse primary.id);
    }

    fn word(self: *Layout, start: usize, end: usize, level: i8) !void {
        if (start == end) return;
        const first = self.glyphs.items.len;
        self.spans.clearRetainingCapacity();
        var offset = start;
        while (offset < end) : (offset = self.nextCluster(offset, end)) {
            const font = try self.selectCluster(&self.runs, offset);
            if (self.spans.getLastOrNull()) |last| if (last.font == font) continue;
            try self.spans.append(self.scratch, .{ .start = offset, .font = font });
        }
        const backward = level & 1 != 0;
        var i: usize = 0;
        while (i < self.spans.items.len) {
            const span = self.spans.items[i];
            var j = i + 1;
            while (j < self.spans.items.len) : (j += 1) {
                const other = self.spans.items[j].font;
                if (other.face != span.font.face or other.weight != span.font.weight) break;
            }
            const limit = if (j < self.spans.items.len) self.spans.items[j].start else end;
            const from = self.glyphs.items.len;
            try self.shapeRun(span.start, limit, span.font, backward);
            // Attrs::compatible ignores metadata. Preserve per-glyph font
            // IDs without breaking kerning or ligatures across that seam.
            if (j > i + 1) {
                for (self.glyphs.items[from..]) |*glyph| {
                    while (i + 1 < j and self.spans.items[i + 1].start <= glyph.index) i += 1;
                    if (glyph.font == span.font) glyph.font = self.spans.items[i].font;
                }
            }
            i = j;
        }
        if (self.rtl != backward) std.mem.reverse(Glyph, self.glyphs.items[first..]);
        try self.words.append(self.scratch, .{ .start = first, .end = self.glyphs.items.len, .level = level });
    }

    /// A break inside a pair of operators can disable a ligature or a
    /// contextual alternate. Probe the pair before accepting the boundary.
    fn joinsPunctuation(self: *Layout, at: usize) !bool {
        const pair = self.text[at - 1 .. at + 1];
        if (!std.ascii.isPunctuation(pair[0]) or !std.ascii.isPunctuation(pair[1])) return false;
        var cursor = self.runs;
        const font = try self.selectCluster(&cursor, at);
        try self.shape(font, .{ .bytes = pair, .start = at - 1, .backward = false, .script = 0, .features = font.features });
        var count: u32 = 0;
        const infos = self.hb.buffer_get_glyph_infos(self.buffer, &count);
        if (count != 2) return count < 2;
        if (infos == null) return error.ShapingFailed;
        for (pair, 0..) |cp, i| {
            const nominal = self.state.glyph(font.id, cp) orelse f.GlyphId.init(0);
            if (infos[i].codepoint != nominal.value) return true;
        }
        return false;
    }

    /// Line-break opportunities delimit shaping words even with Wrap::None.
    /// Trailing whitespace shapes separately so spacing and kerning cannot
    /// leak into a neighbor. Keep all boundaries on extended graphemes.
    fn shapeSpan(self: *Layout, start: usize, end: usize, level: i8) !void {
        var breaks = BreakIterator.init(self.text[start..end]);
        var from = start;
        while (breaks.next()) |relative| {
            const until = start + relative;
            if (until <= from) continue;
            if (until < end and (self.clusterStart(until) != until or try self.joinsPunctuation(until))) continue;
            var blank = until;
            while (blank > from) {
                const prev = self.clusterStart(blank - 1);
                if (!isWhitespace(scalarAt(self.text, prev))) break;
                blank = prev;
            }
            try self.word(from, blank, level);
            while (blank < until) {
                const next = self.nextCluster(blank, until);
                try self.word(blank, next, level);
                blank = next;
            }
            from = until;
        }
    }

    /// Reuse the last run reached by the shaping cursor. A run straddling
    /// a separator can contribute metrics and reports to both paragraphs.
    fn clipRuns(self: *Layout, start: usize, end: usize) ![]const l.FontRun {
        const runs = self.runs.runs;
        if (start == 0 and end == self.text.len) return runs;
        self.clipped.clearRetainingCapacity();
        const first = self.runs.index -| 1;
        var from = if (self.runs.index == 0) 0 else self.runs.end - runs[first].len;
        for (runs[first..]) |run| {
            if (from >= end) break;
            const to = from + run.len;
            const len = @min(to, end) -| @max(from, start);
            if (len != 0) try self.clipped.append(self.scratch, .{ .font_id = run.font_id, .len = len });
            from = to;
        }
        return self.clipped.items;
    }

    fn paragraph(self: *Layout, start: usize, end: usize) !void {
        if (start == end) return;
        self.words.clearRetainingCapacity();
        self.glyphs.clearRetainingCapacity();
        self.missing.clearRetainingCapacity();
        self.runs.sticky = null;
        const clipped = try self.clipRuns(start, end);
        self.measure_fallback = !(try includeMetrics(self.result, self.state, clipped));
        const text = self.text[start..end];
        const bidi = try bidiLevels(self.scratch, &self.state.api.bidi, text);
        self.rtl = bidi.rtl;
        if (bidi.levels) |levels| {
            const map = self.cluster_map.?;
            var scalar: usize = 0;
            var graphemes = try f.GraphemeIterator.init(text);
            var from = start;
            var level = levels[0];
            while (graphemes.next()) |cluster| {
                const limit = start + graphemes.offset();
                const offset = limit - cluster.len;
                @memset(map[offset..limit], @intCast(offset));
                if (levels[scalar] != level) {
                    try self.shapeSpan(from, offset, level);
                    from = offset;
                    level = levels[scalar];
                }
                scalar += try std.unicode.utf8CountCodepoints(cluster);
            }
            try self.shapeSpan(from, end, level);
        } else {
            // The whole line can have a map even for an ASCII paragraph.
            if (self.cluster_map) |map| {
                for (map[start..end], start..) |*offset, i| offset.* = @intCast(i);
            }
            try self.shapeSpan(start, end, 0);
        }
        const width = self.measure();
        if (!std.math.isFinite(width)) return error.InvalidFontSize;
        visualOrder(self.words.items);
        try self.place(width);
        self.result.width.value += width;
        if (self.report) {
            // GPUI reports each segment independently. Delay delivery
            // until the entire layout succeeds, so errors are atomic.
            try self.batches.ensureUnusedCapacity(self.scratch, 1);
            for (self.missing.items) |*index| index.* -= start;
            const batch = try f.MissingGlyph.forTextIndices(self.state.allocator, text, clipped, self.missing.items, self.state);
            self.batches.appendAssumeCapacity(batch);
        }
    }

    /// Match ShapeLine::build's tab pass in em units and its per-word,
    /// per-level f32 sums. Tab intervals use the shaped space in that run.
    fn measure(self: *Layout) f32 {
        var x_em: f32 = 0;
        var width: f32 = 0;
        const words = self.words.items;
        var start: usize = 0;
        while (start < words.len) {
            const level = words[start].level;
            var end = start + 1;
            while (end < words.len and words[end].level == level) end += 1;
            for (0..end - start) |i| {
                const ix = if (self.rtl == (level & 1 != 0)) start + i else end - 1 - i;
                for (words[ix].slice(self.glyphs.items)) |*glyph| {
                    if (self.text[glyph.index] == '\t' and glyph.advance > 0) {
                        const step = glyph.advance * 4;
                        glyph.advance = (@floor(x_em / step) + 1) * step - x_em;
                    }
                    x_em += glyph.advance;
                }
            }
            var span_width: f32 = 0;
            for (words[start..end]) |item| {
                var word_width: f32 = 0;
                for (item.slice(self.glyphs.items)) |glyph| word_width += self.result.font_size.value * glyph.advance;
                span_width += word_width;
            }
            width += span_width;
            start = end;
        }
        return width;
    }

    fn push(self: *Layout, id: Id, glyph: l.ShapedGlyph) !void {
        const runs = &self.result.runs;
        if (runs.items.len == 0 or !runs.items[runs.items.len - 1].font_id.eql(id))
            try runs.append(self.a, .{ .font_id = id });
        try runs.items[runs.items.len - 1].glyphs.push(self.a, glyph);
    }

    /// GPUI requests Hinting::Disabled for layout. Accumulate each scaled
    /// advance without pixel rounding, working from the right edge on RTL
    /// lines. Raster hinting is independent of these subpixel positions.
    fn place(self: *Layout, width: f32) !void {
        const words = self.words.items;
        const size = self.result.font_size.value;
        const origin = self.result.width.value;
        var x: f32 = if (self.rtl) width else 0;
        var y: f32 = 0;
        for (0..words.len) |i| {
            const item = words[if (self.rtl) words.len - 1 - i else i];
            const glyphs = item.slice(self.glyphs.items);
            for (glyphs) |*glyph| {
                const advance = size * glyph.advance;
                if (self.rtl) x -= advance;
                glyph.x = origin + (x + glyph.x * size);
                glyph.y = y - glyph.y * size;
                if (!self.rtl) x += advance;
                y += size * glyph.y_advance;
                if (!std.math.isFinite(glyph.x) or !std.math.isFinite(glyph.y)) return error.InvalidFontSize;
            }
            if (self.rtl) {
                // GPUI consumes visual order, keeping glyph order inside
                // a cluster (in particular, the base before raised hamza).
                std.mem.reverse(Glyph, glyphs);
                var j: usize = 0;
                while (j < glyphs.len) {
                    const end = clusterEnd(glyphs, j);
                    std.mem.reverse(Glyph, glyphs[j..end]);
                    j = end;
                }
            }
        }
        for (words) |item| {
            for (item.slice(self.glyphs.items)) |glyph| {
                if (self.measure_fallback) {
                    const metrics = glyph.font.line_metrics;
                    self.result.ascent.value = @max(self.result.ascent.value, size * (metrics.ascent / glyph.font.em()));
                    self.result.descent.value = @max(self.result.descent.value, size * (-metrics.descent / glyph.font.em()));
                }
                if (self.report and glyph.id.value == 0) try self.missing.append(self.scratch, glyph.index);
                try self.push(glyph.font.id, .{
                    .id = glyph.id,
                    .index = glyph.index,
                    .position = .{ .x = g.px(glyph.x), .y = g.px(glyph.y) },
                    .is_emoji = glyph.font.face.info.isColorGlyph(glyph.id),
                });
            }
        }
    }
};

/// Shape a whole line under the backend write lock. A single forward run
/// cursor clips the input runs to paragraphs without rescanning from byte 0.
pub fn layoutLine(backend: anytype, receiver: ?f.MissingGlyphSink, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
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
        _ = try state.get(run.font_id);
    }
    if (text.len == 0) {
        _ = try includeMetrics(&result, state, runs);
        if (receiver) |sink| sink.report(state.allocator, &.{});
        return result;
    }
    // An uncovered suffix uses the defaults in cosmic-text's AttrsList.
    const default_font = if (offset < text.len) try state.defaultFont() else null;
    const initial = if (runs.len > 0) try state.get(runs[0].font_id) else default_font.?;
    const hb = &state.api.hb;
    const scratch = backend.arena.allocator();
    defer _ = backend.arena.reset(.{ .retain_with_limit = 256 * 1024 });
    var layout = Layout{
        .a = a,
        .scratch = scratch,
        .state = state,
        .hb = hb,
        .buffer = backend.buffer,
        .text = text,
        .runs = .{ .runs = runs, .font = initial, .default_font = default_font },
        .result = &result,
        .cluster_map = if (isAscii(text)) null else try scratch.alloc(u32, text.len),
        .report = receiver != null,
    };
    errdefer for (layout.batches.items) |batch| f.MissingGlyph.deinitMany(state.allocator, batch);
    var start: usize = 0;
    if (layout.cluster_map != null or std.mem.findAny(u8, text, "\n\r\x1c\x1d\x1e") != null) {
        while (it.nextCodepointSlice()) |bytes| {
            if (!separator(try std.unicode.utf8Decode(bytes))) continue;
            try layout.paragraph(start, it.i - bytes.len);
            // Each B-class separator has a distinct clipped font run.
            // Its actual glyph and advance come from the selected face.
            try layout.paragraph(it.i - bytes.len, it.i);
            start = it.i;
        }
    }
    try layout.paragraph(start, text.len);
    if (!std.math.isFinite(result.width.value) or !std.math.isFinite(result.ascent.value) or !std.math.isFinite(result.descent.value)) return error.InvalidFontSize;
    if (receiver) |sink| {
        for (layout.batches.items) |batch| sink.report(state.allocator, batch);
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
