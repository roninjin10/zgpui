//! Linux text metrics. Zig rewrite under Apache-2.0 of the font_metrics
//! and layout_line paths in crates/gpui_renderer_wgpu/src/cosmic_text_system.rs,
//! skrifa 0.40 src/metrics.rs and swash src/{metrics,internal/var}.rs.
//! All numbers here are design units. The shaping pass scales once per glyph.
const std = @import("std");
const ot = @import("../font/opentype.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const n = @import("native.zig");
const Bytes = []const u8;

pub const Line = struct {
    ascent: f32,
    descent: f32,

    fn read(table: Bytes, offset: usize) Line {
        return .{ .ascent = signed(table, offset), .descent = signed(table, offset + 2) };
    }

    fn empty(self: Line) bool {
        return self.ascent == 0 and self.descent == 0;
    }
};

pub const Metrics = struct { font: f.FontMetrics, line: Line };

fn signed(bytes: Bytes, offset: usize) f32 {
    if (offset + 2 > bytes.len) return 0;
    return @floatFromInt(@as(i16, @bitCast(ot.be16(bytes, offset))));
}

fn unsigned(bytes: Bytes, offset: usize) f32 {
    if (offset + 2 > bytes.len) return 0;
    return @floatFromInt(ot.be16(bytes, offset));
}

/// Region axes and HarfBuzz coordinates use the same F2DOT14 scale.
/// A zero peak or malformed support leaves the axis out of the product.
fn axisFactor(coord: f32, start: f32, peak: f32, end: f32) f32 {
    if (peak == 0 or start > peak or peak > end or (start < 0 and end > 0)) return 1;
    if (coord == peak) return 1;
    if (coord <= start or coord >= end) return 0;
    return if (coord < peak) (coord - start) / (peak - start) else (end - coord) / (end - peak);
}

/// The native metrics getter rounds MVAR deltas to integral design units.
/// Resolve the variation store at the very same normalized coordinates as
/// HarfBuzz so intermediate weights retain their fractional line heights.
const Variation = struct {
    table: Bytes,
    coords: []const i32,

    fn delta(self: Variation, comptime tag: *const [4]u8) f32 {
        const table = self.table;
        if (self.coords.len == 0 or table.len < 12 or ot.be16(table, 0) != 1) return 0;
        const stride: usize = ot.be16(table, 6);
        var high: usize = ot.be16(table, 8);
        if (stride < 8 or high > (table.len - 12) / stride) return 0;
        var low: usize = 0;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const record = table[12 + mid * stride ..];
            switch (std.math.order(ot.be32(record, 0), n.tag(tag))) {
                .lt => low = mid + 1,
                .gt => high = mid,
                .eq => {
                    const store = ot.resolve(table, ot.be16(table, 10)) orelse return 0;
                    return self.itemDelta(store, ot.be16(record, 4), ot.be16(record, 6)) orelse 0;
                },
            }
        }
        return 0;
    }

    fn itemDelta(self: Variation, store: Bytes, outer: usize, inner: usize) ?f32 {
        if (store.len < 8 or ot.be16(store, 0) != 1) return null;
        const offsets = ot.records(store, 8, ot.be16(store, 6), 4) orelse return null;
        if (outer >= offsets.len / 4) return null;
        const data = ot.resolve(store, ot.be32(offsets, outer * 4)) orelse return null;
        const regions = ot.resolve(store, ot.be32(store, 2)) orelse return null;
        if (data.len < 6 or regions.len < 4 or inner >= ot.be16(data, 0)) return null;
        const axes: usize = ot.be16(regions, 0);
        const region_count: usize = ot.be16(regions, 2);
        if (axes == 0 or axes != self.coords.len or region_count > (regions.len - 4) / (axes * 6)) return null;
        const word_count = ot.be16(data, 2);
        const long = word_count & 0x8000 != 0;
        const wide: usize = word_count & 0x7fff;
        const count: usize = ot.be16(data, 4);
        const indices = ot.records(data, 6, count, 2) orelse return null;
        if (count == 0 or wide > count) return null;
        const row_size = (count + wide) * @as(usize, if (long) 2 else 1);
        const rows = data[6 + indices.len ..];
        if (inner >= rows.len / row_size) return null;
        var row = rows[inner * row_size ..][0..row_size];
        var result: f32 = 0;
        for (0..count) |i| {
            const index: usize = ot.be16(indices, 2 * i);
            if (index >= region_count) return null;
            const region = regions[4 + index * axes * 6 ..];
            var factor: f32 = 1;
            for (self.coords, 0..) |value, axis| {
                const start = signed(region, axis * 6);
                const peak = signed(region, axis * 6 + 2);
                const end = signed(region, axis * 6 + 4);
                factor *= axisFactor(@floatFromInt(value), start, peak, end);
                if (factor == 0) break;
            }
            const size: usize = if (i < wide) (if (long) 4 else 2) else (if (long) 2 else 1);
            const amount: f32 = switch (size) {
                4 => @floatFromInt(@as(i32, @bitCast(ot.be32(row, 0)))),
                2 => signed(row, 0),
                1 => @floatFromInt(@as(i8, @bitCast(row[0]))),
                else => unreachable,
            };
            result += factor * amount;
            row = row[size..];
        }
        return result;
    }
};

test "MVAR support interpolates normalized coordinates including one-sided peaks" {
    const t = std.testing;
    try t.expectEqual(1, axisFactor(16384, 0, 16384, 16384));
    try t.expectEqual(1, axisFactor(-16384, -16384, -16384, 0));
    try t.expectEqual(0, axisFactor(-512, 0, 8192, 16384));
    try t.expectEqual(0, axisFactor(16384, 0, 8192, 16384));
    try t.expectEqual(1, axisFactor(8192, 0, 0, 0));
    try t.expectEqual(1, axisFactor(0, -1024, 512, 1024));
    try t.expectEqual(1, axisFactor(0, 4096, 2048, 8192));
    for (0..16385) |i| {
        const coord: f32 = @floatFromInt(i);
        const expected = 1 - @abs(coord - 8192) / 8192;
        try t.expectEqual(expected, axisFactor(coord, 0, 8192, 16384));
        try t.expectEqual(expected, axisFactor(-coord, -16384, -8192, 0));
    }
}

/// Swash exposes a font's own metrics. Cosmic-text lays out with Skrifa,
/// which recovers a zero hhea from OS/2 and applies signed descender deltas.
pub fn read(dir: ot.Directory, em: u32, coords: []const i32) Metrics {
    const head = dir.table("head".*) orelse &.{};
    const hhea = dir.table("hhea".*) orelse &.{};
    const os2 = dir.table("OS/2".*) orelse &.{};
    const post = dir.table("post".*) orelse &.{};
    const variation = Variation{ .table = dir.table("MVAR".*) orelse &.{}, .coords = coords };
    const typo = Line.read(os2, 68);
    const horizontal = Line.read(hhea, 4);
    const use_typo = os2.len >= 64 and ot.be16(os2, 62) & 0x80 != 0;
    const swash_typo = use_typo and (typo.ascent != 0 or hhea.len < 10);
    var public = if (swash_typo) typo else horizontal;
    var line = if (use_typo) typo else horizontal;
    if (!use_typo and line.empty() and os2.len >= 78) {
        line = if (!typo.empty()) typo else .{ .ascent = unsigned(os2, 74), .descent = -unsigned(os2, 76) };
    }
    const ascent_delta = variation.delta("hasc");
    const descent_delta = variation.delta("hdsc");
    public.ascent += ascent_delta;
    public.descent -= descent_delta;
    line.ascent += ascent_delta;
    line.descent += descent_delta;
    var bounds: g.Bounds(f32) = .{
        .origin = .{ .y = public.descent },
        .size = .{ .width = unsigned(hhea, 10), .height = public.ascent - public.descent },
    };
    const left = signed(head, 36);
    const bottom = signed(head, 38);
    const right = signed(head, 40);
    const top = signed(head, 42);
    if (head.len >= 44 and left < right and bottom < top) {
        bounds = .{ .origin = .{ .x = left, .y = bottom }, .size = .{ .width = right - left, .height = top - bottom } };
    }
    const heights = os2.len >= 2 and ot.be16(os2, 0) >= 2;
    return .{
        .line = line,
        .font = .{
            .units_per_em = em,
            .ascent = public.ascent,
            .descent = public.descent,
            .line_gap = (if (swash_typo) signed(os2, 72) else signed(hhea, 8)) + variation.delta("hlgp"),
            .underline_position = signed(post, 8) + variation.delta("undo"),
            .underline_thickness = (if (post.len >= 12) signed(post, 10) else signed(os2, 26)) + variation.delta("unds"),
            .cap_height = (if (heights) signed(os2, 88) else 0) + variation.delta("cpht"),
            .x_height = (if (heights) signed(os2, 86) else 0) + variation.delta("xhgt"),
            .bounding_box = bounds,
        },
    };
}
