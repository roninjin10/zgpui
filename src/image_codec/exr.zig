//! OpenEXR flat RGB(A) images, scanlines and the full-resolution tile level.
//! Read UINT, HALF and FLOAT with NONE, RLE, ZIPS and ZIP compression.
//! The display window determines output size. Crop the data window to it.
const std = @import("std");
const t = @import("types.zig");
const Reader = t.Reader;
const Writer = std.Io.Writer;
const magic = "\x76\x2f\x31\x01";

const Window = struct {
    x: i32,
    y: i32,
    w: u32,
    h: u32,

    fn read(data: []const u8) !Window {
        var r: Reader = .{ .buf = data };
        const x = try r.int(i32);
        const y = try r.int(i32);
        const w = @as(i64, try r.int(i32)) - x + 1;
        const h = @as(i64, try r.int(i32)) - y + 1;
        if (w <= 0 or h <= 0 or w > std.math.maxInt(i32) or h > std.math.maxInt(i32)) return error.InvalidImageDimensions;
        return .{ .x = x, .y = y, .w = @intCast(w), .h = @intCast(h) };
    }
};

const Channel = struct {
    component: ?u2,
    kind: u32,

    fn size(self: Channel) usize {
        return if (self.kind == 1) 2 else 4;
    }
};

const Header = struct {
    channels: [64]Channel = undefined,
    count: usize = 0,
    bytes_per_pixel: usize = 0,
    alpha: bool = false,
    compression: u8 = 255,
    data: ?Window = null,
    display: ?Window = null,
    tile_w: u32 = 0,
    tile_h: u32 = 0,

    fn read(r: *Reader) !Header {
        if (!std.mem.eql(u8, try r.take(4), magic)) return error.InvalidImageData;
        const version = try r.int(u32);
        if (version & 255 != 2 or version & ~@as(u32, 0x6ff) != 0) return error.UnsupportedImageFormat;
        var header = Header{};
        while (true) {
            const name = try r.string(0);
            if (name.len == 0) break;
            const kind = try r.string(0);
            if (kind.len == 0 or name.len > 255 or kind.len > 255) return error.InvalidImageData;
            const value = try r.take(try r.int(u32));
            if (std.mem.eql(u8, name, "channels")) {
                try header.readChannels(value);
            } else if (std.mem.eql(u8, name, "compression")) {
                if (value.len != 1) return error.InvalidImageData;
                header.compression = value[0];
            } else if (std.mem.eql(u8, name, "dataWindow")) {
                header.data = try Window.read(value);
            } else if (std.mem.eql(u8, name, "displayWindow")) {
                header.display = try Window.read(value);
            } else if (std.mem.eql(u8, name, "tiles")) {
                var tiles: Reader = .{ .buf = value };
                header.tile_w = try tiles.int(u32);
                header.tile_h = try tiles.int(u32);
                if (header.tile_w == 0 or header.tile_h == 0 or try tiles.byte() & 15 > 2) return error.InvalidImageData;
            }
        }
        if (header.compression > 3) return error.UnsupportedImageFormat;
        if (header.count == 0 or header.data == null or header.display == null or (header.tile_w != 0) != (version & 0x200 != 0)) return error.InvalidImageData;
        return header;
    }

    fn readChannels(self: *Header, value: []const u8) !void {
        if (self.count != 0) return error.InvalidImageData;
        var channels: Reader = .{ .buf = value };
        var used: [4]bool = @splat(false);
        while (true) {
            const name = try channels.string(0);
            if (name.len == 0) break;
            const kind = try channels.int(u32);
            _ = try channels.take(4);
            if (self.count == self.channels.len or kind > 2 or try channels.int(u32) != 1 or try channels.int(u32) != 1) return error.UnsupportedImageFormat;
            const component: ?u2 = if (name.len == 1) switch (name[0]) {
                'B' => 0,
                'G' => 1,
                'R' => 2,
                'A' => 3,
                else => null,
            } else null;
            if (component) |k| {
                if (used[k]) return error.InvalidImageData;
                used[k] = true;
            }
            const channel = Channel{ .kind = kind, .component = component };
            self.channels[self.count] = channel;
            self.bytes_per_pixel += channel.size();
            self.count += 1;
        }
        if (!used[0] or !used[1] or !used[2]) return error.UnsupportedImageFormat;
        self.alpha = used[3];
    }
};

pub fn decode(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    var r: Reader = .{ .buf = bytes };
    const header = try Header.read(&r);
    const display = header.display.?;
    const data = header.data.?;
    const native: u8 = if (header.alpha) 16 else 12;
    _ = try limits.checkImage(display.w, display.h, @as(u64, display.w) * display.h *| native);
    _ = try limits.checkImage(data.w, data.h, @as(u64, data.w) * data.h *| header.bytes_per_pixel);
    const tiled = header.tile_w != 0;
    const stride_x = if (tiled) @min(header.tile_w, data.w) else data.w;
    const stride_y = if (tiled) @min(header.tile_h, data.h) else if (header.compression == 3) @as(u32, 16) else 1;
    const nx = (data.w - 1) / stride_x + 1;
    const ny = (data.h - 1) / stride_y + 1;
    if (@as(u64, nx) * ny > r.buf.len / 8) return error.InvalidImageData;
    var out = try t.alloc(a, display.w, display.h, native, limits);
    errdefer out.deinit();
    const pixels = t.pixels(&out);
    @memset(pixels, .{ 0, 0, 0, if (header.alpha) 0 else 255 });

    for (0..ny) |iy| for (0..nx) |ix| {
        const offset = try r.int(u64);
        if (offset >= bytes.len) return error.InvalidImageData;
        const dx = ix * stride_x;
        const dy = iy * stride_y;
        const w = @min(data.w - dx, stride_x);
        const h = @min(data.h - dy, stride_y);
        var chunk: Reader = .{ .buf = bytes[@intCast(offset)..] };
        if (tiled) {
            if (try chunk.int(u32) != ix or try chunk.int(u32) != iy or try chunk.int(u64) != 0) return error.InvalidImageData;
        } else if (try chunk.int(i32) != @as(i64, data.y) + @as(i64, @intCast(dy))) return error.InvalidImageData;
        const payload = try chunk.take(try chunk.int(u32));
        const size = w * h * header.bytes_per_pixel;
        if (payload.len > size) return error.InvalidImageData;
        var scratch: ?[]u8 = null;
        defer if (scratch) |buf| a.free(buf);
        if (payload.len != size) scratch = try uncompress(a, header.compression, payload, size);
        var raw: Reader = .{ .buf = scratch orelse payload };
        const left = @as(i64, data.x) - display.x + @as(i64, @intCast(dx));
        const top = @as(i64, data.y) - display.y + @as(i64, @intCast(dy));
        for (0..h) |row| {
            const y = top + @as(i64, @intCast(row));
            for (header.channels[0..header.count]) |channel| {
                const samples = try raw.take(w * channel.size());
                const k = channel.component orelse continue;
                if (y < 0 or y >= display.h) continue;
                var stream: Reader = .{ .buf = samples };
                for (0..w) |column| {
                    const value: f32 = switch (channel.kind) {
                        0 => @floatFromInt(try stream.int(u32)),
                        1 => @floatCast(@as(f16, @bitCast(try stream.int(u16)))),
                        2 => @bitCast(try stream.int(u32)),
                        else => unreachable,
                    };
                    const x = left + @as(i64, @intCast(column));
                    if (x >= 0 and x < display.w) pixels[@intCast(y * display.w + x)][k] = t.floatByte(value);
                }
            }
        }
    };
    return out;
}

fn uncompress(a: std.mem.Allocator, compression: u8, payload: []const u8, size: usize) ![]u8 {
    if (compression == 0) return error.InvalidImageData;
    const encoded = try a.alloc(u8, size);
    defer a.free(encoded);
    if (compression == 1) {
        var r: Reader = .{ .buf = payload };
        var at: usize = 0;
        while (at < size) {
            const tag: i8 = @bitCast(try r.byte());
            const count: usize = if (tag < 0) @abs(tag) else @as(usize, @intCast(tag)) + 1;
            if (count > size - at) return error.InvalidImageData;
            if (tag < 0) @memcpy(encoded[at..][0..count], try r.take(count)) else @memset(encoded[at..][0..count], try r.byte());
            at += count;
        }
        if (r.buf.len != 0) return error.InvalidImageData;
    } else try t.inflate(a, payload, encoded);
    for (1..size) |i| encoded[i] +%= encoded[i - 1] -% 128;
    const plain = try a.alloc(u8, size);
    for (plain, 0..) |*v, i| v.* = encoded[i / 2 + (i & 1) * ((size + 1) / 2)];
    return plain;
}

fn attr(w: *Writer, name: []const u8, kind: []const u8, len: u32) !void {
    try w.writeAll(name);
    try w.writeByte(0);
    try w.writeAll(kind);
    try w.writeByte(0);
    try w.writeInt(u32, len, .little);
}

pub fn encode(w: *Writer, source: t.Source) !void {
    if (source.width > (std.math.maxInt(u32) - 8) / 16) return error.ImageTooLarge;
    // The offset table uses absolute positions. Generate the fixed-size
    // attribute block with a bounded writer to compute the first position.
    var data: [512]u8 = undefined;
    var head: Writer = .fixed(&data);
    try head.writeAll(magic);
    try head.writeInt(u32, 2, .little);
    try attr(&head, "channels", "chlist", 73);
    for ("ABGR") |name| {
        try head.writeAll(&.{ name, 0 });
        try head.writeInt(u32, 2, .little);
        try head.writeInt(u32, 0, .little);
        try head.writeInt(u32, 1, .little);
        try head.writeInt(u32, 1, .little);
    }
    try head.writeByte(0);
    try attr(&head, "compression", "compression", 1);
    try head.writeByte(0);
    for ([_][]const u8{ "dataWindow", "displayWindow" }) |name| {
        try attr(&head, name, "box2i", 16);
        try head.writeInt(u64, 0, .little);
        try head.writeInt(u32, source.width - 1, .little);
        try head.writeInt(u32, source.height - 1, .little);
    }
    try attr(&head, "lineOrder", "lineOrder", 1);
    try head.writeByte(0);
    try attr(&head, "pixelAspectRatio", "float", 4);
    try head.writeInt(u32, @bitCast(@as(f32, 1)), .little);
    try attr(&head, "screenWindowCenter", "v2f", 8);
    try head.writeInt(u64, 0, .little);
    try attr(&head, "screenWindowWidth", "float", 4);
    try head.writeInt(u32, @bitCast(@as(f32, 1)), .little);
    try head.writeByte(0);
    try w.writeAll(head.buffered());
    const stride = source.width * 16;
    const start = @as(u64, head.end) + @as(u64, source.height) * 8;
    for (0..source.height) |i| try w.writeInt(u64, start + @as(u64, i) * (stride + 8), .little);
    for (0..source.height) |i| {
        try w.writeInt(u32, @intCast(i), .little);
        try w.writeInt(u32, stride, .little);
        for ([_]u8{ 3, 0, 1, 2 }) |channel| for (source.pixels[i * source.width ..][0..source.width]) |p| {
            const v = @as(f32, @floatFromInt(p[channel])) / 255;
            try w.writeInt(u32, @bitCast(v), .little);
        };
    }
}
