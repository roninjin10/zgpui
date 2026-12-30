//! Integration tests for the Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const t = std.testing;
const eq = t.expectEqual;
const expect = t.expect;
const Allocator = std.mem.Allocator;
const api = @import("../window_sprites.zig");
const g = @import("../geometry.zig");
const text = @import("../text_system.zig");
const f = @import("../font.zig");
const sc = @import("../scene.zig");
const atlas = @import("../atlas.zig");
const assets = @import("../assets.zig");
const transform = @import("../transformation.zig");
const platform = @import("../platform_types.zig");
const layout = @import("../line_layout.zig");
const px = g.px;
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const Rect = g.Bounds(g.ScaledPixels);
const Timestamp = std.Io.Timestamp;
const Duration = std.Io.Duration;
const black = f.Hsla.black();
const white = f.Hsla.white();

fn point(x: f32, y: f32) Point {
    return .init(px(x), px(y));
}

fn box(x: f32, y: f32, w: f32, h: f32) Bounds {
    return .init(point(x, y), .init(px(w), px(h)));
}

fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .init(.init(.init(x), .init(y)), .init(.init(w), .init(h)));
}

// The built-in headless shaper produces empty ink. Supply real raster data
// and counters while retaining its UTF-8 shaping and font metrics.
const Backend = struct {
    inner: text.NoopTextSystem = .{},
    bounds_calls: usize = 0,
    raster_calls: usize = 0,
    modes: usize = 0,
    dilations: usize = 0,
    layouts: usize = 0,
    last_color: ?f.Hsla = null,
    last_params: ?f.RenderGlyphParams = null,
    reject_bounds: bool = false,
    reject_pixels: bool = false,
    expand: bool = true,

    pub fn addFonts(self: *Backend, fonts: []const []const u8) !void {
        try self.inner.addFonts(fonts);
    }
    pub fn allFontNames(self: *Backend, allocator: Allocator) ![][]const u8 {
        return self.inner.allFontNames(allocator);
    }
    pub fn fontId(self: *Backend, font: f.Font) !f.FontId {
        return self.inner.fontId(font);
    }
    pub fn fontMetrics(self: *Backend, id: f.FontId) !f.FontMetrics {
        return self.inner.fontMetrics(id);
    }
    pub fn typographicBounds(self: *Backend, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
        return self.inner.typographicBounds(id, glyph);
    }
    pub fn advance(self: *Backend, id: f.FontId, glyph: f.GlyphId) !g.Size(f32) {
        return self.inner.advance(id, glyph);
    }
    pub fn glyphForChar(self: *Backend, id: f.FontId, character: u21) !?f.GlyphId {
        return self.inner.glyphForChar(id, character);
    }
    pub fn layoutLine(self: *Backend, allocator: Allocator, bytes: []const u8, size: g.Pixels, runs: []const layout.FontRun) !layout.LineLayout {
        self.layouts += 1;
        return self.inner.layoutLine(allocator, bytes, size, runs);
    }
    pub fn glyphRasterBounds(self: *Backend, params: f.RenderGlyphParams) !atlas.DeviceBounds {
        self.bounds_calls += 1;
        if (self.reject_bounds) return error.NoMetrics;
        if (params.glyph_id.value == 0) return .{};
        return .init(.init(.init(-1), .init(-7)), atlas.deviceSize(5, 9));
    }
    pub fn rasterizeGlyph(self: *Backend, allocator: Allocator, params: f.RenderGlyphParams, bounds: atlas.DeviceBounds) !text.RasterizedGlyph {
        self.raster_calls += 1;
        self.last_params = params;
        if (self.reject_pixels) return error.NoPixels;
        var size = bounds.size;
        if (self.expand and params.subpixel_variant.x != 0) size.width.value += 1;
        if (self.expand and params.subpixel_variant.y != 0) size.height.value += 1;
        const key: atlas.AtlasKey = .{ .glyph = params };
        const pixels = try allocator.alloc(u8, key.textureKind().byteCount(size));
        @memset(pixels, 0xff);
        return .{ .size = size, .data = pixels };
    }
    pub fn recommendedRenderingMode(self: *Backend, id: f.FontId, _: g.Pixels) f.TextRenderingMode {
        self.modes += 1;
        return if (id.value == 5) .grayscale else .subpixel;
    }
    pub fn glyphDilationForColor(self: *Backend, color: f.Hsla) u8 {
        self.dilations += 1;
        self.last_color = color;
        return if (color.l < 0.5) 2 else 1;
    }
};

const Fixture = struct {
    backend: Backend = .{},
    system: text.TextSystem = undefined,
    window: text.WindowTextSystem = undefined,
    headless: atlas.HeadlessAtlas = undefined,
    scene: sc.Scene = undefined,
    painter: api.SpritePainter = undefined,

    fn init(self: *Fixture, allocator: Allocator) !void {
        self.system = try .init(allocator, t.io, .init(&self.backend));
        errdefer self.system.deinit();
        self.headless = try .init(allocator);
        self.window = .init(allocator, &self.system);
        self.scene = .init(allocator);
        self.painter = .init(allocator, &self.scene, &self.window, self.headless.platform(), 1, .{ .bounds = box(-100, -100, 300, 300) });
    }

    fn deinit(self: *Fixture) void {
        self.painter.deinit();
        self.scene.deinit();
        self.window.deinit();
        self.headless.deinit();
        self.system.deinit();
    }
};

test "shaped mixed text, decorations and emoji paint into real scene layers and reuse across frames" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    const painting = true;
    p.paint_phase = &painting;
    const bytes = "aa🌍a";
    const runs = [_]f.TextRun{.{
        .len = bytes.len,
        .color = black,
        .background_color = white,
        .underline = .{ .thickness = px(0.5), .wavy = true },
        .strikethrough = .{ .thickness = px(0.3) },
    }};
    p.opacity = 0.5;
    var first: ?atlas.AtlasTile = null;
    for (0..3) |_| {
        fx.scene.clear();
        p.beginFrame(.{ .scale_factor = 1.5, .full_refresh = true });
        var line = try fx.window.shapeLine(bytes, px(10), &runs, null);
        defer line.deinit();
        try line.paintBackground(point(0.25, 3), px(16), .left, null, p);
        try line.paint(point(0.25, 3), px(16), .left, null, p);
        try p.finishFrame();
        fx.window.finishFrame();
        try eq(1, fx.scene.quads.items.len);
        try eq(2, fx.scene.underlines.items.len);
        try eq(0.5, fx.scene.quads.items[0].background.solid.a);
        try eq(2.25, fx.scene.underlines.items[0].bounds.size.height.value);
        try eq(1, fx.scene.underlines.items[1].bounds.size.height.value);
        try eq(3, fx.scene.monochrome_sprites.items.len);
        try eq(1, fx.scene.polychrome_sprites.items.len);
        const mono = fx.scene.monochrome_sprites.items[0];
        if (first == null) first = mono.tile;
        for (fx.scene.monochrome_sprites.items) |sprite| {
            try eq(first.?, sprite.tile);
            try eq(0.5, sprite.color.a);
            try eq(sc.SpriteAnimationId.NONE, sprite.animation);
            try eq(mono.order, sprite.order);
            try eq(.monochrome, sprite.tile.texture_id.kind);
        }
        try eq(6, mono.bounds.size.width.value);
        try eq(-1, mono.bounds.origin.x.value);
        const emoji = fx.scene.polychrome_sprites.items[0];
        try eq(.polychrome, emoji.tile.texture_id.kind);
        try eq(0.5, emoji.opacity);
        try eq(mono.order, emoji.order);
        try eq(17, emoji.bounds.origin.x.value);
        try eq(2, fx.backend.raster_calls);
        try eq(2, fx.backend.bounds_calls);
        try eq(1, fx.backend.layouts);
        try eq(2, fx.headless.tiles_by_key.count());
    }
}

test "wrapped shaping uses a common layer, whole-pixel emoji and opacity-adjusted subpixel text" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    p.beginFrame(.{ .scale_factor = 1, .full_refresh = true, .subpixel_supported = true });
    p.opacity = 0.625;
    const bytes = "ab🌍c";
    const lines = try fx.window.shapeText(bytes, px(10), &.{.{ .len = bytes.len, .color = white, .underline = .{ .thickness = px(1) } }}, px(12), null);
    defer text.WrappedLine.deinitMany(t.allocator, lines);
    try lines[0].paint(point(5.5, 1.25), px(14.5), .right, box(0, 0, 30, 80), p);
    try p.finishFrame();
    try eq(3, fx.scene.underlines.items.len);
    try eq(3, fx.scene.subpixel_sprites.items.len);
    try eq(0, fx.scene.monochrome_sprites.items.len);
    try eq(1, fx.scene.polychrome_sprites.items.len);
    try eq(1, fx.backend.modes);
    try eq(1, fx.backend.dilations);
    try eq(white, fx.backend.last_color.?);
    for (fx.scene.subpixel_sprites.items) |sprite| {
        try eq(.subpixel, sprite.tile.texture_id.kind);
        try eq(0.625, sprite.color.a);
        try eq(6, sprite.bounds.size.width.value);
        try eq(transform.TransformationMatrix.unit(), sprite.transformation);
        try eq(fx.scene.underlines.items[0].order, sprite.order);
    }
    const emoji = fx.scene.polychrome_sprites.items[0];
    try eq(rect(22, 20, 5, 9), emoji.bounds);
    try eq(.no, emoji.grayscale);
    try eq(0.625, emoji.opacity);
    try expect(emoji.corner_radii.isZero());
    for (fx.headless.tiles_by_key.keys()) |key| {
        if (key.glyph.is_emoji) {
            try eq(0, key.glyph.dilation);
            try expect(!key.glyph.subpixel_rendering);
            try eq(g.Point(u8){}, key.glyph.subpixel_variant);
        } else {
            try eq(1, key.glyph.dilation);
            try eq(g.Point(u8).init(2, 0), key.glyph.subpixel_variant);
        }
    }
}

test "prepared glyph spans agree with individual painting across cache collisions and clipped emoji" {
    var scalar: Fixture = .{};
    try scalar.init(t.allocator);
    defer scalar.deinit();
    var spans: Fixture = .{};
    try spans.init(t.allocator);
    defer spans.deinit();
    var rng = std.Random.DefaultPrng.init(0x3a5117);
    const rand = rng.random();
    var glyphs: [96]layout.ShapedGlyph = undefined;
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        for ([_]bool{ true, false }) |subpixel| {
            for (&glyphs, 0..) |*gph, i| {
                gph.* = .{
                    .index = i,
                    .id = .init(@as(u32, rand.int(u3)) + (if (i % 3 == 1) @as(u32, 1024) else 0)),
                    .position = point(@as(f32, @floatFromInt(rand.int(u8))) / 4, if (i % 5 == 0) -0.75 else 0),
                    .is_emoji = i % 7 == 0,
                };
            }
            // Paint the same input twice so resident and cold glyphs take
            // the same path through the atlas and the same clipping rules.
            for (0..4) |pass| {
                for ([_]*Fixture{ &scalar, &spans }) |fx| {
                    fx.scene.clear();
                    const painter = &fx.painter;
                    painter.content_mask.bounds = box(-5, 0, 38, 14);
                    painter.beginFrame(.{ .scale_factor = scale, .full_refresh = pass == 0, .subpixel_supported = subpixel });
                    if (pass >= 2) try fx.scene.pushLayer();
                    if (pass == 3) try fx.scene.pushLayer();
                    var state = painter.glyphPaintState();
                    const run = try painter.prepareGlyphRun(&state, .init(2), px(14), black);
                    if (fx == &spans) {
                        try painter.paintGlyphSpan(&run, &state, px(-3.5), px(8.75), 5.125, &glyphs);
                    } else for (&glyphs) |*item| {
                        const pos = point(-3.5 + (item.position.x.value - 8.75), 5.125 + item.position.y.value);
                        if (item.is_emoji)
                            try painter.paintEmojiWithState(&state, pos, run.font_id, item.id, run.font_size)
                        else
                            try painter.paintGlyphWithState(&run, pos, item.id);
                    }
                    if (pass == 3) try fx.scene.popLayer();
                    if (pass >= 2) try fx.scene.popLayer();
                }
                try eq(scalar.backend.raster_calls, spans.backend.raster_calls);
                try eq(scalar.backend.bounds_calls, spans.backend.bounds_calls);
                inline for (.{ "subpixel_sprites", "monochrome_sprites", "polychrome_sprites" }) |name| {
                    const expected = @field(scalar.scene, name).items;
                    const actual = @field(spans.scene, name).items;
                    try eq(expected.len, actual.len);
                    for (expected, actual) |a, b| try eq(a, b);
                }
            }
        }
    }
}

test "retained glyph spans agree with adapter replay through atlas misses, nested layers and clipping" {
    const Native = @import("../frame_records.zig").FrameRecords(@import("../window.zig").Window.Payloads);
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const painter = &fx.painter;
    var glyphs: [128]layout.ShapedGlyph = undefined;
    for (&glyphs, 0..) |*glyph, i| glyph.* = .{
        .index = i,
        .id = .init(@intCast(i % 31)),
        .position = point(@as(f32, @floatFromInt(i)) * 0.75 - 12, if (i % 3 == 0) -0.5 else 0),
        .is_emoji = i % 11 == 2,
    };
    for ([_]bool{ true, false }) |subpixel| {
        painter.content_mask.bounds = box(0, 0, 70, 12);
        painter.beginFrame(.{ .scale_factor = 1.25, .full_refresh = true, .subpixel_supported = subpixel });
        var expected = sc.Scene.init(t.allocator);
        defer expected.deinit();
        var actual = sc.Scene.init(t.allocator);
        defer actual.deinit();
        for ([_]*sc.Scene{ &actual, &expected }) |target| {
            var records = try Native.init(t.allocator);
            defer records.deinit();
            const child = try records.beginPrepaint();
            records.endRecord();
            try records.beginPaint(child);
            painter.records = .init(&records);
            defer painter.records = null;
            try expect(painter.records.?.native_records == &records);
            if (target == &expected) painter.records.?.native_records = null;
            var state = painter.glyphPaintState();
            const run = try painter.prepareGlyphRun(&state, .init(2), px(14), black);
            for ([_]bool{ false, true }) |nested| {
                try records.pushLayer();
                if (nested) try records.pushLayer();
                try painter.paintGlyphSpan(&run, &state, px(0), px(3), 5.125, &glyphs);
                if (nested) try records.popLayer();
                try records.popLayer();
            }
            records.endRecord();
            try records.flattenRecord(child, target);
            try target.finish();
        }
        try expect(actual.polychrome_sprites.items.len > 0);
        try expect(actual.monochrome_sprites.items.len + actual.subpixel_sprites.items.len > 0);
        inline for (.{ "monochrome_sprites", "subpixel_sprites", "polychrome_sprites" }) |field| {
            try t.expectEqualDeep(@field(expected, field).items, @field(actual, field).items);
        }
    }
}

test "journal growth failure preserves the visible glyph prefix and its layer bounds for retry" {
    const Native = @import("../frame_records.zig").FrameRecords(@import("../window.zig").Window.Payloads);
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const painter = &fx.painter;
    var state = painter.glyphPaintState();
    const run = try painter.prepareGlyphRun(&state, .init(5), px(14), black);
    // Prime the only raster before attaching the fallible journal.
    try painter.paintGlyphWithState(&run, point(0, 10), .init(7));
    var failing = std.testing.FailingAllocator.init(t.allocator, .{});
    var records = try Native.init(failing.allocator());
    defer records.deinit();
    const child = try records.beginPrepaint();
    records.endRecord();
    try records.beginPaint(child);
    painter.records = .init(&records);
    defer painter.records = null;
    try records.pushLayer();
    const ops = &records.current().paint_operations;
    try ops.ensureUnusedCapacity(failing.allocator(), 8);
    const available = ops.capacity - ops.items.len;
    const glyphs = try t.allocator.alloc(layout.ShapedGlyph, available + 2);
    defer t.allocator.free(glyphs);
    for (glyphs, 0..) |*glyph, i| glyph.* = .{
        .id = .init(7),
        .index = i,
        .position = point(if (i == 1) 500 else if (i == available + 1) 40 else @floatFromInt(i % 4), 0),
    };
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, painter.paintGlyphSpan(&run, &state, px(0), px(0), 10, glyphs));
    // The clipped second glyph takes no slot. Growth begins at x = 40.
    try eq(ops.capacity, ops.items.len);
    const partial = records.glyphWriter().layer.?;
    try eq(available, partial.len);
    try eq(rect(-1, 3, 8, 9), partial.summary.bounds);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try painter.paintGlyphSpan(&run, &state, px(0), px(0), 10, glyphs[available + 1 ..]);
    try records.popLayer();
    try eq(available + 1, ops.items[0].flat_layer.len);
    try eq(rect(-1, 3, 45, 9), ops.items[0].flat_layer.bounds);
    records.endRecord();
    var replay = sc.Scene.init(t.allocator);
    defer replay.deinit();
    try records.flattenRecord(child, &replay);
    try replay.finish();
    try eq(available + 1, replay.monochrome_sprites.items.len);
    try eq(1, fx.backend.raster_calls);
}

test "run state resolves font, mode, color and clip independently at fractional scale" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    p.content_mask.bounds = box(-5.1, -7.1, 20.2, 25.2);
    p.opacity = 0.25;
    p.beginFrame(.{ .scale_factor = 2, .full_refresh = true, .subpixel_supported = true });
    var state = p.glyphPaintState();
    try eq(rect(-11, -15, 42, 52), state.content_mask.bounds);
    p.content_mask.bounds = box(0.1, 0.1, 0, 1);
    try expect(p.snappedContentMask().bounds.isEmpty());
    const color = black.alpha(0.75);
    const run = try p.prepareGlyphRun(&state, .init(2), px(14), color);
    try eq(2, run.dilation);
    try eq(color, fx.backend.last_color.?);
    try eq(0.1875, run.color.a);
    try expect(run.subpixel_rendering);
    try eq(run, try p.prepareGlyphRun(&state, .init(2), px(14), color));
    _ = try p.prepareGlyphRun(&state, .init(2), px(14), white);
    try eq(1, fx.backend.modes);
    try eq(2, fx.backend.dilations);
    _ = try p.prepareGlyphRun(&state, .init(2), px(15), white);
    const gray = try p.prepareGlyphRun(&state, .init(5), px(15), white);
    try expect(!gray.subpixel_rendering);
    try eq(3, fx.backend.modes);
    try eq(2, fx.backend.dilations);
    try p.paintGlyphWithState(&run, point(-0.3125, 2.25), .init(7));
    const sprite = fx.scene.subpixel_sprites.items[0];
    try eq(rect(-2, -3, 6, 9), sprite.bounds);
    try eq(run.content_mask, sprite.content_mask);
    try eq(g.Point(u8).init(2, 0), fx.backend.last_params.?.subpixel_variant);
    try eq(2, fx.backend.last_params.?.scale_factor);
    try eq(2, fx.backend.last_params.?.dilation);
    try p.paintEmojiWithState(&state, point(-1.25, 2.25), .init(2), .init(7), px(14));
    try eq(rect(-3, -3, 5, 9), fx.scene.polychrome_sprites.items[0].bounds);
    try eq(0, fx.backend.last_params.?.dilation);
    for (std.meta.tags(platform.WindowBackgroundAppearance)) |appearance| {
        for ([_]bool{ false, true }) |supported| {
            for (std.meta.tags(f.TextRenderingMode)) |mode| {
                fx.scene.clear();
                p.beginFrame(.{ .scale_factor = 2, .full_refresh = false, .background_appearance = appearance, .subpixel_supported = supported, .text_rendering_mode = mode });
                var fresh = p.glyphPaintState();
                const before = fx.backend.modes;
                const prepared = try p.prepareGlyphRun(&fresh, .init(5), px(14), black);
                const available = supported and appearance == .@"opaque";
                try eq(available and mode == .subpixel, prepared.subpixel_rendering);
                try eq(before + @as(usize, @intFromBool(available and mode == .platform_default)), fx.backend.modes);
            }
        }
    }
}

// Omit the SVG-specific entry point to exercise the PlatformAtlas fallback.
const CountingAtlas = struct {
    inner: *atlas.HeadlessAtlas,
    lookups: usize = 0,
    missing: bool = false,
    limit: g.DevicePixels = .init(64),

    pub fn getOrInsertWith(self: *CountingAtlas, key: atlas.AtlasKey, builder: atlas.AtlasBuilder) !?atlas.AtlasTile {
        self.lookups += 1;
        if (self.missing) return null;
        return self.inner.getOrInsertWith(key, builder);
    }
    pub fn remove(self: *CountingAtlas, key: atlas.AtlasKey) void {
        self.inner.remove(key);
    }
    pub fn removeWhere(self: *CountingAtlas, predicate: atlas.AtlasPredicate) void {
        self.inner.removeWhere(predicate);
    }
    pub fn textureBytes(self: *CountingAtlas, id: atlas.AtlasTextureId) usize {
        return self.inner.textureBytes(id);
    }
    pub fn takeGlyphsInvalidated(self: *CountingAtlas) bool {
        return self.inner.takeGlyphsInvalidated();
    }
    pub fn maxTextureDimension(self: *CountingAtlas) g.DevicePixels {
        return self.limit;
    }
};

test "window glyph cache clips before upload, reuses ink, and recovers from eviction and failed builders" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var counted = CountingAtlas{ .inner = &fx.headless };
    p.sprite_atlas = .init(&counted);
    p.content_mask.bounds = box(0, 0, 20, 20);
    const id = f.FontId.init(1);
    const visible = f.GlyphId.init(42);
    const outside = point(21, 7);
    const inside = point(1, 7);
    try p.paintGlyph(outside, id, visible, px(14), black);
    try eq(0, counted.lookups);
    try eq(1, fx.backend.bounds_calls);
    try p.paintGlyph(inside, id, visible, px(14), black);
    const first = fx.scene.monochrome_sprites.items[0];
    try p.paintGlyph(outside, id, visible, px(14), black);
    for (0..4) |_| {
        try p.paintGlyph(inside, id, visible, px(14), black);
        try eq(first.tile, fx.scene.monochrome_sprites.getLast().tile);
        try eq(first.bounds, fx.scene.monochrome_sprites.getLast().bounds);
    }
    try eq(5, fx.scene.len());
    try eq(1, fx.backend.bounds_calls);
    try eq(1, fx.backend.raster_calls);
    try eq(1, counted.lookups);
    for (0..3) |_| try p.paintGlyph(inside, id, .init(0), px(14), black);
    try eq(2, fx.backend.bounds_calls);
    try eq(1, counted.lookups);
    const key = fx.headless.tiles_by_key.keys()[0];
    fx.scene.clear();
    p.sprite_atlas.remove(key);
    p.beginFrame(.{ .scale_factor = 1, .full_refresh = false });
    try expect(!p.sprite_atlas.takeGlyphsInvalidated());
    try eq(0, p.glyph_cache.entries.count());
    try p.paintGlyph(inside, id, visible, px(14), black);
    try eq(2, fx.backend.bounds_calls);
    try eq(2, fx.backend.raster_calls);
    try eq(2, counted.lookups);
    try expect(!first.tile.eql(fx.scene.monochrome_sprites.items[0].tile));
    try eq(first.bounds, fx.scene.monochrome_sprites.items[0].bounds);

    fx.backend.reject_bounds = true;
    try t.expectError(error.NoMetrics, p.paintGlyph(inside, id, .init(99), px(14), black));
    try eq(1, p.glyph_cache.entries.count());
    fx.backend.reject_bounds = false;
    counted.missing = true;
    try t.expectError(error.MissingGlyphTile, p.paintGlyph(inside, id, .init(99), px(14), black));
    counted.missing = false;
    fx.backend.reject_pixels = true;
    try t.expectError(error.NoPixels, p.paintGlyph(inside, id, .init(99), px(14), black));
    fx.backend.reject_pixels = false;
    try p.paintGlyph(inside, id, .init(99), px(14), black);
    try eq(4, fx.backend.bounds_calls);
    try eq(4, fx.backend.raster_calls);
    try eq(5, counted.lookups);
    try eq(2, fx.scene.len());
}

test "fractional ink allowance applies before first upload and exact extents govern subsequent culling" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const cache = &fx.painter.glyph_cache;
    var params = f.RenderGlyphParams{ .font_id = .init(1), .glyph_id = .init(4), .font_size = px(14), .scale_factor = 1 };
    const origin = g.Point(g.ScaledPixels).init(.init(1), .init(7));
    for ([_]g.Point(u8){ .init(1, 0), .init(0, 1) }, [_]Rect{ rect(5, 0, 1, 1), rect(0, 9, 1, 1) }) |variant, mask| {
        params.subpixel_variant = .{};
        try expect(try cache.resolveGlyph(params, origin, mask, &fx.window, fx.headless.platform()) == null);
        params.subpixel_variant = variant;
        const hit = (try cache.resolveGlyph(params, origin, mask, &fx.window, fx.headless.platform())).?;
        try expect(hit.bounds.intersects(mask));
        fx.backend.expand = false;
        params.glyph_id.value += 1;
        const smaller = (try cache.resolveGlyph(params, origin, mask, &fx.window, fx.headless.platform())).?;
        try expect(!smaller.bounds.intersects(mask));
        try expect(try cache.resolveGlyph(params, origin, mask, &fx.window, fx.headless.platform()) == null);
        fx.backend.expand = true;
    }
    try eq(4, fx.backend.raster_calls);
}

test "recent glyph slots check the entire key across collisions, growth and invalidation" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const cache = &fx.painter.glyph_cache;
    const clip = rect(0, 0, 100, 100);
    const origin = rect(10, 20, 1, 1).origin;
    const base = f.RenderGlyphParams{ .font_id = .init(1), .glyph_id = .init(42), .font_size = px(16), .scale_factor = 1 };
    var params: [10]f.RenderGlyphParams = @splat(base);
    params[1].font_size = px(12);
    params[2].scale_factor = 2;
    params[3].is_emoji = true;
    params[4].subpixel_rendering = true;
    params[5].subpixel_variant.y = 1;
    params[6].subpixel_variant.x = 1;
    params[7].font_id.value += 1024;
    params[8].glyph_id.value += 1024;
    params[9].dilation = 1;
    var tiles: [params.len]atlas.AtlasTile = undefined;
    for (0..4) |round| {
        for (params, 0..) |key, i| {
            const tile = (try cache.resolveGlyph(key, origin, clip, &fx.window, fx.headless.platform())).?.tile;
            if (round == 0) {
                for (tiles[0..i]) |prev| try expect(!prev.eql(tile));
                tiles[i] = tile;
            } else try eq(tiles[i], tile);
        }
        try eq(params.len, fx.backend.raster_calls);
        if (round == 1) cache.clear();
        // Grow the table without visiting any other visible glyph.
        if (round == 0) {
            for (100..800) |i| {
                var outside = base;
                outside.glyph_id.value = @intCast(i);
                try expect(try cache.resolveGlyph(outside, origin, rect(200, 200, 1, 1), &fx.window, fx.headless.platform()) == null);
            }
        }
    }
}

test "cache retains a full table on hits and clears on the next distinct key" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    const outside = point(300, 300);
    for (1..api.MAX_GLYPH_CACHE_ENTRIES + 1) |i| try p.paintGlyph(outside, .init(1), .init(@intCast(i)), px(10), black);
    try p.paintGlyph(outside, .init(1), .init(1), px(10), black);
    try eq(api.MAX_GLYPH_CACHE_ENTRIES, p.glyph_cache.entries.count());
    for (1..17) |i| try p.paintGlyph(outside, .init(1), .init(@intCast(i + api.MAX_GLYPH_CACHE_ENTRIES)), px(10), black);
    try eq(16, p.glyph_cache.entries.count());
    try eq(0, fx.backend.raster_calls);
}

const Svg = struct {
    allocator: Allocator = t.allocator,
    size: g.Size(f32) = .init(8, 3),
    renders: usize = 0,
    intrinsic_calls: usize = 0,
    missing: bool = false,
    reject: bool = false,
    invalid_intrinsic: bool = false,
    requested: atlas.DeviceSize = .{},
    limit: g.DevicePixels = .{},
    data: ?[]const u8 = null,
    path: []const u8 = "",

    pub fn renderAlphaMask(self: *Svg, path: []const u8, data: ?[]const u8, requested: atlas.DeviceSize, limit: g.DevicePixels) !?atlas.SvgAlphaMask {
        self.renders += 1;
        self.path = path;
        self.data = data;
        self.requested = requested;
        self.limit = limit;
        if (self.missing) return null;
        if (self.reject) return error.InvalidDocument;
        if (requested.isZero()) return error.ZeroMask;
        const raster = atlas.svgMaskRasterSize(requested, self.size, limit);
        const pixels = try self.allocator.alloc(u8, atlas.AtlasTextureKind.monochrome.byteCount(raster));
        @memset(pixels, 99);
        return .{ .intrinsic_size = if (self.invalid_intrinsic) .{} else self.size, .size = raster, .bytes = pixels, .owner = self.allocator };
    }
    pub fn intrinsicSize(self: *Svg, path: []const u8, data: ?[]const u8) !?g.Size(f32) {
        self.intrinsic_calls += 1;
        self.path = path;
        self.data = data;
        if (self.reject) return error.InvalidDocument;
        return if (self.missing) null else self.size;
    }
};

const Document = struct {
    svg: *Svg,

    pub fn intrinsicSize(self: *const Document) g.Size(f32) {
        self.svg.intrinsic_calls += 1;
        return self.svg.size;
    }
    pub fn renderAlphaMask(self: *const Document, requested: atlas.DeviceSize, limit: g.DevicePixels) !atlas.SvgAlphaMask {
        return (try self.svg.renderAlphaMask("parsed", null, requested, limit)).?;
    }
    pub fn rasterizeForPaint(self: *const Document, size: atlas.DeviceSize) !atlas.AtlasData {
        self.svg.renders += 1;
        self.svg.requested = size;
        if (self.svg.reject) return error.InvalidDocument;
        const pixels = try self.svg.allocator.alloc(u8, atlas.AtlasTextureKind.polychrome.byteCount(size));
        @memset(pixels, 74);
        return .{ .size = size, .bytes = pixels, .owner = self.svg.allocator };
    }
};

test "SVG mask identity separates embedded, byte, binary and parsed paths and preserves document aspect" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    p.opacity = 0.25;
    p.scale_factor = 1.5;
    const bounds = box(-1, -2, 10, 10);
    const matrix = transform.TransformationMatrix{ .translation = .{ 5, 2 } };
    var renderer: Svg = .{};
    const key = struct {
        fn svg(path: []const u8) atlas.AtlasKey {
            return .{ .svg = .{ .path = path, .size = atlas.deviceSize(28, 30) } };
        }
    }.svg;
    try p.paintSvg(bounds, "a", null, matrix, black, &renderer);
    try eq(atlas.deviceSize(28, 30), renderer.requested);
    try expect(fx.headless.contains(key("a")));
    const sprite = fx.scene.monochrome_sprites.items[0];
    try eq(rect(-1, 2, 14, 6), sprite.bounds);
    try eq(0.25, sprite.color.a);
    try eq(matrix, sprite.transformation);
    try eq(sc.SpriteAnimationId.NONE, sprite.animation);
    try p.paintSvg(bounds, "a", null, .{}, white, &renderer);
    try eq(1, renderer.renders);
    try eq(0, renderer.intrinsic_calls);
    try eq(sprite.tile, fx.scene.monochrome_sprites.items[1].tile);
    try p.paintSvg(bounds, "a", "", .{}, white, &renderer);
    try expect(renderer.data != null);
    try t.expectEqualStrings("a", renderer.path);
    try expect(fx.headless.contains(key("__bytes_svg__a")));
    try p.paintSvg(bounds, "__bytes_svg__a", null, .{}, white, &renderer);
    try expect(fx.headless.contains(key("__embedded_svg____bytes_svg__a")));
    try p.paintSvg(bounds, "__binary_svg__hash", "bytes", .{}, white, &renderer);
    try expect(fx.headless.contains(key("__binary_svg__hash")));
    try t.expectEqualStrings("bytes", renderer.data.?);
    var parsed: Svg = .{};
    const doc: Document = .{ .svg = &parsed };
    try p.paintAnimatedSvg(bounds, "__external_svg__a", .{ .parsed = .init(&doc) }, .{}, null, white, &renderer);
    try expect(fx.headless.contains(key("__external_svg__a")));
    try eq(1, parsed.renders);
    try eq(4, renderer.renders);
    try eq(5, fx.headless.tiles_by_key.count());
    try eq(6, fx.scene.len());

    renderer.missing = true;
    try p.paintSvg(bounds, "missing", null, .{}, black, &renderer);
    try expect(!fx.headless.contains(key("missing")));
    renderer.missing = false;
    renderer.reject = true;
    try t.expectError(error.InvalidDocument, p.paintSvg(bounds, "bad", "!", .{}, black, &renderer));
    renderer.reject = false;
    try t.expectError(error.ZeroMask, p.paintSvg(box(0, 0, 0, 4), "zero", null, .{}, black, &renderer));
    renderer.invalid_intrinsic = true;
    try t.expectError(error.InvalidSvgSize, p.paintSvg(bounds, "invalid", null, .{}, white, &renderer));
    try expect(!fx.headless.contains(key("invalid")));
    try eq(6, fx.scene.len());
}

test "fallback SVG atlas queries intrinsic size only on hits and respects pre-upload limits" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var counted = CountingAtlas{ .inner = &fx.headless, .limit = .init(16) };
    p.sprite_atlas = .init(&counted);
    var renderer: Svg = .{};
    const bounds = box(0, 0, 40, 20);
    try p.paintSvg(bounds, "wide", "xml", .{}, white, &renderer);
    const item = fx.scene.monochrome_sprites.items[0];
    try eq(atlas.deviceSize(80, 40), renderer.requested);
    try eq(16, renderer.limit.value);
    try eq(atlas.deviceSize(16, 6), item.tile.bounds.size.toGeometry());
    try eq(rect(0, 2, 40, 15), item.bounds);
    try eq(0, renderer.intrinsic_calls);
    try p.paintSvg(bounds, "wide", "xml", .{}, black, &renderer);
    try eq(1, renderer.renders);
    try eq(1, renderer.intrinsic_calls);
    try t.expectEqualStrings("wide", renderer.path);
    try t.expectEqualStrings("xml", renderer.data.?);
    renderer.missing = true;
    try p.paintSvg(bounds, "wide", "xml", .{}, black, &renderer);
    try eq(2, fx.scene.len());
    renderer.reject = true;
    try t.expectError(error.InvalidDocument, p.paintSvg(bounds, "wide", "xml", .{}, black, &renderer));
    const doc = Document{ .svg = &renderer };
    renderer.missing = false;
    renderer.reject = false;
    for (0..2) |_| try p.paintAnimatedSvg(bounds, "parsed", .{ .parsed = .init(&doc) }, .{}, null, black, &renderer);
    try eq(4, renderer.intrinsic_calls);
    try eq(2, renderer.renders);
    renderer.size.width = std.math.nan(f32);
    try t.expectError(error.InvalidSvgSize, p.paintSvg(bounds, "wide", "xml", .{}, white, &renderer));
}

test "raster crop, frame selection, radii, grayscale, opacity and image residency share the existing atlas path" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var image = try assets.RenderImage.forTest(t.allocator, 2, 16, 8);
    defer image.deinit();
    const full = box(0, 0, 32, 16);
    const crop = box(8, 4, 16, 8);
    p.scale_factor = 1.5;
    p.opacity = 0.375;
    p.content_mask.bounds = box(100, 100, 10, 10);
    try p.paintImage(crop, full, .{}, &image, 9, false);
    p.content_mask.bounds = box(4, 4, 12, 8);
    try p.paintImage(box(0, 0, 0, 10), full, .{}, &image, 9, false);
    try p.paintImage(full, box(0, 0, -1, 10), .{}, &image, 9, false);
    try eq(0, fx.headless.tiles_by_key.count());
    try t.expectError(error.InvalidFrameIndex, p.paintImageSource(crop, full, .{}, image.atlasSource(), 2, true));
    try eq(0, p.painted_images.keys.items.len);
    try p.paintImage(crop, full, .{ .top_left = px(20), .bottom_right = px(1) }, &image, 1, true);
    const sprite = fx.scene.polychrome_sprites.items[0];
    try eq(rect(12, 6, 24, 12), sprite.bounds);
    try eq(rect(6, 6, 18, 12), sprite.content_mask.bounds);
    try eq(6, sprite.corner_radii.top_left.value);
    try eq(1.5, sprite.corner_radii.bottom_right.value);
    try eq(.yes, sprite.grayscale);
    try eq(0.375, sprite.opacity);
    try eq(atlas.AtlasBounds.init(.init(.init(4), .init(2)), atlas.deviceSize(8, 4)), sprite.tile.bounds);
    try eq(image.params(1), p.painted_images.keys.items[0].frame);
    try p.paintImageSource(full, full, .{}, image.atlasSource(), 1, false);
    try eq(sprite.tile.tile_id, fx.scene.polychrome_sprites.items[1].tile.tile_id);
    try eq(2, p.painted_images.keys.items.len);
    try p.finishFrame();
    try eq(1, p.image_atlas_cache.resident_tiles.count());
    fx.scene.clear();
    p.beginFrame(.{ .scale_factor = 2, .full_refresh = true });
    try expect(fx.headless.contains(.{ .image = image.params(1) }));
    p.image_atlas_cache.setMaxInactiveImageAtlasBytes(0);
    try p.finishFrame();
    try eq(0, p.image_atlas_cache.resident_tiles.count());
    try expect(!fx.headless.contains(.{ .image = image.params(1) }));
}

test "vector images use snapped texel crops, reuse renders at the same size and fall back to decoded frames" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var renderer: Svg = .{};
    var image = try assets.RenderImage.forTest(t.allocator, 1, 3, 2);
    defer image.deinit();
    image.svg = try .init(t.allocator, Document{ .svg = &renderer });
    const full = box(0.4, 0.4, 10.2, 10.2);
    const crop = box(1.6, 1.6, 7, 7);
    for (0..2) |_| try p.paintImage(crop, full, .{}, &image, 0, false);
    try eq(atlas.deviceSize(11, 11), renderer.requested);
    try eq(1, renderer.renders);
    const item = fx.scene.polychrome_sprites.items[0];
    try eq(rect(2, 2, 7, 7), item.bounds);
    try eq(atlas.AtlasBounds.init(.init(.init(2), .init(2)), atlas.deviceSize(7, 7)), item.tile.bounds);
    try eq(item.tile, fx.scene.polychrome_sprites.items[1].tile);
    try expect(p.painted_images.keys.items[0] == .svg);
    renderer.reject = true;
    try p.paintImage(crop, crop, .{}, &image, 0, false);
    try eq(image.params(0), p.painted_images.keys.items[2].frame);
    try eq(atlas.deviceSize(3, 2), fx.scene.polychrome_sprites.items[2].tile.bounds.size.toGeometry());
}

test "full scale refresh removes SVG and stale glyphs only, device loss resets residents" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var renderer: Svg = .{};
    var image = try assets.RenderImage.forTest(t.allocator, 1, 2, 2);
    defer image.deinit();
    const bounds = box(0, 0, 10, 10);
    try p.paintImage(bounds, bounds, .{}, &image, 0, false);
    try p.paintSvg(bounds, "svg", null, .{}, black, &renderer);
    try p.paintGlyph(.{}, .init(1), .init(3), px(12), white);
    const old = fx.backend.last_params.?;
    try p.finishFrame();
    fx.scene.clear();
    p.beginFrame(.{ .scale_factor = 2, .full_refresh = false });
    try p.paintGlyph(.{}, .init(1), .init(3), px(12), white);
    const current = fx.backend.last_params.?;
    try eq(4, fx.headless.tiles_by_key.count());
    try eq(2, p.glyph_cache.entries.count());
    try p.finishFrame();
    fx.scene.clear();
    p.beginFrame(.{ .scale_factor = 2, .full_refresh = true });
    try eq(0, p.glyph_cache.entries.count());
    try eq(2, fx.headless.tiles_by_key.count());
    try expect(!fx.headless.contains(.{ .glyph = old }));
    try expect(fx.headless.contains(.{ .glyph = current }));
    try expect(fx.headless.contains(.{ .image = image.params(0) }));
    try expect(!p.sprite_atlas.takeGlyphsInvalidated());
    try p.paintGlyph(.{}, .init(1), .init(3), px(12), white);
    try eq(2, fx.backend.raster_calls);
    fx.headless.handleDeviceLost();
    p.handleDeviceLost();
    try eq(0, p.glyph_cache.entries.count());
    try eq(0, p.image_atlas_cache.resident_tiles.count());
    fx.scene.clear();
    p.beginFrame(.{ .scale_factor = 2, .full_refresh = true });
    try p.paintGlyph(.{}, .init(1), .init(3), px(12), white);
    try eq(3, fx.backend.raster_calls);
}

const PixelBuffer = struct {
    refs: usize = 1,
    fn retain(self: *PixelBuffer) void {
        self.refs += 1;
    }
    fn release(self: *PixelBuffer) void {
        self.refs -= 1;
    }
    fn handle(self: *PixelBuffer) sc.ImageBuffer {
        return .init(self, retain, release);
    }
};

test "surface painting borrows the source and retains only visible snapped buffers" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var buffer: PixelBuffer = .{};
    var handle = buffer.handle();
    defer handle.deinit();
    p.opacity = 0;
    p.scale_factor = 1.5;
    p.content_mask.bounds = box(-1.5, 0.2, 8, 9);
    const bounds = box(-1, 1, 10, 4);
    if (!sc.PaintSurface.has_image_buffer) return t.expectError(error.UnsupportedSurface, p.paintSurface(bounds, handle));
    try p.paintSurface(box(10, 10, 10, 10), handle);
    try eq(1, buffer.refs);
    try p.paintSurface(bounds, handle);
    try eq(2, buffer.refs);
    try eq(1, fx.scene.len());
    const item = fx.scene.surfaces.items[0];
    try eq(rect(-1, 1, 14, 6), item.bounds);
    try eq(rect(-3, 0, 13, 14), item.content_mask.bounds);
    try p.finishFrame();
    fx.scene.clear();
    try eq(1, buffer.refs);
}

const Timed = transform.TimedTransformation;

fn pulse() Timed {
    return Timed.init(.fromSeconds(1)).from(.alpha(0.25)).to(transform.Transformation.translate(point(8, 4)).withAlpha(0.75)).withMaxFps(20);
}

test "animated SVG samples a shared epoch without alpha drift, reduced motion and clipped sprites stay idle" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    p.opacity = 0.5;
    p.scale_factor = 2;
    const bounds = box(1.25, 2.25, 32, 12);
    var renderer: Svg = .{};
    const timed = pulse();
    try p.paintTimedSvg(bounds, "icon", .embedded, timed, false, white, &renderer);
    try p.finishFrame();
    try eq(Duration.fromMilliseconds(50), p.scene_animation_interval.?);
    const item = &fx.scene.monochrome_sprites.items[0];
    try eq(0.5, item.color.a);
    try eq(bounds.center(), fx.scene.animations.items[0].center);
    const epoch = Timestamp.fromNanoseconds(500_000_000);
    for ([_]i64{ 0, 500, 250, 500, 1000, -20 }, [_]f32{ 0.125, 0.25, 0.1875, 0.25, 0.125, 0.125 }) |millis, alpha| {
        const now = epoch.addDuration(.fromMilliseconds(millis));
        p.advanceSceneAnimations(now, epoch);
        try eq(alpha, item.color.a);
        try eq(timed.at(.fromMilliseconds(millis)).intoMatrix(bounds.center(), 2), item.transformation);
    }
    fx.scene.clear();
    try p.paintTimedSvg(bounds, "icon", .embedded, timed, true, white, &renderer);
    try p.paintTimedSvg(bounds, "icon", .embedded, .constant(.alpha(0.75)), false, white, &renderer);
    try p.paintTimedSvg(box(400, 500, 32, 12), "icon", .embedded, timed, false, white, &renderer);
    try p.finishFrame();
    try expect(p.scene_animation_interval == null);
    try eq(2, fx.scene.len());
    try eq(0.125, fx.scene.monochrome_sprites.items[0].color.a);
    try eq(0.375, fx.scene.monochrome_sprites.items[1].color.a);
    try eq(1, renderer.renders);
    fx.scene.clear();
    // Invisible untransformed bounds must not be culled before applying the pose.
    const translated = Timed.init(.fromSeconds(2)).from(.translate(point(-400, -500))).to(.{});
    try p.paintTimedSvg(box(400, 500, 32, 12), "icon", .embedded, translated, false, white, &renderer);
    try p.finishFrame();
    try eq(Duration.zero, p.scene_animation_interval.?);
    try eq(1, fx.scene.len());
}

const Journal = struct {
    const Op = sc.PaintOperation(void);
    allocator: Allocator,
    operations: std.ArrayList(Op) = .empty,
    keys: std.ArrayList(atlas.ImageTileKey) = .empty,
    root: bool = false,
    reject_keys: bool = false,
    reject_close: bool = false,

    fn deinit(self: *Journal) void {
        for (self.operations.items) |*op| op.deinit();
        self.operations.deinit(self.allocator);
        self.keys.deinit(self.allocator);
    }

    pub fn isAtRoot(self: *Journal) bool {
        return self.root;
    }
    pub fn pushLayer(self: *Journal) !void {
        try self.operations.append(self.allocator, .start_layer);
    }
    pub fn popLayer(self: *Journal) !void {
        if (self.reject_close) return error.RejectedLayer;
        try self.operations.append(self.allocator, .end_layer);
    }
    pub fn insertPrimitive(self: *Journal, primitive: sc.Primitive) !void {
        if (primitive.clippedBounds().isEmpty()) return;
        const slot = try self.operations.addOne(self.allocator);
        slot.* = .{ .primitive = primitive.clone() };
    }
    pub fn insertAnimatedSprite(self: *Journal, sprite: sc.MonochromeSprite, motion: sc.SpriteAnimation) !void {
        try self.operations.append(self.allocator, .{ .animated_sprite = .{ .sprite = sprite, .animation = motion } });
    }
    pub fn pushPaintedImage(self: *Journal, key: atlas.ImageTileKey) !void {
        if (self.reject_keys) return error.RejectedKey;
        try self.keys.append(self.allocator, key);
    }
    fn noChild(_: void, _: *sc.Scene, _: void) void {
        unreachable;
    }
};

test "child journal replays layers, animation and image keys without rebuilding, root bypasses recording" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    var buffer: PixelBuffer = .{};
    var handle = buffer.handle();
    defer handle.deinit();
    var journal = Journal{ .allocator = t.allocator };
    defer journal.deinit();
    const p = &fx.painter;
    p.records = .init(&journal);
    var renderer: Svg = .{};
    var image = try assets.RenderImage.forTest(t.allocator, 1, 2, 2);
    defer image.deinit();
    const bounds = box(0, 0, 12, 10);
    journal.reject_keys = true;
    try t.expectError(error.RejectedKey, p.paintImage(bounds, bounds, .{}, &image, 0, false));
    try eq(0, p.image_atlas_cache.resident_tiles.count());
    try eq(0, fx.headless.tiles_by_key.count());
    journal.reject_keys = false;
    var line = try fx.window.shapeLine("a", px(10), &.{.{ .len = 1 }}, null);
    defer line.deinit();
    try line.paint(.{}, px(12), .left, null, p);
    try p.paintTimedSvg(bounds, "icon", .embedded, pulse(), false, white, &renderer);
    try p.paintImage(bounds, bounds, .{}, &image, 0, false);
    if (sc.PaintSurface.has_image_buffer) try p.paintSurface(bounds, handle);
    try eq(0, fx.scene.len());
    try expect(journal.operations.items[0] == .start_layer);
    try expect(journal.operations.items[2] == .end_layer);
    try expect(journal.operations.items[3] == .animated_sprite);
    try t.expectError(error.MissingReplayedImageKeys, p.finishFrame());
    journal.root = true;
    const recorded = journal.operations.items.len;
    p.image_atlas_cache.setMaxInactiveImageAtlasBytes(0);
    for (0..2) |_| {
        fx.scene.clear();
        p.beginFrame(.{ .scale_factor = 1, .full_refresh = false });
        try fx.scene.replayOperations(journal.operations.items, {}, Journal.noChild);
        try p.paintTextBackground(bounds, black);
        try p.finishFrameWithImages(journal.keys.items);
        try eq(1, journal.keys.items.len);
        try eq(recorded, journal.operations.items.len);
        try eq(1, fx.scene.quads.items.len);
        try eq(2, fx.scene.monochrome_sprites.items.len);
        try eq(1, fx.scene.polychrome_sprites.items.len);
        try eq(1, fx.scene.animations.items.len);
        try eq(1, p.image_atlas_cache.resident_tiles.count());
        try eq(Duration.fromMilliseconds(50), p.scene_animation_interval.?);
        if (sc.PaintSurface.has_image_buffer) try eq(3, buffer.refs);
    }
    fx.scene.clear();
    if (sc.PaintSurface.has_image_buffer) try eq(2, buffer.refs);
    try eq(1, renderer.renders);
    try eq(1, fx.backend.raster_calls);
    journal.root = false;
    journal.reject_close = true;
    try line.paint(.{}, px(12), .left, null, p);
    try t.expectError(error.RejectedLayer, p.checkPaint());
    try t.expectError(error.RejectedLayer, p.beginTextLayer());
    try t.expectError(error.RejectedLayer, p.finishFrameWithImages(journal.keys.items));
}

const Host = struct {
    painter: *api.SpritePainter,
    clock: Timestamp = .zero,
    epoch: Timestamp = .zero,
    demand: api.FrameDemand = .{},
    options: platform.WindowOptions = .{},
    reentrant: bool = false,
    pending: ?usize = null,
    callback: ?*const fn (usize, *@This()) void = null,
    view: usize = 1,
    notified: ?usize = null,
    reject: bool = false,
    defer_present: bool = false,
    fail_draw: bool = false,
    fail_present: bool = false,
    wakes: usize = 0,
    schedules: usize = 0,
    draws: usize = 0,
    forced: usize = 0,
    presents: usize = 0,
    alpha: ?f32 = null,

    pub fn drawInProgress(self: *Host) bool {
        return self.reentrant;
    }
    pub fn now(self: *Host) Timestamp {
        std.debug.assert(!self.reentrant);
        return self.clock;
    }
    pub fn frameDemand(self: *Host, _: Timestamp) api.FrameDemand {
        return self.demand;
    }
    pub fn windowOptions(self: *Host) *const platform.WindowOptions {
        return &self.options;
    }
    pub fn isDirty(self: *Host) bool {
        return self.demand.dirty;
    }
    pub fn hasNextFrameCallbacks(self: *Host) bool {
        return self.demand.has_next_frame_callbacks;
    }
    pub fn runNextFrameCallbacks(self: *Host) !void {
        self.demand.has_next_frame_callbacks = false;
        if (self.pending) |id| {
            self.pending = null;
            self.callback.?(id, self);
        }
    }
    pub fn currentView(self: *Host) usize {
        return self.view;
    }
    pub fn enqueueNextFrame(self: *Host, id: usize, comptime callback: anytype) !void {
        if (self.reject) return error.RejectedCallback;
        self.pending = id;
        self.callback = struct {
            fn run(view: usize, host: *Host) void {
                callback(view, host);
            }
        }.run;
        self.demand.has_next_frame_callbacks = true;
    }
    pub fn notify(self: *Host, id: usize) void {
        self.notified = id;
        self.demand.dirty = true;
    }
    pub fn draw(self: *Host, force: bool) !void {
        self.draws += 1;
        if (force) self.forced += 1;
        self.demand.dirty = false;
        self.painter.scene.clear();
        self.painter.beginFrame(.{ .scale_factor = 1, .full_refresh = force });
        if (self.fail_draw) return error.IncompleteScene;
        try self.painter.finishFrame();
    }
    pub fn syncedAnimationEpoch(self: *Host) Timestamp {
        return self.epoch;
    }
    pub fn present(self: *Host) !platform.DrawOutcome {
        self.presents += 1;
        if (self.fail_present) return error.DrawableFailure;
        if (self.painter.scene.monochrome_sprites.items.len > 0)
            self.alpha = self.painter.scene.monochrome_sprites.items[0].color.a;
        return if (self.defer_present) .deferred else .presented;
    }
    pub fn scheduleFrame(self: *Host) void {
        self.schedules += 1;
    }
    pub fn wakePlatform(self: *Host) void {
        self.wakes += 1;
    }
};

test "animation-only presentation obeys cadence, power limits and immediate input, wakeups survive deferral" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var renderer: Svg = .{};
    var pacer: api.FramePacer = .{};
    var host = Host{ .painter = p };
    try eq(.idle, try pacer.onRequestFrame(p, .{}, &host));
    try expect(pacer.last_frame == null);
    try p.paintTimedSvg(box(0, 0, 32, 12), "a", .embedded, pulse(), false, white, &renderer);
    try p.finishFrame();
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try eq(0.25, host.alpha.?);
    try eq(1, host.wakes);
    host.clock = .fromNanoseconds(25_000_000);
    try eq(.animation_throttled, try pacer.onRequestFrame(p, .{}, &host));
    try eq(2, host.wakes);
    try eq(1, host.presents);
    host.clock = .fromNanoseconds(49_000_000);
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try eq(0.2745, host.alpha.?);
    host.demand.high_rate_input = true;
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    host.demand.high_rate_input = false;
    host.demand.active = false;
    host.options.inactive_frame_interval = .fromMilliseconds(100);
    host.clock = .fromNanoseconds(99_000_000);
    try eq(.throttled, try pacer.onRequestFrame(p, .{}, &host));
    try eq(.presented, try pacer.onRequestFrame(p, .{ .bypass_inactive_throttling = true }, &host));
    host.demand.power_mode = .low_power;
    host.options.low_power_frame_interval = .fromMilliseconds(200);
    try eq(.throttled, try pacer.onRequestFrame(p, .{ .bypass_inactive_throttling = true }, &host));
    host.defer_present = true;
    try eq(.deferred, try pacer.onRequestFrame(p, .{ .require_presentation = true }, &host));
    try expect(pacer.needs_present);
    host.defer_present = false;
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try expect(!pacer.needs_present);
    try eq(0, host.draws);
    try eq(1, renderer.renders);
    try eq(host.wakes, host.schedules);
    host.demand.dirty = true;
    host.demand.power_mode = .balanced;
    host.demand.active = true;
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try eq(1, host.draws);
    try expect(p.scene_animation_interval == null);
    try eq(.idle, try pacer.onRequestFrame(p, .{}, &host));
}

test "requestAnimationFrame captures the current view, and throttling preserves callbacks and force_render" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var pacer: api.FramePacer = .{};
    var host = Host{ .painter = p, .reject = true };
    try t.expectError(error.RejectedCallback, api.requestAnimationFrame(&host));
    try eq(0, host.wakes);
    host.reject = false;
    host.demand.dirty = true;
    host.demand.active = false;
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try api.requestAnimationFrame(&host);
    try eq(1, host.wakes);
    host.view = 2;
    try eq(.throttled, try pacer.onRequestFrame(p, .{}, &host));
    try expect(host.notified == null);
    host.clock = .fromNanoseconds(34_000_000);
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try eq(1, host.notified.?);
    try eq(2, host.draws);
    host.reentrant = true;
    try eq(.reentrant, try pacer.onRequestFrame(p, .{ .force_render = true }, &host));
    host.reentrant = false;
    try eq(.throttled, try pacer.onRequestFrame(p, .{}, &host));
    host.clock = .fromNanoseconds(67_000_000);
    try eq(.presented, try pacer.onRequestFrame(p, .{ .force_render = true }, &host));
    try eq(1, host.forced);
    try eq(.idle, try pacer.onRequestFrame(p, .{}, &host));
    host.demand.active = true;
    host.demand.has_next_frame_callbacks = true;
    try eq(.callbacks_only, try pacer.onRequestFrame(p, .{}, &host));
    try eq(3, host.presents);
    try eq(host.schedules + 1, host.wakes);
}

test "packed atlas keeps uploaded mask and glyph bytes after builder allocations are released" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    var storage = try atlas.PackedAtlas.init(t.allocator);
    defer storage.deinit();
    storage.backend.max_dimension = .init(64);
    const p = &fx.painter;
    p.sprite_atlas = storage.platform();
    var renderer: Svg = .{};
    try p.paintSvg(box(0, 0, 8, 8), "sample", null, .{}, white, &renderer);
    try p.paintGlyph(point(2.25, 2), .init(1), .init(42), px(14), white);
    p.can_use_subpixel_rendering = true;
    try p.paintGlyph(point(4, 10), .init(1), .init(42), px(14), black);
    try p.paintEmoji(point(5, 6), .init(1), .init(42), px(14));
    try p.finishFrame();
    var data: [256]u8 = undefined;
    for (fx.scene.monochrome_sprites.items) |item| {
        const size = item.tile.bounds.size.toGeometry();
        const bytes = data[0..atlas.AtlasTextureKind.monochrome.byteCount(size)];
        try storage.backend.readTile(item.tile, bytes);
        try expect(std.mem.allEqual(u8, bytes, if (size.width.value == 16) 99 else 255));
    }
    for ([_]atlas.AtlasTile{ fx.scene.subpixel_sprites.items[0].tile, fx.scene.polychrome_sprites.items[0].tile }) |tile| {
        const bytes = data[0 .. 4 * 5 * 9];
        try storage.backend.readTile(tile, bytes);
        try expect(std.mem.allEqual(u8, bytes, 255));
    }
}

test "fallible layer drain reports the original OOM through the infallible text close hook" {
    var failing = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    var fx: Fixture = .{};
    try fx.init(failing.allocator());
    defer fx.deinit();
    const p = &fx.painter;
    try p.beginTextLayer();
    try p.paintGlyph(.{}, .init(1), .init(42), px(12), white);
    failing.fail_index = failing.alloc_index;
    p.endTextLayer();
    try expect(failing.has_induced_failure);
    try t.expectError(error.OutOfMemory, p.checkPaint());
    try t.expectError(error.OutOfMemory, p.finishFrame());
    try t.expectError(error.OutOfMemory, p.paintEmoji(.{}, .init(1), .init(9), px(14)));
    failing.fail_index = std.math.maxInt(usize);
    fx.scene.clear();
    p.beginFrame(.{ .scale_factor = 1, .full_refresh = true });
    try p.beginTextLayer();
    try p.paintGlyph(.{}, .init(1), .init(42), px(12), white);
    p.endTextLayer();
    try p.finishFrame();
    try eq(1, fx.scene.len());
    try eq(1, fx.backend.raster_calls);
}

fn exerciseAllocations(allocator: Allocator, recorded: bool) !void {
    var buffer: PixelBuffer = .{};
    defer std.debug.assert(buffer.refs == 0);
    var handle = buffer.handle();
    defer handle.deinit();
    var fx: Fixture = .{};
    try fx.init(allocator);
    defer fx.deinit();
    var journal = Journal{ .allocator = allocator };
    defer journal.deinit();
    const p = &fx.painter;
    if (recorded) p.records = .init(&journal);
    p.beginFrame(.{ .scale_factor = 1.5, .full_refresh = true, .subpixel_supported = true });
    const bytes = "abc🌍";
    var line = try fx.window.shapeLine(bytes, px(11), &.{.{
        .len = bytes.len,
        .color = black,
        .underline = .{ .thickness = px(0.75) },
        .strikethrough = .{ .thickness = px(1.25) },
        .background_color = white,
    }}, null);
    defer line.deinit();
    try line.paintBackground(.{}, px(16), .left, null, p);
    try line.paint(.{}, px(16), .left, null, p);
    try p.checkPaint();
    const bounds = box(0, 0, 12, 12);
    if (sc.PaintSurface.has_image_buffer) try p.paintSurface(bounds, handle);
    var renderer = Svg{ .allocator = allocator };
    try p.paintTimedSvg(bounds, "icon", .{ .bytes = "svg" }, pulse(), false, white, &renderer);
    try p.paintSvg(bounds, "__embedded", null, .{}, black, &renderer);
    var raster = try assets.RenderImage.forTest(allocator, 2, 2, 2);
    defer raster.deinit();
    try p.paintImage(bounds, bounds, .{}, &raster, 1, false);
    var vector = try assets.RenderImage.forTest(allocator, 1, 2, 2);
    defer vector.deinit();
    vector.svg = try .init(allocator, Document{ .svg = &renderer });
    try p.paintImage(bounds, bounds, .{}, &vector, 0, true);
    if (recorded) {
        try fx.scene.replayOperations(journal.operations.items, {}, Journal.noChild);
        try p.finishFrameWithImages(journal.keys.items);
    } else try p.finishFrame();
    try eq(2, p.image_atlas_cache.resident_tiles.count());
    try eq(1, fx.scene.animations.items.len);
    try eq(3, fx.scene.subpixel_sprites.items.len);
    try eq(3, fx.scene.polychrome_sprites.items.len);
}

test "every allocation failure releases shaped text, cache uploads, image references, SVG keys, animations and surfaces" {
    try t.checkAllAllocationFailures(t.allocator, exerciseAllocations, .{false});
    try t.checkAllAllocationFailures(t.allocator, exerciseAllocations, .{true});
}

test "frame errors force a rebuild after incomplete drawing and retry only presentation after drawable failure" {
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const p = &fx.painter;
    var pacer: api.FramePacer = .{};
    var host = Host{ .painter = p, .fail_draw = true, .demand = .{ .dirty = true } };
    try t.expectError(error.IncompleteScene, pacer.onRequestFrame(p, .{}, &host));
    try expect(pacer.deferred_force_render);
    try eq(0, host.presents);
    try eq(1, host.wakes);
    host.fail_draw = false;
    host.fail_present = true;
    try t.expectError(error.DrawableFailure, pacer.onRequestFrame(p, .{}, &host));
    try expect(!pacer.deferred_force_render);
    try expect(pacer.needs_present);
    try eq(1, host.forced);
    try eq(2, host.wakes);
    host.fail_present = false;
    host.demand.active = false;
    try eq(.presented, try pacer.onRequestFrame(p, .{}, &host));
    try eq(2, host.draws);
    try eq(2, host.presents);
    try expect(!pacer.needs_present);
    try eq(.idle, try pacer.onRequestFrame(p, .{}, &host));
}

test "resident glyph spans clip before growth and commit exactly the prefix before a failed append" {
    const Native = @import("../frame_records.zig").FrameRecords(@import("../window.zig").Window.Payloads);
    var failing = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    var records = try Native.init(failing.allocator());
    defer records.deinit();
    var fx: Fixture = .{};
    try fx.init(t.allocator);
    defer fx.deinit();
    const painter = &fx.painter;
    const child = try records.beginPrepaint();
    records.endRecord();
    try records.beginPaint(child);
    painter.records = .init(&records);
    painter.content_mask.bounds = box(0, 0, 32, 12);
    var state = painter.glyphPaintState();
    const run = try painter.prepareGlyphRun(&state, .init(2), px(12), black);
    const glyphs = [_]layout.ShapedGlyph{
        .{ .id = .init(8), .index = 0, .position = point(1, 0) },
        .{ .id = .init(8), .index = 1, .position = point(33, 0) }, // exactly at right edge
        .{ .id = .init(8), .index = 2, .position = point(12, 0) },
    };
    try records.pushLayer();
    const ops = &records.current().paint_operations;
    try ops.ensureUnusedCapacity(failing.allocator(), 4);
    for (0..ops.capacity - ops.items.len - 1) |_| {
        try painter.paintGlyphSpan(&run, &state, px(0), px(0), 8, glyphs[0..1]);
    }
    const full = ops.capacity;
    failing.fail_index = failing.alloc_index;
    try painter.paintGlyphSpan(&run, &state, px(0), px(0), 8, glyphs[0..2]);
    try eq(full, ops.items.len);
    try expect(!failing.has_induced_failure);
    try t.expectError(error.OutOfMemory, painter.paintGlyphSpan(&run, &state, px(0), px(0), 8, glyphs[2..]));
    try eq(full, ops.items.len);
    try expect(failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    try painter.paintGlyphSpan(&run, &state, px(0), px(0), 8, glyphs[2..]);
    try records.popLayer();
    try eq(full + 2, ops.items.len);
    try eq(full, ops.items[0].flat_layer.len);
    try eq(rect(0, 1, 16, 9), ops.items[0].flat_layer.bounds);
    try eq(1, fx.backend.raster_calls);
    records.endRecord();
}

test "resident glyph journal agrees with scalar painting through mixed runs, collisions and atlas loss" {
    const Native = @import("../frame_records.zig").FrameRecords(@import("../window.zig").Window.Payloads);
    var rng = std.Random.DefaultPrng.init(0xef0b2376 ^ @as(u64, t.random_seed));
    const random = rng.random();
    var glyphs: [67]layout.ShapedGlyph = undefined;
    var actual: Fixture = .{};
    try actual.init(t.allocator);
    defer actual.deinit();
    var expected: Fixture = .{};
    try expected.init(t.allocator);
    defer expected.deinit();
    var fast = try Native.init(t.allocator);
    defer fast.deinit();
    var scalar = try Native.init(t.allocator);
    defer scalar.deinit();
    for ([_]*Native{ &fast, &scalar }) |journal| {
        const child = try journal.beginPrepaint();
        journal.endRecord();
        try journal.beginPaint(child);
    }
    actual.painter.records = .init(&fast);
    expected.painter.records = .init(&scalar);
    for (0..32) |pass| {
        if (pass % 4 == 0) {
            for (&glyphs, 0..) |*item, i| {
                item.* = .{
                    .index = i,
                    .id = .init(@as(u32, random.int(u4)) + if (i % 13 == 2) @as(u32, 1024) else 0),
                    .position = point(@as(f32, @floatFromInt(random.int(i8))) / 8, if (i % 5 == 0) -0.625 else 0),
                    .is_emoji = i % 17 == 6,
                };
            }
        }
        for ([_]*Fixture{ &actual, &expected }, [_]*Native{ &fast, &scalar }) |fx, journal| {
            const p = &fx.painter;
            if (pass % 7 == 5) fx.headless.handleDeviceLost();
            p.beginFrame(.{ .scale_factor = if (pass < 16) 1 else 1.5, .full_refresh = true, .subpixel_supported = pass % 8 >= 4 });
            p.content_mask.bounds = if (pass % 4 == 2) box(-3.25, 0, 8.5, 10) else box(-30, -20, 60, 40);
            var state = p.glyphPaintState();
            const run = try p.prepareGlyphRun(&state, .init(2), px(12), black);
            try journal.pushLayer();
            if (fx == &actual) {
                try p.paintGlyphSpan(&run, &state, px(-0.25), px(0.875), 6.5, &glyphs);
            } else for (&glyphs) |*item| {
                const pos = point(-0.25 + (item.position.x.value - 0.875), 6.5 + item.position.y.value);
                if (item.is_emoji)
                    try p.paintEmojiWithState(&state, pos, run.font_id, item.id, run.font_size)
                else
                    try p.paintGlyphWithState(&run, pos, item.id);
            }
            try journal.popLayer();
        }
        try eq(expected.backend.raster_calls, actual.backend.raster_calls);
        try eq(expected.backend.bounds_calls, actual.backend.bounds_calls);
        try eq(expected.painter.glyph_cache.entries.count(), actual.painter.glyph_cache.entries.count());
        try t.expectEqualSlices(u16, &expected.painter.glyph_cache.recent, &actual.painter.glyph_cache.recent);
    }
    const want = scalar.current().paint_operations.items;
    const got = fast.current().paint_operations.items;
    try eq(want.len, got.len);
    for (want, got) |a, b| switch (a) {
        .flat_layer => try eq(a.flat_layer, b.flat_layer),
        .end_layer => try expect(b == .end_layer),
        .primitive => |primitive| switch (primitive) {
            .monochrome_sprite => |sprite| try eq(sprite, b.primitive.monochrome_sprite),
            .subpixel_sprite => |sprite| try eq(sprite, b.primitive.subpixel_sprite),
            .polychrome_sprite => |sprite| try eq(sprite, b.primitive.polychrome_sprite),
            else => return error.UnexpectedPrimitive,
        },
        else => return error.UnexpectedOperation,
    };
    scalar.endRecord();
    fast.endRecord();
}
