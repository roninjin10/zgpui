//! Stream decoding from memory and GPUI animation policy.
const std = @import("std");
const lib = @import("image_backend");
const t = @import("types.zig");
const assets = @import("../assets.zig");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const RenderImage = assets.RenderImage;

pub fn decode(a: Allocator, bytes: []const u8, fmt: t.Format, limits: t.Limits) !RenderImage {
    // WebP's header tells us which of the two independent limits applies.
    const budget = switch (fmt) {
        .gif => limits.max_frame_bytes,
        .webp => @max(limits.max_image_bytes, limits.max_frame_bytes),
        else => limits.max_image_bytes,
    };
    var cap: lib.Limits = .{
        .max_width = std.math.maxInt(i32),
        .max_height = std.math.maxInt(i32),
        .max_pixels = @min(budget, std.math.maxInt(usize)) / 4,
        .max_input_bytes = bytes.len,
        // Both animation readers check this on the terminal next() too.
        .max_frames = 1025,
    };
    if (fmt == .pnm or fmt == .tga) {
        const portable = @import("portable.zig");
        const direct = if (fmt == .pnm) try portable.pnm(a, bytes, limits, cap) else try portable.tga32(a, bytes, limits);
        if (direct) |bitmap| {
            var frame: assets.ImageFrame = .{ .image = bitmap, .delay = .zero };
            errdefer frame.deinit();
            return RenderImage.fromFrames(a, &.{frame});
        }
    }
    var header: Reader = .fixed(bytes);
    var input: Reader = .fixed(bytes);
    const kind: lib.Format = switch (fmt) {
        .png => .png,
        .jpeg => .jpeg,
        .webp => .webp,
        .gif => .gif,
        .bmp => .bmp,
        .ico => .ico,
        .tga => .tga,
        else => unreachable,
    };
    const info = switch (kind) {
        .png => try lib.png.probe(&header, cap),
        .jpeg => try lib.jpeg.probe(&header, cap),
        .gif => try lib.gif.probe(&header, cap),
        .webp => try lib.webp.probe(&header, cap),
        .bmp => try lib.bmp.probe(&header, cap),
        .ico => try lib.ico.probe(&header, cap),
        .tga => try lib.tga.probe(&header, cap),
        else => unreachable,
    };
    if (kind == .gif or (kind == .webp and info.animation == .declared)) {
        cap.max_pixels = @min(limits.max_frame_bytes, std.math.maxInt(usize)) / 4;
        return play(a, &input, kind, info, limits, cap);
    }
    cap.max_pixels = @min(limits.max_image_bytes, std.math.maxInt(usize)) / 4;

    var native: u64 = 4;
    if (kind == .png and bytes.len >= 26 and bytes[24] == 16) {
        native = switch (bytes[25]) {
            2 => 6,
            6 => 8,
            else => 4,
        };
    }
    _ = try limits.checkImage(info.width, info.height, (@as(u64, info.width) * info.height) *| native);
    var orientation: lib.exif.Orientation = .top_left;
    var surface = try lib.decodeAs(a, kind, &input, .{ .limits = cap, .surface_type = .image_surface_argb, .orientation = &orientation });
    defer surface.deinit(a);
    const w: u32 = @intCast(surface.getWidth());
    const h: u32 = @intCast(surface.getHeight());
    const swap = orientation.swapsDimensions();
    var bitmap = try t.alloc(a, if (swap) h else w, if (swap) w else h, 4, limits);
    errdefer bitmap.deinit();
    const out = t.pixels(&bitmap);
    // A WebP that advertises RGB exports three channels, even when a
    // VP8L bitstream happens to contain nonopaque alpha samples.
    const force_opaque = kind == .webp and !info.has_alpha;
    for (0..h) |y| {
        for (surface.getStride(0, @intCast(y), w).argb, 0..) |p, x| {
            out[t.orientedIndex(x, y, w, h, @backingInt(orientation))] = .{ p.b, p.g, p.r, if (force_opaque) 255 else p.a };
        }
    }
    return RenderImage.fromFrames(a, &.{.{ .image = bitmap, .delay = .zero }});
}

/// GIF descriptors can extend off-screen. The backend clips them before
/// allocation. Enforce the wire size budget too, before entering its LZW reader.
fn gifExtent(bytes: []const u8, cap: lib.Limits, total: *u64) !?usize {
    var r: t.Reader = .{ .buf = bytes };
    while (r.buf.len != 0) {
        const kind = try r.byte();
        switch (kind) {
            0 => continue,
            0x3b => return null,
            0x21 => _ = try r.byte(),
            0x2c => {
                _ = try r.take(4);
                const w = try r.int(u16);
                const h = try r.int(u16);
                total.* += @as(u64, w) * h;
                if (@as(u64, w) * h > cap.max_pixels or total.* > cap.max_total_pixels) return error.ImageTooLarge;
                try skipPalette(&r, try r.byte());
                _ = try r.byte();
            },
            else => return error.InvalidImageData,
        }
        while (true) {
            const n = try r.byte();
            if (n == 0) break;
            _ = try r.take(n);
        }
        if (kind == 0x2c) return bytes.len - r.buf.len;
    }
    return null;
}

fn skipPalette(r: *t.Reader, flags: u8) !void {
    if (flags & 0x80 != 0) _ = try r.take(@as(usize, 6) << @intCast(flags & 7));
}

fn play(a: Allocator, r: *Reader, kind: lib.Format, info: lib.Info, limits: t.Limits, cap: lib.Limits) !RenderImage {
    const size = try limits.checkFrame(info.width, info.height, 0);
    var animation = try lib.decodeAnimationAs(a, kind, r, .{ .limits = cap, .surface_type = .image_surface_argb, .composite = false });
    defer animation.deinit(a);
    var result: t.Frames = .{ .allocator = a };
    defer result.deinit();
    const canvas = try a.alloc(t.Pixel, size / 4);
    defer a.free(canvas);
    @memset(canvas, @splat(0));
    var total: u64 = 0;
    var attempts: usize = 0;
    while (true) {
        const start = r.seek;
        const end = if (kind == .gif) start + ((gifExtent(r.buffered(), cap, &total) catch |err| switch (err) {
            error.ImageTooLarge => return err,
            else => break,
        }) orelse break) else start;
        const frame = (animation.next(a) catch |err| switch (err) {
            error.OutOfMemory, error.ImageTooLarge => return err,
            else => {
                // image-webp advances its frame position only on success.
                // Repeated retries would fail on the same frame. GIF can
                // resume at the end of the damaged record's sub-blocks.
                if (kind != .gif) break;
                r.seek = end;
                attempts += 1;
                if (attempts >= cap.max_frames) return error.ImageTooLarge;
                continue;
            },
        }) orelse break;
        attempts += 1;
        if (attempts >= cap.max_frames) return error.ImageTooLarge;
        if (frame.width == 0 or frame.height == 0) continue;
        _ = try limits.checkFrame(frame.width, frame.height, 0);
        if (result.frames.items.len >= cap.max_frames - 1 or @as(u64, canvas.len) * (result.frames.items.len + 1) > cap.max_total_pixels) return error.ImageTooLarge;
        const left: u32 = @intCast(frame.x);
        const top: u32 = @intCast(frame.y);
        const width = @min(info.width -| left, @as(u32, @intCast(frame.surface.getWidth())));
        const height = @min(info.height -| top, @as(u32, @intCast(frame.surface.getHeight())));
        // Snapshot first. This also handles restore-to-previous without a
        // third canvas and preserves arbitrary straight RGB at zero alpha.
        var bitmap = try t.alloc(a, info.width, info.height, 4, .{ .max_image_bytes = limits.max_frame_bytes });
        errdefer bitmap.deinit();
        const out = t.pixels(&bitmap);
        @memcpy(out, canvas);
        if (width != 0) for (0..height) |y| {
            const row_start = (top + y) * info.width + left;
            const row = out[row_start..][0..width];
            for (row, frame.surface.getStride(0, @intCast(y), width).argb) |*dst, p| {
                const src: t.Pixel = .{ p.b, p.g, p.r, p.a };
                dst.* = if (frame.blend == .source) src else over(src, dst.*);
            }
            const next = canvas[row_start..][0..width];
            switch (frame.dispose) {
                .keep => @memcpy(next, row),
                .background => @memset(next, @splat(0)),
                .previous => {},
            }
        };
        // image-webp composites on a transparent RGBA canvas. If VP8X
        // omits alpha it then exports RGB, so uncovered or disposed
        // regions in the returned frame become opaque black. Preserve
        // the original alpha in the working canvas for the next frame.
        if (kind == .webp and !info.has_alpha) {
            for (out) |*pixel| pixel[3] = 255;
        }
        try result.append(.{ .image = bitmap, .delay = .fromMilliseconds(frame.delay_ms) });
    }
    if (result.frames.items.len == 0) return error.InvalidImageData;
    return result.finish();
}

/// Straight-alpha OVER as in image-webp 0.2.5, alpha_blending.rs.
/// GIF uses only the fully opaque and transparent cases.
fn over(src: t.Pixel, dst: t.Pixel) t.Pixel {
    if (src[3] == 0) return dst;
    if (src[3] == 255 or dst[3] == 0) return src;
    const sa: u32 = src[3];
    // Round the retained destination alpha to nearest, then bias the
    // fixed-point reciprocal up before converting back to straight RGB.
    const da = (@as(u32, dst[3]) * (255 - sa) + 127) / 255;
    const alpha = sa + da;
    const scale = (@as(u32, 1) << 24) / alpha + 1;
    var result: t.Pixel = .{ 0, 0, 0, @intCast(alpha) };
    for (0..3) |i| result[i] = @intCast(((src[i] * sa + dst[i] * da) * scale) >> 24);
    return result;
}
