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

pub const Tabs = std.AutoHashMapUnmanaged(raster.Key, Ref);

/// Bounded, backend-local reuse for recurring short labels with different
/// font runs. The frame cache still owns wrapping, placement and replay.
/// Only fully resolved faces qualify. A second observation of a label at
/// the same size admits its style variants (for example, search matches),
/// so streaming edits do not continually allocate or evict useful shapes.
/// All access, including invalidation, is under the backend's state lock.
pub const ShortLines = struct {
    const max_bytes = 128;
    const max_runs = 8;
    // Separate admission from eviction. A scrolling document can change
    // the observations without displacing the working set. Each bucket
    // holds four independent shapes in most-recently-used order.
    const Bucket = struct {
        entries: [4]?*Entry = @splat(null),

        fn promote(self: *Bucket, index: usize, entry: *Entry) void {
            std.mem.copyBackwards(?*Entry, self.entries[1..][0..index], self.entries[0..index]);
            self.entries[0] = entry;
        }
    };
    observed: [256]u64 = @splat(0),
    buckets: [64]Bucket = @splat(.{}),

    const Entry = struct {
        hash: u64,
        text: []const u8,
        runs: []const l.FontRun,
        layout: l.LineLayout,

        fn destroy(self: *Entry, a: Allocator) void {
            self.layout.deinit(a);
            a.free(self.runs);
            a.free(self.text);
            a.destroy(self);
        }
    };

    fn runBytes(runs: []const l.FontRun) []const u8 {
        comptime std.debug.assert(std.meta.hasUniqueRepresentation(l.FontRun));
        return std.mem.sliceAsBytes(runs);
    }

    const Probe = struct {
        observed: *u64,
        label: u64,
        bucket: *Bucket,
        hash: u64,
        text: []const u8,
        size: g.Pixels,
        runs: []const l.FontRun,

        fn lookup(self: Probe) ?*const l.LineLayout {
            for (self.bucket.entries, 0..) |item, index| {
                const entry = item orelse break;
                // Hash collisions can influence admission, never equality.
                if (entry.hash != self.hash or !self.size.eql(entry.layout.font_size) or
                    !std.mem.eql(u8, self.text, entry.text) or
                    !std.mem.eql(u8, runBytes(self.runs), runBytes(entry.runs))) continue;
                if (index != 0) self.bucket.promote(index, entry);
                return &entry.layout;
            }
            return null;
        }

        fn remember(self: Probe, a: Allocator, layout: *const l.LineLayout) !void {
            if (layout.runs.items.len == 0 or layout.runs.items.len > max_runs) return;
            var glyphs: usize = 0;
            for (layout.runs.items) |*run| glyphs += run.glyphs.items().len;
            if (glyphs > max_bytes) return;
            if (self.observed.* != self.label) {
                self.observed.* = self.label;
                return;
            }
            const entry = try a.create(Entry);
            errdefer a.destroy(entry);
            entry.hash = self.hash;
            entry.text = try a.dupe(u8, self.text);
            errdefer a.free(entry.text);
            entry.runs = try a.dupe(l.FontRun, self.runs);
            errdefer a.free(entry.runs);
            entry.layout = try layout.clone(a);
            const last = self.bucket.entries.len - 1;
            if (self.bucket.entries[last]) |old| old.destroy(a);
            self.bucket.promote(last, entry);
        }
    };

    fn probe(self: *ShortLines, text: []const u8, size: g.Pixels, runs: []const l.FontRun) ?Probe {
        if (text.len == 0 or text.len > max_bytes or runs.len == 0 or runs.len > max_runs) return null;
        const label = std.hash.Wyhash.hash(size.bits(), text);
        const hash = std.hash.Wyhash.hash(label, runBytes(runs));
        return .{
            .observed = &self.observed[label % self.observed.len],
            .label = label,
            .bucket = &self.buckets[hash % self.buckets.len],
            .hash = hash,
            .text = text,
            .size = size,
            .runs = runs,
        };
    }

    pub fn clear(self: *ShortLines, a: Allocator) void {
        for (&self.buckets) |*bucket| {
            for (bucket.entries) |item| if (item) |entry| entry.destroy(a);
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
                if (source != null and cf.CFEqual(source.?.font, native) != 0) {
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
            for (ix, ids, points) |unit, glyph, point| {
                if (glyph == 0xffff) continue; // kCGFontIndexInvalid, e.g. BOM
                if (unit < 0 or unit >= self.units) return error.InvalidGlyphIndex;
                const index: usize = @intCast(unit);
                const byte = if (self.offsets) |map| map[index] else index;
                if (glyph == 0) self.exact_faces = false;
                if (self.report_missing and (last_resort or glyph == 0)) try self.missing.append(self.allocator, byte);
                try output.push(self.allocator, .{
                    .id = .init(glyph),
                    .position = .{ .x = g.px(@floatCast(point.x)), .y = g.px(@floatCast(-point.y)) },
                    .index = byte,
                    .is_emoji = info.isColorGlyph(.init(glyph)),
                });
            }
        }
    }
};

/// Called under the backend state lock. The returned line and any batch
/// transferred to the sink own their storage independently of Core Text.
pub fn layoutLine(backend: anytype, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
    try raster.validateSize(size);
    const probe = if (backend.sink == null) backend.short_lines.probe(text, size, runs) else null;
    if (probe) |key| if (key.lookup()) |cached| return cached.clone(a);
    var result = l.LineLayout{ .len = text.len, .font_size = size };
    errdefer result.deinit(a);

    var stack_units: [256]u16 = undefined;
    const units = if (text.len <= stack_units.len) stack_units[0..text.len] else try a.alloc(u16, text.len);
    defer if (text.len > stack_units.len) a.free(units);
    const unit_count = try std.unicode.utf8ToUtf16Le(units, text);
    const string = try attributed(units[0..unit_count]);
    defer cf.CFRelease(string);

    // Provide constant-time random access for RTL text and reordered marks.
    // For all-ASCII text UTF-16 offsets already equal UTF-8 byte indices.
    var stack_offsets: [256]usize = undefined;
    const offsets: ?[]usize = if (unit_count == text.len) null else if (unit_count <= stack_offsets.len) stack_offsets[0..unit_count] else try a.alloc(usize, unit_count);
    defer if (offsets != null and unit_count > stack_offsets.len) a.free(offsets.?);
    if (offsets) |map| {
        var i: usize = 0;
        for (text, 0..) |byte, index| {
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
    var stack_requests: [8]Requested = undefined;
    const requested = if (runs.len <= stack_requests.len) stack_requests[0..runs.len] else try a.alloc(Requested, runs.len);
    defer if (runs.len > stack_requests.len) a.free(requested);
    var retained: usize = 0;
    defer for (requested[0..retained]) |entry| cf.CFRelease(entry.font);

    var start: usize = 0;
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
        const font = backend.sized.lookup(backend.io, key) orelse try backend.sized.insert(backend.allocator, backend.io, key, loaded.native);
        entry.* = .{ .end = utf16 + len, .font = font, .id = run.font_id };
        retained += 1;
        if (len > 0) {
            cf.CFAttributedStringSetAttribute(string, .init(utf16, len), cf.kCTFontAttributeName, font);
            if (utf16 != 0 or !std.mem.eql(u8, bytes, "\u{feff}")) nudge = !nudge;
        }
        start = end;
        utf16 += len;
    }

    if (runs.len != 0) {
        const key = raster.Key.init(runs[0].font_id, size);
        const style = backend.tabs.get(key) orelse blk: {
            try backend.tabs.ensureUnusedCapacity(backend.allocator, 1);
            const value = try paragraphStyle(requested[0].font);
            backend.tabs.putAssumeCapacityNoClobber(key, value);
            break :blk value;
        };
        if (unit_count != 0) cf.CFAttributedStringSetAttribute(string, .init(0, unit_count), cf.kCTParagraphStyleAttributeName, style);
    }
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
        .report_missing = backend.sink != null,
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
    if (backend.sink) |sink| {
        const reports = try f.MissingGlyph.forTextIndices(a, text, runs, output.missing.items, &backend.state);
        if (reports.len != 0) sink.report(a, reports);
    } else if (output.exact_faces and start == text.len) {
        // A cache allocation failure must not discard a valid native result.
        if (probe) |key| key.remember(backend.allocator, &result) catch {};
    }
    return result;
}
