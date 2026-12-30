//! A bounded independence check for horizontal fixed-pitch Latin text.
//! This is used only after the installed-face, feature, tracking, kerning,
//! fallback, variation and canonical-composition checks in open_type.zig.
const std = @import("std");
const cf = @import("native.zig");
const ot = @import("../font/opentype.zig");
const f = @import("../font.zig");
const l = @import("../line_layout.zig");
const g = @import("../geometry.zig");

const repertoire = blk: {
    var chars: [95 + 64]u16 = undefined;
    for (chars[0..95], 0x20..) |*ch, i| ch.* = @intCast(i);
    for (chars[95..], 0xc0..) |*ch, i| ch.* = @intCast(i);
    break :blk chars;
};

/// Immutable face metadata. Each bit denotes one unsafe adjacency. There
/// are no stored lines, clusters, positions, sizes or shaping results.
pub const Alphabet = struct {
    const Symbol = struct { nominal: u16 = 0, before: u8 = 0, after: u8 = 0 };
    symbols: [256]Symbol = @splat(.{}),
    blocked: u8 = 0,

    pub fn init(font: cf.Ref) ?Alphabet {
        var glyphs: [repertoire.len]u16 = undefined;
        if (!cf.CTFontGetGlyphsForCharacters(font, &repertoire, &glyphs, glyphs.len)) return null;
        var result: Alphabet = .{};
        for (repertoire, glyphs) |ch, id| {
            if (id == 0 or id == 0xffff) return null;
            result.symbols[ch].nominal = id;
        }
        return result;
    }

    fn block(self: *Alphabet, a: u16, b: u16) bool {
        if (self.symbols[a].before & self.symbols[b].after != 0) return true;
        if (self.blocked == 8) return false;
        const bit = @as(u8, 1) << @intCast(self.blocked);
        self.symbols[a].before |= bit;
        self.symbols[b].after |= bit;
        self.blocked += 1;
        return true;
    }

    /// Inspect every morx ligature machine, even a default-off feature. From
    /// either initial state a letter can do nothing or remember itself.
    /// After a remembered letter the next transition must return to state
    /// zero with no action, optionally reprocessing the current letter.
    /// Refuse every other pair, including transitions to longer contexts.
    /// Thus no accepted string can reach a ligature action in any subtable.
    pub fn inspect(self: *Alphabet, bytes: []const u8) bool {
        const machine = Machine.read(bytes) orelse return false;
        var classes: [repertoire.len]u16 = undefined;
        for (repertoire, &classes) |ch, *class| {
            class.* = machine.classOf(self.symbols[ch].nominal) orelse return false;
        }
        // End of text and end of line cannot themselves start a match.
        for ([_]u16{ 0, 3 }) |end| {
            if (machine.move(0, end) != 0 or machine.move(1, end) != 0) return false;
        }
        for (repertoire, classes) |a, first| {
            const start = machine.move(0, first) orelse return false;
            if (machine.move(1, first) != start) return false;
            if (start == 0) continue;
            const next: u16 = @intCast(start >> 16);
            if (next < 2 or start & 0xffff != 0x8000) return false;
            for ([_]u16{ 0, 3 }) |end| {
                if (!Machine.resets(machine.move(next, end) orelse return false)) return false;
            }
            for (repertoire, classes) |b, second| {
                const step = machine.move(next, second) orelse return false;
                if (!Machine.resets(step) and !self.block(a, b)) return false;
            }
        }
        return true;
    }

    pub const Sample = [repertoire.len + 1]u16;

    /// Admission and sample construction use no native calls. The verifier
    /// exercises this same scan on every supported platform.
    pub inline fn collect(self: *const Alphabet, units: []const u16, sample: *Sample) ?usize {
        sample[0] = ' ';
        var n: usize = 1;
        var seen: [256]bool = @splat(false);
        var previous: u8 = 0;
        for (units) |ch| {
            if (ch >= self.symbols.len) return null;
            const symbol = self.symbols[ch];
            if (symbol.nominal == 0 or previous & symbol.after != 0) return null;
            previous = symbol.before;
            if (!seen[ch]) {
                if (n == sample.len) return null;
                sample[n] = ch;
                n += 1;
                seen[ch] = true;
            }
        }
        return if (n < 2) null else n;
    }

    /// Revalidate the distinct alphabet against Core Text on the actual
    /// sized face for every line. Use exactly the original attributes.
    fn probe(self: *const Alphabet, native: cf.Ref, attrs: cf.Ref, units: []const u16) ?f32 {
        var sample: Sample = undefined;
        const n = self.collect(units, &sample) orelse return null;
        const str = cf.CFStringCreateWithCharacters(null, &sample, @intCast(n)) orelse return null;
        defer cf.CFRelease(str);
        const text = cf.CFAttributedStringCreate(null, str, attrs) orelse return null;
        defer cf.CFRelease(text);
        const line = cf.CTLineCreateWithAttributedString(text) orelse return null;
        defer cf.CFRelease(line);
        const runs = cf.CTLineGetGlyphRuns(line);
        if (cf.count(runs) != 1) return null;
        const run = cf.at(runs, 0);
        if (cf.CTRunGetGlyphCount(run) != n) return null;
        const face = cf.CFDictionaryGetValue(cf.CTRunGetAttributes(run), cf.kCTFontAttributeName) orelse return null;
        if (cf.CFEqual(face, native) == 0) return null;
        var ids: [sample.len]u16 = undefined;
        var ix: [sample.len]isize = undefined;
        var pos: [sample.len]cf.Point = undefined;
        const range = cf.Range.init(0, n);
        cf.CTRunGetGlyphs(run, range, &ids);
        cf.CTRunGetStringIndices(run, range, &ix);
        cf.CTRunGetPositions(run, range, &pos);
        const step = exactAdvance(pos[1].x, units.len) orelse return null;
        for (sample[0..n], 0..) |ch, i| {
            if (ix[i] != i or ids[i] != self.symbols[ch].nominal or pos[i].y != 0 or
                pos[i].x != pos[1].x * @as(f64, @floatFromInt(i))) return null;
        }
        if (cf.lineWidth(line) != pos[1].x * @as(f64, @floatFromInt(n))) return null;
        return step;
    }

    /// Failure to prove independence leaves the output untouched. The
    /// original UTF-8 byte offsets survive both composition and wrapping.
    pub noinline fn emit(self: *const Alphabet, allocator: std.mem.Allocator, native: cf.Ref, attrs: cf.Ref, id: f.FontId, units: []const u16, offsets: ?[]const usize, out: *l.LineLayout) !bool {
        const step = self.probe(native, attrs, units) orelse return false;
        std.debug.assert(out.runs.items.len == 0);
        try out.runs.ensureTotalCapacity(allocator, 1);
        var glyphs = try l.ShapedGlyphs.withCapacity(allocator, units.len);
        glyphs.order = if (units.len > 1) .ascending else .constant;
        for (units, 0..) |ch, i| {
            glyphs.buffer.appendAssumeCapacity(.{
                .id = .init(self.symbols[ch].nominal),
                .index = if (offsets) |map| map[i] else i,
                .position = .{ .x = g.px(step * @as(f32, @floatFromInt(i))), .y = g.px(-0.0) },
            });
        }
        out.runs.appendAssumeCapacity(.{ .font_id = id, .glyphs = glyphs });
        out.width = g.px(step * @as(f32, @floatFromInt(units.len)));
        return true;
    }
};

/// Require every prefix width to be exactly representable, including the
/// total. Strip powers of two from the significand, then bound its largest
/// integer multiple by the 24-bit precision of a normal f32.
fn exactAdvance(x: f64, count: usize) ?f32 {
    const step: f32 = @floatCast(x);
    if (!std.math.isNormal(step) or step <= 0 or step != x) return null;
    const bits: u32 = @bitCast(step);
    const mantissa = (bits & 0x7fffff) | 0x800000;
    const odd = mantissa >> @intCast(@ctz(mantissa));
    if (count > 0x1000000 / odd or !std.math.isFinite(step * @as(f32, @floatFromInt(count)))) return null;
    return step;
}

/// AAT extended state table with a format-6 class lookup and 6-byte
/// ligature entries. Unknown formats and malformed offsets fail closed.
const Machine = struct {
    columns: usize,
    classes: []const u8,
    states: []const u8,
    entries: []const u8,

    fn read(bytes: []const u8) ?Machine {
        if (bytes.len < 28) return null;
        const cols: usize = ot.be32(bytes, 0);
        const lookup: usize = ot.be32(bytes, 4);
        const states: usize = ot.be32(bytes, 8);
        const entries: usize = ot.be32(bytes, 12);
        const actions: usize = ot.be32(bytes, 16);
        const components: usize = ot.be32(bytes, 20);
        const ligatures: usize = ot.be32(bytes, 24);
        if (cols < 4 or cols > 65536 or lookup < 28 or lookup > states or states > entries or
            entries > actions or actions > components or components > ligatures or ligatures > bytes.len) return null;
        const classes = bytes[lookup..states];
        if (classes.len < 16 or ot.be16(classes, 0) != 6 or ot.be16(classes, 2) != 4) return null;
        const count: usize = ot.be16(classes, 4);
        if (count == 0 or count > 16383) return null;
        const records = ot.records(classes, 12, count, 4) orelse return null;
        const selector = std.math.log2_int(usize, count);
        const range = @as(usize, 4) << selector;
        if (ot.be16(classes, 6) != range or ot.be16(classes, 8) != selector or
            ot.be16(classes, 10) != records.len - range) return null;
        if (records.len + 16 != classes.len or ot.be32(classes, records.len + 12) != 0xffffffff) return null;
        var previous: u16 = 0;
        for (0..records.len / 4) |i| {
            const gid = ot.be16(records, 4 * i);
            if (gid <= previous or gid == 0xffff) return null;
            previous = gid;
        }
        if ((entries - states) % (cols * 2) != 0 or (actions - entries) % 6 != 0) return null;
        return .{ .columns = cols, .classes = records, .states = bytes[states..entries], .entries = bytes[entries..actions] };
    }

    fn classOf(self: Machine, glyph: u16) ?u16 {
        const index = ot.glyphRecord(self.classes, 4, glyph) orelse return 1;
        const class = ot.be16(self.classes, 4 * index + 2);
        return if (class < 4 or class >= self.columns) null else class;
    }

    fn move(self: Machine, state: u16, class: u16) ?u32 {
        if (state >= self.states.len / (2 * self.columns)) return null;
        const index: usize = ot.be16(self.states, 2 * (@as(usize, state) * self.columns + class));
        if (index >= self.entries.len / 6) return null;
        return ot.be32(self.entries, index * 6);
    }

    fn resets(word: u32) bool {
        return word == 0 or word == 0x4000;
    }
};

test "Apple independent advances reject drift, nonfinite geometry and products past the precision limit" {
    const t = std.testing;
    // 3/2 has odd significand 3. Stop at the conservative bound even
    // when a particular larger multiple happens to be representable.
    const last = @divFloor(0x1000000, 3);
    try t.expectEqual(@as(f32, 1.5), exactAdvance(1.5, last).?);
    try t.expect(exactAdvance(1.5, last + 1) == null);
    try t.expect(exactAdvance(1.01, 4) == null);
    try t.expect(exactAdvance(0, 5) == null);
    try t.expect(exactAdvance(std.math.inf(f64), 2) == null);
    try t.expect(exactAdvance(std.math.floatMax(f32), 2) == null);
}

test "Apple AAT independence rejects malformed machines, adjacent actions and longer contexts" {
    const t = std.testing;
    // A remembers itself, then B performs an action. All other inputs
    // reset, with a second A reprocessed as a new prefix.
    var bytes: [120]u8 = @splat(0);
    const header = [_]u32{ 6, 28, 52, 88, 112, 116, 118 };
    for (header, 0..) |value, i| std.mem.writeInt(u32, bytes[4 * i ..][0..4], value, .big);
    const lookup = [_]u16{ 6, 4, 2, 8, 1, 0, 'A', 4, 'B', 5, 0xffff, 0xffff };
    for (lookup, 0..) |value, i| std.mem.writeInt(u16, bytes[28 + 2 * i ..][0..2], value, .big);
    bytes[61] = 1;
    bytes[73] = 1;
    bytes[85] = 2;
    bytes[87] = 3;
    std.mem.writeInt(u32, bytes[94..98], 0x00028000, .big);
    std.mem.writeInt(u32, bytes[100..104], 0x00004000, .big);
    std.mem.writeInt(u32, bytes[106..110], 0x0000a000, .big);
    var initial: Alphabet = .{};
    for (repertoire) |ch| initial.symbols[ch].nominal = ch;
    var letters = initial;
    try t.expect(letters.inspect(&bytes));
    try t.expectEqual(1, letters.blocked);
    try t.expect(letters.symbols['A'].before & letters.symbols['B'].after != 0);
    try t.expect(letters.symbols['B'].before & letters.symbols['A'].after == 0);
    std.mem.writeInt(u32, bytes[106..110], 0x00028000, .big);
    letters = initial;
    try t.expect(letters.inspect(&bytes));
    try t.expectEqual(1, letters.blocked);
    for (0..118) |len| try t.expect(!letters.inspect(bytes[0..len]));
    for ([_]usize{ 0, 4, 8, 12, 16, 20, 24, 28, 30, 32, 34, 40, 42, 60, 72, 76, 94, 96 }) |at| {
        var bad = bytes;
        bad[at] = 0xff;
        try t.expect(!letters.inspect(&bad));
    }
}
