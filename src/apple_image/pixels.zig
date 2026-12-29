//! Zig rewrite under Apache-2.0 of crates/gpui/src/assets/image_adapter.rs,
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Core Graphics conversion to top-down sRGB BGRA8 with straight alpha.

const std = @import("std");
const n = @import("native.zig");
const assets = @import("../assets.zig");
const Allocator = std.mem.Allocator;
const Limits = assets.ImageDecodeLimits;
const BgraImage = assets.BgraImage;

pub const Orientation = enum(u8) {
    up = 1,
    up_mirrored = 2,
    down = 3,
    down_mirrored = 4,
    left_mirrored = 5,
    right = 6,
    right_mirrored = 7,
    left = 8,

    pub fn swapsAxes(self: Orientation) bool {
        return @backingInt(self) >= 5;
    }

    // Convert the top-left EXIF convention to Quartz's bottom-left CTM.
    fn transform(self: Orientation, width: u32, height: u32) n.Transform {
        const w: n.Scalar = @floatFromInt(width);
        const h: n.Scalar = @floatFromInt(height);
        return switch (self) {
            .up => .{ .a = 1, .b = 0, .c = 0, .d = 1, .tx = 0, .ty = 0 },
            .up_mirrored => .{ .a = -1, .b = 0, .c = 0, .d = 1, .tx = w, .ty = 0 },
            .down => .{ .a = -1, .b = 0, .c = 0, .d = -1, .tx = w, .ty = h },
            .down_mirrored => .{ .a = 1, .b = 0, .c = 0, .d = -1, .tx = 0, .ty = h },
            .left_mirrored => .{ .a = 0, .b = -1, .c = -1, .d = 0, .tx = h, .ty = w },
            .right => .{ .a = 0, .b = -1, .c = 1, .d = 0, .tx = 0, .ty = w },
            .right_mirrored => .{ .a = 0, .b = 1, .c = 1, .d = 0, .tx = 0, .ty = 0 },
            .left => .{ .a = 0, .b = 1, .c = -1, .d = 0, .tx = h, .ty = 0 },
        };
    }

    fn index(self: Orientation, x: usize, y: usize, w: usize, h: usize) usize {
        return switch (self) {
            .up => y * w + x,
            .up_mirrored => y * w + (w - 1 - x),
            .down => (h - 1 - y) * w + (w - 1 - x),
            .down_mirrored => (h - 1 - y) * w + x,
            .left_mirrored => x * h + y,
            .right => x * h + (h - 1 - y),
            .right_mirrored => (w - 1 - x) * h + (h - 1 - y),
            .left => (w - 1 - x) * h + y,
        };
    }
};

const alpha_mask = 0x1f;
const alpha_premultiplied_first = 2;
const alpha_last = 3;
const alpha_first = 4;
const skip_last = 5;
const skip_first = 6;
const byte_order_mask = 0x7000;
const little_32 = 2 << 12;
const big_32 = 4 << 12;
const blend_copy = 17;

pub fn check(limits: Limits, animated: bool, w: u32, h: u32, native_bytes: u64) !usize {
    return if (animated) limits.checkFrame(w, h, native_bytes) else limits.checkImage(w, h, native_bytes);
}

/// Borrow a CGImageRef and create an independently owned GPUI image. Pixel
/// and native stride sizes are checked before copying or drawing the provider.
pub fn fromCGImage(allocator: Allocator, image: n.Image, orientation: Orientation, limits: Limits, animated: bool) !BgraImage {
    const w = std.math.cast(u32, n.CGImageGetWidth(image)) orelse return error.ImageTooLarge;
    const h = std.math.cast(u32, n.CGImageGetHeight(image)) orelse return error.ImageTooLarge;
    const stride = n.CGImageGetBytesPerRow(image);
    const total = std.math.mul(u64, stride, h) catch return error.ImageTooLarge;
    const length = try check(limits, animated, w, h, total);
    const width = if (orientation.swapsAxes()) h else w;
    const height = if (orientation.swapsAxes()) w else h;
    // Decoding is lazy. Creating a CGImage can succeed for a broken stream
    // or an unavailable codec, and CGContextDrawImage has no error result.
    // Materialize the checked provider once so a failed read cannot become
    // a successful, all-transparent frame.
    const provider = n.CGImageGetDataProvider(image) orelse return error.InvalidImageData;
    const data = n.CGDataProviderCopyData(provider) orelse return error.InvalidImageData;
    defer n.CFRelease(data);
    if (stride == 0 or n.CFDataGetLength(data) < total) return error.InvalidImageData;
    const samples = n.CFDataGetBytePtr(data) orelse return error.InvalidImageData;
    const bytes = try allocator.alloc(u8, length);
    errdefer allocator.free(bytes);
    if (copyStraight(image, samples, bytes, w, h, stride, orientation))
        return BgraImage.fromBgra(allocator, width, height, bytes);

    // Quartz expands palette, gray, CMYK, high-depth and profiled images.
    // The 32-bit little-endian ARGB layout is BGRA in memory.
    const space = n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB) orelse return error.OutOfMemory;
    defer n.CGColorSpaceRelease(space);
    const source_space = n.CGImageGetColorSpace(image) orelse return error.InvalidImageData;
    const loaded = n.CGDataProviderCreateWithCFData(data) orelse return error.OutOfMemory;
    defer n.CGDataProviderRelease(loaded);
    const drawable = n.CGImageCreate(w, h, n.CGImageGetBitsPerComponent(image), n.CGImageGetBitsPerPixel(image), stride, source_space, n.CGImageGetBitmapInfo(image), loaded, n.CGImageGetDecode(image), false, 0) orelse return error.InvalidImageData;
    defer n.CGImageRelease(drawable);
    {
        @memset(bytes, 0);
        const context = n.CGBitmapContextCreate(bytes.ptr, width, height, 8, @as(usize, width) * 4, space, little_32 | alpha_premultiplied_first) orelse return error.BitmapContextCreationFailed;
        defer n.CGContextRelease(context);
        n.CGContextSetBlendMode(context, blend_copy);
        n.CGContextConcatCTM(context, orientation.transform(w, h));
        n.CGContextDrawImage(context, .{ .width = @floatFromInt(w), .height = @floatFromInt(h) }, drawable);
    }
    return BgraImage.fromPremultipliedBgra(allocator, width, height, bytes);
}

// Drawing unassociated samples into an 8-bit premultiplied context loses
// information, especially under near-zero alpha. Preserve these bytes exactly
// for sRGB sources without a custom decode array.
fn copyStraight(image: n.Image, src: [*]const u8, out: []u8, w: usize, h: usize, stride: usize, orientation: Orientation) bool {
    const info = n.CGImageGetBitmapInfo(image);
    const alpha = info & alpha_mask;
    const opaque_pixel = alpha == skip_first or alpha == skip_last;
    if ((!opaque_pixel and alpha != alpha_last and alpha != alpha_first) or n.CGImageGetBitsPerPixel(image) != 32 or
        n.CGImageGetBitsPerComponent(image) != 8 or n.CGImageGetDecode(image) != null or stride < w * 4) return false;
    const name = n.CGColorSpaceGetName(n.CGImageGetColorSpace(image) orelse return false) orelse return false;
    if (n.CFEqual(name, n.kCGColorSpaceSRGB) == 0) return false;

    const last = alpha == alpha_last or alpha == skip_last;
    const order: [4]usize = switch (info & byte_order_mask) {
        0, big_32 => if (last) .{ 2, 1, 0, 3 } else .{ 3, 2, 1, 0 },
        little_32 => if (last) .{ 1, 2, 3, 0 } else .{ 0, 1, 2, 3 },
        else => return false,
    };
    const dest = std.mem.bytesAsSlice([4]u8, out);
    for (0..h) |y| {
        for (0..w) |x| {
            const p = src + y * stride + x * 4;
            dest[orientation.index(x, y, w, h)] = .{ p[order[0]], p[order[1]], p[order[2]], if (opaque_pixel) 255 else p[order[3]] };
        }
    }
    return true;
}

/// Create a retained CGImageRef from straight-alpha BGRA8, copying the
/// borrowed pixels so system services can retain it beyond the caller's scope.
pub fn createCGImage(width: u32, height: u32, bytes: []const u8) !n.Image {
    const length = try (Limits{ .max_image_bytes = std.math.maxInt(isize) }).checkImage(width, height, 0);
    if (bytes.len != length) return error.InvalidBgraBuffer;
    const data = n.CFDataCreate(null, bytes.ptr, @intCast(length)) orelse return error.OutOfMemory;
    defer n.CFRelease(data);
    const provider = n.CGDataProviderCreateWithCFData(data) orelse return error.OutOfMemory;
    defer n.CGDataProviderRelease(provider);
    const space = n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB) orelse return error.OutOfMemory;
    defer n.CGColorSpaceRelease(space);
    return n.CGImageCreate(width, height, 8, 32, @as(usize, width) * 4, space, little_32 | alpha_first, provider, null, false, 0) orelse error.InvalidBgraBuffer;
}
