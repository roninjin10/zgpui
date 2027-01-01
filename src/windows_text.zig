//! DirectWrite platform text system. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform_windows/src/direct_write.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Requires Windows 10 1703 or newer and dwrite, user32 and kernel32.
//! Initialize Backend with a thread-safe allocator and std.Io, then pass
//! backend.platform() to TextSystem. Keep the backend at a stable address
//! until all users of the borrowed platform have finished. FontData owns
//! its bytes independently and can outlive the backend.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("font.zig");
const g = @import("geometry.zig");
const l = @import("line_layout.zig");
const p = @import("text_system/platform.zig");
const fonts = @import("windows_text/fonts.zig");
const shape = @import("windows_text/shape.zig");
const raster = @import("windows_text/raster.zig");
const d = @import("windows_text/native.zig");
const DeviceBounds = g.Bounds(g.DevicePixels);

pub const PlatformTextSystem = p.PlatformTextSystem;
pub const Backend = DirectWriteTextSystem;
pub const FontRenderingParams = raster.FontRenderingParams;
pub const systemFontRenderingParams = raster.systemFontRenderingParams;

/// Registry writes and shaping are exclusive. Native faces are immutable
/// and remain alive through deinit, so rasterization only locks for lookup.
pub const DirectWriteTextSystem = struct {
    io: std.Io,
    lock: std.Io.RwLock = .init,
    state: fonts.State,
    scratch: shape.Scratch = .{},
    sink: ?f.MissingGlyphSink = null,
    files: fonts.Files = .empty,
    remaining: usize = 64 * 1024 * 1024,

    pub fn init(a: Allocator, io: std.Io) !Backend {
        if (@import("builtin").os.tag != .windows) return error.UnsupportedPlatform;
        return .{ .io = io, .state = try fonts.State.init(a) };
    }

    pub fn deinit(self: *Backend) void {
        const a = self.state.allocator;
        var it = self.files.iterator();
        while (it.next()) |entry| {
            entry.key_ptr.deinit(a);
            entry.value_ptr.deinit();
        }
        self.files.deinit(a);
        self.scratch.deinit(a);
        self.state.deinit();
        self.* = undefined;
    }

    pub fn platform(self: *Backend) PlatformTextSystem {
        return .init(self);
    }

    /// Successful registration invalidates name lookups. Existing FontIds
    /// keep their original face and collection.
    pub fn addFonts(self: *Backend, files: []const []const u8) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.addFonts(files);
    }

    /// The sink runs synchronously under the layout lock and must not
    /// reenter. Returning from replacement drains all previous reports.
    pub fn setMissingGlyphSink(self: *Backend, sink: ?f.MissingGlyphSink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.sink = sink;
    }

    pub fn removeMissingGlyphSink(self: *Backend, sink: f.MissingGlyphSink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (sink.matches(self.sink)) self.sink = null;
    }

    /// Caller frees the result with text_system/platform.freeFontNames.
    pub fn allFontNames(self: *Backend, a: Allocator) ![][]const u8 {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.state.allFontNames(a);
    }

    pub fn genericFontFamily(_: *Backend, family: p.GenericFontFamily) ?[]const u8 {
        return switch (family) {
            .serif => "Times New Roman",
            .sans_serif => "Arial",
            .monospace => "Consolas",
            .cursive => "Segoe Script",
            .fantasy => "Impact",
        };
    }

    pub fn fontId(self: *Backend, descriptor: f.Font) !f.FontId {
        {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            if (self.state.selections.get(descriptor)) |id| return id;
        }
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.select(descriptor);
    }

    fn face(self: *Backend, id: f.FontId) !d.Face {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return (try self.state.get(id)).face;
    }

    fn cached(self: *Backend, key: fonts.FileKey, index: u32) ?p.FontData {
        const entry = self.files.get(key) orelse return null;
        var data = entry.get() orelse return null;
        data.index = index;
        return data;
    }

    /// Read the stream outside the lock, then reuse the winner of any
    /// concurrent read. A TTC occupies the cache once for all its members.
    pub fn fontData(self: *Backend, id: f.FontId) !?p.FontData {
        const a = self.state.allocator;
        const native = self.face(id) catch return null;
        const index = native.v.index(native);
        var key = (fonts.FileKey.init(a, native) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        }) orelse return null;
        var published = false;
        defer if (!published) key.deinit(a);
        {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            if (self.cached(key, index)) |data| return data;
        }
        var data = (key.read(a, index) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        }) orelse return null;
        errdefer data.deinit();
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.cached(key, index)) |winner| {
            data.deinit();
            return winner;
        }
        if (self.files.getPtr(key)) |entry| {
            const next = try p.FontData.Cached.init(a, &data, &self.remaining);
            entry.deinit();
            entry.* = next;
        } else {
            try self.files.ensureUnusedCapacity(a, 1);
            self.files.putAssumeCapacityNoClobber(key, try .init(a, &data, &self.remaining));
            published = true;
        }
        return data;
    }

    pub fn fallbackFont(self: *Backend, id: f.FontId, cp: u21, excluded: []const f.FontId) !?f.FontId {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state.fallbackFont(id, cp, excluded) catch |err| switch (err) {
            error.OutOfMemory, error.InvalidCodepoint => return err,
            else => null,
        };
    }

    pub fn fontMetrics(self: *Backend, id: f.FontId) !f.FontMetrics {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return (try self.state.get(id)).metrics;
    }

    pub fn typographicBounds(self: *Backend, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
        return fonts.bounds(try fonts.glyphMetrics(try self.face(id), glyph));
    }

    pub fn advance(self: *Backend, id: f.FontId, glyph: f.GlyphId) !g.Size(f32) {
        return .{ .width = @floatFromInt((try fonts.glyphMetrics(try self.face(id), glyph)).width), .height = 0 };
    }

    pub fn glyphForChar(self: *Backend, id: f.FontId, cp: u21) !?f.GlyphId {
        const native = try self.face(id);
        return fonts.glyphForChar(native, cp) catch |err| switch (err) {
            error.OutOfMemory, error.InvalidCodepoint => return err,
            else => null,
        };
    }

    pub fn glyphRasterBounds(self: *Backend, params: f.RenderGlyphParams) !DeviceBounds {
        return raster.bounds(self.state.factory, try self.face(params.font_id), params);
    }

    pub fn rasterizeGlyph(self: *Backend, a: Allocator, params: f.RenderGlyphParams, bounds: DeviceBounds) !p.RasterizedGlyph {
        return raster.draw(a, self.state.factory, try self.face(params.font_id), params, bounds);
    }

    pub fn layoutLine(self: *Backend, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
        var pending: f.MissingGlyphSink.Pending = .{};
        defer pending.flush();
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return shape.layoutLine(&self.state, &self.scratch, pending.capture(self.sink), a, text, size, runs);
    }

    pub fn recommendedRenderingMode(self: *Backend, _: f.FontId, _: g.Pixels) f.TextRenderingMode {
        return if (self.state.subpixel) .subpixel else .grayscale;
    }
};

test {
    _ = fonts;
    _ = @import("windows_text/tests.zig");
    _ = shape;
    _ = raster;
    _ = @import("windows_text/direction.zig");
    _ = d;
    _ = @import("windows_text/names.zig");
    _ = @import("windows_text/fallback.zig");
}

test "Windows DirectWrite native platform integration" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var backend = try Backend.init(std.testing.allocator, std.testing.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.{});
    const glyph = (try api.glyphForChar(id, 'A')).?;
    var line = try api.layoutLine(std.testing.allocator, "A", g.px(16), &.{.{ .font_id = id, .len = 1 }});
    defer line.deinit(std.testing.allocator);
    try std.testing.expect(line.width.value > 0);
    try std.testing.expectEqual(glyph, line.runs.items[0].glyphs.items()[0].id);
}
