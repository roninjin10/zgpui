//! Inverse PIZ. The wavelet transform acts independently on each
//! 16-bit lane of a plane. The sparse alphabet is common to the block.
const std = @import("std");
const Reader = @import("../types.zig").Reader;
const Block = @import("block.zig").Block;

pub fn decode(a: std.mem.Allocator, block: Block, payload: []const u8) !void {
    var r: Reader = .{ .buf = payload };
    const low: usize = try r.int(u16);
    const high: usize = try r.int(u16);
    if (high >= 8192 or low >= 8192) return error.InvalidImageData;
    const mask = if (high >= low) try r.take(high - low + 1) else "";
    const length = try r.int(u32);
    if (length != r.buf.len) return error.InvalidImageData;
    var count: usize = 1;
    for (mask, low..) |byte, i| count += @popCount(if (i == 0) byte & 0xfe else byte);
    const lookup = try a.alloc(u16, count);
    defer a.free(lookup);
    lookup[0] = 0;
    var position: usize = 1;
    for (mask, low..) |byte, i| {
        var bits = if (i == 0) byte & 0xfe else byte;
        while (bits != 0) : (bits &= bits - 1) {
            lookup[position] = @intCast(8 * i + @ctz(bits));
            position += 1;
        }
    }
    const values = try a.alloc(u16, block.raw.len / 2);
    defer a.free(values);
    try @import("huffman.zig").decode(a, r.buf, values);
    var planes = values;
    for (block.channels) |channel| {
        const lanes = channel.size() / 2;
        const n = lanes * block.w * block.h;
        const plane = planes[0..n];
        planes = planes[n..];
        for (0..lanes) |lane| inverse(plane[lane..], block.w, block.h, lanes, count <= 16384);
        const stride = block.w * lanes;
        for (0..block.h) |y| {
            const row = block.row(channel, y);
            for (plane[y * stride ..][0..stride], 0..) |value, x| {
                if (value >= count) return error.InvalidImageData;
                std.mem.writeInt(u16, row[x * 2 ..][0..2], lookup[value], .little);
            }
        }
    }
}

fn pair(lo: *u16, hi: *u16, narrow: bool) void {
    const difference = hi.*;
    if (narrow) {
        const signed: i16 = @bitCast(difference);
        const x = lo.* +% (difference & 1) +% @as(u16, @bitCast(signed >> 1));
        lo.* = x;
        hi.* = x -% difference;
    } else {
        const y = lo.* -% (difference >> 1);
        lo.* = y +% difference -% 0x8000;
        hi.* = y;
    }
}

fn inverse(data: []u16, w: usize, h: usize, step: usize, narrow: bool) void {
    var level = std.math.floorPowerOfTwo(usize, @min(w, h));
    while (level >= 2) : (level /= 2) {
        const half = level / 2;
        const dx = step * half;
        const dy = dx * w;
        var y: usize = 0;
        while (y <= h - level) : (y += level) {
            var x: usize = 0;
            while (x <= w - level) : (x += level) {
                const pos = (y * w + x) * step;
                pair(&data[pos], &data[pos + dy], narrow);
                pair(&data[pos + dx], &data[pos + dx + dy], narrow);
                pair(&data[pos], &data[pos + dx], narrow);
                pair(&data[pos + dy], &data[pos + dx + dy], narrow);
            }
            if (w & half != 0) {
                const pos = (y * w + x) * step;
                pair(&data[pos], &data[pos + dy], narrow);
            }
        }
        if (h & half != 0) {
            var x: usize = 0;
            while (x <= w - level) : (x += level) {
                const pos = (y * w + x) * step;
                pair(&data[pos], &data[pos + dx], narrow);
            }
        }
    }
}

test "ImageCodec EXR full-range PIZ modular inverse wraps across both half-word boundaries" {
    // A 2x2 block with reconstructed words [0,65535,32768,1] uses
    // modulo-65536 differences. The signed 14-bit transform cannot
    // represent this alphabet.
    var words = [_]u16{ 0x9fff, 0x0, 0x3fff, 0x2 };
    inverse(&words, 2, 2, 1, false);
    try std.testing.expectEqualSlices(u16, &.{ 0, 65535, 32768, 1 }, &words);
}
