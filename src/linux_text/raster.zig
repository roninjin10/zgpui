//! GPUI Linux text measurement and rasterization. Apache-2.0 Zig rewrite of
//! crates/gpui_renderer_wgpu/src/cosmic_text_system.rs at 8033604e and
//! Swash src/scale/{mod,hinting_cache,bitmap/mod}.rs and src/strike.rs
//! (Copyright 2020 Chad Brokaw). GPUI pins Swash 0.2.10 with Zeno 0.3.3.
//! FreeType supplies variation-aware hinted points and decodes native strikes.
//! The outline rasterizer, placement, layer composition and atlas packing
//! are implemented in Zig. No borrowed slot data survives another glyph load.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const p = @import("../text_system/platform.zig");
const ot = @import("../font/opentype.zig");
const n = @import("native.zig");
const cov = @import("coverage.zig");
const State = @import("fonts.zig").State;
const Bounds = g.Bounds(g.DevicePixels);

const no_scale = 1;
const no_bitmap = 1 << 3;
const force_autohint = 1 << 5;
const bitmap_only = 1 << 14;
const no_autohint = 1 << 15;
const load_color = 1 << 20;
const no_svg = 1 << 24;
const light = 1;
const lcd = 3;

// Public FT_GlyphSlotRec through its FT_Outline (freetype.h, ftimage.h).
// The existing binding ends at bitmap_top, just before this aligned member.
// Read only after a successful FT_Load_Glyph with format FT_GLYPH_FORMAT_OUTLINE.
const OutlineSlot = extern struct {
    prefix: n.Slot,
    outline: extern struct {
        contour_count: u16,
        point_count: u16,
        points: ?[*]const n.Vector,
        tags: ?[*]const u8,
        ends: ?[*]const u16,
        flags: c_int,
    },

    fn view(slot: *const n.Slot) !cov.Outline {
        if (slot.format != n.tag("outl")) return error.NoScalableOutline;
        const full: *const OutlineSlot = @ptrCast(slot);
        const raw = full.outline;
        if (raw.point_count == 0 and raw.contour_count == 0)
            return .{ .points = &.{}, .tags = &.{}, .ends = &.{} };
        if (raw.contour_count == 0 or raw.contour_count > raw.point_count or
            raw.points == null or raw.tags == null or raw.ends == null) return error.InvalidOutline;
        return .{
            .points = raw.points.?[0..raw.point_count],
            .tags = raw.tags.?[0..raw.point_count],
            .ends = raw.ends.?[0..raw.contour_count],
        };
    }
};

fn nativeSuccess(status: c_int) !bool {
    if (status & 0xff == 0x40) return error.OutOfMemory;
    return status == 0;
}

fn outline(ft: *const n.FreeType, face: *n.Face, glyph: u32, flags: i32) !cov.Outline {
    if (!try nativeSuccess(ft.Load_Glyph(face, glyph, flags | no_bitmap | no_svg)))
        return error.NoScalableOutline;
    return OutlineSlot.view(face.glyph);
}

/// The v0 layer list is also present in some COLRv1 fonts. Swash ignores
/// v1-only paint graphs and uses the first CPAL palette for v0 layers.
fn colorLayers(dir: ot.Directory, id: u16) ?[]const u8 {
    const colr = dir.table("COLR".*) orelse return null;
    if (colr.len < 14) return null;
    const bases = ot.records(colr, ot.be32(colr, 4), ot.be16(colr, 2), 6) orelse return null;
    const index = ot.glyphRecord(bases, 6, id) orelse return null;
    const first: usize = ot.be16(bases, index * 6 + 2);
    const count = ot.be16(bases, index * 6 + 4);
    if (count == 0) return null;
    const layers = ot.records(colr, ot.be32(colr, 8), ot.be16(colr, 12), 4) orelse return null;
    return ot.records(layers, first * 4, count, 4);
}

fn paletteColor(palette: ?[]const u8, index: u16) [4]u8 {
    const foreground = [4]u8{ 128, 128, 128, 255 };
    const cpal = palette orelse return foreground;
    if (index == 0xffff or cpal.len < 14 or ot.be16(cpal, 4) == 0) return foreground;
    if (index >= ot.be16(cpal, 2)) return @splat(0);
    const colors = ot.records(cpal, ot.be32(cpal, 8), ot.be16(cpal, 6), 4) orelse return @splat(0);
    const pos = (@as(usize, ot.be16(cpal, 12)) + index) * 4;
    if (pos + 4 > colors.len) return @splat(0);
    // CPAL and the final atlas both use BGRA.
    return colors[pos..][0..4].*;
}

fn layerBounds(ft: *const n.FreeType, face: *n.Face, layers: []const u8, flags: i32) !?cov.Box {
    var result: ?cov.Box = null;
    for (0..layers.len / 4) |i| {
        const path = try outline(ft, face, ot.be16(layers, i * 4), flags);
        const box = try path.bounds(if (flags & no_scale != 0) 1 else 64) orelse continue;
        result = if (result) |b| b.combine(box) else box;
    }
    return result;
}

/// Measure the control box in design units, independent of any pending
/// raster size. Empty scalable glyphs such as spaces have a valid zero box.
pub fn typographicBounds(state: *State, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
    const font = try state.get(id);
    try font.face.checkGlyph(glyph);
    const ft = &state.api.ft;
    const face = try font.scaler(state);
    ft.Set_Transform(face, null, null);
    const dir = ot.Directory.init(font.face.file.data, font.face.file.index) orelse return error.InvalidFontData;
    if (colorLayers(dir, @intCast(glyph.value))) |layers| {
        if (layerBounds(ft, face, layers, no_scale)) |box| {
            return if (box) |b| .fromCorners(b.min, b.max) else .{};
        } else |err| switch (err) {
            error.NoScalableOutline, error.InvalidOutline => {},
            else => return err,
        }
    }
    const path = try outline(ft, face, glyph.value, no_scale);
    const box = try path.bounds(1) orelse return .{};
    return .fromCorners(box.min, box.max);
}

/// Pending atlas pixels, owned by the allocator passed to render.
pub const Image = struct {
    params: f.RenderGlyphParams,
    bounds: Bounds,
    data: []u8,

    fn init(params: f.RenderGlyphParams, place: cov.Placement, data: []u8) Image {
        return .{
            .params = params,
            .bounds = .{
                .origin = .{ .x = .init(place.left), .y = .init(-place.top) },
                .size = .{ .width = .init(@intCast(place.width)), .height = .init(@intCast(place.height)) },
            },
            .data = data,
        };
    }

    pub fn deinit(self: *Image, a: Allocator) void {
        a.free(self.data);
        self.* = undefined;
    }
};

const Metrics = struct {
    pixels: f32,
    size: c_long,
    offset: cov.Point,
    hint_flags: i32,

    fn init(params: f.RenderGlyphParams, dir: ot.Directory) !Metrics {
        const scale = params.scale_factor;
        if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidScaleFactor;
        const pixels = params.font_size.value * scale;
        if (!std.math.isFinite(pixels) or pixels < 0 or pixels > 65535) return error.InvalidFontSize;
        const offset = cov.Point.init(
            @as(f32, @floatFromInt(params.subpixel_variant.x)) / f.SUBPIXEL_VARIANTS_X / scale,
            @as(f32, @floatFromInt(params.subpixel_variant.y)) / f.SUBPIXEL_VARIANTS_Y / scale,
        );
        if (!std.math.isFinite(offset.x) or !std.math.isFinite(offset.y) or
            offset.x >= 8388608 or offset.y >= 8388608) return error.InvalidGlyphBounds;

        // Swash requests smooth, horizontal LCD hinting with linear metrics
        // for both formats. Skrifa's AutoFallback selects the interpreter
        // for CFF and instructed TrueType. For uninstructed glyf, LIGHT
        // preserves horizontal spacing in FreeType's automatic hinter.
        const maxp = dir.table("maxp".*) orelse &.{};
        const automatic = dir.table("glyf".*) != null and
            (maxp.len < 28 or ot.be16(maxp, 26) == 0) and
            (dir.table("fpgm".*) orelse @as([]const u8, &.{})).len == 0 and
            (dir.table("prep".*) orelse @as([]const u8, &.{})).len == 0;
        const head = dir.table("head".*) orelse &.{};
        const integral = !automatic and head.len >= 18 and ot.be16(head, 16) & 8 != 0 and dir.table("glyf".*) != null;
        // Skrifa truncates ppem * 64, except for FORCE_INTEGER_PPEM where
        // it rounds to 26.6 before rounding to the nearest whole pixel.
        const size = if (integral) @round(@round(pixels * 64) / 64) * 64 else @trunc(pixels * 64);
        return .{
            .pixels = pixels,
            .size = @intFromFloat(@max(1, size)),
            .offset = offset,
            .hint_flags = if (automatic) force_autohint | (light << 16) else no_autohint | (lcd << 16),
        };
    }
};

// Swash composites coverage into the destination using integer /256
// operations, even at full opacity. Clip each edge of the layer separately.
fn blit(data: []u8, dest: cov.Placement, mask: cov.Mask, color: [4]u8) void {
    const src = mask.placement;
    const dx = src.left - dest.left;
    const dy = dest.top - src.top;
    const sx: usize = @intCast(@max(0, -dx));
    const sy: usize = @intCast(@max(0, -dy));
    const tx: usize = @intCast(@max(0, dx));
    const ty: usize = @intCast(@max(0, dy));
    if (sx >= src.width or sy >= src.height or tx >= dest.width or ty >= dest.height) return;
    const w = @min(src.width - sx, dest.width - tx);
    const h = @min(src.height - sy, dest.height - ty);
    for (0..h) |y| {
        for (0..w) |x| {
            const alpha = (@as(u32, mask.data[(y + sy) * src.width + x + sx]) * color[3]) >> 8;
            if (alpha == 0) continue;
            const pos = ((y + ty) * dest.width + x + tx) * 4;
            for (data[pos..][0..4], 0..) |*d, channel| {
                const value = if (channel == 3) 255 else color[channel];
                d.* = @intCast(((255 - alpha) * d.* + alpha * value) >> 8);
            }
        }
    }
}

fn renderLayers(a: Allocator, ft: *const n.FreeType, face: *n.Face, dir: ot.Directory, layers: []const u8, metrics: Metrics, params: f.RenderGlyphParams) !?Image {
    // Measure first, then reuse the native slot and at most one layer mask.
    const box = try layerBounds(ft, face, layers, metrics.hint_flags) orelse return null;
    const dest = try box.colorPlacement(metrics.offset);
    if (dest.width == 0 or dest.height == 0) return null;
    const data = try a.alloc(u8, try dest.byteCount(4));
    errdefer a.free(data);
    @memset(data, 0);
    const palette = dir.table("CPAL".*);
    for (0..layers.len / 4) |i| {
        const path = try outline(ft, face, ot.be16(layers, i * 4), metrics.hint_flags);
        var mask = try path.render(a, metrics.offset, .alpha) orelse continue;
        defer mask.deinit(a);
        blit(data, dest, mask, paletteColor(palette, ot.be16(layers, i * 4 + 2)));
    }
    return Image.init(params, dest, data);
}

/// FreeType's pitch is signed, and padded rows are common for packed strikes.
const Bitmap = struct {
    bits: n.Bitmap,
    width: usize,
    stride: usize,

    fn init(bits: n.Bitmap) !Bitmap {
        const w: usize = bits.width;
        const stride: usize = @abs(bits.pitch);
        if (w == 0 or bits.rows == 0 or stride == 0 or bits.buffer == null) return error.InvalidBitmap;
        if (bits.rows > std.math.maxInt(isize) / stride) return error.InvalidBitmap;
        const minimum: usize = switch (bits.pixel_mode) {
            1 => (w - 1) / 8 + 1,
            2, 5 => w,
            3 => (w - 1) / 4 + 1,
            4 => (w - 1) / 2 + 1,
            7 => std.math.mul(usize, w, 4) catch return error.InvalidBitmap,
            else => return error.UnsupportedBitmap,
        };
        if (stride < minimum or (bits.pixel_mode == 5 and w % 3 != 0))
            return error.InvalidBitmap;
        const width = if (bits.pixel_mode == 5) w / 3 else w;
        if (width > std.math.maxInt(u32) / bits.rows) return error.InvalidBitmap;
        return .{ .bits = bits, .width = width, .stride = stride };
    }

    /// Return premultiplied BGRA. LCD red coverage sits in the first
    /// FreeType byte and the third BGRA byte.
    fn pixel(self: Bitmap, x: usize, y: usize, emoji: bool) [4]u8 {
        const row = if (self.bits.pitch < 0) self.bits.rows - 1 - y else y;
        const src = self.bits.buffer.? + row * self.stride;
        const alpha: u8 = switch (self.bits.pixel_mode) {
            1 => if (src[x / 8] & (@as(u8, 128) >> @intCast(x % 8)) != 0) 255 else 0,
            2 => if (self.bits.num_grays <= 1 or self.bits.num_grays == 256) src[x] else @intCast(@min(255, @as(u16, src[x]) * 255 / (self.bits.num_grays - 1))),
            3 => ((src[x / 4] >> @intCast(6 - (x % 4) * 2)) & 3) * 85,
            4 => ((src[x / 2] >> @intCast(4 - (x % 2) * 4)) & 15) * 17,
            5 => {
                const rgb = src[x * 3 ..][0..3];
                return .{ rgb[2], rgb[1], rgb[0], @max(rgb[0], rgb[1], rgb[2]) };
            },
            7 => return src[x * 4 ..][0..4].*,
            else => unreachable,
        };
        return if (emoji) .{ 0, 0, 0, alpha } else @splat(alpha);
    }

    // Straight color is required before the alpha-weighted Mitchell passes.
    fn straight(self: Bitmap, x: usize, y: usize, emoji: bool) [4]u8 {
        var out = self.pixel(x, y, emoji);
        if (self.bits.pixel_mode == 7 and out[3] != 0) {
            for (out[0..3]) |*v| v.* = @intCast(@min(255, (@as(u32, v.*) * 255 + out[3] / 2) / out[3]));
        }
        return out;
    }

    // Preserve the native single-texel reduction. Integrate the entire
    // strike before unpremultiplication, without truncating between passes.
    fn average(self: Bitmap, emoji: bool) [4]u8 {
        var sums: [4]u64 = @splat(0);
        for (0..self.bits.rows) |y| {
            for (0..self.width) |x| {
                const sample = self.pixel(x, y, emoji);
                for (&sums, sample) |*sum, value| sum.* += value;
            }
        }
        const area = self.width * self.bits.rows;
        var out: [4]u8 = undefined;
        for (&out, sums) |*value, sum| value.* = @intCast((sum + area / 2) / area);
        if (self.bits.pixel_mode == 7 and sums[3] != 0) {
            for (out[0..3], sums[0..3]) |*v, sum| v.* = @intCast(@min(255, (sum * 255 + sums[3] / 2) / sums[3]));
        }
        return out;
    }

    // Swash quantizes the horizontal pass to bytes before the vertical pass.
    fn resize(self: Bitmap, a: Allocator, pixels: []u8, place: cov.Placement, channels: usize, emoji: bool) !void {
        const width = place.width;
        const height = place.height;
        if (width == 1 and height == 1) {
            storePixel(pixels, 0, channels, self.average(emoji));
            return;
        }
        const count = std.math.mul(usize, width, self.bits.rows) catch return error.InvalidGlyphBounds;
        if (count > std.math.maxInt(isize) / 4) return error.InvalidGlyphBounds;
        const tmp = try a.alloc([4]u8, count);
        defer a.free(tmp);
        const color = self.bits.pixel_mode == 7;
        for (0..width) |x| {
            const filter = Weights.init(self.width, width, x);
            for (0..self.bits.rows) |y| {
                var sum: Accumulator = .{};
                for (filter.values[0..filter.len], 0..) |weight, i|
                    sum.add(self.straight(filter.start + i, y, emoji), weight);
                tmp[y * width + x] = sum.result(filter.inverse);
            }
        }
        for (0..height) |y| {
            const filter = Weights.init(self.bits.rows, height, y);
            for (0..width) |x| {
                var sum: Accumulator = .{};
                for (filter.values[0..filter.len], 0..) |weight, i|
                    sum.add(tmp[(filter.start + i) * width + x], weight);
                const pixel_value = sum.result(filter.inverse);
                const alpha = pixel_value[3];
                storePixel(pixels, y * width + x, channels, if (color) pixel_value else if (emoji) .{ 0, 0, 0, alpha } else @splat(alpha));
            }
        }
    }
};

const Weights = struct {
    start: usize,
    len: usize,
    values: [64]f32 = undefined,
    inverse: f32 = 0,

    fn mitchell(distance: f32) f32 {
        const x = @abs(distance);
        if (x < 1) return @abs((16 + x * x * (21 * x - 36)) / 18);
        if (x < 2) return @abs((32 + x * (-60 + x * (36 - 7 * x))) / 18);
        return 0;
    }

    fn init(source: usize, target: usize, index: usize) Weights {
        const ratio = @as(f32, @floatFromInt(source)) / @as(f32, @floatFromInt(target));
        const scale = @max(1, ratio);
        const center = (@as(f32, @floatFromInt(index)) + 0.5) * ratio;
        var first = @min(source - 1, @as(usize, @intFromFloat(@max(0, @floor(center - 2 * scale)))));
        var end = @min(source, @max(first + 1, @as(usize, @intFromFloat(@ceil(center + 2 * scale)))));
        if (end - first > 64) {
            const trim = (end - first - 64 + 1) / 2;
            first += trim;
            end -= trim;
        }
        var weights = Weights{ .start = first, .len = end - first };
        const inverse = 1 / scale;
        var sum: f32 = 0;
        for (weights.values[0..weights.len], first..) |*weight, i| {
            weight.* = mitchell((@as(f32, @floatFromInt(i)) - (center - 0.5)) * inverse);
            sum += weight.*;
        }
        weights.inverse = 1 / sum;
        return weights;
    }
};

const Accumulator = struct {
    values: [4]f32 = @splat(0),

    fn add(self: *Accumulator, pixel: [4]u8, weight: f32) void {
        const unit: f32 = 1.0 / 255.0;
        const alpha = @as(f32, @floatFromInt(pixel[3])) * unit;
        for (self.values[0..3], pixel[0..3]) |*sum, value|
            sum.* += @as(f32, @floatFromInt(value)) * unit * weight * alpha;
        self.values[3] += alpha * weight;
    }

    fn result(self: Accumulator, inverse: f32) [4]u8 {
        if (self.values[3] == 0) return @splat(0);
        const scale = 1 / self.values[3];
        var out: [4]u8 = undefined;
        for (&out, self.values, 0..) |*dst, value, i| {
            const component = value * (if (i == 3) inverse else scale);
            dst.* = @intFromFloat(std.math.clamp(component * 255, 0, 255));
        }
        return out;
    }
};

fn storePixel(bytes: []u8, i: usize, channels: usize, pixel: [4]u8) void {
    if (channels == 1) {
        bytes[i] = pixel[3];
    } else {
        bytes[i * 4 ..][0..4].* = pixel;
    }
}

fn coord(value: f32) !i32 {
    if (!std.math.isFinite(value) or value <= -2147483648.0 or value >= 2147483648.0) return error.InvalidGlyphBounds;
    return @intFromFloat(value);
}

fn copyBitmap(a: Allocator, slot: *const n.Slot, ratio: f32, top_adjust: i32, params: f.RenderGlyphParams) !?Image {
    if (slot.bitmap.width == 0 or slot.bitmap.rows == 0) return null;
    if (ratio <= 0 or !std.math.isFinite(ratio)) return error.InvalidGlyphBounds;
    const bitmap = try Bitmap.init(slot.bitmap);
    if (bitmap.width > std.math.maxInt(i32) or slot.bitmap.rows > std.math.maxInt(i32))
        return error.InvalidGlyphBounds;
    const place = cov.Placement{
        .width = if (ratio == 1) bitmap.width else @intCast(try coord(@as(f32, @floatFromInt(bitmap.width)) * ratio)),
        .height = if (ratio == 1) slot.bitmap.rows else @intCast(try coord(@as(f32, @floatFromInt(slot.bitmap.rows)) * ratio)),
        .left = try coord(@as(f32, @floatFromInt(slot.bitmap_left)) * ratio),
        .top = try coord(@as(f32, @floatFromInt(@as(i64, slot.bitmap_top) + top_adjust)) * ratio),
    };
    if (place.width == 0 or place.height == 0) return null;
    const channels: usize = if (params.is_emoji or params.subpixel_rendering) 4 else 1;
    const bytes = try a.alloc(u8, try place.byteCount(channels));
    errdefer a.free(bytes);
    if (ratio == 1) {
        for (0..place.height) |y| {
            for (0..place.width) |x|
                storePixel(bytes, y * place.width + x, channels, bitmap.straight(x, y, params.is_emoji));
        }
    } else try bitmap.resize(a, bytes, place, channels, params.is_emoji);
    return Image.init(params, place, bytes);
}

fn loadNative(ft: *const n.FreeType, face: *n.Face, id: u32, flags: i32, mode: c_int) !bool {
    if (!try nativeSuccess(ft.Load_Glyph(face, id, flags | no_svg))) return false;
    return face.glyph.format == n.tag("bits") or try nativeSuccess(ft.Render_Glyph(face.glyph, mode));
}

/// For color glyphs Swash takes the first covered strike at least as large
/// as the truncated ppem, then the last covered smaller strike. An exact
/// alpha strike can still need resampling at a fractional pixel size.
fn strike(a: Allocator, ft: *const n.FreeType, face: *n.Face, metrics: Metrics, params: f.RenderGlyphParams, apple: bool) !?Image {
    if (face.strike_count <= 0 or face.strikes == null) return null;
    const count: usize = @intCast(face.strike_count);
    const requested: c_long = @intFromFloat(metrics.pixels);
    const color = params.is_emoji;
    const passes: usize = if (color) 2 else 1;
    for (0..passes) |pass| {
        for (0..count) |j| {
            const i = if (pass == 0) j else count - 1 - j;
            const ppem = face.strikes[i].y_ppem >> 6;
            if (ppem <= 0 or ppem > 65535) continue;
            if (color) {
                if ((ppem < requested) != (pass != 0)) continue;
            } else if (ppem != requested) continue;
            if (!try nativeSuccess(ft.Select_Size(face, @intCast(i)))) continue;
            const flags: i32 = if (color) bitmap_only | load_color else bitmap_only;
            if (!try nativeSuccess(ft.Load_Glyph(face, params.glyph_id.value, flags | no_svg))) continue;
            const slot = face.glyph;
            if (slot.format != n.tag("bits") or slot.bitmap.width == 0 or slot.bitmap.rows == 0) continue;
            const em: f32 = @floatFromInt(ppem);
            const adjust: i32 = if (apple and face.units != 0 and slot.bitmap_top == slot.bitmap.rows)
                @intFromFloat(@round(-100 * (em / @as(f32, @floatFromInt(face.units)))))
            else
                0;
            return copyBitmap(a, slot, metrics.pixels / em, adjust, params);
        }
    }
    return null;
}

fn renderOutline(a: Allocator, ft: *const n.FreeType, face: *n.Face, metrics: Metrics, params: f.RenderGlyphParams) !?Image {
    const path = try outline(ft, face, params.glyph_id.value, metrics.hint_flags);
    const format: cov.Format = if (params.subpixel_rendering) .subpixel else if (params.is_emoji) .black else .alpha;
    const mask = try path.render(a, metrics.offset, format) orelse return null;
    return Image.init(params, mask.placement, mask.data);
}

// Preserve the native renderer for outlines the driver cannot expose or
// decompose. Only this path quantizes the phase to an FT_Vector.
fn nativeFallback(a: Allocator, ft: *const n.FreeType, face: *n.Face, metrics: Metrics, params: f.RenderGlyphParams, color: bool) !?Image {
    const delta = n.Vector{
        .x = try coord(@round(metrics.offset.x * 64)),
        .y = try coord(@round(metrics.offset.y * 64)),
    };
    ft.Set_Transform(face, null, &delta);
    defer ft.Set_Transform(face, null, null);
    const id = params.glyph_id.value;
    if (color) {
        if (!try loadNative(ft, face, id, load_color | no_bitmap, 0) or face.glyph.bitmap.pixel_mode != 7) return null;
    } else {
        const mode: c_int = if (params.subpixel_rendering and !params.is_emoji) lcd else 0;
        if (!try loadNative(ft, face, id, no_bitmap | (mode << 16), mode)) {
            if (mode != lcd or !try loadNative(ft, face, id, no_bitmap, 0)) return null;
        }
    }
    return copyBitmap(a, face.glyph, 1, 0, params);
}

/// GPUI's source order is color layers, best-fit color strike, then outline
/// for emoji. Other glyphs prefer an exact alpha strike over the outline.
pub fn render(state: *State, a: Allocator, params: f.RenderGlyphParams) !?Image {
    const font = try state.get(params.font_id);
    try font.face.checkGlyph(params.glyph_id);
    const dir = ot.Directory.init(font.face.file.data, font.face.file.index) orelse return error.InvalidFontData;
    const metrics = try Metrics.init(params, dir);
    if (metrics.pixels == 0) return null;
    const face = try font.scaler(state);
    const ft = &state.api.ft;
    ft.Set_Transform(face, null, null);
    if (params.is_emoji) {
        if (colorLayers(dir, @intCast(params.glyph_id.value))) |layers| {
            if (try nativeSuccess(ft.Set_Char_Size(face, 0, metrics.size, 72, 72))) {
                const image = renderLayers(a, ft, face, dir, layers, metrics, params) catch |err| switch (err) {
                    error.NoScalableOutline, error.InvalidOutline => try nativeFallback(a, ft, face, metrics, params, true),
                    else => return err,
                };
                if (image != null) return image;
            }
        }
    }
    if (face.strike_count > 0) {
        const sbix = dir.table("sbix".*) != null;
        const available = if (params.is_emoji)
            sbix or (dir.table("CBLC".*) != null and dir.table("CBDT".*) != null)
        else
            dir.table("EBLC".*) != null and dir.table("EBDT".*) != null;
        if (available) {
            const apple = sbix and std.mem.eql(u8, font.face.family, "Apple Color Emoji");
            const image = strike(a, ft, face, metrics, params, apple) catch |err| switch (err) {
                error.InvalidBitmap, error.UnsupportedBitmap => null,
                else => return err,
            };
            if (image != null) return image;
        }
    }
    if (!try nativeSuccess(ft.Set_Char_Size(face, 0, metrics.size, 72, 72))) return null;
    return renderOutline(a, ft, face, metrics, params) catch |err| switch (err) {
        error.NoScalableOutline, error.InvalidOutline => return nativeFallback(a, ft, face, metrics, params, false),
        else => return err,
    };
}

/// Transfer a pending image when allocators match, otherwise copy it into
/// the caller's allocator. Reject stale bounds before exposing an atlas tile.
pub fn take(state: *State, pending: *?Image, a: Allocator, params: f.RenderGlyphParams, bounds: Bounds) !p.RasterizedGlyph {
    if (bounds.size.width.value <= 0 or bounds.size.height.value <= 0) return error.EmptyGlyphBounds;
    if (pending.*) |*image| {
        if (image.params.eql(params)) {
            if (!std.meta.eql(image.bounds, bounds)) return error.InvalidGlyphBounds;
            const bytes = if (a.ptr == state.allocator.ptr and a.vtable == state.allocator.vtable)
                image.data
            else blk: {
                const copy = try a.dupe(u8, image.data);
                image.deinit(state.allocator);
                break :blk copy;
            };
            pending.* = null;
            return .{ .size = bounds.size, .data = bytes };
        }
    }
    var image = try render(state, a, params) orelse return error.NoGlyphImage;
    errdefer image.deinit(a);
    if (!std.meta.eql(image.bounds, bounds)) return error.InvalidGlyphBounds;
    return .{ .size = bounds.size, .data = image.data };
}

test "Linux bitmap conversion handles negative pitch, padding, LCD, packed masks and resampling" {
    const t = std.testing;
    var bits = std.mem.zeroes(n.Bitmap);
    bits.buffer = &.{ 1, 2, 3, 0, 4, 5, 6, 0 };
    bits.width = 3;
    bits.rows = 2;
    bits.pitch = -4;
    bits.pixel_mode = 5;
    const rgb = try Bitmap.init(bits);
    try t.expectEqual([4]u8{ 6, 5, 4, 6 }, rgb.pixel(0, 0, false));
    try t.expectEqual([4]u8{ 3, 2, 1, 3 }, rgb.pixel(0, 1, false));
    bits.pixel_mode = 1;
    bits.width = 2;
    bits.rows = 1;
    bits.buffer = &.{ 128, 0, 0, 0 };
    const mask = try Bitmap.init(bits);
    try t.expectEqual([4]u8{ 0, 0, 0, 128 }, mask.average(true));
    bits.pixel_mode = 7;
    try t.expectError(error.InvalidBitmap, Bitmap.init(bits));
}

const test_color = @embedFile("../font/fixtures/GpuiTestColor.ttf");
const test_plex = @embedFile("fixtures/plex/IBMPlexSans-Regular.ttf");

fn testParams() f.RenderGlyphParams {
    return .{ .font_id = .init(0), .glyph_id = .init(1), .font_size = g.px(16), .scale_factor = 1 };
}

test "Linux raster sizing retains fractional phase and chooses hints independently of atlas format" {
    const t = std.testing;
    const instructed = ot.Directory.init(test_plex, 0).?;
    const automatic = ot.Directory.init(test_color, 0).?;
    var key = testParams();
    key.font_size = g.px(10.484375);
    key.scale_factor = 1.5;
    key.subpixel_variant = .init(1, 1);
    const metrics = try Metrics.init(key, instructed);
    try t.expectEqual(15.7265625, metrics.pixels);
    try t.expectEqual(16 * 64, metrics.size);
    try t.expectEqual(no_autohint | (lcd << 16), metrics.hint_flags);
    try t.expectEqual(@as(f32, 1.0 / 6.0), metrics.offset.x);
    try t.expectEqual(@as(f32, 2.0 / 3.0), metrics.offset.y);
    key.subpixel_rendering = true;
    try t.expectEqual(metrics, try Metrics.init(key, instructed));
    const auto = try Metrics.init(key, automatic);
    try t.expectEqual(1006, auto.size);
    try t.expectEqual(force_autohint | (light << 16), auto.hint_flags);
    key.scale_factor = 0;
    try t.expectError(error.InvalidScaleFactor, Metrics.init(key, automatic));
    key.scale_factor = 1e-20;
    try t.expectError(error.InvalidGlyphBounds, Metrics.init(key, automatic));
    key.scale_factor = 1;
    key.font_size = g.px(std.math.inf(f32));
    try t.expectError(error.InvalidFontSize, Metrics.init(key, automatic));
    try t.expectError(error.OutOfMemory, nativeSuccess(0x140));
    try t.expect(!try nativeSuccess(0x06));
}

test "Linux reads control bounds through the native slot prefix and converts the top bearing once" {
    const t = std.testing;
    var slot: OutlineSlot = undefined;
    slot.prefix.format = n.tag("outl");
    slot.outline = .{
        .contour_count = 1,
        .point_count = 3,
        .points = &.{ .{ .x = -48, .y = -32 }, .{ .x = 80, .y = 144 }, .{ .x = 144, .y = 0 } },
        .tags = &.{ 1, 0, 1 },
        .ends = &.{2},
        .flags = 0,
    };
    const path = try OutlineSlot.view(&slot.prefix);
    const design = (try path.bounds(1)).?;
    try t.expectEqual(cov.Point.init(-48, -32), design.min);
    try t.expectEqual(cov.Point.init(144, 144), design.max);
    const box = (try path.bounds(64)).?;
    const offset = cov.Point.init(0.5, 0.125);
    const place = try box.placement(offset);
    try t.expectEqual(cov.Placement{ .left = -1, .top = 3, .width = 4, .height = 4 }, place);
    try t.expectEqual(cov.Placement{ .left = -1, .top = 3, .width = 3, .height = 3 }, try box.colorPlacement(offset));
    const mask = (try path.render(t.allocator, offset, .alpha)).?;
    var image = Image.init(testParams(), mask.placement, mask.data);
    defer image.deinit(t.allocator);
    try t.expectEqual(-1, image.bounds.origin.x.value);
    try t.expectEqual(-3, image.bounds.origin.y.value);
    try t.expectEqual(16, image.data.len);
    slot.outline.points = null;
    try t.expectError(error.InvalidOutline, OutlineSlot.view(&slot.prefix));
    slot.prefix.format = n.tag("bits");
    try t.expectError(error.NoScalableOutline, OutlineSlot.view(&slot.prefix));
}

test "Linux color layers select palette zero and reproduce clipped Swash integer composition" {
    const t = std.testing;
    const dir = ot.Directory.init(test_color, 0).?;
    const records = colorLayers(dir, 1).?;
    try t.expectEqualSlices(u8, &.{ 0, 2, 0, 0 }, records);
    try t.expect(colorLayers(dir, 2) == null);
    const palette = dir.table("CPAL".*);
    const red = paletteColor(palette, 0);
    try t.expectEqual([4]u8{ 0, 0, 255, 255 }, red);
    try t.expectEqual([4]u8{ 128, 128, 128, 255 }, paletteColor(palette, 0xffff));
    try t.expectEqual([4]u8{ 0, 0, 0, 0 }, paletteColor(palette, 1));
    const dest = cov.Placement{ .left = 2, .top = 4, .width = 2, .height = 1 };
    var data: [8]u8 = @splat(0);
    var samples = [_]u8{ 5, 6, 7, 8, 255, 128 };
    const mask = cov.Mask{
        .placement = .{ .left = 1, .top = 5, .width = 3, .height = 2 },
        .data = &samples,
    };
    blit(&data, dest, mask, red);
    try t.expectEqualSlices(u8, &.{ 0, 0, 253, 253, 0, 0, 126, 126 }, &data);
    blit(&data, dest, mask, .{ 255, 0, 0, 128 });
    try t.expectEqualSlices(u8, &.{ 126, 0, 126, 253, 63, 0, 94, 157 }, &data);
}

fn scaledBitmapAllocations(a: Allocator) !void {
    var slot: n.Slot = undefined;
    slot.bitmap = std.mem.zeroes(n.Bitmap);
    slot.bitmap.buffer = &.{
        0, 0, 128, 128, 0, 0, 0, 0,
        0, 0, 128, 128, 0, 0, 0, 0,
    };
    slot.bitmap.width = 2;
    slot.bitmap.rows = 2;
    slot.bitmap.pitch = 8;
    slot.bitmap.pixel_mode = 7;
    slot.bitmap_top = 1;
    slot.bitmap_left = -1;
    var key = testParams();
    key.is_emoji = true;
    var image = (try copyBitmap(a, &slot, 1.75, 0, key)).?;
    defer image.deinit(a);
    try std.testing.expectEqual(3, image.bounds.size.width.value);
    try std.testing.expectEqual(3, image.bounds.size.height.value);
    try std.testing.expectEqual(-1, image.bounds.origin.x.value);
    try std.testing.expectEqual(-1, image.bounds.origin.y.value);
    try std.testing.expectEqual(36, image.data.len);
    const mid = image.data[4..8];
    try std.testing.expect(mid[2] >= 253 and mid[3] >= 62 and mid[3] <= 64);
    try std.testing.expect(image.data[3] > mid[3] and image.data[11] < mid[3]);
}

test "Linux Mitchell scaling keeps straight color at transparent edges and unwinds scratch allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scaledBitmapAllocations, .{});
    const weights = Weights.init(500, 2, 0);
    try std.testing.expect(weights.len <= 64);
    try std.testing.expect(weights.start + weights.len <= 500);
}

fn colorAllocations(a: Allocator, state: *State, key: f.RenderGlyphParams) !void {
    var image = (try render(state, a, key)) orelse return error.NoGlyphImage;
    defer image.deinit(a);
    var red = false;
    for (std.mem.bytesAsSlice([4]u8, image.data)) |pixel| {
        try std.testing.expectEqual(0, pixel[0]);
        try std.testing.expectEqual(0, pixel[1]);
        try std.testing.expectEqual(pixel[2], pixel[3]);
        if (pixel[2] == 253) red = true;
    }
    try std.testing.expect(red);
}

test "Linux native hinted outlines keep the same phase across scales, LCD green, and emoji fallback" {
    const t = std.testing;
    const a = t.allocator;
    var state = try State.init(a, t.io, "IBM Plex Sans", false);
    defer state.deinit();
    try state.addFonts(&.{ test_plex, test_color });
    var key = testParams();
    key.font_id = try state.select(f.font("IBM Plex Sans"));
    key.glyph_id = state.glyph(key.font_id, 'j').?;
    key.subpixel_variant.x = 1;
    key.scale_factor = 1.5;
    var plain = (try render(&state, a, key)).?;
    defer plain.deinit(a);
    try t.expect(plain.bounds.origin.y.value < 0);
    key.font_size = g.px(8);
    key.scale_factor = 3;
    key.subpixel_variant.x = 2;
    key.subpixel_rendering = true;
    var subpixel = (try render(&state, a, key)).?;
    defer subpixel.deinit(a);
    try t.expectEqual(plain.bounds, subpixel.bounds);
    for (std.mem.bytesAsSlice([4]u8, subpixel.data), plain.data) |pixel, alpha| {
        try t.expectEqual(alpha, pixel[1]);
        try t.expectEqual(0, pixel[3]);
    }
    key.subpixel_rendering = false;
    key.is_emoji = true;
    var black = (try render(&state, a, key)).?;
    defer black.deinit(a);
    try t.expectEqual(plain.bounds, black.bounds);
    for (std.mem.bytesAsSlice([4]u8, black.data), plain.data) |pixel, alpha|
        try t.expectEqual([4]u8{ 0, 0, 0, alpha }, pixel);

    key.font_id = try state.select(f.font("GpuiTestColor"));
    key.glyph_id = state.glyph(key.font_id, 'A').?;
    try t.checkAllAllocationFailures(a, colorAllocations, .{ &state, key });
}
