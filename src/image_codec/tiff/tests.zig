const std = @import("std");
const t = std.testing;
const tiff = @import("../tiff.zig");
const fax = @import("fax.zig");
const fixtures = @import("fixtures.zig");
const types = @import("../types.zig");

fn compare(a: std.mem.Allocator, data: []const u8, expected: []const u8) !void {
    var image = try tiff.decode(a, data, .{});
    defer image.deinit();
    try t.expectEqualSlices(u8, expected, image.data);
}

// Inline value of a little-endian, classic TIFF entry in these fixtures.
fn tag(data: []u8, id: u16) *[4]u8 {
    const offset = std.mem.readInt(u32, data[4..8], .little);
    const count = std.mem.readInt(u16, data[offset..][0..2], .little);
    for (0..count) |i| {
        const entry = data[offset + 2 + 12 * i ..][0..12];
        if (std.mem.readInt(u16, entry[0..2], .little) == id) return entry[8..12];
    }
    unreachable;
}

const bars = [_][]const u8{
    ".............",
    "#############",
    ".#.#.#.#.#.#.",
    "#.#.#.#.#.#.#",
    "..#..........",
    "..###........",
    "..######.....",
    ".....###.....",
    "......###....",
    "........###..",
    ".............",
    "#############",
};

test "ImageCodec TIFF T.6 pass, horizontal, vertical, tile padding and bit order" {
    var expected: [13 * 12]types.Pixel = undefined;
    for (bars, 0..) |line, y| {
        for (line, 0..) |ch, x| expected[y * 13 + x] = if (ch == '#') .{ 0, 0, 0, 255 } else @splat(255);
    }
    for ([_][]const u8{ &fixtures.fax, &fixtures.fax_tiles }) |data| {
        try compare(t.allocator, data, std.mem.asBytes(&expected));
    }
    var reverse = fixtures.fax;
    tag(&reverse, 266)[0] = 2;
    for (reverse[8..39]) |*v| v.* = @bitReverse(v.*);
    try compare(t.allocator, &reverse, std.mem.asBytes(&expected));
}

test "ImageCodec TIFF T.6 resets reference between strips and honors BlackIsZero and rotation" {
    var image = try tiff.decode(t.allocator, &fixtures.fax_strips, .{});
    defer image.deinit();
    try t.expectEqual(5, image.dimensions.width.value);
    try t.expectEqual(17, image.dimensions.height.value);
    for (0..5) |y| for (0..17) |x| {
        const lit = switch (y) {
            0 => false,
            1 => true,
            2 => x % 2 == 1,
            3 => x % 2 == 0,
            else => x == 2,
        };
        const pixel: types.Pixel = if (lit) @splat(255) else .{ 0, 0, 0, 255 };
        try t.expectEqual(pixel, types.pixels(&image)[x * 5 + 4 - y]);
    };
}

test "ImageCodec TIFF T.6 repeated makeup words and partial last bytes" {
    // libtiff strip with runs longer than the largest makeup code (2560).
    var raw: [26]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw, "2380f81dc0bd10120d40131212c82405b0dc9a80f8168c004004");
    var dest: [513 * 4]u8 = undefined;
    try fax.unpack(&raw, &dest, 4101, false);
    for (0..4) |y| for (0..513 * 8) |x| {
        const ink = x < 4101 and switch (y) {
            0 => x > 0 and x < 3801,
            1 => x < 2020,
            2 => x > 2500,
            else => true,
        };
        const mask = @as(u8, 128) >> @as(u3, @truncate(x));
        try t.expectEqual(ink, dest[y * 513 + x / 8] & mask != 0);
    };
}

test "ImageCodec TIFF T.6 rejects premature EOFB, invalid runs, mode extensions and tag combinations" {
    var dest: [1]u8 = undefined;
    try t.expectError(error.InvalidImageData, fax.unpack("", &dest, 8, false));
    try t.expectError(error.InvalidImageData, fax.unpack("\x00\x10\x01", &dest, 8, false));
    try t.expectError(error.InvalidImageData, fax.unpack("\x10", &dest, 8, false)); // pass on an all-white reference
    try t.expectError(error.InvalidImageData, fax.unpack("\x60", &dest, 8, false)); // V(+1) past right edge
    try t.expectError(error.InvalidImageData, fax.unpack("\x26\xa1\xb8", &dest, 8, false)); // H(0, 0)
    try t.expectError(error.InvalidImageData, fax.unpack("\x3f", &dest, 8, false)); // incomplete horizontal
    try t.expectError(error.UnsupportedImageFormat, fax.unpack("\x02", &dest, 8, false));
    var invalid = fixtures.fax;
    tag(&invalid, 279)[0] = 1;
    try t.expectError(error.InvalidImageData, tiff.decode(t.allocator, &invalid, .{}));
    invalid = fixtures.fax;
    tag(&invalid, 258)[0] = 8;
    try t.expectError(error.UnsupportedImageFormat, tiff.decode(t.allocator, &invalid, .{}));
    invalid = fixtures.fax;
    tag(&invalid, 266)[0] = 3;
    try t.expectError(error.InvalidImageData, tiff.decode(t.allocator, &invalid, .{}));
}

test "ImageCodec TIFF floating predictor across endian, planar, compressed and partial-tile inputs" {
    try compare(t.allocator, &fixtures.lzw, &fixtures.lzw_bgra);
    try compare(t.allocator, &fixtures.planar, &fixtures.planar_bgra);
    try compare(t.allocator, &fixtures.edge, &fixtures.edge_bgra);
    try t.checkAllAllocationFailures(t.allocator, compare, .{ @as([]const u8, &fixtures.edge), @as([]const u8, &fixtures.edge_bgra) });
}

test "ImageCodec TIFF predictors reject malformed, truncated and over-budget images" {
    var invalid = fixtures.edge;
    const formats = std.mem.readInt(u32, tag(&invalid, 339), .little);
    @memcpy(invalid[formats..][0..6], &[_]u8{ 1, 0, 1, 0, 1, 0 });
    try t.expectError(error.UnsupportedImageFormat, tiff.decode(t.allocator, &invalid, .{}));
    invalid = fixtures.edge;
    std.mem.writeInt(u32, tag(&invalid, 325), 2, .little);
    try t.expectError(error.InvalidImageData, tiff.decode(t.allocator, &invalid, .{}));
    try t.expectError(error.ImageTooLarge, tiff.decode(t.allocator, &fixtures.edge, .{ .max_image_bytes = 128 }));
    try t.expectError(error.ImageTooLarge, tiff.decode(t.allocator, &fixtures.planar, .{ .max_image_bytes = 191 }));
}

test "ImageCodec TIFF CMYK retains precision through source-depth conversion" {
    try compare(t.allocator, &fixtures.cmyk8, &fixtures.cmyk8_bgra);
    try compare(t.allocator, &fixtures.cmyk16, &fixtures.cmyk16_bgra);
}

test "ImageCodec TIFF matches image 0.25.10 ExtraSamples including associated and unspecified" {
    try compare(t.allocator, &fixtures.associated, &fixtures.associated_bgra);
    try compare(t.allocator, &fixtures.unspecified, &fixtures.unspecified_bgra);
    try compare(t.allocator, &fixtures.extra, &fixtures.extra_bgra);
}

fn compareJpeg(a: std.mem.Allocator, data: []const u8, expected: []const u8) !void {
    var image = try tiff.decode(a, data, .{});
    defer image.deinit();
    try t.expectEqual(expected.len, image.data.len);
    for (image.data, expected) |actual, reference| {
        // zune-jpeg and z2dimg can differ by one IDCT rounding level.
        try t.expect(@abs(@as(i16, actual) - reference) <= 1);
    }
}

test "ImageCodec TIFF JPEG samples keep straight ink and separate alpha channels" {
    try compareJpeg(t.allocator, &fixtures.jpeg_cmyk, &fixtures.jpeg_cmyk_bgra);
    try compareJpeg(t.allocator, &fixtures.jpeg_planes, &fixtures.jpeg_planes_bgra);
    try t.checkAllAllocationFailures(t.allocator, compareJpeg, .{ @as([]const u8, &fixtures.jpeg_cmyk), @as([]const u8, &fixtures.jpeg_cmyk_bgra) });
}

test "ImageCodec TIFF JPEG checks shared table boundaries and frame dimensions" {
    var bad = fixtures.jpeg_cmyk;
    bad[8] = 0;
    try t.expectError(error.InvalidImageData, tiff.decode(t.allocator, &bad, .{}));
    bad = fixtures.jpeg_cmyk;
    tag(&bad, 256)[0] = 9;
    try t.expectError(error.InvalidData, tiff.decode(t.allocator, &bad, .{}));
}
