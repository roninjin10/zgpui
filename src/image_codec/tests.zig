const std = @import("std");
const c = @import("../image_codec.zig");
const assets = @import("../assets.zig");
const fx = @import("../apple_image/fixtures.zig");
const t = @import("types.zig");
const testing = std.testing;
const a = testing.allocator;
const codec = c.ImageCodec.init(a);
const red = [_]u8{ 0, 0, 255, 255 };
const blue = [_]u8{ 255, 0, 0, 255 };

test {
    _ = @import("jpeg/tests.zig");
    _ = @import("webp/tests.zig");
}

test "ImageCodec decodes GPUI orientation and animated fixtures" {
    var decoder = try c.initImageDecoder(a);
    defer decoder.deinit();
    try testing.expectEqual(14, decoder.formats().len);
    var jpg = (try decoder.decode(&fx.jpeg, null, .{ .max_image_bytes = 2048 })).?;
    defer jpg.deinit();
    try testing.expectEqual(16, jpg.size(0).width.value);
    try testing.expectEqual(32, jpg.size(0).height.value);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, jpg.asBytes(0).?[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, jpg.asBytes(0).?[2044..]);
    try testing.expectError(error.ImageTooLarge, decoder.decode(&fx.jpeg, null, .{ .max_image_bytes = 2047 }));
    for ([_][]const u8{ fx.gif, &fx.webp }) |bytes| {
        var image = (try codec.decode(bytes, null, .{ .max_frame_bytes = 4 })).?;
        defer image.deinit();
        try testing.expectEqual(2, image.frameCount());
        const first = image.asBytes(0).?;
        const second = image.asBytes(1).?;
        try testing.expect(first[2] > 250 and first[0] < 5 and second[0] > 250 and second[2] < 5);
        const webp = bytes[0] == 'R';
        try testing.expectEqual(if (webp) @as(i64, 100) else 10, image.frameDuration(0).toMilliseconds());
        try testing.expectEqual(if (webp) @as(i64, 100) else 130, image.frameDuration(1).toMilliseconds());
        try testing.expectError(error.ImageTooLarge, codec.decode(bytes, null, .{ .max_frame_bytes = 3 }));
    }
}

test "ImageCodec round trips straight pixels" {
    const sample = [_]u8{ 4, 13, 77, 0, 9, 23, 237, 1, 22, 34, 55, 128, 255, 32, 10, 255 };
    var image = try c.fromLegacyFrames(a, &.{.{ .width = 2, .height = 2, .bgra = &sample }});
    defer image.deinit();
    for ([_]assets.ImageFormat{ .PNG, .WEBP, .PNM, .ICO, .BMP, c.TGA, c.QOI, c.FARBFELD, .TIFF, c.EXR }) |fmt| {
        errdefer std.debug.print("failed {s}\n", .{fmt.mimeType()});
        var encoded = try c.encode(a, &image, fmt, .{});
        defer encoded.deinit();
        var decoded = (try codec.decode(encoded.bytes(), &fmt, .{})).?;
        defer decoded.deinit();
        try testing.expectEqualSlices(u8, &sample, decoded.asBytes(0).?);
    }
}

const ImageFormat = assets.ImageFormat;

test "ImageCodec matches the readable formats and fallback behavior" {
    const formats = codec.formats();
    try testing.expect(formats[0].eql(.PNG) and formats[1].eql(.JPEG) and formats[2].eql(.WEBP) and formats[3].eql(.GIF));
    for (formats) |format| {
        try testing.expect(!format.eql(.SVG));
        try testing.expectError(error.InvalidImageData, codec.decode("", &format, .{}));
        try testing.expectEqual(!format.eql(c.DDS), try c.canEncode(a, format));
    }
    var png = false;
    var dds = false;
    for (codec.extensions()) |ext| {
        if (std.mem.eql(u8, ext, "png")) png = true;
        if (std.mem.eql(u8, ext, "dds")) dds = true;
        try testing.expect(!std.mem.eql(u8, ext, "avif") and !std.mem.eql(u8, ext, "tga"));
    }
    try testing.expect(png and dds);
    var avif = (try ImageFormat.fromMimeType(a, "image/avif")).?;
    defer avif.deinit();
    try testing.expect(try codec.decode(&fx.avif, null, .{}) == null);
    try testing.expect(try codec.decode(&fx.avif, &avif, .{}) == null);
    try testing.expect(try codec.decode(fx.gif, &ImageFormat.SVG, .{}) == null);
    try testing.expect(try codec.decode("<svg/>", null, .{}) == null);
    try testing.expectError(error.ImageFormatMismatch, codec.decode(fx.gif, &ImageFormat.PNG, .{}));
    try testing.expectError(error.InvalidImageData, codec.decode("damaged", &ImageFormat.JPEG, .{}));
    const none = assets.DefaultImageDecoder{};
    try testing.expect(try none.decode(fx.gif, null, .{}) == null);
}

test "ImageCodec GPUI DDS and QOI declarations and content detection" {
    var dds: [136]u8 = @splat(0);
    dds[0..4].* = "DDS ".*;
    dds[4] = 124;
    std.mem.writeInt(u32, dds[8..12], 0x81007, .little);
    dds[12] = 4;
    dds[16] = 4;
    dds[20] = 8;
    dds[76] = 32;
    dds[80] = 4;
    dds[84..88].* = "DXT1".*;
    dds[109] = 0x10;
    dds[129] = 0xf8;
    for ([_]?*const ImageFormat{ null, &c.DDS }) |declared| {
        var image = (try codec.decode(&dds, declared, .{})).?;
        defer image.deinit();
        for (std.mem.bytesAsSlice(t.Pixel, image.asBytes(0).?)) |p| try testing.expectEqual(red, p);
    }
    const qoi = "qoif\x00\x00\x00\x01\x00\x00\x00\x01\x04\x00\xfe\x01\x02\x03\x00\x00\x00\x00\x00\x00\x00\x01";
    var q = (try codec.decode(qoi, &c.QOI, .{})).?;
    defer q.deinit();
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, q.asBytes(0).?);
    try testing.expect(c.guessFormat(qoi).?.eql(c.QOI));
    try testing.expectError(error.InvalidImageData, codec.decode(qoi[0 .. qoi.len - 1], null, .{}));
}

test "ImageCodec decoder and converted bytes have independent size checks" {
    const png16 = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x02\x10\x06\x00\x00\x00\x22\x26\xd1\x67\x00\x00\x00\x0b\x49\x44\x41\x54\x78\x9c\x63\x60\x20\x04\x00\x00\x22\x00\x01\x5e\xb8\x21\xdb\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    var image = (try codec.decode(png16, null, .{ .max_image_bytes = 32, .max_frame_bytes = 0 })).?;
    defer image.deinit();
    try testing.expectError(error.ImageTooLarge, codec.decode(png16, null, .{ .max_image_bytes = 31 }));
    for ([_]ImageFormat{ .WEBP, c.FARBFELD, c.HDR, c.EXR }, [_]u64{ 16, 32, 48, 64 }) |fmt, limit| {
        var out = try c.encodeFrame(a, &image, 0, fmt, .{});
        defer out.deinit();
        var decoded = (try codec.decode(out.bytes(), null, .{ .max_image_bytes = limit, .max_frame_bytes = 0 })).?;
        defer decoded.deinit();
        try testing.expectEqual(1, decoded.frameCount());
        try testing.expectError(error.ImageTooLarge, codec.decode(out.bytes(), null, .{ .max_image_bytes = limit - 1 }));
    }
    try testing.expectError(error.ImageTooLarge, codec.decode("P5\n12000 12000\n255\n", null, .{}));
    var oversized = fx.single_gif.*;
    std.mem.writeInt(u16, oversized[6..8], 6000, .little);
    std.mem.writeInt(u16, oversized[8..10], 6000, .little);
    try testing.expectError(error.ImageTooLarge, codec.decode(&oversized, null, .{}));
    var ppm = (try codec.decode(fx.ppm, null, .{ .max_image_bytes = 16 })).?;
    defer ppm.deinit();
    try testing.expectEqualSlices(u8, &red, ppm.asBytes(0).?[0..4]);
}

test "ImageCodec GIF off-screen descriptors, partial frames, transparency and disposal" {
    var gif = fx.single_gif.*;
    gif[6] = 2;
    gif[8] = 2;
    gif[20] = 1;
    gif[22] = 1;
    var image = (try codec.decode(&gif, null, .{ .max_image_bytes = 0, .max_frame_bytes = 16 })).?;
    defer image.deinit();
    try testing.expectEqualSlices(u8, &(@as([15]u8, @splat(0)) ++ [_]u8{255}), image.asBytes(0).?);
    try testing.expectError(error.ImageTooLarge, codec.decode(&gif, null, .{ .max_frame_bytes = 15 }));
    var bytes = (fx.single_gif[0..29].* ++ "\x02\x08" ++ @as([8]u8, @splat(0)) ++ "\x00\x3b").*;
    bytes[24] = 3;
    bytes[26] = 3;
    var codes: u64 = 5 << 54;
    for (0..9) |i| codes |= @as(u64, 4) << @intCast(i * 6);
    std.mem.writeInt(u64, bytes[31..39], codes, .little);
    try testing.expectError(error.ImageTooLarge, codec.decode(&bytes, null, .{ .max_frame_bytes = 35 }));
    var clipped = (try codec.decode(&bytes, null, .{ .max_frame_bytes = 36 })).?;
    defer clipped.deinit();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, clipped.asBytes(0).?);
    var three = (fx.gif[0..84].* ++ fx.gif[38..61].* ++ "\x3b").*;
    three[64] = 3 << 2;
    three[87] = 1;
    var animated = (try codec.decode(&three, null, .{})).?;
    defer animated.deinit();
    try testing.expectEqual(3, animated.frameCount());
    try testing.expectEqualSlices(u8, &blue, animated.asBytes(1).?);
    try testing.expectEqualSlices(u8, &red, animated.asBytes(2).?);
    three[74] = 3;
    three[76] = 3;
    try testing.expectError(error.ImageTooLarge, codec.decode(&three, null, .{ .max_frame_bytes = 35 }));
}

test "ImageCodec animation encode round trips and still destinations require explicit frame selection" {
    var image = (try codec.decode(fx.gif, null, .{})).?;
    defer image.deinit();
    for ([_]ImageFormat{ .WEBP, .GIF, .PNG, .TIFF }) |fmt| {
        var export_data = try c.encode(a, &image, fmt, .{ .loop_count = 2 });
        defer export_data.deinit();
        var output = (try codec.decode(export_data.bytes(), null, .{})).?;
        defer output.deinit();
        try testing.expectEqualSlices(u8, &red, output.asBytes(0).?);
        if (fmt.eql(.GIF) or fmt.eql(.WEBP)) {
            try testing.expectEqual(2, output.frameCount());
            try testing.expectEqualSlices(u8, &blue, output.asBytes(1).?);
            try testing.expectEqual(10, output.frameDuration(0).toMilliseconds());
            try testing.expectEqual(130, output.frameDuration(1).toMilliseconds());
        } else {
            try testing.expectEqual(1, output.frameCount());
        }
    }
    try testing.expectError(error.UnsupportedImageSequence, c.encode(a, &image, .JPEG, .{}));
    try testing.expectError(error.InvalidFrameIndex, c.encodeFrame(a, &image, 3, .PNG, .{}));
    try testing.expectError(error.InvalidQuality, c.encodeFrame(a, &image, 0, .JPEG, .{ .quality = std.math.nan(f64) }));
    var jpg = try c.encodeFrame(a, &image, 0, .JPEG, .{ .quality = 1 });
    defer jpg.deinit();
    var rendered = (try codec.decode(jpg.bytes(), null, .{})).?;
    defer rendered.deinit();
    try testing.expect(rendered.asBytes(0).?[2] > 240);
}

test "ImageCodec clipboard conversion and BGRA ownership" {
    const rgba = try a.dupe(u8, &.{ 1, 2, 3, 255 });
    var frame = try c.frameFromRgba(a, 1, 1, rgba, .fromMilliseconds(7));
    defer frame.deinit();
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, frame.asBytes());
    try testing.expectEqual(7, frame.delay.toMilliseconds());
    var image = try c.encodeBgra(a, &frame.image, .PNG, .{});
    defer image.deinit();
    var unchanged = try codec.convertClipboardImage(&image, .PNG, .{ .max_image_bytes = 0 });
    defer unchanged.deinit();
    try testing.expect(unchanged.bytes().ptr == image.bytes().ptr);
    var converted = try codec.convertClipboardImage(&image, .TIFF, .{});
    defer converted.deinit();
    var rendered = (try codec.decode(converted.bytes(), converted.formatRef(), .{})).?;
    defer rendered.deinit();
    try testing.expectEqualSlices(u8, frame.asBytes(), rendered.asBytes(0).?);
    var legacy = try c.fromLegacyFrames(a, &.{
        .{ .width = 0, .height = 2, .bgra = &.{} },                                                        .{ .width = 2, .height = 0, .bgra = &.{} },
        .{ .width = 1, .height = 1, .bgra = &.{ 1, 2, 3, 255, 1, 2, 3 }, .delay = .fromMilliseconds(25) },
    });
    defer legacy.deinit();
    try testing.expectEqual(1, legacy.frameCount());
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, legacy.asBytes(0).?);
    var empty = try c.fromLegacyFrames(a, &.{.{ .width = 0, .height = 0, .bgra = &.{} }});
    defer empty.deinit();
    try testing.expectEqual(0, empty.frameCount());
    try testing.expectError(error.NoImageFrames, c.encode(a, &empty, .PNG, .{}));
}

test "ImageCodec compressed TIFF strips enforce exact output length" {
    const unpack = @import("tiff_packing.zig").unpack;
    var output: [64]u8 = undefined;
    try unpack(a, 8, "\x78\x9c\x63\x60\xf8\xff\x9f\x81\x02\x0c\x00\xec\x7d\x1f\xe1", &output);
    for (std.mem.bytesAsSlice(t.Pixel, &output)) |p| try testing.expectEqual(t.Pixel{ 0, 0, 255, 255 }, p);
    try unpack(a, 5, "\x80\x00\x00\x0f\xf7\xfc\x04", output[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, output[0..4]);
    try unpack(a, 32773, "\xff\x00\xff\xff", output[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, output[0..4]);
    try testing.expectError(error.InvalidImageData, unpack(a, 32773, "\x81\x01", &output));
    try testing.expectError(error.InvalidImageData, unpack(a, 5, "\xff\xff", &output));
    try testing.expectError(error.InvalidImageData, unpack(a, 8, "\x78\x9c\x63", &output));
}

test "ImageCodec ZIP EXR horizontal predictor, reversed byte shuffle and chunk boundaries" {
    const zip = "\x78\x9c\x63\x60\x20\x00\x1a\x68\x0c\xf6\x3b\xe2\x87\x34\xb6\x1e\x00\xcf\xc0\x6f\x81";
    const pixels: [16]t.Pixel = @splat(.{ 0, 0, 0, 255 });
    var image = try c.fromLegacyFrames(a, &.{.{ .width = 16, .height = 1, .bgra = std.mem.sliceAsBytes(&pixels) }});
    defer image.deinit();
    var raw = try c.encodeFrame(a, &image, 0, c.EXR, .{});
    defer raw.deinit();
    const bytes = try a.dupe(u8, raw.bytes());
    defer a.free(bytes);
    const field = "compression\x00compression\x00\x01\x00\x00\x00";
    const pos = std.mem.find(u8, bytes, field).? + field.len;
    bytes[pos] = 3;
    const offset = bytes.len - 256;
    std.mem.writeInt(u32, bytes[offset - 4 ..][0..4], zip.len, .little);
    @memcpy(bytes[offset..][0..zip.len], zip);
    var result = (try codec.decode(bytes[0 .. offset + zip.len], null, .{})).?;
    defer result.deinit();
    try testing.expectEqualSlices(u8, image.asBytes(0).?, result.asBytes(0).?);
    try testing.expectError(error.InvalidImageData, codec.decode(bytes[0 .. offset + zip.len - 1], null, .{}));
    bytes[pos] = 8;
    try testing.expectError(error.InvalidImageData, codec.decode(bytes, null, .{}));
    bytes[pos] = 10;
    try testing.expectError(error.UnsupportedImageFormat, codec.decode(bytes, null, .{}));
}

test "ImageCodec Radiance planar RLE and old-style scanlines" {
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 8\n";
    const encoded = header ++ "\x02\x02\x00\x08\x88\x80\x88\x00\x88\x00\x88\x81";
    var image = (try codec.decode(encoded, null, .{})).?;
    defer image.deinit();
    for (std.mem.bytesAsSlice(t.Pixel, image.asBytes(0).?)) |p| try testing.expectEqual(red, p);
    var hdr = try c.encode(a, &image, c.HDR, .{});
    defer hdr.deinit();
    var decoded = (try codec.decode(hdr.bytes(), null, .{})).?;
    defer decoded.deinit();
    try testing.expectEqualSlices(u8, image.asBytes(0).?, decoded.asBytes(0).?);
    try testing.expectError(error.InvalidImageData, codec.decode(header ++ "\x02\x02\x00\x08\x00", null, .{}));
    var two = (try codec.decode("#?RADIANCE\n\n-Y 1 +X 2\n\x00\x00\x80\x81\x01\x01\x01\x01", null, .{})).?;
    defer two.deinit();
    try testing.expectEqualSlices(u8, &(blue ++ blue), two.asBytes(0).?);
}

fn exerciseDecoder(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var provider = try c.initImageDecoder(allocator);
    defer provider.deinit();
    var clone = provider.clone();
    defer clone.deinit();
    var out = (try clone.decode(bytes, null, .{})).?;
    defer out.deinit();
}

fn exerciseWriter(allocator: std.mem.Allocator, source: *const assets.RenderImage, fmt: ImageFormat) !void {
    var file = try c.encode(allocator, source, fmt, .{});
    defer file.deinit();
}

test "ImageCodec every allocation failure releases frames, decoder clones, partial images and writer storage" {
    try testing.checkAllAllocationFailures(a, exerciseDecoder, .{@as([]const u8, fx.gif)});
    try testing.checkAllAllocationFailures(a, exerciseDecoder, .{@as([]const u8, &fx.webp)});
    var source = (try codec.decode(fx.ppm, null, .{})).?;
    defer source.deinit();
    for ([_]ImageFormat{ .PNG, .TIFF, c.EXR, c.QOI, .WEBP }) |fmt| {
        var bytes = try c.encode(a, &source, fmt, .{});
        defer bytes.deinit();
        try testing.checkAllAllocationFailures(a, exerciseDecoder, .{bytes.bytes()});
        try testing.checkAllAllocationFailures(a, exerciseWriter, .{ &source, fmt });
    }
}

test "ImageCodec skips recoverable malformed GIF frames and refuses empty animations" {
    var first_bad = fx.gif.*;
    first_bad[56] = 15;
    var one = (try codec.decode(&first_bad, null, .{})).?;
    defer one.deinit();
    try testing.expectEqual(1, one.frameCount());
    try testing.expectEqualSlices(u8, &blue, one.asBytes(0).?);
    first_bad[79] = 15;
    try testing.expectError(error.InvalidImageData, codec.decode(&first_bad, null, .{}));
    try testing.expectError(error.InvalidImageData, codec.decode(fx.gif[0..38], null, .{}));
}

test "ImageCodec Netpbm normalizes samples and TGA keeps explicit zero alpha" {
    const bitmap = "P1\n# two bits\n2 1\n01";
    var mono = (try codec.decode(bitmap, null, .{})).?;
    defer mono.deinit();
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 0, 0, 255 }, mono.asBytes(0).?);
    var high = (try codec.decode("P3\n1 1\n65535\n65535 0 32768\n", null, .{})).?;
    defer high.deinit();
    try testing.expectEqualSlices(u8, &.{ 128, 0, 255, 255 }, high.asBytes(0).?);
    try testing.expectError(error.InvalidImageData, codec.decode("P6\n8 8\n255\n", null, .{}));
    inline for (.{ .{ "14\n7", 127 }, .{ "352\n176", 127 }, .{ "127\n128", 255 } }) |case| {
        var sample = (try codec.decode("P2\n1 1\n" ++ case[0], null, .{})).?;
        defer sample.deinit();
        try testing.expectEqual(case[1], sample.asBytes(0).?[0]);
    }
    try testing.expectError(error.InvalidImageData, codec.decode("P2\n1 1\n255\n256", null, .{}));
    const tga = [_]u8{ 0, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 32, 0x28, 128, 123, 45, 67, 0 };
    var transparent = (try codec.decode(&tga, &c.TGA, .{})).?;
    defer transparent.deinit();
    try testing.expectEqualSlices(u8, &.{ 123, 45, 67, 0 }, transparent.asBytes(0).?);
}

test "ImageCodec oversized RGBA allocation is trimmed without exposing unused capacity" {
    const bytes = try a.dupe(u8, &.{ 1, 2, 3, 4, 5, 6 });
    var image = try c.fromRgba(a, 1, 1, bytes);
    defer image.deinit();
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4 }, image.asBytes());
    const short = try a.dupe(u8, &.{ 1, 2, 3 });
    defer a.free(short);
    try testing.expectError(error.InvalidBgraBuffer, c.fromRgba(a, 1, 1, short));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, short);
}

test "ImageCodec clipboard image declares its format through a cloned provider" {
    const Svg = struct {
        pub fn renderSingleFrame(_: @This(), _: []const u8, _: f32) anyerror!assets.RenderImage {
            return error.UnexpectedSvgFallback;
        }
    };
    var owner = try c.initImageDecoder(a);
    var decoder = owner.clone();
    defer decoder.deinit();
    owner.deinit();
    var file = try assets.Image.fromBytes(a, .WEBP, &fx.webp);
    defer file.deinit();
    var rendered = try file.toImageDataWith(Svg{}, &decoder);
    defer rendered.deinit();
    try testing.expectEqual(2, rendered.frameCount());
    try testing.expectEqual(100, rendered.frameDuration(1).toMilliseconds());
    try testing.expectError(error.InvalidLoopCount, c.encode(a, &rendered, .GIF, .{ .loop_count = 65536 }));
}

test "ImageCodec DDS BC2, BC3, DX10 and partial blocks" {
    var dds: [164]u8 = @splat(0);
    dds[0..4].* = "DDS ".*;
    dds[4] = 124;
    std.mem.writeInt(u32, dds[8..12], 0x81007, .little);
    dds[12] = 3;
    dds[16] = 2;
    dds[20] = 16;
    dds[76] = 32;
    dds[80] = 4;
    dds[84..88].* = "DX10".*;
    dds[109] = 0x10;
    dds[132] = 3;
    dds[140] = 1;
    dds[157] = 0xf8;
    for ([_]u8{ 74, 77 }) |code| {
        dds[128] = code;
        @memset(dds[148..156], if (code == 74) 0x77 else 0);
        dds[148] = 0x77;
        var image = (try codec.decode(&dds, null, .{})).?;
        defer image.deinit();
        try testing.expectEqual(24, image.asBytes(0).?.len);
        for (std.mem.bytesAsSlice(t.Pixel, image.asBytes(0).?)) |p| try testing.expectEqual(t.Pixel{ 0, 0, 255, 0x77 }, p);
    }
}

test "ImageCodec palettes, QOI runs, WebP varying channels and lossless alpha" {
    var pixels: [28 * 19]t.Pixel = undefined;
    for (&pixels, 0..) |*p, i| p.* = if (i < 64) .{ 0, 0, 0, 255 } else .{ @truncate(i * 6), @truncate(i * 3 + 27), @truncate(i / 256), if (i % 4 == 0) 0 else 255 };
    var source = try c.fromLegacyFrames(a, &.{.{ .width = 28, .height = 19, .bgra = std.mem.sliceAsBytes(&pixels) }});
    defer source.deinit();
    for ([_]ImageFormat{ c.QOI, .WEBP, .PNG, .GIF, c.EXR, c.FARBFELD, .TIFF }) |fmt| {
        var encoded = try c.encode(a, &source, fmt, .{});
        defer encoded.deinit();
        var output = (try codec.decode(encoded.bytes(), null, .{})).?;
        defer output.deinit();
        if (fmt.eql(.GIF)) {
            for (std.mem.bytesAsSlice(t.Pixel, output.asBytes(0).?), pixels) |p, q| try testing.expectEqual(p[3] == 255, q[3] >= 128);
        } else try testing.expectEqualSlices(u8, source.asBytes(0).?, output.asBytes(0).?);
    }
}

test "ImageCodec all EXIF orientations use the visual dimensions" {
    const stored = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const oriented = [8][6]u8{
        .{ 1, 2, 3, 4, 5, 6 }, .{ 3, 2, 1, 6, 5, 4 }, .{ 6, 5, 4, 3, 2, 1 }, .{ 4, 5, 6, 1, 2, 3 },
        .{ 1, 4, 2, 5, 3, 6 }, .{ 4, 1, 5, 2, 6, 3 }, .{ 6, 3, 5, 2, 4, 1 }, .{ 3, 6, 2, 5, 1, 4 },
    };
    for (oriented, 1..) |expected, code| {
        var result: [6]u8 = undefined;
        for (stored, 0..) |v, i| result[t.orientedIndex(i % 3, i / 3, 3, 2, @intCast(code))] = v;
        try testing.expectEqual(expected, result);
        var jpeg = fx.jpeg;
        jpeg[49] = @intCast(code);
        var image = (try codec.decode(&jpeg, null, .{})).?;
        defer image.deinit();
        const w: i32 = if (code >= 5) 32 else 16;
        try testing.expectEqual(w, image.size(0).width.value);
        try testing.expectEqual(48 - w, image.size(0).height.value);
    }
}

test "ImageCodec clipboard PNG fallback preserves the logical GIF canvas" {
    var gif = fx.single_gif.*;
    gif[6] = 2;
    gif[8] = 2;
    gif[20] = 1;
    gif[22] = 1;
    try testing.expectError(error.ImageTooLarge, c.convertToPng(a, &gif, .{ .max_frame_bytes = 15 }));
    const png = try c.convertToPng(a, &gif, .{ .max_frame_bytes = 16 });
    defer a.free(png);
    var image = (try codec.decode(png, &ImageFormat.PNG, .{})).?;
    defer image.deinit();
    try testing.expectEqualSlices(u8, &(@as([15]u8, @splat(0)) ++ [_]u8{255}), image.asBytes(0).?);
}

test "ImageCodec GIF skips incomplete pixel streams even when the visible rectangle is filled" {
    // First frame declares two pixels but supplies only one. Only that
    // first pixel fits on the canvas. The second frame is complete.
    var data = fx.gif.*;
    data[51] = 2;
    var image = (try codec.decode(&data, null, .{})).?;
    defer image.deinit();
    try testing.expectEqual(1, image.frameCount());
    try testing.expectEqualSlices(u8, &blue, image.asBytes(0).?);
    try testing.expectEqual(std.Io.Duration.fromMilliseconds(130), image.frameDuration(0));

    // Clear then end with no pixel indices, but a valid sub-block boundary.
    data[51] = 1;
    data[58] = 0x2c;
    data[59] = 0;
    var later = (try codec.decode(&data, null, .{})).?;
    defer later.deinit();
    try testing.expectEqual(1, later.frameCount());
    try testing.expectEqualSlices(u8, &blue, later.asBytes(0).?);
    // Moving the empty stream completely outside the canvas still
    // requires a full decode, but a valid offscreen frame keeps its delay.
    data[47] = 1;
    var clipped = (try codec.decode(&data, null, .{})).?;
    defer clipped.deinit();
    try testing.expectEqual(1, clipped.frameCount());
    const alone = data[0..61].* ++ [_]u8{0x3b};
    try testing.expectError(error.InvalidImageData, codec.decode(&alone, null, .{}));
    data[58] = 0x44;
    data[59] = 1;
    var valid = (try codec.decode(&data, null, .{})).?;
    defer valid.deinit();
    try testing.expectEqual(2, valid.frameCount());
    try testing.expectEqual(std.Io.Duration.fromMilliseconds(10), valid.frameDuration(0));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, valid.asBytes(0).?);
}

test "ImageCodec GIF requires a palette and preserves transparency past the last color" {
    const table = [_]u8{ 0, 255, 0, 255, 255, 255 };
    const clear = @as([4]u8, @splat(0));
    const green = [_]u8{ 0, 255, 0, 255 };
    const white = @as([4]u8, @splat(255));
    for ([_]bool{ false, true }) |global| {
        for ([_]bool{ false, true }) |local| {
            var storage: [64]u8 = undefined;
            var stream = std.Io.Writer.fixed(&storage);
            try stream.writeAll(fx.gif[0..13]);
            if (global) try stream.writeAll(fx.gif[13..19]) else storage[10] = 0;
            try stream.writeAll(fx.gif[46..55]);
            try stream.writeByte(if (local) 0x80 else 0);
            if (local) try stream.writeAll(&table);
            try stream.writeAll(fx.gif[56..61]);
            try stream.writeByte(0x3b);
            const data = stream.buffered();
            for (0..4) |index| {
                // LZW clear, one three-bit palette index, then end.
                data[data.len - 4] = 0x44 + @as(u8, @intCast(index)) * 8;
                if (!global and !local) {
                    try testing.expectError(error.InvalidImageData, codec.decode(data, null, .{}));
                    continue;
                }
                var image = (try codec.decode(data, null, .{})).?;
                defer image.deinit();
                const expected = switch (index) {
                    0 => if (local) green else red,
                    1 => if (local) white else blue,
                    else => clear,
                };
                try testing.expectEqualSlices(u8, &expected, image.asBytes(0).?);
            }
        }
    }
    var animation = fx.gif.*;
    animation[81] = 0x54;
    var result = (try codec.decode(&animation, null, .{})).?;
    defer result.deinit();
    try testing.expectEqual(2, result.frameCount());
    try testing.expectEqualSlices(u8, &red, result.asBytes(1).?);
}

test "ImageCodec TGA retains alpha, grayscale and RGB555 attributes for both packet encodings" {
    const cases = [_]struct { kind: u8, bits: u8, attributes: u8, input: []const u8, expected: [4]u8 }{
        .{ .kind = 2, .bits = 32, .attributes = 0, .input = &.{ 1, 2, 3, 0 }, .expected = .{ 1, 2, 3, 0 } },
        .{ .kind = 2, .bits = 32, .attributes = 8, .input = &.{ 1, 2, 3, 127 }, .expected = .{ 1, 2, 3, 127 } },
        .{ .kind = 2, .bits = 24, .attributes = 0, .input = &.{ 1, 2, 3 }, .expected = .{ 1, 2, 3, 255 } },
        .{ .kind = 2, .bits = 16, .attributes = 1, .input = &.{ 3, 124 }, .expected = .{ 25, 0, 255, 255 } },
        .{ .kind = 2, .bits = 15, .attributes = 0, .input = &.{ 3, 124 }, .expected = .{ 25, 0, 255, 255 } },
        .{ .kind = 3, .bits = 16, .attributes = 8, .input = &.{ 21, 7 }, .expected = .{ 21, 21, 21, 7 } },
        .{ .kind = 3, .bits = 8, .attributes = 8, .input = &.{21}, .expected = .{ 21, 21, 21, 255 } },
    };
    for (cases) |case| for ([_]bool{ false, true }) |rle| {
        var data: [28]u8 = @splat(0);
        data[2] = case.kind + @as(u8, if (rle) 8 else 0);
        data[12] = 2;
        data[14] = 1;
        data[16] = case.bits;
        data[17] = case.attributes;
        var stream = std.Io.Writer.fixed(data[18..]);
        if (rle) try stream.writeByte(0x81) else try stream.writeAll(case.input);
        try stream.writeAll(case.input);
        const bytes = data[0 .. 18 + stream.buffered().len];
        var image = (try codec.decode(bytes, &c.TGA, .{})).?;
        defer image.deinit();
        try testing.expectEqualSlices(u8, &(case.expected ++ case.expected), image.asBytes(0).?);
        try testing.expectError(error.InvalidImageData, codec.decode(bytes[0 .. bytes.len - 1], &c.TGA, .{}));
    };
}

test "ImageCodec TGA nonzero palette origins and wide indices respect both orientation bits" {
    var bytes = [_]u8{ 1, 1, 9, 0, 1, 2, 0, 32, 0, 0, 0, 0, 2, 0, 2, 0, 16, 8, 99, 1, 2, 3, 0, 4, 5, 6, 7, 3, 0, 1, 1, 1, 1, 1, 1, 1 };
    for (0..4) |origin| {
        bytes[17] = @intCast(8 + 16 * origin);
        var image = (try codec.decode(&bytes, &c.TGA, .{ .max_image_bytes = 16 })).?;
        defer image.deinit();
        const pixels = image.asBytes(0).?;
        for (0..4) |index| try testing.expectEqualSlices(u8, if (index == (origin ^ 2)) bytes[19..23] else bytes[23..27], pixels[index * 4 ..][0..4]);
    }
    try testing.expectError(error.ImageTooLarge, codec.decode(&bytes, &c.TGA, .{ .max_image_bytes = 15 }));
    bytes[29] = 0;
    try testing.expectError(error.InvalidImageData, codec.decode(&bytes, &c.TGA, .{}));
}

test "ImageCodec PAM validates line fields and tuple depth before decoding" {
    const header = "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\n";
    inline for (.{ "WIDTH 1\n", "HEIGHT 2\n", "MAXVAL 1\n", "DEPTH 1\n", "EXTRA 2\n", "\n", "TUPLTYPE RGB\n", "TUPLTYPE BLACKANDWHITE\n", "TUPLTYPE UNKNOWN\n", "TUPLTYPE GRAYSCALE\nTUPLTYPE GRAYSCALE\n" }) |line| {
        try testing.expectError(error.InvalidImageData, codec.decode(header ++ line ++ "ENDHDR\n\x01\x02\x03", null, .{}));
    }
    try testing.expectError(error.InvalidImageData, codec.decode("P7 WIDTH 1\nHEIGHT 1\nDEPTH 1\nMAXVAL 255\nENDHDR\nA", null, .{}));
}

test "ImageCodec PAM honors explicit tuples, inferred byte samples and the exact raster boundary" {
    const common = "P7\n# metadata\nHEIGHT 1\nWIDTH 1\n";
    const high = common ++ "DEPTH 1\nMAXVAL 65535\n";
    var inferred = (try codec.decode(high ++ "ENDHDR\n\x01\x00", null, .{})).?;
    defer inferred.deinit();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, inferred.asBytes(0).?);
    var explicit = (try codec.decode(high ++ "TUPLTYPE GRAYSCALE\nENDHDR\n\x01\x00", null, .{})).?;
    defer explicit.deinit();
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 255 }, explicit.asBytes(0).?);
    var rgba = (try codec.decode(common ++ "TUPLTYPE RGB_ALPHA\nMAXVAL 255\nDEPTH 4\nENDHDR\n# \n\x80", null, .{})).?;
    defer rgba.deinit();
    try testing.expectEqualSlices(u8, &.{ 10, 32, 35, 128 }, rgba.asBytes(0).?);
    var binary = (try codec.decode(common ++ "DEPTH 2\nMAXVAL 1\nTUPLTYPE BLACKANDWHITE_ALPHA\nENDHDR\n\x01\x00", null, .{})).?;
    defer binary.deinit();
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, binary.asBytes(0).?);
}

test "ImageCodec PNM separates header comments from complete raster tokens" {
    inline for (.{
        "P1\n2 1\n0# comment\n1",
        "P2\n1 1\n255\n# comment\n3",
        "P2\n1 1\n255\n3# comment\n",
        "P2\n1 1\n255\n3x",
        "P3\n1 1\n255\n3 4 5.5",
        "P2\n1 1\n255\n65536",
        "P2\n1_0 1\n255\n1 2 3 4 5 6 7 8 9 0",
        "P2\n4294967296 1\n255\n0",
    }) |bytes| try testing.expectError(error.InvalidImageData, codec.decode(bytes, null, .{}));
    inline for (.{
        "P2\n1 1\n255\n3",
        "P2\n# comment\r1 1\n255\n3 # trailing data",
        "P2\n000000000000000000000000000000000000000000000000001 1\n255\n3",
        "P2\n1 1\n255\n\x0b\x0c3\n",
    }) |bytes| {
        var image = (try codec.decode(bytes, null, .{})).?;
        defer image.deinit();
        try testing.expectEqualSlices(u8, &.{ 3, 3, 3, 255 }, image.asBytes(0).?);
    }
}

test "ImageCodec PAM black and white channels reject nonbinary values independently" {
    const prefix = "P7\nWIDTH 1\nHEIGHT 1\nMAXVAL 1\n";
    const mono = prefix ++ "DEPTH 1\nTUPLTYPE BLACKANDWHITE\nENDHDR\n";
    const alpha = prefix ++ "DEPTH 2\nTUPLTYPE BLACKANDWHITE_ALPHA\nENDHDR\n";
    inline for (.{ mono ++ "\x02", alpha ++ "\x02\x01", alpha ++ "\x00\x02" }) |bytes|
        try testing.expectError(error.InvalidImageData, codec.decode(bytes, null, .{}));
    var gray = (try codec.decode(prefix ++ "DEPTH 2\nTUPLTYPE GRAYSCALE_ALPHA\nENDHDR\n\x02\x02", null, .{})).?;
    defer gray.deinit();
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, gray.asBytes(0).?);
}

// Three single-row DIBs with distinct blue channels. The directory's
// advertised depth determines selection independently of the pixel data.
fn iconDirectory(widths: [3]u8, depths: [3]u16) [210]u8 {
    var bytes: [210]u8 = @splat(0);
    bytes[2] = 1;
    bytes[4] = 3;
    var offset: usize = 54;
    for (widths, depths, 0..) |width, depth, i| {
        const entry = bytes[6 + i * 16 ..][0..16];
        entry[0] = width;
        entry[1] = 1;
        entry[4] = 1;
        std.mem.writeInt(u16, entry[6..8], depth, .little);
        entry[8] = 44 + width * 4;
        entry[12] = @intCast(offset);
        const dib = bytes[offset..];
        dib[0] = 40;
        dib[4] = width;
        dib[8] = 2;
        dib[12] = 1;
        dib[14] = 32;
        for (0..width) |x| dib[40 + x * 4 ..][0..4].* = .{ @intCast(i + 1), 2, 3, 255 };
        offset += entry[8];
    }
    return bytes;
}

test "ImageCodec ICO probe and decode agree on depth, area and directory ties" {
    const Case = struct { widths: [3]u8, depths: [3]u16, selected: usize };
    for ([_]Case{
        .{ .widths = .{ 1, 2, 1 }, .depths = .{ 32, 8, 16 }, .selected = 0 },
        .{ .widths = .{ 1, 2, 1 }, .depths = .{ 32, 32, 32 }, .selected = 1 },
        .{ .widths = .{ 1, 1, 1 }, .depths = .{ 32, 32, 32 }, .selected = 2 },
        .{ .widths = .{ 1, 1, 1 }, .depths = .{ 32, 32, 8 }, .selected = 0 },
        .{ .widths = .{ 1, 2, 1 }, .depths = .{ 32, 8, 32 }, .selected = 2 },
    }) |case| {
        const data = iconDirectory(case.widths, case.depths);
        const size = case.widths[case.selected] * 4;
        var image = (try codec.decode(&data, null, .{ .max_image_bytes = size })).?;
        defer image.deinit();
        try testing.expectEqual(size, image.asBytes(0).?.len);
        try testing.expectEqual(case.selected + 1, image.asBytes(0).?[0]);
        try testing.expectError(error.ImageTooLarge, codec.decode(&data, null, .{ .max_image_bytes = size - 1 }));
    }
}

test "ImageCodec ICO validates planes and depth even on unselected entries" {
    var data = iconDirectory(.{ 1, 1, 1 }, .{ 32, 257, 32 });
    try testing.expectError(error.InvalidImageData, codec.decode(&data, null, .{}));
    data[29] = 0;
    data[26] = 1;
    data[27] = 1;
    try testing.expectError(error.InvalidImageData, codec.decode(&data, null, .{}));
}

test "ImageCodec ICO mask clears only alpha across padded rows and word boundaries" {
    const width = 33;
    const height = 2;
    for ([_]u8{ 24, 32 }) |depth| {
        const stride = (width * @as(usize, depth) + 31) / 32 * 4;
        const end = 62 + stride * height;
        var data: [62 + width * 4 * height + 16]u8 = @splat(0);
        data[2] = 1;
        data[4] = 1;
        data[6] = width;
        data[7] = height;
        data[10] = 1;
        data[12] = depth;
        data[18] = 22;
        data[22] = 40;
        data[26] = width;
        data[30] = height * 2;
        data[34] = 1;
        data[36] = depth;
        for (0..height) |y| for (0..width) |x| {
            const pos = 62 + y * stride + x * (depth / 8);
            data[pos..][0..3].* = .{ @intCast(x + 1), @intCast(y + 1), 42 };
            if (depth == 32) data[pos + 3] = if (x == 7) 0 else 77;
        };
        // First and last pixels of the bottom row, then the eighth
        // and ninth of the top row. The remainder of each row is padding.
        data[end..][0..16].* = .{ 0x80, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 1, 0x80, 0, 0, 0, 0xff, 0xff, 0xff };
        for ([_]i32{ 4, -4 }) |dib_height| {
            std.mem.writeInt(i32, data[30..34], dib_height, .little);
            for ([_]usize{ 0, 16 }) |mask_len| {
                std.mem.writeInt(u32, data[14..18], @intCast(end + mask_len - 22), .little);
                var image = (try codec.decode(data[0 .. end + mask_len], null, .{})).?;
                defer image.deinit();
                for (0..height) |y| for (0..width) |x| {
                    const masked = if (y == 0) x == 7 or x == 8 else x == 0 or x == 32;
                    const original: u8 = if (depth == 24) 255 else if (x == 7) 0 else 77;
                    const alpha = if (mask_len != 0 and masked) 0 else original;
                    try testing.expectEqualSlices(u8, &.{ @intCast(x + 1), @intCast(if (dib_height < 0) y + 1 else 2 - y), 42, alpha }, image.asBytes(0).?[(y * width + x) * 4 ..][0..4]);
                };
            }
        }
        for ([_]usize{ 1, 8, 15 }) |mask_len| {
            std.mem.writeInt(u32, data[14..18], @intCast(end + mask_len - 22), .little);
            try testing.expectError(error.InvalidImageData, codec.decode(data[0 .. end + mask_len], null, .{}));
        }
    }
}

fn iconPngChunk(comptime tag: *const [4]u8, comptime data: []const u8) [12 + data.len]u8 {
    var len: [4]u8 = undefined;
    var crc: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, data.len, .big);
    std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(tag ++ data), .big);
    return len ++ tag.* ++ data[0..data.len].* ++ crc;
}

test "ImageCodec ICO requires embedded PNG to expand to eight-bit RGBA" {
    @setEvalBranchQuota(100000);
    const Case = struct { colour: u8, depth: u8 = 8, samples: u8, transparency: bool = false, expected: ?[4]u8 = null };
    inline for ([_]Case{
        .{ .colour = 0, .samples = 1 },
        .{ .colour = 4, .samples = 2 },
        .{ .colour = 2, .samples = 3 },
        .{ .colour = 2, .samples = 3, .transparency = true, .expected = @splat(0) },
        .{ .colour = 3, .depth = 1, .samples = 1 },
        .{ .colour = 3, .depth = 1, .samples = 1, .transparency = true, .expected = .{ 3, 2, 1, 255 } },
        .{ .colour = 6, .samples = 4, .expected = @splat(0) },
        .{ .colour = 6, .depth = 16, .samples = 8 },
    }) |case| {
        const png = comptime blk: {
            const palette = if (case.colour == 3) iconPngChunk("PLTE", "\x01\x02\x03") else [_]u8{};
            const transparency = if (!case.transparency) [_]u8{} else if (case.colour == 3) iconPngChunk("tRNS", "\xff") else iconPngChunk("tRNS", &(@as([6]u8, @splat(0))));
            // One uncompressed zlib block containing filter zero and zero samples.
            const n = case.samples + 1;
            const block = [_]u8{ 0x78, 1, 1, n, 0, ~n, 255 } ++ (@as([n]u8, @splat(0))) ++ [_]u8{ 0, n, 0, 1 };
            break :blk "\x89PNG\r\n\x1a\n".* ++ iconPngChunk("IHDR", "\x00\x00\x00\x01\x00\x00\x00\x01" ++ &[_]u8{ case.depth, case.colour, 0, 0, 0 }) ++ palette ++ transparency ++ iconPngChunk("IDAT", &block) ++ iconPngChunk("IEND", "");
        };
        var standalone = (try codec.decode(&png, null, .{})).?;
        standalone.deinit();
        const icon = [_]u8{ 0, 0, 1, 0, 1, 0, 1, 1, 0, 0, 1, 0, 32, 0, png.len, 0, 0, 0, 22, 0, 0, 0 } ++ png;
        if (case.expected) |expected| {
            var image = (try codec.decode(&icon, null, .{})).?;
            defer image.deinit();
            try testing.expectEqualSlices(u8, &expected, image.asBytes(0).?);
        } else if (codec.decode(&icon, null, .{})) |result| {
            if (result) |value| {
                var unexpected = value;
                unexpected.deinit();
            }
            return error.TestExpectedError;
        } else |err| try testing.expectEqual(error.InvalidImageData, err);
    }
}

test "ImageCodec ICO zero directory sides saturate without truncating pixels or bypassing limits" {
    inline for (.{ .{ 256, 1 }, .{ 257, 1 }, .{ 1, 259 }, .{ 255, 1 } }) |dims| {
        const w, const h = dims;
        const size = w * h * 4;
        var pixels: [size]u8 = @splat(77);
        pixels[size - 1] = 128;
        var source = try c.fromLegacyFrames(a, &.{.{ .width = w, .height = h, .bgra = &pixels }});
        defer source.deinit();
        var png = try c.encode(a, &source, .PNG, .{});
        defer png.deinit();
        var dib: [40 + size]u8 = @splat(0);
        dib[0] = 40;
        std.mem.writeInt(u32, dib[4..8], w, .little);
        std.mem.writeInt(u32, dib[8..12], 2 * h, .little);
        dib[12] = 1;
        dib[14] = 32;
        // DIB rows run bottom to top, unlike the source and PNG.
        const stride = w * 4;
        for (0..h) |y| @memcpy(dib[40 + (h - 1 - y) * stride ..][0..stride], pixels[y * stride ..][0..stride]);
        for ([_][]const u8{ &dib, png.bytes() }) |payload| {
            const icon = try a.alloc(u8, 22 + payload.len);
            defer a.free(icon);
            @memset(icon[0..22], 0);
            icon[2] = 1;
            icon[4] = 1;
            icon[6] = if (w == 1) 1 else 0;
            icon[7] = if (h == 1) 1 else 0;
            icon[10] = 1;
            icon[12] = 32;
            std.mem.writeInt(u32, icon[14..18], @intCast(payload.len), .little);
            icon[18] = 22;
            @memcpy(icon[22..], payload);
            if (w == 255) {
                try testing.expectError(error.InvalidImageData, codec.decode(icon, null, .{}));
                continue;
            }
            var decoded = (try codec.decode(icon, null, .{ .max_image_bytes = size })).?;
            defer decoded.deinit();
            try testing.expectEqual(w, decoded.size(0).width.value);
            try testing.expectEqual(h, decoded.size(0).height.value);
            try testing.expectEqualSlices(u8, &pixels, decoded.asBytes(0).?);
            try testing.expectError(error.ImageTooLarge, codec.decode(icon, null, .{ .max_image_bytes = size - 1 }));
            icon[if (w == 1) 7 else 6] = 255;
            try testing.expectError(error.InvalidImageData, codec.decode(icon, null, .{}));
        }
    }
}

test "ImageCodec PNG applies EXIF only outside an ICO container" {
    const stored = red ++ blue;
    const reversed = blue ++ red;
    var source = try c.fromLegacyFrames(a, &.{.{ .width = 2, .height = 1, .bgra = &stored }});
    defer source.deinit();
    var encoded = try c.encode(a, &source, .PNG, .{});
    defer encoded.deinit();
    const raw = encoded.bytes();
    // Insert a little-endian TIFF orientation tag immediately after IHDR.
    inline for (1..9) |code| {
        const exif = comptime iconPngChunk("eXIf", "II\x2a\x00\x08\x00\x00\x00\x01\x00" ++
            "\x12\x01\x03\x00\x01\x00\x00\x00" ++
            &[_]u8{ code, 0, 0, 0, 0, 0, 0, 0 });
        const icon = try a.alloc(u8, 22 + raw.len + exif.len);
        defer a.free(icon);
        const png = icon[22..];
        icon[0..22].* = .{ 0, 0, 1, 0, 1, 0, 2, 1, 0, 0, 1, 0, 32, 0, 0, 0, 0, 0, 22, 0, 0, 0 };
        std.mem.writeInt(u32, icon[14..18], @intCast(png.len), .little);
        @memcpy(png[0..33], raw[0..33]);
        @memcpy(png[33..][0..exif.len], &exif);
        @memcpy(png[33 + exif.len ..], raw[33..]);
        var standalone = (try codec.decode(png, null, .{})).?;
        defer standalone.deinit();
        try testing.expectEqual(if (code >= 5) 1 else 2, standalone.size(0).width.value);
        try testing.expectEqual(if (code >= 5) 2 else 1, standalone.size(0).height.value);
        const expected = switch (code) {
            2, 3, 7, 8 => reversed,
            else => stored,
        };
        try testing.expectEqualSlices(u8, &expected, standalone.asBytes(0).?);
        var embedded = (try codec.decode(icon, null, .{})).?;
        defer embedded.deinit();
        try testing.expectEqual(2, embedded.size(0).width.value);
        try testing.expectEqual(1, embedded.size(0).height.value);
        try testing.expectEqualSlices(u8, &stored, embedded.asBytes(0).?);
    }
}
