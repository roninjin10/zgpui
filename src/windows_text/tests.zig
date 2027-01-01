//! Windows integration tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_windows/src/direct_write.rs. Run on a Windows
//! desktop image with Segoe UI, Segoe UI Emoji, Consolas and Times New Roman.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const w = @import("../windows_text.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const p = @import("../text_system/platform.zig");
const d = @import("native.zig");
const windows = @import("builtin").os.tag == .windows;
const features = @embedFile("../apple_text/fixtures/GpuiTestFeatures.ttf");
const without_m = @embedFile("../apple_text/fixtures/GpuiTestWithoutM.ttf");
const lilex = @embedFile("../font/fixtures/lilex/Lilex-Regular.ttf");
const color = @embedFile("../font/fixtures/GpuiTestColor.ttf");

fn run(id: f.FontId, len: usize) l.FontRun {
    return .{ .len = len, .font_id = id };
}

fn shape(api: p.PlatformTextSystem, id: f.FontId, text: []const u8, em: f32) !l.LineLayout {
    return api.layoutLine(a, text, g.px(em), &.{run(id, text.len)});
}

fn params(id: f.FontId, glyph: f.GlyphId) f.RenderGlyphParams {
    return .{ .font_id = id, .glyph_id = glyph, .font_size = g.px(18), .scale_factor = 1.5, .subpixel_variant = .{ .x = 2 } };
}

fn oneGlyph(line: *const l.LineLayout) !l.ShapedGlyph {
    try t.expectEqual(1, line.runs.items.len);
    const glyphs = line.runs.items[0].glyphs.items();
    try t.expectEqual(1, glyphs.len);
    return glyphs[0];
}

test "Windows DirectWrite installed names, typographic aliases, metrics and invalid inputs" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    for ([_]p.GenericFontFamily{ .serif, .sans_serif, .monospace, .cursive, .fantasy }, [_][]const u8{ "Times New Roman", "Arial", "Consolas", "Segoe Script", "Impact" }) |family, name| {
        try t.expectEqualStrings(name, api.genericFontFamily(family).?);
    }
    try t.expectError(error.FontNotFound, api.fontId(.init("Nonexistent GpuiTest-730350")));
    try t.expectError(error.InvalidFontName, api.fontId(.init("Arial\x00Extra")));
    try t.expectError(error.InvalidFontId, api.fontMetrics(.init(999999)));
    try t.expect(try api.fontData(.init(999999)) == null);
    const names = try api.allFontNames(a);
    defer p.freeFontNames(a, names);
    var found = false;
    for (names, 0..) |name, i| {
        if (i != 0) try t.expect(std.mem.lessThan(u8, names[i - 1], name));
        found = found or std.mem.eql(u8, name, "Consolas");
        if (std.mem.eql(u8, name, "Segoe UI Variable")) {
            _ = try api.fontId(.init(name));
            _ = try api.fontId(f.Font.init(name).bold());
        }
    }
    try t.expect(found);
    const id = try api.fontId(.init("Consolas"));
    try t.expectEqual(id, try api.fontId(.init("Consolas")));
    const bold = try api.fontId(f.Font.init("Consolas").bold());
    const italic = try api.fontId(f.Font.init("Consolas").italic());
    const heavy = (try backend.state.get(bold)).face;
    const slanted = (try backend.state.get(italic)).face;
    try t.expect(heavy.v.weight(heavy) > 400);
    try t.expectEqual(2, slanted.v.style(slanted));
    const metrics = try api.fontMetrics(id);
    try t.expect(metrics.units_per_em > 0 and metrics.ascent > 0 and metrics.descent < 0);
    try t.expect(metrics.bounding_box.size.width > 0 and metrics.cap_height > 0);
    const glyph = (try api.glyphForChar(id, 'M')).?;
    try t.expect((try api.advance(id, glyph)).width > 0);
    try t.expect((try api.typographicBounds(id, glyph)).size.height > 0);
    try t.expectError(error.InvalidGlyphId, api.advance(id, .init(65536)));
    try t.expectError(error.InvalidCodepoint, api.glyphForChar(id, 0xd800));
    try t.expectError(error.InvalidCodepoint, api.fallbackFont(id, 0x110000, &.{}));
    try t.expectError(error.InvalidFontRun, api.layoutLine(a, "é", g.px(12), &.{run(id, 1)}));
    try t.expectError(error.InvalidUtf8, shape(api, id, "\xff", 12));
    var empty = try shape(api, id, "éabc", 0);
    defer empty.deinit(a);
    var none = try api.layoutLine(a, "éabc", g.px(16), &.{});
    defer none.deinit(a);
    for ([_]*const l.LineLayout{ &empty, &none }) |line| {
        try t.expectEqual(5, line.len);
        try t.expectEqual(0, line.runs.items.len);
        try t.expectEqual(0, line.xForIndex(2).value);
    }
    try api.prewarmFonts(&.{id});
    try t.expect(api.recommendedRenderingMode(id, g.px(16)) != .platform_default);
}

test "Windows DirectWrite collection stream survives loader and shares bytes by face index" {
    if (!windows) return error.SkipZigTest;
    var collection: [20 + features.len + without_m.len]u8 = undefined;
    @memcpy(collection[0..12], "ttcf\x00\x01\x00\x00\x00\x00\x00\x02");
    var start: usize = 20;
    for ([_][]const u8{ features, without_m }, 0..) |bytes, i| {
        std.mem.writeInt(u32, collection[12 + 4 * i ..][0..4], @intCast(start), .big);
        const face = collection[start..][0..bytes.len];
        @memcpy(face, bytes);
        for (0..std.mem.readInt(u16, face[4..6], .big)) |index| {
            const field = face[20 + 16 * index ..][0..4];
            std.mem.writeInt(u32, field, std.mem.readInt(u32, field, .big) + @as(u32, @intCast(start)), .big);
        }
        start += bytes.len;
    }
    var data = blk: {
        var backend = try w.Backend.init(a, t.io);
        defer backend.deinit();
        const api = backend.platform();
        var transient = collection;
        try api.addFonts(&.{&transient});
        @memset(&transient, 0);
        const first = try api.fontId(.init("GpuiTestFeatures"));
        const second = try api.fontId(.init("GpuiTestWithoutM"));
        var x = (try api.fontData(first)).?;
        defer x.deinit();
        var y = (try api.fontData(second)).?;
        errdefer y.deinit();
        try t.expectEqual(0, x.index);
        try t.expectEqual(1, y.index);
        try t.expectEqual(x.data.ptr, y.data.ptr);
        try t.expectEqual(64 * 1024 * 1024 - collection.len, backend.remaining);
        try t.expectEqual(1, backend.files.count());
        break :blk y;
    };
    defer data.deinit();
    try t.expectEqualSlices(u8, &collection, data.data);
}

test "Windows DirectWrite transactional custom fonts, feature overrides and glyph IDs" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try t.expectError(error.InvalidFontData, api.addFonts(&.{ features, "" }));
    try api.addFonts(&.{color});
    try t.expectError(error.FontNotFound, api.fontId(.init("GpuiTestFeatures")));
    const old = try api.fontId(.init("GpuiTestColor"));
    try api.addFonts(&.{features});
    try t.expectEqual(1, (try api.glyphForChar(old, 'A')).?.value);
    _ = try api.fontId(.init("GpuiTestColor"));
    const plain = try api.fontId(.init("GpuiTestFeatures"));
    const plain_info = try backend.state.get(plain);
    try t.expectEqual(7, plain_info.features.v.count(plain_info.features));
    for ([_][]const u8{ "calt", "clig", "liga", "ss01" }, [_]u8{ 'e', 'f', 'g', 'k' }) |tag, letter| {
        const original = (try api.glyphForChar(plain, letter)).?;
        for ([_]?u32{ null, 0, 1 }) |value| {
            const id = if (value) |v| try api.fontId(.{
                .family = "GpuiTestFeatures",
                .features = .init(&.{.{ .tag = try .parse(tag), .value = v }}),
            }) else plain;
            var line = try shape(api, id, &.{letter}, 20);
            defer line.deinit(a);
            const glyph = try oneGlyph(&line);
            const active = if (value) |v| v == 1 else letter != 'k';
            try t.expectEqual(active, !glyph.id.eql(original));
            try t.expectApproxEqAbs(@as(f32, if (active) 18 else 12), line.width.value, 0.01);
        }
    }
    const disabled = try api.fontId(.{ .family = "GpuiTestFeatures", .features = .disableLigatures() });
    var mixed = try api.layoutLine(a, "ee", g.px(20), &.{ run(plain, 1), run(disabled, 1) });
    defer mixed.deinit(a);
    try t.expectEqual(2, mixed.runs.items.len);
    try t.expectEqual(plain, mixed.runs.items[0].font_id);
    try t.expectEqual(disabled, mixed.runs.items[1].font_id);
    try t.expect(!mixed.runs.items[0].glyphs.items()[0].id.eql(mixed.runs.items[1].glyphs.items()[0].id));
    backend.remaining = 1;
    var file = (try api.fontData(plain)).?;
    defer file.deinit();
    try t.expectEqualSlices(u8, features, file.data);
    try t.expectEqual(1, backend.files.count());
    var shared = (try api.fontData(plain)).?;
    defer shared.deinit();
    try t.expectEqual(file.data.ptr, shared.data.ptr);
    try t.expectEqual(1, backend.remaining);
}

test "Windows DirectWrite configured and supplementary fallback, exclusions and actual run faces" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{lilex});
    var family = "Lilex".*;
    const base = try api.fontId(.{ .family = "Consolas", .fallbacks = .fromFonts(&.{ "No Such GPUI Font", &family }) });
    @memset(&family, 'X');
    const cp = '\u{e0b0}';
    try t.expectEqual(0, (try api.glyphForChar(base, cp)).?.value);
    const mapped = (try api.fallbackFont(base, cp, &.{})).?;
    var file = (try api.fontData(mapped)).?;
    defer file.deinit();
    try t.expectEqualSlices(u8, lilex, file.data);
    try t.expectEqual(mapped, (try api.fallbackFont(base, cp, &.{})).?);
    try t.expect(!std.meta.eql(@as(?f.FontId, mapped), try api.fallbackFont(base, cp, &.{mapped})));
    const italic = try api.fontId(.{ .family = "Consolas", .style = .italic, .fallbacks = .fromFonts(&.{"Lilex"}) });
    const text = "\u{e0b0}\u{e0b2}";
    var line = try shape(api, italic, text, 16);
    defer line.deinit(a);
    var count: usize = 0;
    for (line.runs.items) |*span| {
        try t.expect(!span.font_id.eql(italic));
        for (span.glyphs.items()) |glyph| {
            const scalar = try std.unicode.utf8Decode(text[glyph.index..][0..3]);
            try t.expectEqual(glyph.id, (try api.glyphForChar(span.font_id, scalar)).?);
            count += 1;
        }
    }
    try t.expectEqual(2, count);
    const normal = try api.fontId(.init("Consolas"));
    const emoji = (try api.fallbackFont(normal, '😀', &.{})).?;
    try t.expect(!emoji.eql(normal) and (try api.glyphForChar(emoji, '😀')).?.value != 0);
    try t.expectEqual(null, try api.fallbackFont(normal, '😀', &.{emoji}));
}

fn checkVisual(line: *const l.LineLayout, expected: []const usize) !void {
    var i: usize = 0;
    var x = -std.math.inf(f32);
    for (line.runs.items) |*span| {
        for (span.glyphs.items()) |glyph| {
            try t.expect(glyph.position.x.value >= x);
            x = glyph.position.x.value;
            if (i != 0 and glyph.index == expected[i - 1]) continue;
            try t.expect(i < expected.len);
            try t.expectEqual(expected[i], glyph.index);
            i += 1;
        }
    }
    try t.expectEqual(expected.len, i);
}

test "Windows DirectWrite visual order across RTL boundaries and four-space tabs" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.init("Segoe UI"));
    for ([_][]const u8{ "abc", "שלום", "aאבb", "a\tאב\tb", "سمك abc" }, [_][]const usize{
        &.{ 0, 1, 2 }, &.{ 6, 4, 2, 0 }, &.{ 0, 3, 1, 5 }, &.{ 0, 1, 4, 2, 6, 7 }, &.{ 7, 8, 9, 6, 4, 2, 0 },
    }) |text, expected| {
        var line = try shape(api, id, text, 16);
        defer line.deinit(a);
        try checkVisual(&line, expected);
        const info = try backend.state.get(id);
        const factory = backend.state.factory;
        const format = try d.out(d.Ptr, factory.v.format, .{ factory, info.family.ptr, info.collection, info.face.v.weight(info.face), info.face.v.style(info.face), 5, 16, &backend.state.locale });
        defer d.release(format);
        const fmt = try d.query(d.Format, format, &d.iid_format);
        defer d.release(fmt);
        const interval = backend.scratch.tabs.get(.{ .id = id, .size = g.px(16).bits() }).?;
        try d.check(fmt.v.tab(fmt, interval));
        const wide = try std.unicode.utf8ToUtf16LeAlloc(a, text);
        defer a.free(wide);
        const native = try d.out(d.Layout, factory.v.layout, .{ factory, wide.ptr, @as(u32, @intCast(wide.len)), fmt, std.math.inf(f32), std.math.inf(f32) });
        defer d.release(native);
        const metrics = try d.out(d.TextMetrics, native.v.metrics, .{native});
        try t.expectApproxEqAbs(metrics.full_width, line.width.value, 0.001);
    }
    var split = try api.layoutLine(a, "aאבb", g.px(16), &.{ run(id, 3), run(id, 0), run(id, 3) });
    defer split.deinit(a);
    try checkVisual(&split, &.{ 0, 3, 1, 5 });
    for ([_]f.FontId{ id, try api.fontId(.init("Consolas")) }) |font_id| {
        for ([_]f32{ 12, 24 }) |size| {
            var tab = try shape(api, font_id, "\t", size);
            defer tab.deinit(a);
            var spaces = try shape(api, font_id, "    ", size);
            defer spaces.deinit(a);
            try t.expectApproxEqAbs(spaces.width.value, tab.width.value, 0.001);
            try t.expectEqual(0, (try oneGlyph(&tab)).index);
        }
    }
    try t.expectEqual(5, backend.scratch.tabs.count());
}

test "Windows DirectWrite separators preserve one baseline and fallback does not enlarge ascent" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.init("Consolas"));
    var single = try shape(api, id, "a", 16);
    defer single.deinit(a);
    for ([_][]const u8{ "a\rb", "a\x0bb", "a\x0cb", "a\u{85}b", "a\u{2028}b", "a\u{2029}b" }) |text| {
        var line = try api.layoutLine(a, text, g.px(16), &.{ run(id, text.len - 1), run(id, 1) });
        defer line.deinit(a);
        try t.expectEqual(text.len, line.len);
        const last = line.runs.items[line.runs.items.len - 1].glyphs.items();
        const b = last[last.len - 1];
        try t.expectEqual(text.len - 1, b.index);
        try t.expect(b.position.x.value >= single.width.value - 0.001);
        try t.expectEqual(0, b.position.y.value);
    }
    var mixed = try shape(api, id, "a😀", 16);
    defer mixed.deinit(a);
    try t.expectEqual(single.ascent, mixed.ascent);
    try t.expectEqual(single.descent, mixed.descent);
}

test "Windows DirectWrite grayscale, ClearType, black fallback and straight BGRA color layers" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const settings = try w.systemFontRenderingParams();
    try t.expect(settings == try w.systemFontRenderingParams());
    const id = try api.fontId(.init("Segoe UI"));
    const glyph = (try api.glyphForChar(id, 'H')).?;
    var key = params(id, glyph);
    try t.expectError(error.EmptyGlyphBounds, api.rasterizeGlyph(a, key, .{}));
    for (0..3) |mode| {
        key.subpixel_rendering = mode == 1;
        key.is_emoji = mode == 2;
        const rect = try api.glyphRasterBounds(key);
        var image = try api.rasterizeGlyph(a, key, rect);
        defer image.deinit(a);
        const pixels: usize = @intCast(rect.size.width.value * rect.size.height.value);
        try t.expect(pixels > 0);
        try t.expectEqual(if (mode == 0) pixels else pixels * 4, image.data.len);
        try t.expect(std.mem.findScalar(u8, image.data, 255) != null);
        if (mode != 0) {
            for (0..pixels) |i| {
                const offset = 4 * i;
                if (mode == 1) {
                    try t.expectEqual(0, image.data[offset + 3]);
                } else try t.expectEqualSlices(u8, &.{ 0, 0, 0 }, image.data[offset..][0..3]);
            }
        }
    }
    try api.addFonts(&.{color});
    const custom = try api.fontId(.init("GpuiTestColor"));
    for ([_]f.FontId{ custom, id, try api.fontId(.init("Consolas")) }, [_][]const u8{ "A", "😀", "👍🏽" }) |base, text| {
        var line = try shape(api, base, text, 18);
        defer line.deinit(a);
        const shaped = try oneGlyph(&line);
        try t.expect(shaped.is_emoji);
        key = params(line.runs.items[0].font_id, shaped.id);
        key.is_emoji = true;
        const rect = try api.glyphRasterBounds(key);
        var image = try api.rasterizeGlyph(a, key, rect);
        defer image.deinit(a);
        try t.expectEqual(@as(usize, @intCast(rect.size.width.value * rect.size.height.value)) * 4, image.data.len);
        var colored = false;
        for (0..image.data.len / 4) |i| {
            const pixel = image.data[i * 4 ..][0..4];
            if (pixel[3] > 0 and (pixel[0] != pixel[1] or pixel[1] != pixel[2])) colored = true;
        }
        try t.expect(colored);
    }
}

const Sink = struct {
    count: usize = 0,
    valid: bool = false,

    fn report(ctx: *anyopaque, allocator: std.mem.Allocator, batch: []f.MissingGlyph) void {
        defer f.MissingGlyph.deinitMany(allocator, batch);
        const self: *Sink = @ptrCast(@alignCast(ctx));
        self.count += batch.len;
        self.valid = batch.len == 1 and batch[0].font_class == .monospace and std.mem.eql(u8, batch[0].grapheme, "\u{10fffd}");
    }
};

test "Windows DirectWrite missing glyph ownership and sink removal" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.init("Consolas"));
    var sink = Sink{};
    api.setMissingGlyphSink(.{ .context = &sink, .report_fn = Sink.report });
    for (0..2) |_| {
        var line = try shape(api, id, "\u{10fffd}", 16);
        defer line.deinit(a);
        try t.expectEqual(0, (try oneGlyph(&line)).id.value);
        try t.expect(sink.valid and sink.count == 1);
        api.setMissingGlyphSink(null);
    }
}

const Reader = struct {
    api: p.PlatformTextSystem,
    id: f.FontId,
    failure: ?anyerror = null,
    bytes: ?[*]const u8 = null,

    fn start(self: *Reader) void {
        self.exercise() catch |err| {
            self.failure = err;
        };
    }

    fn exercise(self: *Reader) !void {
        var file = (try self.api.fontData(self.id)).?;
        defer file.deinit();
        self.bytes = file.data.ptr;
        for (0..8) |i| {
            var line = try shape(self.api, self.id, "a\tשלום😀", @floatFromInt(12 + i));
            defer line.deinit(a);
            try t.expect(line.width.value > 0);
            const key = params(self.id, (try self.api.glyphForChar(self.id, 'a')).?);
            var image = try self.api.rasterizeGlyph(a, key, try self.api.glyphRasterBounds(key));
            defer image.deinit(a);
            try t.expect(image.data.len > 0);
        }
    }
};

test "Windows DirectWrite concurrent stream cache publication, layout and analysis" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const id = try backend.fontId(.init("Consolas"));
    var readers: [4]Reader = undefined;
    var threads: [readers.len]std.Thread = undefined;
    {
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, &readers) |*thread, *reader| {
            reader.* = .{ .api = backend.platform(), .id = id };
            thread.* = try std.Thread.spawn(.{}, Reader.start, .{reader});
            started += 1;
        }
    }
    for (readers) |reader| {
        if (reader.failure) |err| return err;
        try t.expectEqual(readers[0].bytes.?, reader.bytes.?);
    }
    try t.expectEqual(1, backend.files.count());
}

test "Windows DirectWrite unpacked WOFF can be reopened after removing its input" {
    if (!windows) return error.SkipZigTest;
    // Build a WOFF 1.0 file with uncompressed tables from the small SFNT
    // fixture. The directory grows by four bytes per table plus 32 bytes.
    const count = comptime std.mem.readInt(u16, features[4..6], .big);
    const delta = 32 + 4 * count;
    var woff: [features.len + delta]u8 = @splat(0);
    @memcpy(woff[0..4], "wOFF");
    @memcpy(woff[4..8], features[0..4]);
    std.mem.writeInt(u32, woff[8..12], woff.len, .big);
    std.mem.writeInt(u16, woff[12..14], count, .big);
    std.mem.writeInt(u32, woff[16..20], features.len, .big);
    std.mem.writeInt(u16, woff[20..22], 1, .big);
    for (0..count) |i| {
        const src = features[12 + i * 16 ..][0..16];
        const dst = woff[44 + i * 20 ..][0..20];
        @memcpy(dst[0..4], src[0..4]);
        std.mem.writeInt(u32, dst[4..8], std.mem.readInt(u32, src[8..12], .big) + delta, .big);
        @memcpy(dst[8..12], src[12..16]);
        @memcpy(dst[12..16], src[12..16]);
        @memcpy(dst[16..20], src[4..8]);
    }
    @memcpy(woff[44 + count * 20 ..], features[12 + count * 16 ..]);
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    try backend.addFonts(&.{&woff});
    @memset(&woff, 0);
    const id = try backend.fontId(.init("GpuiTestFeatures"));
    var file = (try backend.fontData(id)).?;
    defer file.deinit();
    try t.expectEqualSlices(u8, features[0..4], file.data[0..4]);
    try t.expectEqual(features.len, file.data.len);
    try t.expect((try backend.glyphForChar(id, 'e')).?.value != 0);
}

test "Windows DirectWrite ligatures split at nonempty run boundaries" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{lilex});
    const id = try api.fontId(.init("Lilex"));
    const single = (try api.glyphForChar(id, '>')).?;
    var joined = try shape(api, id, ">>", 16);
    defer joined.deinit(a);
    const glyphs = joined.runs.items[0].glyphs.items();
    try t.expect(glyphs.len != 2 or !glyphs[0].id.eql(single) or !glyphs[1].id.eql(single));
    var split = try api.layoutLine(a, ">>", g.px(16), &.{ run(id, 1), run(id, 0), run(id, 1) });
    defer split.deinit(a);
    var count: usize = 0;
    for (split.runs.items) |*span| {
        for (span.glyphs.items()) |glyph| {
            try t.expectEqual(single, glyph.id);
            try t.expectEqual(count, glyph.index);
            count += 1;
        }
    }
    try t.expectEqual(2, count);
}

test "Windows DirectWrite Arabic mark offset follows the upstream renderer" {
    if (!windows) return error.SkipZigTest;
    var backend = try w.Backend.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.init("Times New Roman"));
    var base = try shape(api, id, "\u{621}", 16);
    defer base.deinit(a);
    const hamza = (try oneGlyph(&base)).id;
    var cluster = try shape(api, id, "\u{621}\u{654}", 16);
    defer cluster.deinit(a);
    var base_x: ?f32 = null;
    var mark_x: ?f32 = null;
    for (cluster.runs.items) |*span| {
        for (span.glyphs.items()) |glyph| {
            if (glyph.id.eql(hamza)) base_x = glyph.position.x.value else mark_x = glyph.position.x.value;
        }
    }
    // Upstream records this known discrepancy from ComputeGlyphOrigins.
    try t.expectApproxEqAbs(@as(f32, 4.375), mark_x.? - base_x.?, 0.1);
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var backend = try w.Backend.init(allocator, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ features, color });
    const id = try api.fontId(.{
        .family = "GpuiTestFeatures",
        .features = .disableLigatures(),
        .fallbacks = .fromFonts(&.{"GpuiTestColor"}),
    });
    var file = (try api.fontData(id)).?;
    defer file.deinit();
    var layout = try api.layoutLine(allocator, "g\ra", g.px(16), &.{run(id, 3)});
    defer layout.deinit(allocator);
    try t.expect(layout.width.value > 0);
    const custom = try api.fontId(.init("GpuiTestColor"));
    var key = params(custom, (try api.glyphForChar(custom, 'A')).?);
    key.is_emoji = true;
    var image = try api.rasterizeGlyph(allocator, key, try api.glyphRasterBounds(key));
    defer image.deinit(allocator);
}

test "Windows DirectWrite registry, segment and layer allocations unwind" {
    if (!windows) return error.SkipZigTest;
    try t.checkAllAllocationFailures(a, allocationCase, .{});
}
