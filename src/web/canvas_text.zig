//! Canvas 2D metrics and rasterization. The browser returns alpha for masks,
//! straight BGRA for emoji and replicated coverage for subpixel surfaces.
const std = @import("std");
const g = @import("../geometry.zig");
const f = @import("../font.zig");
const a = @import("../atlas.zig");
const Host = @import("host.zig").Host;
const A = std.mem.Allocator;
const Str = []const u8;
const Params = f.RenderGlyphParams;
const Crop = @import("glyph_cache.zig").Crop;

pub const Metrics = extern struct {
    advance: f32,
    left: f32,
    right: f32,
    ascent: f32,
    descent: f32,
    font_ascent: f32 = 0,
    font_descent: f32 = 0,
    pub fn slice(self: Metrics, crop: Crop) Metrics {
        if (crop.full()) return self;
        var m = self;
        const start = self.advance * crop.first();
        const width = self.advance * crop.last() - start;
        m.advance = width;
        m.left = if (crop.begin == 0) self.left else 0;
        m.right = if (crop.end == 65535) self.right - start else width;
        if (crop.begin == crop.end) m.right = m.left;
        return m;
    }
    pub fn bounds(self: Metrics, p: Params) !a.DeviceBounds {
        return self.croppedBounds(p, .{});
    }
    /// Adjacent slices meet on an integral pixel. Only the outer edges of
    /// a contextual word receive padding for antialiasing and overhang.
    pub fn croppedBounds(self: Metrics, p: Params, crop: Crop) !a.DeviceBounds {
        if (self.right <= self.left or self.ascent + self.descent <= 0) return .{};
        const x, const y = offset(p);
        const left = if (crop.begin == 0) @floor(@as(f64, self.left) + x) - 1 else @floor(x + 0.5);
        const top = @floor(-@as(f64, self.ascent) + y) - 1;
        const right = if (crop.end == 65535) @ceil(@as(f64, self.right) + x) + 1 else @floor(@as(f64, self.advance) + x + 0.5);
        const bottom = @ceil(@as(f64, self.descent) + y) + 1;
        if (right <= left) return .{};
        for ([_]f64{ left, top, right, bottom, right - left, bottom - top }) |value| if (!std.math.isFinite(value) or value < std.math.minInt(i32) or value > std.math.maxInt(i32)) return error.InvalidRasterBounds;
        return .init(.init(.from(left), .from(top)), .init(.from(right - left), .from(bottom - top)));
    }
};
fn offset(p: Params) [2]f64 {
    return .{ @as(f64, @floatFromInt(p.subpixel_variant.x)) / f.SUBPIXEL_VARIANTS_X, @as(f64, @floatFromInt(p.subpixel_variant.y)) / f.SUBPIXEL_VARIANTS_Y };
}
fn quoted(out: *std.ArrayList(u8), alloc: A, family: Str) !void {
    try out.append(alloc, '"');
    var it = (try std.unicode.Utf8View.init(family)).iterator();
    while (it.nextCodepointSlice()) |unit| {
        const c = try std.unicode.utf8Decode(unit);
        if (c == '\\' or c == '"') try out.append(alloc, '\\');
        if (c < 32 or (c >= 127 and c <= 159)) try out.append(alloc, ' ') else try out.appendSlice(alloc, unit);
    }
    try out.appendSlice(alloc, "\", ");
}
fn familyName(out: *std.ArrayList(u8), alloc: A, family: Str) !void {
    for ([_]Str{ "system-ui", "sans-serif", "serif", "monospace", "cursive", "fantasy", "emoji", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded" }) |generic| {
        if (std.ascii.eqlIgnoreCase(generic, family)) {
            try out.appendSlice(alloc, generic);
            return out.appendSlice(alloc, ", ");
        }
    }
    try quoted(out, alloc, family);
}
pub fn cssFont(alloc: A, font: f.Font, mono: bool, color: bool, size: f32) ![]u8 {
    if (size <= 0 or !std.math.isFinite(size)) return error.InvalidFontSize;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "{s} {d} {d}px ", .{ @tagName(font.style), font.weight.value, size });
    if (!color) {
        if (std.mem.eql(u8, font.family, f.SYSTEM_UI_FONT)) try out.appendSlice(alloc, "system-ui, ") else if (!std.mem.startsWith(u8, font.family, ".")) try familyName(&out, alloc, font.family);
    }
    if (font.fallbacks) |items| for (items.fallbackList()) |family| try familyName(&out, alloc, family);
    try out.appendSlice(alloc, if (color) "emoji" else if (mono) "monospace" else "sans-serif");
    return out.toOwnedSlice(alloc);
}
pub fn measure(host: Host, text: Str, css: Str) !Metrics {
    return measureDirected(host, text, css, false);
}
pub fn measureDirected(host: Host, text: Str, css: Str, rtl: bool) !Metrics {
    var result = std.mem.zeroes(Metrics);
    if (host.call(.measure, .{ .flags = if (rtl) 4 else 0, .text = text, .data = css, .out = std.mem.asBytes(&result) }) <= 0) return error.CanvasMeasureFailed;
    inline for (@typeInfo(Metrics).@"struct".field_names) |name| if (!std.math.isFinite(@field(result, name))) return error.InvalidFontMetrics;
    if (result.advance < 0) return error.InvalidFontMetrics;
    return result;
}
pub fn rasterize(alloc: A, host: Host, text: Str, css: Str, color: bool, p: Params, b: a.DeviceBounds) ![]u8 {
    return rasterizeAt(alloc, host, text, css, color, p, b, 0);
}
pub fn rasterizeAt(alloc: A, host: Host, text: Str, css: Str, color: bool, p: Params, b: a.DeviceBounds, x_shift: f32) ![]u8 {
    return rasterizeDirected(alloc, host, text, css, color, p, b, x_shift, false);
}
pub fn rasterizeDirected(alloc: A, host: Host, text: Str, css: Str, color: bool, p: Params, b: a.DeviceBounds, x_shift: f32, rtl: bool) ![]u8 {
    const w = b.size.width.value;
    const h = b.size.height.value;
    if (w < 0 or h < 0 or w > 4096 or h > 4096 or w * h > 4 * 1024 * 1024) return error.InvalidRasterSize;
    if (w == 0 or h == 0) return &.{};
    const data = try alloc.alloc(u8, @intCast(w * h * @as(i32, if (color or p.subpixel_rendering) 4 else 1)));
    errdefer alloc.free(data);
    const dx, const dy = offset(p);
    const format: u32 = if (color) 1 else if (p.subpixel_rendering) 2 else 0;
    if (host.call(.raster, .{ .flags = if (rtl) format | 4 else format, .x = dx - @as(f64, @floatFromInt(b.origin.x.value)) - x_shift, .y = dy - @as(f64, @floatFromInt(b.origin.y.value)), .w = @floatFromInt(w), .h = @floatFromInt(h), .text = text, .data = css, .out = data }) <= 0) return error.CanvasRasterFailed;
    return data;
}
test "web: CSS escaping, size validation and Canvas color-family isolation" {
    const t = std.testing;
    const text = try cssFont(t.allocator, f.Font.init("Helvetica\"\n\\").italic(), true, false, 16);
    defer t.allocator.free(text);
    try t.expectEqualStrings("italic 400 16px \"Helvetica\\\" \\\\\", monospace", text);
    const emoji = try cssFont(t.allocator, .{}, false, true, 20);
    defer t.allocator.free(emoji);
    try t.expectEqualStrings("normal 400 20px emoji", emoji);
    try t.expectError(error.InvalidFontSize, cssFont(t.allocator, .{}, true, true, -2));
}
