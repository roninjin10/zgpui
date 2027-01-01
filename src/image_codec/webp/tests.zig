//! Independent BGRA frames from image 0.25.10 and image-webp 0.2.5.
//! See ../README.md for the synthetic inputs and encoding options.
const std = @import("std");
const t = std.testing;
const Codec = @import("../../image_codec.zig").ImageCodec;
const codec = Codec.init(t.allocator);
const raw = @embedFile("fixtures/raw-7x9-2.webp");
const raw_bgra = @embedFile("fixtures/raw-7x9-2.webp.bgra");

fn compare(a: std.mem.Allocator, input: []const u8, expected: []const u8, delays: []const i64) !void {
    var image = (try Codec.init(a).decode(input, null, .{})).?;
    defer image.deinit();
    try t.expectEqual(@max(1, delays.len), image.frameCount());
    var offset: usize = 0;
    for (0..image.frameCount()) |index| {
        if (delays.len != 0) try t.expectEqual(delays[index], image.frameDuration(index).toMilliseconds());
        const frame = image.asBytes(index).?;
        try t.expect(frame.len <= expected.len - offset);
        try t.expectEqualSlices(u8, expected[offset..][0..frame.len], frame);
        offset += frame.len;
    }
    try t.expectEqual(expected.len, offset);
}

fn fixture(comptime name: []const u8, delays: []const i64) !void {
    try compare(t.allocator, @embedFile("fixtures/" ++ name ++ ".webp"), @embedFile("fixtures/" ++ name ++ ".webp.bgra"), delays);
}

test "ImageCodec WebP VP8 color, odd edges, loop filters and independent alpha planes" {
    try fixture("sharp-17x15-0", &.{});
    try fixture("coarse-21x24-1", &.{});
    try fixture("packed-17x15-0", &.{});
    try fixture("raw-7x9-2", &.{});
}

test "ImageCodec WebP declared RGB strips alpha from VP8L and skips a still ALPH chunk" {
    try fixture("opaque-hint", &.{});
    try fixture("opaque-vp8x", &.{});
    var input = raw.*;
    const vp8x = std.mem.find(u8, &input, "VP8X").?;
    input[vp8x + 8] &= ~@as(u8, 0x10);
    var expected = raw_bgra.*;
    for (0..expected.len / 4) |i| expected[4 * i + 3] = 255;
    try compare(t.allocator, &input, &expected, &.{});
}

test "ImageCodec WebP ALPH validates preprocessing and honors the still VP8X declaration" {
    var input = raw.*;
    const alpha = std.mem.find(u8, &input, "ALPH").?;
    const vp8 = std.mem.find(u8, &input, "VP8 ").?;
    input[alpha + 8] = 0xd0; // reserved bits and level reduction
    try compare(t.allocator, &input, raw_bgra, &.{});
    for ([_]u8{ 0x20, 0x30 }) |preprocessing| {
        input[alpha + 8] = preprocessing;
        try t.expectError(error.InvalidImageData, codec.decode(&input, null, .{}));
    }
    const len = input.len - (vp8 - alpha);
    std.mem.copyForwards(u8, input[alpha..len], input[vp8..]);
    std.mem.writeInt(u32, input[4..8], @intCast(len - 8), .little);
    try t.expectError(error.InvalidImageData, codec.decode(input[0..len], null, .{}));
}

test "ImageCodec WebP VP8 and VP8L frame rectangles, disposal, blending and raw delays" {
    const delays = &[_]i64{ 0, 1, 173, 65538 };
    try fixture("anim-7x5-lossless-raw-1", delays);
    try fixture("anim-7x5-raw-packed-0", delays);
    try fixture("anim-7x5-sharp-coarse-3", delays);
    try fixture("partial-first", &.{ 2, 9 });
}

test "ImageCodec WebP straight-alpha OVER matches image-webp for every alpha pair" {
    // First frame stores destination alpha y. The second overlays source
    // alpha x. Hash both full BGRA frames to keep the fixture below 1 KiB.
    const input = @embedFile("fixtures/alpha-pairs.webp");
    var image = (try codec.decode(input, null, .{})).?;
    defer image.deinit();
    try t.expectEqual(2, image.frameCount());
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..2) |i| {
        const bytes = image.asBytes(i).?;
        try t.expectEqual(256 * 256 * 4, bytes.len);
        hash.update(bytes);
    }
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "5b6f34651d2db6854f95b5abdfb5e9670f141262a650a667ecfef7d162b4964f");
    try t.expectEqualSlices(u8, &expected, &hash.finalResult());
}

test "ImageCodec WebP checks full canvas limits and releases mixed frames on allocation failure" {
    const input = @embedFile("fixtures/anim-7x5-lossless-raw-1.webp");
    try t.expectError(error.ImageTooLarge, codec.decode(input, null, .{ .max_frame_bytes = 139 }));
    var image = (try codec.decode(input, null, .{ .max_image_bytes = 0, .max_frame_bytes = 140 })).?;
    defer image.deinit();
    try t.expectEqual(4, image.frameCount());
    try t.checkAllAllocationFailures(t.allocator, compare, .{
        @as([]const u8, input),
        @as([]const u8, @embedFile("fixtures/anim-7x5-lossless-raw-1.webp.bgra")),
        @as([]const i64, &.{ 0, 1, 173, 65538 }),
    });
}

test "ImageCodec WebP retains only the valid prefix after a frame error" {
    const original = @embedFile("fixtures/anim-7x5-lossless-raw-1.webp");
    const expected = @embedFile("fixtures/anim-7x5-lossless-raw-1.webp.bgra");
    const delays = [_]i64{ 0, 1, 173, 65538 };
    var offset: usize = 0;
    for (0..delays.len) |index| {
        const start = offset + std.mem.find(u8, original[offset..], "ANMF").?;
        offset = start + 8 + std.mem.readInt(u32, original[start + 4 ..][0..4], .little);
        // The rectangle, frame chunk tag, and VP8L or ALPH header fail at
        // different stages. None should let later frames reach the canvas.
        for ([_]usize{ 8, 24, 32 }) |field| {
            var data = original.*;
            data[start + field] = 255;
            if (index == 0) {
                try t.expectError(error.InvalidImageData, codec.decode(&data, null, .{}));
            } else {
                try compare(t.allocator, &data, expected[0 .. index * 7 * 5 * 4], delays[0..index]);
            }
        }
    }
}
