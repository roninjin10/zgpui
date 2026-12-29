//! Optical-size-aware font caching, measurement and bitmap drawing.
//! Apache-2.0 Zig rewrite of crates/gpui_platform_apple/src/text_system.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const macos = @import("builtin").os.tag == .macos;
const cf = @import("native.zig");
const Ref = cf.Ref;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const p = @import("../text_system/platform.zig");
const color = @import("../color.zig");
const Bounds = g.Bounds(g.DevicePixels);

pub const Key = struct {
    id: f.FontId,
    bits: u32,

    pub fn init(id: f.FontId, size: g.Pixels) Key {
        return .{ .id = id, .bits = @bitCast(size.value) };
    }
};

pub const max_sized_fonts = 256;

/// All lookups retain the result while holding the cache lock. A concurrent
/// animation can therefore evict the cache during either layout or drawing.
pub const SizedFonts = struct {
    lock: std.Io.RwLock = .init,
    fonts: std.AutoHashMapUnmanaged(Key, Ref) = .empty,

    pub fn deinit(self: *SizedFonts, a: Allocator) void {
        self.clear();
        self.fonts.deinit(a);
    }

    pub fn clear(self: *SizedFonts) void {
        var values = self.fonts.valueIterator();
        while (values.next()) |font| cf.CFRelease(font.*);
        self.fonts.clearRetainingCapacity();
    }

    pub fn lookup(self: *SizedFonts, io: std.Io, key: Key) ?Ref {
        self.lock.lockSharedUncancelable(io);
        defer self.lock.unlockShared(io);
        return cf.CFRetain(self.fonts.get(key) orelse return null);
    }

    pub fn insert(self: *SizedFonts, a: Allocator, io: std.Io, key: Key, base: Ref) !Ref {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.fonts.get(key)) |font| return cf.CFRetain(font);
        if (self.fonts.count() >= max_sized_fonts) self.clear();
        try self.fonts.ensureUnusedCapacity(a, 1);
        const size: f32 = @bitCast(key.bits);
        const font = cf.CTFontCreateCopyWithAttributes(base, size, null, null) orelse return error.InvalidFont;
        self.fonts.putAssumeCapacityNoClobber(key, font);
        return cf.CFRetain(font);
    }
};

pub fn validateSize(size: g.Pixels) !void {
    if (!std.math.isFinite(size.value) or size.value < 0) return error.InvalidFontSize;
}

pub fn glyphIndex(id: f.GlyphId) !u16 {
    if (id.value >= 0xffff) return error.InvalidGlyphId;
    return @intCast(id.value);
}

pub fn validate(params: f.RenderGlyphParams) !void {
    try validateSize(params.font_size);
    _ = try glyphIndex(params.glyph_id);
    if (!std.math.isFinite(params.scale_factor) or params.scale_factor <= 0) return error.InvalidScaleFactor;
}

fn coordinate(value: f64) !i32 {
    if (!std.math.isFinite(value) or value < std.math.minInt(i32) or value > std.math.maxInt(i32))
        return error.InvalidGlyphBounds;
    return @intFromFloat(value);
}

/// Measure the exact font used to draw, round outwards after flipping the
/// y axis, and keep a pixel on each side for antialiasing.
pub fn bounds(native: Ref, params: f.RenderGlyphParams) !Bounds {
    const glyph = try glyphIndex(params.glyph_id);
    const rect = cf.CTFontGetBoundingRectsForGlyphs(native, 0, &.{glyph}, null, 1);
    const scale: f64 = params.scale_factor;
    const left = try coordinate(@floor(rect.origin.x * scale) - 1);
    const right = try coordinate(@ceil((rect.origin.x + rect.size.width) * scale) + 1);
    const top = try coordinate(@floor(-(rect.origin.y + rect.size.height) * scale) - 1);
    const bottom = try coordinate(@ceil(-rect.origin.y * scale) + 1);
    const width = std.math.sub(i32, right, left) catch return error.InvalidGlyphBounds;
    const height = std.math.sub(i32, bottom, top) catch return error.InvalidGlyphBounds;
    return .{ .origin = .{ .x = .init(left), .y = .init(top) }, .size = .{ .width = .init(width), .height = .init(height) } };
}

pub fn draw(a: Allocator, native: Ref, params: f.RenderGlyphParams, box: Bounds) !p.RasterizedGlyph {
    if (box.size.width.value <= 0 or box.size.height.value <= 0) return error.EmptyGlyphBounds;
    const width = std.math.add(i32, box.size.width.value, @intFromBool(params.subpixel_variant.x > 0)) catch return error.InvalidGlyphBounds;
    const height = std.math.add(i32, box.size.height.value, @intFromBool(params.subpixel_variant.y > 0)) catch return error.InvalidGlyphBounds;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride = if (params.is_emoji) w * 4 else w;
    const len = std.math.mul(usize, stride, h) catch return error.InvalidGlyphBounds;
    if (len > std.math.maxInt(isize)) return error.InvalidGlyphBounds;
    const data = try a.alloc(u8, len);
    errdefer a.free(data);
    @memset(data, 0);
    {
        // An alpha-only bitmap has no color space. Emoji use 8-bit RGBA
        // premultiplied last, converted after Core Graphics releases the buffer.
        const space = if (params.is_emoji) cf.CGColorSpaceCreateDeviceRGB() orelse return error.OutOfMemory else null;
        defer if (space) |rgb| cf.CGColorSpaceRelease(rgb);
        const context = cf.CGBitmapContextCreate(data.ptr, w, h, 8, stride, space, if (params.is_emoji) 1 else 7) orelse return error.BitmapContextFailed;
        defer cf.CGContextRelease(context);
        const x: f64 = @floatFromInt(box.origin.x.value);
        const y: f64 = @floatFromInt(@as(i64, box.origin.y.value) + box.size.height.value);
        cf.CGContextTranslateCTM(context, -x, y);
        cf.CGContextScaleCTM(context, params.scale_factor, params.scale_factor);
        cf.CGContextSetTextDrawingMode(context, 0);
        cf.CGContextSetAllowsAntialiasing(context, true);
        cf.CGContextSetShouldAntialias(context, true);
        cf.CGContextSetAllowsFontSubpixelPositioning(context, true);
        cf.CGContextSetShouldSubpixelPositionFonts(context, true);
        cf.CGContextSetAllowsFontSubpixelQuantization(context, false);
        cf.CGContextSetShouldSubpixelQuantizeFonts(context, false);
        if (macos and params.dilation > 0) {
            cf.CGContextSetShouldSmoothFonts(context, true);
            cf.CGContextSetGrayFillColor(context, @as(f64, @floatFromInt(params.dilation)) * 0.25, 1);
        } else cf.CGContextSetGrayFillColor(context, 0, 1);
        const position = cf.Point{
            .x = @as(f32, @floatFromInt(params.subpixel_variant.x)) / f.SUBPIXEL_VARIANTS_X / params.scale_factor,
            .y = @as(f32, @floatFromInt(params.subpixel_variant.y)) / f.SUBPIXEL_VARIANTS_X / params.scale_factor,
        };
        cf.CTFontDrawGlyphs(native, &.{try glyphIndex(params.glyph_id)}, &.{position}, 1, context);
    }
    if (params.is_emoji) {
        for (std.mem.bytesAsSlice([4]u8, data)) |*pixel| color.swapRgbaPaToBgra(pixel);
    }
    return .{ .size = .{ .width = .init(width), .height = .init(height) }, .data = data };
}

fn smoothingAllowed() bool {
    const key = cf.string("AppleFontSmoothing") catch return true;
    defer cf.CFRelease(key);
    const value = cf.CFPreferencesCopyAppValue(key, cf.kCFPreferencesCurrentApplication) orelse return true;
    defer cf.CFRelease(value);
    if (cf.CFGetTypeID(value) != cf.CFNumberGetTypeID()) return true;
    var number: i64 = undefined;
    return cf.CFNumberGetValue(value, 4, &number) == 0 or number != 0;
}

var smoothing: std.atomic.Value(u8) = .init(0);

pub fn dilation(foreground: f.Hsla) u8 {
    if (!macos) return 0;
    var status = smoothing.load(.acquire);
    if (status == 0) {
        const first: u8 = if (smoothingAllowed()) 1 else 2;
        status = smoothing.cmpxchgStrong(0, first, .acq_rel, .acquire) orelse first;
    }
    if (status == 2) return 0;
    const rgb = foreground.toRgb();
    const luminance = 0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b;
    return @intFromFloat(@min(4, @max(0, @floor(4 * luminance + 0.5))));
}
