//! Portable encoders. A still-only destination never silently drops frames.
const std = @import("std");
const lib = @import("image_backend");
const Surface = @import("z2d").Surface;
const assets = @import("../assets.zig");
const t = @import("types.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Image = assets.Image;
const ImageFormat = assets.ImageFormat;
const RenderImage = assets.RenderImage;

pub const EncodeOptions = struct {
    /// JPEG quality between zero and one. Lossless encoders ignore it.
    quality: ?f64 = null,
    /// Format loop count. Zero requests indefinite playback.
    loop_count: ?u32 = null,
};

pub fn canEncode(_: Allocator, format: ImageFormat) !bool {
    return (t.identify(format) orelse return false) != .dds;
}

fn check(format: ImageFormat, options: EncodeOptions) !t.Format {
    if (options.quality) |q| if (!(q >= 0 and q <= 1)) return error.InvalidQuality;
    const kind = t.identify(format) orelse return error.UnsupportedImageFormat;
    if (kind == .dds) return error.UnsupportedImageFormat;
    if ((kind == .gif or kind == .webp) and (options.loop_count orelse 0) > 65535) return error.InvalidLoopCount;
    return kind;
}

pub fn encodeBgra(a: Allocator, bitmap: *const assets.BgraImage, format: ImageFormat, options: EncodeOptions) !Image {
    return still(a, .{
        .width = @intCast(bitmap.size().width.value),
        .height = @intCast(bitmap.size().height.value),
        .pixels = std.mem.bytesAsSlice(t.Pixel, bitmap.asBytes()),
    }, format, options);
}

pub fn encodeFrame(a: Allocator, image: *const RenderImage, index: usize, format: ImageFormat, options: EncodeOptions) !Image {
    return still(a, try t.Source.fromImage(image, index), format, options);
}

fn still(a: Allocator, source: t.Source, format: ImageFormat, options: EncodeOptions) !Image {
    const kind = try check(format, options);
    var output: Writer.Allocating = .init(a);
    defer output.deinit();
    write(a, &output.writer, source, kind, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return Image.fromBytes(a, format, output.written());
}

fn write(a: Allocator, w: *Writer, source: t.Source, kind: t.Format, options: EncodeOptions) !void {
    const opts: lib.EncodeOptions = switch (kind) {
        .png => .{ .png = .{} },
        .gif => .{ .gif = .{} },
        .webp => return @import("vp8l.zig").encode(w, source),
        .bmp => .{ .bmp = .{} },
        .ico => .{ .ico = .{ .png_from = 1 } },
        .tga => {
            if (source.width > 65535 or source.height > 65535) return error.ImageTooLarge;
            try w.writeAll(&.{ 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            try w.writeInt(u16, @intCast(source.width), .little);
            try w.writeInt(u16, @intCast(source.height), .little);
            try w.writeAll(&.{ 32, 0x28 });
            return w.writeAll(std.mem.sliceAsBytes(source.pixels));
        },
        .pnm => .{ .pam = .{ .channels = .rgb_alpha } },
        .jpeg => .{ .jpeg = .{ .quality = @intFromFloat(@max(1, @round((options.quality orelse 0.75) * 100))) } },
        .farbfeld, .qoi => return @import("lossless.zig").encode(w, source, kind),
        .tiff => return @import("tiff.zig").encode(w, source),
        .exr => return @import("exr.zig").encode(w, source),
        .hdr => return @import("hdr.zig").encode(w, source),
        .dds => return error.UnsupportedImageFormat,
    };
    var surface = try copyPixels(a, source, kind);
    defer surface.deinit(a);
    try lib.encode(a, &surface, w, opts);
}

fn copyPixels(a: Allocator, src: t.Source, kind: t.Format) !Surface {
    var surface = try Surface.init(.image_surface_argb, a, @intCast(src.width), @intCast(src.height));
    // Preserve exact colours for small palettes. If the source doesn't fit,
    // reserve one slot for transparency and use a 6x7x6 RGB cube.
    var palette: [512]?u32 = @splat(null);
    var count: usize = 0;
    if (kind == .gif) for (src.pixels) |p| {
        const key: u32 = if (p[3] < 128) 0 else @bitCast(t.Pixel{ p[0], p[1], p[2], 255 });
        var index: usize = (key *% 0x9e3779b9) >> 23;
        while (palette[index]) |value| {
            if (value == key) break;
            index = (index + 1) & 511;
        } else {
            palette[index] = key;
            count += 1;
            if (count > 256) break;
        }
    };
    for (0..src.height) |y| {
        const row = surface.getStride(0, @intCast(y), src.width).argb;
        for (row, src.pixels[y * src.width ..][0..src.width]) |*dest, p| {
            const alpha = switch (kind) {
                .jpeg => @as(u8, 255),
                .gif => if (p[3] < 128) @as(u8, 0) else 255,
                else => p[3],
            };
            dest.* = if (count > 256)
                .{ .b = quantize(p[0], 5), .g = quantize(p[1], 6), .r = quantize(p[2], 5), .a = alpha }
            else
                .{ .b = p[0], .g = p[1], .r = p[2], .a = alpha };
        }
    }
    return surface;
}

fn quantize(value: u8, levels: u16) u8 {
    return @intCast(((@as(u16, value) * levels + 127) / 255) * 255 / levels);
}

pub fn encode(a: Allocator, image: *const RenderImage, format: ImageFormat, options: EncodeOptions) !Image {
    const count = image.frameCount();
    if (count == 0) return error.NoImageFrames;
    const kind = try check(format, options);
    if (count == 1 and kind != .gif) return encodeFrame(a, image, 0, format, options);
    if (kind != .gif and kind != .png and kind != .webp and kind != .tiff) return error.UnsupportedImageSequence;
    if (kind != .tiff) for (1..count) |i| {
        if (!image.size(i).eql(image.size(0))) return error.InconsistentFrameSize;
    };
    var output: Writer.Allocating = .init(a);
    defer output.deinit();
    writeSequence(a, &output, image, kind, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return Image.fromBytes(a, format, output.written());
}

fn delay(image: *const RenderImage, i: usize) !u32 {
    const ms = image.frameDuration(i).toMilliseconds();
    return std.math.cast(u32, ms) orelse error.InvalidFrameDuration;
}

fn writeSequence(a: Allocator, output: *Writer.Allocating, image: *const RenderImage, kind: t.Format, opts: EncodeOptions) !void {
    const w = &output.writer;
    const loops = opts.loop_count orelse 0;
    const first = try t.Source.fromImage(image, 0);
    const count = std.math.cast(u32, image.frameCount()) orelse return error.ImageTooLarge;
    if (kind == .webp) return writeWebp(a, output, image, first, loops);
    if (kind == .tiff) return @import("tiff.zig").encodePages(w, image);
    var encoder = try lib.encodeAnimation(w, if (kind == .gif)
        .{ .gif = .{ .width = first.width, .height = first.height, .loop_count = if (loops == 0) 0 else loops + 1 } }
    else
        .{ .png = .{ .width = first.width, .height = first.height, .frames = count, .loop_count = loops } });
    defer encoder.deinit(a);
    for (0..count) |i| {
        var surface = try copyPixels(a, try t.Source.fromImage(image, i), kind);
        defer surface.deinit(a);
        const ms = try delay(image, i);
        if (kind == .gif and ms > 655350) return error.InvalidFrameDuration;
        try encoder.frame(a, .{
            .surface = surface,
            .width = first.width,
            .height = first.height,
            .x = 0,
            .y = 0,
            .delay_ms = ms,
            .index = @intCast(i),
            .dispose = .background,
            .blend = if (kind == .gif) .over else .source,
        });
    }
    try encoder.finish();
}

fn dimensions(w: *Writer, source: t.Source) !void {
    try w.writeInt(u24, @intCast(source.width - 1), .little);
    try w.writeInt(u24, @intCast(source.height - 1), .little);
}

/// The lossless encoder supplies a complete VP8L chunk, including RIFF
/// padding. Each snapshot replaces the entire previous canvas.
fn writeWebp(a: Allocator, output: *Writer.Allocating, image: *const RenderImage, first: t.Source, loops: u32) !void {
    if (first.width > 16384 or first.height > 16384) return error.ImageTooLarge;
    const w = &output.writer;
    try w.writeAll("RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x12\x00\x00\x00");
    try dimensions(w, first);
    try w.writeAll("ANIM\x06\x00\x00\x00\x00\x00\x00\x00");
    try w.writeInt(u16, @intCast(loops), .little);
    for (0..image.frameCount()) |i| {
        const duration = std.math.cast(u24, try delay(image, i)) orelse return error.InvalidFrameDuration;
        var frame: Writer.Allocating = .init(a);
        defer frame.deinit();
        try write(a, &frame.writer, try t.Source.fromImage(image, i), .webp, .{});
        const compressed = frame.written()[12..];
        if (compressed.len > std.math.maxInt(u32) - 16) return error.ImageTooLarge;
        try w.writeAll("ANMF");
        try w.writeInt(u32, @intCast(compressed.len + 16), .little);
        try w.writeAll(&@as([6]u8, @splat(0)));
        try dimensions(w, first);
        try w.writeInt(u24, duration, .little);
        try w.writeByte(2);
        try w.writeAll(compressed);
    }
    const bytes = output.written();
    const len = std.math.cast(u32, bytes.len - 8) orelse return error.ImageTooLarge;
    std.mem.writeInt(u32, bytes[4..8], len, .little);
}

/// Direct writer for clipboard providers accepting an owned PNG byte slice.
pub fn pngBytes(a: Allocator, image: *const RenderImage) ![]u8 {
    var output: Writer.Allocating = .init(a);
    defer output.deinit();
    write(a, &output.writer, try t.Source.fromImage(image, 0), .png, .{}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return output.toOwnedSlice();
}
