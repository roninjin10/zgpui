//! Apple raster images and pasteboard representations. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/assets.rs, assets/image.rs, assets/image_adapter.rs,
//! image_format.rs and crates/gpui_platform_macos/src/pasteboard.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Link libc, objc, CoreFoundation, CoreGraphics, ImageIO and UniformTypeIdentifiers
//! on macOS 11+ and iOS 14+. No UI thread, file, URL or pasteboard access.
//! Use initImageDecoder for a shared assets.ImageDecoder, or AppleImageDecoder.open
//! for random frame access and loop metadata. Allocators must outlive returned
//! handles and support the threads using and releasing them.

const std = @import("std");
const assets = @import("assets.zig");
const types = @import("apple_image/types.zig");
const n = @import("apple_image/native.zig");
const pixels = @import("apple_image/pixels.zig");
const encoding = @import("apple_image/encode.zig");
const Gif = @import("apple_image/gif.zig").Gif;
const Timeline = @import("apple_image/timing.zig").Timeline;
const Allocator = std.mem.Allocator;
const ImageFormat = assets.ImageFormat;
const Limits = assets.ImageDecodeLimits;
const Duration = std.Io.Duration;

pub const Orientation = pixels.Orientation;
pub const CGImageRef = n.Image;
pub const createCGImage = pixels.createCGImage;
pub const releaseCGImage = n.CGImageRelease;
pub const fromCGImage = pixels.fromCGImage;
pub const imageFormatForType = types.imageFormatForType;
pub const pasteboardTypeForImage = types.pasteboardTypeForImage;
pub const ClipboardRepresentation = types.ClipboardRepresentation;
pub const readClipboardImage = types.readClipboardImage;
pub const EncodeOptions = encoding.EncodeOptions;
pub const canEncode = encoding.canEncode;
pub const encode = encoding.encode;
pub const encodeFrame = encoding.encodeFrame;
pub const encodeBgra = encoding.encodeBgra;

/// Move an Apple decoder into the shared context used by GPUI background tasks.
pub fn initImageDecoder(allocator: Allocator) !assets.ImageDecoder {
    var decoder = try AppleImageDecoder.init(allocator);
    errdefer decoder.deinit();
    return assets.ImageDecoder.initOwned(allocator, decoder);
}

/// Application startup should not have to contact Launch Services for the
/// UTI database. Defer the ImageIO snapshot until a caller actually asks
/// for a format or decodes an image. The first failed attempt is retryable.
pub fn deferredImageDecoder(allocator: Allocator, io: std.Io) !assets.ImageDecoder {
    const state = try allocator.create(DeferredDecoder.State);
    errdefer allocator.destroy(state);
    state.* = .{ .allocator = allocator, .io = io };
    return assets.ImageDecoder.initOwned(allocator, DeferredDecoder{ .state = state });
}

const DeferredDecoder = struct {
    state: *State,

    const State = struct {
        allocator: Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        reader: ?AppleImageDecoder = null,
    };

    fn get(self: *const DeferredDecoder) !*const AppleImageDecoder {
        const state = self.state;
        state.mutex.lockUncancelable(state.io);
        defer state.mutex.unlock(state.io);
        if (state.reader == null) state.reader = try AppleImageDecoder.init(state.allocator);
        return &state.reader.?;
    }

    pub fn formats(self: *const DeferredDecoder) []const ImageFormat {
        return (self.get() catch return &.{}).formats();
    }

    pub fn extensions(self: *const DeferredDecoder) []const []const u8 {
        return (self.get() catch return &.{}).extensions();
    }

    pub fn decode(self: *const DeferredDecoder, bytes: []const u8, declared: ?*const ImageFormat, limits: Limits) !?assets.RenderImage {
        return (try self.get()).decode(bytes, declared, limits);
    }

    pub fn deinit(self: *DeferredDecoder) void {
        if (self.state.reader) |*reader| reader.deinit();
        self.state.allocator.destroy(self.state);
    }
};

/// Immutable, concurrently readable snapshot of the system's raster readers.
pub const AppleImageDecoder = struct {
    catalog: types.Catalog,

    pub fn init(allocator: Allocator) !AppleImageDecoder {
        return .{ .catalog = try .init(allocator) };
    }

    pub fn deinit(self: *AppleImageDecoder) void {
        self.catalog.deinit();
        self.* = undefined;
    }

    /// Borrow formats in GPUI preference order until decoder release.
    pub fn formats(self: *const AppleImageDecoder) []const ImageFormat {
        return self.catalog.formats.items;
    }

    /// Borrow the installed readers' suffixes, without dots or vector formats.
    pub fn extensions(self: *const AppleImageDecoder) []const []const u8 {
        return self.catalog.suffixes;
    }

    /// Supply a clipboard declaration or null for content detection. Unsupported
    /// input returns null, allowing the SVG renderer to try the same bytes.
    pub fn decode(self: *const AppleImageDecoder, bytes: []const u8, declared: ?*const ImageFormat, limits: Limits) !?assets.RenderImage {
        var source = try self.open(bytes, declared, limits) orelse return null;
        defer source.deinit();
        return try source.render();
    }

    /// Convert the primary frame to TIFF, PNG or another system clipboard
    /// representation. Matching formats retain the original bytes losslessly.
    pub fn convertClipboardImage(self: *const AppleImageDecoder, input: *const assets.Image, target: ImageFormat, limits: Limits) !assets.Image {
        if (input.formatRef().eql(target)) return input.clone();
        var source = try self.open(input.bytes(), input.formatRef(), limits) orelse return error.UnsupportedImageFormat;
        defer source.deinit();
        var frame = try source.decodeFrame(source.primary_index);
        defer frame.deinit();
        return encodeBgra(self.catalog.allocator, &frame.image, target, .{});
    }

    /// Copy the encoded bytes into an independent source. Neither the caller's
    /// buffer nor this decoder needs to outlive the returned source.
    pub fn open(self: *const AppleImageDecoder, bytes: []const u8, declared: ?*const ImageFormat, limits: Limits) !?ImageSource {
        const pool = n.objc_autoreleasePoolPush();
        defer n.objc_autoreleasePoolPop(pool);
        const hint = if (declared) |format| blk: {
            if (format.eql(ImageFormat.SVG)) return null;
            break :blk self.catalog.identifier(format.*) orelse return null;
        } else null;
        if (bytes.len == 0) return if (hint != null) error.InvalidImageData else null;
        if (bytes.len > std.math.maxInt(isize)) return error.ImageTooLarge;

        const magic = signature(bytes);
        if (magic) |format| {
            const guessed = self.catalog.identifier(format) orelse return null;
            // MPO and JPEG share the same signature. Let the system resolve
            // that container before validating the supplied identifier.
            if (hint) |expected| if (!format.eql(ImageFormat.JPEG) and !matchesHint(expected, guessed)) return error.ImageFormatMismatch;
            if (format.eql(ImageFormat.PNM)) try checkNetpbm(bytes, limits);
        }
        var transferred = false;
        var timeline = if (magic != null and (magic.?.eql(ImageFormat.PNG) or magic.?.eql(ImageFormat.WEBP)))
            try Timeline.read(self.catalog.allocator, bytes, magic.?.eql(ImageFormat.WEBP), limits)
        else
            Timeline{};
        defer if (!transferred) timeline.deinit(self.catalog.allocator);
        const data = try sourceData(bytes, timeline.background);
        defer if (!transferred) n.CFRelease(data);
        const options = if (hint) |id|
            try n.dictionary(&.{ n.kCGImageSourceShouldCache, n.kCGImageSourceTypeIdentifierHint }, &.{ n.kCFBooleanFalse, id })
        else
            try n.dictionary(&.{n.kCGImageSourceShouldCache}, &.{n.kCFBooleanFalse});
        defer if (!transferred) n.CFRelease(options);

        var gif = if (magic != null and magic.?.eql(ImageFormat.GIF))
            try Gif.init(self.catalog.allocator, (n.CFDataGetBytePtr(data) orelse return error.InvalidImageData)[0..bytes.len], limits)
        else
            null;
        defer if (!transferred) {
            if (gif) |*index| index.deinit();
        };

        // Several camera RAW formats also begin with a TIFF signature. Let
        // ImageIO resolve the actual container before checking a declaration.
        const recognized = magic != null or hint != null or std.mem.startsWith(u8, bytes, "II*\x00") or
            std.mem.startsWith(u8, bytes, "MM\x00*") or std.mem.startsWith(u8, bytes, "DDS ");
        const source = n.CGImageSourceCreateWithData(data, options) orelse return if (recognized) error.InvalidImageData else null;
        defer if (!transferred) n.CFRelease(source);
        const id = n.CGImageSourceGetType(source) orelse return if (recognized) error.InvalidImageData else null;
        var buf: [512]u8 = undefined;
        const uti = n.toUtf8(id, &buf) orelse return error.InvalidImageData;
        if (types.isVector(uti)) return null;
        if (hint) |expected| if (!matchesHint(expected, id)) return error.ImageFormatMismatch;

        const count = if (gif) |index| index.frames.items.len else n.CGImageSourceGetCount(source);
        if (count == 0) return error.InvalidImageData;
        const primary = if (gif == null) n.CGImageSourceGetPrimaryImageIndex(source) else 0;
        if (primary >= count) return error.InvalidImageData;

        var result = ImageSource{
            .allocator = self.catalog.allocator,
            .source = source,
            .data = data,
            .options = options,
            .limits = limits,
            .gif = gif,
            .timeline = timeline,
            .frame_count = count,
            .primary_index = primary,
        };
        if (gif) |index| {
            result.animated = true;
            result.loop_count = index.loop_count;
        } else {
            try result.readAnimationInfo(uti);
        }
        transferred = true;
        return result;
    }
};

/// Dimensions are the encoded pixel dimensions, before EXIF orientation.
pub const FrameInfo = struct {
    width: u32,
    height: u32,
    orientation: Orientation = .up,
    delay: Duration = .zero,
};

/// One owned container. Use serially. Indexed access includes untimed pages,
/// resolutions and HEIF collections. Only timed sequences play as animations.
pub const ImageSource = struct {
    allocator: Allocator,
    source: n.Source,
    data: n.Data,
    options: n.Dictionary,
    limits: Limits,
    gif: ?Gif,
    timeline: Timeline = .{},
    timing_key: ?n.String = null,
    frame_count: usize,
    primary_index: usize,
    animated: bool = false,
    /// Encoded loop value. Null means absent, zero means infinite. GIF counts
    /// repeats after the first play. Other formats use their native play count.
    loop_count: ?u32 = null,

    pub fn deinit(self: *ImageSource) void {
        if (self.gif) |*gif| gif.deinit();
        self.timeline.deinit(self.allocator);
        if (self.timing_key) |key| n.CFRelease(key);
        n.CFRelease(self.source);
        n.CFRelease(self.options);
        n.CFRelease(self.data);
        self.* = undefined;
    }

    /// Return an independently owned format when the UTI has an image MIME type.
    pub fn format(self: *const ImageSource) !?ImageFormat {
        var buf: [512]u8 = undefined;
        const id = n.CGImageSourceGetType(self.source) orelse return null;
        return imageFormatForType(self.allocator, n.toUtf8(id, &buf) orelse return null);
    }

    fn readAnimationInfo(self: *ImageSource, uti: []const u8) !void {
        // AVIS appeared later than our minimum SDK. Using its dictionary name
        // avoids a strong reference to a symbol absent on older OS versions.
        const key = if (std.mem.eql(u8, uti, "public.avis") or std.mem.eql(u8, uti, "public.avif"))
            try n.string("{AVIS}")
        else if (std.mem.eql(u8, uti, "public.png"))
            retainString(n.kCGImagePropertyPNGDictionary)
        else if (std.mem.eql(u8, uti, "org.webmproject.webp"))
            retainString(n.kCGImagePropertyWebPDictionary)
        else if (std.mem.eql(u8, uti, "public.heics") or std.mem.eql(u8, uti, "public.heifs") or
            std.mem.eql(u8, uti, "public.heic") or std.mem.eql(u8, uti, "public.heif"))
            retainString(n.kCGImagePropertyHEICSDictionary)
        else
            return;
        errdefer n.CFRelease(key);
        self.timing_key = key;
        const webp = key == n.kCGImagePropertyWebPDictionary;
        const has_chunks = webp or key == n.kCGImagePropertyPNGDictionary;
        self.animated = self.frame_count > 1 and (has_chunks or std.mem.eql(u8, uti, "public.avis") or
            std.mem.eql(u8, uti, "public.heics") or std.mem.eql(u8, uti, "public.heifs"));
        if (has_chunks) {
            self.loop_count = self.timeline.loop_count;
            self.animated = self.animated or self.loop_count != null or self.timeline.delays.items.len != 0;
            if (!self.animated) return;
        }
        const props = n.CGImageSourceCopyProperties(self.source, self.options) orelse return;
        defer n.CFRelease(props);
        const timing = n.getDict(props, key) orelse return;
        self.animated = self.animated or self.frame_count > 1;
        // The GIF, APNG, WebP, HEICS and AVIS dictionaries share these keys.
        if (!has_chunks) {
            if (n.getNumber(i64, timing, n.kCGImagePropertyGIFLoopCount)) |loops| {
                self.loop_count = std.math.cast(u32, loops);
                self.animated = true;
            }
        }
        if (self.animated) {
            const w = n.getNumber(i64, timing, n.kCGImagePropertyGIFCanvasPixelWidth);
            const h = n.getNumber(i64, timing, n.kCGImagePropertyGIFCanvasPixelHeight);
            if (w != null and h != null) _ = try self.limits.checkFrame(try dimension(w.?), try dimension(h.?), 0);
        }
    }

    /// Check both decoder samples and the BGRA target before allocating pixels.
    pub fn frameInfo(self: *const ImageSource, index: usize) !FrameInfo {
        if (index >= self.frame_count) return error.InvalidFrameIndex;
        if (self.gif) |*gif| return .{ .width = gif.width, .height = gif.height, .delay = gif.delay(index) };
        const props = n.CGImageSourceCopyPropertiesAtIndex(self.source, index, self.options) orelse return error.InvalidImageData;
        defer n.CFRelease(props);
        const width = try dimension(n.getNumber(i64, props, n.kCGImagePropertyPixelWidth) orelse return error.InvalidImageData);
        const height = try dimension(n.getNumber(i64, props, n.kCGImagePropertyPixelHeight) orelse return error.InvalidImageData);
        _ = try pixels.check(self.limits, self.animated, width, height, try sampleBytes(props, width, height));
        const orientation = n.getNumber(i64, props, n.kCGImagePropertyOrientation) orelse 1;
        const timing = if (self.timing_key) |key| n.getDict(props, key) else null;
        return .{
            .width = width,
            .height = height,
            .orientation = if (orientation >= 1 and orientation <= 8) @fromBackingInt(@intCast(orientation)) else .up,
            .delay = if (self.timeline.delays.items.len == self.frame_count)
                self.timeline.delays.items[index]
            else if (self.animated) frameDelay(timing) else .zero,
        };
    }

    fn decodeNext(self: *const ImageSource, index: usize, canvas: ?[]u8) !assets.ImageFrame {
        const pool = n.objc_autoreleasePoolPush();
        defer n.objc_autoreleasePoolPop(pool);
        if (self.gif) |*gif| return gif.compose(index, canvas.?, self.options, self.limits);
        const info = try self.frameInfo(index);
        const image = n.CGImageSourceCreateImageAtIndex(self.source, index, self.options) orelse return error.InvalidImageData;
        defer n.CGImageRelease(image);
        var bitmap = try fromCGImage(self.allocator, image, info.orientation, self.limits, self.animated);
        errdefer bitmap.deinit();
        if (n.CGImageSourceGetStatusAtIndex(self.source, index) != 0) return error.InvalidImageData;
        return .{ .image = bitmap, .delay = info.delay };
    }

    /// Decode an independent, fully composited frame or page. For sequential
    /// GIF playback use render() to avoid replaying earlier disposal operations.
    pub fn decodeFrame(self: *const ImageSource, index: usize) !assets.ImageFrame {
        if (index >= self.frame_count) return error.InvalidFrameIndex;
        const gif = if (self.gif) |*gif| gif else return self.decodeNext(index, null);
        const canvas = try gif.newCanvas(self.limits);
        defer self.allocator.free(canvas);
        for (0..index) |i| {
            var previous = self.decodeNext(i, canvas) catch |err| switch (err) {
                error.InvalidImageData => continue,
                else => return err,
            };
            previous.deinit();
        }
        return self.decodeNext(index, canvas);
    }

    /// Move all playable frames into an owned render image. As in GPUI,
    /// individual corrupt animation frames may be skipped. A limit failure
    /// aborts the entire decode, as does failure to decode any frame.
    pub fn render(self: *const ImageSource) !assets.RenderImage {
        if (!self.animated) {
            var frame = try self.decodeFrame(self.primary_index);
            errdefer frame.deinit();
            return assets.RenderImage.fromFrames(self.allocator, &.{frame});
        }
        const canvas = if (self.gif) |*gif| try gif.newCanvas(self.limits) else null;
        defer if (canvas) |buffer| self.allocator.free(buffer);
        var frames: std.ArrayList(assets.ImageFrame) = .empty;
        defer frames.deinit(self.allocator);
        errdefer for (frames.items) |*frame| frame.deinit();
        for (0..self.frame_count) |index| {
            var frame = self.decodeNext(index, canvas) catch |err| switch (err) {
                error.InvalidImageData => continue,
                else => return err,
            };
            errdefer frame.deinit();
            try frames.append(self.allocator, frame);
        }
        if (frames.items.len == 0) return error.InvalidImageData;
        const owned = try frames.toOwnedSlice(self.allocator);
        errdefer {
            for (owned) |*frame| frame.deinit();
            self.allocator.free(owned);
        }
        return assets.RenderImage.fromOwnedFrames(self.allocator, owned);
    }
};

fn sourceData(bytes: []const u8, webp_background: ?usize) !n.Data {
    if (webp_background) |i| {
        // Match GPUI's transparent WebP canvas. Never mutate the caller's
        // clipboard data or the original encoded Image used as a cache key.
        const data = n.CFDataCreateMutable(null, @intCast(bytes.len)) orelse return error.OutOfMemory;
        n.CFDataAppendBytes(data, bytes.ptr, @intCast(i));
        n.CFDataAppendBytes(data, "\x00\x00\x00\x00", 4);
        n.CFDataAppendBytes(data, bytes[i + 4 ..].ptr, @intCast(bytes.len - i - 4));
        return data;
    }
    return n.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse error.OutOfMemory;
}

fn retainString(key: n.String) n.String {
    _ = n.CFRetain(key);
    return key;
}

fn dimension(value: i64) !u32 {
    if (value <= 0) return error.InvalidImageDimensions;
    return std.math.cast(u32, value) orelse error.ImageTooLarge;
}

fn sampleBytes(props: n.Dictionary, w: u32, h: u32) !u64 {
    const depth = n.getNumber(i64, props, n.kCGImagePropertyDepth) orelse 8;
    if (depth <= 0 or depth > 64) return error.InvalidImageData;
    const color_model = n.CFDictionaryGetValue(props, n.kCGImagePropertyColorModel);
    var channels: u64 = 3;
    if (color_model) |model| {
        if (n.CFEqual(model, n.kCGImagePropertyColorModelGray) != 0) channels = 1;
        if (n.CFEqual(model, n.kCGImagePropertyColorModelCMYK) != 0) channels = 4;
    }
    if (n.CFDictionaryGetValue(props, n.kCGImagePropertyHasAlpha) == n.kCFBooleanTrue) channels += 1;
    const row = (@as(u64, w) * channels * @as(u64, @intCast(depth)) + 7) / 8;
    return std.math.mul(u64, row, h) catch error.ImageTooLarge;
}

fn frameDelay(timing: ?n.Dictionary) Duration {
    for ([_]n.String{ n.kCGImagePropertyGIFUnclampedDelayTime, n.kCGImagePropertyGIFDelayTime }) |key| {
        const seconds = n.getNumber(f64, timing, key) orelse continue;
        const ns = @round(seconds * std.time.ns_per_s);
        if (seconds >= 0 and ns < 0x1p95) return .fromNanoseconds(@intFromFloat(ns));
    }
    return .zero;
}

fn matchesHint(hint: n.String, actual: n.String) bool {
    if (n.CFEqual(hint, actual) != 0) return true;
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    const expected = n.toUtf8(hint, &a) orelse return false;
    const detected = n.toUtf8(actual, &b) orelse return false;
    if (std.mem.eql(u8, expected, "public.avif")) return std.mem.eql(u8, detected, "public.avis");
    if (std.mem.eql(u8, expected, "public.heic")) return std.mem.eql(u8, detected, "public.heics");
    if (std.mem.eql(u8, expected, "public.heif")) return std.mem.eql(u8, detected, "public.heifs") or
        std.mem.eql(u8, detected, "public.heic") or std.mem.eql(u8, detected, "public.heics");
    return false;
}

// ImageIO can return an untyped source for even a complete signature if the
// rest of its header is missing. Do not send recognized damage to the SVG path.
fn signature(bytes: []const u8) ?ImageFormat {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return ImageFormat.PNG;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return ImageFormat.JPEG;
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return ImageFormat.GIF;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return ImageFormat.WEBP;
    if (std.mem.startsWith(u8, bytes, "BM")) return ImageFormat.BMP;
    if (std.mem.startsWith(u8, bytes, "\x00\x00\x01\x00")) return ImageFormat.ICO;
    if (bytes.len >= 3 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '6' and std.ascii.isWhitespace(bytes[2])) return ImageFormat.PNM;
    return null;
}

// For truncated PNM files ImageIO can omit dimensions altogether. GPUI
// checks the header limit before reporting a missing payload.
fn checkNetpbm(bytes: []const u8, limits: Limits) !void {
    var i: usize = 2;
    var dimensions: [2]u32 = undefined;
    for (&dimensions) |*value| {
        while (i < bytes.len) {
            if (bytes[i] == '#') {
                while (i < bytes.len and bytes[i] != '\n' and bytes[i] != '\r') i += 1;
            } else if (std.ascii.isWhitespace(bytes[i])) {
                i += 1;
            } else break;
        }
        const start = i;
        while (i < bytes.len and std.ascii.isDigit(bytes[i])) i += 1;
        if (start == i) return error.InvalidImageData;
        value.* = std.fmt.parseInt(u32, bytes[start..i], 10) catch return error.ImageTooLarge;
    }
    _ = try limits.checkImage(dimensions[0], dimensions[1], 0);
}

const testing = std.testing;
const fixtures = @import("apple_image/fixtures.zig");

const test_allocator = testing.allocator;

fn supports(decoder: *const AppleImageDecoder, format: ImageFormat) bool {
    for (decoder.formats()) |item| if (item.eql(format)) return true;
    return false;
}

fn hasExtension(decoder: *const AppleImageDecoder, ext: []const u8) bool {
    for (decoder.extensions()) |item| if (std.mem.eql(u8, item, ext)) return true;
    return false;
}

test "Apple shared decoder capabilities and clipboard declarations" {
    var provider = try initImageDecoder(test_allocator);
    var decoder = provider.clone();
    defer decoder.deinit();
    provider.deinit();
    try testing.expect(decoder.formats()[0].eql(ImageFormat.PNG));
    try testing.expect(decoder.formats()[1].eql(ImageFormat.JPEG));
    for (decoder.formats(), 0..) |item, i| {
        try testing.expect(!item.eql(ImageFormat.SVG));
        for (decoder.formats()[0..i]) |other| try testing.expect(!other.eql(item));
    }
    for (decoder.extensions(), 0..) |ext, i| {
        try testing.expect(ext.len != 0 and ext[0] != '.');
        try testing.expect(!std.mem.eql(u8, "svg", ext) and !std.mem.eql(u8, "tga", ext));
        for (decoder.extensions()[0..i]) |other| try testing.expect(!std.ascii.eqlIgnoreCase(ext, other));
    }
    var unknown = (try ImageFormat.init(test_allocator, "image/x-zgpui-private")).?;
    defer unknown.deinit();
    for ([_][]const u8{ "", "not an image", "<svg/>", "<?xml version=\"1.0\"?><svg/>" }) |bytes|
        try testing.expect(try decoder.decode(bytes, null, .{}) == null);
    for ([_]ImageFormat{ ImageFormat.SVG, unknown }) |format|
        try testing.expect(try decoder.decode(fixtures.gif, &format, .{}) == null);
    try testing.expectError(error.ImageFormatMismatch, decoder.decode(fixtures.gif, &ImageFormat.PNG, .{}));
    try testing.expectError(error.InvalidImageData, decoder.decode("", &ImageFormat.PNG, .{}));
    try testing.expectError(error.InvalidImageData, decoder.decode("damaged", &ImageFormat.JPEG, .{}));
    for ([_][]const u8{ "GIF89a", "\x89PNG\r\n\x1a\n", "II*\x00", "MM\x00*", "\xff\xd8\xff", "RIFF....WEBP" }) |bytes|
        try testing.expectError(error.InvalidImageData, decoder.decode(bytes, null, .{}));
}

test "Apple original GPUI JPEG orientation and grayscale still byte boundary" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    for ([_]?*const ImageFormat{ null, &ImageFormat.JPEG }) |hint| {
        var image = (try decoder.decode(&fixtures.jpeg, hint, .{ .max_image_bytes = 2048, .max_frame_bytes = 0 })).?;
        defer image.deinit();
        try testing.expectEqual(1, image.frameCount());
        try testing.expectEqual(16, image.size(0).width.value);
        try testing.expectEqual(32, image.size(0).height.value);
        try testing.expectEqual(Duration.zero, image.frameDuration(0));
        const bytes = image.asBytes(0).?;
        try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, bytes[0..4]);
        try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, bytes[bytes.len - 4 ..]);
        try testing.expectError(error.ImageTooLarge, decoder.decode(&fixtures.jpeg, hint, .{ .max_image_bytes = 2047 }));
    }
}

test "Apple WebP animation, raw timing, frame and canvas limits" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    try testing.expectEqual(supports(&decoder, ImageFormat.WEBP), hasExtension(&decoder, "webp"));
    if (!supports(&decoder, ImageFormat.WEBP)) {
        try testing.expect(try decoder.decode(&fixtures.webp, null, .{}) == null);
        return;
    }
    for ([_]?*const ImageFormat{ null, &ImageFormat.WEBP }) |hint| {
        var source = (try decoder.open(&fixtures.webp, hint, .{ .max_image_bytes = 0, .max_frame_bytes = 4 })).?;
        defer source.deinit();
        try testing.expect(source.animated);
        try testing.expectEqual(0, source.loop_count.?);
        try testing.expectEqual(2, source.frame_count);
        var image = try source.render();
        defer image.deinit();
        const first = image.asBytes(0).?;
        const second = image.asBytes(1).?;
        try testing.expect(first[2] > first[0] and second[0] > second[2]);
        for (0..2) |i| try testing.expectEqual(Duration.fromMilliseconds(100), image.frameDuration(i));
        try testing.expectError(error.ImageTooLarge, decoder.decode(&fixtures.webp, hint, .{ .max_frame_bytes = 3 }));
    }
    // The first VP8 chunk alone forms a valid, non-animated WebP.
    const still = "RIFF\x3c\x00\x00\x00WEBP" ++ fixtures.webp[68..124].*;
    var image = (try decoder.decode(still, null, .{ .max_image_bytes = 4, .max_frame_bytes = 0 })).?;
    defer image.deinit();
    try testing.expectEqual(1, image.frameCount());
    try testing.expectError(error.ImageTooLarge, decoder.decode(still, null, .{ .max_image_bytes = 3 }));
}

test "Apple GIF frames retain input independently, preserve sub-20 ms delay and expose encoded loops" {
    var bytes = fixtures.gif.*;
    var source = blk: {
        var decoder = try AppleImageDecoder.init(test_allocator);
        defer decoder.deinit();
        break :blk (try decoder.open(&bytes, &ImageFormat.GIF, .{ .max_frame_bytes = 4, .max_image_bytes = 0 })).?;
    };
    defer source.deinit();
    @memset(&bytes, 0);
    try testing.expectEqual(7, source.loop_count.?);
    try testing.expectEqual(2, source.frame_count);
    try testing.expectEqual(Duration.fromMilliseconds(10), (try source.frameInfo(0)).delay);
    try testing.expectEqual(Duration.fromMilliseconds(130), (try source.frameInfo(1)).delay);
    try testing.expectError(error.InvalidFrameIndex, source.frameInfo(2));
    try testing.expectError(error.InvalidFrameIndex, source.decodeFrame(std.math.maxInt(usize)));
    var actual = (try source.format()).?;
    defer actual.deinit();
    try testing.expect(actual.eql(ImageFormat.GIF));
    var image = try source.render();
    defer image.deinit();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, image.asBytes(0).?);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, image.asBytes(1).?);
}

test "Apple GIF partial rectangles, clipping, transparent background and disposal" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    var small = fixtures.single_gif.*;
    small[6] = 2;
    small[8] = 2;
    small[20] = 1;
    small[22] = 1;
    var image = (try decoder.decode(&small, null, .{ .max_image_bytes = 0, .max_frame_bytes = 16 })).?;
    defer image.deinit();
    try testing.expectEqualSlices(u8, &(@as([15]u8, @splat(0)) ++ [_]u8{255}), image.asBytes(0).?);
    try testing.expectEqual(Duration.zero, image.frameDuration(0));
    try testing.expectError(error.ImageTooLarge, decoder.decode(&small, null, .{ .max_frame_bytes = 15 }));
    try testing.expectError(error.ImageTooLarge, decoder.decode(fixtures.single_gif, null, .{ .max_frame_bytes = 3 }));
    small[6] = 0;
    try testing.expectError(error.InvalidImageDimensions, decoder.decode(&small, null, .{}));
    std.mem.writeInt(u16, small[6..8], 6000, .little);
    std.mem.writeInt(u16, small[8..10], 6000, .little);
    try testing.expectError(error.ImageTooLarge, decoder.decode(&small, null, .{}));

    var multi = fixtures.gif.*;
    multi[6] = 2;
    multi[70] = 1;
    for ([_]u8{ 0, 1, 2, 3 }) |disposal| {
        multi[41] = disposal << 2;
        var source = (try decoder.open(&multi, null, .{})).?;
        defer source.deinit();
        var frame = try source.decodeFrame(1);
        defer frame.deinit();
        const first: [4]u8 = if (disposal < 2) .{ 0, 0, 255, 255 } else @splat(0);
        try testing.expectEqualSlices(u8, &(first ++ [_]u8{ 255, 0, 0, 255 }), frame.asBytes());
    }
    multi[6] = 1;
    multi[74] = 3;
    multi[76] = 3;
    // Even if the first frame fits, reject a later over-limit descriptor
    // before allocating any of its pixels or decoding the damaged stream.
    try testing.expectError(error.ImageTooLarge, decoder.decode(&multi, null, .{ .max_frame_bytes = 35 }));
}

test "Apple Netpbm top-down samples and incomplete oversized headers" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    if (!supports(&decoder, ImageFormat.PNM)) return;
    try testing.expectError(error.ImageTooLarge, decoder.decode("P5\n# dimensions\n12000 12000\n255\n", &ImageFormat.PNM, .{}));
    try testing.expectError(error.InvalidImageData, decoder.decode("P5\n2", null, .{}));
    var decoded = (try decoder.decode(fixtures.ppm, null, .{ .max_image_bytes = 16, .max_frame_bytes = 0 })).?;
    defer decoded.deinit();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 255, 255, 255, 255 }, decoded.asBytes(0).?);
}

test "Apple animation and multipage TIFF destination round trips" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    var image = (try decoder.decode(fixtures.gif, null, .{})).?;
    defer image.deinit();
    for ([_]ImageFormat{ ImageFormat.GIF, ImageFormat.PNG, ImageFormat.TIFF }) |target| {
        if (!try canEncode(test_allocator, target)) continue;
        var encoded = try encode(test_allocator, &image, target, .{ .loop_count = 7 });
        defer encoded.deinit();
        var source = (try decoder.open(encoded.bytes(), &target, .{})).?;
        defer source.deinit();
        try testing.expectEqual(2, source.frame_count);
        try testing.expectEqual(!target.eql(ImageFormat.TIFF), source.animated);
        if (source.animated) {
            try testing.expectEqual(7, source.loop_count.?);
            try testing.expectEqual(Duration.fromMilliseconds(10), (try source.frameInfo(0)).delay);
            try testing.expectEqual(Duration.fromMilliseconds(130), (try source.frameInfo(1)).delay);
        } else {
            try testing.expectEqual(null, source.loop_count);
            var primary = try source.render();
            defer primary.deinit();
            try testing.expectEqual(1, primary.frameCount());
        }
        var frame = try source.decodeFrame(1);
        defer frame.deinit();
        try testing.expectEqualSlices(u8, image.asBytes(1).?, frame.asBytes());
    }
}

// Compare against the unwrapped native reader. On some sandboxed systems
// the AVIF reader is registered, but the AV1 service refuses to supply data.
fn nativeProvidesPixels(bytes: []const u8) !bool {
    const data = n.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer n.CFRelease(data);
    const source = n.CGImageSourceCreateWithData(data, null) orelse return false;
    defer n.CFRelease(source);
    const image = n.CGImageSourceCreateImageAtIndex(source, 0, null) orelse return false;
    defer n.CGImageRelease(image);
    const samples = n.CGDataProviderCopyData(n.CGImageGetDataProvider(image) orelse return false) orelse return false;
    defer n.CFRelease(samples);
    return n.CFDataGetLength(samples) > 0;
}

test "Apple AVIF agrees with native reader and never returns a blank image on provider failure" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    var format = (try ImageFormat.init(test_allocator, "image/avif")).?;
    defer format.deinit();
    const ids = n.CGImageSourceCopyTypeIdentifiers() orelse return error.OutOfMemory;
    defer n.CFRelease(ids);
    const available = types.findIdentifier(ids, "public.avif") != null;
    try testing.expectEqual(available, supports(&decoder, format));
    try testing.expectEqual(available, hasExtension(&decoder, "avif"));
    const readable = available and try nativeProvidesPixels(&fixtures.avif);
    for ([_]?*const ImageFormat{ null, &format }) |hint| {
        if (available and !readable) {
            try testing.expectError(error.InvalidImageData, decoder.decode(&fixtures.avif, hint, .{}));
            continue;
        }
        var decoded = try decoder.decode(&fixtures.avif, hint, .{});
        defer if (decoded) |*image| image.deinit();
        try testing.expectEqual(available, decoded != null);
        if (decoded) |*image| {
            const first = image.asBytes(0).?;
            try testing.expect(first[2] > first[0]);
        }
    }
}

test "Apple pasteboard UTI mappings, registry fallback and reversible private identifiers" {
    var formats = ImageFormat.iter();
    for ([_][]const u8{ "public.png", "public.jpeg", "org.webmproject.webp", "com.compuserve.gif", "public.svg-image", "com.microsoft.bmp", "public.tiff", "com.microsoft.ico", "public.pbm" }) |identifier| {
        const original = formats.next().?;
        const uti = try pasteboardTypeForImage(test_allocator, original);
        defer test_allocator.free(uti);
        try testing.expectEqualStrings(identifier, uti);
        var format = (try imageFormatForType(test_allocator, identifier)).?;
        defer format.deinit();
        try testing.expect(format.eql(original));
    }
    for ([_][]const u8{ "image/heic", "image/x-gpui-test-raster+binary", "image/x-portable-bitmap" }) |mime| {
        var original = (try ImageFormat.init(test_allocator, mime)).?;
        defer original.deinit();
        const uti = try pasteboardTypeForImage(test_allocator, original);
        defer test_allocator.free(uti);
        if (original.mime.eqlStr("image/heic")) try testing.expectEqualStrings("public.heic", uti);
        if (original.mime.eqlStr("image/x-gpui-test-raster+binary"))
            try testing.expectEqualStrings("dev.gpui.image.696d6167652f782d677075692d746573742d7261737465722b62696e617279", uti);
        var format = (try imageFormatForType(test_allocator, uti)).?;
        defer format.deinit();
        try testing.expect(format.eql(original));
    }
    for ([_][]const u8{ "", "public.utf8-plain-text", "public.png\x00", "\xff", "dev.gpui.image.", "dev.gpui.image.1", "dev.gpui.image.zz", "dev.gpui.image.ff", "dev.gpui.image.746578742f706c61696e" }) |invalid|
        try testing.expect(try imageFormatForType(test_allocator, invalid) == null);
}

test "Apple clipboard rankings, empty choices and unlisted types preserve source order" {
    const choices = [_]ClipboardRepresentation{
        .{ .uti = "public.utf8-plain-text", .bytes = "text" },
        .{ .uti = "public.png", .bytes = "" },
        .{ .uti = "public.heic", .bytes = "first" },
        .{ .uti = "public.avif", .bytes = "second" },
        .{ .uti = "public.tiff", .bytes = "tiff" },
        .{ .uti = "public.png", .bytes = "png" },
    };
    try testing.expect(try readClipboardImage(test_allocator, choices[0..2], .{}) == null);
    var unlisted = (try readClipboardImage(test_allocator, choices[0..4], .{})).?;
    defer unlisted.deinit();
    try testing.expectEqualStrings("first", unlisted.bytes());
    var standard = (try readClipboardImage(test_allocator, &choices, .{})).?;
    defer standard.deinit();
    try testing.expectEqualStrings("png", standard.bytes());
    var preferences = try @import("image_format.zig").ClipboardImagePreferences.init(test_allocator, &.{ImageFormat.TIFF});
    defer preferences.deinit();
    var preferred = (try readClipboardImage(test_allocator, &choices, preferences)).?;
    defer preferred.deinit();
    try testing.expectEqualStrings("tiff", preferred.bytes());
}

test "Apple clipboard TIFF conversion and single-frame encoder errors" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    var input = try assets.Image.init(test_allocator, ImageFormat.GIF, fixtures.gif);
    defer input.deinit();
    var retained = try decoder.convertClipboardImage(&input, ImageFormat.GIF, .{ .max_frame_bytes = 0 });
    defer retained.deinit();
    try testing.expectEqual(input.bytes().ptr, retained.bytes().ptr);
    try testing.expectError(error.ImageTooLarge, decoder.convertClipboardImage(&input, ImageFormat.PNG, .{ .max_frame_bytes = 3 }));
    var png = try decoder.convertClipboardImage(&input, ImageFormat.PNG, .{});
    defer png.deinit();
    try testing.expect(std.mem.startsWith(u8, png.bytes(), "\x89PNG"));
    if (try canEncode(test_allocator, ImageFormat.TIFF)) {
        var tiff = try decoder.convertClipboardImage(&png, ImageFormat.TIFF, .{});
        defer tiff.deinit();
        try testing.expect(tiff.formatRef().eql(ImageFormat.TIFF));
        var converted = try decoder.convertClipboardImage(&tiff, ImageFormat.PNG, .{});
        defer converted.deinit();
        var image = (try decoder.decode(converted.bytes(), converted.formatRef(), .{})).?;
        defer image.deinit();
        try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, image.asBytes(0).?);
    }
    var multi = (try decoder.decode(fixtures.gif, null, .{})).?;
    defer multi.deinit();
    var single = try encodeFrame(test_allocator, &multi, 1, ImageFormat.JPEG, .{ .quality = 1 });
    defer single.deinit();
    var jpeg = (try decoder.decode(single.bytes(), &ImageFormat.JPEG, .{})).?;
    defer jpeg.deinit();
    try testing.expect(jpeg.asBytes(0).?[0] > 240);
    try testing.expectError(error.InvalidFrameIndex, encodeFrame(test_allocator, &multi, 2, ImageFormat.PNG, .{}));
    try testing.expectError(error.UnsupportedImageSequence, encode(test_allocator, &multi, ImageFormat.JPEG, .{}));
    try testing.expectError(error.UnsupportedImageFormat, encodeFrame(test_allocator, &multi, 0, ImageFormat.SVG, .{}));
    for ([_]f64{ -1, 1.001, std.math.nan(f64), std.math.inf(f64) }) |quality|
        try testing.expectError(error.InvalidQuality, encodeFrame(test_allocator, &multi, 0, ImageFormat.JPEG, .{ .quality = quality }));
    try testing.expectError(error.InvalidLoopCount, encode(test_allocator, &multi, ImageFormat.GIF, .{ .loop_count = 65536 }));
    var empty = try assets.RenderImage.init(test_allocator, &.{});
    defer empty.deinit();
    try testing.expectError(error.NoImageFrames, encode(test_allocator, &empty, ImageFormat.PNG, .{}));
}

test "Apple native ownership, alpha, random straight BGRA samples and all EXIF mappings" {
    var prng = std.Random.DefaultPrng.init(0xa2c372b9);
    const random = prng.random();
    var data: [3 * 2 * 4]u8 = undefined;
    const orders = [_][6]u8{
        .{ 0, 1, 2, 3, 4, 5 }, .{ 2, 1, 0, 5, 4, 3 }, .{ 5, 4, 3, 2, 1, 0 }, .{ 3, 4, 5, 0, 1, 2 },
        .{ 0, 3, 1, 4, 2, 5 }, .{ 3, 0, 4, 1, 5, 2 }, .{ 5, 2, 4, 1, 3, 0 }, .{ 2, 5, 1, 4, 0, 3 },
    };
    for (0..32) |_| {
        random.bytes(&data);
        data[3] = 0;
        data[7] = 1;
        data[11] = 255;
        const original = data;
        const image = try createCGImage(3, 2, &data);
        defer releaseCGImage(image);
        @memset(&data, 0);
        for (orders, 1..) |order, value| {
            const orientation: Orientation = @fromBackingInt(@intCast(value));
            var result = try fromCGImage(test_allocator, image, orientation, .{ .max_image_bytes = data.len }, false);
            defer result.deinit();
            try testing.expectEqual(@as(i32, if (value > 4) 2 else 3), result.size().width.value);
            try testing.expectEqual(@as(i32, if (value > 4) 3 else 2), result.size().height.value);
            for (order, result.pixels()) |index, pixel| try testing.expectEqualSlices(u8, original[index * 4 ..][0..4], &pixel);
        }
        try testing.expectError(error.ImageTooLarge, fromCGImage(testing.failing_allocator, image, .up, .{ .max_image_bytes = data.len - 1 }, false));
    }
    try testing.expectError(error.InvalidBgraBuffer, createCGImage(2, 1, &.{ 1, 2, 3, 4 }));
    try testing.expectError(error.InvalidImageDimensions, createCGImage(0, 1, ""));
    try testing.expectError(error.ImageTooLarge, createCGImage(std.math.maxInt(u32), std.math.maxInt(u32), ""));
}

test "Apple Quartz orientation and straight-alpha path agree on all eight EXIF positions" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    var bytes = fixtures.jpeg;
    bytes[49] = 1;
    var base = (try decoder.decode(&bytes, null, .{})).?;
    defer base.deinit();
    const reference = try createCGImage(16, 32, base.asBytes(0).?);
    defer releaseCGImage(reference);
    for (1..9) |value| {
        bytes[49] = @intCast(value);
        var actual = (try decoder.decode(&bytes, null, .{})).?;
        defer actual.deinit();
        var expected = try fromCGImage(test_allocator, reference, @fromBackingInt(@intCast(value)), .{}, false);
        defer expected.deinit();
        try testing.expect(actual.size(0).eql(expected.size()));
        try testing.expectEqualSlices(u8, expected.asBytes(), actual.asBytes(0).?);
    }
}

fn exerciseAppleOwnership(allocator: Allocator) !void {
    var decoder = try initImageDecoder(allocator);
    defer decoder.deinit();
    var gif = (try decoder.decode(fixtures.gif, null, .{})).?;
    defer gif.deinit();
    var png = try encode(allocator, &gif, ImageFormat.PNG, .{ .loop_count = 2 });
    defer png.deinit();
    var again = (try decoder.decode(png.bytes(), png.formatRef(), .{})).?;
    defer again.deinit();
    var poster = try encodeFrame(allocator, &again, 0, ImageFormat.PNG, .{});
    defer poster.deinit();
    var still = (try decoder.decode(poster.bytes(), null, .{})).?;
    defer still.deinit();
    var custom = (try ImageFormat.init(allocator, "image/x-gpui-test-raster+binary")).?;
    defer custom.deinit();
    const identifier = try pasteboardTypeForImage(allocator, custom);
    defer allocator.free(identifier);
    var chosen = (try readClipboardImage(allocator, &.{.{ .uti = identifier, .bytes = "bytes" }}, .{})).?;
    defer chosen.deinit();
}

test "Apple every Zig allocation failure releases partial results" {
    try testing.checkAllAllocationFailures(test_allocator, exerciseAppleOwnership, .{});
}

fn png16Fixture(allocator: Allocator) ![]u8 {
    // Four red pixels, with a real 16-bit alpha channel.
    const raw = [_]u16{ 65535, 0, 0, 65535, 65535, 0, 0, 32768, 65535, 0, 0, 0, 65535, 0, 0, 65535 };
    const samples = n.CFDataCreate(null, std.mem.asBytes(&raw), @sizeOf(@TypeOf(raw))) orelse return error.OutOfMemory;
    defer n.CFRelease(samples);
    const provider = n.CGDataProviderCreateWithCFData(samples) orelse return error.OutOfMemory;
    defer n.CGDataProviderRelease(provider);
    const space = n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB) orelse return error.OutOfMemory;
    defer n.CGColorSpaceRelease(space);
    const image = n.CGImageCreate(2, 2, 16, 64, 16, space, 0x1003, provider, null, false, 0) orelse return error.InvalidImageData;
    defer releaseCGImage(image);
    const bytes = n.CFDataCreateMutable(null, 0) orelse return error.OutOfMemory;
    defer n.CFRelease(bytes);
    const uti = try n.string("public.png");
    defer n.CFRelease(uti);
    const dest = n.CGImageDestinationCreateWithData(bytes, uti, 1, null) orelse return error.ImageEncodingFailed;
    defer n.CFRelease(dest);
    n.CGImageDestinationAddImage(dest, image, null);
    if (!n.CGImageDestinationFinalize(dest)) return error.ImageEncodingFailed;
    return allocator.dupe(u8, n.CFDataGetBytePtr(bytes).?[0..@intCast(n.CFDataGetLength(bytes))]);
}

test "Apple 16-bit PNG checks native byte count before BGRA conversion" {
    const bytes = try png16Fixture(test_allocator);
    defer test_allocator.free(bytes);
    try testing.expectEqual(16, bytes[24]);
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    try testing.expectError(error.ImageTooLarge, decoder.decode(bytes, null, .{ .max_image_bytes = 31 }));
    var rendered = (try decoder.decode(bytes, &ImageFormat.PNG, .{ .max_image_bytes = 32, .max_frame_bytes = 0 })).?;
    defer rendered.deinit();
    const pixels_out = rendered.asBytes(0).?;
    try testing.expectEqual(16, pixels_out.len);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, pixels_out[0..4]);
    try testing.expect(pixels_out[7] == 127 or pixels_out[7] == 128);
    try testing.expectEqual(0, pixels_out[11]);
}

test "Apple GIF oversize subimage is clipped only after checking the descriptor limit" {
    var bytes = (fixtures.single_gif[0..29].* ++ "\x02\x08" ++ @as([8]u8, @splat(0)) ++ "\x00\x3b").*;
    bytes[24] = 3;
    bytes[26] = 3;
    var codes: u64 = 5 << 54;
    for (0..9) |i| codes |= @as(u64, 4) << @intCast(i * 6);
    std.mem.writeInt(u64, bytes[31..39], codes, .little);
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    try testing.expectError(error.ImageTooLarge, decoder.decode(&bytes, null, .{ .max_frame_bytes = 35 }));
    var rendered = (try decoder.decode(&bytes, null, .{ .max_frame_bytes = 36 })).?;
    defer rendered.deinit();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, rendered.asBytes(0).?);
}

test "Apple DXT1 DDS uses the installed texture reader with and without a declaration" {
    var dds: [136]u8 = @splat(0);
    @memcpy(dds[0..4], "DDS ");
    std.mem.writeInt(u32, dds[4..8], 124, .little);
    std.mem.writeInt(u32, dds[8..12], 0x81007, .little);
    std.mem.writeInt(u32, dds[12..16], 4, .little);
    std.mem.writeInt(u32, dds[16..20], 4, .little);
    std.mem.writeInt(u32, dds[20..24], 8, .little);
    std.mem.writeInt(u32, dds[76..80], 32, .little);
    std.mem.writeInt(u32, dds[80..84], 4, .little);
    @memcpy(dds[84..88], "DXT1");
    std.mem.writeInt(u32, dds[108..112], 0x1000, .little);
    std.mem.writeInt(u16, dds[128..130], 0xf800, .little);
    var format = (try ImageFormat.init(test_allocator, "image/vnd-ms.dds")).?;
    defer format.deinit();
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    try testing.expectEqual(supports(&decoder, format), hasExtension(&decoder, "dds"));
    if (!supports(&decoder, format)) return;
    for ([_]?*const ImageFormat{ null, &format }) |hint| {
        var rendered = (try decoder.decode(&dds, hint, .{})).?;
        defer rendered.deinit();
        const bytes = rendered.asBytes(0).?;
        try testing.expectEqual(64, bytes.len);
        for (std.mem.bytesAsSlice([4]u8, bytes)) |pixel|
            try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, &pixel);
    }
}

test "Apple bitmap and icon decoding ignores scanline padding" {
    var bmp: [58]u8 = @splat(0);
    @memcpy(bmp[0..2], "BM");
    bmp[2] = bmp.len;
    bmp[10] = 54;
    bmp[14] = 40;
    bmp[18] = 1;
    bmp[22] = 1;
    bmp[26] = 1;
    bmp[28] = 24;
    bmp[34] = 4;
    @memcpy(bmp[54..], &[_]u8{ 12, 65, 237, 123 });
    // An icon's DIB stores the color bitmap and the AND mask together.
    const icon_bytes = 40 + 16 * 48 + 16 * 4;
    var ico: [22 + icon_bytes]u8 = @splat(0);
    ico[2] = 1;
    ico[4] = 1;
    ico[6] = 16;
    ico[7] = 16;
    ico[10] = 1;
    ico[12] = 24;
    std.mem.writeInt(u32, ico[14..18], icon_bytes, .little);
    ico[18] = 22;
    @memcpy(ico[22..62], bmp[14..54]);
    ico[26] = 16;
    ico[30] = 32;
    std.mem.writeInt(u32, ico[42..46], 16 * 48, .little);
    for (0..256) |i| @memcpy(ico[62 + i * 3 ..][0..3], bmp[54..57]);
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    for ([_][]const u8{ &bmp, &ico }, [_]ImageFormat{ ImageFormat.BMP, ImageFormat.ICO }) |bytes, format| {
        if (!supports(&decoder, format)) continue;
        var rendered = (try decoder.decode(bytes, &format, .{})).?;
        defer rendered.deinit();
        try testing.expectEqual(@as(usize, if (format.eql(ImageFormat.ICO)) 1024 else 4), rendered.asBytes(0).?.len);
        for (std.mem.bytesAsSlice([4]u8, rendered.asBytes(0).?)) |pixel|
            try testing.expectEqualSlices(u8, &.{ 12, 65, 237, 255 }, &pixel);
    }
}

test "Apple GIF transparent samples, infinite repeats and disposal restore the previous canvas" {
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    // Red, blue, transparent red. Disposing frame two by restoring the previous
    // canvas must reveal frame one beneath frame three.
    var bytes = (fixtures.gif[0..84].* ++ fixtures.gif[38..61].* ++ "\x3b").*;
    bytes[35] = 0;
    bytes[64] = 3 << 2;
    bytes[87] = 1;
    var source = (try decoder.open(&bytes, null, .{})).?;
    defer source.deinit();
    try testing.expectEqual(0, source.loop_count.?);
    var image = try source.render();
    defer image.deinit();
    try testing.expectEqual(3, image.frameCount());
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, image.asBytes(2).?);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, image.asBytes(1).?);
    for ([_]u32{ 0, 1, 65535 }) |loops| {
        var encoded = try encode(test_allocator, &image, ImageFormat.GIF, .{ .loop_count = loops });
        defer encoded.deinit();
        var output = (try decoder.open(encoded.bytes(), encoded.formatRef(), .{})).?;
        defer output.deinit();
        try testing.expectEqual(loops, output.loop_count.?);
    }
}

test "Apple PNG preserves low-alpha colors and top-to-bottom BGRA rows" {
    const values = [_]u8{ 17, 129, 235, 1, 241, 2, 3, 128, 0, 127, 255, 255, 3, 33, 133, 64 };
    var bitmap = try assets.BgraImage.init(test_allocator, 2, 2, try test_allocator.dupe(u8, &values));
    defer bitmap.deinit();
    var png = try encodeBgra(test_allocator, &bitmap, ImageFormat.PNG, .{});
    defer png.deinit();
    var decoder = try AppleImageDecoder.init(test_allocator);
    defer decoder.deinit();
    var result = (try decoder.decode(png.bytes(), png.formatRef(), .{})).?;
    defer result.deinit();
    try testing.expectEqualSlices(u8, &values, result.asBytes(0).?);
}

test "Apple animation metadata rejects truncation and does not modify the source" {
    const bytes = fixtures.webp;
    var timeline = try Timeline.read(test_allocator, &bytes, true, .{});
    defer timeline.deinit(test_allocator);
    try testing.expectEqual(38, timeline.background.?);
    const data = try sourceData(&bytes, timeline.background);
    defer n.CFRelease(data);
    const native = n.CFDataGetBytePtr(data).?[0..bytes.len];
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, native[38..42]);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, bytes[38..42]);
    for (0..bytes.len) |length|
        try testing.expectError(error.InvalidImageData, Timeline.read(test_allocator, bytes[0..length], true, .{}));
    var damaged = bytes;
    std.mem.writeInt(u32, damaged[128..132], 0xffffffff, .little);
    try testing.expectError(error.InvalidImageData, Timeline.read(test_allocator, &damaged, true, .{}));
    var broken_gif = fixtures.gif.*;
    broken_gif[80] = 255;
    try testing.expectError(error.InvalidImageData, Gif.init(test_allocator, &broken_gif, .{}));
    // Invalid, negative and non-finite delay properties fall back to the
    // clamped time. An explicit zero delay remains zero.
    const fallback = try n.number(@as(f64, 0.25));
    defer n.CFRelease(fallback);
    for ([_]f64{ 0, -1, std.math.inf(f64), std.math.nan(f64), 0x1p95 }) |value| {
        const raw = try n.number(value);
        defer n.CFRelease(raw);
        const timing = try n.dictionary(&.{ n.kCGImagePropertyGIFUnclampedDelayTime, n.kCGImagePropertyGIFDelayTime }, &.{ raw, fallback });
        defer n.CFRelease(timing);
        try testing.expectEqual(Duration.fromMilliseconds(if (value == 0) 0 else 250), frameDelay(timing));
    }
}

test "Apple deferred decoder leaves Launch Services untouched until first use" {
    const Probe = struct {
        fn startup(a: Allocator) !void {
            var owner = try deferredImageDecoder(a, testing.io);
            var another = owner.clone();
            defer another.deinit();
            owner.deinit();
            const shared: *const DeferredDecoder = @ptrCast(@alignCast(another.context.ptr));
            try testing.expect(shared.state.reader == null);
        }
    };
    try testing.checkAllAllocationFailures(test_allocator, Probe.startup, .{});
}

test "Apple concurrent decoder clones and process-lifetime suffixes" {
    try exerciseConcurrentClones(false);
    try exerciseConcurrentClones(true);
}

fn exerciseConcurrentClones(deferred: bool) !void {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(handle: assets.ImageDecoder, passed: *bool) void {
            var decoder = handle;
            defer decoder.deinit();
            for (0..8) |_| {
                var image = (decoder.decode(fixtures.gif, &ImageFormat.GIF, .{}) catch return) orelse return;
                defer image.deinit();
                if (image.frameCount() != 2 or !std.mem.eql(u8, image.asBytes(1).?, &.{ 255, 0, 0, 255 })) return;
            }
            passed.* = true;
        }
    };
    var passed: [4]bool = @splat(false);
    const extensions = blk: {
        var decoder = if (deferred) try deferredImageDecoder(test_allocator, testing.io) else try initImageDecoder(test_allocator);
        defer decoder.deinit();
        var workers: [passed.len]std.Thread = undefined;
        var started: usize = 0;
        defer for (workers[0..started]) |thread| thread.join();
        for (&workers, &passed) |*thread, *ok| {
            var clone = decoder.clone();
            errdefer clone.deinit();
            thread.* = try .spawn(.{}, Worker.run, .{ clone, ok });
            started += 1;
        }
        break :blk decoder.extensions();
    };
    for (passed) |ok| try testing.expect(ok);
    try testing.expectEqualStrings("png", extensions[0]);
}
