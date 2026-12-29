//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/wic.rs.
//! WIC works entirely on memory streams in the caller's COM apartment.
const std = @import("std");
const com = @import("com.zig");
const Allocator = std.mem.Allocator;
const Limits = @import("../assets.zig").ImageDecodeLimits;
const Obj = com.Obj;
const Guid = com.Guid;
const t = std.testing;

const factory_class = com.guid("cacaf262-9370-4615-a13b-9f5539da4c0a");
const factory_iid = com.guid("ec5ec8a9-c395-4314-9c77-54d7a935ff70");
const pixel_info_iid = com.guid("e8eda601-3d48-431a-ab44-69059be88bbe");
const gif = com.guid("1f8a5601-7d4d-4cbd-9c82-1bc8d4eeb9a5");
const png = com.guid("1b7cfaf4-713f-473c-bbcd-6137425faeaf");
const bgra = com.guid("6fddc324-4e03-4bfe-b185-3d77768dc90f");
const vendor: ?*const Guid = null;
const full_rect: ?*const anyopaque = null;

extern "windowscodecs" fn WICConvertBitmapSource(*const Guid, *Obj, *?*Obj) callconv(com.abi) i32;
extern "shlwapi" fn SHCreateMemStream(?[*]const u8, u32) callconv(com.abi) ?*Obj;
extern "shlwapi" fn IStream_Read(*Obj, [*]u8, u32) callconv(com.abi) i32;
extern "shlwapi" fn IStream_Reset(*Obj) callconv(com.abi) i32;
extern "shlwapi" fn IStream_Size(*Obj, *u64) callconv(com.abi) i32;
extern "propsys" fn PropVariantToUInt32(*const com.Variant, *u32) callconv(com.abi) i32;

fn field(reader: *Obj, comptime name: []const u8) !u32 {
    var v: com.Variant = .{};
    defer _ = com.PropVariantClear(&v);
    try reader.call(5, .{ com.wide(name), &v }); // GetMetadataByName
    var number: u32 = 0;
    try com.check(PropVariantToUInt32(&v, &number));
    return number;
}

const Size = struct { width: u32, height: u32 };
const Canvas = struct {
    width: u32,
    height: u32,
    left: u32 = 0,
    top: u32 = 0,

    fn validate(self: Canvas, frame: Size, limit: u64) !u64 {
        if (self.left > self.width or frame.width > self.width - self.left or
            self.top > self.height or frame.height > self.height - self.top)
            return error.InvalidGifBounds;
        const area = @as(u64, self.width) * self.height;
        if (area > limit / 4) return error.CanvasExceedsLimit;
        return area * 4;
    }
};

fn validateFrame(size: Size, bits: u32, limit: u64) !void {
    const pixel_bytes = @max(4, (@as(u64, bits) + 7) / 8);
    if (size.width == 0 or size.height == 0 or @as(u64, size.width) * size.height > limit / pixel_bytes)
        return error.ImageExceedsLimit;
}

fn convert(frame: *Obj) !*Obj {
    var source: ?*Obj = null;
    try com.check(WICConvertBitmapSource(&bgra, frame, &source));
    return source orelse error.MissingSource;
}

fn decode(factory: *Obj, stream: *Obj) !*Obj {
    return factory.out(4, .{ stream, vendor, @as(u32, 0) }); // CreateDecoderFromStream, on demand
}

fn getSize(frame: *Obj) !Size {
    var size: Size = undefined;
    try frame.call(3, .{ &size.width, &size.height });
    return size;
}

/// Return an owned encoding of frame zero, preserving a GIF's logical canvas.
/// The calling Windows thread must already have initialized OLE or COM.
pub fn convertToPng(a: Allocator, bytes: []const u8, limits: Limits) ![]u8 {
    if (bytes.len == 0 or bytes.len > limits.max_image_bytes or bytes.len > std.math.maxInt(u32))
        return error.InvalidImageLength;
    if (!com.windows) return error.UnsupportedPlatform;
    const factory = try Obj.create(factory_class, factory_iid, 1);
    defer factory.release();
    const input = SHCreateMemStream(bytes.ptr, @intCast(bytes.len)) orelse return error.InputStream;
    defer input.release();
    const decoder = try decode(factory, input);
    defer decoder.release();
    const frame = try decoder.out(13, .{@as(u32, 0)}); // GetFrame
    defer frame.release();
    const size = try getSize(frame);
    var container: Guid = undefined;
    try decoder.call(5, .{&container});
    const is_gif = com.eql(container, gif);
    var frames: u32 = 1;
    if (!is_gif) try decoder.call(12, .{&frames});
    const limit = if (is_gif or frames > 1) limits.max_frame_bytes else limits.max_image_bytes;
    var pixels: Guid = undefined;
    try frame.call(4, .{&pixels});
    const component = try factory.out(6, .{&pixels});
    defer component.release();
    const info = try component.query(pixel_info_iid);
    defer info.release();
    var bits: u32 = 0;
    try info.call(13, .{&bits});
    try validateFrame(size, bits, limit);

    const canvas: Canvas = if (is_gif) blk: {
        const screen = try decoder.out(8, .{});
        defer screen.release();
        const descriptor = try frame.out(8, .{});
        defer descriptor.release();
        break :blk .{
            .width = try field(screen, "/logscrdesc/Width"),
            .height = try field(screen, "/logscrdesc/Height"),
            .left = try field(descriptor, "/imgdesc/Left"),
            .top = try field(descriptor, "/imgdesc/Top"),
        };
    } else .{ .width = size.width, .height = size.height };
    const count = try canvas.validate(size, limit);

    const source = try convert(frame);
    defer source.release();
    const output = SHCreateMemStream(null, 0) orelse return error.OutputStream;
    defer output.release();
    const encoder = try factory.out(8, .{ &png, vendor });
    defer encoder.release();
    try encoder.call(3, .{ output, @as(u32, 2) }); // WICBitmapEncoderNoCache
    var dest: ?*Obj = null;
    try encoder.call(10, .{ &dest, @as(?*?*Obj, null) });
    const destination = dest orelse return error.MissingEncoderFrame;
    defer destination.release();
    try destination.call(3, .{@as(?*Obj, null)});
    try destination.call(4, .{ canvas.width, canvas.height });
    var format = bgra;
    try destination.call(6, .{&format});
    if (!com.eql(format, bgra)) return error.BgraRejected;

    if (size.width == canvas.width and size.height == canvas.height) {
        try destination.call(11, .{ source, full_rect }); // WriteSource
    } else {
        const n = std.math.cast(u32, count) orelse return error.CanvasExceedsLimit;
        const buffer = try a.alloc(u8, n);
        defer a.free(buffer);
        @memset(buffer, 0);
        const stride = canvas.width * 4;
        const offset = canvas.top * stride + canvas.left * 4;
        try source.call(7, .{ full_rect, stride, n - offset, buffer[offset..].ptr });
        try destination.call(10, .{ canvas.height, stride, n, buffer.ptr });
    }
    try destination.call(12, .{}); // Commit frame before encoder
    try encoder.call(11, .{});
    var len: u64 = 0;
    try com.check(IStream_Size(output, &len));
    if (len == 0 or len > limits.max_image_bytes or len > std.math.maxInt(u32)) return error.InvalidPngLength;
    try com.check(IStream_Reset(output));
    const result = try a.alloc(u8, @intCast(len));
    errdefer a.free(result);
    try com.check(IStream_Read(output, result.ptr, @intCast(len)));
    return result;
}

test "WIC bounds check high precision, degenerate frames, oversized images and offset overflow" {
    try t.expectError(error.InvalidImageLength, convertToPng(t.allocator, "", .{}));
    try t.expectError(error.InvalidImageLength, convertToPng(t.allocator, "abc", .{ .max_image_bytes = 2 }));
    const frame = Size{ .width = 1, .height = 1 };
    try validateFrame(frame, 1, 4);
    try t.expectError(error.ImageExceedsLimit, validateFrame(frame, 33, 4));
    try t.expectError(error.ImageExceedsLimit, validateFrame(.{ .width = 0, .height = 1 }, 32, 100));
    try t.expectError(error.ImageExceedsLimit, validateFrame(.{ .width = 0xffffffff, .height = 0xffffffff }, 128, std.math.maxInt(u64)));
    var canvas = Canvas{ .width = 2, .height = 2, .top = 1, .left = 1 };
    try t.expectEqual(16, try canvas.validate(frame, 16));
    try t.expectError(error.CanvasExceedsLimit, canvas.validate(frame, 15));
    canvas.left = 0xffffffff;
    try t.expectError(error.InvalidGifBounds, canvas.validate(frame, 16));
    canvas.left = 1;
    canvas.top = 2;
    try t.expectError(error.InvalidGifBounds, canvas.validate(frame, 16));
}

pub const test_gif = "GIF89a\x02\x00\x02\x00\x80\x00\x00\xff\x00\x00\x00\x00\x00" ++
    "\x2c\x01\x00\x01\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b";

/// Decode a tiny in-memory test PNG and compare straight BGRA pixels.
pub fn expectPng(bytes: []const u8, width: u32, height: u32, expected: []const u8) !void {
    if (!com.windows) return error.SkipZigTest;
    try t.expect(std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n"));
    const factory = try Obj.create(factory_class, factory_iid, 1);
    defer factory.release();
    const stream = SHCreateMemStream(bytes.ptr, @intCast(bytes.len)) orelse return error.InputStream;
    defer stream.release();
    const decoder = try decode(factory, stream);
    defer decoder.release();
    const frame = try decoder.out(13, .{@as(u32, 0)});
    defer frame.release();
    try t.expectEqual(Size{ .width = width, .height = height }, try getSize(frame));
    const source = try convert(frame);
    defer source.release();
    const pixels = try t.allocator.alloc(u8, expected.len);
    defer t.allocator.free(pixels);
    try source.call(7, .{ full_rect, width * 4, @as(u32, @intCast(pixels.len)), pixels.ptr });
    try t.expectEqualSlices(u8, expected, pixels);
}

test "Windows WIC encodes only the first frame at its offset on a transparent GIF canvas" {
    if (!com.windows) return error.SkipZigTest;
    const apartment = try com.Apartment.init(.sta);
    defer apartment.deinit();
    const bytes = try convertToPng(t.allocator, test_gif, .{ .max_frame_bytes = 16 });
    defer t.allocator.free(bytes);
    try expectPng(bytes, 2, 2, &(@as([12]u8, @splat(0)) ++ [_]u8{ 0, 0, 255, 255 }));
    try t.expectError(error.CanvasExceedsLimit, convertToPng(t.allocator, test_gif, .{ .max_frame_bytes = 15 }));
}
