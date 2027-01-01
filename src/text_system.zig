//! Text resolution, shaping, glyph reporting and rendering. Zig rewrite of
//! crates/gpui/src/text_system.rs, text_system/line.rs and the text backend in
//! platform.rs, zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37
//! (Apache-2.0). See font.zig, line_layout.zig and line_wrapper.zig for the
//! associated value types and algorithms.
//!
//! TextSystem borrows a stable backend and provides synchronized shared caches.
//! Use a thread-safe allocator when sharing between threads. Its address must
//! remain stable while windows or line wrappers borrow it. Each WindowTextSystem
//! belongs to a single UI thread. Shaped lines retain their layout and UTF-8
//! bytes independently of the cache. Keep all allocators and Io alive until
//! the last object using them is released.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const g = @import("geometry.zig");
const px = g.px;
const Pixels = g.Pixels;
const DeviceBounds = g.Bounds(g.DevicePixels);
const f = @import("font.zig");
const Font = f.Font;
const FontId = f.FontId;
const l = @import("line_layout.zig");
const w = @import("line_wrapper.zig");
const backend_api = @import("text_system/platform.zig");
const missing = @import("text_system/missing.zig");
pub const PlatformTextSystem = backend_api.PlatformTextSystem;
pub const NoopTextSystem = backend_api.NoopTextSystem;
pub const GenericFontFamily = backend_api.GenericFontFamily;
pub const FontData = backend_api.FontData;
pub const RasterizedGlyph = backend_api.RasterizedGlyph;
pub const getGammaCorrectionRatios = backend_api.getGammaCorrectionRatios;
pub const freeFontNames = backend_api.freeFontNames;
pub const MissingGlyphReceiver = missing.MissingGlyphReceiver;
pub const MAX_RASTER_BOUNDS = 1 << 16;
pub const MAX_IDLE_WRAPPERS = 64;
pub const MAX_DENSE_FONT_METRICS = 256;
pub const fallback_font_stack = [_][]const u8{
    "Lilex",        "IBM Plex Sans", "Helvetica", "Segoe UI",    "Ubuntu",
    "Adwaita Sans", "Cantarell",     "Noto Sans", "DejaVu Sans", "Arial",
};

fn Measurements(comptime T: type) type {
    return struct {
        pub fn boundingBox(self: *T, id: FontId, size: Pixels) !g.Bounds(Pixels) {
            return (try self.readMetrics(id)).boundingBoxPx(size);
        }
        pub fn unitsPerEm(self: *T, id: FontId) !u32 {
            return (try self.readMetrics(id)).units_per_em;
        }
        pub fn capHeight(self: *T, id: FontId, size: Pixels) !Pixels {
            return (try self.readMetrics(id)).capHeightPx(size);
        }
        pub fn xHeight(self: *T, id: FontId, size: Pixels) !Pixels {
            return (try self.readMetrics(id)).xHeightPx(size);
        }
        pub fn ascent(self: *T, id: FontId, size: Pixels) !Pixels {
            return (try self.readMetrics(id)).ascentPx(size);
        }
        /// Signed descent in y-up coordinates.
        pub fn descent(self: *T, id: FontId, size: Pixels) !Pixels {
            return (try self.readMetrics(id)).descentPx(size);
        }
        pub fn baselineOffset(self: *T, id: FontId, size: Pixels, line_height: Pixels) !Pixels {
            return (try self.readMetrics(id)).baselineOffset(size, line_height);
        }
        /// Shape one scalar in isolation. Kerning and ligatures may give a
        /// different total advance when shaping a complete string.
        pub fn layoutWidth(self: *T, id: FontId, size: Pixels, character: u21) !Pixels {
            var buf: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(character, &buf);
            return self.singleCharWidth(buf[0..len], size, &.{.{ .len = len, .font_id = id }});
        }
    };
}

const CachedFont = union(enum) { direct: FontId, fallback: FontId, missing: anyerror };

/// Hash the same canonical glyph key for both the shared bounds cache and
/// the window's resident glyphs. A fixed-size, padding-free input avoids a
/// streaming hash update for each small field on every painted glyph.
pub const GlyphCacheContext = struct {
    pub fn hash(_: GlyphCacheContext, params: f.RenderGlyphParams) u64 {
        const flags = [4]u8{
            params.subpixel_variant.x,
            params.subpixel_variant.y,
            params.dilation,
            @as(u8, @intFromBool(params.is_emoji)) | (@as(u8, @intFromBool(params.subpixel_rendering)) << 1),
        };
        const words = [4]u32{
            params.glyph_id.value,
            params.font_size.bits(),
            g.canonicalFloatBits(params.scale_factor),
            @bitCast(flags),
        };
        return std.hash.Wyhash.hash(params.font_id.value, std.mem.asBytes(&words));
    }

    pub fn eql(_: GlyphCacheContext, left: f.RenderGlyphParams, right: f.RenderGlyphParams) bool {
        return left.eql(right);
    }
};

const PoolEntry = struct {
    id: FontId,
    size: Pixels,
    last_returned: u64,
    widths: w.CharWidthCache,

    fn matches(self: *const PoolEntry, id: FontId, size: Pixels) bool {
        return self.id.eql(id) and self.size.eql(size);
    }
};

fn clearDescriptors(a: Allocator, map: anytype) void {
    var keys = map.keyIterator();
    while (keys.next()) |key| key.deinit(a);
    map.clearRetainingCapacity();
}

pub const TextSystem = struct {
    allocator: Allocator,
    io: Io,
    backend: PlatformTextSystem,
    generation: std.atomic.Value(usize) = .init(0),
    channel: *missing.Channel,
    reporting_lock: Io.Mutex = .init,
    reporting: bool = false,
    font_lock: Io.Mutex = .init,
    resolutions: std.HashMapUnmanaged(Font, CachedFont, Font.Context, 80) = .empty,
    // Values borrow the owned keys in resolutions.
    direct_fonts: std.AutoHashMapUnmanaged(FontId, Font) = .empty,
    metrics_lock: Io.Mutex = .init,
    metrics: std.AutoHashMapUnmanaged(FontId, f.FontMetrics) = .empty,
    raster_lock: Io.Mutex = .init,
    raster_bounds: std.HashMapUnmanaged(f.RenderGlyphParams, DeviceBounds, GlyphCacheContext, 80) = .empty,
    pool_lock: Io.Mutex = .init,
    pool: std.ArrayList(PoolEntry) = .empty,
    return_count: u64 = 0,

    const Measure = Measurements(@This());
    pub const boundingBox = Measure.boundingBox;
    pub const unitsPerEm = Measure.unitsPerEm;
    pub const capHeight = Measure.capHeight;
    pub const xHeight = Measure.xHeight;
    pub const ascent = Measure.ascent;
    pub const descent = Measure.descent;
    pub const baselineOffset = Measure.baselineOffset;
    pub const layoutWidth = Measure.layoutWidth;

    pub fn init(allocator: Allocator, io: Io, backend: PlatformTextSystem) !TextSystem {
        return .{ .allocator = allocator, .io = io, .backend = backend, .channel = try .create(allocator, io) };
    }

    pub fn deinit(self: *TextSystem) void {
        if (self.reporting) self.backend.removeMissingGlyphSink(self.channel.sink());
        self.channel.closeSender();
        const a = self.allocator;
        self.direct_fonts.deinit(a);
        clearDescriptors(a, &self.resolutions);
        self.resolutions.deinit(a);
        self.metrics.deinit(a);
        self.raster_bounds.deinit(a);
        self.clearPool();
        self.pool.deinit(a);
        self.* = undefined;
    }

    pub fn platform(self: *const TextSystem) PlatformTextSystem {
        return self.backend;
    }

    pub fn fontGeneration(self: *const TextSystem) usize {
        return self.generation.load(.acquire);
    }

    /// Returns sorted, unique names. Call freeFontNames with the same allocator.
    pub fn allFontNames(self: *TextSystem, allocator: Allocator) ![][]const u8 {
        const names = try self.backend.allFontNames(allocator);
        std.mem.sortUnstable([]const u8, names, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        var n: usize = 0;
        for (names) |name| {
            if (n > 0 and std.mem.eql(u8, names[n - 1], name)) {
                allocator.free(name);
            } else {
                names[n] = name;
                n += 1;
            }
        }
        if (n == names.len) return names;
        errdefer {
            for (names[0..n]) |name| allocator.free(name);
            allocator.free(names);
        }
        return allocator.realloc(names, n);
    }

    pub fn takeMissingGlyphReceiver(self: *TextSystem) ?MissingGlyphReceiver {
        return self.channel.takeReceiver();
    }
    pub fn enableMissingGlyphReporting(self: *TextSystem) void {
        self.reporting_lock.lockUncancelable(self.io);
        defer self.reporting_lock.unlock(self.io);
        self.backend.setMissingGlyphSink(self.channel.sink());
        self.reporting = true;
    }
    pub fn disableMissingGlyphReporting(self: *TextSystem) void {
        self.reporting_lock.lockUncancelable(self.io);
        defer self.reporting_lock.unlock(self.io);
        if (self.reporting) self.backend.removeMissingGlyphSink(self.channel.sink());
        self.reporting = false;
        self.channel.reset();
    }

    fn clearPool(self: *TextSystem) void {
        for (self.pool.items) |*entry| entry.widths.deinit(self.allocator);
        self.pool.clearRetainingCapacity();
    }

    /// Invalidate previously resolved names, glyph bounds, idle wrappers and
    /// window layouts only after the backend has accepted the new fonts.
    pub fn addFonts(self: *TextSystem, fonts: []const []const u8) !void {
        try self.backend.addFonts(fonts);
        {
            self.font_lock.lockUncancelable(self.io);
            defer self.font_lock.unlock(self.io);
            self.direct_fonts.clearRetainingCapacity();
            clearDescriptors(self.allocator, &self.resolutions);
        }
        {
            self.raster_lock.lockUncancelable(self.io);
            defer self.raster_lock.unlock(self.io);
            self.raster_bounds.clearRetainingCapacity();
        }
        self.channel.reset();
        self.pool_lock.lockUncancelable(self.io);
        defer self.pool_lock.unlock(self.io);
        self.clearPool();
        _ = self.generation.fetchAdd(1, .release);
    }

    /// The first descriptor that directly resolved to id. The caller owns the
    /// resulting clone, independently of later font installation.
    pub fn getFontForId(self: *TextSystem, allocator: Allocator, id: FontId) !?Font {
        self.font_lock.lockUncancelable(self.io);
        defer self.font_lock.unlock(self.io);
        const descriptor = self.direct_fonts.get(id) orelse return null;
        return try descriptor.clone(allocator);
    }

    // Called only with font_lock held. Do not remember allocation failures.
    fn lookup(self: *TextSystem, descriptor: Font) !CachedFont {
        if (self.resolutions.get(descriptor)) |value| return value;
        const result: CachedFont = if (self.backend.fontId(descriptor)) |id| .{ .direct = id } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .missing = err },
        };
        const a = self.allocator;
        try self.resolutions.ensureUnusedCapacity(a, 1);
        var key = try descriptor.clone(a);
        errdefer key.deinit(a);
        if (result == .direct and !self.direct_fonts.contains(result.direct))
            try self.direct_fonts.putNoClobber(a, result.direct, key);
        self.resolutions.putAssumeCapacityNoClobber(key, result);
        return result;
    }

    /// Resolve a descriptor, caching missing families and fallback selections.
    /// When the platform supplies no usable fonts, return the original error.
    pub fn resolveFont(self: *TextSystem, descriptor: Font) !FontId {
        self.font_lock.lockUncancelable(self.io);
        defer self.font_lock.unlock(self.io);
        const cached = try self.lookup(descriptor);
        switch (cached) {
            .direct, .fallback => |id| return id,
            .missing => {},
        }
        for (fallback_font_stack) |name| {
            const fallback = try self.lookup(.init(name));
            if (fallback == .direct) {
                self.resolutions.getPtr(descriptor).?.* = .{ .fallback = fallback.direct };
                return fallback.direct;
            }
        }
        return cached.missing;
    }

    /// A direct match only. The caller can inspect font data outside the lock.
    pub fn directFont(self: *TextSystem, descriptor: Font) !?FontId {
        self.font_lock.lockUncancelable(self.io);
        defer self.font_lock.unlock(self.io);
        const result = try self.lookup(descriptor);
        return if (result == .direct) result.direct else null;
    }

    /// Try explicit families first, carrying any remaining families as font
    /// fallbacks, then the default descriptor family and platform fallback stack.
    pub fn resolveFontStack(self: *TextSystem, descriptor: Font, families: []const []const u8) !?FontId {
        self.font_lock.lockUncancelable(self.io);
        defer self.font_lock.unlock(self.io);
        var candidate = descriptor;
        for (families, 0..) |family, i| {
            candidate.family = family;
            const found = try self.lookup(candidate);
            if (found != .direct) continue;
            if (i + 1 < families.len) {
                candidate.fallbacks = f.FontFallbacks.fromFonts(families[i + 1 ..]);
                const with_fallbacks = try self.lookup(candidate);
                if (with_fallbacks == .direct) return with_fallbacks.direct;
            }
            return found.direct;
        }
        const standard = try self.lookup(descriptor);
        if (standard == .direct) return standard.direct;
        for (fallback_font_stack) |name| {
            candidate.family = name;
            const fallback = try self.lookup(candidate);
            if (fallback == .direct) return fallback.direct;
        }
        return null;
    }

    pub fn prewarmFonts(self: *TextSystem, fonts: []const Font) !void {
        var ids: std.ArrayList(FontId) = .empty;
        defer ids.deinit(self.allocator);
        outer: for (fonts) |descriptor| {
            const id = try self.resolveFont(descriptor);
            for (ids.items) |existing| if (existing.eql(id)) continue :outer;
            try ids.append(self.allocator, id);
        }
        try self.backend.prewarmFonts(ids.items);
    }

    pub fn readMetrics(self: *TextSystem, id: FontId) !f.FontMetrics {
        self.metrics_lock.lockUncancelable(self.io);
        defer self.metrics_lock.unlock(self.io);
        if (self.metrics.get(id)) |metrics| return metrics;
        const metrics = try self.backend.fontMetrics(id);
        try self.metrics.put(self.allocator, id, metrics);
        return metrics;
    }

    pub fn typographicBounds(self: *TextSystem, id: FontId, size: Pixels, character: u21) !g.Bounds(Pixels) {
        const glyph = try self.backend.glyphForChar(id, character) orelse return error.GlyphNotFound;
        const b = try self.backend.typographicBounds(id, glyph);
        const em: f32 = @floatFromInt(try self.unitsPerEm(id));
        return .{
            .origin = g.point(px(b.origin.x / em * size.value), px(b.origin.y / em * size.value)),
            .size = g.size(px(b.size.width / em * size.value), px(b.size.height / em * size.value)),
        };
    }

    pub fn advance(self: *TextSystem, id: FontId, size: Pixels, character: u21) !g.Size(Pixels) {
        const glyph = try self.backend.glyphForChar(id, character) orelse return error.GlyphNotFound;
        const s = try self.backend.advance(id, glyph);
        const em: f32 = @floatFromInt(try self.unitsPerEm(id));
        return g.size(px(s.width / em * size.value), px(s.height / em * size.value));
    }

    fn singleCharWidth(self: *TextSystem, text: []const u8, size: Pixels, runs: []const l.FontRun) !Pixels {
        var layout = try self.backend.layoutLine(self.allocator, text, size, runs);
        defer layout.deinit(self.allocator);
        return layout.width;
    }

    pub fn emWidth(self: *TextSystem, id: FontId, size: Pixels) !Pixels {
        return (try self.typographicBounds(id, size, 'm')).size.width;
    }
    pub fn emAdvance(self: *TextSystem, id: FontId, size: Pixels) !Pixels {
        return (try self.advance(id, size, 'm')).width;
    }
    pub fn chWidth(self: *TextSystem, id: FontId, size: Pixels) !Pixels {
        return (try self.typographicBounds(id, size, '0')).size.width;
    }
    pub fn chAdvance(self: *TextSystem, id: FontId, size: Pixels) !Pixels {
        return (try self.advance(id, size, '0')).width;
    }

    pub fn rasterBounds(self: *TextSystem, params: f.RenderGlyphParams) !DeviceBounds {
        self.raster_lock.lockUncancelable(self.io);
        defer self.raster_lock.unlock(self.io);
        if (self.raster_bounds.get(params)) |bounds| return bounds;
        const bounds = try self.backend.glyphRasterBounds(params);
        if (self.raster_bounds.count() >= MAX_RASTER_BOUNDS) self.raster_bounds.clearRetainingCapacity();
        try self.raster_bounds.put(self.allocator, params, bounds);
        return bounds;
    }

    pub fn rasterizeGlyphWithBounds(self: *TextSystem, allocator: Allocator, params: f.RenderGlyphParams, bounds: DeviceBounds) !RasterizedGlyph {
        return self.backend.rasterizeGlyph(allocator, params, bounds);
    }

    pub fn glyphDilationForColor(self: *TextSystem, color: f.Hsla) u8 {
        return self.backend.glyphDilationForColor(color);
    }
    pub fn recommendedRenderingMode(self: *TextSystem, id: FontId, size: Pixels) f.TextRenderingMode {
        return self.backend.recommendedRenderingMode(id, size);
    }

    fn takeWidths(self: *TextSystem, id: FontId, size: Pixels) ?w.CharWidthCache {
        for (self.pool.items, 0..) |*entry, i| {
            if (entry.matches(id, size)) return self.pool.swapRemove(i).widths;
        }
        return null;
    }

    pub fn lineWrapper(self: *TextSystem, descriptor: Font, size: Pixels) !LineWrapperHandle {
        const generation = self.fontGeneration();
        const id = try self.resolveFont(descriptor);
        var wrapper = w.LineWrapper.init(self.allocator, id, size, self);
        self.pool_lock.lockUncancelable(self.io);
        defer self.pool_lock.unlock(self.io);
        if (self.takeWidths(id, size)) |widths| wrapper.char_widths = widths;
        return .{ .system = self, .generation = generation, .wrapper = wrapper };
    }
};

/// Exclusive use of a wrapper until deinit. Give each thread its own handle.
pub const LineWrapperHandle = struct {
    wrapper: w.LineWrapper,
    system: *TextSystem,
    generation: usize,

    pub fn deinit(self: *LineWrapperHandle) void {
        defer self.* = undefined;
        const system = self.system;
        const id = self.wrapper.font_id;
        const size = self.wrapper.font_size;
        var widths = self.wrapper.intoPoolableWidths() orelse return;
        system.pool_lock.lockUncancelable(system.io);
        defer system.pool_lock.unlock(system.io);
        if (self.generation != system.fontGeneration()) return widths.deinit(system.allocator);
        // Avoid shifting kilobytes of ASCII widths on each checkout. Only a
        // full pool needs an eviction scan, bounded by MAX_IDLE_WRAPPERS.
        system.return_count +%= 1;
        if (system.takeWidths(id, size)) |old| {
            var replaced = old;
            replaced.deinit(system.allocator);
        } else if (system.pool.items.len == MAX_IDLE_WRAPPERS) {
            var oldest: usize = 0;
            for (system.pool.items, 0..) |*entry, i| {
                if (system.return_count -% entry.last_returned > system.return_count -% system.pool.items[oldest].last_returned)
                    oldest = i;
            }
            var expired = system.pool.swapRemove(oldest);
            expired.widths.deinit(system.allocator);
        }
        system.pool.append(system.allocator, .{
            .id = id,
            .size = size,
            .last_returned = system.return_count,
            .widths = widths,
        }) catch widths.deinit(system.allocator);
    }
};

test "headless backend and shared cache smoke test" {
    const a = std.testing.allocator;
    var noop: NoopTextSystem = .{};
    var system = try TextSystem.init(a, std.testing.io, .init(&noop));
    defer system.deinit();
    const id = try system.resolveFont(.{});
    try std.testing.expectEqual(px(12), try system.layoutWidth(id, px(10), '🔥'));
    var receiver = system.takeMissingGlyphReceiver().?;
    defer receiver.deinit();
    try std.testing.expect(try receiver.tryRecv() == null);
}

const line_api = @import("text_system/line.zig");
const paint_api = @import("text_system/paint.zig");
pub const ShapedLine = line_api.ShapedLine;
pub const WrappedLine = line_api.WrappedLine;
pub const ShapedLineCursor = line_api.ShapedLineCursor;
pub const GlyphRasterData = line_api.GlyphRasterData;
pub const DecorationRun = line_api.DecorationRun;
pub const DecorationRange = paint_api.DecorationRange;
pub const paintLayout = paint_api.paintLayout;
pub const paintLayoutBackground = paint_api.paintLayoutBackground;

// An allocator may reject even a same-size remap. Transfer a full buffer
// directly so an exactly sized result never needs another allocation.
fn takeSlice(list: anytype, allocator: Allocator) Allocator.Error!@TypeOf(list.items) {
    if (list.items.len == list.capacity) return list.toOwnedSliceAssert();
    return list.toOwnedSlice(allocator);
}

/// Short-lived result storage for the text measurement pass. A single
/// hard line can wrap onto any number of rows and still fit here. Call
/// release unless ownership of the line or allocated slice was transferred.
pub const MeasurementBuffer = struct {
    one: [1]WrappedLine = undefined,

    pub fn shape(self: *MeasurementBuffer, system: *WindowTextSystem, text: []const u8, size: Pixels, runs: []const f.TextRun, wrap_width: ?Pixels, line_clamp: ?usize) ![]WrappedLine {
        return system.shapeInto(text, size, runs, wrap_width, line_clamp, &self.one);
    }

    pub fn contains(self: *const MeasurementBuffer, lines: []const WrappedLine) bool {
        return lines.len == 1 and lines.ptr == self.one[0..].ptr;
    }

    pub fn release(self: *MeasurementBuffer, a: Allocator, lines: []WrappedLine) void {
        if (self.contains(lines)) self.one[0].deinit() else WrappedLine.deinitMany(a, lines);
    }
};

/// Cached measurements, shaping, and frame-local layout reuse for a single
/// window. Use text_system for access to the underlying shared services.
pub const WindowTextSystem = struct {
    const FontIds = std.HashMapUnmanaged(Font, FontId, Font.Context, 80);

    allocator: Allocator,
    text_system: *TextSystem,
    cache: l.LineLayoutCache,
    labels: @import("text/layout.zig").LabelPool = .{},
    font_runs: std.ArrayList(l.FontRun) = .empty,
    generation: usize,
    font_ids: FontIds = .empty,
    // Borrow the map's owned key, never a caller's transient descriptor.
    // Clear before any insertion or invalidation can move or drop it.
    recent_font: ?FontIds.Entry = null,
    recent_style: ?*WrappedLine.SharedStyle = null,
    metrics: std.ArrayList(?f.FontMetrics) = .empty,

    const Measure = Measurements(@This());
    pub const boundingBox = Measure.boundingBox;
    pub const unitsPerEm = Measure.unitsPerEm;
    pub const capHeight = Measure.capHeight;
    pub const xHeight = Measure.xHeight;
    pub const ascent = Measure.ascent;
    pub const descent = Measure.descent;
    pub const baselineOffset = Measure.baselineOffset;
    pub const layoutWidth = Measure.layoutWidth;

    pub fn init(allocator: Allocator, system: *TextSystem) WindowTextSystem {
        return .{ .allocator = allocator, .text_system = system, .cache = .init(allocator, &system.backend, &system.generation), .generation = system.fontGeneration() };
    }

    pub fn deinit(self: *WindowTextSystem) void {
        self.labels.deinit();
        if (self.recent_style) |style| style.release(self.allocator);
        self.cache.deinit();
        self.font_runs.deinit(self.allocator);
        clearDescriptors(self.allocator, &self.font_ids);
        self.font_ids.deinit(self.allocator);
        self.metrics.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn fontGeneration(self: *const WindowTextSystem) usize {
        return self.text_system.fontGeneration();
    }
    pub fn layoutIndex(self: *WindowTextSystem) l.LineLayoutIndex {
        return self.cache.layoutIndex();
    }
    pub fn reuseLayouts(self: *WindowTextSystem, start: l.LineLayoutIndex, end: l.LineLayoutIndex) !void {
        return self.cache.reuseLayouts(start, end);
    }
    pub fn truncateLayouts(self: *WindowTextSystem, index: l.LineLayoutIndex) void {
        self.cache.truncateLayouts(index);
    }
    pub fn lastFrameWrappedLineCount(self: *const WindowTextSystem) usize {
        return self.cache.lastFrameWrappedLineCount();
    }
    pub fn finishFrame(self: *WindowTextSystem) void {
        self.cache.finishFrame();
    }

    pub fn resolveFont(self: *WindowTextSystem, descriptor: Font) !FontId {
        const generation = self.fontGeneration();
        if (self.generation != generation) {
            self.recent_font = null;
            clearDescriptors(self.allocator, &self.font_ids);
            self.generation = generation;
        }
        if (self.recent_font) |entry| {
            if (entry.key_ptr.eql(descriptor)) return entry.value_ptr.*;
        }
        if (self.font_ids.getEntry(descriptor)) |entry| {
            self.recent_font = entry;
            return entry.value_ptr.*;
        }
        const id = try self.text_system.resolveFont(descriptor);
        if (self.generation == self.fontGeneration()) {
            self.recent_font = null;
            try self.font_ids.ensureUnusedCapacity(self.allocator, 1);
            const slot = self.font_ids.getOrPutAssumeCapacity(try descriptor.clone(self.allocator));
            std.debug.assert(!slot.found_existing);
            slot.value_ptr.* = id;
            self.recent_font = .{ .key_ptr = slot.key_ptr, .value_ptr = slot.value_ptr };
        }
        return id;
    }

    pub fn readMetrics(self: *WindowTextSystem, id: FontId) !f.FontMetrics {
        if (id.value < self.metrics.items.len) {
            if (self.metrics.items[id.value]) |metrics| return metrics;
        }
        const metrics = try self.text_system.readMetrics(id);
        if (id.value < MAX_DENSE_FONT_METRICS) {
            const n = self.metrics.items.len;
            if (id.value >= n) {
                try self.metrics.resize(self.allocator, id.value + 1);
                @memset(self.metrics.items[n..], null);
            }
            self.metrics.items[id.value] = metrics;
        }
        return metrics;
    }

    fn singleCharWidth(self: *WindowTextSystem, text: []const u8, size: Pixels, runs: []const l.FontRun) !Pixels {
        const ref = try self.cache.layoutLine(text, size, runs, null);
        defer ref.release();
        return ref.layout.width;
    }

    pub fn emLayoutWidth(self: *WindowTextSystem, id: FontId, size: Pixels) !Pixels {
        return self.layoutWidth(id, size, 'm');
    }

    fn appendFontRun(self: *WindowTextSystem, run: f.TextRun, changed: bool) !void {
        const id = try self.resolveFont(run.font);
        if (!changed and self.font_runs.items.len != 0) {
            const previous = &self.font_runs.items[self.font_runs.items.len - 1];
            if (previous.font_id.eql(id)) {
                previous.len = std.math.add(usize, previous.len, run.len) catch return error.RunTooLong;
                return;
            }
        }
        try self.font_runs.append(self.allocator, .{ .font_id = id, .len = run.len });
    }

    /// Return a retained layout. The caller must release it. Background color
    /// alone does not affect glyph shaping on this single-line path.
    pub fn layoutLine(self: *WindowTextSystem, text: []const u8, size: Pixels, runs: []const f.TextRun, force_width: ?Pixels) !*l.LineRef {
        if (runs.len == 1) {
            const run = &runs[0];
            if (run.len > std.math.maxInt(u32)) return error.RunTooLong;
            const id = try self.resolveFont(run.font);
            return self.cache.layoutLine(text, size, &.{.{ .font_id = id, .len = run.len }}, force_width);
        }
        self.font_runs.clearRetainingCapacity();
        var previous: ?DecorationRun = null;
        for (runs) |run| {
            const style = try DecorationRun.fromRun(run);
            const changed = previous == null or !previous.?.sameStyle(style, false);
            try self.appendFontRun(run, changed);
            previous = style;
        }
        return self.cache.layoutLine(text, size, self.font_runs.items, force_width);
    }

    pub fn shapeLine(self: *WindowTextSystem, text: []const u8, size: Pixels, runs: []const f.TextRun, force_width: ?Pixels) !ShapedLine {
        if (std.mem.findScalar(u8, text, '\n') != null) return error.UnexpectedNewline;
        var styles: std.ArrayList(DecorationRun) = .empty;
        defer styles.deinit(self.allocator);
        for (runs) |run| {
            const style = try DecorationRun.fromRun(run);
            if (runs.len == 1) try styles.ensureTotalCapacityPrecise(self.allocator, 1);
            _ = try DecorationRun.append(&styles, self.allocator, style);
        }
        const ref = try self.layoutLine(text, size, runs, force_width);
        errdefer ref.release();
        return .fromRef(ref, try takeSlice(&styles, self.allocator));
    }

    // Paint attributes are independent of the shaping key. Retain just
    // the most recent uniform style and compare the entire decoration,
    // including the covered byte length, before borrowing it again.
    fn uniformStyle(self: *WindowTextSystem, run: DecorationRun) !*WrappedLine.SharedStyle {
        if (self.recent_style) |style| {
            if (style.runs[0].len == run.len and style.runs[0].sameStyle(run, true)) return style;
        }
        const next = try self.allocator.create(WrappedLine.SharedStyle);
        next.* = .{ .runs = .{run} };
        if (self.recent_style) |old| old.release(self.allocator);
        self.recent_style = next;
        return next;
    }

    /// Shape hard lines, limiting the combined number of hard and soft rows.
    /// The last row may overflow. Free with WrappedLine.deinitMany using the
    /// window allocator. Each line retains its own text and layout.
    pub fn shapeText(self: *WindowTextSystem, text: []const u8, size: Pixels, runs: []const f.TextRun, wrap_width: ?Pixels, line_clamp: ?usize) ![]WrappedLine {
        return self.shapeInto(text, size, runs, wrap_width, line_clamp, null);
    }

    fn shapeInto(self: *WindowTextSystem, text: []const u8, size: Pixels, runs: []const f.TextRun, wrap_width: ?Pixels, line_clamp: ?usize, scratch: ?*[1]WrappedLine) ![]WrappedLine {
        if (line_clamp == 0) return &.{};
        const a = self.allocator;
        var lines: std.ArrayList(WrappedLine) = .empty;
        errdefer {
            for (lines.items) |*line| line.deinit();
            lines.deinit(a);
        }
        var remaining = line_clamp;
        var run_index: usize = 0;
        var consumed: usize = 0;
        var hard_lines = std.mem.splitScalar(u8, text, '\n');
        while (hard_lines.next()) |line| {
            if (runs.len == 1 and line.len != 0 and line.len == text.len and runs[0].len >= line.len) {
                const style = try DecorationRun.fromRun(runs[0].withLen(line.len));
                const id = try self.resolveFont(runs[0].font);
                const result: []WrappedLine = if (scratch) |one| one else try a.alloc(WrappedLine, 1);
                errdefer if (scratch == null) a.free(result);
                // A platform layout callback can shape a second line on this
                // window and replace the cache's only reference to the style.
                const shared = (try self.uniformStyle(style)).retain();
                errdefer shared.release(a);
                const ref = try self.cache.layoutWrappedLine(line, size, &.{.{ .font_id = id, .len = line.len }}, wrap_width, line_clamp);
                result[0] = .fromRetainedStyle(ref, shared);
                return result;
            }
            self.font_runs.clearRetainingCapacity();
            var styles: std.ArrayList(DecorationRun) = .empty;
            defer styles.deinit(a);
            var left = line.len;
            while (left > 0) {
                while (run_index < runs.len and consumed == runs[run_index].len) {
                    run_index += 1;
                    consumed = 0;
                }
                if (run_index == runs.len) break;
                const run = runs[run_index];
                const part = run.withLen(@min(left, run.len - consumed));
                const style = try DecorationRun.fromRun(part);
                // One run covers the entire hard line, even if it wraps
                // onto many visual rows or continues across a newline.
                if (part.len == line.len) try styles.ensureTotalCapacityPrecise(a, 1);
                const changed = try DecorationRun.append(&styles, a, style);
                try self.appendFontRun(part, changed);
                consumed += part.len;
                left -= part.len;
            }
            const single = line.len == text.len or line_clamp == 1;
            if (!single) {
                try lines.ensureUnusedCapacity(a, 1);
            } else if (scratch == null) {
                try lines.ensureTotalCapacityPrecise(a, 1);
            }
            const ref = try self.cache.layoutWrappedLine(line, size, self.font_runs.items, wrap_width, remaining);
            errdefer ref.release();
            const wrapped = WrappedLine.fromRef(ref, try takeSlice(&styles, a));
            if (single and scratch != null) {
                scratch.?[0] = wrapped;
                return scratch.?;
            }
            lines.appendAssumeCapacity(wrapped);
            if (remaining) |*rows| {
                rows.* -= ref.layout.rowCount();
                if (rows.* == 0) break;
            }
            // A hard newline consumes one byte of its style run. Empty runs
            // do not consume input, even next to an empty hard line.
            while (run_index < runs.len and consumed == runs[run_index].len) {
                run_index += 1;
                consumed = 0;
            }
            if (run_index < runs.len) consumed += 1;
        }
        return takeSlice(&lines, a);
    }
};

test {
    _ = @import("text_system/tests.zig");
}
