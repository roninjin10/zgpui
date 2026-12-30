//! Original synthetic rasters encoded with libjpeg-turbo 3.2.0.
//! Each .bgra is the independent GPUI reference result from image 0.25.10
//! and zune-jpeg 0.5.15. See ../README.md for the fixture recipe.
const std = @import("std");
const t = std.testing;
const Codec = @import("../../image_codec.zig").ImageCodec;

fn compare(a: std.mem.Allocator, jpeg: []const u8, expected: []const u8) !void {
    var image = (try Codec.init(a).decode(jpeg, null, .{})).?;
    defer image.deinit();
    try t.expectEqualSlices(u8, expected, image.asBytes(0).?);
}

test "ImageCodec JPEG exact reconstruction, chroma filtering and component transforms" {
    inline for (.{
        "444-17x15-base",
        "420-21x24-progress",
        "422-21x24-wide",
        "440-5x6-base",
        "410-16x16-wide",
        "mixed-17x15-progress",
        "3v-17x15-base",
        "gray-5x6-base",
        "rgb-17x15-progress",
        "cmyk-7x9-base",
        "ycck-7x9-base",
    }) |name| {
        const jpeg = @embedFile("fixtures/" ++ name ++ ".jpg");
        const expected = @embedFile("fixtures/" ++ name ++ ".jpg.bgra");
        try compare(t.allocator, jpeg, expected);
    }
}

test "ImageCodec JPEG accepts 16-bit quantization with 8-bit samples and restart markers" {
    const jpeg = @embedFile("fixtures/422-21x24-wide.jpg");
    const dqt = std.mem.find(u8, jpeg, "\xff\xdb").?;
    try t.expectEqual(1, jpeg[dqt + 4] >> 4);
    try t.expect(std.mem.find(u8, jpeg, "\xff\xd0") != null);
    var invalid = jpeg.*;
    const sof = std.mem.find(u8, jpeg, "\xff\xc1").?;
    invalid[sof + 4] = 12;
    try t.expectError(error.UnsupportedImageFormat, Codec.init(t.allocator).decode(&invalid, null, .{}));
}

test "ImageCodec JPEG rejects unsupported sampling before allocating planes" {
    const jpeg = @embedFile("fixtures/444-17x15-base.jpg");
    const sof = std.mem.find(u8, jpeg, "\xff\xc0").?;
    var invalid = jpeg.*;
    for ([_]u8{ 0x01, 0x10, 0x31, 0x15, 0x51 }) |sampling| {
        invalid[sof + 11] = sampling;
        try t.expectError(error.InvalidImageData, Codec.init(t.failing_allocator).decode(&invalid, null, .{}));
    }
}

test "ImageCodec JPEG RGB components override a valid Adobe transform" {
    var jpeg = @embedFile("fixtures/rgb-17x15-progress.jpg").*;
    const adobe = std.mem.find(u8, &jpeg, "Adobe").?;
    jpeg[adobe + 11] = 1;
    try compare(t.allocator, &jpeg, @embedFile("fixtures/rgb-17x15-progress.jpg.bgra"));
    jpeg[adobe + 11] = 3;
    try t.expectError(error.InvalidImageData, Codec.init(t.allocator).decode(&jpeg, null, .{}));
    jpeg[adobe - 1] = 13;
    try t.expectError(error.InvalidImageData, Codec.init(t.allocator).decode(&jpeg, null, .{}));
}

test "ImageCodec JPEG charges visible bytes even for a partial MCU" {
    const jpeg = @embedFile("fixtures/420-1x1-base.jpg");
    const codec = Codec.init(t.allocator);
    var image = (try codec.decode(jpeg, null, .{ .max_image_bytes = 4 })).?;
    defer image.deinit();
    try t.expectEqualSlices(u8, @embedFile("fixtures/420-1x1-base.jpg.bgra"), image.asBytes(0).?);
    try t.expectError(error.ImageTooLarge, codec.decode(jpeg, null, .{ .max_image_bytes = 3 }));
}

test "ImageCodec JPEG releases progressive planes and interpolation buffers on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, compare, .{
        @as([]const u8, @embedFile("fixtures/420-21x24-progress.jpg")),
        @as([]const u8, @embedFile("fixtures/420-21x24-progress.jpg.bgra")),
    });
}
