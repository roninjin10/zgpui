//! OpenEXR flat RGB(A) images, scanlines and the full-resolution tile level.
//! Read the first RGB(A) layer, including multipart files. Codec credits
//! and fixture provenance are in exr/NOTICE.md.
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

const Channel = @import("exr/block.zig").Channel;
const Block = @import("exr/block.zig").Block;

const Header = struct {
    channel_bytes: []const u8 = "",
    count: usize = 0,
    bytes_per_pixel: usize = 0,
    rgb: bool = false,
    alpha: bool = false,
    compression: u8 = 255,
    data: ?Window = null,
    display: ?Window = null,
    tile_w: u32 = 0,
    tile_h: u32 = 0,
    levels: u8 = 0,
    round_up: bool = false,

    fn read(r: *Reader, version: u32) !Header {
        var header = Header{};
        var tiled = (version & 0x200 != 0);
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
            } else if (std.mem.eql(u8, name, "type")) {
                if (std.mem.eql(u8, value, "tiledimage")) {
                    tiled = true;
                } else if (std.mem.eql(u8, value, "scanlineimage")) {
                    tiled = false;
                } else return error.UnsupportedImageFormat;
            } else if (std.mem.eql(u8, name, "tiles")) {
                var tiles: Reader = .{ .buf = value };
                header.tile_w = try tiles.int(u32);
                header.tile_h = try tiles.int(u32);
                const mode = try tiles.byte();
                header.levels = mode & 15;
                header.round_up = mode >> 4 != 0;
                if (header.tile_w == 0 or header.tile_h == 0 or header.levels > 2 or mode >> 4 > 1) return error.InvalidImageData;
            }
        }
        if (header.compression > 11) return error.UnsupportedImageFormat;
        if (header.count == 0 or header.data == null or header.display == null or (header.tile_w != 0) != tiled) return error.InvalidImageData;
        return header;
    }

    fn readChannels(self: *Header, value: []const u8) !void {
        if (self.count != 0) return error.InvalidImageData;
        var channels: Reader = .{ .buf = value };
        var used: [4]bool = @splat(false);
        var previous: []const u8 = "";
        while (try Channel.read(&channels, self.bytes_per_pixel)) |channel| {
            if (std.mem.order(u8, previous, channel.name) != .lt) return error.InvalidImageData;
            previous = channel.name;
            if (channel.component) |k| used[k] = true;
            self.bytes_per_pixel += channel.size();
            self.count += 1;
        }
        if (channels.buf.len != 0) return error.InvalidImageData;
        self.channel_bytes = value;
        self.rgb = used[0] and used[1] and used[2];
        self.alpha = used[3];
    }

    fn rows(self: Header) u32 {
        return switch (self.compression) {
            0, 1, 2 => 1,
            3, 5 => 16,
            4, 6, 7, 8, 10 => 32,
            9, 11 => 256,
            else => unreachable,
        };
    }
    fn smaller(self: Header, size: u32) u32 {
        return @max(1, (size + @as(u32, @intFromBool(self.round_up))) / 2);
    }
    fn countAxis(self: Header, size: u32, tile: u32) u64 {
        var length = size;
        var result: u64 = 0;
        while (true) {
            result += (length - 1) / tile + 1;
            if (length == 1) return result;
            length = self.smaller(length);
        }
    }

    // Multipart offset tables are adjacent and include every mip or rip
    // level, even though only the selected part's largest level is decoded.
    fn chunks(self: Header) u64 {
        var w = self.data.?.w;
        var h = self.data.?.h;
        if (self.tile_w == 0) return (h - 1) / self.rows() + 1;
        if (self.levels == 2) return self.countAxis(w, self.tile_w) *| self.countAxis(h, self.tile_h);
        var result: u64 = 0;
        while (true) {
            result +|= @as(u64, (w - 1) / self.tile_w + 1) * ((h - 1) / self.tile_h + 1);
            if (self.levels == 0 or (w == 1 and h == 1)) return result;
            w = self.smaller(w);
            h = self.smaller(h);
        }
    }
};

const Selection = struct {
    header: Header,
    part: ?u32,
    preceding: u64,
    start: usize = 0,

    fn read(r: *Reader) !Selection {
        const total = r.buf.len;
        if (!std.mem.eql(u8, try r.take(4), magic)) return error.InvalidImageData;
        const version = try r.int(u32);
        // Like exr 1.74.3, reject deep data even in an unselected part.
        if (version & 255 != 2 or version & ~@as(u32, 0x16ff) != 0) return error.UnsupportedImageFormat;
        const multipart = version & 0x1000 != 0;
        if (multipart and version & 0x200 != 0) return error.InvalidImageData;
        var selected: ?Selection = null;
        var part: u32 = 0;
        var chunks: u64 = 0;
        while (true) {
            const header = try Header.read(r, version);
            if (selected == null and header.rgb) selected = .{ .header = header, .preceding = chunks, .part = if (multipart) part else null };
            chunks +|= header.chunks();
            if (!multipart) break;
            if (r.buf.len == 0) return error.InvalidImageData;
            if (r.buf[0] == 0) {
                _ = try r.byte();
                break;
            }
            if (part == std.math.maxInt(u32)) return error.InvalidImageData;
            part += 1;
        }
        var layer = selected orelse return error.UnsupportedImageFormat;
        if (layer.header.compression > 9) return error.UnsupportedImageFormat;
        if (chunks > r.buf.len / 8) return error.InvalidImageData;
        layer.start = total - r.buf.len + @as(usize, @intCast(chunks)) * 8;
        _ = try r.take(@as(usize, @intCast(layer.preceding)) * 8);
        return layer;
    }
};

pub fn decode(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    var r: Reader = .{ .buf = bytes };
    const selection = try Selection.read(&r);
    const header = selection.header;
    const display = header.display.?;
    const data = header.data.?;
    const native: u8 = if (header.alpha) 16 else 12;
    _ = try limits.checkImage(display.w, display.h, @as(u64, display.w) * display.h *| native);
    _ = try limits.checkImage(data.w, data.h, @as(u64, data.w) * data.h *| header.bytes_per_pixel);
    const tiled = header.tile_w != 0;
    const stride_x = if (tiled) @min(header.tile_w, data.w) else data.w;
    const stride_y = if (tiled) @min(header.tile_h, data.h) else header.rows();
    const nx = (data.w - 1) / stride_x + 1;
    const ny = (data.h - 1) / stride_y + 1;
    if (@as(u64, nx) * ny > r.buf.len / 8) return error.InvalidImageData;
    const channels = try a.alloc(Channel, header.count);
    defer a.free(channels);
    var list: Reader = .{ .buf = header.channel_bytes };
    var bytes_per_pixel: usize = 0;
    for (channels) |*item| {
        item.* = (try Channel.read(&list, bytes_per_pixel)) orelse return error.InvalidImageData;
        bytes_per_pixel += item.size();
    }
    var out = try t.alloc(a, display.w, display.h, native, limits);
    errdefer out.deinit();
    const pixels = t.pixels(&out);
    @memset(pixels, .{ 0, 0, 0, if (header.alpha) 0 else 255 });

    for (0..ny) |iy| for (0..nx) |ix| {
        const offset = try r.int(u64);
        if (offset < selection.start or offset >= bytes.len) return error.InvalidImageData;
        const dx = ix * stride_x;
        const dy = iy * stride_y;
        const w: usize = @min(data.w - dx, stride_x);
        const h: usize = @min(data.h - dy, stride_y);
        var chunk: Reader = .{ .buf = bytes[@intCast(offset)..] };
        if (selection.part) |id| if (try chunk.int(u32) != id) return error.InvalidImageData;
        if (tiled) {
            if (try chunk.int(u32) != ix or try chunk.int(u32) != iy or try chunk.int(u64) != 0) return error.InvalidImageData;
        } else if (try chunk.int(i32) != @as(i64, data.y) + @as(i64, @intCast(dy))) return error.InvalidImageData;
        const payload = try chunk.take(try chunk.int(u32));
        const size = w * h * header.bytes_per_pixel;
        if (payload.len > size) return error.InvalidImageData;
        var scratch: ?[]u8 = null;
        defer if (scratch) |buf| a.free(buf);
        if (payload.len != size) {
            scratch = try a.alloc(u8, size);
            const block = Block{ .channels = channels, .w = w, .h = h, .bpp = header.bytes_per_pixel, .raw = scratch.? };
            switch (header.compression) {
                1...3 => try @import("exr/predict.zig").reconstruct(a, header.compression == 1, payload, block.raw),
                4 => try @import("exr/piz.zig").decode(a, block, payload),
                5 => try block.pxr24(a, payload),
                6, 7 => try block.b44(payload),
                8, 9 => try @import("exr/dwa.zig").decode(a, block, payload),
                else => return error.InvalidImageData,
            }
        }
        var raw: Reader = .{ .buf = scratch orelse payload };
        const left = @as(i64, data.x) - display.x + @as(i64, @intCast(dx));
        const top = @as(i64, data.y) - display.y + @as(i64, @intCast(dy));
        for (0..h) |row| {
            const y = top + @as(i64, @intCast(row));
            for (channels) |channel| {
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

const fixtures = .{ "piz", "pxr24", "b44", "b44a", "dwaa", "dwab", "dwa-tile", "many", "multi" };

test "ImageCodec EXR first full-resolution RGB part and compressed samples match image 0.25.10" {
    inline for (fixtures) |name| {
        const bytes = @embedFile("exr/fixtures/" ++ name ++ ".exr");
        var bmp = try decode(std.testing.allocator, bytes, .{});
        defer bmp.deinit();
        try std.testing.expectEqualSlices(u8, @embedFile("exr/fixtures/" ++ name ++ ".exr.bgra"), bmp.data);
    }
    try std.testing.expectError(error.UnsupportedImageFormat, decode(std.testing.allocator, @embedFile("exr/fixtures/y.exr"), .{}));
}

fn exercise(a: std.mem.Allocator, bytes: []const u8) !void {
    var bmp = try decode(a, bytes, .{});
    defer bmp.deinit();
}

test "ImageCodec EXR failure at every decoder allocation releases all planes and metadata" {
    inline for (fixtures) |name| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise, .{@as([]const u8, @embedFile("exr/fixtures/" ++ name ++ ".exr"))});
    }
}

// Fixtures use exact limits, including the wider auxiliary-channel storage.
test "ImageCodec EXR display and sample dimensions are bounded independently of compressed size" {
    const a = std.testing.allocator;
    const many = @embedFile("exr/fixtures/many.exr");
    try std.testing.expectError(error.ImageTooLarge, decode(a, many, .{ .max_image_bytes = 72 * 2 * 4 - 1 }));
    var small = try decode(a, many, .{ .max_image_bytes = 72 * 2 * 4 });
    defer small.deinit();
    const image = @embedFile("exr/fixtures/b44a.exr");
    try std.testing.expectError(error.ImageTooLarge, decode(a, image, .{ .max_image_bytes = 13 * 35 * 16 - 1 }));
    var at_limit = try decode(a, image, .{ .max_image_bytes = 13 * 35 * 16 });
    defer at_limit.deinit();
}

fn firstChunk(bytes: []const u8) !usize {
    var r: Reader = .{ .buf = bytes };
    _ = try Selection.read(&r);
    return @intCast(try r.int(u64));
}

test "ImageCodec EXR chunk truncation, signed lengths and part identifiers" {
    const a = std.testing.allocator;
    inline for (fixtures) |name| {
        const original = @embedFile("exr/fixtures/" ++ name ++ ".exr");
        const bytes = try a.dupe(u8, original);
        defer a.free(bytes);
        var r: Reader = .{ .buf = bytes };
        const selected = try Selection.read(&r);
        const chunk = try firstChunk(bytes);
        const size = chunk + @as(usize, if (selected.part != null) 4 else 0) + @as(usize, if (selected.header.tile_w != 0) 16 else 4);
        const end = size + 4 + std.mem.readInt(u32, bytes[size..][0..4], .little);
        try std.testing.expectError(error.InvalidImageData, decode(a, bytes[0 .. end - 1], .{}));
        std.mem.writeInt(i32, bytes[size..][0..4], -1, .little);
        try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
        @memcpy(bytes, original);
        if (selected.part != null) {
            std.mem.writeInt(u32, bytes[chunk..][0..4], 0, .little);
            try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
        }
        std.mem.writeInt(u64, bytes[bytes.len - r.buf.len ..][0..8], selected.start - 1, .little);
        try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
    }
}

test "ImageCodec EXR PIZ bitmap and Huffman corruption, and truncated B44 fields" {
    const a = std.testing.allocator;
    const original = @embedFile("exr/fixtures/piz.exr");
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    const at = 8 + try firstChunk(bytes);
    const low = std.mem.readInt(u16, bytes[at..][0..2], .little);
    const high = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .little);
    const table = at + 8 + high - low + 1;
    std.mem.writeInt(u16, bytes[at + 2 ..][0..2], 8192, .little);
    try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
    for (0..4) |i| {
        @memcpy(bytes, original);
        std.mem.writeInt(u32, bytes[table + i * 4 ..][0..4], 0xffffffff, .little);
        try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
    }
    @memcpy(bytes, original);
    @memset(bytes[table + 20 ..][0..4], 0);
    try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
    const b44 = @embedFile("exr/fixtures/b44.exr");
    const truncated = try a.dupe(u8, b44);
    defer a.free(truncated);
    const b44_size = 4 + try firstChunk(b44);
    std.mem.writeInt(u32, truncated[b44_size..][0..4], 13, .little);
    try std.testing.expectError(error.InvalidImageData, decode(a, truncated, .{}));
}

test "ImageCodec EXR DWA counters and channel rules checked before coefficient allocation" {
    const a = std.testing.allocator;
    const original = @embedFile("exr/fixtures/dwaa.exr");
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    const start = 8 + try firstChunk(bytes);
    for (0..11) |i| {
        @memcpy(bytes, original);
        std.mem.writeInt(i64, bytes[start + 8 * i ..][0..8], -1, .little);
        try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
        if (i == 0) continue;
        std.mem.writeInt(i64, bytes[start + 8 * i ..][0..8], std.math.maxInt(i64), .little);
        try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
    }
    @memcpy(bytes, original);
    std.mem.writeInt(u16, bytes[start + 88 ..][0..2], 1, .little);
    try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
    @memcpy(bytes, original);
    const first_rule = start + 90;
    const flags = first_rule + std.mem.findScalar(u8, bytes[first_rule..], 0).? + 1;
    bytes[flags] = 0xff;
    try std.testing.expectError(error.InvalidImageData, decode(a, bytes, .{}));
}

test "ImageCodec EXR legacy DWA rules, standalone FLOAT color and deflated AC" {
    const a = std.testing.allocator;
    const original = @embedFile("exr/fixtures/dwa-tile.exr");
    const start = try firstChunk(original) + 20;
    const rules = std.mem.readInt(u16, original[start + 88 ..][0..2], .little);
    // This single tile has the same classification under the old rules.
    // Omit the explicit rule list and mark the payload as DWA version 1.
    const bytes = try a.alloc(u8, original.len - rules);
    defer a.free(bytes);
    @memcpy(bytes[0 .. start + 88], original[0 .. start + 88]);
    @memcpy(bytes[start + 88 ..], original[start + 88 + rules ..]);
    std.mem.writeInt(u32, bytes[start - 4 ..][0..4], @intCast(bytes.len - start), .little);
    std.mem.writeInt(u64, bytes[start..][0..8], 1, .little);
    var bmp = try decode(a, bytes, .{});
    defer bmp.deinit();
    try std.testing.expectEqualSlices(u8, @embedFile("exr/fixtures/dwa-tile.exr.bgra"), bmp.data);
}

test "ImageCodec EXR a zero-length DWA chunk clears only its own scanlines" {
    const a = std.testing.allocator;
    const original = @embedFile("exr/fixtures/dwaa.exr");
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    const size = try firstChunk(bytes) + 4;
    std.mem.writeInt(u32, bytes[size..][0..4], 0, .little);
    var bmp = try decode(a, bytes, .{});
    defer bmp.deinit();
    const next = 19 * 32 * 4;
    try std.testing.expect(std.mem.allEqual(u8, bmp.data[0..next], 0));
    try std.testing.expectEqualSlices(u8, @embedFile("exr/fixtures/dwaa.exr.bgra")[next..], bmp.data[next..]);
}
