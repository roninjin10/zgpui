//! Core Text line shaping and UTF-16 / UTF-8 mapping. Apache-2.0 Zig
//! rewrite of crates/gpui_platform_apple/src/text_system.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cf = @import("native.zig");
const Ref = cf.Ref;
const f = @import("../font.zig");
const l = @import("../line_layout.zig");
const g = @import("../geometry.zig");
const raster = @import("raster.zig");
const fonts = @import("fonts.zig");

pub const TabEntry = struct {
    style: Ref,
    attrs: Ref,
    /// Retained by attrs for the lifetime of AppleTextSystem.
    font: Ref,
};
pub const Tabs = std.AutoHashMapUnmanaged(raster.Key, TabEntry);

/// Bounded, backend-local reuse for recurring short labels with different
/// font runs. The frame cache still owns wrapping, placement and replay.
/// Only fully resolved faces qualify. A second observation of a label at
/// the same size admits its style variants (for example, search matches),
/// so streaming edits do not continually allocate or evict useful shapes.
/// All access, including invalidation, is under the backend's state lock.
pub const ShortLines = struct {
    const max_bytes = 128;
    // Decoration boundaries can split a short line into many font runs,
    // including adjacent runs of the same face. Keep their exact lengths.
    const max_runs = 32;
    const bucket_count = 512;
    const bucket_bytes = 8 * 1024;
    const Table = [bucket_count]Bucket;
    const max_retained_bytes = @sizeOf(Table) + bucket_count * bucket_bytes;

    // Two recent label fingerprints per set. A false positive can only
    // admit an entry early. A hit always compares the complete shape key.
    const Observation = struct {
        recent: u16 = 0,
        older: u16 = 0,

        fn seen(self: *Observation, label: u64) bool {
            const tag: u16 = @as(u16, @truncate(label >> 48)) | 1;
            if (self.recent == tag) return true;
            const hit = self.older == tag;
            self.older = self.recent;
            self.recent = tag;
            return hit;
        }
    };
    observed: [1024]Observation = @splat(.{}),
    table: ?*Table = null,

    // Independent LRU sets bound both the number of entries and actual
    // allocation sizes. The table is lazy, so a stream of unique inputs
    // needs no heap storage until the first admission.
    const Bucket = struct {
        entries: [4]*Entry = undefined,
        len: usize = 0,
        bytes: usize = 0,

        fn promote(self: *Bucket, index: usize, entry: *Entry) void {
            std.mem.copyBackwards(*Entry, self.entries[1..][0..index], self.entries[0..index]);
            self.entries[0] = entry;
        }

        fn insert(self: *Bucket, a: Allocator, entry: *Entry) void {
            std.debug.assert(entry.byte_len <= bucket_bytes);
            while (self.len == self.entries.len or self.bytes + entry.byte_len > bucket_bytes) {
                self.len -= 1;
                const old = self.entries[self.len];
                self.bytes -= old.byte_len;
                old.destroy(a);
            }
            self.promote(self.len, entry);
            self.len += 1;
            self.bytes += entry.byte_len;
        }
    };

    // One allocation holds an immutable layout and its complete key. The
    // ArrayLists below are views over exact-length storage. Only clones
    // handed to callers own separately resizable glyph or run buffers.
    const Entry = struct {
        byte_len: usize,
        hash: u64,
        text: []const u8,
        runs: []const l.FontRun,
        layout: l.LineLayout,

        fn create(a: Allocator, key: Probe, layout: *const l.LineLayout, glyph_count: usize) !*Entry {
            comptime {
                std.debug.assert(@alignOf(Entry) >= @alignOf(l.FontRun));
                std.debug.assert(@alignOf(l.FontRun) >= @alignOf(l.ShapedRun));
                std.debug.assert(@alignOf(l.ShapedRun) >= @alignOf(l.ShapedGlyph));
            }
            const total = @sizeOf(Entry) + @sizeOf(l.FontRun) * key.runs.len +
                @sizeOf(l.ShapedRun) * layout.runs.items.len + @sizeOf(l.ShapedGlyph) * glyph_count + key.text.len;
            const block = try a.alignedAlloc(u8, .fromByteUnits(@alignOf(Entry)), total);
            errdefer a.free(block);
            var buffer = std.heap.FixedBufferAllocator.init(block);
            const arena = buffer.allocator();
            const entry = try arena.create(Entry);
            const runs = try arena.dupe(l.FontRun, key.runs);
            var copy = layout.*;
            copy.runs = .fromOwnedSlice(try arena.alloc(l.ShapedRun, layout.runs.items.len));
            for (layout.runs.items, copy.runs.items) |*source, *target| {
                target.* = source.*;
                target.glyphs.buffer = .fromOwnedSlice(try arena.dupe(l.ShapedGlyph, source.glyphs.items()));
            }
            entry.* = .{
                .byte_len = total,
                .hash = key.hash,
                .text = try arena.dupe(u8, key.text),
                .runs = runs,
                .layout = copy,
            };
            return entry;
        }

        fn destroy(self: *Entry, a: Allocator) void {
            const block: [*]align(@alignOf(Entry)) u8 = @ptrCast(self);
            a.free(block[0..self.byte_len]);
        }
    };

    comptime {
        const largest = @sizeOf(Entry) + max_runs * (@sizeOf(l.FontRun) + @sizeOf(l.ShapedRun)) +
            max_bytes * (1 + @sizeOf(l.ShapedGlyph));
        std.debug.assert(largest <= bucket_bytes);
    }

    fn runBytes(runs: []const l.FontRun) []const u8 {
        comptime std.debug.assert(std.meta.hasUniqueRepresentation(l.FontRun));
        return std.mem.sliceAsBytes(runs);
    }

    const Probe = struct {
        cache: *ShortLines,
        label: u64,
        hash: u64,
        text: []const u8,
        size: g.Pixels,
        runs: []const l.FontRun,

        fn lookup(self: Probe) ?*const l.LineLayout {
            const table = self.cache.table orelse return null;
            const bucket = &table[self.hash % bucket_count];
            for (bucket.entries[0..bucket.len], 0..) |entry, index| {
                // Hash collisions can influence admission, never equality.
                if (entry.hash != self.hash or !self.size.eql(entry.layout.font_size) or
                    !std.mem.eql(u8, self.text, entry.text) or
                    !std.mem.eql(u8, runBytes(self.runs), runBytes(entry.runs))) continue;
                if (index != 0) bucket.promote(index, entry);
                return &entry.layout;
            }
            return null;
        }

        fn remember(self: Probe, a: Allocator, layout: *const l.LineLayout) !void {
            if (layout.runs.items.len == 0 or layout.runs.items.len > max_runs) return;
            var glyphs: usize = 0;
            for (layout.runs.items) |*run| glyphs += run.glyphs.items().len;
            if (glyphs > max_bytes) return;
            if (!self.cache.observed[self.label % self.cache.observed.len].seen(self.label)) return;
            const table = self.cache.table orelse blk: {
                const table = try a.create(Table);
                @memset(table, .{});
                self.cache.table = table;
                break :blk table;
            };
            // Commit only after all storage is ready, including on eviction.
            const entry = try Entry.create(a, self, layout, glyphs);
            table[self.hash % bucket_count].insert(a, entry);
        }
    };

    fn probe(self: *ShortLines, text: []const u8, size: g.Pixels, runs: []const l.FontRun) ?Probe {
        if (text.len == 0 or text.len > max_bytes or runs.len == 0 or runs.len > max_runs) return null;
        const label = std.hash.Wyhash.hash(size.bits(), text);
        const hash = std.hash.Wyhash.hash(label, runBytes(runs));
        return .{
            .cache = self,
            .label = label,
            .hash = hash,
            .text = text,
            .size = size,
            .runs = runs,
        };
    }

    pub fn clear(self: *ShortLines, a: Allocator) void {
        if (self.table) |table| {
            for (table) |*bucket| {
                for (bucket.entries[0..bucket.len]) |entry| entry.destroy(a);
            }
            a.destroy(table);
        }
        self.* = .{};
    }
};

fn exerciseCache(a: Allocator) !void {
    const t = std.testing;
    var cache: ShortLines = .{};
    defer cache.clear(a);
    var bytes = "abc".*;
    var runs = [_]l.FontRun{.{ .len = 3, .font_id = .init(42) }};
    var line = l.LineLayout{ .len = 3, .font_size = g.px(14) };
    defer line.deinit(a);
    try line.runs.append(a, .{ .font_id = runs[0].font_id });
    try line.runs.items[0].glyphs.push(a, .{ .id = .init(5), .index = 0 });
    const key = cache.probe(&bytes, line.font_size, &runs).?;
    try key.remember(a, &line);
    try t.expect(key.lookup() == null);
    try key.remember(a, &line);
    // Mutate the original and force each mismatched key into the same slot.
    line.runs.items[0].glyphs.buffer.items[0].id = .init(6);
    bytes[0] = 'x';
    try t.expect(key.lookup() == null);
    bytes[0] = 'a';
    runs[0].font_id = .init(13);
    try t.expect(key.lookup() == null);
    runs[0].font_id = .init(42);
    runs[0].len = 1;
    try t.expect(key.lookup() == null);
    runs[0].len = 3;
    var collision = key;
    collision.size = g.px(15);
    try t.expect(collision.lookup() == null);
    try t.expectEqual(f.GlyphId.init(5), key.lookup().?.runs.items[0].glyphs.items()[0].id);
    line.font_size = collision.size;
    collision.remember(a, &line) catch |err| {
        try t.expect(key.lookup() != null);
        return err;
    };
    // Force a full hash collision, fill this bucket, then exercise
    // promotion and eviction. Allocation failure must preserve old shapes.
    try t.expect(key.lookup() != null);
    for (16..19) |pt| {
        var other = key;
        other.size = g.px(@floatFromInt(pt));
        line.font_size = other.size;
        other.remember(a, &line) catch |err| {
            try t.expect(collision.lookup() != null);
            try t.expect(key.lookup() != null);
            return err;
        };
        if (pt == 17) try t.expect(collision.lookup() != null);
    }
    try t.expect(key.lookup() == null);
    var copy = try collision.lookup().?.clone(a);
    defer copy.deinit(a);
    cache.clear(a);
    try t.expect(collision.lookup() == null);
    try t.expectEqual(f.GlyphId.init(6), copy.runs.items[0].glyphs.items()[0].id);
    const long: [ShortLines.max_bytes + 1]u8 = @splat('x');
    try t.expect(cache.probe(&long, g.px(14), &runs) == null);
}

test "short shapes compare complete keys and replace owned buffers atomically" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseCache, .{});
}

test "highlight variants of a recurring native label keep independent shapes" {
    const t = std.testing;
    const a = t.allocator;
    var backend = @import("../apple_text.zig").AppleTextSystem.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const regular = try api.fontId(.{ .family = "Helvetica" });
    const bold = try api.fontId(.{ .family = "Helvetica", .weight = .BOLD });
    var runs = [_]l.FontRun{ .{ .font_id = bold, .len = 1 }, .{ .font_id = regular, .len = 5 } };
    const label = "Sample";
    const size = g.px(14);
    for (1..5) |prefix| {
        runs[0].len = prefix;
        runs[1].len = label.len - prefix;
        var line = try api.layoutLine(a, label, size, &runs);
        defer line.deinit(a);
        const key = backend.short_lines.probe(label, size, &runs).?;
        if (prefix == 1) {
            try t.expect(key.lookup() == null);
            continue;
        }
        const cached = key.lookup().?;
        try t.expectEqual(2, cached.runs.items.len);
        try t.expectEqual(prefix, cached.runs.items[0].glyphs.items().len);
        try t.expectEqual(prefix, cached.runs.items[1].glyphs.items()[0].index);
    }
    runs[0].len = 2;
    runs[1].len = label.len - 2;
    const previous = backend.short_lines.probe(label, size, &runs).?.lookup().?;
    try t.expectEqual(2, previous.runs.items[0].glyphs.items().len);
}

test "native short shapes are isolated from callers, new fonts and missing glyph reporting" {
    const t = std.testing;
    const a = t.allocator;
    var backend = @import("../apple_text.zig").AppleTextSystem.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.{ .family = "Helvetica" });
    const runs = [_]l.FontRun{.{ .font_id = id, .len = 5 }};
    const key = backend.short_lines.probe("Label", g.px(14), &runs).?;
    for (0..2) |_| {
        var line = try api.layoutLine(a, key.text, key.size, key.runs);
        defer line.deinit(a);
        line.runs.items[0].glyphs.buffer.items[0].id = .init(0);
    }
    const glyph = key.lookup().?.runs.items[0].glyphs.items()[0].id;
    try t.expect(glyph.value != 0);
    var hit = try api.layoutLine(a, key.text, key.size, key.runs);
    defer hit.deinit(a);
    try api.addFonts(&.{@embedFile("fixtures/GpuiTestFallback-Regular.ttf")});
    try t.expect(key.lookup() == null);
    try t.expectEqual(glyph, hit.runs.items[0].glyphs.items()[0].id);
    var system = try @import("../text_system.zig").TextSystem.init(a, t.io, api);
    defer system.deinit();
    system.enableMissingGlyphReporting();
    for (0..3) |_| {
        var line = try api.layoutLine(a, key.text, key.size, key.runs);
        defer line.deinit(a);
        try t.expectEqual(glyph, line.runs.items[0].glyphs.items()[0].id);
    }
    try t.expect(key.lookup() == null);
}

fn attributed(chars: []const u16) !Ref {
    // CFStringCreateWithCharacters preserves a leading U+FEFF and therefore
    // keeps Core Text's indices in the same space as the requested runs.
    const string = cf.CFStringCreateWithCharacters(null, chars.ptr, @intCast(chars.len)) orelse return error.OutOfMemory;
    defer cf.CFRelease(string);
    const result = cf.CFAttributedStringCreateMutable(null, 0) orelse return error.OutOfMemory;
    cf.CFAttributedStringReplaceString(result, .{}, string);
    return result;
}

// Keep Core Text responsible for canonical composition.
// Check each distinct pair against the actual sized face. A decomposed
// sequence can produce multiple positioned glyphs, a fallback run, or
// even a different source index from the precomposed character.
fn composePair(native: Ref, base: u16, mark: u16) ?u16 {
    const normalized = cf.CFStringCreateMutable(null, 0) orelse return null;
    defer cf.CFRelease(normalized);
    cf.CFStringAppendCharacters(normalized, &.{ base, mark }, 2);
    cf.CFStringNormalize(normalized, 2); // kCFStringNormalizationFormC
    if (cf.CFStringGetLength(normalized) != 1) return null;
    const composed = cf.CFStringGetCharacterAtIndex(normalized, 0);
    if (composed < 0xc0 or composed > 0xff) return null;
    var nominal: [3]u16 = undefined;
    if (!cf.CTFontGetGlyphsForCharacters(native, &.{ base, mark, composed }, &nominal, 3)) return null;
    const sample = attributed(&.{ base, mark, ' ', composed }) catch return null;
    defer cf.CFRelease(sample);
    cf.CFAttributedStringSetAttribute(sample, .init(0, 4), cf.kCTFontAttributeName, native);
    const line = cf.CTLineCreateWithAttributedString(sample) orelse return null;
    defer cf.CFRelease(line);
    const runs = cf.CTLineGetGlyphRuns(line);
    if (cf.count(runs) != 1) return null;
    const run = cf.at(runs, 0);
    if (cf.CTRunGetGlyphCount(run) != 3) return null;
    const face = cf.CFDictionaryGetValue(cf.CTRunGetAttributes(run), cf.kCTFontAttributeName) orelse return null;
    if (cf.CFEqual(face, native) == 0) return null;
    var ids: [3]u16 = undefined;
    var indices: [3]isize = undefined;
    var positions: [3]cf.Point = undefined;
    cf.CTRunGetGlyphs(run, .init(0, 3), &ids);
    cf.CTRunGetStringIndices(run, .init(0, 3), &indices);
    cf.CTRunGetPositions(run, .init(0, 3), &positions);
    if (ids[0] == 0 or ids[0] == 0xffff or ids[0] != ids[2] or ids[0] != nominal[2] or
        !std.mem.eql(isize, &indices, &.{ 0, 2, 3 })) return null;
    const advance = positions[1].x;
    if (advance <= 0 or cf.lineWidth(line) != advance * 3) return null;
    for (positions, 0..) |pos, i| {
        if (pos.y != 0 or pos.x != advance * @as(f64, @floatFromInt(i))) return null;
    }
    return composed;
}

// For long Latin lines, feeding Core Text canonical equivalents avoids
// invoking its combining-mark machinery on every character. Bound the
// number of probes per call. Do not modify the input until every cluster
// qualifies. The original UTF-8 remains authoritative for wrapping,
// hit testing and all byte indices exposed by LineLayout.
fn composeLatin(native: Ref, units: []u16, offsets: []usize) usize {
    const Pair = struct { base: u16, mark: u16, composed: u16 };
    var pairs: [16]Pair = undefined;
    var count: usize = 0;
    for (units, 0..) |ch, i| {
        if (ch >= 0x20 and ch <= 0x7e) continue;
        if (i == 0 or ch < 0x300 or ch > 0x36f) return units.len;
        const base = units[i - 1];
        if (!((base >= 'a' and base <= 'z') or (base >= 'A' and base <= 'Z'))) return units.len;
        for (pairs[0..count]) |pair| {
            if (pair.base == base and pair.mark == ch) break;
        } else {
            if (count == pairs.len) return units.len;
            pairs[count] = .{ .base = base, .mark = ch, .composed = undefined };
            count += 1;
        }
    }
    if (count == 0) return units.len;
    for (pairs[0..count]) |*pair| pair.composed = composePair(native, pair.base, pair.mark) orelse return units.len;
    var n: usize = 0;
    for (units, offsets, 0..) |ch, offset, i| {
        if (ch < 0x80) {
            units[n] = ch;
            offsets[n] = offset;
            n += 1;
        } else {
            for (pairs[0..count]) |pair| {
                if (pair.base == units[n - 1] and pair.mark == ch) {
                    units[n - 1] = pair.composed;
                    break;
                }
            } else unreachable;
        }
        std.debug.assert(n <= i + 1);
    }
    return n;
}

test "Apple composition keeps base byte offsets and unsupported clusters leave buffers intact" {
    const t = std.testing;
    var backend = @import("../apple_text.zig").AppleTextSystem.init(t.allocator, t.io);
    defer backend.deinit();
    const id = try backend.platform().fontId(.init("Menlo"));
    const face = try backend.state.get(id);
    var units = [_]u16{ 'e', 0x301, 's', ' ', 'n', 0x303, 'e', 0x301 };
    var offsets = [_]usize{ 0, 1, 3, 4, 5, 6, 8, 9 };
    if (face.compose_latin) {
        const n = composeLatin(face.native, &units, &offsets);
        try t.expectEqualSlices(u16, &.{ 0xe9, 's', ' ', 0xf1, 0xe9 }, units[0..n]);
        try t.expectEqualSlices(usize, &.{ 0, 3, 4, 5, 8 }, offsets[0..n]);
    }
    for ([_]u16{ 0x302, 0x200d, 0x5d0, 0xd83d, '\t' }) |unsupported| {
        var source = [_]u16{ 'e', 0x301, unsupported };
        var map = [_]usize{ 0, 1, 3 };
        const original = source;
        try t.expectEqual(source.len, composeLatin(face.native, &source, &map));
        try t.expectEqualSlices(u16, &original, &source);
        try t.expectEqualSlices(usize, &.{ 0, 1, 3 }, &map);
    }
}

fn paragraphStyle(native: Ref) !Ref {
    const space = try attributed(&.{' '});
    defer cf.CFRelease(space);
    cf.CFAttributedStringSetAttribute(space, .init(0, 1), cf.kCTFontAttributeName, native);
    const line = cf.CTLineCreateWithAttributedString(space) orelse return error.InvalidLine;
    defer cf.CFRelease(line);
    const interval = 4 * cf.lineWidth(line);
    const stops = try cf.array();
    defer cf.CFRelease(stops);
    const settings = [_]cf.Setting{
        .{ .spec = .tab_stops, .value_size = @sizeOf(Ref), .value = @ptrCast(&stops) },
        .{ .spec = .default_tab_interval, .value_size = @sizeOf(f64), .value = &interval },
    };
    return cf.CTParagraphStyleCreate(&settings, settings.len) orelse error.OutOfMemory;
}

const Requested = struct { end: usize, font: Ref, id: f.FontId };

fn sourceFor(requested: []const Requested, index: usize) ?Requested {
    var lo: usize = 0;
    var hi = requested.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (requested[mid].end <= index) lo = mid + 1 else hi = mid;
    }
    if (lo == requested.len) return null;
    return requested[lo];
}

/// Direct pointers are optional for every CTRun array independently.
/// Core Text can walk the glyph stream up to the requested start index
/// for every copy. Keep typical runs on the stack and batch longer copies
/// into a bounded scratch allocation shared by all runs on the line.
const Scratch = struct {
    const chunk = 128;
    const Large = std.MultiArrayList(struct { index: isize, glyph: u16, position: cf.Point });
    const max_chunk = 8192;
    indices: [chunk]isize = undefined,
    glyphs: [chunk]u16 = undefined,
    positions: [chunk]cf.Point = undefined,
};

const Output = struct {
    allocator: Allocator,
    state: *fonts.State,
    layout: *l.LineLayout,
    requested: []const Requested,
    offsets: ?[]const usize,
    units: usize,
    missing: std.ArrayList(usize) = .empty,
    report_missing: bool,
    exact_faces: bool = true,
    large: Scratch.Large = .empty,

    fn appendRun(self: *Output, run: Ref) !void {
        const count: usize = @intCast(cf.CTRunGetGlyphCount(run));
        if (count == 0) return;
        const native = cf.CFDictionaryGetValue(cf.CTRunGetAttributes(run), cf.kCTFontAttributeName) orelse return error.InvalidLine;
        if (cf.CFGetTypeID(native) != cf.CTFontGetTypeID()) return error.InvalidLine;
        const indices = cf.CTRunGetStringIndicesPtr(run);
        const glyphs = cf.CTRunGetGlyphsPtr(run);
        const positions = cf.CTRunGetPositionsPtr(run);
        var scratch = Scratch{};
        const copy = indices == null or glyphs == null or positions == null;
        const chunk = if (copy) @min(count, Scratch.max_chunk) else count;
        const large = copy and chunk > Scratch.chunk;
        if (large and self.large.len < chunk) {
            try self.large.setCapacity(self.allocator, chunk);
            self.large.len = chunk;
        }
        const buffers = self.large.slice();
        var id: f.FontId = undefined;
        var last_resort = false;
        var output: *l.ShapedGlyphs = undefined;
        var start: usize = 0;
        while (start < count) : (start += chunk) {
            const len = @min(count - start, chunk);
            const range = cf.Range.init(start, len);
            const ix = if (indices) |ptr| ptr[start..][0..len] else blk: {
                const values = if (large) buffers.items(.index) else &scratch.indices;
                cf.CTRunGetStringIndices(run, range, values.ptr);
                break :blk values[0..len];
            };
            const ids = if (glyphs) |ptr| ptr[start..][0..len] else blk: {
                const values = if (large) buffers.items(.glyph) else &scratch.glyphs;
                cf.CTRunGetGlyphs(run, range, values.ptr);
                break :blk values[0..len];
            };
            const points = if (positions) |ptr| ptr[start..][0..len] else blk: {
                const values = if (large) buffers.items(.position) else &scratch.positions;
                cf.CTRunGetPositions(run, range, values.ptr);
                break :blk values[0..len];
            };
            if (start == 0) {
                const source = if (ix[0] >= 0) sourceFor(self.requested, @intCast(ix[0])) else null;
                if (source != null and (source.?.font == native or cf.CFEqual(source.?.font, native) != 0)) {
                    // PostScript names alone cannot distinguish feature sets
                    // or variable weights on the same requested face.
                    id = source.?.id;
                } else {
                    self.exact_faces = false;
                    const name = try cf.fontName(self.allocator, native, cf.kCTFontPostScriptNameKey) orelse &.{};
                    defer self.allocator.free(name);
                    last_resort = std.mem.eql(u8, name, fonts.last_resort);
                    id = try self.state.idForNative(native, name);
                }
                const runs = &self.layout.runs;
                if (runs.items.len == 0 or !runs.items[runs.items.len - 1].font_id.eql(id)) {
                    if (runs.items.len != 0 and runs.items[runs.items.len - 1].glyphs.items().len == 0) {
                        runs.items[runs.items.len - 1].font_id = id;
                    } else try runs.append(self.allocator, .{ .font_id = id });
                }
                output = &runs.items[runs.items.len - 1].glyphs;
                try output.buffer.ensureUnusedCapacity(self.allocator, count);
            }
            const info = self.state.fonts.items[id.value].info;
            const has_color = info.color_glyphs.len != 0;
            const offsets = self.offsets;
            var order = output.order;
            var x_ordered = output.x_ordered;
            var has_prev = output.buffer.items.len != 0;
            var prev_index: usize = if (has_prev) output.buffer.items[output.buffer.items.len - 1].index else 0;
            var prev_x: f32 = if (has_prev) output.buffer.items[output.buffer.items.len - 1].position.x.value else 0;
            defer {
                output.order = order;
                output.x_ordered = x_ordered;
            }
            for (ix, ids, points) |unit, glyph, point| {
                if (glyph == 0xffff) continue; // kCGFontIndexInvalid, e.g. BOM
                if (unit < 0 or unit >= self.units) return error.InvalidGlyphIndex;
                const index: usize = @intCast(unit);
                const byte = if (offsets) |map| map[index] else index;
                if (glyph == 0) self.exact_faces = false;
                if (self.report_missing and (last_resort or glyph == 0)) try self.missing.append(self.allocator, byte);
                const x_val: f32 = @floatCast(point.x);
                if (has_prev) {
                    if (order != .unordered) {
                        const step: l.GlyphIndexOrder = if (prev_index < byte) .ascending else if (prev_index > byte) .descending else .constant;
                        if (order == .constant) {
                            order = step;
                        } else if (step != .constant and order != step) {
                            order = .unordered;
                        }
                    }
                    if (x_ordered and !(std.math.isFinite(x_val) and prev_x <= x_val)) x_ordered = false;
                } else {
                    if (x_ordered and !std.math.isFinite(x_val)) x_ordered = false;
                    has_prev = true;
                }
                prev_index = byte;
                prev_x = x_val;
                output.buffer.appendAssumeCapacity(.{
                    .id = .init(glyph),
                    .position = .{ .x = g.px(x_val), .y = g.px(@floatCast(-point.y)) },
                    .index = byte,
                    .is_emoji = if (has_color) info.isColorGlyph(.init(glyph)) else false,
                });
            }
        }
    }
};

fn getOrInsertTab(backend: anytype, key: raster.Key, font: Ref) !TabEntry {
    if (backend.tabs.get(key)) |entry| return entry;
    try backend.tabs.ensureUnusedCapacity(backend.allocator, 1);
    const style = try paragraphStyle(font);
    errdefer cf.CFRelease(style);
    const attrs = try cf.dictionary(&.{ cf.kCTFontAttributeName, cf.kCTParagraphStyleAttributeName }, &.{ font, style });
    const entry = TabEntry{ .style = style, .attrs = attrs, .font = font };
    backend.tabs.putAssumeCapacityNoClobber(key, entry);
    return entry;
}

// Hold one sized-font reference per exact key during short attributed
// lines. The global sized cache can be evicted by concurrent drawing, so
// these references stay live through shaping and all run comparisons.
// In particular, the adjacent-size ligature barrier remains part of the key.
const ShortFonts = struct {
    const Item = struct { key: raster.Key, font: Ref };
    items: [ShortLines.max_runs]Item = undefined,
    len: usize = 0,

    fn acquire(self: *ShortFonts, backend: anytype, key: raster.Key, native: Ref) !Ref {
        for (self.items[0..self.len]) |*item| {
            if (item.key.id.eql(key.id) and item.key.bits == key.bits) return item.font;
        }
        const font = backend.sized.lookup(backend.io, key) orelse try backend.sized.insert(backend.allocator, backend.io, key, native);
        self.items[self.len] = .{ .key = key, .font = font };
        self.len += 1;
        return font;
    }

    fn deinit(self: *ShortFonts) void {
        for (self.items[0..self.len]) |*item| cf.CFRelease(item.font);
    }
};

/// Called under the backend state lock. The returned line and any batch
/// transferred to the sink own their storage independently of Core Text.
pub fn layoutLine(backend: anytype, receiver: ?f.MissingGlyphSink, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
    try raster.validateSize(size);
    const probe = if (receiver == null) backend.short_lines.probe(text, size, runs) else null;
    if (probe) |key| if (key.lookup()) |cached| return cached.clone(a);
    var result = l.LineLayout{ .len = text.len, .font_size = size };
    errdefer result.deinit(a);

    var stack_units: [256]u16 = undefined;
    const units = if (text.len <= stack_units.len) stack_units[0..text.len] else try a.alloc(u16, text.len);
    defer if (text.len > stack_units.len) a.free(units);
    var ascii_len: usize = 0;
    while (ascii_len < text.len and text[ascii_len] < 0x80) : (ascii_len += 1) {
        units[ascii_len] = text[ascii_len];
    }
    var unit_count = if (ascii_len == text.len)
        text.len
    else
        ascii_len + try std.unicode.utf8ToUtf16Le(units[ascii_len..], text[ascii_len..]);

    // Provide constant-time random access for RTL text and reordered marks.
    // For all-ASCII text UTF-16 offsets already equal UTF-8 byte indices.
    var stack_offsets: [256]usize = undefined;
    const offsets: ?[]usize = if (unit_count == text.len) null else if (unit_count <= stack_offsets.len) stack_offsets[0..unit_count] else try a.alloc(usize, unit_count);
    defer if (offsets != null and offsets.?.len > stack_offsets.len) a.free(offsets.?);
    if (offsets) |map| {
        for (0..ascii_len) |idx| map[idx] = idx;
        var i: usize = ascii_len;
        for (text[ascii_len..], ascii_len..) |byte, index| {
            if (byte & 0xc0 == 0x80) continue;
            map[i] = index;
            i += 1;
            if (byte >= 0xf0) {
                map[i] = index;
                i += 1;
            }
        }
        std.debug.assert(i == unit_count);
    }
    var stack_requests: [ShortLines.max_runs]Requested = undefined;
    const on_stack = runs.len <= 8 or probe != null;
    const requested = if (on_stack) stack_requests[0..runs.len] else try a.alloc(Requested, runs.len);
    defer if (!on_stack) a.free(requested);
    var short_fonts: ShortFonts = .{};
    defer short_fonts.deinit();
    var retained: usize = 0;
    defer for (requested[0..retained]) |entry| cf.CFRelease(entry.font);

    var start: usize = 0;
    const string: Ref = if (runs.len == 1 and runs[0].len == text.len and unit_count != 0) blk: {
        const run = runs[0];
        const loaded = try backend.state.get(run.font_id);
        const metrics = loaded.metrics;
        const scale = size.value / @as(f32, @floatFromInt(metrics.units_per_em));
        result.ascent.value = @max(result.ascent.value, metrics.ascent * scale);
        result.descent.value = @max(result.descent.value, -metrics.descent * scale);
        const key = raster.Key.init(run.font_id, size);
        const tab = backend.tabs.get(key) orelse tab_blk: {
            const font = backend.sized.lookup(backend.io, key) orelse try backend.sized.insert(backend.allocator, backend.io, key, loaded.native);
            defer cf.CFRelease(font);
            break :tab_blk try getOrInsertTab(backend, key, font);
        };
        // tab.font is retained by tab.attrs under backend.lock for the life of this call.
        if (unit_count > stack_units.len and receiver == null and loaded.compose_latin) {
            if (offsets) |map| unit_count = composeLatin(tab.font, units[0..unit_count], map);
            if (loaded.fixed_latin) |letters| {
                if (try letters.emit(a, tab.font, tab.attrs, run.font_id, units[0..unit_count], offsets, &result)) return result;
            }
        }
        requested[0] = .{ .end = unit_count, .font = tab.font, .id = run.font_id };
        const cf_str = cf.CFStringCreateWithCharacters(null, units.ptr, @intCast(unit_count)) orelse return error.OutOfMemory;
        defer cf.CFRelease(cf_str);
        start = text.len;
        break :blk cf.CFAttributedStringCreate(null, cf_str, tab.attrs) orelse return error.OutOfMemory;
    } else blk: {
        const mutable = try attributed(units[0..unit_count]);
        errdefer cf.CFRelease(mutable);
        var utf16: usize = 0;
        var nudge = false;
        for (runs, requested) |run, *entry| {
            if (run.len > text.len - start) return error.InvalidFontRun;
            const end = start + run.len;
            if (end < text.len and text[end] & 0xc0 == 0x80) return error.InvalidFontRun;
            const bytes = text[start..end];
            const len = if (offsets == null) bytes.len else if (end == text.len) unit_count - utf16 else try std.unicode.calcUtf16LeLen(bytes);
            const loaded = try backend.state.get(run.font_id);
            const metrics = loaded.metrics;
            const scale = size.value / @as(f32, @floatFromInt(metrics.units_per_em));
            result.ascent.value = @max(result.ascent.value, metrics.ascent * scale);
            result.descent.value = @max(result.descent.value, -metrics.descent * scale);

            // Alternating by one f32 ULP breaks ligatures across runs even
            // when both resolve to the same fallback. SF tracks by exact size.
            const actual = if (nudge) g.px(std.math.nextAfter(f32, size.value, std.math.inf(f32))) else size;
            try raster.validateSize(actual);
            const key = raster.Key.init(run.font_id, actual);
            const font = if (probe != null)
                try short_fonts.acquire(backend, key, loaded.native)
            else owned: {
                const ref = backend.sized.lookup(backend.io, key) orelse try backend.sized.insert(backend.allocator, backend.io, key, loaded.native);
                retained += 1;
                break :owned ref;
            };
            entry.* = .{ .end = utf16 + len, .font = font, .id = run.font_id };
            if (len > 0) {
                cf.CFAttributedStringSetAttribute(mutable, .init(utf16, len), cf.kCTFontAttributeName, font);
                if (utf16 != 0 or !std.mem.eql(u8, bytes, "\u{feff}")) nudge = !nudge;
            }
            start = end;
            utf16 += len;
        }
        if (runs.len != 0) {
            const key = raster.Key.init(runs[0].font_id, size);
            const tab = try getOrInsertTab(backend, key, requested[0].font);
            if (unit_count != 0) cf.CFAttributedStringSetAttribute(mutable, .init(0, unit_count), cf.kCTParagraphStyleAttributeName, tab.style);
        }
        break :blk mutable;
    };
    defer cf.CFRelease(string);
    const line = cf.CTLineCreateWithAttributedString(string) orelse return error.InvalidLine;
    defer cf.CFRelease(line);
    const native_runs = cf.CTLineGetGlyphRuns(line);
    try result.runs.ensureTotalCapacity(a, cf.count(native_runs));
    var output = Output{
        .allocator = a,
        .state = &backend.state,
        .layout = &result,
        .requested = requested,
        .offsets = offsets,
        .units = unit_count,
        .report_missing = receiver != null,
    };
    defer output.missing.deinit(a);
    defer output.large.deinit(a);
    for (0..cf.count(native_runs)) |i| try output.appendRun(cf.at(native_runs, i));
    if (result.runs.getLastOrNull()) |last| {
        if (last.glyphs.items().len == 0) {
            var empty = result.runs.pop().?;
            empty.deinit(a);
        }
    }
    result.width.value = @floatCast(cf.lineWidth(line));
    if (receiver) |sink| {
        const reports = try f.MissingGlyph.forTextIndices(a, text, runs, output.missing.items, &backend.state);
        if (reports.len != 0) sink.report(a, reports);
    } else if (output.exact_faces and start == text.len) {
        // A cache allocation failure must not discard a valid native result.
        if (probe) |key| key.remember(backend.allocator, &result) catch {};
    }
    return result;
}

test "short shapes bound allocation bytes, not just entry count, through collisions and failed replacement" {
    const t = std.testing;
    var counted = t.FailingAllocator.init(t.allocator, .{});
    const a = counted.allocator();
    var cache: ShortLines = .{};
    defer cache.clear(a);
    // Use all the input and output limits at once. These source slices
    // borrow test storage. Only the cache and caller clones own allocations.
    var bytes: [ShortLines.max_bytes]u8 = @splat('a');
    var runs: [ShortLines.max_runs]l.FontRun = undefined;
    var output: [runs.len]l.ShapedRun = undefined;
    var glyphs: [bytes.len]l.ShapedGlyph = undefined;
    const stride = bytes.len / runs.len;
    for (&glyphs, 0..) |*glyph, i| {
        glyph.* = .{ .id = .init(@intCast(i + 1)), .index = i, .position = .init(g.px(@floatFromInt(i)), g.px(-0.0)) };
    }
    for (&runs, &output, 0..) |*run, *shaped, i| {
        run.* = .{ .font_id = .init(i % 2), .len = stride };
        shaped.* = .{
            .font_id = run.font_id,
            .glyphs = .fromVec(.fromOwnedSlice(glyphs[i * stride ..][0..stride])),
        };
    }
    const line = l.LineLayout{ .font_size = g.px(14), .len = bytes.len, .runs = .fromOwnedSlice(&output) };
    const key = cache.probe(&bytes, line.font_size, &runs).?;
    try key.remember(a, &line);
    try t.expectEqual(0, counted.allocations);
    try key.remember(a, &line);
    try t.expectEqual(2, counted.allocations);
    const bucket = &cache.table.?[key.hash % ShortLines.bucket_count];
    const entry_bytes = bucket.bytes;
    const capacity = @min(bucket.entries.len, ShortLines.bucket_bytes / entry_bytes);
    try t.expect(capacity < bucket.entries.len);
    var held = try key.lookup().?.clone(t.allocator);
    defer held.deinit(t.allocator);

    // Keep hash and bucket fixed while varying the last font boundary.
    for (1..16) |i| {
        const previous = runs[runs.len - 1].font_id;
        runs[runs.len - 1].font_id = .init(i + 2);
        try t.expect(key.lookup() == null);
        if (i == 5) {
            const used = bucket.bytes;
            counted.fail_index = counted.alloc_index;
            try t.expectError(error.OutOfMemory, key.remember(a, &line));
            counted.fail_index = std.math.maxInt(usize);
            try t.expectEqual(used, bucket.bytes);
            runs[runs.len - 1].font_id = previous;
            try t.expect(key.lookup() != null);
            runs[runs.len - 1].font_id = .init(i + 2);
        }
        const before = counted.allocations;
        try key.remember(a, &line);
        try t.expectEqual(before + 1, counted.allocations);
        try t.expectEqual(@min(i + 1, capacity), bucket.len);
        try t.expectEqual(bucket.len * entry_bytes, bucket.bytes);
        try t.expect(bucket.bytes <= ShortLines.bucket_bytes);
        try t.expectEqual(@sizeOf(ShortLines.Table) + bucket.bytes, counted.allocated_bytes - counted.freed_bytes);
        try t.expect(counted.allocated_bytes - counted.freed_bytes <= ShortLines.max_retained_bytes);
        try t.expect(key.lookup() != null);
    }
    bytes[0] = 'z';
    try t.expect(key.lookup() == null);
    cache.clear(a);
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    try t.expectEqualSlices(l.ShapedGlyph, glyphs[0..stride], held.runs.items[0].glyphs.items());
    const extra: [ShortLines.max_runs + 1]l.FontRun = @splat(runs[0]);
    try t.expect(cache.probe(&bytes, line.font_size, &extra) == null);
}

test "short native attributed shapes match uncached Core Text through adjacent sizes and empty runs" {
    const t = std.testing;
    const a = t.allocator;
    var backend = @import("../apple_text.zig").AppleTextSystem.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    var system = try @import("../text_system.zig").TextSystem.init(a, t.io, api);
    defer system.deinit();
    const regular = try api.fontId(.{ .family = "Helvetica" });
    const bold = try api.fontId(.{ .family = "Helvetica", .weight = .BOLD });
    const bytes = "AV office fi fl brief 12345 -> end";
    var runs: [ShortLines.max_runs]l.FontRun = undefined;
    for ([_]usize{ 9, 17, runs.len }) |count| {
        var consumed: usize = 0;
        for (runs[0..count], 0..) |*run, i| {
            const len = if (i + 1 == count) bytes.len - consumed else @as(usize, @intFromBool(i % 7 != 0));
            run.* = .{ .font_id = if (i % 5 == 2) bold else regular, .len = len };
            consumed += len;
        }
        for ([_]f32{ 12, 17.25 }) |pt| {
            const size = g.px(pt);
            const key = backend.short_lines.probe(bytes, size, runs[0..count]).?;
            var cold = try api.layoutLine(a, bytes, size, key.runs);
            defer cold.deinit(a);
            var admitted = try api.layoutLine(a, bytes, size, key.runs);
            defer admitted.deinit(a);
            try t.expect(key.lookup() != null);
            var hit = try api.layoutLine(a, bytes, size, key.runs);
            defer hit.deinit(a);
            // Reporting bypasses both short paths and clears cached shapes.
            system.enableMissingGlyphReporting();
            defer system.disableMissingGlyphReporting();
            try t.expect(key.lookup() == null);
            var original = try api.layoutLine(a, bytes, size, key.runs);
            defer original.deinit(a);
            for ([_]*const l.LineLayout{ &cold, &admitted, &hit }) |actual| {
                try t.expectEqual(original.len, actual.len);
                try t.expectEqual(original.width, actual.width);
                try t.expectEqual(original.ascent, actual.ascent);
                try t.expectEqual(original.descent, actual.descent);
                try t.expectEqual(original.runs.items.len, actual.runs.items.len);
                for (original.runs.items, actual.runs.items) |*expected, *got| {
                    try t.expectEqual(expected.font_id, got.font_id);
                    try t.expectEqual(expected.glyphs.order, got.glyphs.order);
                    try t.expectEqual(expected.glyphs.x_ordered, got.glyphs.x_ordered);
                    try t.expectEqualSlices(l.ShapedGlyph, expected.glyphs.items(), got.glyphs.items());
                }
            }
        }
    }
}

test "a short line holds one native reference per exact face and size across global font eviction" {
    const t = std.testing;
    var backend = @import("../apple_text.zig").AppleTextSystem.init(t.allocator, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.{ .family = "Helvetica" });
    const base = (try backend.state.get(id)).native;
    var refs: ShortFonts = .{};
    defer refs.deinit();
    const size = g.px(13.5);
    const normal = raster.Key.init(id, size);
    const nudged = raster.Key.init(id, g.px(std.math.nextAfter(f32, size.value, std.math.inf(f32))));
    const first = try refs.acquire(&backend, normal, base);
    const second = try refs.acquire(&backend, nudged, base);
    backend.sized.clear();
    try t.expectEqual(first, try refs.acquire(&backend, normal, base));
    try t.expectEqual(second, try refs.acquire(&backend, nudged, base));
    try t.expectEqual(2, refs.len);
    try t.expectEqual(0, backend.sized.fonts.count());
    try t.expectEqual(cf.CTFontGetTypeID(), cf.CFGetTypeID(first));
    try t.expectEqual(cf.CTFontGetTypeID(), cf.CFGetTypeID(second));
}
