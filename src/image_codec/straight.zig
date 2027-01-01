//! Pixel bridge compiled into a private z2dimg module by build/image_codec.zig.
//! The internal ARGB scratch buffer stores straight channels. Keep it
//! private to encoding and decoding. All normal z2d surfaces retain the
//! original premultiplied contract, including animation compositing.
const original = @import("original").pixels;
const Surface = @import("z2d").Surface;

/// Select the pinned image decoder's JPEG arithmetic in this private
/// module only. SVG's premultiplied z2dimg module keeps its own decoder.
pub const gpui_jpeg = true;

/// Select ICO entries by depth before area, as in image-rs.
pub const gpui_ico = true;

/// Require the unclipped GIF descriptor's full pixel count.
pub const gpui_gif = true;

/// Select image-webp's ALPH handling only in the private image codec.
pub const gpui_webp = true;

pub const Rgba8 = original.Rgba8;
pub const naturalSurfaceType = original.naturalSurfaceType;

pub fn writeRow(surface: *Surface, y: i32, pixels: []const Rgba8) void {
    writeRowAt(surface, 0, y, pixels);
}

pub fn writeRowAt(surface: *Surface, x: i32, y: i32, pixels: []const Rgba8) void {
    if (surface.* != .image_surface_argb) return original.writeRowAt(surface, x, y, pixels);
    if (x < 0 or y < 0 or y >= surface.getHeight() or x >= surface.getWidth()) return;
    const n = @min(pixels.len, @as(usize, @intCast(surface.getWidth() - x)));
    for (surface.getStride(x, y, n).argb, pixels[0..n]) |*dst, src| {
        dst.* = .{ .r = src.r, .g = src.g, .b = src.b, .a = src.a };
    }
}

pub fn writePixel(surface: *Surface, x: i32, y: i32, pixel: Rgba8) void {
    writeRowAt(surface, x, y, &.{pixel});
}

pub fn readRow(dst: []Rgba8, surface: *const Surface, y: i32) void {
    readSegment(dst, surface, 0, y);
}

pub fn readSegment(dst: []Rgba8, surface: *const Surface, x: i32, y: i32) void {
    if (surface.* != .image_surface_argb) return original.readSegment(dst, surface, x, y);
    if (x < 0 or y < 0 or y >= surface.getHeight() or x >= surface.getWidth()) return;
    const n = @min(dst.len, @as(usize, @intCast(surface.getWidth() - x)));
    for (dst[0..n], surface.getStride(x, y, n).argb) |*out, pixel| {
        out.* = .{ .r = pixel.r, .g = pixel.g, .b = pixel.b, .a = pixel.a };
    }
}
