//! Common OpenEXR ZIP and RLE byte transforms used in regular and DWA blocks.
const std = @import("std");
const t = @import("../types.zig");
pub fn unpack(payload: []const u8, output: []u8) !void {
    var r: t.Reader = .{ .buf = payload };
    var at: usize = 0;
    while (at < output.len) {
        const tag: i8 = @bitCast(try r.byte());
        const count: usize = if (tag < 0) @abs(tag) else @as(usize, @intCast(tag)) + 1;
        if (count > output.len - at) return error.InvalidImageData;
        if (tag < 0) @memcpy(output[at..][0..count], try r.take(count)) else @memset(output[at..][0..count], try r.byte());
        at += count;
    }
    if (r.buf.len != 0) return error.InvalidImageData;
}

pub fn reconstruct(a: std.mem.Allocator, rle: bool, payload: []const u8, plain: []u8) !void {
    const encoded = try a.alloc(u8, plain.len);
    defer a.free(encoded);
    if (rle) try unpack(payload, encoded) else try t.inflate(a, payload, encoded);
    for (1..plain.len) |i| encoded[i] +%= encoded[i - 1] -% 128;
    for (plain, 0..) |*v, i| v.* = encoded[i / 2 + (i & 1) * ((plain.len + 1) / 2)];
}
