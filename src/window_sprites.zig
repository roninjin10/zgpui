//! Window sprite painting, glyph residency and presentation clocks. Zig
//! rewrite under Apache-2.0 of crates/gpui/src/window.rs (especially
//! 1080–1199 and 5441–5858), svg_renderer.rs and elements/svg.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Keep one SpritePainter per window. It owns its caches and borrows Scene,
//! WindowTextSystem and the platform atlas. Before painting call beginFrame,
//! then update content_mask and opacity as the element stack changes. Pass
//! the painter directly to ShapedLine or WrappedLine, or forward the nine
//! text_system/paint.zig hooks from Window. Call finishFrame after replay,
//! then advanceSceneAnimations before *each* present, including redraw-free
//! presentations. Discard an incomplete frame on paint errors.
//!
//! A window with a frame journal sets records = FrameRecords.init(&journal)
//! and calls finishFrameWithImages with the complete replayed key list.
//! Bind paint_phase to the window's paint flag for drawing-phase assertions.
const std = @import("std");
const g = @import("geometry.zig");
const f = @import("font.zig");
const a = @import("atlas.zig");
const assets = @import("assets.zig");
const sc = @import("scene.zig");
const text = @import("text_system.zig");
const platform = @import("platform_types.zig");
const transform = @import("transformation.zig");
const grid = @import("layout/rounding.zig");
const glyph = @import("window_sprites/glyph.zig");
const svg = @import("window_sprites/svg.zig");
const animation = @import("window_sprites/animation.zig");
const P = g.Pixels;
const S = g.ScaledPixels;
const Point = g.Point(P);
const Bounds = g.Bounds(P);
const Mask = sc.ContentMask(P);
const ScaledMask = sc.ContentMask(S);
const Hsla = f.Hsla;
const Matrix = transform.TransformationMatrix;

pub const GlyphPaintState = glyph.GlyphPaintState;
pub const PreparedGlyphRun = glyph.PreparedGlyphRun;
pub const WindowGlyphCache = glyph.WindowGlyphCache;
pub const ResolvedGlyph = glyph.ResolvedGlyph;
pub const MAX_GLYPH_CACHE_ENTRIES = glyph.MAX_GLYPH_CACHE_ENTRIES;
pub const SvgContent = svg.SvgContent;
pub const ParsedSvg = svg.ParsedSvg;
pub const FrameRecords = @import("window_sprites/records.zig").FrameRecords;
pub const FramePacer = animation.FramePacer;
pub const FrameDemand = animation.FrameDemand;
pub const requestAnimationFrame = animation.requestAnimationFrame;

/// Sample platform support and background appearance once per draw.
pub fn canUseSubpixelRendering(supported: bool, appearance: platform.WindowBackgroundAppearance) bool {
    return supported and appearance == .@"opaque";
}

/// Inputs read after the platform has prepared a frame.
pub const FrameOptions = struct {
    scale_factor: f32,
    full_refresh: bool,
    subpixel_supported: bool = false,
    background_appearance: platform.WindowBackgroundAppearance = .@"opaque",
    text_rendering_mode: f.TextRenderingMode = .platform_default,
};

/// Foreground painter. The borrowed dependencies must outlive this object.
/// Do not copy the owning painter after initialization.
pub const SpritePainter = struct {
    allocator: std.mem.Allocator,
    scene: *sc.Scene,
    text_system: *text.WindowTextSystem,
    sprite_atlas: a.PlatformAtlas,
    scale_factor: f32,
    content_mask: Mask,
    opacity: f32 = 1,
    text_rendering_mode: f.TextRenderingMode = .platform_default,
    can_use_subpixel_rendering: bool = false,
    glyph_cache: WindowGlyphCache,
    image_atlas_cache: a.WindowImageAtlasCache,
    painted_images: a.PaintRecords,
    records: ?FrameRecords = null,
    /// Optional borrowed flag for hosts with a distinct prepaint phase.
    paint_phase: ?*const bool = null,
    last_atlas_scale_factor: f32,
    scene_animation_interval: ?std.Io.Duration = null,
    deferred_error: ?anyerror = null,

    pub fn init(
        allocator: std.mem.Allocator,
        scene: *sc.Scene,
        text_system: *text.WindowTextSystem,
        sprite_atlas: a.PlatformAtlas,
        scale_factor: f32,
        content_mask: Mask,
    ) SpritePainter {
        return .{
            .allocator = allocator,
            .scene = scene,
            .text_system = text_system,
            .sprite_atlas = sprite_atlas,
            .scale_factor = scale_factor,
            .content_mask = content_mask,
            .last_atlas_scale_factor = scale_factor,
            .glyph_cache = .init(allocator),
            .image_atlas_cache = .init(allocator, a.max_inactive_image_atlas_bytes),
            .painted_images = .init(allocator),
        };
    }

    pub fn deinit(self: *SpritePainter) void {
        self.painted_images.deinit();
        self.image_atlas_cache.deinit();
        self.glyph_cache.deinit();
        self.* = undefined;
    }

    /// The window clears Scene and its external journal before rebuilding.
    /// Scale changes only evict atlas entries on a full refresh, since
    /// partially reused records can still reference the previous scale.
    pub fn beginFrame(self: *SpritePainter, options: FrameOptions) void {
        self.deferred_error = null;
        self.painted_images.clear();
        self.scale_factor = options.scale_factor;
        self.text_rendering_mode = options.text_rendering_mode;
        self.can_use_subpixel_rendering = canUseSubpixelRendering(options.subpixel_supported, options.background_appearance);
        const changed = options.full_refresh and self.last_atlas_scale_factor != self.scale_factor;
        if (changed) {
            self.sprite_atlas.removeStaleForScale(self.scale_factor);
            self.last_atlas_scale_factor = self.scale_factor;
        }
        if (self.sprite_atlas.takeGlyphsInvalidated() or changed) self.glyph_cache.clear();
    }

    /// Pair with the platform's atlas reset and invalidate cached frame
    /// records before the next draw.
    pub fn handleDeviceLost(self: *SpritePainter) void {
        self.glyph_cache.clear();
        self.image_atlas_cache.handleDeviceLost();
    }

    /// The text hook closes layers in a void defer. A failed close leaves
    /// Scene incomplete. Preserve the original cause until the frame is
    /// discarded, including when this was the final line in the frame.
    pub fn checkPaint(self: *const SpritePainter) !void {
        if (self.deferred_error) |err| return err;
    }

    fn assertPainting(self: *const SpritePainter) void {
        if (self.paint_phase) |active| std.debug.assert(active.*);
    }

    /// Finish a scene built directly, with no external journal.
    pub fn finishFrame(self: *SpritePainter) !void {
        try self.checkPaint();
        if (self.records != null) return error.MissingReplayedImageKeys;
        try self.finishFrameWithImages(self.painted_images.keys.items);
    }

    /// Called once after all cached child records have been replayed.
    pub fn finishFrameWithImages(self: *SpritePainter, rendered: []const a.ImageTileKey) !void {
        try self.checkPaint();
        try self.scene.finish();
        try self.finishRecordedFrame(rendered);
    }

    /// A journal owner has already sorted and finalized this scene.
    pub fn finishRecordedFrame(self: *SpritePainter, rendered: []const a.ImageTileKey) !void {
        try self.checkPaint();
        try self.image_atlas_cache.finishFrame(self.sprite_atlas, rendered);
        self.scene_animation_interval = self.scene.animationFrameInterval();
    }

    /// Use the same monotonic epoch for all windows. A simulated clock
    /// preceding that epoch samples the starting pose.
    pub fn advanceSceneAnimations(self: *SpritePainter, now: std.Io.Timestamp, synced_animation_epoch: std.Io.Timestamp) void {
        const elapsed = @max(0, now.nanoseconds -| synced_animation_epoch.nanoseconds);
        self.scene.advanceAnimations(.fromNanoseconds(elapsed));
    }

    fn journal(self: *const SpritePainter) ?FrameRecords {
        const records = self.records orelse return null;
        return if (records.isAtRoot()) null else records;
    }

    fn insert(self: *SpritePainter, value: anytype) !void {
        try self.checkPaint();
        if (self.journal()) |records| {
            try records.paint(.{ .primitive = sc.Primitive.from(value) });
        } else try self.scene.insertPrimitive(value);
    }

    /// Cover the logical clip outward, keeping zero and inverted clips empty.
    pub fn snappedContentMask(self: *const SpritePainter) ScaledMask {
        const b = self.content_mask.bounds;
        const scale = self.scale_factor;
        const left = grid.floorToDevicePixel(b.left().value, scale);
        const top = grid.floorToDevicePixel(b.top().value, scale);
        const start = g.Point(S).init(.init(left), .init(top));
        if (b.isEmpty()) return .{ .bounds = .init(start, .{}) };
        const right = @max(left, grid.ceilToDevicePixel(b.right().value, scale));
        const bottom = @max(top, grid.ceilToDevicePixel(b.bottom().value, scale));
        return .{ .bounds = .fromCorners(start, .init(.init(right), .init(bottom))) };
    }

    pub fn beginTextLayer(self: *SpritePainter) !void {
        self.assertPainting();
        try self.checkPaint();
        if (self.journal()) |records| return records.paint(.start_layer);
        try self.scene.pushLayer();
    }

    pub fn endTextLayer(self: *SpritePainter) void {
        if (self.deferred_error != null) return;
        const result = if (self.journal()) |records| records.paint(.end_layer) else self.scene.popLayer();
        result catch |err| {
            self.deferred_error = err;
        };
    }

    pub fn glyphPaintState(self: *const SpritePainter) GlyphPaintState {
        return .{ .content_mask = self.snappedContentMask() };
    }

    /// Resolve rendering mode per font and dilation per unmodified color.
    pub fn prepareGlyphRun(self: *const SpritePainter, state: *GlyphPaintState, font_id: f.FontId, font_size: P, color: Hsla) !PreparedGlyphRun {
        try self.checkPaint();
        const system = self.text_system.text_system;
        if (state.resolved_font == null or !font_id.eql(state.resolved_font.?.id) or !font_size.eql(state.resolved_font.?.size)) {
            state.resolved_font = .{ .id = font_id, .size = font_size };
            state.subpixel_rendering = self.can_use_subpixel_rendering and switch (self.text_rendering_mode) {
                .platform_default => system.recommendedRenderingMode(font_id, font_size) == .subpixel,
                .subpixel => true,
                .grayscale => false,
            };
        }
        if (state.raw_color == null or !color.eql(state.raw_color.?)) {
            state.raw_color = color;
            state.dilation = system.glyphDilationForColor(color);
            state.color = color.opacity(self.opacity);
        }
        return .{
            .content_mask = state.content_mask,
            .font_id = font_id,
            .font_size = font_size,
            .subpixel_rendering = state.subpixel_rendering,
            .color = state.color,
            .dilation = state.dilation,
        };
    }

    /// Paint a shaped glyph at a logical baseline.
    pub fn paintGlyph(self: *SpritePainter, origin: Point, font_id: f.FontId, glyph_id: f.GlyphId, font_size: P, color: Hsla) !void {
        self.assertPainting();
        var state = self.glyphPaintState();
        const run = try self.prepareGlyphRun(&state, font_id, font_size, color);
        try self.paintGlyphWithState(&run, origin, glyph_id);
    }

    pub fn paintGlyphWithState(self: *SpritePainter, run: *const PreparedGlyphRun, origin: Point, glyph_id: f.GlyphId) !void {
        try self.checkPaint();
        const baseline = glyph.Baseline.quantize(origin.scale(self.scale_factor));
        const params = f.RenderGlyphParams{
            .font_id = run.font_id,
            .glyph_id = glyph_id,
            .font_size = run.font_size,
            .subpixel_variant = baseline.variant,
            .scale_factor = self.scale_factor,
            .subpixel_rendering = run.subpixel_rendering,
            .dilation = run.dilation,
        };
        // Keep the common resident lookup in the shaped-line loop. Misses
        // still go through the cache's out-of-line lookup and upload paths.
        const resolved = try @call(.always_inline, WindowGlyphCache.resolveGlyph, .{
            &self.glyph_cache, params, baseline.origin, run.content_mask.bounds, self.text_system, self.sprite_atlas,
        }) orelse return;

        const sprite = @import("window_sprites/records.zig").Glyph{
            .bounds = resolved.bounds,
            .content_mask = run.content_mask,
            .color = run.color,
            .tile = resolved.tile,
            .subpixel = run.subpixel_rendering,
        };
        try self.checkPaint();
        if (self.journal()) |records| return records.paintGlyph(&sprite);
        try self.scene.insertPrimitive(sprite.primitive());
    }

    const ShapedGlyph = @import("line_layout.zig").ShapedGlyph;
    const Span = struct {
        origin_x: f32,
        start_x: f32,
        y: f32,
        scale: f32,
        default_y: S,
        default_dy: u8,
        prepared: WindowGlyphCache.PreparedKey,

        inline fn originX(self: *const Span, item: *const ShapedGlyph) f32 {
            return self.origin_x + (item.position.x.value - self.start_x);
        }

        inline fn baseline(self: *const Span, item: *const ShapedGlyph) glyph.Baseline {
            const bx, const dx = glyph.Baseline.axisX(self.originX(item) * self.scale);
            const by, const dy = if (item.position.y.value == 0)
                .{ self.default_y, self.default_dy }
            else
                glyph.Baseline.axisY((self.y + item.position.y.value) * self.scale);
            return .{ .origin = .init(bx, by), .variant = .init(dx, dy) };
        }

        // No calls out or allocation while borrowing the map, record and
        // active layer. Stop before the first glyph that needs any of them
        // to change. The ordinary path handles just that glyph, then retries.
        inline fn recordResident(self: *const Span, run: *const PreparedGlyphRun, items: []const ShapedGlyph, resident: WindowGlyphCache.Resident, writer: anytype) usize {
            const mask = run.content_mask.bounds;
            if (!std.math.isFinite(mask.right().value) or !std.math.isFinite(mask.bottom().value)) return 0;
            for (items, 0..) |*item, i| {
                if (item.is_emoji) return i;
                const base = self.baseline(item);
                const entry = resident.get(self.prepared, item.id, base.variant) orelse return i;
                const tile = entry.tile orelse {
                    if (entry.raster_bounds.isZero()) continue;
                    return i;
                };
                const origin = base.origin.add(entry.origin_f);
                // For finite coordinates a non-empty visibleIntersection
                // already implies strict overlap. Preserve both original
                // clip tests on the exceptional total-order float path.
                if (!std.math.isFinite(origin.x.value) or !std.math.isFinite(origin.y.value)) return i;
                // A horizontally clipped paragraph can extend far beyond
                // the viewport. Reject resident tiles individually, since
                // bidi runs, combining marks and negative bearings can
                // return to the visible area later in the same span.
                if (origin.x.value >= mask.right().value or
                    origin.x.value + entry.tile_size_f.width.value <= mask.left().value) continue;
                if (!writer.append(&.{
                    .bounds = .init(origin, entry.tile_size_f),
                    .content_mask = run.content_mask,
                    .color = run.color,
                    .tile = tile,
                    .subpixel = run.subpixel_rendering,
                })) return i;
            }
            return items.len;
        }
    };

    /// Paint a uniformly styled span of shaped glyphs, hoisting paint checks,
    /// journal dispatch, baseline Y quantization, and invariant glyph key fields.
    pub fn paintGlyphSpan(
        self: *SpritePainter,
        run: *const PreparedGlyphRun,
        state: *const GlyphPaintState,
        origin_x: P,
        start_x: P,
        row_y: f32,
        glyphs: []const ShapedGlyph,
    ) !void {
        try self.checkPaint();
        const scale = self.scale_factor;
        const records = self.journal();
        const native = if (records) |r| r.native_records else null;
        const prepared = WindowGlyphCache.PreparedKey.init(run, scale);
        const default_y, const default_dy = glyph.Baseline.axisY((row_y + 0.0) * scale);
        const span = Span{
            .origin_x = origin_x.value,
            .start_x = start_x.value,
            .y = row_y,
            .scale = scale,
            .default_y = default_y,
            .default_dy = default_dy,
            .prepared = prepared,
        };
        const mask = run.content_mask.bounds;
        const subpixel = run.subpixel_rendering;
        const RecordsGlyph = @import("window_sprites/records.zig").Glyph;
        var remaining = glyphs;
        while (remaining.len != 0) {
            if (native) |journal_records| {
                const count = span.recordResident(run, remaining, self.glyph_cache.resident(), journal_records.glyphWriter());
                remaining = remaining[count..];
                if (remaining.len == 0) return;
            } else if (records == null) {
                if (self.scene.layerGlyphWriter()) |writer| {
                    const count = span.recordResident(run, remaining, self.glyph_cache.resident(), writer);
                    remaining = remaining[count..];
                    if (remaining.len == 0) return;
                }
            }
            const item = &remaining[0];
            remaining = remaining[1..];
            if (item.is_emoji) {
                @branchHint(.unlikely);
                try self.paintEmojiWithState(state, .init(g.px(span.originX(item)), g.px(row_y + item.position.y.value)), run.font_id, item.id, run.font_size);
                continue;
            }
            const base = span.baseline(item);
            const resolved = try @call(.always_inline, WindowGlyphCache.resolvePreparedGlyph, .{
                &self.glyph_cache, prepared, run, scale, item.id, base.origin, base.variant, mask, self.text_system, self.sprite_atlas,
            }) orelse continue;
            if (records) |rec| {
                const sprite = RecordsGlyph{
                    .bounds = resolved.bounds,
                    .content_mask = run.content_mask,
                    .color = run.color,
                    .tile = resolved.tile,
                    .subpixel = subpixel,
                };
                if (native) |journal_records| {
                    try journal_records.insertGlyph(&sprite);
                } else try rec.paintGlyph(&sprite);
            } else if (subpixel) {
                const sprite = sc.SubpixelSprite{
                    .bounds = resolved.bounds,
                    .content_mask = run.content_mask,
                    .color = run.color,
                    .tile = resolved.tile,
                };
                try self.scene.insertPrimitive(&sprite);
            } else {
                const sprite = sc.MonochromeSprite{
                    .bounds = resolved.bounds,
                    .content_mask = run.content_mask,
                    .color = run.color,
                    .tile = resolved.tile,
                };
                try self.scene.insertPrimitive(&sprite);
            }
        }
    }

    /// Emoji are untinted color bitmaps, always on whole device pixels.
    pub fn paintEmoji(self: *SpritePainter, origin: Point, font_id: f.FontId, glyph_id: f.GlyphId, font_size: P) !void {
        self.assertPainting();
        const state = self.glyphPaintState();
        try self.paintEmojiWithState(&state, origin, font_id, glyph_id, font_size);
    }

    fn snapPoint(self: *const SpritePainter, origin: Point) g.Point(S) {
        return .init(.init(grid.roundToDevicePixel(origin.x.value, self.scale_factor)), .init(grid.roundToDevicePixel(origin.y.value, self.scale_factor)));
    }

    pub fn paintEmojiWithState(self: *SpritePainter, state: *const GlyphPaintState, origin: Point, font_id: f.FontId, glyph_id: f.GlyphId, font_size: P) !void {
        try self.checkPaint();
        const resolved = try self.glyph_cache.resolveGlyph(.{
            .font_id = font_id,
            .glyph_id = glyph_id,
            .font_size = font_size,
            .scale_factor = self.scale_factor,
            .is_emoji = true,
        }, self.snapPoint(origin), state.content_mask.bounds, self.text_system, self.sprite_atlas) orelse return;
        try self.insert(sc.PolychromeSprite{
            .bounds = resolved.bounds,
            .content_mask = state.content_mask,
            .tile = resolved.tile,
            .opacity = self.opacity,
        });
    }

    /// Paint decorations in the same layer as their line. Wave geometry
    /// uses unrounded thickness even when the stroke snaps to one pixel.
    pub fn paintUnderline(self: *SpritePainter, origin: Point, width: P, style: f.UnderlineStyle) !void {
        self.assertPainting();
        const scale = self.scale_factor;
        const wave = @max(0, style.thickness.value) * scale;
        const thickness = grid.roundStrokeToDevicePixel(style.thickness.value, scale);
        const size = g.Size(S).init(.init(grid.roundStrokeToDevicePixel(width.value, scale)), .init(if (style.wavy) wave * 3 else thickness));
        try self.insert(sc.Underline{
            .bounds = .init(self.snapPoint(origin), size),
            .content_mask = self.snappedContentMask(),
            .wave_thickness = .init(wave),
            .thickness = .init(thickness),
            .color = (style.color orelse Hsla{}).opacity(self.opacity),
            .wavy = .from(style.wavy),
        });
    }

    pub fn paintStrikethrough(self: *SpritePainter, origin: Point, width: P, style: f.StrikethroughStyle) !void {
        try self.paintUnderline(origin, width, .{ .thickness = style.thickness, .color = style.color });
    }

    pub fn paintTextBackground(self: *SpritePainter, bounds: Bounds, color: Hsla) !void {
        self.assertPainting();
        try self.checkPaint();
        const background = color.opacity(self.opacity);
        if (background.isTransparent()) return;
        try self.insert(sc.Quad{
            .bounds = a.snapBounds(bounds, self.scale_factor),
            .content_mask = self.snappedContentMask(),
            .background = .from(background),
        });
    }

    /// A null data slice loads an embedded asset. Renderers provide
    /// renderAlphaMask(path, ?bytes, requested, max_dimension) !?SvgAlphaMask
    /// and intrinsicSize(path, ?bytes) !?Size(f32). Null means missing asset.
    /// The atlas consumes an owned mask or synchronously copies borrowed data.
    pub fn paintSvg(self: *SpritePainter, bounds: Bounds, path: []const u8, data: ?[]const u8, transformation: Matrix, color: Hsla, renderer: anytype) !void {
        const content: SvgContent = if (data) |bytes| .{ .bytes = bytes } else .embedded;
        try self.paintAnimatedSvg(bounds, path, content, transformation, null, color, renderer);
    }

    /// Keep intrinsic proportions even if the texture was capped. The
    /// initial transform participates in clipping and draw ordering.
    pub fn paintAnimatedSvg(self: *SpritePainter, bounds: Bounds, path: []const u8, content: SvgContent, transformation: Matrix, motion: ?sc.SpriteAnimation, color: Hsla, renderer: anytype) !void {
        self.assertPainting();
        try self.checkPaint();
        const snapped = a.snapBounds(bounds, self.scale_factor);
        const mask = try svg.lookup(self.allocator, self.sprite_atlas, path, content, a.svgMaskSize(snapped), renderer) orelse return;
        const sprite = sc.MonochromeSprite{
            .bounds = a.svgMaskBounds(snapped, mask.intrinsic),
            .content_mask = self.snappedContentMask(),
            .tile = mask.tile,
            .color = color.opacity(self.opacity),
            .transformation = transformation,
        };
        if (motion) |anim| {
            if (self.journal()) |records| {
                try records.paint(.{ .animated_sprite = .{ .sprite = sprite, .animation = anim } });
            } else try self.scene.insertAnimatedSprite(sprite, anim);
        } else try self.insert(sprite);
    }

    /// Convenience for SVG elements. Reduced motion and constant poses
    /// apply initial alpha once. Animated alpha is sampled by Scene instead.
    pub fn paintTimedSvg(self: *SpritePainter, bounds: Bounds, path: []const u8, content: SvgContent, timed: transform.TimedTransformation, reduce_motion: bool, color: Hsla, renderer: anytype) !void {
        const center = bounds.center();
        const pose = timed.initial();
        const motion = if (!reduce_motion and timed.isAnimated()) sc.SpriteAnimation.init(timed, center, self.scale_factor) else null;
        const base = if (motion == null) color.opacity(pose.alphaFactor()) else color;
        try self.paintAnimatedSvg(bounds, path, content, pose.intoMatrix(center, self.scale_factor), motion, base, renderer);
    }

    /// Borrow a decoded RenderImage. As in Window::paint_image, asking for
    /// a nonexistent frame panics only if that frame is actually requested.
    pub fn paintImage(self: *SpritePainter, bounds: Bounds, image_bounds: Bounds, corner_radii: g.Corners(P), data: *const assets.RenderImage, frame_index: usize, grayscale: bool) !void {
        self.paintImageSource(bounds, image_bounds, corner_radii, data.atlasSource(), frame_index, grayscale) catch |err| switch (err) {
            error.InvalidFrameIndex => @panic("paintImage requires a valid frame index"),
            else => return err,
        };
    }

    /// Media adapters may supply an atlas.ImageSource directly. This
    /// lower-level entry point preserves the atlas's error.InvalidFrameIndex.
    pub fn paintImageSource(self: *SpritePainter, bounds: Bounds, image_bounds: Bounds, corner_radii: g.Corners(P), source: a.ImageSource, frame_index: usize, grayscale: bool) !void {
        self.assertPainting();
        try self.checkPaint();
        const clip = self.snappedContentMask();
        const paint = a.ImagePaint{ .bounds = bounds, .image_bounds = image_bounds, .scale_factor = self.scale_factor, .content_mask = clip.bounds };
        const result = (if (self.records) |records|
            try self.image_atlas_cache.paintImage(source, frame_index, paint, self.sprite_atlas, records)
        else
            try self.image_atlas_cache.paintImage(source, frame_index, paint, self.sprite_atlas, &self.painted_images)) orelse return;
        try self.insert(sc.PolychromeSprite{
            .bounds = result.bounds,
            .content_mask = clip,
            .tile = result.tile,
            .opacity = self.opacity,
            .grayscale = .from(grayscale),
            .corner_radii = corner_radii.scale(self.scale_factor).clampRadiiForQuadSize(result.bounds.size),
        });
    }

    /// Borrow one Apple pixel buffer. Only retained scene or journal
    /// entries acquire a reference. The caller keeps its own reference.
    pub fn paintSurface(self: *SpritePainter, bounds: Bounds, image_buffer: sc.ImageBuffer) !void {
        self.assertPainting();
        if (!sc.PaintSurface.has_image_buffer) return error.UnsupportedSurface;
        try self.insert(sc.PaintSurface{
            .bounds = a.snapBounds(bounds, self.scale_factor),
            .content_mask = self.snappedContentMask(),
            .image_buffer = image_buffer,
        });
    }
};

test {
    _ = glyph;
    _ = animation;
    _ = @import("window_sprites/tests.zig");
}
