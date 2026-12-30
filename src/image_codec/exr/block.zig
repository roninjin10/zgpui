//! EXR flat block layout. Each row stores one full scanline per channel,
//! ordered by channel name. Channels may have different sample widths.
const std = @import("std");
const t = @import("../types.zig");
pub const Channel = struct {
    name: []const u8,
    kind: u32,
    linear: bool,
    offset: usize,
    component: ?u2,

    pub fn size(self: Channel) usize {
        return if (self.kind == 1) 2 else 4;
    }

    pub fn read(r: *t.Reader, offset: usize) !?Channel {
        const name = try r.string(0);
        if (name.len == 0) return null;
        if (name.len > 255) return error.InvalidImageData;
        const kind = try r.int(u32);
        const linear = try r.byte();
        _ = try r.take(3);
        if (linear > 1 or kind > 2) return error.InvalidImageData;
        if (try r.int(u32) != 1 or try r.int(u32) != 1) return error.UnsupportedImageFormat;
        const component: ?u2 = if (name.len == 1) switch (name[0]) {
            'B' => 0,
            'G' => 1,
            'R' => 2,
            'A' => 3,
            else => null,
        } else null;
        return .{ .name = name, .kind = kind, .linear = linear != 0, .offset = offset, .component = component };
    }
};

pub const Block = struct {
    channels: []const Channel,
    w: usize,
    h: usize,
    bpp: usize,
    raw: []u8,

    pub fn row(self: Block, channel: Channel, y: usize) []u8 {
        const start = (self.bpp * y + channel.offset) * self.w;
        return self.raw[start..][0 .. self.w * channel.size()];
    }

    /// PXR24 differences are stored most-significant byte first in
    /// separate planes. Each FLOAT omits the least-significant byte.
    pub fn pxr24(self: Block, a: std.mem.Allocator, payload: []const u8) !void {
        var packed_size: usize = self.bpp;
        for (self.channels) |channel| if (channel.kind == 2) {
            packed_size -= 1;
        };
        const bytes = try a.alloc(u8, packed_size * self.w * self.h);
        defer a.free(bytes);
        try t.inflate(a, payload, bytes);
        var at: usize = 0;
        for (0..self.h) |y| for (self.channels) |channel| {
            const count = if (channel.kind == 2) 3 else channel.size();
            const row_bytes = self.row(channel, y);
            var prev: u32 = 0;
            for (0..self.w) |x| {
                var difference: u32 = 0;
                for (0..count) |i| difference = (difference << 8) | bytes[at + i * self.w + x];
                if (channel.kind == 2) difference <<= 8;
                prev +%= difference;
                if (channel.kind == 1) {
                    std.mem.writeInt(u16, row_bytes[2 * x ..][0..2], @truncate(prev), .little);
                } else std.mem.writeInt(u32, row_bytes[4 * x ..][0..4], prev, .little);
            }
            at += self.w * count;
        };
    }

    /// Both B44 variants use the same decoder. Three-byte uniform blocks
    /// and fourteen-byte differential blocks may be mixed within one plane.
    pub fn b44(self: Block, payload: []const u8) !void {
        var r: t.Reader = .{ .buf = payload };
        for (self.channels) |channel| {
            if (channel.kind != 1) {
                for (0..self.h) |y| @memcpy(self.row(channel, y), try r.take(self.w * 4));
                continue;
            }
            var y: usize = 0;
            while (y < self.h) : (y += 4) {
                var x: usize = 0;
                while (x < self.w) : (x += 4) {
                    const pixels = try unpack(&r);
                    for (0..@min(4, self.h - y)) |i| {
                        const dst = self.row(channel, y + i)[2 * x ..];
                        for (0..@min(4, self.w - x)) |j| {
                            const ordered = pixels[i * 4 + j];
                            const bits = if (ordered & 0x8000 != 0) ordered & 0x7fff else ~ordered;
                            std.mem.writeInt(u16, dst[j * 2 ..][0..2], if (channel.linear) linearize(bits) else bits, .little);
                        }
                    }
                }
            }
        }
        if (r.buf.len != 0) return error.InvalidImageData;
    }
};

fn linearize(bits: u16) u16 {
    if (bits & 0x7fff == 0) return 0xfc00;
    if (bits >= 0x7c00) return 0;
    const v: f32 = @floatCast(@as(f16, @bitCast(bits)));
    return @bitCast(@as(f16, @floatCast(8 * @log(v))));
}

fn unpack(r: *t.Reader) ![16]u16 {
    const anchor = std.mem.readInt(u16, (try r.take(2))[0..2], .big);
    if (r.buf.len == 0) return error.InvalidImageData;
    if (r.buf[0] >= 13 << 2) {
        _ = try r.byte();
        return @splat(anchor);
    }
    const packet = try r.take(12);
    const shift: u4 = @intCast(packet[0] >> 2);
    // Six-bit fields start with the shared exponent. Decode down the
    // first column and then across rows, in column-major field order.
    var out: [16]u16 = undefined;
    out[0] = anchor;
    for (1..16) |i| {
        const start = 3 * (i / 4);
        const chunk = std.mem.readInt(u24, packet[start..][0..3], .big);
        const code: u16 = @intCast((chunk >> @intCast(6 * (3 - i % 4))) & 63);
        const pos = (i % 4) * 4 + i / 4;
        const from = if (i < 4) pos - 4 else pos - 1;
        out[pos] = out[from] +% ((code -% 32) << shift);
    }
    return out;
}
