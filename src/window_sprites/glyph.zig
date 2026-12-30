//! Zig rewrite under Apache-2.0 of crates/gpui/src/window.rs (glyph state,
//! WindowGlyphCache and baseline quantization) from zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const g = @import("../geometry.zig");
const f = @import("../font.zig");
const a = @import("../atlas.zig");
const text = @import("../text_system.zig");
const grid = @import("../layout/rounding.zig");
const Allocator = std.mem.Allocator;
const Mask = @import("../scene.zig").ContentMask(g.ScaledPixels);
const Point = g.Point(g.ScaledPixels);
const Rect = g.Bounds(g.ScaledPixels);
const Params = f.RenderGlyphParams;

/// A line keeps its clip and the most recently resolved font and color.
/// Font and color may change independently at decoration boundaries.
pub const GlyphPaintState = struct {
    content_mask: Mask,
    resolved_font: ?struct { id: f.FontId, size: g.Pixels } = null,
    subpixel_rendering: bool = false,
    raw_color: ?f.Hsla = null,
    color: f.Hsla = .{},
    dilation: u8 = 0,
};

/// All non-positional state shared by a span with one font and color.
pub const PreparedGlyphRun = struct {
    content_mask: Mask,
    font_id: f.FontId,
    font_size: g.Pixels,
    subpixel_rendering: bool,
    color: f.Hsla,
    dilation: u8,
};

pub const Baseline = struct {
    origin: Point,
    variant: g.Point(u8),

    inline fn axis(coordinate: f32, comptime variants: u8) struct { g.ScaledPixels, u8 } {
        if (variants == 1) return .{ .init(grid.roundHalfTowardZero(coordinate)), 0 };
        const n: f32 = @floatFromInt(variants);
        const steps = grid.roundHalfTowardZero(coordinate * n);
        const quantized = steps / n;
        // Raster variants only translate right and down, including to the
        // left of zero. Truncating the integer part would lose the shift.
        const integer = @floor(quantized);
        if (variants == 4) {
            // Signed quarter steps modulo four select the raster variant
            // independently of the floating-point floor. At 2^25 and
            // beyond an f32 already has spacing of at least four steps.
            // The ordered test also excludes NaN and infinities from the
            // integer conversion. Keep the floating floor for signed zero.
            const variant: u8 = if (@abs(steps) < 0x1p25)
                @intCast(@as(u32, @bitCast(@as(i32, @intFromFloat(steps)))) & 3)
            else
                0;
            return .{ .init(integer), variant };
        }
        // The fractional part is in [0, 1) or NaN for non-finite input.
        const fraction = quantized - integer;
        return .{ .init(integer), if (fraction > 0) @intFromFloat(fraction * n) else 0 };
    }

    pub inline fn axisX(coordinate: f32) struct { g.ScaledPixels, u8 } {
        return axis(coordinate, f.SUBPIXEL_VARIANTS_X);
    }

    pub inline fn axisY(coordinate: f32) struct { g.ScaledPixels, u8 } {
        return axis(coordinate, f.SUBPIXEL_VARIANTS_Y);
    }

    pub fn quantize(scaled: Point) Baseline {
        const x, const dx = axis(scaled.x.value, f.SUBPIXEL_VARIANTS_X);
        const y, const dy = axis(scaled.y.value, f.SUBPIXEL_VARIANTS_Y);
        return .{ .origin = .init(x, y), .variant = .init(dx, dy) };
    }
};

pub const MAX_GLYPH_CACHE_ENTRIES = 16_384;

const CachedGlyph = struct {
    raster_bounds: a.DeviceBounds,
    origin_f: Point,
    tile_size_f: g.Size(g.ScaledPixels) = .{},
    tile: ?a.AtlasTile = null,
};

/// Actual post-rasterization extent and atlas coordinates.
pub const ResolvedGlyph = struct {
    bounds: Rect,
    tile: a.AtlasTile,

    inline fn init(origin: Point, tile: a.AtlasTile) ResolvedGlyph {
        return .{ .bounds = .init(origin, tile.bounds.size.toGeometry().map(g.ScaledPixels.from)), .tile = tile };
    }
};

const Raster = struct {
    allocator: Allocator,
    system: *text.TextSystem,
    params: Params,
    bounds: a.DeviceBounds,

    fn build(self: *const Raster) !?a.AtlasData {
        const bitmap = try self.system.rasterizeGlyphWithBounds(self.allocator, self.params, self.bounds);
        // PlatformAtlas consumes the allocation even when an upload fails.
        return .{ .size = bitmap.size, .bytes = bitmap.data, .owner = self.allocator };
    }
};

/// Canonicalize floats once at lookup. Keep every bit of the glyph, face
/// and rasterization parameters, including the vertical subpixel variant.
const GlyphKey = struct {
    face: usize,
    glyph: u64,
    size_scale: u64,

    inline fn init(params: Params) GlyphKey {
        const flags: u32 = @bitCast([4]u8{
            params.subpixel_variant.x,
            params.subpixel_variant.y,
            params.dilation,
            @as(u8, @intFromBool(params.is_emoji)) | (@as(u8, @intFromBool(params.subpixel_rendering)) << 1),
        });
        return .{
            .face = params.font_id.value,
            .glyph = params.glyph_id.value | (@as(u64, flags) << 32),
            .size_scale = params.font_size.bits() | (@as(u64, g.canonicalFloatBits(params.scale_factor)) << 32),
        };
    }

    inline fn eql(self: GlyphKey, other: GlyphKey) bool {
        return ((self.face ^ other.face) | (self.glyph ^ other.glyph) | (self.size_scale ^ other.size_scale)) == 0;
    }
};

/// Foreground-only cache. Bind it to a single window atlas and consume
/// invalidations once before painting each frame, never once per glyph.
pub const WindowGlyphCache = struct {
    const recent_count = 1024;
    const empty = std.math.maxInt(u16);

    allocator: Allocator,
    entries: std.AutoArrayHashMapUnmanaged(GlyphKey, CachedGlyph) = .empty,
    // Text spans usually repeat a small working set. Bypass the hash table
    // on exact hits. Keep indices, not pointers, so growth cannot invalidate
    // them. Entries are append-only until the entire cache is cleared.
    recent: [recent_count]u16 = @splat(empty),

    pub fn init(allocator: Allocator) WindowGlyphCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WindowGlyphCache) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *WindowGlyphCache) void {
        self.entries.clearRetainingCapacity();
        @memset(&self.recent, empty);
    }

    inline fn lookup(self: *WindowGlyphCache, params: Params, system: *text.TextSystem) !*CachedGlyph {
        const key = GlyphKey.init(params);
        const slot = (params.glyph_id.value +% key.face *% 131 +% @as(usize, params.subpixel_variant.x) *% 257 +% @as(usize, params.dilation) *% 73) & (recent_count - 1);
        const index = self.recent[slot];
        if (index != empty and key.eql(self.entries.keys()[index])) return &self.entries.values()[index];
        return self.lookupSlow(slot, key, params, system);
    }

    noinline fn lookupSlow(self: *WindowGlyphCache, slot: usize, key: GlyphKey, params: Params, system: *text.TextSystem) !*CachedGlyph {
        const index = self.entries.getIndex(key) orelse blk: {
            if (self.entries.count() >= MAX_GLYPH_CACHE_ENTRIES) self.clear();
            const bounds = try system.rasterBounds(params);
            const next = self.entries.count();
            try self.entries.putNoClobber(self.allocator, key, .{
                .raster_bounds = bounds,
                .origin_f = bounds.origin.map(g.ScaledPixels.from),
            });
            break :blk next;
        };
        self.recent[slot] = @intCast(index);
        return &self.entries.values()[index];
    }

    /// Loop-invariant glyph lookup fields for a homogeneously styled span.
    pub const PreparedKey = struct {
        face: usize,
        size_scale: u64,
        face_mix: usize,
        dilation: u8,
        mode: u8,

        pub inline fn init(run: *const PreparedGlyphRun, scale_factor: f32) PreparedKey {
            return .{
                .face = run.font_id.value,
                .size_scale = run.font_size.bits() | (@as(u64, g.canonicalFloatBits(scale_factor)) << 32),
                .face_mix = run.font_id.value *% 131 +% @as(usize, run.dilation) *% 73,
                .dilation = run.dilation,
                .mode = @as(u8, @intFromBool(run.subpixel_rendering)) << 1,
            };
        }

        inline fn key(self: PreparedKey, id: f.GlyphId, variant: g.Point(u8)) GlyphKey {
            const flags: u32 = @bitCast([4]u8{ variant.x, variant.y, self.dilation, self.mode });
            return .{
                .face = self.face,
                .glyph = id.value | (@as(u64, flags) << 32),
                .size_scale = self.size_scale,
            };
        }

        inline fn slot(self: PreparedKey, id: f.GlyphId, variant: g.Point(u8)) usize {
            return (id.value +% self.face_mix +% @as(usize, variant.x) *% 257) & (recent_count - 1);
        }
    };

    /// Read-only view for a callback-free sequence of resident glyphs.
    /// A cache miss can grow or clear the map. End this borrow before
    /// resolving any miss, uploading a glyph or invoking another painter.
    pub const Resident = struct {
        keys: []const GlyphKey,
        values: []const CachedGlyph,
        recent: *const [recent_count]u16,

        inline fn find(self: Resident, prepared: PreparedKey, id: f.GlyphId, variant: g.Point(u8)) ?u16 {
            const index = self.recent[prepared.slot(id, variant)];
            if (index == empty or !prepared.key(id, variant).eql(self.keys[index])) return null;
            return index;
        }

        pub inline fn get(self: Resident, prepared: PreparedKey, id: f.GlyphId, variant: g.Point(u8)) ?*const CachedGlyph {
            return &self.values[self.find(prepared, id, variant) orelse return null];
        }
    };

    pub inline fn resident(self: *const WindowGlyphCache) Resident {
        return .{ .keys = self.entries.keys(), .values = self.entries.values(), .recent = &self.recent };
    }

    pub inline fn resolvePreparedGlyph(
        self: *WindowGlyphCache,
        prepared: PreparedKey,
        run: *const PreparedGlyphRun,
        scale_factor: f32,
        glyph_id: f.GlyphId,
        baseline: Point,
        variant: g.Point(u8),
        mask: Rect,
        window_text: *text.WindowTextSystem,
        atlas: a.PlatformAtlas,
    ) !?ResolvedGlyph {
        const entry = if (self.resident().find(prepared, glyph_id, variant)) |index|
            &self.entries.values()[index]
        else
            try self.lookupSlow(prepared.slot(glyph_id, variant), prepared.key(glyph_id, variant), .{
                .font_id = run.font_id,
                .glyph_id = glyph_id,
                .font_size = run.font_size,
                .subpixel_variant = variant,
                .scale_factor = scale_factor,
                .subpixel_rendering = run.subpixel_rendering,
                .dilation = run.dilation,
            }, window_text.text_system);
        const origin = Point.init(.init(baseline.x.value + entry.origin_f.x.value), .init(baseline.y.value + entry.origin_f.y.value));
        if (entry.tile) |tile| {
            const hit = ResolvedGlyph{ .bounds = .init(origin, entry.tile_size_f), .tile = tile };
            return if (intersects(hit.bounds, mask)) hit else null;
        }
        if (entry.raster_bounds.isZero()) return null;
        return self.upload(entry, .{
            .font_id = run.font_id,
            .glyph_id = glyph_id,
            .font_size = run.font_size,
            .subpixel_variant = variant,
            .scale_factor = scale_factor,
            .subpixel_rendering = run.subpixel_rendering,
            .dilation = run.dilation,
        }, origin, mask, window_text.text_system, atlas);
    }

    /// Cache empty ink and offscreen metrics. A rejected upload leaves the
    /// bounds available for a retry, with no tile until the upload succeeds.
    pub fn resolveGlyph(
        self: *WindowGlyphCache,
        params: Params,
        baseline: Point,
        mask: Rect,
        window_text: *text.WindowTextSystem,
        atlas: a.PlatformAtlas,
    ) !?ResolvedGlyph {
        const system = window_text.text_system;
        const entry = try self.lookup(params, system);
        const origin = Point.init(.init(baseline.x.value + entry.origin_f.x.value), .init(baseline.y.value + entry.origin_f.y.value));
        if (entry.tile) |tile| {
            const hit = ResolvedGlyph{ .bounds = .init(origin, entry.tile_size_f), .tile = tile };
            return if (intersects(hit.bounds, mask)) hit else null;
        }
        if (entry.raster_bounds.isZero()) return null;
        return self.upload(entry, params, origin, mask, system, atlas);
    }

    // ScaledPixels uses a total order for NaNs. For ordered coordinates
    // a strict overlap is exactly Bounds.intersects, including signed zero.
    inline fn intersects(bounds: Rect, mask: Rect) bool {
        const left = bounds.left().value;
        const top = bounds.top().value;
        const right = bounds.right().value;
        const bottom = bounds.bottom().value;
        if (left < mask.right().value and mask.left().value < right and
            top < mask.bottom().value and mask.top().value < bottom) return true;
        if (left >= mask.right().value or mask.left().value >= right or
            top >= mask.bottom().value or mask.top().value >= bottom) return false;
        return intersectsSlow(bounds, mask);
    }

    noinline fn intersectsSlow(bounds: Rect, mask: Rect) bool {
        return bounds.intersects(mask);
    }

    // Keep atlas lookup, rasterization and their temporary storage off
    // the resident glyph path, even when inlined into a long text span.
    noinline fn upload(
        self: *WindowGlyphCache,
        entry: *CachedGlyph,
        params: Params,
        origin: Point,
        mask: Rect,
        system: *text.TextSystem,
        atlas: a.PlatformAtlas,
    ) !?ResolvedGlyph {
        const raster = entry.raster_bounds;
        // Until rasterized, ink may extend by one pixel on a shifted axis.
        var size = raster.size.map(g.ScaledPixels.from);
        if (params.subpixel_variant.x != 0) size.width.value += 1;
        if (params.subpixel_variant.y != 0) size.height.value += 1;
        if (!Rect.init(origin, size).intersects(mask)) return null;

        const source = Raster{ .allocator = self.allocator, .system = system, .params = params, .bounds = raster };
        const tile = try atlas.getOrInsertWith(.{ .glyph = params }, .init(&source, Raster.build)) orelse
            return error.MissingGlyphTile;
        entry.tile = tile;
        entry.tile_size_f = tile.bounds.size.toGeometry().map(g.ScaledPixels.from);
        return .{ .bounds = .init(origin, entry.tile_size_f), .tile = tile };
    }
};

test "subpixel placement agrees with a signed integer grid including midpoint ties" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(0x5ba5e1);
    const random = prng.random();
    for (0..10_000) |_| {
        const x = random.int(i16);
        const y = random.int(i16);
        const result = Baseline.quantize(.init(.init(@as(f32, @floatFromInt(x)) / 8), .init(@as(f32, @floatFromInt(y)) / 8)));
        const quarters = @divTrunc(x, 2);
        try t.expectEqual(@as(f32, @floatFromInt(@divFloor(quarters, 4))), result.origin.x.value);
        try t.expectEqual(@as(u8, @intCast(@mod(quarters, 4))), result.variant.x);
        const nearest = @divTrunc(@as(i32, y) + @as(i32, if (y < 0) -3 else 3), 8);
        try t.expectEqual(@as(f32, @floatFromInt(nearest)), result.origin.y.value);
        try t.expectEqual(0, result.variant.y);
    }
    // Like a saturating float cast, non-finite inputs cannot trap.
    const invalid = Baseline.quantize(.init(.init(std.math.inf(f32)), .init(std.math.nan(f32))));
    try t.expectEqual(g.Point(u8){}, invalid.variant);
}

test "glyph raster variants match fractional placement over all f32 exponents and both signs" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(0xff00_d414);
    const random = prng.random();
    for (0..65536) |i| {
        const exp: u32 = @intCast(i >> 7);
        const bits = (exp << 23) | (if (i & 127 == 0) @as(u32, 0) else random.int(u23));
        const coordinate: f32 = @bitCast(bits);
        const origin, const variant = Baseline.axisX(coordinate);
        const snapped = grid.roundHalfTowardZero(coordinate * 4) / 4;
        const expected = @floor(snapped);
        if (std.math.isNan(expected)) {
            try t.expect(std.math.isNan(origin.value));
        } else try t.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(origin.value)));
        const delta = snapped - expected;
        try t.expectEqual(if (delta > 0) @as(u8, @intFromFloat(delta * 4)) else 0, variant);
    }
}

test "resident glyph clipping and quantization retain strict edges and total float ordering" {
    const t = std.testing;
    const numberAs = @import("../geometry/units.zig").numberAs;
    var rng = std.Random.DefaultPrng.init(0x1ee4d469 ^ @as(u64, t.random_seed));
    const random = rng.random();
    const edges = [_]f32{ 0, -0.0, 1, -1, 0.125, -0.125, 0.5, -0.5, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), -std.math.nan(f32) };
    for (0..8192) |i| {
        const x: f32 = if (i < edges.len * edges.len) edges[i % edges.len] else @bitCast(random.int(u32));
        const y: f32 = if (i < edges.len * edges.len) edges[i / edges.len] else @bitCast(random.int(u32));
        const scaled = Point.init(.init(x), .init(y));
        const reference_x = grid.roundHalfTowardZero(x * 4) / 4;
        const reference_y = grid.roundHalfTowardZero(y);
        const snapped = Baseline.quantize(scaled);
        try t.expect(snapped.origin.x.value == @floor(reference_x) or (std.math.isNan(snapped.origin.x.value) and std.math.isNan(reference_x)));
        try t.expect(snapped.origin.y.value == @floor(reference_y) or (std.math.isNan(snapped.origin.y.value) and std.math.isNan(reference_y)));
        try t.expectEqual(numberAs(u8, (reference_x - @floor(reference_x)) * 4), snapped.variant.x);
        try t.expectEqual(0, snapped.variant.y);
        const bounds = Rect.init(scaled, .init(.init(1), .init(1)));
        const mask = Rect.init(.{}, .init(.init(1), .init(1)));
        try t.expectEqual(bounds.intersects(mask), WindowGlyphCache.intersects(bounds, mask));
        try t.expectEqual(mask.intersects(bounds), WindowGlyphCache.intersects(mask, bounds));
    }
}
