//! Inverse DWA coefficient transform. Keep the truncated pi and single
//! precision operation order used by OpenEXR and exr 1.74.3.
const std = @import("std");
const Block = @import("block.zig").Block;
const Channel = @import("block.zig").Channel;

// Map a zigzag stream position to the corresponding row-major coefficient.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};
fn weight(comptime k: u8) f32 {
    const pi: f32 = 3.14159;
    return 0.5 * @cos(@as(f32, @floatFromInt(k)) * pi / 16);
}

fn pass(block: []f32, comptime stride: usize) void {
    const dc = block[0];
    const c4 = block[4 * stride];
    const sum = weight(4) * (dc + c4);
    const diff = weight(4) * (dc - c4);
    const outer = weight(2) * block[2 * stride] + weight(6) * block[6 * stride];
    const inner = weight(6) * block[2 * stride] - weight(2) * block[6 * stride];
    const even = [_]f32{ sum + outer, diff + inner, diff - inner, sum - outer };
    const a = block[stride];
    const b = block[3 * stride];
    const c = block[5 * stride];
    const d = block[7 * stride];
    const odd = [_]f32{
        weight(1) * a + weight(3) * b + weight(5) * c + weight(7) * d,
        weight(3) * a - weight(7) * b - weight(1) * c - weight(5) * d,
        weight(5) * a - weight(1) * b + weight(7) * c + weight(3) * d,
        weight(7) * a - weight(5) * b + weight(3) * c - weight(1) * d,
    };
    inline for (0..4) |i| {
        block[i * stride] = even[i] + odd[i];
        block[(7 - i) * stride] = even[i] - odd[i];
    }
}
fn half(word: u16) f32 {
    return @floatCast(@as(f16, @bitCast(word)));
}

fn inverse(dc: u16, ac: *[]const u16) ![64]f32 {
    var block: [64]f32 = @splat(0);
    block[0] = half(dc);
    var at: usize = 1;
    var has_ac = false;
    while (at < 64) {
        if (ac.len == 0) return error.InvalidImageData;
        const word = ac.*[0];
        ac.* = ac.*[1..];
        if (word == 0xff00) break;
        if (word > 0xff00) {
            const count = word & 255;
            if (count > 64 - at) return error.InvalidImageData;
            at += count;
        } else {
            has_ac = true;
            block[zigzag[at]] = half(word);
            at += 1;
        }
    }
    if (!has_ac) return @splat(block[0] * 0.3535536 * 0.3535536);
    for (0..8) |row| pass(block[row * 8 ..], 1);
    for (0..8) |col| pass(block[col..], 8);
    return block;
}

fn linearize(value: f16) f16 {
    const magnitude: f32 = @floatCast(@abs(value));
    if (!std.math.isFinite(magnitude)) return 0;
    const linear = if (magnitude <= 1)
        std.math.pow(f32, magnitude, 2.2)
    else
        std.math.pow(f32, 9.02501329156, magnitude - 1);
    return @floatCast(if (value < 0) -linear else linear);
}

/// One independently coded plane, or a Y/BY/RY group. DC words are
/// planar. AC tokens interleave all components of one block at a time.
pub const Stream = struct {
    ac: []const u16,
    dc: []const u8,

    pub fn group(self: *Stream, block: Block, channels: []const Channel) !void {
        const nx = (block.w + 7) / 8;
        const ny = (block.h + 7) / 8;
        const count = nx * ny;
        const span = count * channels.len * 2;
        if (self.dc.len < span) return error.InvalidImageData;
        for (0..ny) |by| for (0..nx) |bx| {
            var data: [3][64]f32 = undefined;
            for (0..channels.len) |i| {
                const offset = 2 * (i * count + by * nx + bx);
                data[i] = try inverse(std.mem.readInt(u16, self.dc[offset..][0..2], .little), &self.ac);
            }
            if (channels.len == 3) {
                for (0..64) |pos| {
                    const y = data[0][pos];
                    const blue = data[1][pos];
                    const red = data[2][pos];
                    data[0][pos] = y + 1.5747 * red;
                    data[1][pos] = y - 0.1873 * blue - 0.4682 * red;
                    data[2][pos] = y + 1.8556 * blue;
                }
            }
            for (channels, 0..) |channel, i| {
                const transform = channels.len == 3 or !channel.linear;
                for (0..@min(8, block.h - by * 8)) |y| {
                    const row = block.row(channel, by * 8 + y);
                    for (0..@min(8, block.w - bx * 8)) |x| {
                        const sample: f16 = @floatCast(data[i][8 * y + x]);
                        const value = if (transform) linearize(sample) else sample;
                        const dst = row[(bx * 8 + x) * channel.size() ..];
                        if (channel.kind == 1)
                            std.mem.writeInt(u16, dst[0..2], @bitCast(value), .little)
                        else
                            std.mem.writeInt(u32, dst[0..4], @bitCast(@as(f32, @floatCast(value))), .little);
                    }
                }
            }
        };
        self.dc = self.dc[span..];
    }
};
