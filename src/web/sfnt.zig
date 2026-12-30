//! Checked access to installed face data. Canvas and DOM implement shaping,
//! but neither API exposes the source glyph ID, coverage, or font-unit box.
//! Keep offsets bounded by the selected SFNT tables, including format 4's
//! self-relative idRangeOffset array and the 32-bit offsets on wasm32.
const std = @import("std");
const ot = @import("../font/opentype.zig");
const f = @import("../font.zig");
const Bytes = []const u8;
const be16 = ot.be16;
const be32 = ot.be32;

pub const Charmap = struct {
    data: Bytes,
    glyph_count: u16,

    pub fn init(directory: ot.Directory) ?Charmap {
        const maxp = directory.table("maxp".*) orelse return null;
        const cmap = directory.table("cmap".*) orelse return null;
        if (maxp.len < 6 or cmap.len < 4 or be16(cmap, 0) != 0) return null;
        const entries = ot.records(cmap, 4, be16(cmap, 2), 8) orelse return null;
        var best: ?Bytes = null;
        var priority: u8 = 0;
        for (0..entries.len / 8) |i| {
            const platform = be16(entries, 8 * i);
            const encoding = be16(entries, 8 * i + 2);
            if (platform != 0 and !(platform == 3 and (encoding == 1 or encoding == 10))) continue;
            const sub = ot.resolve(cmap, be32(entries, 8 * i + 4)) orelse continue;
            if (sub.len < 6) continue;
            const format = be16(sub, 0);
            const rank: u8 = switch (format) {
                12, 13 => 4,
                10 => 3,
                4 => 2,
                0, 6 => 1,
                else => continue,
            };
            if (rank <= priority) continue;
            if (format >= 10 and sub.len < 8) continue;
            const len: usize = if (format >= 10) be32(sub, 4) else be16(sub, 2);
            if (len > sub.len or len < 6) continue;
            best = sub[0..len];
            priority = rank;
        }
        return .{ .data = best orelse return null, .glyph_count = be16(maxp, 4) };
    }

    pub fn glyph(self: Charmap, c: u21) ?f.GlyphId {
        const d = self.data;
        const format = be16(d, 0);
        const id: u32 = switch (format) {
            0 => if (c < 256 and d.len >= 262) d[6 + c] else return null,
            4 => bmp(d, std.math.cast(u16, c) orelse return null) orelse return null,
            6, 10 => blk: {
                const start: usize = if (format == 6) 10 else 20;
                if (d.len < start) return null;
                const first: u32 = if (format == 6) be16(d, 6) else be32(d, 12);
                const count: u32 = if (format == 6) be16(d, 8) else be32(d, 16);
                const ids = ot.records(d, start, count, 2) orelse return null;
                if (c < first or c - first >= count) return null;
                break :blk be16(ids, (c - first) * 2);
            },
            12, 13 => blk: {
                if (d.len < 16) return null;
                const groups = ot.records(d, 16, be32(d, 12), 12) orelse return null;
                var lo: usize = 0;
                var hi = groups.len / 12;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const pos = mid * 12;
                    const first = be32(groups, pos);
                    if (c < first) {
                        hi = mid;
                    } else if (c > be32(groups, pos + 4)) {
                        lo = mid + 1;
                    } else {
                        break :blk be32(groups, pos + 8) +| (if (format == 13) 0 else c - first);
                    }
                }
                return null;
            },
            else => return null,
        };
        if (id == 0 or id >= self.glyph_count) return null;
        return .init(id);
    }

    fn bmp(d: Bytes, c: u16) ?u16 {
        if (d.len < 16) return null;
        const n: usize = be16(d, 6) / 2;
        if (n > (d.len - 16) / 8) return null;
        var lo: usize = 0;
        var hi = n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (be16(d, 14 + 2 * mid) < c) lo = mid + 1 else hi = mid;
        }
        if (lo == n) return null;
        const start = be16(d, 16 + 2 * (n + lo));
        if (start > c) return null;
        const delta = be16(d, 16 + 2 * (2 * n + lo));
        const at = 16 + 2 * (3 * n + lo);
        const offset = be16(d, at);
        if (offset == 0) return c +% delta;
        const pos = at + offset + 2 * @as(usize, c - start);
        if (pos + 2 > d.len) return null;
        const id = be16(d, pos);
        return if (id == 0) null else id +% delta;
    }
};

fn signed(data: Bytes, offset: usize) f32 {
    return @floatFromInt(@as(i16, @bitCast(be16(data, offset))));
}

pub fn metrics(dir: ot.Directory) ?f.FontMetrics {
    const head = dir.table("head".*) orelse return null;
    const hhea = dir.table("hhea".*) orelse return null;
    if (head.len < 54 or hhea.len < 36) return null;
    const em = be16(head, 18);
    if (em < 16 or em > 16384) return null;
    var m = f.FontMetrics{
        .units_per_em = em,
        .ascent = signed(hhea, 4),
        .descent = signed(hhea, 6),
        .line_gap = signed(hhea, 8),
        .underline_position = 0,
        .underline_thickness = 0,
        .cap_height = 0,
        .x_height = 0,
        .bounding_box = undefined,
    };
    if (dir.table("OS/2".*)) |os| {
        if (os.len >= 74 and (be16(os, 62) & 128 != 0 or (m.ascent == 0 and m.descent == 0))) {
            m.ascent = signed(os, 68);
            m.descent = signed(os, 70);
            m.line_gap = signed(os, 72);
        }
        if (os.len >= 90 and be16(os, 0) >= 2) {
            m.x_height = signed(os, 86);
            m.cap_height = signed(os, 88);
        }
    }
    if (dir.table("post".*)) |post| if (post.len >= 12) {
        m.underline_position = signed(post, 8);
        m.underline_thickness = signed(post, 10);
    };
    if (m.ascent <= m.descent) return null;
    const x = signed(head, 36);
    const y = signed(head, 38);
    const w = signed(head, 40) - x;
    const height = signed(head, 42) - y;
    m.bounding_box = if (w > 0 and height > 0)
        .init(.init(x, y), .init(w, height))
    else
        .init(.init(0, m.descent), .init(@floatFromInt(be16(hhea, 10)), m.ascent - m.descent));
    return m;
}

test "web: installed font metrics, Unicode cmap formats 4 and 13, truncated tables" {
    const t = std.testing;
    const regular = ot.Directory.init(@embedFile("../apple_text/fixtures/GpuiTestFallback-Regular.ttf"), 0).?;
    const wide = ot.Directory.init(@embedFile("../apple_text/fixtures/GpuiTestFormat13.ttf"), 0).?;
    const map = Charmap.init(regular).?;
    try t.expect(map.glyph('y') != null and map.glyph('x') == null);
    try t.expect(map.glyph(0x10000) == null);
    try t.expect(Charmap.init(wide).?.glyph(0xe000) != null);
    const m = metrics(regular).?;
    try t.expectEqual(1000, m.units_per_em);
    try t.expectEqual(800, m.ascent);
    try t.expectEqual(-200, m.descent);
    for (6..map.data.len) |len| {
        var truncated = map;
        truncated.data = map.data[0..len];
        try t.expect(truncated.glyph('y') == null);
    }
}
