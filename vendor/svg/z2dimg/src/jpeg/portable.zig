// SPDX-FileCopyrightText: 2023 zune-image developers
// SPDX-License-Identifier: MIT
//! Portable GPUI JPEG reconstruction. Matches zune-jpeg 0.5.15 in
//! image 0.25.10. See LICENSE-zune-jpeg in this directory.
//!
//! The inverse transform has 12 fractional bits. Columns retain two
//! fractional bits for the row pass. Signed arithmetic wraps on extreme
//! coefficient values, as in zune's scalar and vector implementations.
const std = @import("std");
const Pixel = @import("../pixels.zig").Rgba8;
const Lanes = @Vector(8, i32);

fn lanes(comptime value: i32) Lanes {
    return @splat(value);
}

fn pass(x: [8]Lanes, comptime shift: u5, comptime bias: i32) [8]Lanes {
    const sum = (x[0] +% x[4]) *% lanes(4096) +% lanes(bias);
    const diff = (x[0] -% x[4]) *% lanes(4096) +% lanes(bias);
    const rot = (x[2] +% x[6]) *% lanes(2217);
    const outer = rot +% x[2] *% lanes(3135);
    const inner = rot -% x[6] *% lanes(7567);
    const even = [4]Lanes{ sum +% outer, diff +% inner, diff -% inner, sum -% outer };

    const a = x[7] +% x[3];
    const b = x[5] +% x[1];
    const base = (a +% b) *% lanes(4816);
    const low = base -% (x[7] +% x[1]) *% lanes(3685);
    const high = base -% (x[5] +% x[3]) *% lanes(10497);
    const p = a *% lanes(-8034);
    const q = b *% lanes(-1597);
    const odd = [4]Lanes{
        x[1] *% lanes(6149) +% low +% q,
        x[3] *% lanes(12586) +% high +% p,
        x[5] *% lanes(8410) +% high +% q,
        x[7] *% lanes(1223) +% low +% p,
    };
    var out: [8]Lanes = undefined;
    inline for (0..4) |i| {
        out[i] = (even[i] +% odd[i]) >> @splat(shift);
        out[7 - i] = (even[i] -% odd[i]) >> @splat(shift);
    }
    return out;
}

pub fn idct(coefficients: *const [64]i32, pixels: *[64]u8) void {
    if (std.mem.allEqual(i32, coefficients[1..], 0)) {
        @memset(pixels, clamp((coefficients[0] +% 1028) >> 3));
        return;
    }
    var rows: [8]Lanes = undefined;
    inline for (0..8) |i| rows[i] = coefficients[i * 8 ..][0..8].*;
    const columns = pass(rows, 10, 512);
    var transposed: [8]Lanes = undefined;
    inline for (0..8) |i| {
        inline for (0..8) |j| transposed[i][j] = columns[j][i];
    }
    const output = pass(transposed, 17, 512 + 65536 + (128 << 17));
    inline for (0..8) |i| {
        inline for (0..8) |j| pixels[i * 8 + j] = clamp(output[j][i]);
    }
}

fn clamp(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, 255));
}

/// BT.601 full-range inverse. zune rounds half-way values down.
pub fn ycbcr(y: u8, cb: u8, cr: u8) Pixel {
    const luma = (@as(i32, y) << 14) + 8191;
    const blue = @as(i32, cb) - 128;
    const red = @as(i32, cr) - 128;
    return .rgb(
        clamp((luma + 22970 * red) >> 14),
        clamp((luma - 5638 * blue - 11700 * red) >> 14),
        clamp((luma + 29032 * blue) >> 14),
    );
}
