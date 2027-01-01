//! Preserve straight alpha and reject incomplete pixel payloads. Netpbm
//! uses the z2dimg header reader. TGA uses its declared sample layout.
const std = @import("std");
const t = @import("types.zig");
const lib = @import("image_backend");

pub fn pnm(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits, cap: lib.Limits) !t.Bitmap {
    var r: std.Io.Reader = .fixed(bytes);
    const head = (try lib.netpbm.Decoder.init(&r, cap)).header;
    const samples = @as(u64, head.width) * head.height *| head.depth;
    const native: u8 = if (head.max_value > 255) 2 else 1;
    _ = try limits.checkImage(head.width, head.height, samples *| native);
    const data = r.buffered();
    const packed_row = (@as(usize, head.width) + 7) / 8;
    const plain = head.kind.isPlain();
    const min_len = if (head.kind == .bitmap_raw) @as(u64, packed_row) * head.height else if (plain) samples else samples *| native;
    if (data.len < min_len or head.max_value == 0 or head.depth == 0 or head.depth > 4) return error.InvalidImageData;
    var image = try t.alloc(a, head.width, head.height, native * head.depth, limits);
    errdefer image.deinit();
    var stream: t.Reader = .{ .buf = data, .endian = .big };
    for (t.pixels(&image), 0..) |*p, i| {
        if (head.kind == .bitmap_raw) {
            const x = i % head.width;
            const value = data[i / head.width * packed_row + x / 8] >> @intCast(7 - x % 8);
            const lum: u8 = if (value & 1 == 0) 255 else 0;
            p.* = .{ lum, lum, lum, 255 };
            continue;
        }
        var sample: t.Pixel = @splat(255);
        for (0..head.depth) |k| {
            const value: u32 = if (plain) try decimal(&stream, head.kind == .bitmap_plain) else if (native == 2) try stream.int(u16) else try stream.byte();
            if (value > head.max_value) return error.InvalidImageData;
            const scaled: u8 = @intCast((value * 255 + head.max_value / 2) / head.max_value);
            sample[k] = if (head.kind == .bitmap_plain) 255 - scaled else scaled;
        }
        p.* = if (head.depth <= 2) .{ sample[0], sample[0], sample[0], sample[1] } else .{ sample[2], sample[1], sample[0], sample[3] };
    }
    return image;
}

fn decimal(r: *t.Reader, single: bool) !u32 {
    while (r.buf.len != 0) {
        if (r.buf[0] == '#') {
            _ = try r.string('\n');
        } else if (std.ascii.isWhitespace(r.buf[0])) {
            _ = try r.byte();
        } else break;
    }
    var value: u32 = 0;
    var digits: usize = 0;
    while (r.buf.len != 0 and std.ascii.isDigit(r.buf[0])) {
        value = value * 10 + (try r.byte() - '0');
        if (value > 65535) return error.InvalidImageData;
        digits += 1;
        if (single) break;
    }
    if (digits == 0) return error.InvalidImageData;
    return value;
}

const TgaSamples = struct {
    gray: bool,
    stride: usize,
    palette: ?[]const u8,
    first: usize,
    entry_size: usize,

    fn read(self: TgaSamples, r: *t.Reader) !t.Pixel {
        var data = try r.take(self.stride);
        if (self.palette) |table| {
            const index: usize = if (self.stride == 1) data[0] else std.mem.readInt(u16, data[0..2], .little);
            if (index < self.first) return error.InvalidImageData;
            const start = (index - self.first) * self.entry_size;
            if (start >= table.len) return error.InvalidImageData;
            data = table[start..][0..self.entry_size];
        }
        if (self.gray) return .{ data[0], data[0], data[0], if (data.len == 2) data[1] else 255 };
        if (data.len == 2) {
            // RGB555's high attribute bit is not an alpha channel.
            const word = std.mem.readInt(u16, data[0..2], .little);
            return .{ expand(word), expand(word >> 5), expand(word >> 10), 255 };
        }
        return .{ data[0], data[1], data[2], if (data.len == 4) data[3] else 255 };
    }

    fn expand(value: u16) u8 {
        return @intCast(((value & 31) * 255 + 15) / 31);
    }
};

/// Decode directly to straight BGRA, preserving the fourth byte even
/// when the descriptor declares no alpha bits or every alpha is zero.
pub fn tga(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    if (bytes.len < 18 or bytes[1] > 1) return error.InvalidImageData;
    const mapped = switch (bytes[2]) {
        1, 9 => true,
        2, 3, 10, 11 => false,
        else => return error.InvalidImageData,
    };
    const gray = bytes[2] == 3 or bytes[2] == 11;
    const bits = bytes[16];
    const attrs = bytes[17] & 15;
    const color_bits = if (mapped) bytes[7] else bits;
    if (mapped and (bytes[1] != 1 or (bits != 8 and bits != 16) or bits > color_bits)) return error.InvalidImageData;
    const valid = if (gray) switch (bits) {
        8 => attrs == 0 or attrs == 8,
        16 => attrs == 8,
        else => false,
    } else switch (color_bits) {
        15, 24 => attrs == 0,
        16 => attrs == 0 or attrs == 1,
        32 => attrs == 0 or attrs == 8,
        else => false,
    };
    if (!valid) return error.InvalidImageData;
    const width = std.mem.readInt(u16, bytes[12..14], .little);
    const height = std.mem.readInt(u16, bytes[14..16], .little);
    const count = try limits.checkImage(width, height, 0);
    var r: t.Reader = .{ .buf = bytes[18..] };
    _ = try r.take(bytes[0]);
    const entry_size = (@as(usize, bytes[7]) + 7) / 8;
    const table = if (bytes[1] == 1) blk: {
        switch (bytes[7]) {
            15, 16, 24, 32 => {},
            else => return error.InvalidImageData,
        }
        break :blk try r.take(@as(usize, std.mem.readInt(u16, bytes[5..7], .little)) * entry_size);
    } else &.{};
    const samples: TgaSamples = .{
        .gray = gray,
        .stride = (@as(usize, bits) + 7) / 8,
        .palette = if (mapped) table else null,
        .first = std.mem.readInt(u16, bytes[3..5], .little),
        .entry_size = entry_size,
    };
    const rle = bytes[2] >= 9;
    if (!rle and r.buf.len < count / 4 * samples.stride) return error.InvalidImageData;
    var out = try t.alloc(a, width, height, 4, limits);
    errdefer out.deinit();
    const pixels = t.pixels(&out);
    var i: usize = 0;
    while (i < pixels.len) {
        const tag = if (rle) try r.byte() else 0;
        const n = if (rle) @min(pixels.len - i, @as(usize, tag & 127) + 1) else pixels.len;
        const repeated = if (tag > 127) try samples.read(&r) else null;
        for (i..i + n) |index| {
            const x = index % width;
            const y = index / width;
            const dest_x = if (bytes[17] & 16 == 0) x else width - 1 - x;
            const dest_y = if (bytes[17] & 32 != 0) y else height - 1 - y;
            pixels[dest_y * width + dest_x] = repeated orelse try samples.read(&r);
        }
        i += n;
    }
    return out;
}
