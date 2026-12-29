//! GIF frame limits and animation semantics for the Apache-2.0 Zig rewrite of
//! crates/gpui/src/assets/image_adapter.rs, zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. ImageIO handles LZW, palettes,
//! transparency and interlacing. The container walk preserves raw delays and
//! repeat counts, and bounds *both* canvas and descriptor before decoding.

const std = @import("std");
const assets = @import("../assets.zig");
const pixels = @import("pixels.zig");
const n = @import("native.zig");
const Allocator = std.mem.Allocator;
const Limits = assets.ImageDecodeLimits;
const Duration = std.Io.Duration;

fn le16(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .little);
}

fn paletteLength(flags: u8) usize {
    return if (flags & 0x80 == 0) 0 else @as(usize, 6) << @as(u3, @truncate(flags));
}

fn skipBlocks(bytes: []const u8, start: usize) !usize {
    var i = start;
    while (i < bytes.len) {
        const len = bytes[i];
        i += 1;
        if (len == 0) return i;
        if (len > bytes.len - i) break;
        i += len;
    }
    return error.InvalidImageData;
}

fn isLoopExtension(ext: []const u8) bool {
    return ext.len >= 19 and ext[1] == 0xff and ext[2] == 11 and ext[14] == 3 and ext[15] == 1 and
        (std.mem.eql(u8, ext[3..14], "NETSCAPE2.0") or std.mem.eql(u8, ext[3..14], "ANIMEXTS1.0"));
}

/// ImageIO takes a total play count and truncates 65536 to infinite before
/// subtracting one. Set the raw GIF repeat field in the finalized container
/// instead, preserving the entire u16 range and never touching LZW samples.
pub fn setLoopCount(data: n.Data, loops: u16) !void {
    const bytes = (n.CFDataGetBytePtr(data) orelse return error.ImageEncodingFailed)[0..@intCast(n.CFDataGetLength(data))];
    if (bytes.len < 13 or !std.mem.startsWith(u8, bytes, "GIF")) return error.ImageEncodingFailed;
    const header_end = 13 + paletteLength(bytes[10]);
    if (header_end >= bytes.len) return error.ImageEncodingFailed;
    var extension = "\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00".*;
    std.mem.writeInt(u16, extension[16..18], loops, .little);
    var i = header_end;
    while (i < bytes.len and bytes[i] == 0x21) {
        const end = try skipBlocks(bytes, i + 2);
        if (isLoopExtension(bytes[i..end])) {
            n.CFDataReplaceBytes(data, .{ .location = @intCast(i + 16), .length = 2 }, extension[16..].ptr, 2);
            return;
        }
        i = end;
    }
    n.CFDataReplaceBytes(data, .{ .location = 0, .length = 6 }, "GIF89a", 6);
    n.CFDataReplaceBytes(data, .{ .location = @intCast(header_end), .length = 0 }, &extension, extension.len);
}

const Control = struct {
    delay: Duration = .zero,
    disposal: u3 = 0,
    transparent: ?u8 = null,
};

const Fragment = struct {
    descriptor: []const u8,
    left: u16,
    top: u16,
    width: u16,
    height: u16,
    control: Control,

    // A single-image GIF may be returned cropped, and multi-image GIFs can
    // arrive with an opaque background. Decode each original data stream as
    // an independent image at the origin for consistent composition.
    fn decode(self: Fragment, allocator: Allocator, header: []const u8, options: n.Dictionary, limits: Limits) !assets.BgraImage {
        const data = n.CFDataCreateMutable(null, 0) orelse return error.OutOfMemory;
        defer n.CFRelease(data);
        n.CFDataAppendBytes(data, "GIF89a", 6);
        n.CFDataAppendBytes(data, self.descriptor[5..].ptr, 4);
        n.CFDataAppendBytes(data, header[10..].ptr, @intCast(header.len - 10));
        if (self.control.transparent) |index| {
            const control = [_]u8{ 0x21, 0xf9, 4, 1, 0, 0, index, 0 };
            n.CFDataAppendBytes(data, &control, control.len);
        }
        n.CFDataAppendBytes(data, "\x2c\x00\x00\x00\x00", 5);
        n.CFDataAppendBytes(data, self.descriptor[5..].ptr, @intCast(self.descriptor.len - 5));
        n.CFDataAppendBytes(data, "\x3b", 1);
        const source = n.CGImageSourceCreateWithData(data, options) orelse return error.InvalidImageData;
        defer n.CFRelease(source);
        const image = n.CGImageSourceCreateImageAtIndex(source, 0, options) orelse return error.InvalidImageData;
        defer n.CGImageRelease(image);
        if (n.CGImageGetWidth(image) != self.width or n.CGImageGetHeight(image) != self.height)
            return error.InvalidImageData;
        var result = try pixels.fromCGImage(allocator, image, .up, limits, true);
        errdefer result.deinit();
        if (n.CGImageSourceGetStatusAtIndex(source, 0) != 0) return error.InvalidImageData;
        return result;
    }
};

pub const Gif = struct {
    allocator: Allocator,
    header: []const u8,
    width: u16,
    height: u16,
    loop_count: ?u32 = null,
    frames: std.ArrayList(Fragment) = .empty,

    /// The storage containing the encoded bytes must outlive this index.
    pub fn init(allocator: Allocator, bytes: []const u8, limits: Limits) !Gif {
        if (bytes.len < 13) return error.InvalidImageData;
        const w = le16(bytes[6..]);
        const h = le16(bytes[8..]);
        _ = try limits.checkFrame(w, h, 0);
        var i = 13 + paletteLength(bytes[10]);
        if (i > bytes.len) return error.InvalidImageData;
        var gif = Gif{ .allocator = allocator, .header = bytes[0..i], .width = w, .height = h };
        errdefer gif.deinit();
        var control: Control = .{};
        while (i < bytes.len) {
            switch (bytes[i]) {
                0x00 => i += 1, // padding
                0x3b => break,
                0x21 => {
                    if (bytes.len - i < 3) return error.InvalidImageData;
                    const end = try skipBlocks(bytes, i + 2);
                    const ext = bytes[i..end];
                    if (ext[1] == 0xf9 and ext.len == 8 and ext[2] == 4) {
                        control = .{
                            .delay = .fromMilliseconds(@as(i64, le16(ext[4..])) * 10),
                            .disposal = @truncate(ext[3] >> 2),
                            .transparent = if (ext[3] & 1 != 0) ext[6] else null,
                        };
                    } else if (isLoopExtension(ext)) {
                        gif.loop_count = le16(ext[16..]);
                    } else if (ext[1] == 0x01) control = .{}; // plain text consumed the graphics control
                    i = end;
                },
                0x2c => {
                    if (bytes.len - i < 10) return error.InvalidImageData;
                    const width = le16(bytes[i + 5 ..]);
                    const height = le16(bytes[i + 7 ..]);
                    _ = try limits.checkFrame(width, height, 0);
                    const start = i + 10 + paletteLength(bytes[i + 9]);
                    if (start >= bytes.len) return error.InvalidImageData;
                    const end = try skipBlocks(bytes, start + 1); // LZW minimum code size
                    try gif.frames.append(allocator, .{
                        .descriptor = bytes[i..end],
                        .left = le16(bytes[i + 1 ..]),
                        .top = le16(bytes[i + 3 ..]),
                        .width = width,
                        .height = height,
                        .control = control,
                    });
                    control = .{};
                    i = end;
                },
                else => return error.InvalidImageData,
            }
        }
        if (gif.frames.items.len == 0) return error.InvalidImageData;
        return gif;
    }

    pub fn deinit(self: *Gif) void {
        self.frames.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn delay(self: *const Gif, index: usize) Duration {
        return self.frames.items[index].control.delay;
    }

    pub fn newCanvas(self: *const Gif, limits: Limits) ![]u8 {
        const buffer = try self.allocator.alloc(u8, try limits.checkFrame(self.width, self.height, 0));
        @memset(buffer, 0);
        return buffer;
    }

    /// Advance a private canvas by one frame. Return a separate immutable
    /// snapshot. Failure leaves the pre-frame canvas intact.
    pub fn compose(self: *const Gif, index: usize, canvas: []u8, options: n.Dictionary, limits: Limits) !assets.ImageFrame {
        const fragment = self.frames.items[index];
        var sub = try fragment.decode(self.allocator, self.header, options, limits);
        defer sub.deinit();
        const out = try self.allocator.dupe(u8, canvas);
        errdefer self.allocator.free(out);
        const width = @min(fragment.width, self.width -| fragment.left);
        const height = @min(fragment.height, self.height -| fragment.top);
        const row_bytes = @as(usize, width) * 4;
        if (width != 0) {
            for (0..height) |y| {
                const dst = ((y + fragment.top) * self.width + fragment.left) * 4;
                const src = y * fragment.width * 4;
                for (0..width) |x| {
                    const i = src + x * 4;
                    if (sub.data[i + 3] != 0) @memcpy(out[dst + x * 4 ..][0..4], sub.data[i..][0..4]);
                }
                switch (fragment.control.disposal) {
                    2 => @memset(canvas[dst..][0..row_bytes], 0), // restore background
                    3 => {}, // restore previous
                    else => @memcpy(canvas[dst..][0..row_bytes], out[dst..][0..row_bytes]),
                }
            }
        }
        return .fromBgra(self.allocator, self.width, self.height, out, fragment.control.delay);
    }
};
