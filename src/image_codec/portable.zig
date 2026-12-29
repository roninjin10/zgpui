//! Preserve straight alpha and reject incomplete pixel payloads. Use
//! z2dimg's header readers so probing and conversion agree on dimensions.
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

/// Targa Truevision files with explicit eight-bit alpha can be entirely
/// transparent. Treat the declared alpha as meaningful even in this case.
pub fn tga32(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !?t.Bitmap {
    if (bytes.len < 18 or bytes[1] != 0 or (bytes[2] != 2 and bytes[2] != 10) or bytes[16] != 32 or (bytes[17] & 15) != 8) return null;
    const width = std.mem.readInt(u16, bytes[12..14], .little);
    const height = std.mem.readInt(u16, bytes[14..16], .little);
    const count = try limits.checkImage(width, height, 0);
    var r: t.Reader = .{ .buf = bytes[18..] };
    _ = try r.take(bytes[0]);
    const rle = bytes[2] == 10;
    if (!rle and r.buf.len < count) return error.InvalidImageData;
    var out = try t.alloc(a, width, height, 4, limits);
    errdefer out.deinit();
    const pixels = t.pixels(&out);
    var i: usize = 0;
    while (i < pixels.len) {
        const tag = if (rle) try r.byte() else 0;
        const n: usize = (tag & 127) + 1;
        if (n > pixels.len - i) return error.InvalidImageData;
        const repeated = if (tag > 127) (try r.take(4))[0..4].* else null;
        for (i..i + n) |index| {
            const x = index % width;
            const y = index / width;
            const dest_x = if (bytes[17] & 16 == 0) x else width - 1 - x;
            const dest_y = if (bytes[17] & 32 != 0) y else height - 1 - y;
            pixels[dest_y * width + dest_x] = repeated orelse (try r.take(4))[0..4].*;
        }
        i += n;
    }
    return out;
}
