//! A downstream headless app with system fonts, native shaping and rasterization.
const std = @import("std");
const gpui = @import("zgpui");

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    if (gpui.linuxPlatform(a, init.io, .{ .wayland = true })) |session| {
        var unexpected = session;
        unexpected.deinit();
        return error.UnexpectedDesktop;
    } else |err| if (err != error.NoAllowedDisplay) return err;

    var session = gpui.linuxPlatformWithOptions(a, init.io, .all(), .{
        .illumos_text = true,
        .environment = .{ .x11_display = ":99" },
        .dispatcher = .{ .workers = 2 },
    }) catch |err| {
        if (std.c.dlerror()) |message| std.debug.print("Native text initialization failed ({s})\n", .{message});
        return err;
    };
    defer session.deinit();
    if (!std.mem.eql(u8, session.compositorName(), "headless")) return error.UnexpectedDisplay;
    const api = session.textSystem();
    const id = try api.fontId(.{ .family = "DejaVu Sans" });
    const size = gpui.px(24);
    const glyph = try api.glyphForChar(id, 'W') orelse return error.MissingGlyph;
    var line = try api.layoutLine(a, "Wi", size, &.{.{ .font_id = id, .len = 2 }});
    defer line.deinit(a);
    if (line.runs.items.len != 1) return error.InvalidLine;
    const glyphs = line.runs.items[0].glyphs.items();
    if (glyphs.len != 2 or !glyphs[0].id.eql(glyph) or glyphs[1].index != 1) return error.InvalidGlyphs;
    const second = glyphs[1].position.x.value;
    if (!(second > line.width.value / 2 and second < line.width.value)) return error.NotProportional;
    const key = gpui.RenderGlyphParams{ .font_id = id, .glyph_id = glyph, .font_size = size, .scale_factor = 1 };
    var bitmap = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
    defer bitmap.deinit(a);
    if (std.mem.allEqual(u8, bitmap.data, 0)) return error.NoInk;
    std.debug.print("DejaVu Sans Wi width {d}, second glyph at {d}, {d} raster bytes\n", .{ line.width.value, second, bitmap.data.len });
}
