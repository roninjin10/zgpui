//! Portable GPUI image adapter. Zig implementation of assets/image_adapter.rs
//! and assets/image.rs at zed-industries/gpui 8033604e6b36 (Apache-2.0).
//!
//! Install with initImageDecoder(allocator) in image_loader.Services.
//! Without registration assets.DefaultImageDecoder keeps the no-image
//! behavior. No decoder opens files or resolves a URL. The allocator must
//! outlive image handles and support concurrent use by loader threads.
//!
//! PNG (including the APNG default frame), JPEG, WebP, GIF, BMP, ICO,
//! TGA and Netpbm use the offline Zig codecs in vendor/svg. DDS, QOI,
//! farbfeld, TIFF, Radiance and OpenEXR use image_codec/. As in GPUI,
//! TGA needs a declared type, GIF and animated WebP keep their frames,
//! and the default feature set includes neither PCX nor an AVIF reader.
//! See image_codec/README.md for encoding support and format limits.

const std = @import("std");
const assets = @import("assets.zig");
const types = @import("image_codec/types.zig");
const backend = @import("image_codec/backend.zig");
const enc = @import("image_codec/encode.zig");
const Allocator = std.mem.Allocator;
const Limits = assets.ImageDecodeLimits;
const Image = assets.Image;
const ImageFormat = assets.ImageFormat;
const RenderImage = assets.RenderImage;

pub const EncodeOptions = enc.EncodeOptions;
pub const canEncode = enc.canEncode;
pub const encode = enc.encode;
pub const encodeBgra = enc.encodeBgra;
pub const encodeFrame = enc.encodeFrame;
pub const guessFormat = types.guessFormat;
pub const QOI = types.QOI;
pub const DDS = types.DDS;
pub const HDR = types.HDR;
pub const EXR = types.EXR;
pub const FARBFELD = types.FARBFELD;
pub const TGA = types.TGA;

pub fn initImageDecoder(allocator: Allocator) !assets.ImageDecoder {
    return .initOwned(allocator, ImageCodec.init(allocator));
}

/// Portable equivalent of windows_services.wic.convertToPng. Sniff a
/// clipboard representation, then return frame zero on its logical canvas.
/// The caller owns the returned byte slice.
pub fn convertToPng(a: Allocator, bytes: []const u8, limits: Limits) ![]u8 {
    if (bytes.len == 0 or bytes.len > limits.max_image_bytes or bytes.len > std.math.maxInt(u32)) return error.InvalidImageLength;
    var image = try ImageCodec.init(a).decode(bytes, null, limits) orelse return error.UnsupportedImageFormat;
    defer image.deinit();
    return enc.pngBytes(a, &image);
}

/// Stateless apart from the allocator used for returned images.
pub const ImageCodec = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) ImageCodec {
        return .{ .allocator = allocator };
    }

    pub fn formats(_: *const ImageCodec) []const ImageFormat {
        return &types.formats;
    }

    pub fn extensions(_: *const ImageCodec) []const []const u8 {
        return &types.extensions;
    }

    /// A null result allows SVG fallback for unrecognized data. A declared
    /// MIME type selects its decoder even if the data has a different magic.
    /// A malformed input in a recognized format always returns an error.
    pub fn decode(self: *const ImageCodec, bytes: []const u8, declared: ?*const ImageFormat, limits: Limits) !?RenderImage {
        const format = if (declared) |d| types.identify(d.*) orelse return null else types.sniff(bytes) orelse return null;
        if (bytes.len == 0) return error.InvalidImageData;
        if (declared != null and format != .tga) {
            if (types.sniff(bytes)) |sniffed| if (sniffed != format) return error.ImageFormatMismatch;
        }
        return decodeDeclared(self.allocator, bytes, format, limits) catch |err| switch (err) {
            error.InvalidData, error.UnknownFormat, error.EndOfStream, error.ReadFailed => error.InvalidImageData,
            error.Unsupported => error.UnsupportedImageFormat,
            else => err,
        };
    }

    fn decodeDeclared(a: Allocator, bytes: []const u8, format: types.Format, limits: Limits) !?RenderImage {
        var frame: assets.ImageFrame = .{
            .image = switch (format) {
                .dds => try @import("image_codec/dds.zig").decode(a, bytes, limits),
                .qoi, .farbfeld => try @import("image_codec/lossless.zig").decode(a, bytes, limits, format),
                .hdr => try @import("image_codec/hdr.zig").decode(a, bytes, limits),
                .tiff => try @import("image_codec/tiff.zig").decode(a, bytes, limits),
                .exr => try @import("image_codec/exr.zig").decode(a, bytes, limits),
                else => return try backend.decode(a, bytes, format, limits),
            },
            .delay = .zero,
        };
        errdefer frame.deinit();
        return try RenderImage.fromFrames(a, &.{frame});
    }

    /// Preserve identical encodings byte-for-byte. Conversion for the
    /// clipboard exports the primary frame without source file metadata.
    pub fn convertClipboardImage(self: *const ImageCodec, input: *const Image, target: ImageFormat, limits: Limits) !Image {
        if (input.formatRef().eql(target)) return input.clone();
        var decoded = try self.decode(input.bytes(), input.formatRef(), limits) orelse return error.UnsupportedImageFormat;
        defer decoded.deinit();
        return encodeFrame(self.allocator, &decoded, 0, target, .{});
    }
};

/// Take an owned RGBA8 allocation. Exchange red and blue in place and
/// trim any trailing capacity. Preserve the caller's allocation on failure.
pub fn fromRgba(a: Allocator, width: u32, height: u32, data: []u8) !assets.BgraImage {
    const count = try (Limits{ .max_image_bytes = std.math.maxInt(usize) }).checkImage(width, height, 0);
    if (data.len < count) return error.InvalidBgraBuffer;
    var image = try assets.BgraImage.fromBgra(a, width, height, data[0..count]);
    if (count != data.len) image.data = try a.realloc(data, count);
    for (std.mem.bytesAsSlice([4]u8, image.data)) |*p| std.mem.swap(u8, &p[0], &p[2]);
    return image;
}

pub fn frameFromRgba(a: Allocator, width: u32, height: u32, data: []u8, delay: std.Io.Duration) !assets.ImageFrame {
    if (delay.nanoseconds < 0) return error.InvalidFrameDuration;
    return .{ .image = try fromRgba(a, width, height, data), .delay = delay };
}

pub const LegacyFrame = struct {
    width: u32,
    height: u32,
    bgra: []const u8,
    delay: std.Io.Duration = .zero,
};

/// Copy borrowed, already-BGRA frames. Legacy buffers can have extra
/// capacity. Skip empty frames and retain exactly the visible pixels.
pub fn fromLegacyFrames(a: Allocator, frames: []const LegacyFrame) !RenderImage {
    var result: types.Frames = .{ .allocator = a };
    defer result.deinit();
    for (frames) |frame| {
        if (frame.width == 0 or frame.height == 0) continue;
        const count = try (Limits{ .max_image_bytes = std.math.maxInt(usize) }).checkImage(frame.width, frame.height, 0);
        if (frame.bgra.len < count) return error.InvalidBgraBuffer;
        const bytes = try a.dupe(u8, frame.bgra[0..count]);
        errdefer a.free(bytes);
        try result.append(try .fromBgra(a, frame.width, frame.height, bytes, frame.delay));
    }
    return result.finish();
}

test {
    _ = @import("image_codec/tests.zig");
    _ = @import("image_codec/tiff.zig");
    _ = @import("image_codec/exr.zig");
}
