//! GPUI visual test catalog, offscreen renderer and comparison tools.
//! Zig rewrite under Apache-2.0 of zed-industries/gpui crates/gpui_visual_tests
//! at 8033604e6b36262fd4548998ff5d0091d824ff37. See visual_tests/LICENSE-APACHE.
//!
//! Use the same zafi and SVG imports and platform libraries as src/root.zig.
//! SceneRenderer.init requires the pinned CJK file at CJK_FONT relative to the
//! working directory. render_scenes imports this module as "visual_tests".
//! compare_scenes imports compare.zig directly and needs only the standard library.
//! Pass each slice returned by the renderer to freeImages with its allocator.
const std = @import("std");
pub const suite = @import("visual_tests/suite.zig");
pub const compare = @import("visual_tests/compare.zig");
pub const invariants = @import("visual_tests/invariants.zig");
const manifest = @import("visual_tests/manifest.zig");
const fonts = @import("visual_tests/fonts.zig");
const s = @import("visual_tests/scene.zig");
const r = @import("visual_tests/render.zig");
const scenes = @import("visual_tests/catalog.zig");
pub const Manifest = manifest.Manifest;
pub const Platform = manifest.Platform;
pub const Runner = manifest.Runner;
pub const SceneEntry = manifest.SceneEntry;
pub const ImageEntry = manifest.ImageEntry;
pub const MANIFEST_FILE = manifest.MANIFEST_FILE;
pub const RgbaImage = @import("visual_tests/png.zig").RgbaImage;
pub const FALLBACK_FONTS = fonts.FALLBACK_FONTS;
pub const TOFU_FONT = fonts.TOFU_FONT;
pub const CJK_FONT = fonts.CJK_FONT;
pub const CJK_SHA256 = fonts.CJK_SHA256;
pub const EMBEDDED_FONTS = &fonts.embedded;
pub const BundledFonts = fonts.BundledFonts;
pub const bundledFonts = fonts.bundledFonts;
pub const fallbackFonts = fonts.fallbackFonts;
pub const fallbackFontsAlloc = fonts.fallbackFontsAlloc;
pub const Redraw = r.Redraw;
pub const InitialWindow = r.InitialWindow;
pub const RenderOptions = r.RenderOptions;
pub const RenderedImage = r.RenderedImage;
pub const SceneRenderer = r.SceneRenderer;
pub const ViewCaching = r.ViewCaching;
pub const freeImages = r.freeImages;
pub const FrameContext = r.FrameContext;
pub const Backdrop = s.Backdrop;
pub const Frame = s.Frame;
pub const FrameName = s.FrameName;
pub const Palette = s.Palette;
pub const SCALE_FACTORS = s.SCALE_FACTORS;
pub const WHOLE_AND_FRACTIONAL_SCALES = s.WHOLE_AND_FRACTIONAL_SCALES;
pub const ScaleFactor = s.ScaleFactor;
pub const SceneName = s.SceneName;
pub const SceneSpec = s.SceneSpec;
pub const Variant = s.Variant;
pub const Variants = s.Variants;
pub const SCRIPT_SAMPLES = scenes.SCRIPT_SAMPLES;
pub const WRAPPED_SCRIPT_SAMPLES = scenes.WRAPPED_SCRIPT_SAMPLES;
pub const catalog = s.catalog;
pub const atlasFiller = s.atlasFiller;
test {
    _ = suite;
    _ = compare;
    _ = invariants;
    _ = manifest;
    _ = s;
    _ = r;
    _ = fonts;
    _ = @import("visual_tests/images.zig");
}

test "visual catalog paints all 148 captures through the real window" {
    const t = std.testing;
    const renderer = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer renderer.deinit();
    const Observer = struct {
        frames: usize = 0,
        variant: Variant = undefined,
        pub fn call(self: *@This(), spec: SceneSpec, frame: Frame, w: *@import("window.zig").Window) !void {
            errdefer std.debug.print("failed {s}.{s} at {d}x {s}\n", .{ spec.name, frame.name, self.variant.scale, @tagName(self.variant.backdrop) });
            const scene = w.scene();
            const p = self.variant.backdrop.palette();
            const scale = self.variant.scale;
            try t.expectEqual(scale, w.scaleFactor());
            try t.expectEqual(spec.size, w.viewportSize());
            try t.expect(scene.quads.items.len > 0);
            try t.expect(scene.monochrome_sprites.items.len + scene.subpixel_sprites.items.len > 0);
            const snap = @import("layout/rounding.zig").roundToDevicePixel;
            var backdrop = false;
            for (scene.quads.items) |q| {
                if (q.background.solid.eql(p.background) and q.bounds.size.width.value == snap(spec.size.width.value, scale) and q.bounds.size.height.value == snap(spec.size.height.value, scale)) backdrop = true;
            }
            try t.expect(backdrop);
            switch (spec.kind.?) {
                .sprites => {
                    try t.expectEqual(12, scene.polychrome_sprites.items.len);
                    var tinted: usize = 0;
                    var svg_text = false;
                    for (scene.monochrome_sprites.items) |sprite| {
                        if (sprite.color.eql(p.accent)) tinted += 1;
                        if (sprite.bounds.size.width.value >= 340 * scale and sprite.color.eql(p.text)) svg_text = true;
                    }
                    try t.expectEqual(8, tinted);
                    try t.expect(svg_text);
                },
                .image_fit => try t.expectEqual(20, scene.polychrome_sprites.items.len),
                .paths => try t.expectEqual(16, scene.paths.items.len),
                .path_geometry => try t.expectEqual(20, scene.paths.items.len),
                .draw_order => {
                    try t.expectEqual(2, scene.paths.items.len);
                    try t.expectEqual(2, scene.shadows.items.len);
                    try t.expectEqual(2, scene.polychrome_sprites.items.len);
                },
                .shadows => try t.expectEqual(40, scene.shadows.items.len),
                .underlines => try t.expectEqual(12, scene.underlines.items.len),
                .text_shaping => try t.expect(scene.polychrome_sprites.items.len > 0),
                .states => {
                    const focused = std.mem.eql(u8, frame.name, "focus_visible");
                    try t.expectEqual(focused, w.hasFocus());
                    const expected = if (std.mem.eql(u8, frame.name, "hover")) p.raised else if (std.mem.eql(u8, frame.name, "active")) p.accent else p.surface;
                    var button = false;
                    for (scene.quads.items) |q| {
                        if (q.bounds.size.width.value == 120 * scale and q.bounds.size.height.value == 32 * scale and q.bounds.origin.y.value < 120 * scale and q.background.solid.eql(expected)) button = true;
                    }
                    try t.expect(button);
                },
                .animation_frames => {
                    const progress: f32 = if (std.mem.eql(u8, frame.name, "0ms")) 0 else if (std.mem.eql(u8, frame.name, "250ms")) 0.25 else if (std.mem.eql(u8, frame.name, "500ms")) 0.5 else 1;
                    const dx = @import("easing.zig").easeInOut(progress) * 300;
                    var moving = false;
                    var growing = false;
                    for (scene.quads.items) |q| {
                        if (!q.background.solid.eql(p.accent)) continue;
                        if (q.bounds.size.width.value == 24 * scale and @abs(q.bounds.origin.x.value - (112 + dx) * scale) <= 0.5) moving = true;
                        if (@abs(q.bounds.size.width.value - (20 + 100 * progress) * scale) <= 0.5) growing = true;
                    }
                    try t.expect(moving and growing);
                    // The pointer rotates clockwise in the screen's y-down coordinates.
                    var arrow = false;
                    for (scene.monochrome_sprites.items) |sprite| {
                        if (!sprite.color.eql(p.accent)) continue;
                        const matrix = sprite.transformation.rotation_scale;
                        const angle = progress * std.math.tau;
                        try t.expectApproxEqAbs(@cos(angle), matrix[0][0], 0.0001);
                        try t.expectApproxEqAbs(@sin(angle), matrix[1][0], 0.0001);
                        arrow = true;
                    }
                    try t.expect(arrow);
                },
                else => {},
            }
            self.frames += 1;
        }
    };
    var observer = Observer{};
    for (catalog()) |spec| {
        var it = spec.variants.iter();
        while (it.next()) |v| {
            observer.variant = v;
            try renderer.inspect(spec, v, .{}, &observer);
        }
    }
    try t.expectEqual(148, observer.frames);
}
