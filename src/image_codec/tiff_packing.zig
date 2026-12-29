//! TIFF strip codecs with exact decoded length and bounded dictionaries.
const std = @import("std");
const t = @import("types.zig");

pub fn unpack(a: std.mem.Allocator, compression: u32, data: []const u8, dest: []u8) !void {
    switch (compression) {
        1 => {
            if (data.len < dest.len) return error.InvalidImageData;
            @memcpy(dest, data[0..dest.len]);
        },
        5 => try lzw(data, dest),
        8, 32946 => try t.inflate(a, data, dest),
        32773 => try packBits(data, dest),
        else => return error.UnsupportedImageFormat,
    }
}

fn packBits(data: []const u8, dest: []u8) !void {
    var r: t.Reader = .{ .buf = data };
    var pos: usize = 0;
    while (pos < dest.len) {
        const tag = try r.byte();
        if (tag == 128) continue;
        const count = if (tag < 128) @as(usize, tag) + 1 else 257 - @as(usize, tag);
        if (count > dest.len - pos) return error.InvalidImageData;
        const out = dest[pos..][0..count];
        if (tag < 128) @memcpy(out, try r.take(count)) else @memset(out, try r.byte());
        pos += count;
    }
}

const Bits = struct {
    r: t.Reader,
    data: u32 = 0,
    count: u5 = 0,

    fn take(self: *Bits, width: u5) !u16 {
        while (self.count < width) {
            self.data = (self.data << 8) | try self.r.byte();
            self.count += 8;
        }
        self.count -= width;
        return @intCast((self.data >> self.count) & ((@as(u32, 1) << width) - 1));
    }
};

/// TIFF stores codes most-significant bit first and increases the code
/// width one entry earlier than GIF. Each code references an earlier one.
fn lzw(data: []const u8, dest: []u8) !void {
    var bits: Bits = .{ .r = .{ .buf = data } };
    var parent: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var stack: [4096]u8 = undefined;
    var prev: ?u16 = null;
    var first: u8 = 0;
    var width: u5 = 9;
    var next: u16 = 258;
    var pos: usize = 0;
    while (pos < dest.len) {
        const code = try bits.take(width);
        if (code == 256) {
            prev = null;
            width = 9;
            next = 258;
            continue;
        }
        if (code == 257 or code > next) return error.InvalidImageData;
        var node = code;
        var size: usize = 0;
        if (node == next) {
            node = prev orelse return error.InvalidImageData;
            stack[0] = first;
            size = 1;
        }
        while (node >= 258) {
            stack[size] = suffix[node];
            node = parent[node];
            size += 1;
        }
        first = @intCast(node);
        if (size >= dest.len - pos) return error.InvalidImageData;
        dest[pos] = first;
        pos += 1;
        while (size != 0) {
            size -= 1;
            dest[pos] = stack[size];
            pos += 1;
        }
        if (prev) |last| {
            if (next < 4096) {
                parent[next] = last;
                suffix[next] = first;
                next += 1;
                if (width < 12 and next == (@as(u32, 1) << width) - 1) width += 1;
            }
        }
        prev = code;
    }
}

pub fn predict(row: []u8, samples: u32, depth: u32, endian: std.builtin.Endian) !void {
    switch (depth) {
        8 => for (samples..row.len) |i| {
            row[i] +%= row[i - samples];
        },
        16 => try predictWide(u16, row, samples, endian),
        32 => try predictWide(u32, row, samples, endian),
        else => return error.UnsupportedImageFormat,
    }
}

fn predictWide(comptime T: type, row: []u8, samples: u32, endian: std.builtin.Endian) !void {
    const n = @sizeOf(T);
    for (samples..row.len / n) |i| {
        const left = std.mem.readInt(T, row[(i - samples) * n ..][0..n], endian);
        const dst = row[i * n ..][0..n];
        std.mem.writeInt(T, dst, std.mem.readInt(T, dst, endian) +% left, endian);
    }
}
