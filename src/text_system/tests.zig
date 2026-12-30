//! Text system contracts for the Zig rewrite under Apache-2.0 of
//! crates/gpui/src/text_system.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const api = @import("../text_system.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const px = g.px;
const a = testing.allocator;
const expect = testing.expect;
const eq = testing.expectEqual;

test "shape and split UTF-8" {
    var noop: api.NoopTextSystem = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&noop));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const text = "a🦀ßb";
    const runs = [_]f.TextRun{.{ .len = text.len }};
    var shaped = try window.shapeLine(text, px(10), &runs, null);
    defer shaped.deinit();
    var cursor = try shaped.cursor();
    defer cursor.deinit();
    var piece = try cursor.takeUntil(5);
    defer piece.deinit();
    try eq(px(18), piece.width());
    const result = try window.shapeText(text, px(10), &runs, px(18), null);
    defer api.WrappedLine.deinitMany(a, result);
    try eq(@as(usize, 1), result.len);
}

const FontId = f.FontId;
const GlyphId = f.GlyphId;
const Pixels = g.Pixels;
const DeviceBounds = g.Bounds(g.DevicePixels);
const strEq = testing.expectEqualStrings;
const Backend = struct {
    noop: api.NoopTextSystem = .{},
    sink: ?f.MissingGlyphSink = null,
    font_calls: usize = 0,
    layout_calls: usize = 0,
    on_layout: ?struct {
        window: *api.WindowTextSystem,
        call: *const fn (*api.WindowTextSystem) anyerror!void,
    } = null,
    metric_calls: usize = 0,
    raster_calls: usize = 0,
    next_id: usize = 3,
    fail_all: bool = false,
    warmed: [12]FontId = undefined,
    warmed_count: usize = 0,

    pub fn setMissingGlyphSink(self: *Backend, sink: ?f.MissingGlyphSink) void {
        self.sink = sink;
    }

    pub fn removeMissingGlyphSink(self: *Backend, sink: f.MissingGlyphSink) void {
        if (sink.matches(self.sink)) self.sink = null;
    }
    pub fn addFonts(self: *Backend, fonts: []const []const u8) !void {
        if (fonts.len > 0 and std.mem.eql(u8, fonts[0], "invalid")) return error.BadFont;
        self.next_id += 1;
    }
    pub fn allFontNames(_: *Backend, allocator: Allocator) ![][]const u8 {
        const names = [_][]const u8{ "Lilex", "Arial", "Arial", "Ångström", "Lilex" };
        const copy = try allocator.alloc([]const u8, names.len);
        var n: usize = 0;
        errdefer {
            for (copy[0..n]) |name| allocator.free(name);
            allocator.free(copy);
        }
        for (names) |name| {
            copy[n] = try allocator.dupe(u8, name);
            n += 1;
        }
        return copy;
    }
    pub fn fontId(self: *Backend, descriptor: f.Font) !FontId {
        self.font_calls += 1;
        if (self.fail_all) return error.FontUnavailable;
        if (std.mem.eql(u8, descriptor.family, "Arial")) return .init(if (descriptor.style == .italic) 43 else 42);
        if (std.mem.eql(u8, descriptor.family, "Test") or std.mem.eql(u8, descriptor.family, "Alias")) {
            if (descriptor.fallbacks) |fallbacks| {
                if (std.mem.eql(u8, fallbacks.fallbackList()[0], "bad")) return error.UnsupportedFallback;
                return .init(55);
            }
            return .init(self.next_id);
        }
        return error.FontUnavailable;
    }
    pub fn prewarmFonts(self: *Backend, ids: []const FontId) !void {
        self.warmed_count = ids.len;
        @memcpy(self.warmed[0..ids.len], ids);
    }
    pub fn genericFontFamily(_: *Backend, family: api.GenericFontFamily) ?[]const u8 {
        return if (family == .monospace) "Test" else null;
    }
    pub fn fontData(_: *Backend, id: FontId) !?api.FontData {
        if (id.value == 42) return api.FontData{ .data = "collection", .index = 2 };
        return null;
    }
    pub fn fallbackFont(_: *Backend, _: FontId, ch: u21, excluded: []const FontId) !?FontId {
        for (excluded) |id| if (id.value == 42) return null;
        return if (ch == '€') FontId.init(42) else null;
    }
    pub fn fontMetrics(self: *Backend, id: FontId) !f.FontMetrics {
        self.metric_calls += 1;
        var metrics = try self.noop.fontMetrics(id);
        metrics.units_per_em += @intCast(id.value);
        return metrics;
    }
    pub fn typographicBounds(self: *Backend, id: FontId, glyph: GlyphId) !g.Bounds(f32) {
        return self.noop.typographicBounds(id, glyph);
    }
    pub fn advance(self: *Backend, id: FontId, glyph: GlyphId) !g.Size(f32) {
        return self.noop.advance(id, glyph);
    }
    pub fn glyphForChar(self: *Backend, id: FontId, character: u21) !?GlyphId {
        if (character == '?') return null;
        return self.noop.glyphForChar(id, character);
    }
    pub fn glyphRasterBounds(self: *Backend, params: f.RenderGlyphParams) !DeviceBounds {
        self.raster_calls += 1;
        if (params.glyph_id.value == 0) return .{};
        return .{ .origin = .{ .x = .init(1), .y = .init(2) }, .size = .{ .width = .init(8), .height = .init(10) } };
    }
    pub fn rasterizeGlyph(_: *Backend, allocator: Allocator, _: f.RenderGlyphParams, bounds: DeviceBounds) !api.RasterizedGlyph {
        const bytes = try allocator.alloc(u8, @intCast(bounds.size.width.value * bounds.size.height.value));
        @memset(bytes, 255);
        return .{ .size = bounds.size, .data = bytes };
    }
    pub fn layoutLine(self: *Backend, allocator: Allocator, text: []const u8, size: Pixels, runs: []const l.FontRun) !l.LineLayout {
        self.layout_calls += 1;
        if (self.on_layout) |hook| {
            self.on_layout = null;
            try hook.call(hook.window);
        }
        return self.noop.layoutLine(allocator, text, size, runs);
    }
    pub fn recommendedRenderingMode(_: *Backend, _: FontId, _: Pixels) f.TextRenderingMode {
        return .subpixel;
    }
    pub fn glyphDilationForColor(_: *Backend, _: f.Hsla) u8 {
        return 2;
    }
};

fn glyphParams(id: u32) f.RenderGlyphParams {
    return .{ .font_id = .init(1), .glyph_id = .init(id), .font_size = px(13), .scale_factor = 2 };
}

test "platform contract, optional features, headless measures and gamma corrections" {
    var noop = api.NoopTextSystem.init();
    var system = try api.TextSystem.init(a, testing.io, .init(&noop));
    defer system.deinit();
    const platform = system.platform();
    try expect(platform.genericFontFamily(.serif) == null);
    try expect(try platform.fontData(.init(0)) == null);
    try expect(try platform.fallbackFont(.init(1), '?', &.{}) == null);
    try eq(@as(u8, 0), system.glyphDilationForColor(.{}));
    try eq(f.TextRenderingMode.grayscale, system.recommendedRenderingMode(.init(0), px(10)));
    const names = try system.allFontNames(a);
    defer api.freeFontNames(a, names);
    try eq(@as(usize, 0), names.len);
    try system.prewarmFonts(&.{.init("noop")});
    const id = try system.resolveFont(.{});
    try eq(FontId.init(1), id);
    try eq(px(6), try system.chAdvance(id, px(10)));
    try eq(px(6), try system.emAdvance(id, px(10)));
    try eq(px(12), (try system.advance(id, px(10), '𐐀')).width);
    try eq(try system.chWidth(id, px(10)), try system.emWidth(id, px(10)));
    try testing.expectApproxEqAbs(@as(f32, 3.92), (try system.emWidth(id, px(10))).value, 0.00001);
    try eq(px(-2.75), try system.descent(id, px(10)));
    try eq(px(10.25), try system.ascent(id, px(10)));
    try testing.expectError(error.InvalidCodepoint, platform.glyphForChar(id, 0x110000));
    try testing.expectError(error.InvalidUtf8, platform.layoutLine(a, "\xff", px(10), &.{}));
    const zero = [4]f32{ 0, 0, 0, 0 };
    try eq(zero, api.getGammaCorrectionRatios(-1));
    try eq(zero, api.getGammaCorrectionRatios(std.math.nan(f32)));
    try eq(api.getGammaCorrectionRatios(2.2), api.getGammaCorrectionRatios(99));
    try eq(api.getGammaCorrectionRatios(1.5), api.getGammaCorrectionRatios(1.45));
    try testing.expectApproxEqAbs(@as(f32, 1.9851 * 65536 / (255.0 * 255.0)), api.getGammaCorrectionRatios(2.2)[2], 0.000001);
    var raw = try api.GlyphRasterData.init(a, 1);
    raw.params[0] = glyphParams(10);
    raw.bounds[0] = try system.rasterBounds(raw.params[0]);
    var copy = try raw.clone(a);
    raw.deinit(a);
    defer copy.deinit(a);
    var glyph = try system.rasterizeGlyphWithBounds(a, copy.params[0], copy.bounds[0]);
    defer glyph.deinit(a);
    try eq(@as(usize, 0), glyph.data.len);
}

test "font lookup, direct reverse aliases, stack order, style preservation, prewarming and shared file bytes" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    const names = try system.allFontNames(a);
    defer api.freeFontNames(a, names);
    try eq(@as(usize, 3), names.len);
    try strEq("Arial", names[0]);
    try strEq("Lilex", names[1]);
    try strEq("Ångström", names[2]);
    const absent = f.font("Missing").bold().italic();
    try eq(FontId.init(42), try system.resolveFont(absent));
    const count = backend.font_calls;
    try eq(FontId.init(42), try system.resolveFont(absent));
    try eq(count, backend.font_calls);
    var original = (try system.getFontForId(a, .init(42))).?;
    defer original.deinit(a);
    try expect(original.eql(.init("Arial")));
    try eq(FontId.init(43), (try system.resolveFontStack(absent, &.{"unknown"})).?);
    try eq(FontId.init(55), (try system.resolveFontStack(absent, &.{ "unknown", "Test", "Arial", "Extra" })).?);
    var stacked = (try system.getFontForId(a, .init(55))).?;
    defer stacked.deinit(a);
    try strEq("Extra", stacked.fallbacks.?.fallbackList()[1]);
    try eq(f.FontStyle.italic, stacked.style);
    try eq(FontId.init(3), (try system.resolveFontStack(absent, &.{ "Test", "bad" })).?);
    try eq(FontId.init(3), (try system.resolveFontStack(.init("Test"), &.{"unknown"})).?);
    try system.prewarmFonts(&.{ .init("Test"), .init("Alias"), absent, .init("Arial") });
    try testing.expectEqualSlices(FontId, &.{ .init(3), .init(42) }, backend.warmed[0..backend.warmed_count]);
    var first = (try system.getFontForId(a, .init(3))).?;
    defer first.deinit(a);
    try strEq("Test", first.family);
    try system.addFonts(&.{});
    try expect(try system.getFontForId(a, .init(3)) == null);
    try strEq("Test", first.family);
    const platform = system.platform();
    try strEq("Test", platform.genericFontFamily(.monospace).?);
    const fallback = (try platform.fallbackFont(.init(1), '€', &.{})).?;
    try expect(try platform.fallbackFont(.init(1), '€', &.{fallback}) == null);
    var data = (try platform.fontData(fallback)).?;
    defer data.deinit();
    var owned = try api.FontData.init(a, data.data, data.index);
    var clone = owned.clone();
    owned.deinit();
    defer clone.deinit();
    try eq(@as(u32, 2), clone.index);
    try strEq("collection", clone.data);
    backend.fail_all = true;
    try testing.expectError(error.FontUnavailable, system.resolveFont(absent));
    try expect(try system.resolveFontStack(absent, &.{"unknown"}) == null);
    try testing.expectError(error.GlyphNotFound, system.advance(.init(1), px(10), '?'));
    try testing.expectError(error.GlyphNotFound, system.typographicBounds(.init(1), px(10), '?'));
}

test "generation invalidates window font and shape caches, dense metric identifiers and frame replay" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const descriptor = f.font("Test");
    const id = try window.resolveFont(descriptor);
    try eq(FontId.init(3), id);
    try eq(id, try window.resolveFont(descriptor));
    try eq(@as(usize, 1), backend.font_calls);
    const large = FontId.init(api.MAX_DENSE_FONT_METRICS + 7);
    try eq(@as(u32, 1003), try window.unitsPerEm(id));
    try eq(@as(u32, 1263), try window.unitsPerEm(large));
    try eq(try system.boundingBox(id, px(12)), try window.boundingBox(id, px(12)));
    try eq(try system.baselineOffset(id, px(12), px(20)), try window.baselineOffset(id, px(12), px(20)));
    try eq(try system.ascent(id, px(12)), try window.ascent(id, px(12)));
    try eq(try system.descent(id, px(12)), try window.descent(id, px(12)));
    try eq(try system.capHeight(id, px(12)), try window.capHeight(id, px(12)));
    try eq(try system.xHeight(id, px(12)), try window.xHeight(id, px(12)));
    system.metrics.clearRetainingCapacity();
    _ = try window.unitsPerEm(id);
    try eq(@as(usize, 2), backend.metric_calls);
    _ = try window.unitsPerEm(large);
    try eq(@as(usize, 3), backend.metric_calls);
    try eq(try window.emLayoutWidth(id, px(10)), try window.layoutWidth(id, px(10), 'm'));
    try eq(@as(usize, 1), backend.layout_calls);
    const start = window.layoutIndex();
    const result = try window.shapeText("hello", px(10), &.{.{ .len = 5, .font = descriptor }}, px(12), null);
    defer api.WrappedLine.deinitMany(a, result);
    const end = window.layoutIndex();
    window.finishFrame();
    try eq(@as(usize, 1), window.lastFrameWrappedLineCount());
    try window.reuseLayouts(start, end);
    window.truncateLayouts(.{});
    window.finishFrame();
    try eq(@as(usize, 0), window.lastFrameWrappedLineCount());
    try testing.expectError(error.BadFont, system.addFonts(&.{"invalid"}));
    try eq(id, try window.resolveFont(descriptor));
    try system.addFonts(&.{"valid"});
    try eq(FontId.init(4), try window.resolveFont(descriptor));
    try eq(@as(usize, 2), backend.font_calls);
    try window.reuseLayouts(start, end);
    try eq(@as(usize, 0), window.layoutIndex().wrapped_lines_index);
    try strEq("hello", result[0].text);
    try eq(px(6), try window.emLayoutWidth(id, px(10)));
    try eq(@as(usize, 3), backend.layout_calls);
}

test "recent font survives transient inputs and a failed clone after map growth" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var failing = testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    var window = api.WindowTextSystem.init(failing.allocator(), &system);
    defer window.deinit();
    var family = "Test".*;
    try eq(FontId.init(3), try window.resolveFont(.init(&family)));
    family[0] = 'B';
    try eq(FontId.init(42), try window.resolveFont(.init(&family)));
    var descriptor = f.font("Arial").italic();
    while (window.font_ids.available != 0) {
        descriptor.weight.value += 1;
        try eq(FontId.init(43), try window.resolveFont(descriptor));
    }
    const old_capacity = window.font_ids.capacity();
    // Allow the table to move, then reject the new owned descriptor.
    failing.fail_index = failing.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, window.resolveFont(.init("Alias")));
    try expect(window.font_ids.capacity() > old_capacity);
    try eq(FontId.init(43), try window.resolveFont(descriptor));
    try eq(FontId.init(3), try window.resolveFont(.init("Test")));
    failing.fail_index = std.math.maxInt(usize);
    try eq(FontId.init(3), try window.resolveFont(.init("Alias")));
    try system.addFonts(&.{"new"});
    try eq(FontId.init(4), try window.resolveFont(.init("Alias")));
}

test "glyph cache preserves every raster parameter and canonical float identity" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var base = glyphParams(7);
    base.font_size = px(-0.0);
    base.scale_factor = -0.0;
    _ = try system.rasterBounds(base);
    base.font_size = px(0);
    base.scale_factor = 0;
    _ = try system.rasterBounds(base);
    try eq(1, backend.raster_calls);
    for (0..11) |field| {
        var other = base;
        switch (field) {
            0 => other.font_id = .init(std.math.maxInt(usize)),
            1 => other.glyph_id = .init(std.math.maxInt(u32)),
            2 => other.font_size = px(1),
            3 => other.scale_factor = 1,
            4 => other.subpixel_variant.x = 255,
            5 => other.subpixel_variant.y = 255,
            6 => other.dilation = 255,
            7 => other.is_emoji = true,
            8 => other.subpixel_rendering = true,
            9 => other.font_size = px(@bitCast(@as(u32, 0x7fc00001))),
            10 => other.font_size = px(@bitCast(@as(u32, 0x7fc00002))),
            else => unreachable,
        }
        _ = try system.rasterBounds(other);
        _ = try system.rasterBounds(other);
        try eq(field + 2, backend.raster_calls);
    }
}

test "raster bounds cap, flush, generation invalidation, and bitmap lifetime" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    for (0..api.MAX_RASTER_BOUNDS) |id| _ = try system.rasterBounds(glyphParams(@intCast(id)));
    try eq(@as(usize, api.MAX_RASTER_BOUNDS), system.raster_bounds.count());
    const bounds = try system.rasterBounds(glyphParams(1));
    try eq(@as(usize, api.MAX_RASTER_BOUNDS), backend.raster_calls);
    var bitmap = try system.rasterizeGlyphWithBounds(a, glyphParams(1), bounds);
    defer bitmap.deinit(a);
    try eq(@as(usize, 80), bitmap.data.len);
    try eq(@as(u8, 255), bitmap.data[79]);
    _ = try system.rasterBounds(glyphParams(api.MAX_RASTER_BOUNDS));
    try eq(@as(u32, 1), system.raster_bounds.count());
    try system.addFonts(&.{});
    try eq(@as(u32, 0), system.raster_bounds.count());
    try eq(@as(u8, 2), system.glyphDilationForColor(.{}));
    try eq(f.TextRenderingMode.subpixel, system.recommendedRenderingMode(.init(0), px(12)));
}

test "idle wrappers reuse returned widths, evict oldest returns and reject stale handles" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    for (1..api.MAX_IDLE_WRAPPERS + 1) |size| {
        var handle = try system.lineWrapper(.init("Test"), px(@floatFromInt(size)));
        _ = try handle.wrapper.widthForChar('Δ');
        handle.deinit();
    }
    for ([_]f32{ 1, api.MAX_IDLE_WRAPPERS + 1, 1, 2 }) |size| {
        var handle = try system.lineWrapper(.init("Test"), px(size));
        _ = try handle.wrapper.widthForChar('Δ');
        handle.deinit();
    }
    try eq(@as(usize, api.MAX_IDLE_WRAPPERS + 2), backend.layout_calls);
    var held = try system.lineWrapper(.init("Test"), px(10));
    for (0..512) |step| {
        var small = try system.lineWrapper(.init("Test"), px(12 + @as(f32, @floatFromInt(step)) / 64));
        small.deinit();
    }
    try eq(@as(usize, api.MAX_IDLE_WRAPPERS), system.pool.items.len);
    try system.addFonts(&.{});
    held.deinit();
    try eq(@as(usize, 0), system.pool.items.len);
}

fn send(sink: f.MissingGlyphSink, reports: []const f.MissingGlyph) !void {
    const owned = try a.alloc(f.MissingGlyph, reports.len);
    var n: usize = 0;
    errdefer {
        for (owned[0..n]) |*value| value.deinit(a);
        a.free(owned);
    }
    for (reports) |glyph| {
        owned[n] = try glyph.clone(a);
        n += 1;
    }
    sink.report(a, owned);
}

test "missing glyph reporting on a shared backend survives an older client closing" {
    var backend: Backend = .{};
    var current = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer current.deinit();
    var receiver = current.takeMissingGlyphReceiver().?;
    defer receiver.deinit();
    {
        var old = try api.TextSystem.init(a, testing.io, .init(&backend));
        defer old.deinit();
        old.enableMissingGlyphReporting();
        current.enableMissingGlyphReporting();
        old.disableMissingGlyphReporting();
        try expect(current.channel.sink().matches(backend.sink));
        old.enableMissingGlyphReporting();
        current.enableMissingGlyphReporting();
    }
    try expect(current.channel.sink().matches(backend.sink));
    var idle = try api.TextSystem.init(a, testing.io, .init(&backend));
    idle.deinit();
    try expect(current.channel.sink().matches(backend.sink));
    const glyph = f.MissingGlyph.init("β", .proportional);
    try send(backend.sink.?, &.{glyph});
    const batch = (try receiver.tryRecv()).?;
    defer receiver.freeBatch(batch);
    try eq(1, batch.len);
    try expect(glyph.eql(batch[0]));
    current.disableMissingGlyphReporting();
    try expect(backend.sink == null);
}

test "missing glyph channel deduplicates by class and cluster and discards stale generations" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var receiver = system.takeMissingGlyphReceiver().?;
    defer receiver.deinit();
    try expect(system.takeMissingGlyphReceiver() == null);
    try expect(backend.sink == null);
    system.enableMissingGlyphReporting();
    const first = f.MissingGlyph.init("✋🏽", .monospace);
    const second = f.MissingGlyph.init("✋🏽", .proportional);
    const third = f.MissingGlyph.init("é", .proportional);
    try send(backend.sink.?, &.{ first, first, second, third });
    try send(backend.sink.?, &.{ first, third });
    const batch = try receiver.recv();
    defer receiver.freeBatch(batch);
    try eq(@as(usize, 3), batch.len);
    try expect(batch[0].eql(first) and batch[1].eql(second) and batch[2].eql(third));
    try send(backend.sink.?, &.{third});
    try expect(try receiver.tryRecv() == null);
    try send(backend.sink.?, &.{first});
    try system.addFonts(&.{});
    try send(backend.sink.?, &.{second});
    const fresh = (try receiver.tryRecv()).?;
    defer receiver.freeBatch(fresh);
    try eq(@as(usize, 1), fresh.len);
    try expect(fresh[0].eql(second));
    try send(backend.sink.?, &.{third});
    system.disableMissingGlyphReporting();
    try expect(backend.sink == null);
    system.enableMissingGlyphReporting();
    try send(backend.sink.?, &.{second});
    const enabled = try receiver.recv();
    defer receiver.freeBatch(enabled);
    try eq(@as(usize, 1), enabled.len);
    try expect(enabled[0].eql(second));
}

test "full missing glyph queue, per-report repetitions, eviction and closure" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    var receiver = system.takeMissingGlyphReceiver().?;
    defer receiver.deinit();
    system.enableMissingGlyphReporting();
    const limit = f.MAX_REPORTED_MISSING_GLYPHS;
    const batch = try a.alloc(f.MissingGlyph, limit + 3);
    for (batch, 0..) |*glyph, i| {
        const value = if (i < 3) 0 else i - 2;
        glyph.* = .init(try std.fmt.allocPrint(a, "{d}", .{value}), .monospace);
    }
    backend.sink.?.report(a, batch);
    try send(backend.sink.?, &.{.init("overflow", .monospace)});
    const retained = try receiver.recv();
    defer receiver.freeBatch(retained);
    try eq(@as(usize, limit), retained.len);
    try strEq("1023", retained[limit - 1].grapheme);
    try expect(try receiver.tryRecv() == null);
    try send(backend.sink.?, &.{ .init("new", .monospace), .init("0", .monospace) });
    system.deinit();
    const after_close = try receiver.recv();
    defer receiver.freeBatch(after_close);
    try eq(@as(usize, 2), after_close.len);
    try strEq("0", after_close[1].grapheme);
    try testing.expectError(error.Closed, receiver.recv());
    try testing.expectError(error.Closed, receiver.tryRecv());
}

test "dropped receiver drains reports and tolerates later producer calls" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var receiver = system.takeMissingGlyphReceiver().?;
    system.enableMissingGlyphReporting();
    try send(backend.sink.?, &.{.init("α", .proportional)});
    receiver.deinit();
    try send(backend.sink.?, &.{.init("β", .proportional)});
    try expect(system.takeMissingGlyphReceiver() == null);
}

test "concurrent shared caches and producers wake a waiting receiver" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var noop: api.NoopTextSystem = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&noop));
    defer system.deinit();
    var receiver = system.takeMissingGlyphReceiver().?;
    defer receiver.deinit();
    const Worker = struct {
        fn run(sys: *api.TextSystem, label: []const u8) void {
            for (0..40) |index| {
                const id = sys.resolveFont(.init(label)) catch unreachable;
                _ = sys.unitsPerEm(id) catch unreachable;
                _ = sys.rasterBounds(glyphParams(@intCast(index))) catch unreachable;
                var handle = sys.lineWrapper(.init(label), px(12)) catch unreachable;
                _ = handle.wrapper.widthForChar('ζ') catch unreachable;
                handle.deinit();
            }
            send(sys.channel.sink(), &.{.init(label, .monospace)}) catch unreachable;
        }
    };
    var threads: [4]std.Thread = undefined;
    var n: usize = 0;
    defer for (threads[0..n]) |thread| thread.join();
    for ([_][]const u8{ "a", "b", "c", "d" }) |label| {
        threads[n] = try std.Thread.spawn(.{}, Worker.run, .{ &system, label });
        n += 1;
    }
    var count: usize = 0;
    while (count < n) {
        const batch = try receiver.recv();
        count += batch.len;
        receiver.freeBatch(batch);
    }
    try eq(@as(usize, 4), count);
}

test "single and multiline shaping preserve independent font and decoration boundaries" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const black = f.Hsla.black();
    const white = f.Hsla.white();
    const runs = [_]f.TextRun{
        .{ .len = 1, .font = .init("Test"), .color = black },
        .{ .len = 1, .font = .init("Alias"), .color = black, .background_color = white },
        .{ .len = 2, .font = .init("Arial"), .color = black, .background_color = white },
        .{ .len = 1, .font = .init("Arial"), .color = white },
    };
    var single = try window.shapeLine("abcde", px(10), &runs, null);
    defer single.deinit();
    try eq(@as(usize, 3), single.owner.runs.len);
    try eq(@as(usize, 2), single.owner.runs[0].len);
    try eq(@as(usize, 3), single.decoration_runs.len);
    try eq(@as(u32, 3), single.decoration_runs[1].len);
    const multi = try window.shapeText("abcde", px(10), &runs, null, null);
    defer api.WrappedLine.deinitMany(a, multi);
    try eq(@as(usize, 4), multi[0].owner.line.runs.len);
    try eq(@as(usize, 3), multi[0].decoration_runs.len);
    try eq(@as(usize, 5), multi[0].len());
    var forced = try window.shapeLine("abcde", px(10), &runs, px(9));
    defer forced.deinit();
    try eq(px(30), forced.width());
    try eq(px(36), forced.layout.xForIndex(4));
    try testing.expectError(error.UnexpectedNewline, window.shapeLine("a\nb", px(10), &runs, null));
    try testing.expectError(error.InvalidUtf8, window.shapeLine("\xff", px(10), &runs, null));
}

test "a cached single-style line allocates only its returned slices even without remap" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var counted = testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const allocator = counted.allocator();
    var window = api.WindowTextSystem.init(allocator, &system);
    defer window.deinit();
    const text = "aβcdef";
    var runs = [_]f.TextRun{.{ .len = text.len, .font = .init("Test"), .color = .blue() }};
    const first = try window.shapeText(text, px(10), &runs, px(12), null);
    defer api.WrappedLine.deinitMany(allocator, first);
    try expect(first[0].layout.rowCount() > 1);
    runs[0].color = .white();
    const index = window.layoutIndex();
    const held = first[0].owner.refs.load(.acquire);
    for (0..2) |offset| {
        counted.fail_index = counted.alloc_index + offset;
        try testing.expectError(error.OutOfMemory, window.shapeText(text, px(10), &runs, px(12), null));
        try eq(index, window.layoutIndex());
        try eq(held, first[0].owner.refs.load(.acquire));
    }
    if (@bitSizeOf(usize) > 32) {
        try testing.expectError(error.RunTooLong, window.shapeLine(text, px(10), &.{.{ .len = std.math.maxInt(usize) }}, null));
    }
    counted.fail_index = std.math.maxInt(usize);
    const before = counted.allocations;
    const second = try window.shapeText(text, px(10), &runs, px(12), null);
    defer api.WrappedLine.deinitMany(allocator, second);
    try eq(2, counted.allocations - before);
    try expect(first[0].owner == second[0].owner);
    try eq(f.Hsla.blue(), first[0].decoration_runs[0].color);
    try eq(f.Hsla.white(), second[0].decoration_runs[0].color);
    const before_plain = counted.allocations;
    var plain = try window.shapeLine(text, px(10), &runs, null);
    defer plain.deinit();
    try eq(1, counted.allocations - before_plain);
    try expect(plain.owner == first[0].owner.line);
    try eq(1, backend.layout_calls);
}

test "nested layout can replace the uniform style and consume both last replay slots" {
    const Probe = struct {
        const blue = f.TextRun{ .len = 5, .font = .init("Test"), .color = .blue() };

        fn nested(window: *api.WindowTextSystem) anyerror!void {
            const inner = try window.shapeText("inner", px(10), &.{blue}, null, null);
            defer api.WrappedLine.deinitMany(window.allocator, inner);
            const base = try window.layoutLine("inner", px(10), &.{blue}, null);
            defer base.release();
            try expect(base == inner[0].owner.line);
            try eq(f.Hsla.blue(), inner[0].decoration_runs[0].color);
        }

        fn exercise(allocator: Allocator) !void {
            var backend: Backend = .{};
            var system = try api.TextSystem.init(allocator, testing.io, .init(&backend));
            defer system.deinit();
            var window = api.WindowTextSystem.init(allocator, &system);
            defer window.deinit();
            try window.cache.lines.current.ensureTotalCapacityPrecise(allocator, 2);
            try window.cache.wrapped_lines.current.ensureTotalCapacityPrecise(allocator, 2);
            const warm = try window.shapeText("inner", px(10), &.{blue}, null, null);
            api.WrappedLine.deinitMany(allocator, warm);
            backend.on_layout = .{ .window = &window, .call = nested };
            var buffer: api.MeasurementBuffer = .{};
            var white = blue;
            white.color = .white();
            const outer = try buffer.shape(&window, "outer", px(10), &.{white}, null, null);
            defer buffer.release(allocator, outer);
            try expect(buffer.contains(outer));
            try strEq("outer", outer[0].text);
            try eq(f.Hsla.white(), outer[0].decoration_runs[0].color);
            try eq(2, backend.layout_calls);
            try eq(3, window.layoutIndex().lines_index);
            try eq(3, window.layoutIndex().wrapped_lines_index);
            try expect(window.cache.lines.current.items[2] == outer[0].owner.line);
            try expect(window.cache.wrapped_lines.current.items[2] == outer[0].owner);
        }
    };
    try testing.checkAllAllocationFailures(a, Probe.exercise, .{});
}

test "uniform lines retain decorations across style changes, font generations and window teardown" {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var counted = testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const allocator = counted.allocator();
    const text = "a\u{301} β";
    const base = f.TextRun{ .len = text.len + 1, .font = .init("Test"), .color = .black() };
    var held: api.WrappedLine = undefined;
    {
        var window = api.WindowTextSystem.init(allocator, &system);
        defer window.deinit();
        const first = try window.shapeText(text, px(10), &.{base}, px(12), 2);
        held = first[0];
        allocator.free(first);
        errdefer held.deinit();
        try eq(text.len, held.decoration_runs[0].len);
        const before = counted.allocations;
        const second = try window.shapeText(text, px(10), &.{base}, px(12), 2);
        defer api.WrappedLine.deinitMany(allocator, second);
        try eq(1, counted.allocations - before);
        try expect(held.owner == second[0].owner);
        try expect(held.decoration_runs.ptr == second[0].decoration_runs.ptr);
        try eq(2, window.layoutIndex().wrapped_lines_index);
        var run = base;
        run.background_color = .white();
        const background = try window.shapeText(text, px(10), &.{run}, px(12), 2);
        defer api.WrappedLine.deinitMany(allocator, background);
        try eq(f.Hsla.white(), background[0].decoration_runs[0].background_color.?);
        run.underline = .{ .thickness = px(2) };
        const underlined = try window.shapeText(text, px(10), &.{run}, px(12), 2);
        defer api.WrappedLine.deinitMany(allocator, underlined);
        try eq(px(2), underlined[0].decoration_runs[0].underline.?.thickness);
        try expect(background[0].decoration_runs[0].underline == null);
        run.strikethrough = .{ .thickness = px(1) };
        const struck = try window.shapeText(text, px(10), &.{run}, px(12), 2);
        defer api.WrappedLine.deinitMany(allocator, struck);
        try expect(held.owner == struck[0].owner);
        try expect(underlined[0].decoration_runs[0].strikethrough == null);
        try eq(px(1), struck[0].decoration_runs[0].strikethrough.?.thickness);
        const shorter = try window.shapeText("a", px(10), &.{run}, px(12), 2);
        defer api.WrappedLine.deinitMany(allocator, shorter);
        try eq(1, shorter[0].decoration_runs[0].len);
        try system.addFonts(&.{});
        const fresh = try window.shapeText(text, px(10), &.{base}, px(12), 2);
        defer api.WrappedLine.deinitMany(allocator, fresh);
        try expect(fresh[0].owner != held.owner);
    }
    defer held.deinit();
    try strEq(text, held.text);
    try eq(2, held.layout.rowCount());
    try eq(f.Hsla.black(), held.decoration_runs[0].color);
    try expect(held.decoration_runs[0].background_color == null);
}

test "hard lines, empty runs, UTF-8 offsets, trailing newline, partial coverage and soft row clamp" {
    var noop: api.NoopTextSystem = .{};
    var system = try api.TextSystem.init(a, testing.io, .init(&noop));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const runs = [_]f.TextRun{
        .{ .len = 2, .color = f.Hsla.white() }, .{ .len = 0 }, .{ .len = 2 }, .{ .len = 0 },
        .{ .len = 5, .color = f.Hsla.black() }, .{ .len = 0 },
    };
    const text = "é\n\nabcde\n";
    const all = try window.shapeText(text, px(10), &runs, null, null);
    defer api.WrappedLine.deinitMany(a, all);
    try eq(@as(usize, 4), all.len);
    try strEq("é", all[0].text);
    try eq(@as(u32, 2), all[0].decoration_runs[0].len);
    try strEq("", all[1].text);
    try eq(@as(usize, 0), all[1].decoration_runs.len);
    try strEq("abcde", all[2].text);
    try expect(all[2].decoration_runs[0].color.eql(f.Hsla.black()));
    try strEq("", all[3].text);
    const clamped = try window.shapeText(text, px(10), &runs, px(12), 4);
    defer api.WrappedLine.deinitMany(a, clamped);
    try eq(@as(usize, 3), clamped.len);
    try eq(@as(usize, 2), clamped[2].layout.rowCount());
    try eq(px(18), clamped[2].layout.row(1).width());
    const none = try window.shapeText(text, px(10), &runs, null, 0);
    defer api.WrappedLine.deinitMany(a, none);
    try eq(@as(usize, 0), none.len);
    const partial = try window.shapeText("uncovered\nnext", px(10), &.{.{ .len = 2 }}, null, null);
    defer api.WrappedLine.deinitMany(a, partial);
    try eq(@as(usize, 2), partial.len);
    try eq(@as(usize, 0), partial[1].decoration_runs.len);
    const across = try window.shapeText("a\nβ\n", px(10), &.{.{ .len = 5 }}, null, null);
    defer api.WrappedLine.deinitMany(a, across);
    try eq(@as(u32, 2), across[1].decoration_runs[0].len);
}

fn exerciseAllocationFailures(allocator: Allocator) !void {
    var backend: Backend = .{};
    var system = try api.TextSystem.init(allocator, testing.io, .init(&backend));
    defer system.deinit();
    var window = api.WindowTextSystem.init(allocator, &system);
    defer window.deinit();
    const names = try system.allFontNames(allocator);
    defer api.freeFontNames(allocator, names);
    const descriptor = f.font("Test");
    _ = try system.resolveFontStack(descriptor, &.{ "Test", "Arial" });
    const id = try window.resolveFont(descriptor);
    _ = try window.unitsPerEm(id);
    const runs = [_]f.TextRun{.{ .len = 5, .font = descriptor, .underline = .{} }};
    var line = try window.shapeLine("alpha", px(10), &runs, null);
    defer line.deinit();
    var copy = try line.clone();
    defer copy.deinit();
    var halves = try line.splitAt(2);
    defer for (&halves) |*half| half.deinit();
    var cursor = try line.cursor();
    defer cursor.deinit();
    var piece = try cursor.takeUntil(2);
    defer piece.deinit();
    const uniform = try window.shapeText("alpha", px(10), &runs, px(10), null);
    defer api.WrappedLine.deinitMany(allocator, uniform);
    const another = try window.shapeText("alpha", px(10), &runs, px(10), null);
    defer api.WrappedLine.deinitMany(allocator, another);
    const lines = try window.shapeText("alpha\nβ", px(10), &runs, px(10), null);
    defer api.WrappedLine.deinitMany(allocator, lines);
    var data = try api.GlyphRasterData.init(allocator, 2);
    defer data.deinit(allocator);
}

test "fault injection for descriptors, shared files, layout handles, cursors, wrappers and frame caches" {
    try testing.checkAllAllocationFailures(a, exerciseAllocationFailures, .{});
}

test {
    _ = @import("line_tests.zig");
}

test "measurement storage agrees with owned shaping for styled, clamped and incomplete hard lines" {
    var backend = api.NoopTextSystem.init();
    var system = try api.TextSystem.init(a, testing.io, .init(&backend));
    defer system.deinit();
    var window = api.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const Case = struct { bytes: []const u8, clamp: ?usize = null, split: usize, scratch: bool };
    for ([_]Case{
        .{ .bytes = "", .split = 0, .scratch = true },
        .{ .bytes = "a通b", .split = 1, .scratch = true },
        .{ .bytes = "a\nβ\n", .split = 2, .scratch = false },
        .{ .bytes = "a\nβ\n", .split = 1, .clamp = 0, .scratch = false },
        .{ .bytes = "αβγ\nd", .split = 2, .clamp = 1, .scratch = true },
        .{ .bytes = "abcdefghi\nd", .split = 3, .clamp = 2, .scratch = false },
    }) |case| {
        const runs = [_]f.TextRun{
            .{ .len = case.split, .background_color = .white() },
            .{ .len = 0 },
            .{ .len = (case.bytes.len - case.split) -| 1, .underline = .{} },
        };
        const expected = try window.shapeText(case.bytes, px(10), &runs, px(12), case.clamp);
        defer api.WrappedLine.deinitMany(a, expected);
        var buffer: api.MeasurementBuffer = .{};
        const actual = try buffer.shape(&window, case.bytes, px(10), &runs, px(12), case.clamp);
        defer buffer.release(a, actual);
        try eq(case.scratch, buffer.contains(actual));
        try eq(expected.len, actual.len);
        for (expected, actual) |left, right| {
            try strEq(left.text, right.text);
            try testing.expectEqualSlices(api.DecorationRun, left.decoration_runs, right.decoration_runs);
            try eq(left.layout.rowCount(), right.layout.rowCount());
            try eq(left.layout.size(px(16)), right.layout.size(px(16)));
        }
    }
}
