//! Radiance RGBE with planar RLE and legacy interleaved scanlines.
const std = @import("std");
const t = @import("types.zig");
const Pixel = t.Pixel;

pub fn decode(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    var r: t.Reader = .{ .buf = bytes };
    const sig = try line(&r);
    if (!std.mem.eql(u8, sig, "#?RADIANCE") and !std.mem.eql(u8, sig, "#?RGBE")) return error.InvalidImageData;
    while (true) {
        const text = try line(&r);
        if (text.len == 0) break;
        if (std.mem.startsWith(u8, text, "FORMAT=") and !std.mem.eql(u8, text, "FORMAT=32-bit_rle_rgbe")) return error.UnsupportedImageFormat;
    }
    var dimensions = std.mem.tokenizeAny(u8, try line(&r), " \t");
    const y = dimensions.next() orelse return error.InvalidImageData;
    const h = std.fmt.parseInt(u32, dimensions.next() orelse return error.InvalidImageData, 10) catch return error.InvalidImageData;
    const x = dimensions.next() orelse return error.InvalidImageData;
    const w = std.fmt.parseInt(u32, dimensions.next() orelse return error.InvalidImageData, 10) catch return error.InvalidImageData;
    if (y.len != 2 or x.len != 2 or y[1] != 'Y' or x[1] != 'X' or (x[0] != '+' and x[0] != '-') or (y[0] != '+' and y[0] != '-')) return error.UnsupportedImageFormat;
    var image = try t.alloc(a, w, h, 12, limits);
    errdefer image.deinit();
    const out = t.pixels(&image);
    for (0..h) |iy| {
        const start = (if (y[0] == '-') iy else h - 1 - iy) * w;
        const row = out[start..][0..w];
        try readRow(&r, row);
        for (row) |*p| {
            const src = p.*;
            p.* = .{ toByte(src[2], src[3]), toByte(src[1], src[3]), toByte(src[0], src[3]), 255 };
        }
        if (x[0] == '-') std.mem.reverse(Pixel, row);
    }
    return image;
}

fn line(r: *t.Reader) ![]const u8 {
    return std.mem.trim(u8, try r.string('\n'), " \t\r");
}

fn readRow(r: *t.Reader, row: []Pixel) !void {
    if (r.buf.len < 4) return error.InvalidImageData;
    if (r.buf[0] == 2 and r.buf[1] == 2 and r.buf[2] < 128 and row.len >= 8 and row.len <= 32767) {
        const header = try r.take(4);
        if (std.mem.readInt(u16, header[2..4], .big) != row.len) return error.InvalidImageData;
        for (0..4) |channel| {
            var i: usize = 0;
            while (i < row.len) {
                const value = try r.byte();
                const count = if (value > 128) value - 128 else value;
                if (count == 0 or count > row.len - i) return error.InvalidImageData;
                if (value > 128) {
                    const v = try r.byte();
                    for (row[i..][0..count]) |*p| p[channel] = v;
                } else {
                    for (row[i..][0..count], try r.take(count)) |*p, v| p[channel] = v;
                }
                i += count;
            }
        }
    } else {
        var i: usize = 0;
        var shift: u8 = 0;
        while (i < row.len) {
            const p = (try r.take(4))[0..4].*;
            if (p[0] == 1 and p[1] == 1 and p[2] == 1) {
                if (i == 0 or shift >= 32) return error.InvalidImageData;
                const count = @as(u32, p[3]) << @intCast(shift);
                if (count > row.len - i) return error.InvalidImageData;
                @memset(row[i..][0..count], row[i - 1]);
                i += count;
                shift += 8;
            } else {
                row[i] = p;
                i += 1;
                shift = 0;
            }
        }
    }
}

// The radiance of a channel is mantissa * 2^(exponent - 136).
// Compute the rounded UNORM8 result directly. A mantissa of 255 with
// exponent 119 is already below half a unit. Exponents of 136 and above
// saturate every nonzero mantissa. This also avoids a dependency on ldexp
// when LLVM turns floating-point powers of two into calls to the C runtime.
fn toByte(mantissa: u8, exponent: u8) u8 {
    if (mantissa == 0 or exponent <= 119) return 0;
    if (exponent >= 136) return 255;
    const shift: u5 = @intCast(136 - exponent);
    const half = @as(u32, 1) << (shift - 1);
    return @intCast(@min(255, (@as(u32, mantissa) * 255 + half) >> shift));
}

fn rgbe(p: Pixel) Pixel {
    const max = @max(p[0], p[1], p[2]);
    if (max == 0) return @splat(0);
    const shift: u5 = if (max == 255) 7 else 8 + @as(u5, @clz(max));
    var result: Pixel = undefined;
    inline for (0..3) |i| result[i] = @intCast((@as(u32, p[2 - i]) << shift) / 255);
    result[3] = 136 - @as(u8, shift);
    return result;
}

test "Radiance HDR every mantissa and exponent rounds to the nearest clipped byte" {
    var scale: f64 = 0x1p-136;
    for (0..256) |exponent| {
        for (0..256) |mantissa| {
            const expected: u8 = @intFromFloat(@min(255, @round(@as(f64, @floatFromInt(mantissa)) * 255 * scale)));
            try std.testing.expectEqual(expected, toByte(@intCast(mantissa), @intCast(exponent)));
        }
        scale *= 2;
    }
    for (0..256) |value| {
        const channel: u8 = @intCast(value);
        const out = rgbe(.{ 0, channel / 2, channel, 255 });
        if (channel == 0) {
            try std.testing.expectEqual(@as(Pixel, @splat(0)), out);
        } else {
            try std.testing.expect(out[0] >= 128);
            // RGBE truncates each mantissa at the shared exponent.
            // At the brightest end that loses up to one byte value.
            var normal = @as(f64, @floatFromInt(channel)) / 255;
            var exponent: u8 = 128;
            if (normal == 1) {
                normal *= 0.5;
                exponent += 1;
            }
            while (normal < 0.5) {
                normal *= 2;
                exponent -= 1;
            }
            try std.testing.expectEqual(exponent, out[3]);
            try std.testing.expectEqual(@as(u8, @intFromFloat(normal * 256)), out[0]);
            const decoded = toByte(out[0], out[3]);
            try std.testing.expect(decoded <= channel and channel - decoded <= 1);
            const secondary = toByte(out[1], out[3]);
            try std.testing.expect(secondary <= channel / 2 and channel / 2 - secondary <= 1);
            try std.testing.expectEqual(0, out[2]);
        }
    }
}

pub fn encode(w: *std.Io.Writer, source: t.Source) !void {
    try w.print("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y {d} +X {d}\n", .{ source.height, source.width });
    const width = source.width;
    for (0..source.height) |y| {
        const row = source.pixels[y * width ..][0..width];
        if (width < 8 or width > 32767) {
            for (row) |p| try w.writeAll(&rgbe(p));
        } else {
            try w.writeAll(&.{ 2, 2 });
            try w.writeInt(u16, @intCast(width), .big);
            for (0..4) |channel| {
                var i: usize = 0;
                while (i < width) {
                    const n = @min(width - i, 128);
                    try w.writeByte(@intCast(n));
                    for (row[i..][0..n]) |p| try w.writeByte(rgbe(p)[channel]);
                    i += n;
                }
            }
        }
    }
}
