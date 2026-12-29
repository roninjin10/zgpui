//! DDS's first surface, first mip level. BC1 is RGB in the image adapter.
const std = @import("std");
const t = @import("types.zig");
const Block = enum { bc1, bc2, bc3 };

pub fn decode(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    var r: t.Reader = .{ .buf = bytes };
    if (!std.mem.eql(u8, try r.take(4), "DDS ") or try r.int(u32) != 124) return error.InvalidImageData;
    const flags = try r.int(u32);
    if (flags & 0x1007 != 0x1007 or flags & ~@as(u32, 0x8a100f) != 0) return error.InvalidImageData;
    const h = try r.int(u32);
    const w = try r.int(u32);
    _ = try limits.checkImage(w, h, 0);
    _ = try r.take(56);
    if (try r.int(u32) != 32 or (try r.int(u32)) & 4 == 0) return error.InvalidImageData;
    const fourcc = try r.take(4);
    _ = try r.take(40);
    const block: Block = if (std.mem.eql(u8, fourcc, "DXT1")) .bc1 else if (std.mem.eql(u8, fourcc, "DXT3")) .bc2 else if (std.mem.eql(u8, fourcc, "DXT5")) .bc3 else if (std.mem.eql(u8, fourcc, "DX10")) try dx10(&r) else return error.UnsupportedImageFormat;
    const nx = (w + 3) / 4;
    const ny = (h + 3) / 4;
    if (@as(u64, nx) * ny > bytes.len / (if (block == .bc1) @as(usize, 8) else 16)) return error.InvalidImageData;
    var image = try t.alloc(a, w, h, 4, limits);
    errdefer image.deinit();
    const dst = t.pixels(&image);
    for (0..ny) |by| for (0..nx) |bx| {
        var alpha: [16]u8 = @splat(255);
        switch (block) {
            .bc1 => {},
            .bc2 => {
                const indices = try r.int(u64);
                for (&alpha, 0..) |*v, i| v.* = @as(u8, @intCast((indices >> @intCast(i * 4)) & 15)) * 17;
            },
            .bc3 => {
                const val0: u16 = try r.byte();
                const val1: u16 = try r.byte();
                const indices = std.mem.readInt(u48, (try r.take(6))[0..6], .little);
                const levels: u16 = if (val0 > val1) 7 else 5;
                for (&alpha, 0..) |*v, i| {
                    const index: u16 = @intCast((indices >> @intCast(i * 3)) & 7);
                    v.* = @intCast(if (index == 0) val0 else if (index == 1) val1 else if (index > levels) (index - 6) * 255 else ((levels + 1 - index) * val0 + (index - 1) * val1) / levels);
                }
            },
        }
        const c0 = try r.int(u16);
        const c1 = try r.int(u16);
        var colors = [4]t.Pixel{ rgb565(c0), rgb565(c1), @splat(0), @splat(0) };
        for (0..3) |k| {
            const v0: u16 = colors[0][k];
            const v1: u16 = colors[1][k];
            if (block != .bc1 or c0 > c1) {
                colors[2][k] = @intCast((v0 * 2 + v1 + 1) / 3);
                colors[3][k] = @intCast((v0 + v1 * 2 + 1) / 3);
            } else colors[2][k] = @intCast((v0 + v1 + 1) / 2);
        }
        const indices = try r.int(u32);
        for (0..16) |i| {
            const x = bx * 4 + i % 4;
            const y = by * 4 + i / 4;
            if (x >= w or y >= h) continue;
            var p = colors[(indices >> @intCast(i * 2)) & 3];
            p[3] = alpha[i];
            dst[y * w + x] = p;
        }
    };
    return image;
}

fn rgb565(v: u16) t.Pixel {
    return .{ @intCast((v & 31) * 255 / 31), @intCast(((v >> 5) & 63) * 255 / 63), @intCast((v >> 11) * 255 / 31), 255 };
}

fn dx10(r: *t.Reader) !Block {
    const format = try r.int(u32);
    const dim = try r.int(u32);
    const misc = try r.int(u32);
    const size = try r.int(u32);
    if (dim < 2 or dim > 4 or (misc != 0 and misc != 4) or (dim == 4 and size != 1) or try r.int(u32) > 4) return error.InvalidImageData;
    return switch (format) {
        70...72 => .bc1,
        73...75 => .bc2,
        76...78 => .bc3,
        else => error.UnsupportedImageFormat,
    };
}
