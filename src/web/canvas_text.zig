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

pub const Metrics = extern struct {
    advance: f32,
    left: f32,
    right: f32,
    ascent: f32,
    descent: f32,
    pub fn bounds(self: Metrics, p: Params) !a.DeviceBounds {
        if (self.right <= self.left or self.ascent + self.descent <= 0) return .{};
        const x, const y = offset(p);
        const left = @floor(@as(f64, self.left) + x) - 1;
        const top = @floor(-@as(f64, self.ascent) + y) - 1;
        const right = @ceil(@as(f64, self.right) + x) + 1;
        const bottom = @ceil(@as(f64, self.descent) + y) + 1;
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
pub fn cssFont(alloc: A, font: f.Font, mono: bool, color: bool, size: f32) ![]u8 {
    if (size <= 0 or !std.math.isFinite(size)) return error.InvalidFontSize;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "{s} {d} {d}px ", .{ @tagName(font.style), font.weight.value, size });
    if (!color and !std.mem.startsWith(u8, font.family, ".")) try quoted(&out, alloc, font.family);
    if (font.fallbacks) |items| for (items.fallbackList()) |family| try quoted(&out, alloc, family);
    try out.appendSlice(alloc, if (color) "emoji" else if (mono) "monospace" else "sans-serif");
    return out.toOwnedSlice(alloc);
}
pub fn measure(host: Host, text: Str, css: Str) !Metrics {
    var result: Metrics = undefined;
    if (host.call(.measure, .{ .text = text, .data = css, .out = std.mem.asBytes(&result) }) <= 0) return error.CanvasMeasureFailed;
    inline for (@typeInfo(Metrics).@"struct".field_names) |name| if (!std.math.isFinite(@field(result, name))) return error.InvalidFontMetrics;
    if (result.advance < 0) return error.InvalidFontMetrics;
    return result;
}
pub fn rasterize(alloc: A, host: Host, text: Str, css: Str, color: bool, p: Params, b: a.DeviceBounds) ![]u8 {
    const w = b.size.width.value;
    const h = b.size.height.value;
    if (w < 0 or h < 0 or w > 4096 or h > 4096 or w * h > 4 * 1024 * 1024) return error.InvalidRasterSize;
    if (w == 0 or h == 0) return &.{};
    const data = try alloc.alloc(u8, @intCast(w * h * @as(i32, if (color or p.subpixel_rendering) 4 else 1)));
    errdefer alloc.free(data);
    const dx, const dy = offset(p);
    if (host.call(.raster, .{ .flags = if (color) 1 else if (p.subpixel_rendering) 2 else 0, .x = dx - @as(f64, @floatFromInt(b.origin.x.value)), .y = dy - @as(f64, @floatFromInt(b.origin.y.value)), .w = @floatFromInt(w), .h = @floatFromInt(h), .text = text, .data = css, .out = data }) <= 0) return error.CanvasRasterFailed;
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
