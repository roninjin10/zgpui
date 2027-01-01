//! Linux PlatformTextSystem. Apache-2.0 Zig rewrite of zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37,
//! crates/gpui_platform_linux/src/linux/text_system.rs and its implementation
//! in crates/gpui_renderer_wgpu/src/cosmic_text_system.rs.
//!
//! Link dynamically with libc (-lc, also -ldl on older glibc). At runtime
//! the desktop backend opens libfontconfig.so.1, libfreetype.so.6,
//! libharfbuzz.so.0 and libfribidi.so.0. Fixture-only initialization skips
//! Fontconfig. No display, renderer, global font installation or Rust required.
//! On Debian install libfontconfig1, libfreetype6 (with PNG support),
//! libharfbuzz0b, libfribidi0 and fonts-dejavu-core for the desktop test.
//! Run from the repository root with zig test src/linux_text.zig -j2 -lc -ldl.
//!
//! Keep the backend at a stable address while borrowing platform(). Pass
//! a thread-safe allocator when sharing it. Destroy the enclosing TextSystem
//! and stop callers before deinit. Exported FontData can outlive the backend
//! if its allocator remains alive.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("font.zig");
const g = @import("geometry.zig");
const l = @import("line_layout.zig");
const p = @import("text_system/platform.zig");
const n = @import("linux_text/native.zig");
const fonts = @import("linux_text/fonts.zig");
const shape = @import("linux_text/shape.zig");
const raster = @import("linux_text/raster.zig");
const DeviceBounds = g.Bounds(g.DevicePixels);

pub const PlatformTextSystem = p.PlatformTextSystem;
pub const Backend = LinuxTextSystem;
pub const CosmicTextSystem = LinuxTextSystem;
pub const FontProperties = struct { weight: f.FontWeight, style: f.FontStyle };

/// Horizontal RGB panels are the upstream default until desktop settings arrive.
pub const SystemTextRenderingMode = enum {
    subpixel,
    grayscale,

    pub const default: SystemTextRenderingMode = .subpixel;

    pub fn renderingMode(self: SystemTextRenderingMode) f.TextRenderingMode {
        return switch (self) {
            .subpixel => .subpixel,
            .grayscale => .grayscale,
        };
    }
};

/// Immutable font metadata and cached selections are shared reads. The
/// registry, HarfBuzz scratch buffer, FreeType slots and pending bitmap are
/// protected by the writer lock. Font IDs stay valid across addFonts calls.
pub const LinuxTextSystem = struct {
    state: fonts.State,
    io: std.Io,
    lock: std.Io.RwLock = .init,
    mode: SystemTextRenderingMode = .default,
    sink: ?f.MissingGlyphSink = null,
    pending: ?raster.Image = null,
    buffer: n.Buffer,
    language: ?n.Language,
    arena: std.heap.ArenaAllocator,

    /// The Linux platform at the pinned revision uses "IBM Plex Sans".
    pub fn init(a: Allocator, io: std.Io, system_font_fallback: []const u8) !LinuxTextSystem {
        return create(a, io, system_font_fallback, true);
    }

    /// Empty, isolated font database for headless and deterministic rendering.
    pub fn initWithoutSystemFonts(a: Allocator, io: std.Io, system_font_fallback: []const u8) !LinuxTextSystem {
        return create(a, io, system_font_fallback, false);
    }

    fn create(a: Allocator, io: std.Io, fallback: []const u8, desktop: bool) !LinuxTextSystem {
        var state = try fonts.State.init(a, io, fallback, desktop);
        errdefer state.deinit();
        const buffer = state.api.hb.buffer_create();
        errdefer state.api.hb.buffer_destroy(buffer);
        if (state.api.hb.buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;
        const language = if (desktop) null else state.api.hb.language_from_string("en-US", 5) orelse return error.OutOfMemory;
        return .{ .state = state, .io = io, .buffer = buffer, .language = language, .arena = .init(a) };
    }

    pub fn deinit(self: *LinuxTextSystem) void {
        if (self.pending) |*image| image.deinit(self.state.allocator);
        self.arena.deinit();
        self.state.api.hb.buffer_destroy(self.buffer);
        self.state.deinit();
        self.* = undefined;
    }

    pub fn platform(self: *LinuxTextSystem) PlatformTextSystem {
        return .init(self);
    }

    /// A changed desktop preference requires repainting text.
    pub fn setSystemRenderingMode(self: *LinuxTextSystem, mode: SystemTextRenderingMode) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const changed = self.mode != mode;
        self.mode = mode;
        return changed;
    }

    pub fn recommendedRenderingMode(self: *LinuxTextSystem, _: f.FontId, _: g.Pixels) f.TextRenderingMode {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.mode.renderingMode();
    }

    /// Installs private copies. Invalid files are ignored as in fontdb.
    pub fn addFonts(self: *LinuxTextSystem, files: []const []const u8) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        try self.state.addFonts(files);
    }

    /// Reports run synchronously under the writer lock. The sink must not
    /// reenter this backend. No previous receiver is in flight upon return.
    pub fn setMissingGlyphSink(self: *LinuxTextSystem, sink: ?f.MissingGlyphSink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.sink = sink;
    }

    pub fn removeMissingGlyphSink(self: *LinuxTextSystem, sink: f.MissingGlyphSink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (sink.matches(self.sink)) self.sink = null;
    }

    /// For outer shapers applying additional fallback. Release with
    /// MissingGlyph.deinitMany(a, reports).
    pub fn missingGlyphs(self: *LinuxTextSystem, a: Allocator, text: []const u8, runs: []const l.FontRun, indices: []const usize) ![]f.MissingGlyph {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return f.MissingGlyph.forTextIndices(a, text, runs, indices, &self.state);
    }

    /// Sorted and deduplicated. Release using text_system.freeFontNames.
    pub fn allFontNames(self: *LinuxTextSystem, a: Allocator) ![][]const u8 {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.state.allNames(a);
    }

    pub fn genericFontFamily(self: *LinuxTextSystem, family: p.GenericFontFamily) ?[]const u8 {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.state.generic(family);
    }

    pub fn fontId(self: *LinuxTextSystem, descriptor: f.Font) !f.FontId {
        var normalized = descriptor;
        normalized.weight = @import("linux_text/face.zig").selectionWeight(descriptor.weight);
        if (self.state.cached(normalized)) |id| return id orelse error.FontNotFound;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.select(normalized);
    }

    /// Returns the selected weight and style, which can differ from the request.
    pub fn fontWeightAndStyle(self: *LinuxTextSystem, id: f.FontId) !FontProperties {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        const font = try self.state.get(id);
        return .{ .weight = .init(@floatFromInt(font.weight)), .style = font.face.style };
    }

    pub fn fontData(self: *LinuxTextSystem, id: f.FontId) !?p.FontData {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        const font = self.state.get(id) catch return null;
        return font.face.file.clone();
    }

    pub fn fallbackFont(self: *LinuxTextSystem, id: f.FontId, character: u21, excluded: []const f.FontId) !?f.FontId {
        if (!std.unicode.utf8ValidCodepoint(character)) return error.InvalidCodepoint;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.fallback(self.state.get(id) catch return null, character, excluded);
    }

    pub fn prewarmFonts(self: *LinuxTextSystem, ids: []const f.FontId) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        try self.state.prewarm(ids);
    }

    pub fn fontMetrics(self: *LinuxTextSystem, id: f.FontId) !f.FontMetrics {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return (try self.state.get(id)).metrics;
    }

    pub fn typographicBounds(self: *LinuxTextSystem, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return raster.typographicBounds(&self.state, id, glyph);
    }

    pub fn advance(self: *LinuxTextSystem, id: f.FontId, glyph: f.GlyphId) !g.Size(f32) {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        const item = try self.state.get(id);
        try item.face.checkGlyph(glyph);
        const hb = &self.state.api.hb;
        return .{
            .width = @floatFromInt(hb.font_get_glyph_h_advance(item.font, glyph.value)),
            .height = -@as(f32, @floatFromInt(hb.font_get_glyph_v_advance(item.font, glyph.value))),
        };
    }

    pub fn glyphForChar(self: *LinuxTextSystem, id: f.FontId, character: u21) !?f.GlyphId {
        if (!std.unicode.utf8ValidCodepoint(character)) return error.InvalidCodepoint;
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        const font = try self.state.get(id);
        return font.face.glyph(&self.state.api.hb, character);
    }

    pub fn glyphRasterBounds(self: *LinuxTextSystem, params: f.RenderGlyphParams) !DeviceBounds {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.pending) |image| if (image.params.eql(params)) return image.bounds;
        const image = try raster.render(&self.state, self.state.allocator, params) orelse return .{};
        if (self.pending) |*previous| previous.deinit(self.state.allocator);
        self.pending = image;
        return image.bounds;
    }

    pub fn rasterizeGlyph(self: *LinuxTextSystem, a: Allocator, params: f.RenderGlyphParams, bounds: DeviceBounds) !p.RasterizedGlyph {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return raster.take(&self.state, &self.pending, a, params, bounds);
    }

    pub fn layoutLine(self: *LinuxTextSystem, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
        var pending: f.MissingGlyphSink.Pending = .{};
        defer pending.flush();
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return shape.layoutLine(self, pending.capture(self.sink), a, text, size, runs);
    }
};

test {
    _ = @import("linux_text/face.zig");
    _ = raster;
    _ = shape;
    _ = @import("linux_text/tests.zig");
}
