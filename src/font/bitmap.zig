//! Bitmap strike selection and color image detection for the Apache-2.0
//! Zig rewrite of crates/gpui/src/text_system/font_face_info.rs.
//! CBLC location and CBDT image formats follow read-fonts 0.47.0 bitmap.rs.
const std = @import("std");
const ot = @import("opentype.zig");
const be16 = ot.be16;
const be32 = ot.be32;
const Bytes = []const u8;

/// One Apple bitmap strike. Glyph offsets are relative to its start.
pub const Strike = struct {
    bytes: Bytes,
    offsets: Bytes,

    pub fn largest(sbix: Bytes, count: u16) ?Strike {
        if (sbix.len < 8) return null;
        const strikes = ot.records(sbix, 8, be32(sbix, 4), 4) orelse return null;
        var best: ?Bytes = null;
        for (0..strikes.len / 4) |i| {
            const strike = ot.resolve(sbix, be32(strikes, 4 * i)) orelse continue;
            if (strike.len < 4) continue;
            if (best == null or be16(strike, 0) >= be16(best.?, 0)) best = strike;
        }
        const bytes = best orelse return null;
        // A readable header wins selection even with an unreadable offset array.
        return .{ .bytes = bytes, .offsets = ot.records(bytes, 4, @as(usize, count) + 1, 4) orelse &.{} };
    }

    pub fn hasImage(self: Strike, id: u16) bool {
        var glyph: usize = id;
        // Duplicates can form chains or cycles. GPUI examines at most ten records.
        for (0..10) |_| {
            const pair = ot.records(self.offsets, glyph * 4, 2, 4) orelse return false;
            const start = be32(pair, 0);
            const end = be32(pair, 4);
            if (end > self.bytes.len or end <= start or end - start < 8) return false;
            const image = self.bytes[start..end];
            const tag = image[4..8];
            const data = image[8..];
            if (std.mem.eql(u8, tag, "png ")) {
                return data.len >= 24 and std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n");
            }
            if (!std.mem.eql(u8, tag, "dupe") or data.len != 2) return false;
            glyph = be16(data, 0);
        }
        return false;
    }
};

/// Paired color bitmap data and location tables. Image ranges are validated
/// before reading metrics so an empty glyph never borrows its neighbor.
pub const Cbdt = struct {
    data: Bytes,
    locations: Bytes,
    sizes: Bytes,

    pub fn init(data: Bytes, locations: Bytes) ?Cbdt {
        if (data.len < 4 or locations.len < 8) return null;
        const sizes = ot.records(locations, 8, be32(locations, 4), 48) orelse return null;
        return .{ .data = data, .locations = locations, .sizes = sizes };
    }

    pub fn hasImage(self: Cbdt, id: u16) bool {
        // Choose the last largest ppemX strike containing this glyph.
        var best: ?Bytes = null;
        var sizes = self.sizes;
        while (sizes.len != 0) : (sizes = sizes[48..]) {
            if (id < be16(sizes, 40) or id > be16(sizes, 42)) continue;
            if (best == null or sizes[44] >= best.?[44]) best = sizes[0..48];
        }
        const size = best orelse return false;
        // Some fonts omit subtable bytes from indexTablesSize. The enclosing
        // CBLC table is the bound for all offsets, as in read-fonts.
        const base = be32(size, 0);
        if (base > self.locations.len) return false;
        const list = self.locations[base..];
        var entries = ot.records(list, 0, be32(size, 8), 8) orelse return false;
        while (entries.len != 0) : (entries = entries[8..]) {
            const sub = ot.resolve(list, be32(entries, 4)) orelse return false;
            if (sub.len < 8) return false;
            const index_format = be16(sub, 0);
            const min_size: usize = switch (index_format) {
                1, 3 => 8,
                2 => 20,
                4 => 12,
                5 => 24,
                else => return false,
            };
            if (sub.len < min_size) return false;
            const first = be16(entries, 0);
            const last = be16(entries, 2);
            if (id < first or id > last) continue;
            const start = be32(sub, 4);
            if (start > self.data.len) return false;
            const location = locate(self.data[start..], sub, index_format, first, last, id) orelse return false;
            return location.hasColor(be16(sub, 2), size[46]);
        }
        return false;
    }

    fn locate(data: Bytes, sub: Bytes, index_format: u16, first: u16, last: u16, id: u16) ?Image {
        var index: usize = id - first;
        switch (index_format) {
            1, 3 => {
                // One extra offset marks the end of the last glyph.
                const count = @as(usize, last - first) + 2;
                if (index_format == 1) {
                    const offsets = ot.records(sub, 8, count, 4) orelse return null;
                    return Image.range(data, be32(offsets, index * 4), be32(offsets, index * 4 + 4));
                }
                const offsets = ot.records(sub, 8, count, 2) orelse return null;
                return Image.range(data, be16(offsets, index * 2), be16(offsets, index * 2 + 2));
            },
            2, 5 => {
                // Constant-size images use shared big metrics in the index.
                if (index_format == 5) {
                    const ids = ot.records(sub, 24, be32(sub, 20), 2) orelse return null;
                    index = ot.glyphRecord(ids, 2, id) orelse return null;
                }
                const len: usize = be32(sub, 8);
                if (len == 0 or index >= data.len / len) return null;
                return .{ .bytes = data[index * len ..][0..len], .metrics = sub[12..20] };
            },
            4 => {
                const count: usize = be32(sub, 8);
                const pairs = ot.records(sub, 12, count +| 1, 4) orelse return null;
                index = ot.glyphRecord(pairs, 4, id) orelse return null;
                if (index >= count) return null;
                return Image.range(data, be16(pairs, index * 4 + 2), be16(pairs, index * 4 + 6));
            },
            else => unreachable,
        }
    }
};

const Image = struct {
    bytes: Bytes,
    metrics: ?Bytes = null,

    fn range(data: Bytes, start: usize, end: usize) ?Image {
        if (end <= start or end > data.len) return null;
        return .{ .bytes = data[start..end] };
    }

    fn hasColor(self: Image, format: u16, depth: u8) bool {
        const header: usize = switch (format) {
            1, 2, 17 => 5, // embedded small metrics
            6, 7, 18 => 8, // embedded big metrics
            5, 19 => if (self.metrics != null) 0 else return false,
            else => return false, // includes composites and obsolete formats
        };
        if (self.bytes.len < header) return false;
        const payload = self.bytes[header..];
        if (format >= 17) {
            // CBDT uses the length-prefixed PNG payload, independently of bit depth.
            if (payload.len < 4) return false;
            const len = be32(payload, 0);
            return len > 0 and len <= payload.len - 4;
        }
        if (depth != 32) return false;
        const metrics = if (format == 5) self.metrics.? else self.bytes;
        // At 32 bits per pixel, byte- and bit-aligned rows coincide.
        const size = @as(usize, metrics[0]) * metrics[1] * 4;
        return size > 0 and size <= payload.len;
    }
};

const testing = std.testing;
const png_header = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01";

test "sbix selects largest strike and follows duplicate images but stops on cycles" {
    // Two strikes, the first is empty. The second contains a PNG, a duplicate,
    // and a self-reference, matching the GPUI test's three-glyph strike.
    var bytes = [_]u8{
        0, 1, 0, 0,  0, 0,  0, 2,  0, 0, 0, 16, 0, 0, 0, 36,
        0, 8, 0, 72, 0, 0,  0, 20, 0, 0, 0, 20, 0, 0, 0, 20,
        0, 0, 0, 20, 0, 16, 0, 72, 0, 0, 0, 20, 0, 0, 0, 52,
        0, 0, 0, 62, 0, 0,  0, 72,
    } ++ "\x00\x00\x00\x00png ".* ++ png_header.* ++ "\x00\x00\x00\x00dupe\x00\x00\x00\x00\x00\x00dupe\x00\x02".*;
    const strike = Strike.largest(&bytes, 3).?;
    try testing.expect(strike.hasImage(0));
    try testing.expect(strike.hasImage(1));
    try testing.expect(!strike.hasImage(2));
    try testing.expect(!strike.hasImage(3));
    bytes[107] = 1;
    try testing.expect(strike.hasImage(2));
    bytes[64] = 0;
    try testing.expect(!strike.hasImage(1));
    bytes[64] = 0x89;
    bytes[17] = 16;
    try testing.expect(Strike.largest(&bytes, 3).?.hasImage(1));
    bytes[17] = 17;
    try testing.expect(!Strike.largest(&bytes, 3).?.hasImage(1));
    for (0..bytes.len) |n| {
        if (Strike.largest(bytes[0..n], 3)) |s| try testing.expect(!s.hasImage(0));
    }
}

test "sbix follows at most ten records, including the terminal PNG" {
    var bytes: [4 + 12 * 4 + 10 * 10 + 32]u8 = @splat(0);
    for (0..11) |i| {
        const start = 52 + 10 * i;
        std.mem.writeInt(u32, bytes[4 + i * 4 ..][0..4], @intCast(start), .big);
        if (i < 10) {
            @memcpy(bytes[start + 4 ..][0..4], "dupe");
            bytes[start + 9] = @intCast(i + 1);
        } else {
            @memcpy(bytes[start + 4 ..][0..4], "png ");
            @memcpy(bytes[start + 8 ..], png_header);
        }
    }
    std.mem.writeInt(u32, bytes[48..52], bytes.len, .big);
    const strike = Strike{ .bytes = &bytes, .offsets = bytes[4..52] };
    try testing.expect(!strike.hasImage(0));
    try testing.expect(strike.hasImage(1));
}

const test_locations = [_]u8{
    0, 3, 0, 0, 0, 0, 0, 1, // version, one size
    0, 0, 0, 56, 0, 0, 0, 28, 0, 0, 0, 1, // list offset, size and count
} ++ @as([28]u8, @splat(0)) ++ [_]u8{
    0, 1, 0, 2, 16, 16, 32, 1, // glyph range, ppem, depth and flags
    0, 1, 0, 2, 0, 0, 0, 8, // first subtable
    0, 1, 0, 17, 0, 0, 0, 4, // index and image format, base offset
    0, 0, 0, 0,  0, 0, 0, 0,
    0, 0, 0, 33,
};
const test_data = [_]u8{ 0, 3, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 24 } ++ png_header.*;

test "empty CBDT bitmap does not borrow the next glyph's PNG" {
    const images = Cbdt.init(&test_data, &test_locations).?;
    try testing.expect(!images.hasImage(1));
    try testing.expect(images.hasImage(2));
    for (0..test_data.len) |len| {
        if (Cbdt.init(test_data[0..len], &test_locations)) |c| try testing.expect(!c.hasImage(2));
    }
    for (0..test_locations.len) |len| {
        if (Cbdt.init(&test_data, test_locations[0..len])) |c| try testing.expect(!c.hasImage(2));
    }
}

test "CBLC chooses the last highest ppem per glyph without falling back to smaller strikes" {
    var locations = test_locations[0..56].* ++ test_locations[8..56].* ++ test_locations[56..].*;
    locations[7] = 2;
    locations[11] = 104;
    locations[59] = 255; // broken second strike
    locations[100] = 15;
    const images = Cbdt.init(&test_data, &locations).?;
    try testing.expect(images.hasImage(2));
    locations[100] = 16;
    try testing.expect(!images.hasImage(2));
    locations[100] = 17;
    try testing.expect(!images.hasImage(2));
    locations[99] = 1;
    try testing.expect(images.hasImage(2));
}

test "all CBLC index formats, sparse offsets and shared metrics" {
    const data = [_]u8{ 0, 3, 0, 0, 0, 0, 0, 1, 0x89 };
    const metrics = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 0 };
    const fixed = [_]u8{ 0, 0, 0, 5 } ++ metrics;
    const index2 = [_]u8{ 0, 2, 0, 19, 0, 0, 0, 4 } ++ fixed;
    const index5 = [_]u8{ 0, 5, 0, 19, 0, 0, 0, 4 } ++ fixed ++ [_]u8{ 0, 0, 0, 1, 0, 2 };
    var locations = test_locations[0..64].* ++ index2;
    locations[54] = 1; // PNG is color even at low declared depth
    try testing.expect(Cbdt.init(&data, &locations).?.hasImage(1));
    try testing.expect(!Cbdt.init(&data, &locations).?.hasImage(2));
    const sparse = test_locations[0..64].* ++ index5;
    try testing.expect(!Cbdt.init(&data, &sparse).?.hasImage(1));
    try testing.expect(Cbdt.init(&data, &sparse).?.hasImage(2));

    const short = test_locations[0..64].* ++ [_]u8{ 0, 3, 0, 17, 0, 0, 0, 4, 0, 0, 0, 0, 0, 33 };
    const pairs = test_locations[0..64].* ++ [_]u8{ 0, 4, 0, 17, 0, 0, 0, 4, 0, 0, 0, 1, 0, 2, 0, 0, 0xff, 0xff, 0, 33 };
    for ([_]Bytes{ &test_locations, &short, &pairs }) |index| {
        const images = Cbdt.init(&test_data, index).?;
        try testing.expect(!images.hasImage(1));
        try testing.expect(images.hasImage(2));
    }
}

test "raw 32-bit bitmaps, truncated image metrics, unsupported composites and PNG lengths" {
    var bytes: [16]u8 = @splat(0);
    bytes[0] = 1;
    bytes[1] = 2;
    const image = Image{ .bytes = &bytes };
    for ([_]u16{ 1, 2, 6, 7 }) |format| {
        try testing.expect(image.hasColor(format, 32));
        try testing.expect(!image.hasColor(format, 8));
        try testing.expect(!(Image{ .bytes = bytes[0..12] }).hasColor(format, 32));
    }
    for ([_]u16{ 0, 3, 4, 5, 8, 9, 17, 18, 19, 20 }) |format| try testing.expect(!image.hasColor(format, 32));
    const shared = Image{ .bytes = bytes[0..8], .metrics = bytes[0..8] };
    try testing.expect(shared.hasColor(5, 32));
    bytes[11] = 4;
    try testing.expect(image.hasColor(18, 8));
    bytes[11] = 5;
    try testing.expect(!image.hasColor(18, 32));
}

test "randomized bitmap table corruption remains bounded" {
    var prng = std.Random.DefaultPrng.init(0x43584454);
    const rng = prng.random();
    for (0..4000) |_| {
        var index = test_locations;
        var data = test_data;
        for (0..3) |_| {
            index[rng.uintLessThan(usize, index.len)] = rng.int(u8);
            data[rng.uintLessThan(usize, data.len)] = rng.int(u8);
        }
        if (Cbdt.init(&data, &index)) |c| {
            _ = c.hasImage(1);
            _ = c.hasImage(2);
        }
        if (Strike.largest(&index, 4)) |s| _ = s.hasImage(0);
    }
}
