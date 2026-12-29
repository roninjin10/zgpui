//! Shared MIME dispatch, checked allocations and buffer ownership.
const std = @import("std");
const assets = @import("../assets.zig");
const ImageFormat = assets.ImageFormat;
const Allocator = std.mem.Allocator;
pub const Limits = assets.ImageDecodeLimits;
pub const Bitmap = assets.BgraImage;
pub const Pixel = [4]u8;
pub const Format = enum { png, jpeg, webp, gif, ico, bmp, tiff, tga, pnm, farbfeld, exr, qoi, dds, hdr };

fn mime(comptime name: []const u8) ImageFormat {
    return .{ .mime = .newStatic(name) };
}
pub const TGA = mime("image/x-targa");
pub const EXR = mime("image/x-exr");
pub const QOI = mime("image/x-qoi");
pub const DDS = mime("image/vnd-ms.dds");
pub const HDR = mime("image/vnd.radiance");
pub const FARBFELD = mime("image/x-farbfeld");
pub const formats = [_]ImageFormat{ .PNG, .JPEG, .WEBP, .GIF, .ICO, .BMP, .TIFF, TGA, .PNM, FARBFELD, EXR, QOI, DDS, HDR };
pub const extensions = [_][]const u8{ "gif", "ico", "jpg", "jpeg", "png", "bmp", "tiff", "tif", "pbm", "pam", "ppm", "pgm", "pnm", "ff", "webp", "exr", "qoi", "dds", "hdr" };

pub fn identify(format: ImageFormat) ?Format {
    for (formats, 0..) |f, i| if (f.eql(format)) return @fromBackingInt(@intCast(i));
    const name = format.mimeType();
    if (std.mem.eql(u8, name, "image/x-tga")) return .tga;
    for ([_][]const u8{ "image/x-portable-bitmap", "image/x-portable-graymap", "image/x-portable-pixmap" }) |alt| {
        if (std.mem.eql(u8, name, alt)) return .pnm;
    }
    return null;
}

pub fn guessFormat(bytes: []const u8) ?ImageFormat {
    const f = sniff(bytes) orelse return null;
    return formats[@backingInt(f)];
}

pub fn sniff(bytes: []const u8) ?Format {
    const magic = struct { []const u8, Format };
    for ([_]magic{
        .{ "\x89PNG\r\n\x1a\n", .png }, .{ "\xff\xd8\xff", .jpeg }, .{ "GIF87a", .gif },           .{ "GIF89a", .gif },
        .{ "MM\x00*", .tiff },          .{ "II*\x00", .tiff },      .{ "DDS ", .dds },             .{ "BM", .bmp },
        .{ "\x00\x00\x01\x00", .ico },  .{ "#?RADIANCE", .hdr },    .{ "\x76\x2f\x31\x01", .exr }, .{ "qoif", .qoi },
        .{ "farbfeld", .farbfeld },
    }) |entry| if (std.mem.startsWith(u8, bytes, entry[0])) return entry[1];
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (bytes.len >= 2 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '7') return .pnm;
    return null;
}

pub const Frames = struct {
    allocator: Allocator,
    frames: std.ArrayList(assets.ImageFrame) = .empty,

    pub fn deinit(self: *Frames) void {
        for (self.frames.items) |*frame| frame.deinit();
        self.frames.deinit(self.allocator);
    }

    pub fn append(self: *Frames, frame: assets.ImageFrame) !void {
        try self.frames.append(self.allocator, frame);
    }

    pub fn finish(self: *Frames) !assets.RenderImage {
        const result = try assets.RenderImage.fromFrames(self.allocator, self.frames.items);
        self.frames.clearRetainingCapacity();
        return result;
    }
};

pub const Source = struct {
    width: u32,
    height: u32,
    pixels: []const Pixel,

    pub fn fromImage(image: *const assets.RenderImage, index: usize) !Source {
        const bytes = image.asBytes(index) orelse return error.InvalidFrameIndex;
        const size = image.size(index);
        return .{
            .width = @intCast(size.width.value),
            .height = @intCast(size.height.value),
            .pixels = std.mem.bytesAsSlice(Pixel, bytes),
        };
    }
};

pub fn alloc(a: Allocator, width: u32, height: u32, native: u8, limits: Limits) !Bitmap {
    const len = try limits.checkImage(width, height, (@as(u64, width) * height) *| native);
    const buf = try a.alloc(u8, len);
    errdefer a.free(buf);
    return Bitmap.fromBgra(a, width, height, buf);
}

pub fn pixels(bitmap: *Bitmap) []Pixel {
    return std.mem.bytesAsSlice(Pixel, bitmap.data);
}

pub fn floatByte(value: f32) u8 {
    if (!(value > 0)) return 0;
    return @intFromFloat(@min(1, value) * 255 + 0.5);
}

/// Slice cursor for the non-streaming binary header formats.
pub const Reader = struct {
    buf: []const u8,
    endian: std.builtin.Endian = .little,

    pub fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.buf.len) return error.InvalidImageData;
        const result = self.buf[0..n];
        self.buf = self.buf[n..];
        return result;
    }
    pub fn byte(self: *Reader) !u8 {
        return (try self.take(1))[0];
    }
    pub fn int(self: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], self.endian);
    }
    pub fn string(self: *Reader, delimiter: u8) ![]const u8 {
        const n = std.mem.findScalar(u8, self.buf, delimiter) orelse return error.InvalidImageData;
        return (try self.take(n + 1))[0..n];
    }
};

pub fn inflate(a: Allocator, data: []const u8, output: []u8) !void {
    const flate = std.compress.flate;
    var input: std.Io.Reader = .fixed(data);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var d = flate.Decompress.init(&input, .zlib, window);
    d.reader.readSliceAll(output) catch return error.InvalidImageData;
    if (d.reader.takeByte()) |_| return error.InvalidImageData else |err| {
        if (err != error.EndOfStream) return error.InvalidImageData;
    }
}

/// EXIF maps the stored top-left corner and axis directions to visual space.
pub fn orientedIndex(x: usize, y: usize, w: usize, h: usize, orientation: u8) usize {
    const rx = w - 1 - x;
    const ry = h - 1 - y;
    return switch (orientation) {
        2 => y * w + rx,
        3 => ry * w + rx,
        4 => ry * w + x,
        5 => x * h + y,
        6 => x * h + ry,
        7 => rx * h + ry,
        8 => rx * h + y,
        else => y * w + x,
    };
}
