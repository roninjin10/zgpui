//! Checked OpenType table access for the Apache-2.0 Zig rewrite of
//! crates/gpui/src/text_system/font_face_info.rs. The fixed header sizes,
//! offset bases and lazy array checks follow GPUI's read-fonts 0.47.0.
const std = @import("std");
const Bytes = []const u8;

/// Read fields only within a previously validated fixed-size record.
pub fn be16(data: Bytes, pos: usize) u16 {
    return std.mem.readInt(u16, data[pos..][0..2], .big);
}

pub fn be32(data: Bytes, pos: usize) u32 {
    return std.mem.readInt(u32, data[pos..][0..4], .big);
}

/// Check both the offset and the full array before multiplying an untrusted count.
pub fn records(data: Bytes, start: usize, count: usize, comptime width: usize) ?Bytes {
    if (start > data.len or count > (data.len - start) / width) return null;
    return data[start..][0 .. count * width];
}

/// OpenType Offset32 is nonzero and relative to its enclosing table.
pub fn resolve(data: Bytes, start: usize) ?Bytes {
    if (start == 0 or start > data.len) return null;
    return data[start..];
}

/// Binary search sorted records beginning with a 16-bit glyph ID.
/// Use the last equal entry if duplicate keys are present.
pub fn glyphRecord(array: Bytes, comptime width: usize, id: u16) ?usize {
    var low: usize = 0;
    var high = array.len / width;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (be16(array, mid * width) <= id) low = mid + 1 else high = mid;
    }
    if (low == 0 or be16(array, (low - 1) * width) != id) return null;
    return low - 1;
}

/// A borrowed SFNT directory. TTC table offsets are absolute within the file.
pub const Directory = struct {
    file: Bytes,
    entries: Bytes,

    pub fn init(file: Bytes, index: u32) ?Directory {
        if (file.len < 12) return null;
        var dir = file;
        if (std.mem.eql(u8, file[0..4], "ttcf")) {
            var offsets = records(file, 12, be32(file, 8), 4) orelse return null;
            const major = be16(file, 4);
            const minor = be16(file, 6);
            if ((major == 1 or major == 2) and minor >= 1) {
                // Extended directories follow the legacy list and v2 DSIG fields.
                const suffix = file[12 + offsets.len ..];
                const pos: usize = if (major == 2) 12 else 0;
                if (suffix.len < pos + 4) return null;
                offsets = records(suffix, pos + 4, be32(suffix, pos), 4) orelse return null;
            }
            if (index >= offsets.len / 4) return null;
            dir = resolve(file, be32(offsets, @as(usize, index) * 4)) orelse return null;
            if (dir.len < 12) return null;
        } else if (index != 0) return null;

        switch (be32(dir, 0)) {
            0x00010000, 0x4f54544f, 0x74727565 => {}, // TrueType, OTTO, true
            else => return null,
        }
        return .{ .file = file, .entries = records(dir, 12, be16(dir, 4), 16) orelse return null };
    }

    /// First match wins even on fonts with unsorted directories.
    pub fn table(self: Directory, tag: [4]u8) ?Bytes {
        var entries = self.entries;
        while (entries.len != 0) : (entries = entries[16..]) {
            if (!std.mem.eql(u8, entries[0..4], &tag)) continue;
            const start = be32(entries, 8);
            if (start == 0) return null;
            return records(self.file, start, be32(entries, 12), 1);
        }
        return null;
    }
};

/// A usable CPAL has complete record and index arrays, with every palette
/// fully contained in the color records. A header alone is insufficient.
pub fn hasPalettes(data: Bytes) bool {
    if (data.len < 12 or be16(data, 0) > 1) return false;
    const entries: usize = be16(data, 2);
    const palettes = be16(data, 4);
    const colors = be16(data, 6);
    const offset = be32(data, 8);
    if (entries == 0 or palettes == 0 or offset == 0) return false;
    _ = records(data, offset, colors, 4) orelse return false;
    const indices = records(data, 12, palettes, 2) orelse return false;
    for (0..palettes) |i| {
        if (be16(indices, 2 * i) + entries > colors) return false;
    }
    return true;
}

/// COLR v0 only needs a base glyph record. For v1 the root paint must also
/// be readable. The rasterizer handles child traversal and actual painting.
pub const Layers = struct {
    bases: Bytes = &.{},
    list: Bytes = &.{},
    paints: Bytes = &.{},

    pub fn init(data: Bytes, paint_graphs: bool) Layers {
        if (data.len < 14) return .{};
        var result: Layers = .{};
        if (resolve(data, be32(data, 4))) |bases| {
            result.bases = records(bases, 0, be16(data, 2), 6) orelse &.{};
        }
        if (!paint_graphs or be16(data, 0) == 0 or data.len < 18) return result;
        const list = resolve(data, be32(data, 14)) orelse return result;
        if (list.len < 4) return result;
        result.list = list;
        result.paints = records(list, 4, be32(list, 0), 6) orelse &.{};
        return result;
    }

    pub fn contains(self: Layers, id: u16) bool {
        if (glyphRecord(self.bases, 6, id) != null) return true;
        const index = glyphRecord(self.paints, 6, id) orelse return false;
        const paint = resolve(self.list, be32(self.paints, index * 6 + 2)) orelse return false;
        if (paint.len == 0) return false;
        // Fixed record sizes indexed by PaintFormat, including PaintGlyph2.
        const sizes = [_]u8{
            0, 6, 5, 9, 16, 20, 16, 20, 12, 16, // layers, solids and gradients
            6, 3, 7, 7, 8, 12, 8, 12, 12, 16, // glyphs, transforms and scales
            6, 10, 10, 14, 6, 10, 10, 14, 8, 12, 12, 16, // scales, rotation and skew
            8, 7, // composite and extended glyph
        };
        return paint[0] > 0 and paint[0] < sizes.len and paint.len >= sizes[paint[0]];
    }
};
