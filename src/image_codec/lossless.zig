//! QOI and farbfeld. Both use big-endian dimensions and straight channels.
const std = @import("std");
const t = @import("types.zig");
const Pixel = t.Pixel;
const Writer = std.Io.Writer;
const ending = "\x00\x00\x00\x00\x00\x00\x00\x01";

fn hash(p: Pixel) u6 {
    return @truncate(p[2] *% 3 +% p[1] *% 5 +% p[0] *% 7 +% p[3] *% 11);
}

pub fn decode(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits, fmt: t.Format) !t.Bitmap {
    const ff = fmt == .farbfeld;
    var r: t.Reader = .{ .buf = bytes, .endian = .big };
    const magic: []const u8 = if (ff) "farbfeld" else "qoif";
    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return error.InvalidImageData;
    const w = try r.int(u32);
    const h = try r.int(u32);
    const n = @as(u64, w) * h;
    _ = try limits.checkImage(w, h, n *| (if (ff) @as(u64, 8) else 4));
    if (ff) {
        if (n > r.buf.len / 8) return error.InvalidImageData;
    } else {
        const channels = try r.byte();
        if ((channels != 3 and channels != 4) or try r.byte() > 1 or n > (r.buf.len -| 8) *| @as(u64, 62)) return error.InvalidImageData;
    }
    var image = try t.alloc(a, w, h, if (ff) 8 else 4, limits);
    errdefer image.deinit();
    const out = t.pixels(&image);
    if (ff) {
        for (out) |*p| for ([_]u8{ 2, 1, 0, 3 }) |i| {
            p[i] = @intCast((@as(u32, try r.int(u16)) + 128) / 257);
        };
        return image;
    }

    var palette: [64]Pixel = @splat(@splat(0));
    var p: Pixel = .{ 0, 0, 0, 255 };
    var i: usize = 0;
    while (i < out.len) {
        const tag = try r.byte();
        var count: usize = 1;
        switch (tag) {
            0xfe, 0xff => {
                p[2] = try r.byte();
                p[1] = try r.byte();
                p[0] = try r.byte();
                if (tag == 0xff) p[3] = try r.byte();
            },
            0...63 => p = palette[tag],
            64...127 => {
                p[2] +%= ((tag >> 4) & 3) -% 2;
                p[1] +%= ((tag >> 2) & 3) -% 2;
                p[0] +%= (tag & 3) -% 2;
            },
            128...191 => {
                const tag2 = try r.byte();
                const dg = (tag & 63) -% 32;
                p[2] +%= dg +% (tag2 >> 4) -% 8;
                p[1] +%= dg;
                p[0] +%= dg +% (tag2 & 15) -% 8;
            },
            192...253 => count = (tag & 63) + 1,
        }
        if (count > out.len - i) return error.InvalidImageData;
        palette[hash(p)] = p;
        @memset(out[i..][0..count], p);
        i += count;
    }
    if (!std.mem.eql(u8, try r.take(8), ending)) return error.InvalidImageData;
    return image;
}

pub fn encode(w: *Writer, source: t.Source, fmt: t.Format) !void {
    const ff = fmt == .farbfeld;
    try w.writeAll(if (ff) "farbfeld" else "qoif");
    try w.writeInt(u32, source.width, .big);
    try w.writeInt(u32, source.height, .big);
    if (ff) {
        for (source.pixels) |p| for ([_]u8{ 2, 1, 0, 3 }) |i| {
            try w.writeInt(u16, @as(u16, p[i]) * 257, .big);
        };
        return;
    }
    try w.writeAll(&.{ 4, 0 });
    var palette: [64]Pixel = @splat(@splat(0));
    var prev: Pixel = .{ 0, 0, 0, 255 };
    var run: u8 = 0;
    for (source.pixels, 0..) |p, i| {
        if (std.mem.eql(u8, &p, &prev)) {
            run += 1;
            if (run == 62 or i + 1 == source.pixels.len) {
                try w.writeByte(0xc0 | (run - 1));
                run = 0;
            }
            continue;
        }
        if (run != 0) {
            try w.writeByte(0xc0 | (run - 1));
            run = 0;
        }
        const index = hash(p);
        if (std.mem.eql(u8, &palette[index], &p)) {
            try w.writeByte(index);
        } else if (prev[3] != p[3]) {
            try w.writeAll(&.{ 0xff, p[2], p[1], p[0], p[3] });
        } else {
            const dr = p[2] -% prev[2];
            const dg = p[1] -% prev[1];
            const db = p[0] -% prev[0];
            const rg = dr -% dg +% 8;
            const bg = db -% dg +% 8;
            if ((dr +% 2) | (dg +% 2) | (db +% 2) < 4) {
                try w.writeByte(0x40 | ((dr +% 2) << 4) | ((dg +% 2) << 2) | (db +% 2));
            } else if (dg +% 32 < 64 and rg | bg < 16) {
                try w.writeAll(&.{ 0x80 | (dg +% 32), (rg << 4) | bg });
            } else {
                try w.writeAll(&.{ 0xfe, p[2], p[1], p[0] });
            }
        }
        palette[index] = p;
        prev = p;
    }
    try w.writeAll(ending);
}
