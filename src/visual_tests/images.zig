//! Procedural sprites and embedded artwork from crates/gpui_visual_tests/src/scenes/images.rs.
//! Zig rewrite under Apache-2.0. Every image uses straight BGRA for the GPUI atlas.
const std = @import("std");
const c = @import("../color.zig");
const assets = @import("../assets.zig");
const Image = @import("png.zig").RgbaImage;
const Allocator = std.mem.Allocator;
const Pixel = [4]u8;
pub const arrow_svg = @embedFile("fixtures/arrow_circle.svg");
pub const color_svg = @embedFile("fixtures/color.svg");
pub const text_svg = @embedFile("fixtures/text.svg");
pub const pointer_svg = @embedFile("fixtures/pointer.svg");

pub const Source = union(enum) {
    bars,
    plate,
    hues,
    fit,
    icon,
    noise: struct { side: u32, seed: u32 },

    pub fn render(self: Source, a: Allocator) !assets.RenderImage {
        var image = try self.rgba(a);
        errdefer image.deinit();
        for (image.pixels) |*p| std.mem.swap(u8, &p[0], &p[2]);
        const frame = try assets.ImageFrame.fromBgra(a, image.width, image.height, std.mem.sliceAsBytes(image.pixels), .zero);
        return assets.RenderImage.fromFrames(a, &.{frame});
    }
    pub fn rgba(self: Source, a: Allocator) !Image {
        const size: u32 = switch (self) {
            .bars => 8,
            .plate => 256,
            .hues, .fit => 64,
            .noise => |n| n.side,
            .icon => return Image.decode(a, @embedFile("fixtures/app-icon.png")),
        };
        const image = try Image.init(a, size, if (self == .fit) 48 else size);
        for (image.pixels, 0..) |*p, i| p.* = self.pixel(@intCast(i % size), @intCast(i / size));
        return image;
    }
    fn channel(value: f32) u8 {
        return @intFromFloat(@round(value * 255));
    }
    fn pixel(self: Source, x: u32, y: u32) Pixel {
        const xf: f32 = @floatFromInt(x);
        const yf: f32 = @floatFromInt(y);
        switch (self) {
            .icon => unreachable,
            .bars => return .{ if (x & 2 == 0) 255 else 0, if (x < 4) 255 else 0, if (x % 2 == 0) 255 else 0, if (y == 7) 128 else 255 },
            .plate => {
                const dx = xf - 127.5;
                const dy = yf - 127.5;
                const phase = (dx * dx + dy * dy) * std.math.pi / 512;
                const value: u8 = @intFromFloat(@round(127.5 + 127.5 * @cos(phase)));
                return .{ value, value, value, 255 };
            },
            .hues => {
                const color = c.hsla(xf / 64, 0.9, 0.85 - 0.7 * yf / 63, 1).toRgb();
                return .{ channel(color.r), channel(color.g), channel(color.b), 255 };
            },
            .fit => {
                const dx = xf - 31.5;
                const dy = yf - 23.5;
                if (dx * dx + dy * dy < 256) return @splat(255);
                return if (y < 24) (if (x < 32) .{ 225, 60, 65, 255 } else .{ 245, 180, 30, 255 }) else (if (x < 32) .{ 40, 100, 220, 255 } else .{ 20, 160, 105, 255 });
            },
            .noise => |n| {
                var hash = x *% 0x9e3779b9 +% y *% 0x85ebca6b +% n.seed *% 0xc2b2ae35;
                hash ^= hash >> 15;
                hash *%= 0x2c1b3c6d;
                hash ^= hash >> 12;
                return .{ @truncate(hash), @truncate(hash >> 8), @truncate(hash >> 16), 255 };
            },
        }
    }
};
test "visual image dimensions, bars and BGRA transfer" {
    const t = std.testing;
    var icon = try Source.rgba(.icon, t.allocator);
    defer icon.deinit();
    try t.expectEqual([2]u32{ 512, 512 }, icon.dimensions());
    var bars = try Source.rgba(.bars, t.allocator);
    defer bars.deinit();
    try t.expectEqual(Pixel{ 255, 0, 0, 128 }, bars.pixels[61]);
    for ([_]Source{ .fit, .plate, .bars, .hues, .{ .noise = .{ .side = 8, .seed = 55 } } }) |kind| {
        var rendered = try kind.render(t.allocator);
        defer rendered.deinit();
        var raw = try kind.rgba(t.allocator);
        defer raw.deinit();
        const bytes = rendered.asBytes(0).?;
        for (raw.pixels, 0..) |p, i| try t.expectEqualSlices(u8, &.{ p[2], p[1], p[0], p[3] }, bytes[4 * i ..][0..4]);
    }
}

fn renderWithAllocationFailures(a: Allocator) !void {
    var bars = try Source.render(.bars, a);
    defer bars.deinit();
    var alias = bars.clone();
    defer alias.deinit();
    try std.testing.expectEqualSlices(u8, bars.asBytes(0).?, alias.asBytes(0).?);
}

test "visual sprite ownership transfers on success and unwinds at each allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, renderWithAllocationFailures, .{});
}
