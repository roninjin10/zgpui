//! Native regression tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/{text_system,open_type}.rs and cases from
//! crates/gpui_platform/tests/text_system.rs. GpuiTest*.ttf in fixtures/ are
//! unmodified Apache-2.0 fonts from crates/gpui/test_fonts at 8033604e6b36.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const Apple = @import("../apple_text.zig").AppleTextSystem;
const p = @import("../text_system/platform.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const cf = @import("native.zig");
const ot = @import("open_type.zig");
const raster = @import("raster.zig");
const px = g.px;
const font = f.font;
const color = @embedFile("../font/fixtures/GpuiTestColor.ttf");
const color_v1 = @embedFile("../font/fixtures/GpuiTestColorV1.ttf");
const lilex = @embedFile("../font/fixtures/lilex/Lilex-Regular.ttf");
const variable = @embedFile("fixtures/GpuiTestVariable.ttf");
const weight_axis = @embedFile("fixtures/GpuiTestWeightAxis.ttf");
const regular = @embedFile("fixtures/GpuiTestFallback-Regular.ttf");
const bold = @embedFile("fixtures/GpuiTestFallback-Bold.ttf");
const features = @embedFile("fixtures/GpuiTestFeatures.ttf");
const without_m = @embedFile("fixtures/GpuiTestWithoutM.ttf");
const format_13 = @embedFile("fixtures/GpuiTestFormat13.ttf");

fn run(id: f.FontId, len: usize) l.FontRun {
    return .{ .font_id = id, .len = len };
}

fn layout(api: p.PlatformTextSystem, id: f.FontId, bytes: []const u8, size: f32) !l.LineLayout {
    return api.layoutLine(a, bytes, px(size), &.{run(id, bytes.len)});
}

fn params(id: f.FontId, glyph: f.GlyphId, size: f32, scale: f32) f.RenderGlyphParams {
    return .{ .font_id = id, .glyph_id = glyph, .font_size = px(size), .scale_factor = scale };
}

fn expectClose(expected: f32, actual: f32) !void {
    try t.expectApproxEqAbs(expected, actual, 0.01);
}

test "Apple rejects missing or malformed traits" {
    const keys = [_]cf.Ref{ cf.kCTFontSymbolicTrait, cf.kCTFontWidthTrait, cf.kCTFontWeightTrait, cf.kCTFontSlantTrait };
    const zero = try cf.number(@as(i32, 0));
    defer cf.CFRelease(zero);
    const text = try cf.string("0");
    defer cf.CFRelease(text);
    const values: [4]cf.Ref = @splat(zero);
    const all = try cf.dictionary(&keys, &values);
    defer cf.CFRelease(all);
    try t.expect(ot.hasNumericTraits(all));
    for (0..4) |i| {
        var partial = keys;
        partial[i] = partial[3];
        const missing = try cf.dictionary(partial[0..3], values[0..3]);
        defer cf.CFRelease(missing);
        try t.expect(!ot.hasNumericTraits(missing));
        var bad = values;
        bad[i] = text;
        const malformed = try cf.dictionary(&keys, &bad);
        defer cf.CFRelease(malformed);
        try t.expect(!ot.hasNumericTraits(malformed));
    }
}

test "Apple generic families, system weights, style selection and errors" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    for ([_]p.GenericFontFamily{ .serif, .sans_serif, .monospace, .cursive, .fantasy }, [_][]const u8{ "Times New Roman", "Helvetica", "Menlo", "Snell Roundhand", "Papyrus" }) |family, expected| {
        try t.expectEqualStrings(expected, api.genericFontFamily(family).?);
    }
    try t.expectError(error.FontNotFound, api.fontId(font("GpuiNonexistentFamily-304817")));
    const system = try api.fontId(.{});
    const heavy = try api.fontId(.{ .weight = .BOLD });
    try t.expect(!system.eql(heavy));
    try t.expect(backend.state.fonts.items[heavy.value].properties.weight > backend.state.fonts.items[system.value].properties.weight);
    const normal = try api.fontId(font("Helvetica"));
    const italic = try api.fontId(font("Helvetica").italic());
    try t.expect(!normal.eql(italic));
    try t.expectEqual(f.TextRenderingMode.grayscale, api.recommendedRenderingMode(system, px(32)));
    try t.expectEqual(0, api.glyphDilationForColor(.black()));
    const level = api.glyphDilationForColor(.white());
    try t.expect(level == 0 or level == 4);
    try api.prewarmFonts(&.{ system, normal });
    try t.expectError(error.InvalidFontId, api.fontMetrics(.init(99999)));
    try t.expectError(error.InvalidGlyphId, api.advance(normal, .init(0xffff)));
    try t.expectError(error.InvalidCodepoint, api.glyphForChar(normal, 0xd800));
    try t.expectError(error.InvalidCodepoint, api.fallbackFont(normal, 0x110000, &.{}));
    try t.expect(try api.fontData(.init(99999)) == null);
    try t.expect(try api.fallbackFont(.init(99999), 'y', &.{}) == null);
}

test "Apple selects a system collection face and shares its mapping outside the copy budget" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(font("Helvetica").bold());
    var data = (try api.fontData(id)).?;
    defer data.deinit();
    var again = (try api.fontData(id)).?;
    defer again.deinit();
    if (data.mapping == null) {
        try t.expectEqual(0, data.index);
        try t.expectEqual(@as(u32, 0xb1b0afba), ot.checksum(data.data));
    } else {
        const dir = @import("../font/opentype.zig").Directory.init(data.data, data.index) orelse return error.InvalidFont;
        try t.expect(dir.table("name".*) != null);
    }
    try t.expectEqual(data.data.ptr, again.data.ptr);
    try t.expectEqual(64 * 1024 * 1024 - (if (data.mapping == null) data.data.len else 0), backend.remaining);
    var other = Apple.init(a, t.io);
    defer other.deinit();
    try other.addFonts(&.{data.data});
    const reopened = try other.fontId(font("Helvetica").bold());
    try t.expectEqualStrings(backend.state.fonts.items[id.value].name, other.state.fonts.items[reopened.value].name);
    other.remaining = 1;
    var oversize = (try other.fontData(reopened)).?;
    defer oversize.deinit();
    try t.expectEqual(1, other.serialized.count());
    var shared = (try other.fontData(reopened)).?;
    defer shared.deinit();
    try t.expectEqual(oversize.data.ptr, shared.data.ptr);
    try t.expectEqual(1, other.remaining);
}

test "Apple variable and named instances, outlines, metrics and clamped coordinates" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ variable, weight_axis });
    for ([_][]const u8{ "GpuiTestVariable", "GpuiTestWeightAxis" }, [_][3]f32{ .{ 400, 550, 700 }, .{ 100, 400, 900 } }, [_][3]f32{ .{ 100, 175, 250 }, .{ 40, 100, 250 } }) |family, weights, widths| {
        var previous: usize = 0;
        for (weights, widths) |weight, width| {
            const id = try api.fontId(.{ .family = family, .weight = .init(weight) });
            const metrics = try api.fontMetrics(id);
            try t.expectEqual(1000, metrics.units_per_em);
            try expectClose(800, metrics.ascent);
            try expectClose(-200, metrics.descent);
            const stem = (try api.glyphForChar(id, 'l')).?;
            const space = (try api.glyphForChar(id, ' ')).?;
            try expectClose(600, (try api.advance(id, stem)).width);
            try expectClose(600, (try api.advance(id, space)).width);
            const box = try api.typographicBounds(id, stem);
            try expectClose(width, @round(box.size.width));
            try expectClose(700, @round(box.size.height));
            try expectClose(0, (try api.typographicBounds(id, space)).size.width);
            var line = try layout(api, id, "l", 100);
            defer line.deinit(a);
            try t.expectEqual(id, line.runs.items[0].font_id);
            try expectClose(80, line.ascent.value);
            try expectClose(20, line.descent.value);
            const key = params(id, line.runs.items[0].glyphs.items()[0].id, 100, 1);
            var ink = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
            defer ink.deinit(a);
            var pixels: usize = 0;
            for (ink.data) |alpha| pixels += @intFromBool(alpha >= 128);
            try t.expect(pixels > previous);
            previous = pixels;
        }
    }
    const thin = try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .THIN });
    for ([_]f32{ 80, 90, 100 }) |weight| try t.expectEqual(thin, try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .init(weight) }));
    var primary = f.Font{ .family = "GpuiTestWeightAxis", .weight = .init(550) };
    const first = try api.fontId(primary);
    primary.features = .init(&.{.{ .tag = .expectValid("liga".*), .value = 0 }});
    const second = try api.fontId(primary);
    try t.expect(!first.eql(second));
    var line = try api.layoutLine(a, "ll", px(16), &.{ run(first, 1), run(second, 1) });
    defer line.deinit(a);
    try t.expectEqual(2, line.runs.items.len);
    try t.expectEqual(first, line.runs.items[0].font_id);
    try t.expectEqual(second, line.runs.items[1].font_id);
}

test "Apple inverted fvar bounds and nonfinite weight are ignored" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    var bytes = weight_axis.*;
    const start = std.mem.find(u8, &bytes, "wght").? + 4;
    std.mem.swap([4]u8, bytes[start..][0..4], bytes[start + 8 ..][0..4]);
    try api.addFonts(&.{&bytes});
    const id = try api.fontId(font("GpuiTestWeightAxis"));
    try t.expectEqual(id, try api.fontId(font("GpuiTestWeightAxis").bold()));
    const axis = ot.WeightAxis{ .min = 100, .max = 900, .current = 400 };
    try t.expect(axis.atWeight(.init(std.math.nan(f32))) == null);
    try t.expect(axis.atWeight(.init(std.math.inf(f32))) == null);
}

test "Apple OpenType default, on and off feature glyphs and positioning" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{features});
    const plain = try api.fontId(font("GpuiTestFeatures"));
    const tags = [_][]const u8{ "ccmp", "locl", "rlig", "rvrn", "calt", "clig", "liga", "rclt", "dlig", "smcp", "ss01", "salt", "swsh", "onum", "zero", "kern", "mark", "mkmk", "curs", "dist", "abvm", "blwm" };
    for (tags, 0..) |name, index| {
        const letter = [_]u8{'a' + @as(u8, @intCast(index))};
        const original = (try api.glyphForChar(plain, letter[0])).?;
        const optional = index >= 8 and index <= 14;
        const required = !optional and (index < 4 or index > 6);
        for ([_]?u32{ null, 0, 1 }) |value| {
            if (required and value == 0) continue;
            const id = if (value) |n| try api.fontId(.{ .family = "GpuiTestFeatures", .features = .init(&.{.{ .tag = try .parse(name), .value = n }}) }) else plain;
            var line = try layout(api, id, &letter, 16);
            defer line.deinit(a);
            try t.expectEqual(id, line.runs.items[0].font_id);
            const applied = !line.runs.items[0].glyphs.items()[0].id.eql(original) or @abs(line.width.value - 9.6) > 0.01;
            try t.expectEqual(if (value) |n| n == 1 else !optional, applied);
        }
    }
}

test "Apple app cascade exclusions, irregular coverage and system fallback" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, regular, bold, without_m, format_13 });
    const primary = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"GpuiTestFallback"}) });
    const normal = try api.fontId(font("GpuiTestFallback"));
    const heavy = try api.fontId(font("GpuiTestFallback").bold());
    try t.expect(!normal.eql(heavy));
    try t.expect(try api.glyphForChar(primary, 'y') == null);
    try t.expectEqual(normal, (try api.fallbackFont(primary, 'y', &.{})).?);
    try t.expectEqual(heavy, (try api.fallbackFont(primary, 'y', &.{normal})).?);
    try t.expectEqual(heavy, (try api.fallbackFont(primary, 'x', &.{})).?);
    var line = try layout(api, primary, "Ayx", 16);
    defer line.deinit(a);
    try t.expectEqual(3, line.runs.items.len);
    try t.expectEqual(normal, line.runs.items[1].font_id);
    try t.expectEqual(heavy, line.runs.items[2].font_id);
    try t.expectError(error.FontNotFound, api.fontId(font("GpuiTestWithoutM")));
    const special = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{ "GpuiTestWithoutM", "GpuiTestFormat13" }) });
    var mixed = try layout(api, special, "Ax\u{e000}", 16);
    defer mixed.deinit(a);
    try t.expectEqual(3, mixed.runs.items.len);
    try t.expectEqual(1024, (try api.fontMetrics(mixed.runs.items[1].font_id)).units_per_em);
    try t.expectEqual(2, mixed.runs.items[1].glyphs.items()[0].id.value);
    try t.expectEqualStrings("GpuiTestFormat13-Regular", backend.state.fonts.items[mixed.runs.items[2].font_id.value].name);
    const sys = (try api.fallbackFont(primary, '你', &.{})).?;
    try t.expect(try api.glyphForChar(sys, '你') != null);
    try t.expect(try api.fallbackFont(primary, 0x10ffff, &.{}) == null);
}

test "Apple invalidation is atomic, preserves existing IDs and takes ownership" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    var system = try @import("../text_system.zig").TextSystem.init(a, t.io, api);
    defer system.deinit();
    const family = font("GpuiTestFeatures");
    const before = try system.resolveFont(family);
    try t.expectError(error.FontNotFound, api.fontId(family));
    try t.expectError(error.InvalidFontData, system.addFonts(&.{ features, "bogus font" }));
    try t.expectEqual(0, system.fontGeneration());
    try t.expectError(error.FontNotFound, api.fontId(family));
    try t.expectError(error.InvalidFontData, api.addFonts(&.{""}));
    var scratch = features.*;
    try system.addFonts(&.{ &scratch, color });
    @memset(&scratch, 0);
    try t.expectEqual(1, system.fontGeneration());
    try t.expect(!before.eql(try system.resolveFont(family)));
    const base = try api.fontId(font("GpuiTestColor"));
    var name = "GpuiTestFallback".*;
    const desc = f.Font{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{&name}) };
    const first = try api.fontId(desc);
    const glyph = (try api.glyphForChar(first, 'A')).?;
    @memset(&name, 'z');
    const request = f.Font{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"GpuiTestFallback"}) };
    try t.expectEqual(first, try api.fontId(request));
    try system.addFonts(&.{ regular, bold, regular, bold });
    const next = try api.fontId(request);
    try t.expect(!first.eql(next));
    try t.expectEqual(base, try api.fontId(font("GpuiTestColor")));
    try t.expectEqual(glyph, (try api.glyphForChar(first, 'A')).?);
    const normal = try api.fontId(font("GpuiTestFallback"));
    var line = try layout(api, next, "y", 12);
    defer line.deinit(a);
    try t.expectEqual(normal, line.runs.items[0].font_id);
    const names = try api.allFontNames(a);
    defer p.freeFontNames(a, names);
    var matches: usize = 0;
    for (names) |value| matches += @intFromBool(std.mem.eql(u8, value, "GpuiTestFallback"));
    try t.expectEqual(1, matches);
    try t.expect(names.len > 10);
    var isolated = Apple.init(a, t.io);
    defer isolated.deinit();
    try t.expectError(error.FontNotFound, isolated.fontId(font("GpuiTestFallback")));
}

test "Apple exact SF size, BOM indices and empty or malformed runs" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(.{});
    const bytes = "Hamburgefonstiv 0123 Wafer";
    const bom = "\u{feff}";
    for ([_]f32{ 11, 17, 22 }) |size| {
        const exact = cf.CTFontCreateCopyWithAttributes(backend.state.fonts.items[id.value].native, size, null, null).?;
        defer cf.CFRelease(exact);
        const string = try cf.string(bytes);
        defer cf.CFRelease(string);
        const attr = cf.CFAttributedStringCreateMutable(null, 0).?;
        defer cf.CFRelease(attr);
        cf.CFAttributedStringReplaceString(attr, .{}, string);
        cf.CFAttributedStringSetAttribute(attr, .init(0, bytes.len), cf.kCTFontAttributeName, exact);
        const native = cf.CTLineCreateWithAttributedString(attr).?;
        defer cf.CFRelease(native);
        const width: f32 = @floatCast(cf.lineWidth(native));
        var plain = try layout(api, id, bytes, size);
        defer plain.deinit(a);
        var marked = try api.layoutLine(a, bom ++ bytes, px(size), &.{ run(id, 3), run(id, 0), run(id, bytes.len) });
        defer marked.deinit(a);
        try t.expectEqual(width, plain.width.value);
        try t.expectEqual(width, marked.width.value);
        try t.expectEqual(3, marked.runs.items[0].glyphs.items()[0].index);
    }
    var only = try layout(api, id, bom, 16);
    defer only.deinit(a);
    try t.expectEqual(0, only.runs.items.len);
    try expectClose(0, only.width.value);
    var interior = try layout(api, id, "a" ++ bom ++ "b", 16);
    defer interior.deinit(a);
    try t.expectEqual(2, interior.runs.items[0].glyphs.items().len);
    try t.expectEqual(4, interior.runs.items[0].glyphs.items()[1].index);
    var empty = try layout(api, id, "", 16);
    defer empty.deinit(a);
    try t.expect(empty.ascent.value > 0 and empty.runs.items.len == 0);
    var none = try api.layoutLine(a, "", px(16), &.{});
    defer none.deinit(a);
    try t.expectEqual(0, none.runs.items.len);
    try t.expectError(error.InvalidUtf8, layout(api, id, "\xff", 16));
    try t.expectError(error.InvalidFontRun, api.layoutLine(a, "é", px(16), &.{run(id, 1)}));
    try t.expectError(error.InvalidFontRun, api.layoutLine(a, "x", px(16), &.{run(id, 2)}));
    try t.expectError(error.InvalidFontSize, layout(api, id, "a", std.math.nan(f32)));
}

test "Apple ligatures break across identical and shared fallback fonts, skipping zero length spans" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ lilex, color, variable });
    const id = try api.fontId(font("Lilex"));
    const single = (try api.glyphForChar(id, '>')).?;
    const first = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"Lilex"}) });
    const second = try api.fontId(.{ .family = "GpuiTestVariable", .fallbacks = .fromFonts(&.{"Lilex"}) });
    const different = try api.fontId(.{ .family = "Lilex", .fallbacks = .fromFonts(&.{}) });
    try t.expect(!different.eql(id));
    for ([_]f.FontId{ id, first }) |source| {
        var joined = try layout(api, source, ">>", 16);
        defer joined.deinit(a);
        const glyphs = joined.runs.items[0].glyphs.items();
        try t.expect(glyphs.len != 2 or !glyphs[0].id.eql(single) or !glyphs[1].id.eql(single));
    }
    for ([_][2]f.FontId{ .{ id, id }, .{ id, different }, .{ first, second } }) |pair| {
        var split = try api.layoutLine(a, ">>", px(16), &.{ run(pair[0], 1), run(first, 0), run(pair[1], 1) });
        defer split.deinit(a);
        var n: usize = 0;
        for (split.runs.items) |span| for (span.glyphs.items()) |glyph| {
            try t.expectEqual(single, glyph.id);
            try t.expectEqual(n, glyph.index);
            n += 1;
        };
        try t.expectEqual(2, n);
    }
}

test "Apple four-space tabs, initial face and bounded shared sized fonts" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const h = try api.fontId(font("Helvetica"));
    const m = try api.fontId(font("Menlo"));
    for ([_]f.FontId{ h, m }, [_]f.FontId{ m, h }) |id, other| {
        for ([_]f32{ 12, 24 }) |size| {
            var space = try layout(api, id, " ", size);
            defer space.deinit(a);
            const key = raster.Key.init(id, px(size));
            const first = backend.tabs.get(key).?;
            const sized = backend.sized.fonts.get(key).?;
            var line = try api.layoutLine(a, " \t\t", px(size), &.{ run(id, 1), run(other, 2) });
            defer line.deinit(a);
            try expectClose(space.width.value * 8, line.width.value);
            try t.expectEqual(first, backend.tabs.get(key).?);
            try t.expectEqual(sized, backend.sized.fonts.get(key).?);
            try t.expect(backend.sized.fonts.contains(.init(other, px(std.math.nextAfter(f32, size, std.math.inf(f32))))));
        }
    }
    try t.expectEqual(4, backend.tabs.count());
    const glyph = (try api.glyphForChar(h, 'o')).?;
    const key = params(h, glyph, 30, 2);
    const bounds = try api.glyphRasterBounds(key);
    const sized_key = raster.Key.init(h, key.font_size);
    const cached = backend.sized.fonts.get(sized_key).?;
    var initial = try api.rasterizeGlyph(a, key, bounds);
    defer initial.deinit(a);
    try t.expectEqual(cached, backend.sized.fonts.get(sized_key).?);
    for (0..raster.max_sized_fonts + 10) |i| {
        var line = try layout(api, h, "a", 10 + @as(f32, @floatFromInt(i)) / 64);
        line.deinit(a);
    }
    try t.expect(backend.sized.fonts.count() <= raster.max_sized_fonts);
    try t.expect(!backend.sized.fonts.contains(sized_key));
    var later = try api.rasterizeGlyph(a, key, bounds);
    defer later.deinit(a);
    try t.expect(backend.sized.fonts.contains(sized_key));
    try t.expectEqualSlices(u8, initial.data, later.data);
}

test "Apple bounds cache agrees with native measurements across collisions and evictions" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    try backend.addFonts(&.{lilex});
    const api = backend.platform();
    const faces = [_]f.FontId{ try api.fontId(font("Lilex")), try api.fontId(font("Helvetica")) };
    var prng = std.Random.DefaultPrng.init(0x874982e2);
    const rng = prng.random();
    for (0..2048) |i| {
        const face = faces[rng.int(u1)];
        const size: f32 = 9 + @as(f32, @floatFromInt(rng.int(u9))) / 16;
        const scale = ([_]f32{ 1, 1.5, 2, 3 })[rng.int(u2)];
        const glyph = (try api.glyphForChar(face, '!' + @as(u21, rng.int(u6)))).?;
        var key = params(face, glyph, size, scale);
        const measured = try api.glyphRasterBounds(key);
        // A numeric hit may outlive its sized font. Construct the oracle
        // from the registered face without consulting either cache.
        const native = cf.CTFontCreateCopyWithAttributes((try backend.state.get(face)).native, size, null, null).?;
        defer cf.CFRelease(native);
        const expected = try raster.bounds(native, key);
        try t.expectEqualDeep(expected, measured);
        key.dilation = @truncate(i);
        key.subpixel_variant.x = @intCast(i % 4);
        key.is_emoji = i % 2 != 0;
        try t.expectEqualDeep(expected, try api.glyphRasterBounds(key));
        if (face.value == faces[0].value) {
            key.glyph_id.value += 512;
            try t.expectEqualDeep(try raster.bounds(native, key), try api.glyphRasterBounds(key));
            key.glyph_id = glyph;
            try t.expectEqualDeep(expected, try api.glyphRasterBounds(key));
        }
    }
    try t.expect(backend.sized.measurements != null);
}

test "Apple round glyphs match padded reference rasters at multiple optical sizes" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    for ([_]f.FontWeight{ .NORMAL, .BOLD }, [_]u21{ 'o', '0' }) |weight, letter| {
        const id = try api.fontId(.{ .weight = weight });
        const glyph = (try api.glyphForChar(id, letter)).?;
        for ([_]f32{ 16, 30, 48, 128, 96 }, [_]f32{ 1, 2, 2, 2, 3 }) |size, scale| {
            const key = params(id, glyph, size, scale);
            const box = try api.glyphRasterBounds(key);
            var small = try api.rasterizeGlyph(a, key, box);
            defer small.deinit(a);
            const margin = 16;
            var wide = try api.rasterizeGlyph(a, key, box.dilate(.init(margin)));
            defer wide.deinit(a);
            const w: usize = @intCast(small.size.width.value);
            const padded: usize = @intCast(wide.size.width.value);
            const expected = try a.alloc(u8, wide.data.len);
            defer a.free(expected);
            @memset(expected, 0);
            for (0..@intCast(small.size.height.value)) |row| {
                const offset = (row + margin) * padded + margin;
                @memcpy(expected[offset..][0..w], small.data[row * w ..][0..w]);
            }
            try t.expect(std.mem.findScalar(u8, small.data, 255) != null);
            try t.expectEqualSlices(u8, expected, wide.data);
        }
    }
}

test "Apple grayscale masks, subpixel padding, dilation and invalid raster parameters" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(font("Helvetica"));
    var key = params(id, (try api.glyphForChar(id, 'j')).?, 32, 1.5);
    const box = try api.glyphRasterBounds(key);
    try t.expectError(error.EmptyGlyphBounds, api.rasterizeGlyph(a, key, .{}));
    key.subpixel_variant = .{ .x = 3, .y = 1 };
    key.dilation = 3;
    var mask = try api.rasterizeGlyph(a, key, box);
    defer mask.deinit(a);
    try t.expectEqual(box.size.width.value + 1, mask.size.width.value);
    try t.expectEqual(box.size.height.value + 1, mask.size.height.value);
    try t.expectEqual(mask.data.len, @as(usize, @intCast(mask.size.width.value * mask.size.height.value)));
    try t.expect(std.mem.findScalar(u8, mask.data, 255) != null);
    key.dilation = 0;
    key.is_emoji = true;
    var black = try api.rasterizeGlyph(a, key, box);
    defer black.deinit(a);
    try t.expectEqual(mask.data.len * 4, black.data.len);
    for (std.mem.bytesAsSlice([4]u8, black.data)) |pixel| try t.expectEqual(0, pixel[0] | pixel[1] | pixel[2]);
    key.scale_factor = 0;
    try t.expectError(error.InvalidScaleFactor, api.glyphRasterBounds(key));
    key.scale_factor = std.math.inf(f32);
    try t.expectError(error.InvalidScaleFactor, api.rasterizeGlyph(a, key, box));
    key.scale_factor = 1;
    key.glyph_id = .init(0x10000);
    try t.expectError(error.InvalidGlyphId, api.glyphRasterBounds(key));
}

// Some Core Text releases draw the monochrome outline of a COLR v1
// glyph. Load and draw the fixture independently of the GPUI font cache,
// shaping, bounds and pixel conversion so this follows the host renderer.
fn nativeFixtureIsRed(bytes: []const u8) !bool {
    const data = cf.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer cf.CFRelease(data);
    const faces = cf.CTFontManagerCreateFontDescriptorsFromData(data) orelse return error.InvalidFont;
    defer cf.CFRelease(faces);
    try t.expectEqual(1, cf.CFArrayGetCount(faces));
    const face = cf.CTFontCreateWithFontDescriptor(cf.CFArrayGetValueAtIndex(faces, 0).?, 32, null) orelse return error.InvalidFont;
    defer cf.CFRelease(face);
    var glyph: [1]u16 = undefined;
    try t.expect(cf.CTFontGetGlyphsForCharacters(face, &.{'A'}, &glyph, 1));
    var rgba: [128 * 128][4]u8 = @splat(@splat(0));
    {
        const space = cf.CGColorSpaceCreateDeviceRGB() orelse return error.OutOfMemory;
        defer cf.CGColorSpaceRelease(space);
        const ctx = cf.CGBitmapContextCreate(&rgba, 128, 128, 8, 128 * 4, space, 1) orelse return error.BitmapContextFailed;
        defer cf.CGContextRelease(ctx);
        cf.CGContextScaleCTM(ctx, 2, 2);
        cf.CGContextSetGrayFillColor(ctx, 0, 1);
        cf.CTFontDrawGlyphs(face, &glyph, &.{.{ .x = 8, .y = 16 }}, 1, ctx);
    }
    var visible = false;
    for (&rgba) |pixel| {
        if (pixel[3] == 0) continue;
        visible = true;
        if (pixel[0] > pixel[2]) return true;
    }
    try t.expect(visible);
    return false;
}

test "Apple per-glyph COLR and system emoji produce straight-alpha BGRA" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, color_v1 });
    for ([_][]const u8{ "GpuiTestColor", "GpuiTestColorV1", "Helvetica" }, 0..) |family, i| {
        const id = try api.fontId(font(family));
        var line = try layout(api, id, if (i == 2) "😀" else "Am", 32);
        defer line.deinit(a);
        const span = line.runs.items[0];
        const glyph = span.glyphs.items()[0];
        try t.expect(glyph.is_emoji);
        if (i != 2) {
            try t.expect(!span.glyphs.items()[1].is_emoji);
        } else {
            try t.expect(!id.eql(span.font_id));
            try t.expectEqual(glyph.id, (try api.glyphForChar(span.font_id, '😀')).?);
        }
        var key = params(span.font_id, glyph.id, 32, 2);
        key.is_emoji = true;
        var bitmap = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
        defer bitmap.deinit(a);
        try t.expectEqual(bitmap.data.len, @as(usize, @intCast(bitmap.size.width.value * bitmap.size.height.value * 4)));
        var visible = false;
        var colorful = false;
        for (std.mem.bytesAsSlice([4]u8, bitmap.data)) |pixel| {
            if (pixel[3] == 0) continue;
            visible = true;
            if (pixel[2] > pixel[0]) {
                colorful = true;
                if (i < 2) try t.expectEqualSlices(u8, &.{ 0, 0, 255 }, pixel[0..3]);
            } else if (i < 2) try t.expectEqual(0, pixel[0] | pixel[1] | pixel[2]);
        }
        try t.expect(visible);
        const expected_color = if (i == 2) true else try nativeFixtureIsRed(if (i == 0) color else color_v1);
        try t.expectEqual(expected_color, colorful);
    }
}

test "Apple mixed direction, astral offsets, marks and multilingual fallback" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(font("Helvetica"));
    const text = "A😀éאבגZ";
    var bidi = try layout(api, id, text, 18);
    defer bidi.deinit(a);
    const expected = [_]usize{ 0, 1, 5, 11, 9, 7, 13 };
    var n: usize = 0;
    var x: f32 = 0;
    for (bidi.runs.items) |span| for (span.glyphs.items()) |glyph| {
        try t.expect(n < expected.len);
        try t.expectEqual(expected[n], glyph.index);
        try t.expect(glyph.position.x.value >= x);
        x = glyph.position.x.value;
        n += 1;
    };
    try t.expectEqual(expected.len, n);
    const metrics = try api.fontMetrics(id);
    for ([_][]const u8{ "abc العربية हिन्दी 中文 한국어 ภาษาไทย 東京 🙂", "a\u{1c}b\u{2029}c", "א\u{1c}אa", "v\u{304}v", "👩‍👩‍👧‍👧" }) |bytes| {
        var line = try layout(api, id, bytes, 16);
        defer line.deinit(a);
        try t.expect(line.width.value > 0);
        try expectClose(metrics.ascentPx(px(16)).value, line.ascent.value);
        try expectClose(-metrics.descentPx(px(16)).value, line.descent.value);
        try t.expectEqual(bytes.len, line.len);
        for (line.runs.items) |span| {
            try t.expect(span.glyphs.items().len != 0);
            for (span.glyphs.items()) |glyph| {
                try t.expect(glyph.index < bytes.len and bytes[glyph.index] & 0xc0 != 0x80);
                try t.expect(std.math.isFinite(glyph.position.x.value) and std.math.isFinite(glyph.position.y.value));
            }
        }
    }
}

test "Apple randomized split runs retain valid byte offsets through reorder and long lines" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const ids = [_]f.FontId{ try api.fontId(.{}), try api.fontId(font("Menlo")) };
    var prng = std.Random.DefaultPrng.init(0x8033604e6b36);
    const random = prng.random();
    const samples = [_][]const u8{ "a", "fi", "𐐀", "ب", "\u{304}", "\u{feff}", "é", "3", "ש", "เ", "\t", "\u{2028}", "京", "😇", "日本", "क", " " };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    var runs: std.ArrayList(l.FontRun) = .empty;
    defer runs.deinit(a);
    for (0..48) |iteration| {
        text.clearRetainingCapacity();
        runs.clearRetainingCapacity();
        const total = if (iteration == 0) 8237 else random.intRangeLessThan(usize, 1, 65);
        for (0..total) |_| {
            const sample = if (iteration == 0) "é" else samples[random.uintLessThan(usize, samples.len)];
            try text.appendSlice(a, sample);
            if (runs.items.len != 0 and (iteration == 0 or random.boolean())) {
                runs.items[runs.items.len - 1].len += sample.len;
            } else try runs.append(a, run(ids[random.uintLessThan(usize, 2)], sample.len));
        }
        var line = try api.layoutLine(a, text.items, px(17), runs.items);
        defer line.deinit(a);
        try t.expectEqual(text.items.len, line.len);
        try t.expect(std.math.isFinite(line.width.value));
        var count: usize = 0;
        for (line.runs.items) |span| for (span.glyphs.items()) |glyph| {
            try t.expect(glyph.index < text.items.len and text.items[glyph.index] & 0xc0 != 0x80);
            if (iteration == 0) try t.expectEqual(count * 2, glyph.index);
            count += 1;
        };
        if (iteration == 0) try t.expectEqual(8237, count);
    }
}

test "Apple missing glyph sink owns whole graphemes classified by the source font" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    var system = try @import("../text_system.zig").TextSystem.init(a, t.io, api);
    defer system.deinit();
    try system.addFonts(&.{lilex});
    var receiver = system.takeMissingGlyphReceiver().?;
    defer receiver.deinit();
    system.enableMissingGlyphReporting();
    const uncovered = "\u{10ffff}\u{301}";
    const bytes = "a" ++ uncovered ++ "b";
    for ([_][]const u8{ "Helvetica", "Lilex" }, [_]f.FallbackFontClass{ .proportional, .monospace }) |family, class| {
        const id = try api.fontId(font(family));
        var line = try layout(api, id, bytes, 16);
        defer line.deinit(a);
        const batch = try receiver.tryRecv() orelse return error.MissingReport;
        defer receiver.freeBatch(batch);
        try t.expectEqual(1, batch.len);
        try t.expectEqualStrings(uncovered, batch[0].grapheme);
        try t.expectEqual(class, batch[0].font_class);
    }
    system.disableMissingGlyphReporting();
    var line = try layout(api, try api.fontId(.{}), bytes, 16);
    defer line.deinit(a);
    try t.expect(try receiver.tryRecv() == null);
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var backend = Apple.init(allocator, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ weight_axis, color, regular });
    const id = try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .init(555), .features = .disableLigatures(), .fallbacks = .fromFonts(&.{ "GpuiTestColor", "GpuiTestFallback" }) });
    const fallback = try api.fallbackFont(id, 'A', &.{}) orelse return error.MissingFallback;
    var line = try api.layoutLine(allocator, "lA", px(16), &.{ run(id, 1), run(id, 1) });
    defer line.deinit(allocator);
    const glyph = (try api.glyphForChar(fallback, 'A')).?;
    var key = params(fallback, glyph, 24, 1);
    key.is_emoji = true;
    var image = try api.rasterizeGlyph(allocator, key, try api.glyphRasterBounds(key));
    defer image.deinit(allocator);
    var file = (try api.fontData(id)).?;
    defer file.deinit();
}

test "Apple injected allocation failures release font state, cascades, layouts, bitmaps and SFNT data" {
    try t.checkAllAllocationFailures(a, allocationExercise, .{});
}

test "Apple UI uses font-kit weights and keeps distinct installed faces selectable" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const normal = try api.fontId(.{});
    const heavy = try api.fontId(.{ .weight = .BOLD });
    try t.expect(!normal.eql(heavy));

    // Request each non-italic face at its actual matching weight. SF may
    // expose many named instances even though its weight axis has native
    // coordinates, so GPUI must keep their underlying faces distinct.
    var count: usize = 0;
    var medium: ?f.FontId = null;
    for (backend.state.fonts.items, 0..) |face, i| {
        const props = face.properties;
        if (props.style != .normal or props.width != 0) continue;
        const id = try api.fontId(.{ .weight = .init(props.weight) });
        try t.expect(face.axis == null);
        try t.expectEqual(f.FontId.init(i), id);
        count += 1;
        if (std.mem.eql(u8, face.name, ".SFNS-Medium")) medium = id;
    }
    try t.expect(count >= 2);
    if (medium) |id| {
        // On macOS the named Medium face has trait 0.23. In the pinned
        // font-kit table it maps to 530, while 500 still selects Regular.
        try t.expectEqual(@as(f32, 530), backend.state.fonts.items[id.value].properties.weight);
        try t.expectEqual(normal, try api.fontId(.{ .weight = .MEDIUM }));
        try t.expectEqual(id, try api.fontId(.{ .weight = .init(500.25) }));
    }
}

test "Apple font collection retains every face and exports individual members" {
    // A version 1 TTC with two independent SFNT directories. Change the
    // fixture's table offsets from face-relative to collection-relative.
    var collection: [20 + regular.len + bold.len]u8 = undefined;
    @memcpy(collection[0..12], "ttcf\x00\x01\x00\x00\x00\x00\x00\x02");
    var start: usize = 20;
    for ([_][]const u8{ regular, bold }, 0..) |bytes, i| {
        std.mem.writeInt(u32, collection[12 + 4 * i ..][0..4], @intCast(start), .big);
        const face = collection[start..][0..bytes.len];
        @memcpy(face, bytes);
        const count = std.mem.readInt(u16, face[4..6], .big);
        for (0..count) |index| {
            const field = face[20 + 16 * index ..][0..4];
            std.mem.writeInt(u32, field, std.mem.readInt(u32, field, .big) + @as(u32, @intCast(start)), .big);
        }
        start += bytes.len;
    }
    var data = block: {
        var backend = Apple.init(a, t.io);
        defer backend.deinit();
        try backend.addFonts(&.{&collection});
        @memset(&collection, 0);
        const r = try backend.fontId(font("GpuiTestFallback"));
        const b = try backend.fontId(font("GpuiTestFallback").bold());
        try t.expect(!r.eql(b));
        try t.expect(try backend.glyphForChar(r, 'x') == null);
        try t.expect(try backend.glyphForChar(b, 'x') != null);
        break :block (try backend.fontData(b)).?;
    };
    defer data.deinit();
    try t.expectEqual(0, data.index);
    try t.expectEqual(0xb1b0afba, ot.checksum(data.data));
    var reopened = Apple.init(a, t.io);
    defer reopened.deinit();
    try reopened.addFonts(&.{data.data});
    const id = try reopened.fontId(font("GpuiTestFallback"));
    try t.expect(try reopened.glyphForChar(id, 'x') != null);
}

const Worker = struct {
    api: p.PlatformTextSystem,
    id: f.FontId,
    index: usize,
    failure: ?anyerror = null,
    bytes: ?[*]const u8 = null,

    fn start(self: *Worker) void {
        self.exercise() catch |err| {
            self.failure = err;
        };
    }

    fn exercise(self: *Worker) !void {
        var file = (try self.api.fontData(self.id)).?;
        defer file.deinit();
        self.bytes = file.data.ptr;
        const glyph = (try self.api.glyphForChar(self.id, 'm')).?;
        for (0..96) |i| {
            const size = 12 + @as(f32, @floatFromInt(i * 4 + self.index)) / 32;
            const key = params(self.id, glyph, size, 2);
            const bounds = try self.api.glyphRasterBounds(key);
            try t.expectEqualDeep(bounds, try self.api.glyphRasterBounds(key));
            if (self.index & 1 == 0) {
                var line = try layout(self.api, self.id, "a\tשלוםb", size);
                defer line.deinit(a);
                try t.expect(line.width.value > 0);
            } else {
                const same = try self.api.fontId(font("Lilex"));
                try t.expectEqual(self.id, same);
            }
            var bitmap = try self.api.rasterizeGlyph(a, key, bounds);
            defer bitmap.deinit(a);
            try t.expect(std.mem.findScalar(u8, bitmap.data, 255) != null);
        }
    }
};

test "Apple concurrent serialization, fallback layout, cache eviction and drawing" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    try backend.addFonts(&.{lilex});
    const id = try backend.fontId(font("Lilex"));
    var workers: [4]Worker = undefined;
    var threads: [workers.len]std.Thread = undefined;
    {
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, &workers, 0..) |*thread, *worker, i| {
            worker.* = .{ .api = backend.platform(), .id = id, .index = i };
            thread.* = try std.Thread.spawn(.{}, Worker.start, .{worker});
            started += 1;
        }
    }
    for (workers) |worker| if (worker.failure) |err| return err;
    const file = backend.serialized.get(id).?.retained;
    for (workers) |worker| try t.expectEqual(file.data.ptr, worker.bytes.?);
    try t.expectEqual(64 * 1024 * 1024 - file.data.len, backend.remaining);
    try t.expect(backend.sized.fonts.count() <= raster.max_sized_fonts);
}

test "Apple ordered cascades prefer closest app weight and honor system families" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ variable, regular, bold, color });
    const r = try api.fontId(font("GpuiTestFallback"));
    const b = try api.fontId(font("GpuiTestFallback").bold());
    for ([_]f.FontWeight{ .NORMAL, .BOLD }, [_]f.FontId{ r, b }) |weight, expected| {
        const id = try api.fontId(.{ .family = "GpuiTestVariable", .weight = weight, .fallbacks = .fromFonts(&.{"GpuiTestFallback"}) });
        var line = try layout(api, id, "by", 16);
        defer line.deinit(a);
        try t.expectEqual(id, line.runs.items[0].font_id);
        try t.expectEqual(expected, line.runs.items[1].font_id);
        try t.expectEqual((try api.glyphForChar(expected, 'y')).?, line.runs.items[1].glyphs.items()[0].id);
    }
    const primary = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"Menlo"}) });
    const menlo = try api.fontId(font("Menlo"));
    try t.expectEqual(menlo, (try api.fallbackFont(primary, 'j', &.{})).?);
    var line = try layout(api, primary, "Aj", 16);
    defer line.deinit(a);
    try t.expectEqual(menlo, line.runs.items[1].font_id);
    try expectClose(12.8, line.ascent.value);
    try expectClose(3.2, line.descent.value);
}

test "Apple RTL words keep visual order through changes of script and face" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(font("Helvetica"));
    for ([_][]const u8{ "אבأ", "אבأגד 13", "ab אבأגד" }, [_][]const usize{ &.{ 4, 2, 0 }, &.{ 11, 12, 10, 8, 6, 4, 2, 0 }, &.{ 0, 1, 2, 11, 9, 7, 5, 3 } }) |text, expected| {
        var line = try layout(api, id, text, 16);
        defer line.deinit(a);
        var previous: ?usize = null;
        var x: f32 = 0;
        var n: usize = 0;
        for (line.runs.items) |span| for (span.glyphs.items()) |glyph| {
            try t.expect(glyph.id.value != 0);
            if (previous == glyph.index) continue;
            try t.expect(n < expected.len);
            try t.expectEqual(expected[n], glyph.index);
            try t.expect(glyph.position.x.value >= x);
            previous = glyph.index;
            x = glyph.position.x.value;
            n += 1;
        };
        try t.expectEqual(expected.len, n);
    }
}

// Missing-glyph reporting always shapes the original, unmodified Unicode.
fn compareComposition(api: p.PlatformTextSystem, system: *@import("../text_system.zig").TextSystem, text: []const u8, runs: []const l.FontRun, size: f32) !void {
    var shaped = try api.layoutLine(a, text, px(size), runs);
    defer shaped.deinit(a);
    system.enableMissingGlyphReporting();
    defer system.disableMissingGlyphReporting();
    var original = try api.layoutLine(a, text, px(size), runs);
    defer original.deinit(a);
    try t.expectEqual(original.len, shaped.len);
    try t.expectEqual(original.width, shaped.width);
    try t.expectEqual(original.ascent, shaped.ascent);
    try t.expectEqual(original.descent, shaped.descent);
    try t.expectEqual(original.runs.items.len, shaped.runs.items.len);
    for (original.runs.items, shaped.runs.items) |*expected, *actual| {
        try t.expectEqual(expected.font_id, actual.font_id);
        try t.expectEqual(expected.glyphs.order, actual.glyphs.order);
        try t.expectEqual(expected.glyphs.x_ordered, actual.glyphs.x_ordered);
        try t.expectEqualSlices(l.ShapedGlyph, expected.glyphs.items(), actual.glyphs.items());
    }
    for ([_]f32{ 7, 93.5, 377 }) |width| {
        var expected = try original.wrapped(a, text, px(width), null);
        defer expected.deinit(a);
        var actual = try shaped.wrapped(a, text, px(width), null);
        defer actual.deinit(a);
        try t.expectEqualSlices(l.WrapBoundary, expected.wrapBoundaries(), actual.wrapBoundaries());
    }
}

test "Apple canonical composition agrees with original Core Text glyphs, positioning, fallback runs and wraps" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    var system = try @import("../text_system.zig").TextSystem.init(a, t.io, api);
    defer system.deinit();
    try system.addFonts(&.{lilex});
    const mono = try api.fontId(font("Menlo"));
    const proportional = try api.fontId(font("Helvetica"));
    const custom = try api.fontId(font("Lilex"));
    try t.expect(!(try backend.state.get(custom)).compose_latin);
    const words = "fi fl ffi AV To! E\u{301}te\u{301} n\u{303} a\u{308} C\u{327}u\u{300} ";
    const group = words ++ words ++ words ++ words;
    const text = group ++ group ++ group ++ group;
    for ([_]f.FontId{ mono, proportional, custom }) |id| {
        for ([_]f32{ 12, 17.25 }) |size| try compareComposition(api, &system, text, &.{run(id, text.len)}, size);
    }
    for ([_][]const u8{
        text ++ " e\u{301}\u{327}",
        text ++ " v\u{304}x\u{301}",
        text ++ " مرحبا 👩‍💻 🇫🇷",
        text ++ "\t漢字",
    }) |mixed| try compareComposition(api, &system, mixed, &.{run(mono, mixed.len)}, 15);
    const split = std.mem.findScalar(u8, text, 0xcc).?;
    try compareComposition(api, &system, text, &.{ run(mono, split), run(proportional, text.len - split) }, 14);
}

test "Apple combining marks sit above their base and raised accents have negative y" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{lilex});
    const id = try api.fontId(font("Lilex"));
    var line = try layout(api, id, "v\u{304}vX\u{301}", 16);
    defer line.deinit(a);
    try t.expectEqual(1, line.runs.items.len);
    const glyphs = line.runs.items[0].glyphs.items();
    try t.expectEqual(5, glyphs.len);
    try t.expect(glyphs[0].position.x.value < glyphs[1].position.x.value);
    try t.expect(glyphs[1].position.x.value < glyphs[2].position.x.value);
    try expectClose(0, glyphs[3].position.y.value);
    try t.expect(glyphs[4].position.y.value < 0);
}

test "Apple fixed Latin matches complete Core Text on varied cold paragraphs, mapping and line breaks" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    var system = try @import("../text_system.zig").TextSystem.init(a, t.io, api);
    defer system.deinit();
    const mono = try api.fontId(font("Menlo"));
    const other = try api.fontId(font("Helvetica"));
    const custom = try api.fontId(.{ .family = "Menlo", .features = f.FontFeatures.disableLigatures() });
    const cascade = try api.fontId(.{ .family = "Menlo", .fallbacks = .fromFonts(&.{"Helvetica"}) });
    for ([_]f.FontId{ other, custom, cascade }) |id| try t.expect((try backend.state.get(id)).fixed_latin == null);
    var rng = std.Random.DefaultPrng.init(0x7c4c_02ae);
    const random = rng.random();
    const words = [_][]const u8{
        "Zircon ",
        "n\u{303}andú ",
        "Ye\u{301}ti ",
        "a\u{308}pa ",
        "To! ",
        "C\u{327} ",
        "A.V. ",
        "  ",
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    for (0..4) |mode| {
        bytes.clearRetainingCapacity();
        for (0..640) |_| {
            const word = words[random.uintLessThan(usize, words.len)];
            switch (mode) {
                0 => try bytes.append(a, random.intRangeAtMost(u8, 0x20, 0x7e)),
                1 => try bytes.appendSlice(a, if (word[0] == 'n') "n\u{303}andu " else word),
                2 => try bytes.appendSlice(a, if (word[0] == 'n') "ñandú " else "ÀÉîõÜç "),
                else => try bytes.appendSlice(a, word),
            }
        }
        for ([_]f32{ 12, 16, 17.25, 11.7 }) |size| {
            try compareComposition(api, &system, bytes.items, &.{run(mono, bytes.items.len)}, size);
        }
    }
    for ([_][]const u8{ "ffi fl", "A\u{301}\u{300}", "\t", "العربية", "🚀", "漢字" }) |suffix| {
        const end = bytes.items.len;
        try bytes.appendSlice(a, suffix);
        try compareComposition(api, &system, bytes.items, &.{run(mono, bytes.items.len)}, 12);
        bytes.shrinkRetainingCapacity(end);
    }
}

test "Apple fixed Latin emission owns its output, unwinds allocation failures and declines unsupported input" {
    var backend = Apple.init(a, t.io);
    defer backend.deinit();
    const api = backend.platform();
    const id = try api.fontId(font("Menlo"));
    const letters = (try backend.state.get(id)).fixed_latin orelse return error.SkipZigTest;
    var warm = try layout(api, id, "R", 12);
    defer warm.deinit(a);
    const tab = backend.tabs.get(raster.Key.init(id, px(12))).?;
    const Exercise = struct {
        fn runOnce(allocator: std.mem.Allocator, guard: *const ot.Alphabet, font_id: f.FontId, native: cf.Ref, attrs: cf.Ref) !void {
            var units: [512]u16 = @splat('R');
            var out = l.LineLayout{ .font_size = px(12), .len = units.len };
            defer out.deinit(allocator);
            units[units.len - 1] = 0x200d;
            try t.expect(!try guard.emit(allocator, native, attrs, font_id, &units, null, &out));
            try t.expectEqual(0, out.runs.items.len);
            units[units.len - 1] = 'R';
            try t.expect(try guard.emit(allocator, native, attrs, font_id, &units, null, &out));
            try t.expectEqual(1, out.runs.items.len);
            const glyphs = out.runs.items[0].glyphs.items();
            try t.expectEqual(units.len, glyphs.len);
            try t.expectEqual(units.len - 1, glyphs[units.len - 1].index);
        }
    };
    try t.checkAllAllocationFailures(a, Exercise.runOnce, .{ letters, id, tab.font, tab.attrs });
}
