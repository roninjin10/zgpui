//! Straight-alpha PNG I/O for crates/gpui_visual_tests/src/{compare,render}.rs.
//! Zig rewrite under Apache-2.0. Preserve RGB even under zero alpha.
const std = @import("std");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const signature = "\x89PNG\r\n\x1a\n";
const Pixel = [4]u8;
const max_bytes = 512 * 1024 * 1024;

/// Owned, row-major, unassociated RGBA pixels.
pub const RgbaImage = struct {
    allocator: Allocator,
    width: u32,
    height: u32,
    pixels: []Pixel,

    pub fn init(a: Allocator, w: u32, h: u32) !RgbaImage {
        const count = @as(u64, w) * h;
        if (count > std.math.maxInt(usize) / 4) return error.ImageTooLarge;
        return .{ .allocator = a, .width = w, .height = h, .pixels = try a.alloc(Pixel, @intCast(count)) };
    }
    pub fn deinit(self: *RgbaImage) void {
        self.allocator.free(self.pixels);
        self.* = undefined;
    }
    pub fn dimensions(self: RgbaImage) [2]u32 {
        return .{ self.width, self.height };
    }
    pub fn crop(self: RgbaImage, a: Allocator, x: u32, y: u32, w: u32, h: u32) !RgbaImage {
        if (x > self.width or y > self.height or w > self.width - x or h > self.height - y) return error.Bounds;
        const result = try init(a, w, h);
        for (0..h) |row| @memcpy(result.pixels[row * w ..][0..w], self.pixels[(y + row) * self.width + x ..][0..w]);
        return result;
    }
    pub fn save(self: RgbaImage, io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
        var bytes = std.Io.Writer.Allocating.init(self.allocator);
        defer bytes.deinit();
        try self.encode(&bytes.writer);
        try dir.writeFile(io, .{ .sub_path = name, .data = bytes.written() });
    }
    pub fn load(a: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !RgbaImage {
        const bytes = try dir.readFileAlloc(io, name, a, .limited(max_bytes));
        defer a.free(bytes);
        return decode(a, bytes);
    }
    pub fn encode(self: RgbaImage, out: *std.Io.Writer) !void {
        if (self.width == 0 or self.height == 0 or self.pixels.len > max_bytes / 4) return error.InvalidSize;
        var header = [8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 8, 6, 0, 0, 0 };
        std.mem.writeInt(u32, header[0..4], self.width, .big);
        std.mem.writeInt(u32, header[4..8], self.height, .big);
        try out.writeAll(signature);
        try chunk(out, "IHDR", &header);
        var compressed = try std.Io.Writer.Allocating.initCapacity(self.allocator, 8192);
        defer compressed.deinit();
        var buf: [flate.max_window_len]u8 = undefined;
        var compressor = try flate.Compress.init(&compressed.writer, &buf, .zlib, .level_3);
        const row = try self.allocator.alloc(u8, @as(usize, self.width) * 4);
        defer self.allocator.free(row);
        const data = std.mem.sliceAsBytes(self.pixels);
        for (0..self.height) |y| {
            const pos = y * row.len;
            const line = data[pos..][0..row.len];
            if (y == 0) {
                try compressor.writer.writeByte(1);
                for (row, 0..) |*v, x| v.* = line[x] -% (if (x >= 4) line[x - 4] else 0);
            } else {
                try compressor.writer.writeByte(2);
                for (row, 0..) |*v, x| v.* = line[x] -% data[pos - row.len + x];
            }
            try compressor.writer.writeAll(row);
        }
        try compressor.finish();
        try chunk(out, "IDAT", compressed.written());
        try chunk(out, "IEND", "");
    }

    /// Decode all standard PNG sample formats, including Adam7 and indexed transparency.
    pub fn decode(a: Allocator, bytes: []const u8) !RgbaImage {
        if (!std.mem.startsWith(u8, bytes, signature)) return error.InvalidPng;
        var rest = bytes[signature.len..];
        var info: Header = undefined;
        var first = true;
        var palette: []const u8 = "";
        var alpha: []const u8 = "";
        var idat: std.ArrayList(u8) = .empty;
        defer idat.deinit(a);
        while (true) {
            if (rest.len < 12) return error.InvalidPng;
            const n: usize = be32(rest);
            if (n > rest.len - 12) return error.InvalidPng;
            const name = rest[4..8];
            const payload = rest[8..][0..n];
            if (std.hash.Crc32.hash(rest[4 .. 8 + n]) != be32(rest[8 + n ..])) return error.ChecksumMismatch;
            rest = rest[12 + n ..];
            if (first) {
                if (!std.mem.eql(u8, name, "IHDR")) return error.InvalidPng;
                info = try Header.parse(payload);
                first = false;
            } else if (std.mem.eql(u8, name, "PLTE")) {
                if (payload.len % 3 != 0 or payload.len > 768) return error.InvalidPng;
                palette = payload;
            } else if (std.mem.eql(u8, name, "tRNS")) {
                alpha = payload;
            } else if (std.mem.eql(u8, name, "IDAT")) {
                try idat.appendSlice(a, payload);
            } else if (std.mem.eql(u8, name, "IEND")) {
                if (n != 0) return error.InvalidPng;
                break;
            } else if (name[0] & 32 == 0) return error.UnsupportedChunk;
        }
        var image = try init(a, info.w, info.h);
        errdefer image.deinit();
        var source = std.Io.Reader.fixed(idat.items);
        var buf: [flate.max_window_len]u8 = undefined;
        var z = flate.Decompress.init(&source, .zlib, &buf);
        const passes = [_][4]usize{ .{ 0, 0, 1, 1 }, .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };
        const bpp: usize = info.channels * info.depth;
        const stride = (bpp + 7) / 8;
        const scratch = try a.alloc(u8, 2 * ((bpp * info.w + 7) / 8));
        defer a.free(scratch);
        for (if (info.interlace) passes[1..] else passes[0..1]) |pass| {
            const x0, const y0, const dx, const dy = pass;
            if (x0 >= info.w or y0 >= info.h) continue;
            const count = (info.w - x0 + dx - 1) / dx;
            const row_size = (count * bpp + 7) / 8;
            var prev = scratch[0..row_size];
            var row = scratch[row_size..][0..row_size];
            @memset(prev, 0);
            var y = y0;
            while (y < info.h) : (y += dy) {
                const filter = try z.reader.takeByte();
                try z.reader.readSliceAll(row);
                for (row, 0..) |*byte, i| {
                    const left = if (i >= stride) row[i - stride] else 0;
                    const top = prev[i];
                    const corner = if (i >= stride) prev[i - stride] else 0;
                    byte.* +%= switch (filter) {
                        0 => @as(u8, 0),
                        1 => left,
                        2 => top,
                        3 => @intCast((@as(u16, left) + top) / 2),
                        4 => paeth(left, top, corner),
                        else => return error.InvalidFilter,
                    };
                }
                for (0..count) |x| image.pixels[y * info.w + x0 + x * dx] = try info.pixel(row, x, palette, alpha);
                std.mem.swap([]u8, &prev, &row);
            }
        }
        if (try z.reader.discardShort(1) != 0) return error.InvalidPng;
        return image;
    }
};

fn chunk(out: *std.Io.Writer, name: *const [4]u8, data: []const u8) !void {
    var crc = std.hash.Crc32.init();
    crc.update(name);
    crc.update(data);
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(name);
    try out.writeAll(data);
    try out.writeInt(u32, crc.final(), .big);
}
fn be32(s: []const u8) u32 {
    return std.mem.readInt(u32, s[0..4], .big);
}
fn paeth(left: u8, top: u8, corner: u8) u8 {
    const dl = @as(i32, top) - corner;
    const dt = @as(i32, left) - corner;
    const dc = @abs(dl + dt);
    return if (@abs(dl) <= @abs(dt) and @abs(dl) <= dc) left else if (@abs(dt) <= dc) top else corner;
}

const Header = struct {
    w: u32,
    h: u32,
    depth: u8,
    kind: u8,
    channels: u8,
    interlace: bool,
    fn parse(data: []const u8) !Header {
        if (data.len != 13 or data[10] != 0 or data[11] != 0 or data[12] > 1) return error.InvalidPng;
        const w = be32(data);
        const h = be32(data[4..]);
        if (w == 0 or h == 0 or @as(u64, w) * h > max_bytes / 4) return error.InvalidSize;
        const depth = data[8];
        const kind = data[9];
        const channels: u8 = switch (kind) {
            0, 3 => 1,
            2 => 3,
            4 => 2,
            6 => 4,
            else => return error.InvalidPng,
        };
        switch (depth) {
            1, 2, 4 => if (channels != 1) return error.InvalidPng,
            8 => {},
            16 => if (kind == 3) return error.InvalidPng,
            else => return error.InvalidPng,
        }
        return .{ .w = w, .h = h, .depth = depth, .kind = kind, .channels = channels, .interlace = data[12] != 0 };
    }
    fn pixel(h: Header, row: []const u8, x: usize, palette: []const u8, alpha: []const u8) !Pixel {
        const max = (@as(u32, 1) << @intCast(h.depth)) - 1;
        var p: Pixel = .{ 0, 0, 0, 255 };
        var clear = alpha.len == 2 * @as(usize, h.channels);
        for (0..h.channels) |i| {
            const k = x * h.channels + i;
            const value: u32 = switch (h.depth) {
                16 => std.mem.readInt(u16, row[k * 2 ..][0..2], .big),
                8 => row[k],
                else => (row[k * h.depth / 8] >> @intCast(8 - h.depth - (k * h.depth % 8))) & max,
            };
            if (h.kind == 3) {
                const off = value * 3;
                if (off + 3 > palette.len) return error.InvalidPalette;
                return .{ palette[off], palette[off + 1], palette[off + 2], if (value < alpha.len) alpha[value] else 255 };
            }
            if (clear and std.mem.readInt(u16, alpha[2 * i ..][0..2], .big) != value) clear = false;
            p[i] = @intCast((value * 255 + max / 2) / max);
        }
        if (h.kind == 4) p[3] = p[1];
        if (h.kind == 0 or h.kind == 4) {
            p[1] = p[0];
            p[2] = p[0];
        }
        if (clear and (h.kind == 0 or h.kind == 2)) p[3] = 0;
        return p;
    }
};

test "visual PNG straight alpha random round trips and corrupt data" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(512);
    var image = try RgbaImage.init(t.allocator, 123, 87);
    defer image.deinit();
    prng.random().bytes(std.mem.sliceAsBytes(image.pixels));
    var bytes = std.Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    try image.encode(&bytes.writer);
    var copy = try RgbaImage.decode(t.allocator, bytes.written());
    defer copy.deinit();
    try t.expectEqualSlices(Pixel, image.pixels, copy.pixels);
    bytes.written()[78] ^= 1;
    try t.expectError(error.ChecksumMismatch, RgbaImage.decode(t.allocator, bytes.written()));
    try t.expectError(error.Bounds, copy.crop(t.allocator, 124, 2, 1, 1));
}

fn decodeFixture(format: [5]u8, rows: []const u8, palette: []const u8, alpha: []const u8) !RgbaImage {
    const a = std.testing.allocator;
    var file = std.Io.Writer.Allocating.init(a);
    defer file.deinit();
    const out = &file.writer;
    try out.writeAll(signature);
    const header = [_]u8{ 0, 0, 0, 2, 0, 0, 0, 2 } ++ format;
    try chunk(out, "IHDR", &header);
    if (palette.len > 0) try chunk(out, "PLTE", palette);
    if (alpha.len > 0) try chunk(out, "tRNS", alpha);
    var encoded = try std.Io.Writer.Allocating.initCapacity(a, 8192);
    defer encoded.deinit();
    var buf: [flate.max_window_len]u8 = undefined;
    var z = try flate.Compress.init(&encoded.writer, &buf, .zlib, .level_3);
    try z.writer.writeAll(rows);
    try z.finish();
    try chunk(out, "IDAT", encoded.written()[0..1]);
    try chunk(out, "IDAT", encoded.written()[1..]);
    try chunk(out, "IEND", "");
    return RgbaImage.decode(a, file.written());
}

test "visual PNG interlaced indexed alpha, 16-bit gray, average and Paeth filters" {
    const t = std.testing;
    // For a 2 by 2 image only Adam7 passes 1, 6 and 7 contain samples.
    var indexed = try decodeFixture(.{ 2, 3, 0, 0, 1 }, &.{ 0, 0, 0, 0x40, 0, 0xb0 }, &.{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2 }, &.{ 0, 128 });
    defer indexed.deinit();
    try t.expectEqualSlices(Pixel, &.{ .{ 9, 8, 7, 0 }, .{ 6, 5, 4, 128 }, .{ 3, 2, 1, 255 }, .{ 0, 1, 2, 255 } }, indexed.pixels);
    var gray = try decodeFixture(.{ 16, 0, 0, 0, 0 }, &.{ 0, 0, 0, 128, 0, 0, 255, 255, 0, 0 }, "", &.{ 128, 0 });
    defer gray.deinit();
    try t.expectEqualSlices(Pixel, &.{ .{ 0, 0, 0, 255 }, .{ 128, 128, 128, 0 }, @splat(255), .{ 0, 0, 0, 255 } }, gray.pixels);
    var filtered = try decodeFixture(.{ 8, 0, 0, 0, 0 }, &.{ 3, 12, 4, 4, 10, 3 }, "", "");
    defer filtered.deinit();
    for (filtered.pixels, [_]u8{ 12, 10, 22, 25 }) |p, v| try t.expectEqual(Pixel{ v, v, v, 255 }, p);
    try t.expectError(error.InvalidFilter, decodeFixture(.{ 8, 0, 0, 0, 0 }, &.{ 5, 0, 0, 0, 0, 0 }, "", ""));
    try t.expectError(error.InvalidPalette, decodeFixture(.{ 1, 3, 0, 0, 0 }, &.{ 0, 0x80, 0, 0 }, &.{ 0, 0, 0 }, ""));
}

test "visual PNG partial allocations unwind without leaking" {
    const Decode = struct {
        fn check(a: Allocator, bytes: []const u8) !void {
            var image = try RgbaImage.decode(a, bytes);
            defer image.deinit();
            var crop = try image.crop(a, 0, 0, 2, 2);
            defer crop.deinit();
        }
    };
    const t = std.testing;
    var source = try RgbaImage.init(t.allocator, 2, 2);
    defer source.deinit();
    @memset(source.pixels, .{ 1, 2, 3, 0 });
    var file = std.Io.Writer.Allocating.init(t.allocator);
    defer file.deinit();
    try source.encode(&file.writer);
    try t.checkAllAllocationFailures(t.allocator, Decode.check, .{file.written()});
}
