//! In-memory system-service adapters for the Apache-2.0 Zig rewrite of
//! crates/gpui/src/assets/image.rs and crates/gpui_platform_macos/src/pasteboard.rs,
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Encoding starts from pixels. No incidental EXIF, location, or source file
//! metadata is propagated into newly created clipboard representations.

const std = @import("std");
const assets = @import("../assets.zig");
const n = @import("native.zig");
const pixels = @import("pixels.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const ImageFormat = assets.ImageFormat;
const Image = assets.Image;

pub const EncodeOptions = struct {
    /// ImageIO quality for lossy destinations, from 0 through 1.
    quality: ?f64 = null,
    /// Encoded repeat count for timed formats. Zero means infinite looping.
    loop_count: ?u32 = null,
};

fn destinationType(allocator: Allocator, ids: n.Array, format: ImageFormat) !?n.String {
    if (format.eql(ImageFormat.SVG)) return null;
    if (types.canonicalUti(format)) |uti| return types.findIdentifier(ids, uti);
    const identifier = try types.pasteboardTypeForImage(allocator, format);
    defer allocator.free(identifier);
    return types.findIdentifier(ids, identifier);
}

/// Writer support is independent of reader support (notably for WebP).
pub fn canEncode(allocator: Allocator, format: ImageFormat) !bool {
    const ids = n.CGImageDestinationCopyTypeIdentifiers() orelse return error.OutOfMemory;
    defer n.CFRelease(ids);
    return try destinationType(allocator, ids, format) != null;
}

const Encoder = struct {
    data: n.Data,
    destination: n.Destination,
    timing: ?n.String,
    gif_loops: ?u16,
    quality: ?n.Ref,
    format: ImageFormat,

    fn init(allocator: Allocator, format: ImageFormat, count: usize, options: EncodeOptions) !Encoder {
        if (count == 0) return error.NoImageFrames;
        const ids = n.CGImageDestinationCopyTypeIdentifiers() orelse return error.OutOfMemory;
        defer n.CFRelease(ids);
        const uti = try destinationType(allocator, ids, format) orelse return error.UnsupportedImageFormat;
        var buf: [512]u8 = undefined;
        const identifier = n.toUtf8(uti, &buf) orelse return error.UnsupportedImageFormat;
        const timing = if (std.mem.eql(u8, identifier, "com.compuserve.gif"))
            n.kCGImagePropertyGIFDictionary
        else if (std.mem.eql(u8, identifier, "public.png") and count > 1)
            n.kCGImagePropertyPNGDictionary
        else if (std.mem.eql(u8, identifier, "public.heics"))
            n.kCGImagePropertyHEICSDictionary
        else if (std.mem.eql(u8, identifier, "org.webmproject.webp") and count > 1)
            n.kCGImagePropertyWebPDictionary
        else
            null;
        if (count > 1 and timing == null and !format.eql(ImageFormat.TIFF)) return error.UnsupportedImageSequence;
        const quality = if (options.quality) |value| blk: {
            if (!(value >= 0 and value <= 1)) return error.InvalidQuality;
            break :blk try n.number(value);
        } else null;
        errdefer if (quality) |value| n.CFRelease(value);
        const data = n.CFDataCreateMutable(null, 0) orelse return error.OutOfMemory;
        errdefer n.CFRelease(data);
        const destination = n.CGImageDestinationCreateWithData(data, uti, count, null) orelse return error.UnsupportedImageFormat;
        errdefer n.CFRelease(destination);
        var gif_loops: ?u16 = null;
        if (format.eql(ImageFormat.GIF)) {
            if (options.loop_count) |loops| gif_loops = std.math.cast(u16, loops) orelse return error.InvalidLoopCount;
        } else if (timing) |key| {
            if (options.loop_count) |count_value| {
                const loops = try n.number(@as(i64, count_value));
                defer n.CFRelease(loops);
                const animation = try n.dictionary(&.{n.kCGImagePropertyGIFLoopCount}, &.{loops});
                defer n.CFRelease(animation);
                const props = try n.dictionary(&.{key}, &.{animation});
                defer n.CFRelease(props);
                n.CGImageDestinationSetProperties(destination, props);
            }
        }
        return .{ .data = data, .destination = destination, .timing = timing, .gif_loops = gif_loops, .quality = quality, .format = format };
    }

    fn deinit(self: *Encoder) void {
        n.CFRelease(self.destination);
        n.CFRelease(self.data);
        if (self.quality) |quality| n.CFRelease(quality);
        self.* = undefined;
    }

    fn add(self: *const Encoder, width: i32, height: i32, bytes: []const u8, delay: std.Io.Duration) !void {
        if (width <= 0 or height <= 0) return error.InvalidImageDimensions;
        const image = try pixels.createCGImage(@intCast(width), @intCast(height), bytes);
        defer n.CGImageRelease(image);
        var keys: [2]n.Ref = undefined;
        var values: [2]n.Ref = undefined;
        var count: usize = 0;
        if (self.quality) |quality| {
            keys[count] = n.kCGImageDestinationLossyCompressionQuality;
            values[count] = quality;
            count += 1;
        }
        var timing_props: ?n.Dictionary = null;
        defer if (timing_props) |props| n.CFRelease(props);
        if (self.timing) |key| {
            if (delay.nanoseconds < 0 or
                (self.format.eql(ImageFormat.GIF) and delay.nanoseconds > std.math.maxInt(u16) * 10 * std.time.ns_per_ms))
                return error.InvalidFrameDuration;
            const seconds = try n.number(@as(f64, @floatFromInt(delay.nanoseconds)) / std.time.ns_per_s);
            defer n.CFRelease(seconds);
            timing_props = try n.dictionary(&.{n.kCGImagePropertyGIFDelayTime}, &.{seconds});
            keys[count] = key;
            values[count] = timing_props.?;
            count += 1;
        }
        const properties = if (count != 0) try n.dictionary(keys[0..count], values[0..count]) else null;
        defer if (properties) |props| n.CFRelease(props);
        n.CGImageDestinationAddImage(self.destination, image, properties);
    }

    fn finish(self: *const Encoder, allocator: Allocator) !Image {
        if (!n.CGImageDestinationFinalize(self.destination)) return error.ImageEncodingFailed;
        if (self.gif_loops) |loops| try @import("gif.zig").setLoopCount(self.data, loops);
        const len = n.CFDataGetLength(self.data);
        if (len <= 0) return error.ImageEncodingFailed;
        const bytes = n.CFDataGetBytePtr(self.data) orelse return error.ImageEncodingFailed;
        return Image.fromBytes(allocator, self.format, bytes[0..@intCast(len)]);
    }
};

/// Encode a borrowed bitmap into an owned GPUI clipboard image.
pub fn encodeBgra(allocator: Allocator, bitmap: *const assets.BgraImage, format: ImageFormat, options: EncodeOptions) !Image {
    const pool = n.objc_autoreleasePoolPush();
    defer n.objc_autoreleasePoolPop(pool);
    var encoder = try Encoder.init(allocator, format, 1, options);
    defer encoder.deinit();
    const extent = bitmap.size();
    try encoder.add(extent.width.value, extent.height.value, bitmap.asBytes(), .zero);
    return encoder.finish(allocator);
}

/// Encode one selected frame, for a poster image or a static clipboard flavor.
pub fn encodeFrame(allocator: Allocator, image: *const assets.RenderImage, index: usize, format: ImageFormat, options: EncodeOptions) !Image {
    const bytes = image.asBytes(index) orelse return error.InvalidFrameIndex;
    const pool = n.objc_autoreleasePoolPush();
    defer n.objc_autoreleasePoolPop(pool);
    var encoder = try Encoder.init(allocator, format, 1, options);
    defer encoder.deinit();
    const extent = image.size(index);
    try encoder.add(extent.width.value, extent.height.value, bytes, .zero);
    return encoder.finish(allocator);
}

/// Encode all frames. Multi-frame output requires a timed destination or
/// multipage TIFF. A still-only destination fails without dropping frames.
pub fn encode(allocator: Allocator, image: *const assets.RenderImage, format: ImageFormat, options: EncodeOptions) !Image {
    const pool = n.objc_autoreleasePoolPush();
    defer n.objc_autoreleasePoolPop(pool);
    var encoder = try Encoder.init(allocator, format, image.frameCount(), options);
    defer encoder.deinit();
    for (0..image.frameCount()) |index| {
        const extent = image.size(index);
        if (encoder.timing != null and !extent.eql(image.size(0))) return error.InconsistentFrameSize;
        try encoder.add(extent.width.value, extent.height.value, image.asBytes(index).?, image.frameDuration(index));
    }
    return encoder.finish(allocator);
}
