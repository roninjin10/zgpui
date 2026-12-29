//! FreeType outline and bitmap renderer, Apache-2.0 Zig rewrite of the glyph
//! measurement and raster paths in gpui_renderer_wgpu/src/cosmic_text_system.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const p = @import("../text_system/platform.zig");
const n = @import("native.zig");
const State = @import("fonts.zig").State;
const Bounds = g.Bounds(g.DevicePixels);

const no_scale = 1;
const no_bitmap = 1 << 3;
const bitmap_only = 1 << 14;
const load_color = 1 << 20;
const no_svg = 1 << 24;
const lcd = 3;

fn outline(ft: *const n.FreeType, face: *n.Face, glyph: u32) !g.Bounds(f32) {
    if (ft.Load_Glyph(face, glyph, no_scale | no_bitmap) != 0 or face.glyph.format != n.tag("outl"))
        return error.NoScalableOutline;
    const m = face.glyph.metrics;
    if (m.width == 0 and m.height == 0) return .{};
    return .{
        .origin = .{ .x = @floatFromInt(m.bearing_x), .y = @floatFromInt(m.bearing_y - m.height) },
        .size = .{ .width = @floatFromInt(m.width), .height = @floatFromInt(m.height) },
    };
}

/// Combine COLRv0 layers in design units. An empty scalable outline (space)
/// is a valid zero box and has a separate nonzero advance.
pub fn typographicBounds(state: *State, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
    const font = try state.get(id);
    try font.face.checkGlyph(glyph);
    const ft = &state.api.ft;
    const face = try font.scaler(state);
    ft.Set_Transform(face, null, null);
    var layers: n.LayerIterator = .{};
    var layer: u32 = undefined;
    var color: u32 = undefined;
    var result: ?g.Bounds(f32) = null;
    while (ft.Get_Color_Glyph_Layer(face, glyph.value, &layer, &color, &layers) != 0) {
        const box = try outline(ft, face, layer);
        if (box.size.width == 0 and box.size.height == 0) continue;
        result = if (result) |b| .fromCorners(
            .{ .x = @min(b.left(), box.left()), .y = @min(b.top(), box.top()) },
            .{ .x = @max(b.right(), box.right()), .y = @max(b.bottom(), box.bottom()) },
        ) else box;
    }
    return result orelse try outline(ft, face, glyph.value);
}

pub const Image = struct {
    params: f.RenderGlyphParams,
    bounds: Bounds,
    data: []u8,

    pub fn deinit(self: *Image, a: Allocator) void {
        a.free(self.data);
        self.* = undefined;
    }
};

/// FreeType's pitch is signed, and padded rows are common for packed strikes.
const Bitmap = struct {
    bits: n.Bitmap,
    width: usize,
    stride: usize,

    fn init(bits: n.Bitmap) !Bitmap {
        const w: usize = bits.width;
        const stride: usize = @abs(bits.pitch);
        const minimum: usize = switch (bits.pixel_mode) {
            1 => (w + 7) / 8,
            2, 5 => w,
            3 => (w + 3) / 4,
            4 => (w + 1) / 2,
            7 => w * 4,
            else => return error.UnsupportedBitmap,
        };
        if (stride < minimum or bits.buffer == null or (bits.pixel_mode == 5 and w % 3 != 0))
            return error.InvalidBitmap;
        return .{ .bits = bits, .width = if (bits.pixel_mode == 5) w / 3 else w, .stride = stride };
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

    // Integrate the source area of each destination pixel before
    // unpremultiplying. This preserves thin details in large emoji strikes.
    fn sample(self: Bitmap, x: usize, y: usize, width: usize, height: usize, emoji: bool) [4]u8 {
        if (self.width == width and self.bits.rows == height) return self.pixel(x, y, emoji);
        const x0 = x * self.width;
        const x1 = x0 + self.width;
        const y0 = y * self.bits.rows;
        const y1 = y0 + self.bits.rows;
        var sums: [4]u64 = @splat(0);
        for (y0 / height..(y1 - 1) / height + 1) |sy| {
            const dy = @min(y1, (sy + 1) * height) - @max(y0, sy * height);
            for (x0 / width..(x1 - 1) / width + 1) |sx| {
                const dx = @min(x1, (sx + 1) * width) - @max(x0, sx * width);
                const pixel_value = self.pixel(sx, sy, emoji);
                for (&sums, pixel_value) |*sum, value| sum.* += @as(u64, value) * dx * dy;
            }
        }
        const area = self.width * self.bits.rows;
        var out: [4]u8 = undefined;
        for (&out, sums) |*value, sum| value.* = @intCast((sum + area / 2) / area);
        return out;
    }
};

fn coord(value: f64) !i32 {
    if (!std.math.isFinite(value) or value < std.math.minInt(i32) or value > std.math.maxInt(i32)) return error.InvalidGlyphBounds;
    return @intFromFloat(@round(value));
}

fn copyBitmap(a: Allocator, slot: *const n.Slot, ratio: f64, params: f.RenderGlyphParams) !?Image {
    if (slot.bitmap.width == 0 or slot.bitmap.rows == 0) return null;
    const bitmap = try Bitmap.init(slot.bitmap);
    const width: usize = @intCast(@max(1, try coord(@as(f64, @floatFromInt(bitmap.width)) * ratio)));
    const height: usize = @intCast(@max(1, try coord(@as(f64, @floatFromInt(slot.bitmap.rows)) * ratio)));
    const channels: usize = if (params.is_emoji or params.subpixel_rendering) 4 else 1;
    const len = std.math.mul(usize, width * height, channels) catch return error.InvalidGlyphBounds;
    if (len > std.math.maxInt(isize)) return error.InvalidGlyphBounds;
    const left = try coord(@as(f64, @floatFromInt(slot.bitmap_left)) * ratio);
    const top = try coord(-@as(f64, @floatFromInt(slot.bitmap_top)) * ratio);
    const bytes = try a.alloc(u8, len);
    for (0..height) |y| {
        for (0..width) |x| {
            var pixel = bitmap.sample(x, y, width, height, params.is_emoji);
            const offset = (y * width + x) * channels;
            if (channels == 1) {
                bytes[offset] = pixel[3];
            } else {
                if (bitmap.bits.pixel_mode == 7 and pixel[3] != 0) {
                    for (pixel[0..3]) |*v| v.* = @intCast(@min(255, (@as(u32, v.*) * 255 + pixel[3] / 2) / pixel[3]));
                }
                bytes[offset..][0..4].* = pixel;
            }
        }
    }
    return .{
        .params = params,
        .bounds = .{
            .origin = .{ .x = .init(left), .y = .init(top) },
            .size = .{ .width = .init(@intCast(width)), .height = .init(@intCast(height)) },
        },
        .data = bytes,
    };
}

fn load(ft: *const n.FreeType, face: *n.Face, id: u32, flags: i32, mode: c_int) bool {
    if (ft.Load_Glyph(face, id, flags | no_svg) != 0) return false;
    return face.glyph.format == n.tag("bits") or ft.Render_Glyph(face.glyph, mode) == 0;
}

/// Render the measured pixels once. A color outline takes priority over a
/// bitmap strike. Ordinary masks use exact strikes or scalable hinted ink.
pub fn render(state: *State, a: Allocator, params: f.RenderGlyphParams) !?Image {
    const font = try state.get(params.font_id);
    try font.face.checkGlyph(params.glyph_id);
    const scale = params.scale_factor;
    if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidScaleFactor;
    const pixels = params.font_size.value * scale;
    if (!std.math.isFinite(pixels) or pixels < 0 or pixels > 65535) return error.InvalidFontSize;
    if (pixels == 0) return null;
    const size: c_long = @intFromFloat(@max(1, @round(pixels * 64)));
    const face = try font.scaler(state);
    const ft = &state.api.ft;
    const id = params.glyph_id.value;
    const delta = n.Vector{
        .x = try coord(64 * @as(f64, @floatFromInt(params.subpixel_variant.x)) / f.SUBPIXEL_VARIANTS_X / scale),
        .y = try coord(64 * @as(f64, @floatFromInt(params.subpixel_variant.y)) / f.SUBPIXEL_VARIANTS_Y / scale),
    };
    ft.Set_Transform(face, null, &delta);
    defer ft.Set_Transform(face, null, null);
    const color = params.is_emoji and font.face.info.isColorGlyph(params.glyph_id);
    const mode: c_int = if (params.subpixel_rendering and !params.is_emoji) lcd else 0;
    if (color) {
        var layer: u32 = undefined;
        var palette: u32 = undefined;
        var layers: n.LayerIterator = .{};
        if (ft.Get_Color_Glyph_Layer(face, id, &layer, &palette, &layers) != 0 and
            ft.Set_Char_Size(face, 0, size, 72, 72) == 0 and
            load(ft, face, id, load_color | no_bitmap, 0) and face.glyph.bitmap.pixel_mode == 7)
            return copyBitmap(a, face.glyph, 1, params);
    }
    if (face.strike_count > 0 and face.strikes != null) {
        var best: ?usize = null;
        var distance: u64 = std.math.maxInt(u64);
        for (0..@intCast(face.strike_count)) |i| {
            const ppem = face.strikes[i].y_ppem;
            if (ppem <= 0 or (!color and ppem != size)) continue;
            const diff = @abs(ppem - size);
            if (diff < distance) {
                distance = diff;
                best = i;
            }
        }
        if (best) |i| {
            const flags: i32 = if (color) bitmap_only | load_color else bitmap_only;
            if (ft.Select_Size(face, @intCast(i)) == 0 and load(ft, face, id, flags, 0) and face.glyph.bitmap.rows != 0) {
                const ratio = @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(face.strikes[i].y_ppem));
                return copyBitmap(a, face.glyph, ratio, params);
            }
        }
    }
    if (ft.Set_Char_Size(face, 0, size, 72, 72) != 0) return null;
    if (!load(ft, face, id, no_bitmap | (mode << 16), mode)) {
        if (mode != lcd or !load(ft, face, id, no_bitmap, 0)) return null;
    }
    return copyBitmap(a, face.glyph, 1, params);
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
    try t.expectEqual([4]u8{ 0, 0, 0, 128 }, mask.sample(0, 0, 1, 1, true));
    bits.pixel_mode = 7;
    try t.expectError(error.InvalidBitmap, Bitmap.init(bits));
}
