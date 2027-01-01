//! Native text backend contract, adapted from GPUI platform.rs (Apache-2.0).
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("../geometry.zig");
const f = @import("../font.zig");
const l = @import("../line_layout.zig");

pub const GenericFontFamily = enum { serif, sans_serif, monospace, cursive, fantasy };

/// An immutable font file, optionally shared by multiple faces in a collection.
/// Use init for a copy, or set .data directly for static storage.
pub const FontData = struct {
    const Bytes = @import("../arc_cow.zig").Arc([]const u8);
    data: []const u8,
    index: u32 = 0,
    owner: ?Bytes = null,
    lease: ?*Lease = null,
    mapping: ?@import("../arc_cow.zig").Arc(Mapping) = null,

    // A file larger than the remaining budget lives only while a client
    // has it open. The cache and the live client group each hold one ref.
    const Lease = struct {
        allocator: Allocator,
        refs: std.atomic.Value(usize) = .init(2),
        users: std.atomic.Value(usize) = .init(1),
        bytes: Bytes,
        index: u32,

        fn release(self: *Lease) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
        }

        fn acquire(self: *Lease) ?FontData {
            var count = self.users.load(.acquire);
            while (count != 0) {
                if (self.users.cmpxchgWeak(count, count + 1, .acq_rel, .acquire)) |actual| {
                    count = actual;
                } else return .{ .lease = self, .index = self.index, .data = self.bytes.asRef() };
            }
            return null;
        }
    };

    pub const Cached = union(enum) {
        retained: FontData,
        in_use: *Lease,

        /// Publish once under the backend lock after checking for a racing load.
        pub fn init(a: Allocator, file: *FontData, remaining: *usize) !Cached {
            if (file.mapping != null or file.data.len <= remaining.*) {
                if (file.mapping == null) remaining.* -= file.data.len;
                return .{ .retained = file.clone() };
            }
            const lease = try a.create(Lease);
            lease.* = .{ .allocator = a, .bytes = file.owner.?, .index = file.index };
            file.owner = null;
            file.lease = lease;
            return .{ .in_use = lease };
        }
        pub fn get(self: Cached) ?FontData {
            return switch (self) {
                .retained => |data| data.clone(),
                .in_use => |lease| lease.acquire(),
            };
        }
        pub fn deinit(self: *Cached) void {
            switch (self.*) {
                .retained => |*data| data.deinit(),
                .in_use => |lease| lease.release(),
            }
            self.* = undefined;
        }
    };

    const Mapping = struct {
        map: std.Io.File.MemoryMap,
        io: std.Io,
        pub fn deinit(self: *Mapping) void {
            self.map.destroy(self.io);
        }
    };

    /// Take ownership of a read-only mapping on success.
    pub fn fromMapping(allocator: Allocator, io: std.Io, map: std.Io.File.MemoryMap, index: u32) !FontData {
        return .{ .data = map.memory, .index = index, .mapping = try .init(allocator, .{ .map = map, .io = io }) };
    }

    pub fn init(allocator: Allocator, data: []const u8, index: u32) !FontData {
        const bytes = try Bytes.init(allocator, data);
        return .{ .data = bytes.asRef(), .index = index, .owner = bytes };
    }

    pub fn clone(self: FontData) FontData {
        if (self.lease) |lease| {
            _ = lease.users.fetchAdd(1, .monotonic);
            return self;
        }
        return .{ .data = self.data, .index = self.index, .mapping = if (self.mapping) |m| m.clone() else null, .owner = if (self.owner) |bytes| bytes.clone() else null };
    }

    pub fn deinit(self: *FontData) void {
        if (self.lease) |lease| {
            if (lease.users.fetchSub(1, .acq_rel) == 1) {
                lease.bytes.deinit();
                lease.release();
            }
        }
        if (self.mapping) |*m| m.deinit();
        if (self.owner) |*bytes| bytes.deinit();
        self.* = undefined;
    }
};

pub const RasterizedGlyph = struct {
    size: g.Size(g.DevicePixels),
    data: []u8,

    pub fn deinit(self: *RasterizedGlyph, allocator: Allocator) void {
        allocator.free(self.data);
        self.* = undefined;
    }
};

pub fn freeFontNames(allocator: Allocator, names: [][]const u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

/// Borrowed, thread-safe backend. A backend retains its own copy of any input
/// font bytes or descriptors it needs after return. allFontNames returns owned
/// names (use freeFontNames), genericFontFamily returns a stable borrow. Other
/// owning results are released via deinit. Replacing a missing glyph sink must
/// synchronize with in-flight reports so the previous sink may be destroyed.
pub const PlatformTextSystem = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        addFonts: *const fn (*anyopaque, []const []const u8) anyerror!void,
        setMissingGlyphSink: *const fn (*anyopaque, ?f.MissingGlyphSink) void,
        removeMissingGlyphSink: ?*const fn (*anyopaque, f.MissingGlyphSink) void = null,
        allFontNames: *const fn (*anyopaque, Allocator) anyerror![][]const u8,
        fontId: *const fn (*anyopaque, f.Font) anyerror!f.FontId,
        genericFontFamily: *const fn (*anyopaque, GenericFontFamily) ?[]const u8,
        fontData: *const fn (*anyopaque, f.FontId) anyerror!?FontData,
        fallbackFont: *const fn (*anyopaque, f.FontId, u21, []const f.FontId) anyerror!?f.FontId,
        prewarmFonts: *const fn (*anyopaque, []const f.FontId) anyerror!void,
        fontMetrics: *const fn (*anyopaque, f.FontId) anyerror!f.FontMetrics,
        typographicBounds: *const fn (*anyopaque, f.FontId, f.GlyphId) anyerror!g.Bounds(f32),
        advance: *const fn (*anyopaque, f.FontId, f.GlyphId) anyerror!g.Size(f32),
        glyphForChar: *const fn (*anyopaque, f.FontId, u21) anyerror!?f.GlyphId,
        glyphRasterBounds: *const fn (*anyopaque, f.RenderGlyphParams) anyerror!g.Bounds(g.DevicePixels),
        rasterizeGlyph: *const fn (*anyopaque, Allocator, f.RenderGlyphParams, g.Bounds(g.DevicePixels)) anyerror!RasterizedGlyph,
        layoutLine: *const fn (*anyopaque, Allocator, []const u8, g.Pixels, []const l.FontRun) anyerror!l.LineLayout,
        recommendedRenderingMode: *const fn (*anyopaque, f.FontId, g.Pixels) f.TextRenderingMode,
        glyphDilationForColor: *const fn (*anyopaque, f.Hsla) u8,
    };

    /// Supply a mutable pointer to an implementation of the methods below.
    /// Backend methods with defaults are optional, as in the native trait.
    pub fn init(backend: anytype) PlatformTextSystem {
        const Ptr = @TypeOf(backend);
        const Backend = std.meta.Child(Ptr);
        const Adapter = struct {
            fn cast(context: *anyopaque) Ptr {
                return @ptrCast(@alignCast(context));
            }

            fn addFontsImpl(context: *anyopaque, fonts: []const []const u8) anyerror!void {
                return cast(context).addFonts(fonts);
            }
            fn setMissingGlyphSinkImpl(context: *anyopaque, sink: ?f.MissingGlyphSink) void {
                if (!@hasDecl(Backend, "setMissingGlyphSink")) return;
                return cast(context).setMissingGlyphSink(sink);
            }
            fn removeMissingGlyphSinkImpl(context: *anyopaque, sink: f.MissingGlyphSink) void {
                cast(context).removeMissingGlyphSink(sink);
            }
            fn allFontNamesImpl(context: *anyopaque, allocator: Allocator) anyerror![][]const u8 {
                return cast(context).allFontNames(allocator);
            }
            fn fontIdImpl(context: *anyopaque, descriptor: f.Font) anyerror!f.FontId {
                return cast(context).fontId(descriptor);
            }
            fn genericFontFamilyImpl(context: *anyopaque, family: GenericFontFamily) ?[]const u8 {
                if (!@hasDecl(Backend, "genericFontFamily")) return null;
                return cast(context).genericFontFamily(family);
            }
            fn fontDataImpl(context: *anyopaque, font_id: f.FontId) anyerror!?FontData {
                if (!@hasDecl(Backend, "fontData")) return null;
                return cast(context).fontData(font_id);
            }
            fn fallbackFontImpl(context: *anyopaque, font_id: f.FontId, character: u21, excluded: []const f.FontId) anyerror!?f.FontId {
                if (!@hasDecl(Backend, "fallbackFont")) return null;
                return cast(context).fallbackFont(font_id, character, excluded);
            }
            fn prewarmFontsImpl(context: *anyopaque, ids: []const f.FontId) anyerror!void {
                if (!@hasDecl(Backend, "prewarmFonts")) return;
                return cast(context).prewarmFonts(ids);
            }
            fn fontMetricsImpl(context: *anyopaque, font_id: f.FontId) anyerror!f.FontMetrics {
                return cast(context).fontMetrics(font_id);
            }
            fn typographicBoundsImpl(context: *anyopaque, font_id: f.FontId, glyph_id: f.GlyphId) anyerror!g.Bounds(f32) {
                return cast(context).typographicBounds(font_id, glyph_id);
            }
            fn advanceImpl(context: *anyopaque, font_id: f.FontId, glyph_id: f.GlyphId) anyerror!g.Size(f32) {
                return cast(context).advance(font_id, glyph_id);
            }
            fn glyphForCharImpl(context: *anyopaque, font_id: f.FontId, character: u21) anyerror!?f.GlyphId {
                return cast(context).glyphForChar(font_id, character);
            }
            fn glyphRasterBoundsImpl(context: *anyopaque, params: f.RenderGlyphParams) anyerror!g.Bounds(g.DevicePixels) {
                return cast(context).glyphRasterBounds(params);
            }
            fn rasterizeGlyphImpl(context: *anyopaque, allocator: Allocator, params: f.RenderGlyphParams, bounds: g.Bounds(g.DevicePixels)) anyerror!RasterizedGlyph {
                return cast(context).rasterizeGlyph(allocator, params, bounds);
            }
            fn layoutLineImpl(context: *anyopaque, allocator: Allocator, text: []const u8, font_size: g.Pixels, runs: []const l.FontRun) anyerror!l.LineLayout {
                return cast(context).layoutLine(allocator, text, font_size, runs);
            }
            fn recommendedRenderingModeImpl(context: *anyopaque, font_id: f.FontId, font_size: g.Pixels) f.TextRenderingMode {
                return cast(context).recommendedRenderingMode(font_id, font_size);
            }
            fn glyphDilationForColorImpl(context: *anyopaque, color: f.Hsla) u8 {
                if (!@hasDecl(Backend, "glyphDilationForColor")) return 0;
                return cast(context).glyphDilationForColor(color);
            }
            const table: VTable = .{
                .addFonts = addFontsImpl,
                .setMissingGlyphSink = setMissingGlyphSinkImpl,
                .removeMissingGlyphSink = if (@hasDecl(Backend, "removeMissingGlyphSink")) removeMissingGlyphSinkImpl else null,
                .allFontNames = allFontNamesImpl,
                .fontId = fontIdImpl,
                .genericFontFamily = genericFontFamilyImpl,
                .fontData = fontDataImpl,
                .fallbackFont = fallbackFontImpl,
                .prewarmFonts = prewarmFontsImpl,
                .fontMetrics = fontMetricsImpl,
                .typographicBounds = typographicBoundsImpl,
                .advance = advanceImpl,
                .glyphForChar = glyphForCharImpl,
                .glyphRasterBounds = glyphRasterBoundsImpl,
                .rasterizeGlyph = rasterizeGlyphImpl,
                .layoutLine = layoutLineImpl,
                .recommendedRenderingMode = recommendedRenderingModeImpl,
                .glyphDilationForColor = glyphDilationForColorImpl,
            };
        };
        return .{ .context = backend, .vtable = &Adapter.table };
    }

    pub fn addFonts(self: PlatformTextSystem, fonts: []const []const u8) anyerror!void {
        return self.vtable.addFonts(self.context, fonts);
    }

    pub fn setMissingGlyphSink(self: PlatformTextSystem, sink: ?f.MissingGlyphSink) void {
        return self.vtable.setMissingGlyphSink(self.context, sink);
    }

    /// Backends shared across clients should compare and remove under
    /// the same lock used to replace a sink. A backend that only implements
    /// setMissingGlyphSink must have at most one reporting client.
    pub fn removeMissingGlyphSink(self: PlatformTextSystem, sink: f.MissingGlyphSink) void {
        if (self.vtable.removeMissingGlyphSink) |remove| return remove(self.context, sink);
        self.setMissingGlyphSink(null);
    }

    pub fn allFontNames(self: PlatformTextSystem, allocator: Allocator) anyerror![][]const u8 {
        return self.vtable.allFontNames(self.context, allocator);
    }

    pub fn fontId(self: PlatformTextSystem, descriptor: f.Font) anyerror!f.FontId {
        return self.vtable.fontId(self.context, descriptor);
    }

    pub fn genericFontFamily(self: PlatformTextSystem, family: GenericFontFamily) ?[]const u8 {
        return self.vtable.genericFontFamily(self.context, family);
    }

    pub fn fontData(self: PlatformTextSystem, font_id: f.FontId) anyerror!?FontData {
        return self.vtable.fontData(self.context, font_id);
    }

    pub fn fallbackFont(self: PlatformTextSystem, font_id: f.FontId, character: u21, excluded: []const f.FontId) anyerror!?f.FontId {
        return self.vtable.fallbackFont(self.context, font_id, character, excluded);
    }

    pub fn prewarmFonts(self: PlatformTextSystem, ids: []const f.FontId) anyerror!void {
        return self.vtable.prewarmFonts(self.context, ids);
    }

    pub fn fontMetrics(self: PlatformTextSystem, font_id: f.FontId) anyerror!f.FontMetrics {
        return self.vtable.fontMetrics(self.context, font_id);
    }

    pub fn typographicBounds(self: PlatformTextSystem, font_id: f.FontId, glyph_id: f.GlyphId) anyerror!g.Bounds(f32) {
        return self.vtable.typographicBounds(self.context, font_id, glyph_id);
    }

    pub fn advance(self: PlatformTextSystem, font_id: f.FontId, glyph_id: f.GlyphId) anyerror!g.Size(f32) {
        return self.vtable.advance(self.context, font_id, glyph_id);
    }

    pub fn glyphForChar(self: PlatformTextSystem, font_id: f.FontId, character: u21) anyerror!?f.GlyphId {
        return self.vtable.glyphForChar(self.context, font_id, character);
    }

    pub fn glyphRasterBounds(self: PlatformTextSystem, params: f.RenderGlyphParams) anyerror!g.Bounds(g.DevicePixels) {
        return self.vtable.glyphRasterBounds(self.context, params);
    }

    pub fn rasterizeGlyph(self: PlatformTextSystem, allocator: Allocator, params: f.RenderGlyphParams, bounds: g.Bounds(g.DevicePixels)) anyerror!RasterizedGlyph {
        return self.vtable.rasterizeGlyph(self.context, allocator, params, bounds);
    }

    pub fn layoutLine(self: PlatformTextSystem, allocator: Allocator, text: []const u8, font_size: g.Pixels, runs: []const l.FontRun) anyerror!l.LineLayout {
        return self.vtable.layoutLine(self.context, allocator, text, font_size, runs);
    }

    pub fn recommendedRenderingMode(self: PlatformTextSystem, font_id: f.FontId, font_size: g.Pixels) f.TextRenderingMode {
        return self.vtable.recommendedRenderingMode(self.context, font_id, font_size);
    }

    pub fn glyphDilationForColor(self: PlatformTextSystem, color: f.Hsla) u8 {
        return self.vtable.glyphDilationForColor(self.context, color);
    }
};

/// Deterministic backend for headless windows. Supplementary Unicode scalars
/// occupy two cells, matching the native noop backend's UTF-16 width model.
pub const NoopTextSystem = struct {
    pub fn init() NoopTextSystem {
        return .{};
    }

    pub fn addFonts(_: *NoopTextSystem, _: []const []const u8) !void {}
    pub fn allFontNames(_: *NoopTextSystem, _: Allocator) ![][]const u8 {
        return &.{};
    }
    pub fn fontId(_: *NoopTextSystem, _: f.Font) !f.FontId {
        return .init(1);
    }
    pub fn fontMetrics(_: *NoopTextSystem, _: f.FontId) !f.FontMetrics {
        return .{
            .units_per_em = 1000,
            .ascent = 1025,
            .descent = -275,
            .line_gap = 0,
            .underline_position = -95,
            .underline_thickness = 60,
            .cap_height = 698,
            .x_height = 516,
            .bounding_box = .{ .origin = .{ .x = -260, .y = -245 }, .size = .{ .width = 1501, .height = 1364 } },
        };
    }
    pub fn typographicBounds(_: *NoopTextSystem, _: f.FontId, _: f.GlyphId) !g.Bounds(f32) {
        return .{ .origin = .{ .x = 54, .y = 0 }, .size = .{ .width = 392, .height = 528 } };
    }
    pub fn advance(_: *NoopTextSystem, _: f.FontId, glyph_id: f.GlyphId) !g.Size(f32) {
        return .{ .width = 600 * @as(f32, @floatFromInt(glyph_id.value)), .height = 0 };
    }
    pub fn glyphForChar(_: *NoopTextSystem, _: f.FontId, character: u21) !?f.GlyphId {
        if (!std.unicode.utf8ValidCodepoint(character)) return error.InvalidCodepoint;
        return f.GlyphId.init(if (character > 0xffff) 2 else 1);
    }
    pub fn glyphRasterBounds(_: *NoopTextSystem, _: f.RenderGlyphParams) !g.Bounds(g.DevicePixels) {
        return .{};
    }
    pub fn rasterizeGlyph(_: *NoopTextSystem, _: Allocator, _: f.RenderGlyphParams, bounds: g.Bounds(g.DevicePixels)) !RasterizedGlyph {
        return .{ .size = bounds.size, .data = &.{} };
    }
    pub fn layoutLine(self: *NoopTextSystem, allocator: Allocator, text: []const u8, font_size: g.Pixels, _: []const l.FontRun) !l.LineLayout {
        const metrics = try self.fontMetrics(.init(0));
        const em: f32 = @floatFromInt(metrics.units_per_em);
        const cell = font_size.value * 600 / em;
        var result: l.LineLayout = .{ .font_size = font_size, .len = text.len, .ascent = g.px(font_size.value * (metrics.ascent / em)), .descent = g.px(font_size.value * (-metrics.descent / em)) };
        errdefer result.deinit(allocator);
        if (text.len == 0) return result;
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        try result.runs.append(allocator, .{ .font_id = .init(0) });
        const glyphs = &result.runs.items[0].glyphs;
        while (it.nextCodepointSlice()) |bytes| {
            const id = (try self.glyphForChar(.init(0), try std.unicode.utf8Decode(bytes))).?;
            try glyphs.push(allocator, .{ .index = it.i - bytes.len, .id = id, .position = .{ .x = result.width }, .is_emoji = id.value == 2 });
            result.width.value += cell * @as(f32, @floatFromInt(id.value));
        }
        return result;
    }

    pub fn recommendedRenderingMode(_: *NoopTextSystem, _: f.FontId, _: g.Pixels) f.TextRenderingMode {
        return .grayscale;
    }
};

// Adapted from microsoft/terminal 1283c0f5b99a2961673249fa77c6b986efb5086c
// src/renderer/atlas/dwrite.cpp. Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.
/// Subpixel correction ratios using the nearest supported tenth of gamma.
pub fn getGammaCorrectionRatios(gamma: f32) [4]f32 {
    const targets = [13][4]f32{
        .{ 0, 0, 0, 0 },
        .{ 0.0166, -0.0807, 0.2227, -0.0751 },
        .{ 0.0350, -0.1760, 0.4325, -0.1370 },
        .{ 0.0543, -0.2821, 0.6302, -0.1876 },
        .{ 0.0739, -0.3963, 0.8167, -0.2287 },
        .{ 0.0933, -0.5161, 0.9926, -0.2616 },
        .{ 0.1121, -0.6395, 1.1588, -0.2877 },
        .{ 0.1300, -0.7649, 1.3159, -0.3080 },
        .{ 0.1469, -0.8911, 1.4644, -0.3234 },
        .{ 0.1627, -1.0170, 1.6051, -0.3347 },
        .{ 0.1773, -1.1420, 1.7385, -0.3426 },
        .{ 0.1908, -1.2652, 1.8650, -0.3476 },
        .{ 0.2031, -1.3864, 1.9851, -0.3501 },
    };
    const norm13: f32 = 65536.0 / (255.0 * 255.0) * 4.0;
    const norm24: f32 = 256.0 / 255.0 * 4.0;
    const index: usize = @intFromFloat(@min(22, @max(10, @round(gamma * 10))));
    const r = targets[index - 10];
    return .{ r[0] / 4 * norm13, r[1] / 4 * norm24, r[2] / 4 * norm13, r[3] / 4 * norm24 };
}

test "font cache shares an oversized file only while used and clients can outlive the cache" {
    const t = std.testing;
    var budget: usize = 1;
    var file = try FontData.init(t.allocator, "large", 5);
    var entry = try FontData.Cached.init(t.allocator, &file, &budget);
    defer entry.deinit();
    var second = entry.get().?;
    try t.expectEqual(file.data.ptr, second.data.ptr);
    try t.expectEqual(5, second.index);
    file.deinit();
    var last = second.clone();
    second.deinit();
    try t.expectEqualStrings("large", last.data);
    last.deinit();
    try t.expect(entry.get() == null);
    try t.expectEqual(1, budget);
    var survivor = try FontData.init(t.allocator, "oversize", 0);
    defer survivor.deinit();
    var temporary = try FontData.Cached.init(t.allocator, &survivor, &budget);
    temporary.deinit();
    try t.expectEqualStrings("oversize", survivor.data);
}
