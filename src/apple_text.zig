//! Native macOS and iOS text backend. Apache-2.0 Zig rewrite of
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37,
//! crates/gpui_platform_apple/src/{text_system,open_type}.rs.
//!
//! Initialize AppleTextSystem with an allocator and std.Io, then borrow its
//! stable address through PlatformTextSystem.init(&backend). Use a thread-safe
//! allocator for concurrent access. Stop users and detach the enclosing text
//! system before deinit. FontData may outlive this backend if its allocator
//! remains live. App fonts never enter the OS font registry.
//!
//! Link with -lc -lobjc -framework CoreFoundation -framework CoreText
//! -framework CoreGraphics. No window, application object or event loop needed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("geometry.zig");
const f = @import("font.zig");
const l = @import("line_layout.zig");
const p = @import("text_system/platform.zig");
const cf = @import("apple_text/native.zig");
const ot = @import("apple_text/open_type.zig");
const fonts = @import("apple_text/fonts.zig");
const raster = @import("apple_text/raster.zig");
const shape = @import("apple_text/shape.zig");
const DeviceBounds = g.Bounds(g.DevicePixels);

pub const PlatformTextSystem = p.PlatformTextSystem;
pub const Backend = AppleTextSystem;

/// Thread-safe registry, layout engine and glyph renderer. All FontIds are
/// stable until deinit. A separate lock permits cached draws during layout.
pub const AppleTextSystem = struct {
    allocator: Allocator,
    io: std.Io,
    lock: std.Io.RwLock = .init,
    state: fonts.State,
    sized: raster.SizedFonts = .{},
    tabs: shape.Tabs = .empty,
    short_lines: shape.ShortLines = .{},
    sink: ?f.MissingGlyphSink = null,
    serialized: std.AutoHashMapUnmanaged(f.FontId, p.FontData.Cached) = .empty,
    remaining: usize = 64 * 1024 * 1024,

    pub fn init(allocator: Allocator, io: std.Io) AppleTextSystem {
        return .{ .allocator = allocator, .io = io, .state = .{ .allocator = allocator } };
    }

    pub fn deinit(self: *AppleTextSystem) void {
        const a = self.allocator;
        var files = self.serialized.valueIterator();
        while (files.next()) |file| file.deinit();
        self.serialized.deinit(a);
        var styles = self.tabs.valueIterator();
        while (styles.next()) |entry| {
            cf.CFRelease(entry.attrs);
            cf.CFRelease(entry.style);
        }
        self.tabs.deinit(a);
        self.short_lines.clear(a);
        self.sized.deinit(a);
        self.state.deinit();
        self.* = undefined;
    }

    pub fn platform(self: *AppleTextSystem) PlatformTextSystem {
        return .init(self);
    }

    /// Copies the supplied files and publishes their faces atomically.
    pub fn addFonts(self: *AppleTextSystem, files: []const []const u8) !void {
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        try self.state.addFonts(files);
        self.short_lines.clear(self.allocator);
    }

    /// The sink runs synchronously during layout and must not reenter the
    /// backend. After replacement, no invocation of the old sink is in flight.
    pub fn setMissingGlyphSink(self: *AppleTextSystem, sink: ?f.MissingGlyphSink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.short_lines.clear(self.allocator);
        self.sink = sink;
    }

    pub fn removeMissingGlyphSink(self: *AppleTextSystem, sink: f.MissingGlyphSink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (sink.matches(self.sink)) self.sink = null;
    }

    /// The caller releases names with text_system/platform.freeFontNames.
    pub fn allFontNames(self: *AppleTextSystem, a: Allocator) ![][]const u8 {
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.state.allFontNames(a);
    }

    pub fn fontId(self: *AppleTextSystem, descriptor: f.Font) !f.FontId {
        {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            if (self.state.selections.get(descriptor)) |id| return id;
        }
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.select(descriptor);
    }

    pub fn genericFontFamily(_: *AppleTextSystem, family: p.GenericFontFamily) ?[]const u8 {
        return switch (family) {
            .serif => "Times New Roman",
            .sans_serif => "Helvetica",
            .monospace => "Menlo",
            .cursive => "Snell Roundhand",
            .fantasy => "Papyrus",
        };
    }

    /// Serialize outside the state lock. Only the first racing publisher
    /// spends the byte budget, and oversized files are still returned.
    pub fn fontData(self: *AppleTextSystem, id: f.FontId) !?p.FontData {
        const native = blk: {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            if (self.serialized.get(id)) |entry| if (entry.get()) |file| return file;
            break :blk (self.state.get(id) catch return null).native;
        };
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        if (!ot.hasReadableGlyphs(native)) return null;
        var file = try ot.mapSystemFont(self.allocator, self.io, native) orelse
            try ot.serializeFace(self.allocator, native) orelse return null;
        errdefer file.deinit();
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.serialized.getPtr(id)) |entry| {
            if (entry.get()) |winner| {
                file.deinit();
                return winner;
            }
            const next = try p.FontData.Cached.init(self.allocator, &file, &self.remaining);
            entry.deinit();
            entry.* = next;
        } else {
            try self.serialized.ensureUnusedCapacity(self.allocator, 1);
            self.serialized.putAssumeCapacityNoClobber(id, try .init(self.allocator, &file, &self.remaining));
        }
        return file;
    }

    pub fn fallbackFont(self: *AppleTextSystem, id: f.FontId, character: u21, excluded: []const f.FontId) !?f.FontId {
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.fallback(id, character, excluded);
    }

    /// Native objects are immutable and only released at backend deinit.
    /// Copy the reference out before any concurrent registry reallocation.
    fn baseFont(self: *AppleTextSystem, id: f.FontId) !cf.Ref {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return (try self.state.get(id)).native;
    }

    pub fn fontMetrics(self: *AppleTextSystem, id: f.FontId) !f.FontMetrics {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return (try self.state.get(id)).metrics;
    }

    pub fn typographicBounds(self: *AppleTextSystem, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
        const native = try self.baseFont(id);
        const rect = cf.CTFontGetBoundingRectsForGlyphs(native, 0, &.{try raster.glyphIndex(glyph)}, null, 1);
        return fonts.rectInUnits(rect, fonts.unitsPerPoint(native));
    }

    pub fn advance(self: *AppleTextSystem, id: f.FontId, glyph: f.GlyphId) !g.Size(f32) {
        const native = try self.baseFont(id);
        var size: [1]cf.Size = undefined;
        _ = cf.CTFontGetAdvancesForGlyphs(native, 0, &.{try raster.glyphIndex(glyph)}, &size, 1);
        // font-kit converts the advance and scale to f32 independently.
        const factor: f32 = @floatCast(fonts.unitsPerPoint(native));
        return .{ .width = @as(f32, @floatCast(size[0].width)) * factor, .height = @as(f32, @floatCast(size[0].height)) * factor };
    }

    pub fn glyphForChar(self: *AppleTextSystem, id: f.FontId, character: u21) !?f.GlyphId {
        return ot.glyphForChar(try self.baseFont(id), character);
    }

    fn rasterFont(self: *AppleTextSystem, params: f.RenderGlyphParams) !cf.Ref {
        try raster.validate(params);
        const key = raster.Key.init(params.font_id, params.font_size);
        if (self.sized.lookup(self.io, key)) |native| return native;
        return self.rasterFontMiss(key);
    }

    fn rasterFontMiss(self: *AppleTextSystem, key: raster.Key) !cf.Ref {
        // Layout holds state before taking the sized-cache lock. Resolve a
        // miss with neither lock held to avoid reversing that order.
        const base = try self.baseFont(key.id);
        return self.sized.insert(self.allocator, self.io, key, base);
    }

    pub fn glyphRasterBounds(self: *AppleTextSystem, params: f.RenderGlyphParams) !DeviceBounds {
        return self.sized.measure(self, rasterFontMiss, params);
    }

    pub fn rasterizeGlyph(self: *AppleTextSystem, a: Allocator, params: f.RenderGlyphParams, bounds: DeviceBounds) !p.RasterizedGlyph {
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        const native = try self.rasterFont(params);
        defer cf.CFRelease(native);
        return raster.draw(a, native, params, bounds);
    }

    pub fn layoutLine(self: *AppleTextSystem, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
        const pool = cf.objc_autoreleasePoolPush();
        defer cf.objc_autoreleasePoolPop(pool);
        var pending: f.MissingGlyphSink.Pending = .{};
        defer pending.flush();
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return shape.layoutLine(self, pending.capture(self.sink), a, text, size, runs);
    }

    pub fn recommendedRenderingMode(_: *AppleTextSystem, _: f.FontId, _: g.Pixels) f.TextRenderingMode {
        return .grayscale;
    }

    pub fn glyphDilationForColor(_: *AppleTextSystem, foreground: f.Hsla) u8 {
        return raster.dilation(foreground);
    }
};

test "Apple native platform integration" {
    var backend = Backend.init(std.testing.allocator, std.testing.io);
    defer backend.deinit();
    const api = PlatformTextSystem.init(&backend);
    const id = try api.fontId(.{});
    const glyph = (try api.glyphForChar(id, 'A')).?;
    var line = try api.layoutLine(std.testing.allocator, "A", g.px(16), &.{.{ .font_id = id, .len = 1 }});
    defer line.deinit(std.testing.allocator);
    try std.testing.expectEqual(glyph, line.runs.items[0].glyphs.items()[0].id);
    try std.testing.expect(line.width.value > 0);
}

test {
    _ = shape;
    _ = @import("apple_text/tests.zig");
}
