//! Native glyph analysis, ClearType textures and COLR layers. Zig rewrite
//! under Apache-2.0 of crates/gpui_platform_windows/src/direct_write.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const d = @import("native.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const p = @import("../text_system/platform.zig");
const Bounds = g.Bounds(g.DevicePixels);

/// The D3D renderer and CPU color compositor share these system settings.
pub const FontRenderingParams = struct {
    gamma_ratios: [4]f32,
    grayscale_enhanced_contrast: f32,
    subpixel_enhanced_contrast: f32,
    is_bgr: bool,

    fn read() !FontRenderingParams {
        const factory = try d.createFactory();
        defer d.release(factory);
        const raw = try d.out(d.Ptr, factory.v.rendering_params, .{factory});
        defer d.release(raw);
        const params = try d.query(d.RenderingParams, raw, &d.iid_params);
        defer d.release(params);
        return .{
            .gamma_ratios = p.getGammaCorrectionRatios(params.v.gamma(params)),
            .grayscale_enhanced_contrast = params.v.grayscale_contrast(params),
            .subpixel_enhanced_contrast = params.v.contrast(params),
            .is_bgr = params.v.geometry(params) == 2,
        };
    }
};

/// A process-wide immutable snapshot. Concurrent first readers can race
/// the native query. Only publishing the small value is serialized.
pub fn systemFontRenderingParams() !*const FontRenderingParams {
    const Cache = struct {
        var ready: std.atomic.Value(bool) = .init(false);
        var mutex: std.atomic.Mutex = .unlocked;
        var value: FontRenderingParams = undefined;
    };
    if (!Cache.ready.load(.acquire)) {
        const params = try FontRenderingParams.read();
        while (!Cache.mutex.tryLock()) std.atomic.spinLoopHint();
        defer Cache.mutex.unlock();
        if (!Cache.ready.load(.monotonic)) {
            Cache.value = params;
            Cache.ready.store(true, .release);
        }
    }
    return &Cache.value;
}

const Request = struct {
    factory: d.Factory,
    face: d.Face,
    glyph: u16,
    em: f32,
    origin: d.Point,
    mode: u32,
    grid: u32,
    subpixel: bool,
    const offset = d.Offset{};
    const advance: f32 = 0;

    fn init(factory: d.Factory, face: d.Face, params: f.RenderGlyphParams) !Request {
        const em = params.font_size.value * params.scale_factor;
        if (!(params.font_size.value > 0 and em > 0 and std.math.isFinite(em))) return error.InvalidFontSize;
        const glyph = std.math.cast(u16, params.glyph_id.value) orelse return error.InvalidGlyphId;
        var mode: u32 = 0;
        var grid: u32 = 0;
        try d.check(face.v.mode(face, em, 96, 96, null, 0, 0, 0, null, &mode, &grid));
        return .{
            .factory = factory,
            .face = face,
            .glyph = glyph,
            .em = em,
            .origin = .{
                .x = @as(f32, @floatFromInt(params.subpixel_variant.x)) / @as(f32, f.SUBPIXEL_VARIANTS_X),
                .y = @as(f32, @floatFromInt(params.subpixel_variant.y)) / @as(f32, f.SUBPIXEL_VARIANTS_Y),
            },
            // OUTLINE cannot emit alpha textures. Use NATURAL_SYMMETRIC.
            .mode = if (mode == 6) 5 else mode,
            .grid = grid,
            .subpixel = params.subpixel_rendering and !params.is_emoji,
        };
    }

    fn run(self: *const Request) d.GlyphRun {
        return .{ .face = self.face, .em = self.em, .count = 1, .indices = @ptrCast(&self.glyph), .advances = @ptrCast(&advance), .offsets = @ptrCast(&offset) };
    }

    fn analysis(self: *const Request, glyphs: *const d.GlyphRun, origin: d.Point, subpixel: bool) !d.Analysis {
        const antialias: u32 = if (subpixel) 0 else 1;
        return d.out(d.Analysis, self.factory.v.analysis, .{ self.factory, glyphs, null, self.mode, 0, self.grid, antialias, origin.x, origin.y });
    }

    /// Process each layer before asking DirectWrite for the next borrowed
    /// run. No layer references escape the enumerator.
    fn layers(self: *const Request, visitor: anytype) !void {
        const colr = 4;
        const truetype: u32 = 1;
        const iter = try d.out(d.Colors, self.factory.v.translate, .{ self.factory, self.origin, &self.run(), null, colr, 0, null, 0 });
        defer d.release(iter);
        var any = false;
        while (try d.out(i32, iter.v.next, .{iter}) != 0) {
            const layer = try d.out(*const d.ColorRun, iter.v.current, .{iter});
            if (layer.format & ~truetype != colr) continue;
            any = true;
            const base = &layer.base;
            const item = try self.analysis(&base.run, .{ .x = base.x, .y = base.y }, false);
            defer d.release(item);
            const rect = try d.out(d.Rect, item.v.bounds, .{ item, 0 });
            if (rect.right > rect.left and rect.bottom > rect.top) try visitor.visit(item, rect, base.color);
        }
        if (!any) return error.NoColorGlyph;
    }
};

const Measure = struct {
    rect: ?d.Rect = null,

    fn visit(self: *Measure, _: d.Analysis, r: d.Rect, _: d.Color) !void {
        self.rect = if (self.rect) |old| .{
            .left = @min(old.left, r.left),
            .top = @min(old.top, r.top),
            .right = @max(old.right, r.right),
            .bottom = @max(old.bottom, r.bottom),
        } else r;
    }
};

fn fromRect(r: d.Rect) !Bounds {
    if (r.right <= r.left or r.bottom <= r.top) return .{};
    return .{
        .origin = .{ .x = .init(r.left), .y = .init(r.top) },
        .size = .{ .width = .init(try std.math.sub(i32, r.right, r.left)), .height = .init(try std.math.sub(i32, r.bottom, r.top)) },
    };
}

fn toRect(b: Bounds) !d.Rect {
    if (b.size.width.value <= 0 or b.size.height.value <= 0) return error.EmptyGlyphBounds;
    return .{
        .left = b.origin.x.value,
        .top = b.origin.y.value,
        .right = try std.math.add(i32, b.origin.x.value, b.size.width.value),
        .bottom = try std.math.add(i32, b.origin.y.value, b.size.height.value),
    };
}

fn area(rect: d.Rect) !usize {
    const width = try std.math.sub(i32, rect.right, rect.left);
    const height = try std.math.sub(i32, rect.bottom, rect.top);
    if (width <= 0 or height <= 0) return error.EmptyGlyphBounds;
    return try std.math.mul(u32, @intCast(width), @intCast(height));
}

pub fn bounds(factory: d.Factory, face: d.Face, params: f.RenderGlyphParams) !Bounds {
    const req = try Request.init(factory, face, params);
    if (params.is_emoji) {
        var measure = Measure{};
        if (req.layers(&measure)) |_| {
            return if (measure.rect) |rect| try fromRect(rect) else .{};
        } else |err| if (err == error.OutOfMemory) return err;
    }
    const analysis = try req.analysis(&req.run(), req.origin, req.subpixel);
    defer d.release(analysis);
    return fromRect(try d.out(d.Rect, analysis.v.bounds, .{ analysis, @as(u32, @intFromBool(req.subpixel)) }));
}

fn texture(item: d.Analysis, rect: d.Rect, subpixel: bool, bytes: []u8) !void {
    const len = std.math.cast(u32, bytes.len) orelse return error.GlyphTooLarge;
    // Callers can request a larger rectangle than the actual ink.
    @memset(bytes, 0);
    try d.check(item.v.texture(item, @intFromBool(subpixel), &rect, bytes.ptr, len));
}

/// Reverse expansion avoids overwriting the next three-channel sample.
fn expand(data: []u8, subpixel: bool) void {
    var i = data.len / 4;
    while (i > 0) {
        i -= 1;
        const pixel: [4]u8 = if (subpixel)
            .{ data[i * 3], data[i * 3 + 1], data[i * 3 + 2], 0 }
        else
            .{ 0, 0, 0, data[i] };
        data[i * 4 ..][0..4].* = pixel;
    }
}

pub fn draw(a: Allocator, factory: d.Factory, face: d.Face, params: f.RenderGlyphParams, b: Bounds) !p.RasterizedGlyph {
    const rect = try toRect(b);
    const count = try area(rect);
    const req = try Request.init(factory, face, params);
    const channels: usize = if (req.subpixel or params.is_emoji) 4 else 1;
    const length = try std.math.mul(usize, count, channels);
    if (req.subpixel and count > std.math.maxInt(u32) / 3) return error.GlyphTooLarge;
    const data = try a.alloc(u8, length);
    errdefer a.free(data);
    const result = p.RasterizedGlyph{ .data = data, .size = b.size };
    if (params.is_emoji) {
        if (drawColor(a, &req, rect, data)) |_| return result else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }
    const analysis = try req.analysis(&req.run(), req.origin, req.subpixel);
    defer d.release(analysis);
    try texture(analysis, rect, req.subpixel, data[0..if (req.subpixel) count * 3 else count]);
    if (channels == 4) expand(data, req.subpixel);
    return result;
}

fn drawColor(a: Allocator, req: *const Request, rect: d.Rect, data: []u8) !void {
    var bitmap = try Bitmap.init(a, rect, try systemFontRenderingParams());
    defer bitmap.deinit();
    try req.layers(&bitmap);
    bitmap.straightBgra(data);
}

fn clamp(x: f32) f32 {
    return @min(1, @max(0, x));
}

fn unorm(x: f32) u8 {
    return @intFromFloat(clamp(x) * 255 + 0.5);
}

const Bitmap = struct {
    a: Allocator,
    rect: d.Rect,
    params: *const FontRenderingParams,
    pixels: []d.Color,
    coverage: std.ArrayList(u8) = .empty,

    fn init(a: Allocator, rect: d.Rect, params: *const FontRenderingParams) !Bitmap {
        const pixels = try a.alloc(d.Color, try area(rect));
        @memset(pixels, std.mem.zeroes(d.Color));
        return .{ .a = a, .rect = rect, .params = params, .pixels = pixels };
    }
    fn deinit(self: *Bitmap) void {
        self.a.free(self.pixels);
        self.coverage.deinit(self.a);
    }

    fn visit(self: *Bitmap, item: d.Analysis, rect: d.Rect, color: d.Color) !void {
        try self.coverage.resize(self.a, try area(rect));
        try texture(item, rect, false, self.coverage.items);
        try self.composite(rect, color, self.coverage.items);
    }

    /// Source-over in premultiplied float space, with the same coverage
    /// transfer function as gpui_renderer_d3d11's shaders.hlsl.
    fn composite(self: *Bitmap, rect: d.Rect, color: d.Color, coverage: []const u8) !void {
        if (coverage.len < try area(rect)) return error.InvalidCoverage;
        const brightness = color.r * 0.30 + color.g * 0.59 + color.b * 0.11;
        const contrast = self.params.grayscale_enhanced_contrast * clamp(4 * (0.75 - brightness));
        const ratios = self.params.gamma_ratios;
        const slope = ratios[0] * brightness + ratios[1];
        const intercept = ratios[2] * brightness + ratios[3];
        const left = @max(rect.left, self.rect.left);
        const right = @min(rect.right, self.rect.right);
        if (right <= left) return;
        const len: usize = @intCast(right - left);
        var y = @max(rect.top, self.rect.top);
        while (y < @min(rect.bottom, self.rect.bottom)) : (y += 1) {
            const src = pixelOffset(rect, left, y);
            const dst = pixelOffset(self.rect, left, y);
            for (coverage[src..][0..len], self.pixels[dst..][0..len]) |sample, *px| {
                const raw = @as(f32, @floatFromInt(sample)) / 255;
                const enhanced = raw * (contrast + 1) / (raw * contrast + 1);
                const corrected = enhanced + enhanced * (1 - enhanced) * (slope * enhanced + intercept);
                const alpha = clamp(corrected * color.a);
                const inv = 1 - alpha;
                px.* = .{ .r = color.r * alpha + px.r * inv, .g = color.g * alpha + px.g * inv, .b = color.b * alpha + px.b * inv, .a = alpha + px.a * inv };
            }
        }
    }

    fn pixelOffset(r: d.Rect, x: i32, y: i32) usize {
        const row: usize = @intCast(y - r.top);
        return row * @as(usize, @intCast(r.right - r.left)) + @as(usize, @intCast(x - r.left));
    }

    fn straightBgra(self: *const Bitmap, data: []u8) void {
        for (self.pixels, 0..) |px, i| {
            const alpha = clamp(px.a);
            const inv = if (alpha > 0) 1 / alpha else 0;
            data[4 * i ..][0..4].* = .{ unorm(px.b * inv), unorm(px.g * inv), unorm(px.r * inv), unorm(alpha) };
        }
    }
};

test "texture packing preserves overlapping samples and monochrome emoji alpha" {
    var bytes = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 0, 0, 0 };
    expand(&bytes, true);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0, 4, 5, 6, 0, 7, 8, 9, 0 }, &bytes);
    expand(&bytes, false);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3 }, &bytes);
}

test "color layers clip at negative origins and export straight alpha" {
    const params = FontRenderingParams{ .gamma_ratios = @splat(0), .grayscale_enhanced_contrast = 0, .subpixel_enhanced_contrast = 0, .is_bgr = false };
    const rect = d.Rect{ .left = -2, .top = -10, .right = 0, .bottom = -9 };
    var bitmap = try Bitmap.init(std.testing.allocator, rect, &params);
    defer bitmap.deinit();
    const red = d.Color{ .r = 1, .g = 0, .b = 0, .a = 0.5 };
    try bitmap.composite(.{ .left = -3, .top = -11, .right = -1, .bottom = -9 }, red, &.{ 0, 0, 0, 255 });
    try bitmap.composite(rect, .{ .r = 0, .g = 0, .b = 1, .a = 0.5 }, &.{ 255, 0 });
    var data: [8]u8 = undefined;
    bitmap.straightBgra(&data);
    try std.testing.expectEqualSlices(u8, &.{ 170, 0, 85, 191, 0, 0, 0, 0 }, &data);
    try std.testing.expectError(error.InvalidCoverage, bitmap.composite(rect, red, &.{0}));
    try std.testing.expectEqualDeep(rect, try toRect(try fromRect(rect)));
    try std.testing.expectError(error.EmptyGlyphBounds, toRect(.{}));
    try std.testing.expectError(error.Overflow, area(.{ .left = 0, .top = 0, .right = 65536, .bottom = 65536 }));
}

test "Windows DirectWrite every Segoe UI Emoji glyph agrees with native COLR enumeration" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var backend = try @import("../windows_text.zig").Backend.init(t.allocator, t.io);
    defer backend.deinit();
    const id = try backend.fontId(.init("Segoe UI Emoji"));
    const font = try backend.state.get(id);
    var colors: usize = 0;
    for (0..font.face.v.glyph_count(font.face)) |i| {
        const glyph = f.GlyphId.init(@intCast(i));
        const req = try Request.init(backend.state.factory, font.face, .{
            .font_id = id,
            .glyph_id = glyph,
            .font_size = g.px(16),
            .scale_factor = 1,
            .is_emoji = true,
        });
        var measure = Measure{};
        const native = if (req.layers(&measure)) |_| true else |err| switch (err) {
            error.NoColorGlyph => false,
            else => return err,
        };
        try t.expectEqual(native, font.info.isColorGlyph(glyph));
        colors += @intFromBool(native);
    }
    try t.expect(colors > 1000);
    for ([_][]const u8{ "❤", "❤️", "😀", "👍🏽" }) |text| {
        for ([_][]const u8{ "Segoe UI", "Consolas" }) |name| {
            const base = try backend.fontId(.init(name));
            var line = try backend.layoutLine(t.allocator, text, g.px(16), &.{.{ .font_id = base, .len = text.len }});
            defer line.deinit(t.allocator);
            try t.expectEqual(1, line.runs.items.len);
            const glyphs = line.runs.items[0].glyphs.items();
            try t.expect(glyphs.len == 1 and glyphs[0].is_emoji);
        }
    }
}
