//! Native regression tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_renderer_wgpu/src/cosmic_text_system.rs,
//! crates/gpui_platform/tests/text_system.rs and the text samples in
//! crates/gpui_visual_tests/src/scenes/text.rs.
//! The unmodified OFL fixtures under fixtures/ come from the pinned upstream
//! assets/fonts/ibm-plex-sans and crates/gpui_visual_tests/fonts/noto.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const Linux = @import("../linux_text.zig").LinuxTextSystem;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const p = @import("../text_system/platform.zig");
const px = g.px;
const plex = @embedFile("fixtures/plex/IBMPlexSans-Regular.ttf");

fn init() !Linux {
    return Linux.initWithoutSystemFonts(a, t.io, "IBM Plex Sans");
}

test "Linux native PlatformTextSystem smoke" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{plex});
    const id = try api.fontId(.{});
    const glyph = (try api.glyphForChar(id, 'A')).?;
    var line = try api.layoutLine(a, "A", px(16), &.{.{ .len = 1, .font_id = id }});
    defer line.deinit(a);
    try t.expectEqual(glyph, line.runs.items[0].glyphs.items()[0].id);
    try t.expect(line.width.value > 0);
    const key: f.RenderGlyphParams = .{ .font_id = id, .glyph_id = glyph, .scale_factor = 1, .font_size = px(16) };
    var bitmap = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
    defer bitmap.deinit(a);
    try t.expect(bitmap.data.len > 0);
}

const font = f.font;
const lilex = @embedFile("../font/fixtures/lilex/Lilex-Regular.ttf");
const color = @embedFile("../font/fixtures/GpuiTestColor.ttf");
const v1 = @embedFile("../font/fixtures/GpuiTestColorV1.ttf");
const variable = @embedFile("../apple_text/fixtures/GpuiTestVariable.ttf");
const axis = @embedFile("../apple_text/fixtures/GpuiTestWeightAxis.ttf");
const features = @embedFile("../apple_text/fixtures/GpuiTestFeatures.ttf");
const without_m = @embedFile("../apple_text/fixtures/GpuiTestWithoutM.ttf");
const format13 = @embedFile("../apple_text/fixtures/GpuiTestFormat13.ttf");
const regular = @embedFile("../apple_text/fixtures/GpuiTestFallback-Regular.ttf");
const bold = @embedFile("../apple_text/fixtures/GpuiTestFallback-Bold.ttf");
const italic = @embedFile("fixtures/plex/IBMPlexSans-Italic.ttf");
const arabic = @embedFile("fixtures/noto/NotoSansArabic-Regular.ttf");
const hebrew = @embedFile("fixtures/noto/NotoSansHebrew-Regular.ttf");
const devanagari = @embedFile("../visual_tests/fonts/noto/NotoSansDevanagari-Regular.ttf");
const tofu = @embedFile("../visual_tests/fonts/GpuiVisualTofu.ttf");
const Id = f.FontId;
const Api = p.PlatformTextSystem;
const ts = @import("../text_system.zig");

fn run(id: Id, len: usize) l.FontRun {
    return .{ .font_id = id, .len = len };
}

fn layout(api: Api, id: Id, text: []const u8, size: f32) !l.LineLayout {
    return api.layoutLine(a, text, px(size), &.{run(id, text.len)});
}

fn keyFor(api: Api, id: Id, cp: u21, size: f32) !f.RenderGlyphParams {
    return .{
        .font_id = id,
        .glyph_id = (try api.glyphForChar(id, cp)) orelse return error.MissingGlyph,
        .font_size = px(size),
        .scale_factor = 1,
    };
}

fn close(expected: f32, actual: f32) !void {
    try t.expectApproxEqAbs(expected, actual, 0.01);
}

test "Linux sorted family names, duplicate sources, generic mapping and selected face properties" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    const empty = try api.allFontNames(a);
    defer p.freeFontNames(a, empty);
    try t.expectEqual(0, empty.len);
    try api.addFonts(&.{ "", "malformed font", plex });
    try t.expect(api.genericFontFamily(.monospace) == null);
    try t.expectEqualStrings("IBM Plex Sans", api.genericFontFamily(.sans_serif).?);
    const id = try api.fontId(font("IBM Plex Sans"));
    const props = try backend.fontWeightAndStyle(id);
    try t.expectEqual(f.FontWeight.NORMAL, props.weight);
    try t.expectEqual(f.FontStyle.normal, props.style);
    for ([_]f.FontStyle{ .normal, .italic, .oblique }) |style| {
        try t.expectEqual(id, try api.fontId(.{ .family = "IBM Plex Sans", .weight = .BOLD, .style = style }));
    }
    try t.expectEqual(f.TextRenderingMode.subpixel, api.recommendedRenderingMode(id, px(14)));
    try t.expect(!backend.setSystemRenderingMode(.subpixel));
    try t.expect(backend.setSystemRenderingMode(.grayscale));
    try t.expectEqual(f.TextRenderingMode.grayscale, api.recommendedRenderingMode(id, px(14)));
    try t.expect(!backend.setSystemRenderingMode(.grayscale));
    try t.expect(backend.setSystemRenderingMode(.subpixel));
    try api.addFonts(&.{ lilex, italic, plex, lilex });
    try t.expectEqualStrings("Lilex", api.genericFontFamily(.monospace).?);
    const names = try api.allFontNames(a);
    defer p.freeFontNames(a, names);
    try t.expectEqual(2, names.len);
    try t.expectEqualStrings("IBM Plex Sans", names[0]);
    try t.expectEqualStrings("Lilex", names[1]);
    try t.expectEqual(id, try api.fontId(font("IBM Plex Sans")));
    const slanted = try api.fontId(font("IBM Plex Sans").italic());
    try t.expect(!slanted.eql(id));
    try t.expectEqual(f.FontStyle.italic, (try backend.fontWeightAndStyle(slanted)).style);
    try t.expectError(error.FontNotFound, api.fontId(font("unavailable")));
}

test "Linux stable IDs, negative cache invalidation, layout cache and descriptors through TextSystem" {
    var backend = try Linux.initWithoutSystemFonts(a, t.io, "Lilex");
    defer backend.deinit();
    const api = backend.platform();
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    try system.addFonts(&.{plex});
    const id = try api.fontId(font("IBM Plex Sans"));
    const requests = [_]f.Font{ .{}, .init("Lilex"), .init("Missing Font") };
    for (requests) |request| try t.expectEqual(id, try system.resolveFont(request));
    var desc = (try system.getFontForId(a, id)).?;
    defer desc.deinit(a);
    try t.expectEqualStrings("IBM Plex Sans", desc.family);
    const runs = [_]f.TextRun{.{ .font = font("IBM Plex Sans"), .len = 6 }};
    var one = try window.shapeLine("cached", px(14), &runs, null);
    defer one.deinit();
    var two = try window.shapeLine("cached", px(14), &runs, null);
    defer two.deinit();
    try t.expect(one.layout == two.layout);
    const count = backend.state.loaded.items.len;
    try system.addFonts(&.{lilex});
    var three = try window.shapeLine("cached", px(14), &runs, null);
    defer three.deinit();
    try t.expect(one.layout != three.layout);
    try t.expectEqual(count, backend.state.loaded.items.len);
    for (requests, [_][]const u8{ ".SystemUIFont", "Lilex", "Lilex" }) |request, name| {
        const resolved = try system.resolveFont(request);
        try t.expect(!resolved.eql(id));
        try t.expectEqual(try api.fontId(font(name)), resolved);
    }
}

test "Linux fallback exclusions are physical, format 13 works, exported bytes outlive the backend" {
    var data: p.FontData = blk: {
        var backend = try init();
        defer backend.deinit();
        const api = backend.platform();
        var input = color.*;
        try api.addFonts(&.{ &input, lilex, format13 });
        @memset(&input, 0);
        const primary = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{ "typo", "GpuiTestFormat13", "Lilex" }) });
        const first = try api.fontId(font("GpuiTestFormat13"));
        const second = try api.fontId(font("Lilex"));
        const alias = try api.fontId(.{ .family = "GpuiTestFormat13", .features = .disableLigatures() });
        try t.expect(!first.eql(alias));
        try t.expectEqual(first, (try api.fallbackFont(primary, 'b', &.{})).?);
        try t.expectEqual(second, (try api.fallbackFont(primary, 'b', &.{alias})).?);
        try t.expect(try api.fallbackFont(primary, 'b', &.{ first, second }) == null);
        const fallback = (try api.fallbackFont(second, 'A', &.{first})).?;
        try t.expect(try api.glyphForChar(fallback, 'A') != null);
        try t.expect(try api.fontData(.init(std.math.maxInt(usize))) == null);
        try t.expect(try api.fallbackFont(.init(500), 'b', &.{}) == null);
        var line = try layout(api, primary, "Ab\u{e000}m", 16);
        defer line.deinit(a);
        try t.expectEqual(3, line.runs.items.len);
        try t.expectEqual(first, line.runs.items[1].font_id);
        try t.expectEqual(2, line.runs.items[1].glyphs.items().len);
        try t.expectEqual(primary, line.runs.items[2].font_id);
        break :blk (try api.fontData(fallback)).?;
    };
    defer data.deinit();
    try t.expectEqual(0, data.index);
    try t.expectEqualSlices(u8, color, data.data);
}

test "Linux all fallback faces participate, primary wins and sticky coverage survives a face change" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, regular, bold, without_m });
    try t.expectError(error.FontNotFound, api.fontId(font("GpuiTestWithoutM")));
    const normal = try api.fontId(font("GpuiTestFallback"));
    const heavy = try api.fontId(font("GpuiTestFallback").bold());
    try t.expect(!normal.eql(heavy));
    for ([_]f.FontWeight{ .NORMAL, .BOLD }, [_]Id{ normal, heavy }) |weight, expected| {
        const id = try api.fontId(.{ .family = "GpuiTestColor", .weight = weight, .fallbacks = .fromFonts(&.{"GpuiTestFallback"}) });
        try t.expectEqual(400, (try backend.fontWeightAndStyle(id)).weight.value);
        try api.prewarmFonts(&.{ id, .init(999) });
        try t.expectEqual(expected, (try api.fallbackFont(id, 'y', &.{})).?);
        try t.expectEqual(heavy, (try api.fallbackFont(id, 'x', &.{})).?);
        var line = try layout(api, id, "Ayxym", 20);
        defer line.deinit(a);
        try t.expectEqual(expected, line.fontIdForIndex(1).?);
        try t.expectEqual(heavy, line.fontIdForIndex(2).?);
        try t.expectEqual(heavy, line.fontIdForIndex(3).?);
        try t.expectEqual(id, line.fontIdForIndex(4).?);
    }
    const special = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"GpuiTestWithoutM"}) });
    var line = try layout(api, special, "Ax", 20);
    defer line.deinit(a);
    try t.expectEqual(1024, (try api.fontMetrics(line.runs.items[1].font_id)).units_per_em);
    try t.expectEqual(2, line.runs.items[1].glyphs.items()[0].id.value);
}

test "Linux variable instances, clamped IDs, intermediate weights, fallback coordinates and feature keys" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ variable, axis, color });
    for ([_][]const u8{ "GpuiTestVariable", "GpuiTestWeightAxis" }, [_][3]f32{ .{ 400, 550, 700 }, .{ 100, 400, 900 } }, [_][3]f32{ .{ 100, 175, 250 }, .{ 40, 100, 250 } }) |name, weights, widths| {
        var previous: usize = 0;
        for (weights, widths) |weight, width| {
            const id = try api.fontId(.{ .family = name, .weight = .init(weight) });
            try close(weight, (try backend.fontWeightAndStyle(id)).weight.value);
            const stem = (try api.glyphForChar(id, 'l')).?;
            const space = (try api.glyphForChar(id, ' ')).?;
            try close(600, (try api.advance(id, stem)).width);
            try close(600, (try api.advance(id, space)).width);
            const outline = try api.typographicBounds(id, stem);
            try close(width, @round(outline.size.width));
            try close(700, @round(outline.size.height));
            try close(0, (try api.typographicBounds(id, space)).size.width);
            const base = try api.fontId(.{ .family = "GpuiTestColor", .weight = .init(weight), .fallbacks = .fromFonts(&.{name}) });
            var line = try layout(api, base, "Al", 100);
            defer line.deinit(a);
            try t.expectEqual(id, line.fontIdForIndex(1).?);
            const key = try keyFor(api, id, 'l', 100);
            var ink = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
            defer ink.deinit(a);
            var area: usize = 0;
            for (ink.data) |v| area += @intFromBool(v >= 128);
            try t.expect(area > previous);
            previous = area;
        }
    }
    // The original CSS query selects the primary face. The weight axis
    // and any variable fallback still receive rounded coordinates.
    for ([_]f32{ 500.25, 500.5, 500.75, 501 }, [_]f32{ 500, 501, 501, 501 }) |weight, expected| {
        const direct = try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .init(weight) });
        const cascaded = try api.fontId(.{ .family = "GpuiTestColor", .weight = .init(weight), .fallbacks = .fromFonts(&.{"GpuiTestWeightAxis"}) });
        try t.expectEqual(expected, (try backend.fontWeightAndStyle(direct)).weight.value);
        try t.expectEqual(direct, (try api.fallbackFont(cascaded, 'l', &.{})).?);
    }
    const thin = try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .THIN });
    try t.expectEqual(thin, try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .init(-1) }));
    const other = try api.fontId(.{ .family = "GpuiTestWeightAxis", .weight = .THIN, .features = .disableLigatures() });
    var line = try api.layoutLine(a, "ll", px(16), &.{ run(thin, 1), run(other, 1) });
    defer line.deinit(a);
    try t.expectEqual(2, line.runs.items.len);
    try t.expectEqual(thin, line.runs.items[0].font_id);
    try t.expectEqual(other, line.runs.items[1].font_id);
}

test "Linux OpenType defaults, explicit enable and disable for all 22 GPUI features" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{features});
    const plain = try api.fontId(font("GpuiTestFeatures"));
    const tags = [_][]const u8{ "ccmp", "locl", "rlig", "rvrn", "calt", "clig", "liga", "rclt", "dlig", "smcp", "ss01", "salt", "swsh", "onum", "zero", "kern", "mark", "mkmk", "curs", "dist", "abvm", "blwm" };
    for (tags, 0..) |tag, i| {
        const letter = [_]u8{'a' + @as(u8, @intCast(i))};
        const original = (try api.glyphForChar(plain, letter[0])).?;
        const optional = i >= 8 and i <= 14;
        for ([_]?u32{ null, 0, 1 }) |value| {
            if (value == 0 and !optional and (i < 4 or i > 6)) continue;
            const id = if (value) |v| try api.fontId(.{ .family = "GpuiTestFeatures", .features = .init(&.{.{ .tag = try .parse(tag), .value = v }}) }) else plain;
            var line = try layout(api, id, &letter, 16);
            defer line.deinit(a);
            try t.expectEqual(id, line.runs.items[0].font_id);
            const glyph = line.runs.items[0].glyphs.items()[0];
            const applied = !glyph.id.eql(original) or @abs(line.width.value - 9.6) > 0.01 or glyph.position.x.value != 0 or glyph.position.y.value != 0;
            try t.expectEqual(if (value) |v| v == 1 else !optional, applied);
        }
    }
}

test "Linux head bounds, space, bearings, primary metrics and fallback line height" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex, color });
    const ibm = try api.fontId(font("IBM Plex Sans"));
    const mono = try api.fontId(font("Lilex"));
    for ([_]Id{ ibm, mono }, [_][4]f32{ .{ -260, -245, 1241, 1119 }, .{ -1715, -372, 848, 1119 } }) |id, bounds| {
        const m = try api.fontMetrics(id);
        try close(bounds[0], m.bounding_box.left());
        try close(bounds[1], m.bounding_box.top());
        try close(bounds[2], m.bounding_box.right());
        try close(bounds[3], m.bounding_box.bottom());
        const space = (try api.glyphForChar(id, ' ')).?;
        try t.expect((try api.advance(id, space)).width > 0);
        try t.expectEqual(g.Bounds(f32){}, try api.typographicBounds(id, space));
    }
    const glyph = (try api.glyphForChar(ibm, 'p')).?;
    const box = try api.typographicBounds(ibm, glyph);
    try t.expect(box.origin.x > 0 and box.origin.y < 0 and box.size.width > 0 and box.size.width < (try api.advance(ibm, glyph)).width);
    const primary = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"Lilex"}) });
    for ([_][]const u8{ "Am", "Amb", "A\u{2029}b", "A\u{1c}b" }) |text| {
        var line = try layout(api, primary, text, 20);
        defer line.deinit(a);
        try close(16, line.ascent.value);
        try close(4, line.descent.value);
        try close((try api.fontMetrics(primary)).baselineOffset(px(20), px(30)).value, (30 - line.ascent.value - line.descent.value) / 2 + line.ascent.value);
    }
    var line = try api.layoutLine(a, "Amb", px(20), &.{ run(primary, 2), run(mono, 1) });
    defer line.deinit(a);
    try close(20.5, line.ascent.value);
    try close(5.5, line.descent.value);
}

fn expectClusters(line: *const l.LineLayout, expected: []const usize) !void {
    var last: ?usize = null;
    var x: f32 = -std.math.inf(f32);
    var i: usize = 0;
    for (line.runs.items) |part| {
        for (part.glyphs.items()) |glyph| {
            try t.expect(glyph.id.value != 0);
            if (last == glyph.index) continue;
            try t.expect(glyph.position.x.value >= x);
            try t.expect(i < expected.len);
            try t.expectEqual(expected[i], glyph.index);
            x = glyph.position.x.value;
            last = glyph.index;
            i += 1;
        }
    }
    try t.expectEqual(expected.len, i);
}

test "Linux bidi paragraphs retain visual clusters, Arabic marks and run switches" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, arabic, hebrew });
    const id = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{ "Noto Sans Arabic", "Noto Sans Hebrew" }) });
    for ([_][]const u8{ "אבأ", "אבأגד 13", "ab אבأגד", "12 س ab" }, [_][]const usize{
        &.{ 4, 2, 0 }, &.{ 11, 12, 10, 8, 6, 4, 2, 0 }, &.{ 0, 1, 2, 11, 9, 7, 5, 3 }, &.{ 6, 7, 5, 3, 2, 0, 1 },
    }) |text, expected| {
        var line = try layout(api, id, text, 16);
        defer line.deinit(a);
        try expectClusters(&line, expected);
        if (std.mem.find(u8, text, "א")) |index| try t.expect(!line.fontIdForIndex(index).?.eql(line.fontIdForIndex(std.mem.find(u8, text, "أ").?).?));
    }
    for ([_][]const u8{ "الأسطر", "الأسطرא" }) |text| {
        var line = try layout(api, id, text, 16);
        defer line.deinit(a);
        try t.expectEqual(text.len - 2, line.runs.items[0].glyphs.items()[0].index);
        const alef = std.mem.find(u8, text, "أ").?;
        const at = line.glyphForIndex(alef).?;
        const glyphs = line.runs.items[at.run_ix].glyphs.items();
        try t.expectEqual(alef, glyphs[at.glyph_ix + 1].index);
        try t.expect(glyphs[at.glyph_ix].position.y.value > glyphs[at.glyph_ix + 1].position.y.value);
    }
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const text = "هذا نص عربي طويل لاختبار التفاف الأسطر من اليمين إلى اليسار";
    const lines = try window.shapeText(text, px(16), &.{.{ .len = text.len, .font = .{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{"Noto Sans Arabic"}) } }}, px(200), null);
    defer ts.WrappedLine.deinitMany(a, lines);
    try t.expect(lines[0].layout.rowCount() > 1);
    var rows = lines[0].layout.rows();
    while (rows.next()) |row| {
        try t.expect(row.width().value > 0 and row.width().value <= 200);
        var parts = row.runs();
        while (parts.next()) |part| for (part.glyphs) |glyph| try t.expect(glyph.id.value != 0);
    }
}

test "Linux separators clip straddling font runs and preserve absolute indices and visual positions" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, hebrew, lilex });
    const id = try api.fontId(.{});
    const other = try api.fontId(font("Lilex"));
    for ([_][]const u8{ "\n", "\r", "\u{1c}", "\u{1d}", "\u{1e}", "\u{85}", "\u{2029}" }) |sep| {
        var storage: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&storage, "{s}ab{s}אב{s}{s}c{s}", .{ sep, sep, sep, sep, sep });
        const index = 2 + 2 * sep.len;
        const boundary = index + 2;
        var line = try api.layoutLine(a, text, px(16), &.{ run(id, boundary), run(other, text.len - boundary) });
        defer line.deinit(a);
        try t.expectEqual(text.len, line.len);
        // Each separator is its own paragraph, shaped with the clipped
        // font and translated to the preceding paragraphs' combined width.
        var prefix = try layout(api, id, sep, 16);
        defer prefix.deinit(a);
        var suffix = try layout(api, other, sep, 16);
        defer suffix.deinit(a);
        var latin = try layout(api, id, "ab", 16);
        defer latin.deinit(a);
        var rtl = try api.layoutLine(a, "אב", px(16), &.{ run(id, 2), run(other, 2) });
        defer rtl.deinit(a);
        var tail = try layout(api, other, "c", 16);
        defer tail.deinit(a);
        var offset: usize = 0;
        var x: f32 = 0;
        var count: usize = 0;
        for ([_]*const l.LineLayout{ &prefix, &latin, &prefix, &rtl, &suffix, &suffix, &tail, &suffix }) |part| {
            for (part.runs.items) |segment| {
                for (segment.glyphs.items()) |glyph| {
                    const at = line.glyphForIndex(offset + glyph.index).?;
                    const actual = line.glyph(at);
                    try t.expectEqual(offset + glyph.index, actual.index);
                    try t.expectEqual(segment.font_id, line.runs.items[at.run_ix].font_id);
                    try t.expectEqual(glyph.id, actual.id);
                    try t.expectEqual(x + glyph.position.x.value, actual.position.x.value);
                    count += 1;
                }
            }
            offset += part.len;
            x += part.width.value;
        }
        try t.expectEqual(line.width.value, x);
        var actual_count: usize = 0;
        for (line.runs.items) |part| actual_count += part.glyphs.items().len;
        try t.expectEqual(count, actual_count);
        try t.expectEqual(other, line.fontIdForIndex(index + 4 + 2 * sep.len).?);
    }
    var cr = try layout(api, id, "\r", 16);
    defer cr.deinit(a);
    try t.expectEqual((try api.glyphForChar(id, '\r')).?, cr.runs.items[0].glyphs.items()[0].id);
    try close(3.776, cr.width.value);
    for ([_][]const u8{ "", "\u{2028}", "\u{2029}", "\u{2028}\u{2029}" }) |text| {
        var line = try layout(api, id, text, 14);
        defer line.deinit(a);
        try t.expectEqual(text.len, line.len);
        try close(0, line.width.value);
    }
    var regular_line = try layout(api, id, "ab", 14);
    defer regular_line.deinit(a);
    for ([_][]const u8{ "a\u{2029}b", "a\u{2028}b", "a\u{feff}b" }) |text| {
        var line = try layout(api, id, text, 14);
        defer line.deinit(a);
        try close(regular_line.width.value, line.width.value);
        try close(regular_line.xForIndex(1).value, line.xForIndex(4).value);
    }
}

test "Linux preserves Indic shaping clusters inside a single extended grapheme" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, devanagari });
    const id = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{"Noto Sans Devanagari"}) });

    // The half form and following consonant share one extended grapheme.
    // GPUI's shaper gives the latter and its vowel sign a separate cluster.
    for ([_][]const u8{ "नमस्ते", "हिन्दी" }, [_]usize{ 3, 0 }) |word, second| {
        const prefix = "x ";
        var storage: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&storage, "{s}{s} y", .{ prefix, word });
        var line = try layout(api, id, text, 16);
        defer line.deinit(a);
        try t.expectEqual(3, line.runs.items.len);
        const part = line.runs.items[1];
        try t.expect(!part.font_id.eql(id));
        const glyphs = part.glyphs.items();
        try t.expectEqual(5, glyphs.len);
        for (glyphs, [_]usize{ 0, second, 6, 12, 12 }) |glyph, offset|
            try t.expectEqual(prefix.len + offset, glyph.index);
        const x = glyphs[3].position.x;
        for ([_]usize{ 9, 12 }) |offset| {
            try t.expectEqual(part.font_id, line.fontIdForIndex(prefix.len + offset).?);
            try t.expectEqual(x, line.xForIndex(prefix.len + offset));
        }
        try t.expectEqual(prefix.len + 12, line.indexForX(x).?);
        try t.expectEqual(prefix.len + 12, line.closestIndexForX(x));
    }
}

test "Linux combining marks retain base indices and signed offsets, extended graphemes never split across styles" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex });
    const id = try api.fontId(.{});
    const mono = try api.fontId(font("Lilex"));
    var line = try layout(api, id, "v\u{304}v", 16);
    defer line.deinit(a);
    const glyphs = line.runs.items[0].glyphs.items();
    try t.expectEqual(3, glyphs.len);
    try t.expectEqual(0, glyphs[1].index);
    try t.expect(glyphs[1].position.x.value > 0 and glyphs[1].position.x.value < glyphs[2].position.x.value);
    var raised = try layout(api, id, "X\u{301}", 16);
    defer raised.deinit(a);
    try t.expect(raised.runs.items[0].glyphs.items()[1].position.y.value < 0);
    for ([_][]const u8{ "é", "v\u{304}", "e\u{301}\u{323}", "か\u{3099}", "א\u{5b0}", "س\u{64e}", "𐐀", "👍🏽", "🇯🇵", "👩‍💻", "1️⃣", "अं" }) |cluster| {
        var storage: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&storage, "x{s}y", .{cluster});
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        var runs: std.ArrayList(l.FontRun) = .empty;
        defer runs.deinit(a);
        while (it.nextCodepointSlice()) |bytes| try runs.append(a, run(if (runs.items.len % 2 == 0) id else mono, bytes.len));
        var joined = try api.layoutLine(a, text, px(14), runs.items);
        defer joined.deinit(a);
        for (joined.runs.items) |part| {
            for (part.glyphs.items()) |glyph| {
                try t.expect(glyph.index == 0 or glyph.index == 1 or glyph.index == text.len - 1);
                try t.expect(std.math.isFinite(glyph.position.x.value) and std.math.isFinite(glyph.position.y.value));
            }
        }
        try t.expect(joined.glyphForIndex(text.len - 1) != null);
    }
}

// The initial-font rule in gpui_platform/tests/text_system.rs is gated to
// CoreText and DirectWrite. Linux uses the tab run's own shaped space.
test "Linux tab stops use four spaces in the tab run and reset at paragraph breaks" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex });
    const ids = [_]Id{ try api.fontId(.{}), try api.fontId(font("Lilex")) };
    for (ids, 0..) |id, i| {
        for ([_]f32{ 12, 16, 24 }) |size| {
            var spaces = try layout(api, id, "    ", size);
            defer spaces.deinit(a);
            const step = spaces.width.value;
            var other_spaces = try layout(api, ids[1 - i], "    ", size);
            defer other_spaces.deinit(a);
            const other_step = other_spaces.width.value;
            try t.expect(step != other_step);
            for ([_][]const u8{ "\t\tb\t", "\t\u{2028}\tb\t", "\t\u{2029}\tb\t" }) |text| {
                var line = try api.layoutLine(a, text, px(size), &.{ run(id, 1), run(ids[1 - i], text.len - 1) });
                defer line.deinit(a);
                const resets = std.mem.find(u8, text, "\u{2029}") != null;
                const second = if (resets) step + other_step else (@floor(step / other_step) + 1) * other_step;
                try close(step, line.xForIndex(text.len - 3).value);
                try close(second, line.xForIndex(text.len - 2).value);
                try close(second + other_step, line.width.value);
                try t.expectEqual(ids[1 - i], line.fontIdForIndex(text.len - 3).?);
            }
            var line = try layout(api, id, "    \t", size);
            defer line.deinit(a);
            try close(2 * step, line.width.value);
            var punctuation = try layout(api, id, "a\t!", size);
            defer punctuation.deinit(a);
            try close(step, punctuation.xForIndex(2).value);
        }
    }
}

test "Linux COLRv0 layers produce BGRA, COLRv1 uses outline, plain emoji expands to black" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, v1, lilex });
    for ([_][]const u8{ "GpuiTestColor", "GpuiTestColorV1", "Lilex" }, 0..) |name, i| {
        const id = try api.fontId(font(name));
        var line = try layout(api, id, "Am", 24);
        defer line.deinit(a);
        const glyphs = line.runs.items[0].glyphs.items();
        try t.expectEqual(i == 0, glyphs[0].is_emoji);
        try t.expect(!glyphs[1].is_emoji);
        var key = try keyFor(api, id, 'A', 24);
        key.is_emoji = i != 1;
        const box = try api.glyphRasterBounds(key);
        const outline = try api.typographicBounds(id, key.glyph_id);
        try t.expect(outline.size.width > 0);
        var image = try api.rasterizeGlyph(a, key, box);
        defer image.deinit(a);
        const area: usize = @intCast(box.size.width.value * box.size.height.value);
        try t.expectEqual(area * @as(usize, if (key.is_emoji) 4 else 1), image.data.len);
        try t.expect(std.mem.indexOfNone(u8, image.data, &.{0}) != null);
        if (!key.is_emoji) continue;
        var colored = false;
        for (std.mem.bytesAsSlice([4]u8, image.data)) |pixel| {
            colored = colored or pixel[0] != 0 or pixel[1] != 0 or pixel[2] != 0;
        }
        try t.expectEqual(i == 0, colored);
    }
}

test "Linux raster bearings at three scales, pending image displacement, LCD and empty bounds" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{plex});
    const id = try api.fontId(.{});
    const em: f32 = @floatFromInt((try api.fontMetrics(id)).units_per_em);
    for ([_]u21{ 'o', 'j' }) |ch| {
        for ([_]f32{ 48, 128, 96 }, [_]f32{ 1, 2, 3 }) |size, scale| {
            var key = try keyFor(api, id, ch, size);
            key.scale_factor = scale;
            const outline = try api.typographicBounds(id, key.glyph_id);
            const box = try api.glyphRasterBounds(key);
            var image = try api.rasterizeGlyph(a, key, box);
            defer image.deinit(a);
            try t.expectEqual(box.size, image.size);
            const width: usize = @intCast(box.size.width.value);
            try t.expectEqual(width * @as(usize, @intCast(box.size.height.value)), image.data.len);
            var ink = [_]i32{ 10000, 10000, -10000, -10000 };
            for (image.data, 0..) |alpha, i| {
                if (alpha < 128) continue;
                const x = box.origin.x.value + @as(i32, @intCast(i % width));
                const y = box.origin.y.value + @as(i32, @intCast(i / width));
                ink = .{ @min(ink[0], x), @min(ink[1], y), @max(ink[2], x + 1), @max(ink[3], y + 1) };
            }
            for (ink, [_]f32{ outline.left(), -outline.bottom(), outline.right(), -outline.top() }) |actual, design| {
                try t.expect(@abs(@as(f32, @floatFromInt(actual)) - @round(design * size * scale / em)) <= 1);
            }
            _ = try api.glyphRasterBounds(key);
            _ = try api.glyphRasterBounds(try keyFor(api, id, 'A', size));
            var later = try api.rasterizeGlyph(a, key, box);
            defer later.deinit(a);
            try t.expectEqualSlices(u8, image.data, later.data);
        }
    }
    var key = try keyFor(api, id, 'j', 24);
    key.subpixel_rendering = true;
    key.subpixel_variant.x = 2;
    const box = try api.glyphRasterBounds(key);
    var image = try api.rasterizeGlyph(a, key, box);
    defer image.deinit(a);
    try t.expectEqual(@as(usize, @intCast(box.size.width.value * box.size.height.value * 4)), image.data.len);
    var distinct = false;
    for (std.mem.bytesAsSlice([4]u8, image.data)) |pixel| distinct = distinct or pixel[0] != pixel[2];
    try t.expect(distinct);
    const space = try keyFor(api, id, ' ', 16);
    try t.expectEqual(g.Bounds(g.DevicePixels){}, try api.glyphRasterBounds(space));
    try t.expectError(error.EmptyGlyphBounds, api.rasterizeGlyph(a, space, .{}));
    try t.expectError(error.InvalidGlyphBounds, api.rasterizeGlyph(a, try keyFor(api, id, 'W', 64), box));
    key.scale_factor = 0;
    try t.expectError(error.InvalidScaleFactor, api.glyphRasterBounds(key));
    key.scale_factor = 1;
    key.font_size.value = std.math.nan(f32);
    try t.expectError(error.InvalidFontSize, api.glyphRasterBounds(key));
}

fn makeCollection(collection: []u8, members: []const []const u8) void {
    @memcpy(collection[0..8], "ttcf\x00\x01\x00\x00");
    std.mem.writeInt(u32, collection[8..12], @intCast(members.len), .big);
    var start: usize = 12 + 4 * members.len;
    for (members, 0..) |bytes, i| {
        std.mem.writeInt(u32, collection[12 + i * 4 ..][0..4], @intCast(start), .big);
        const face = collection[start..][0..bytes.len];
        @memcpy(face, bytes);
        for (0..std.mem.readInt(u16, face[4..6], .big)) |j| {
            const field = face[20 + 16 * j ..][0..4];
            std.mem.writeInt(u32, field, std.mem.readInt(u32, field, .big) + @as(u32, @intCast(start)), .big);
        }
        start += bytes.len;
    }
    std.debug.assert(start == collection.len);
}

test "Linux TTC members share owned data, retain indices and match independent weights" {
    var collection: [20 + regular.len + bold.len]u8 = undefined;
    makeCollection(&collection, &.{ regular, bold });
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{&collection});
    const r = try api.fontId(font("GpuiTestFallback"));
    const b = try api.fontId(font("GpuiTestFallback").bold());
    try t.expect(!r.eql(b));
    var r_data = (try api.fontData(r)).?;
    defer r_data.deinit();
    var b_data = (try api.fontData(b)).?;
    defer b_data.deinit();
    try t.expectEqual(0, r_data.index);
    try t.expectEqual(1, b_data.index);
    try t.expectEqual(r_data.data.ptr, b_data.data.ptr);
    try t.expectEqualSlices(u8, &collection, b_data.data);
    try t.expect(try api.glyphForChar(r, 'x') == null);
    try t.expect(try api.glyphForChar(b, 'x') != null);
}

const Collector = struct {
    count: usize = 0,
    batches: usize = 0,
    class: f.FallbackFontClass = .proportional,
    correct: bool = true,
    const uncovered = "\u{10ffff}\u{301}";

    fn receive(ctx: *anyopaque, allocator: std.mem.Allocator, reports: []f.MissingGlyph) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        defer f.MissingGlyph.deinitMany(allocator, reports);
        self.batches += 1;
        for (reports) |report| {
            self.count += 1;
            self.class = report.font_class;
            self.correct = self.correct and std.mem.eql(u8, uncovered, report.grapheme);
        }
    }
};

test "Linux missing glyph sink transfers whole graphemes in source order and detaches" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex });
    var receiver: Collector = .{};
    api.setMissingGlyphSink(.{ .context = &receiver, .report_fn = Collector.receive });
    const text = "a" ++ Collector.uncovered ++ "b";
    for ([_][]const u8{ "IBM Plex Sans", "Lilex" }, [_]f.FallbackFontClass{ .proportional, .monospace }, 1..) |family, class, i| {
        const id = try api.fontId(font(family));
        var line = try layout(api, id, text, 16);
        defer line.deinit(a);
        try t.expectEqual(i, receiver.count);
        try t.expect(receiver.correct);
        try t.expectEqual(class, receiver.class);
        const reports = try backend.missingGlyphs(a, text, &.{run(id, text.len)}, &.{ 5, 1, 5, 500 });
        defer f.MissingGlyph.deinitMany(a, reports);
        try t.expectEqual(1, reports.len);
        try t.expectEqualStrings(Collector.uncovered, reports[0].grapheme);
        try t.expectEqual(class, reports[0].font_class);
    }
    api.setMissingGlyphSink(null);
    var line = try layout(api, try api.fontId(.{}), text, 16);
    defer line.deinit(a);
    try t.expectEqual(2, receiver.count);
}

test "Linux segment reports clip source font classes and partial runs use default attributes" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex });
    const sans = try api.fontId(font("IBM Plex Sans"));
    const mono = try api.fontId(font("Lilex"));
    var partial = try api.layoutLine(a, "i x", px(16), &.{run(mono, 1)});
    defer partial.deinit(a);
    try t.expectEqual(mono, partial.fontIdForIndex(0).?);
    try t.expectEqual(sans, partial.fontIdForIndex(2).?);

    var receiver: Collector = .{};
    api.setMissingGlyphSink(.{ .context = &receiver, .report_fn = Collector.receive });
    const prefix = Collector.uncovered ++ "\u{2029}";
    const text = prefix ++ Collector.uncovered;
    var line = try api.layoutLine(a, text, px(16), &.{ run(sans, prefix.len), run(mono, Collector.uncovered.len) });
    defer line.deinit(a);
    try t.expectEqual(3, receiver.batches);
    try t.expectEqual(2, receiver.count);
    try t.expect(receiver.correct);
    try t.expectEqual(f.FallbackFontClass.monospace, receiver.class);
}

test "Linux malformed runs and scalars are rejected without invalidating subsequent layout" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{plex});
    const id = try api.fontId(.{});
    try t.expectError(error.InvalidCodepoint, api.glyphForChar(id, 0xd800));
    try t.expectError(error.InvalidCodepoint, api.fallbackFont(id, 0x110000, &.{}));
    try t.expectError(error.InvalidFontId, api.fontMetrics(.init(555)));
    try t.expectError(error.InvalidGlyphId, api.advance(id, .init(0x10000)));
    try t.expectError(error.InvalidGlyphId, api.typographicBounds(id, .init(0xffff)));
    try t.expectError(error.InvalidFontRun, api.layoutLine(a, "é", px(16), &.{run(id, 1)}));
    try t.expectError(error.InvalidFontRun, api.layoutLine(a, "x", px(16), &.{run(id, std.math.maxInt(usize))}));
    try t.expectError(error.InvalidUtf8, layout(api, id, "\xff", 16));
    try t.expectError(error.InvalidFontSize, layout(api, id, "x", -2));
    var ok = try layout(api, id, "x", 14);
    defer ok.deinit(a);
    try t.expect(ok.width.value > 0);
}

test "Linux positive and negative cached selections bypass a blocked cold lookup" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{plex});
    const expected = try api.fontId(.{});
    try t.expectError(error.FontNotFound, api.fontId(.init("Missing")));
    const Worker = struct {
        api: Api,
        done: std.Io.Event = .unset,
        success: bool = false,
        expected: Id,

        fn cold(self: *@This()) void {
            self.success = self.expected.eql(self.api.fontId(font("IBM Plex Sans").bold()) catch return);
        }

        fn warm(self: *@This()) void {
            defer self.done.set(t.io);
            const id = self.api.fontId(.{}) catch return;
            if (self.api.fontId(.init("Missing"))) |_| return else |err| self.success = err == error.FontNotFound and id.eql(self.expected);
        }
    };
    var cold: Worker = .{ .api = api, .expected = try api.fontId(font("IBM Plex Sans")) };
    var warm: Worker = .{ .api = api, .expected = expected };
    {
        var threads: [2]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        backend.lock.lockSharedUncancelable(t.io);
        defer backend.lock.unlockShared(t.io);
        threads[0] = try std.Thread.spawn(.{}, Worker.cold, .{&cold});
        started += 1;
        const timeout: std.Io.Clock.Duration = .{ .clock = .awake, .raw = std.Io.Duration.fromSeconds(5) };
        const deadline = std.Io.Clock.Timestamp.fromNow(t.io, timeout);
        while (backend.lock.tryLockShared(t.io)) {
            backend.lock.unlockShared(t.io);
            if (deadline.durationFromNow(t.io).raw.nanoseconds <= 0) return error.ColdLookupDidNotBlock;
            std.Thread.yield() catch {};
        }
        threads[1] = try std.Thread.spawn(.{}, Worker.warm, .{&warm});
        started += 1;
        try warm.done.waitTimeout(t.io, .{ .deadline = deadline });
    }
    try t.expect(cold.success and warm.success);
}

test "Linux concurrent layout, variation changes, font publication and delayed rasterization" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, axis });
    const Worker = struct {
        api: Api,
        index: usize,
        failure: ?anyerror = null,

        fn start(self: *@This()) void {
            self.exercise() catch |err| {
                self.failure = err;
            };
        }

        fn exercise(self: *@This()) !void {
            const weights = [_]f32{ 100, 400, 550, 900 };
            const w = weights[self.index];
            const desc: f.Font = .{ .family = "GpuiTestColor", .weight = .init(w), .fallbacks = .fromFonts(&.{"GpuiTestWeightAxis"}) };
            const base = try self.api.fontId(desc);
            const fallback = (try self.api.fallbackFont(base, 'l', &.{})).?;
            const key = try keyFor(self.api, fallback, 'l', 100);
            const bounds = try self.api.glyphRasterBounds(key);
            var reference = try self.api.rasterizeGlyph(a, key, bounds);
            defer reference.deinit(a);
            for (0..24) |i| {
                if (i == 8 and self.index == 0) try self.api.addFonts(&.{plex});
                try t.expectEqual(base, try self.api.fontId(desc));
                var file = (try self.api.fontData(fallback)).?;
                defer file.deinit();
                try t.expectEqualSlices(u8, axis, file.data);
                var line = try layout(self.api, base, "Al", 18);
                defer line.deinit(a);
                try t.expectEqual(fallback, line.fontIdForIndex(1).?);
                try t.expectEqual(bounds, try self.api.glyphRasterBounds(key));
                var image = try self.api.rasterizeGlyph(a, key, bounds);
                defer image.deinit(a);
                try t.expectEqualSlices(u8, reference.data, image.data);
            }
        }
    };
    var workers: [4]Worker = undefined;
    var threads: [workers.len]std.Thread = undefined;
    {
        var count: usize = 0;
        defer for (threads[0..count]) |thread| thread.join();
        for (&workers, &threads, 0..) |*worker, *thread, i| {
            worker.* = .{ .api = api, .index = i };
            thread.* = try std.Thread.spawn(.{}, Worker.start, .{worker});
            count += 1;
        }
    }
    for (workers) |worker| if (worker.failure) |err| return err;
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var backend = try Linux.initWithoutSystemFonts(allocator, t.io, "GpuiTestColor");
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, axis });
    const names = try api.allFontNames(allocator);
    defer p.freeFontNames(allocator, names);
    const id = try api.fontId(.{ .features = .disableLigatures(), .fallbacks = .fromFonts(&.{ "not loaded", "GpuiTestWeightAxis" }), .weight = .BOLD });
    const fallback = (try api.fallbackFont(id, 'l', &.{})).?;
    const text = "Al" ++ Collector.uncovered ++ "\u{2029}" ++ Collector.uncovered;
    var receiver: Collector = .{};
    api.setMissingGlyphSink(.{ .context = &receiver, .report_fn = Collector.receive });
    var line = try api.layoutLine(allocator, text, px(18), &.{run(id, text.len)});
    defer line.deinit(allocator);
    const automatic = try api.fontId(font("GpuiTestColor"));
    var second = try api.layoutLine(allocator, "Al\t", px(18), &.{run(automatic, 3)});
    defer second.deinit(allocator);
    const key = try keyFor(api, fallback, 'l', 24);
    var bitmap = try api.rasterizeGlyph(allocator, key, try api.glyphRasterBounds(key));
    defer bitmap.deinit(allocator);
    var file = (try api.fontData(fallback)).?;
    defer file.deinit();
}

test "Linux fault injection across batch publication, metadata, cascade, layout and drawing" {
    try t.checkAllAllocationFailures(a, allocationExercise, .{});
}

test "Linux randomized mixed scripts, styles and separators retain finite absolute byte offsets" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex, arabic, hebrew });
    const ids = [_]Id{ try api.fontId(.{}), try api.fontId(font("Lilex")) };
    const parts = [_][]const u8{ "a", "س", "e\u{301}", "ि", "א", "12", "👩‍💻", "\n", "\r", "\u{85}", "\u{2029}", "\t", "\u{2067}", "\u{2069}", "(", ")", " ", "!" };
    var prng = std.Random.DefaultPrng.init(0x6c696e7578);
    const random = prng.random();
    for (0..64) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        var runs: std.ArrayList(l.FontRun) = .empty;
        defer runs.deinit(a);
        for (0..32) |_| {
            const token = parts[random.uintLessThan(usize, parts.len)];
            try text.appendSlice(a, token);
            try runs.append(a, run(ids[random.int(u1)], token.len));
        }
        var line = try api.layoutLine(a, text.items, px(16), runs.items);
        defer line.deinit(a);
        try t.expectEqual(text.items.len, line.len);
        try t.expect(std.math.isFinite(line.width.value) and line.width.value >= 0);
        for (line.runs.items) |part| {
            for (part.glyphs.items()) |glyph| {
                try t.expect(glyph.index < line.len and text.items[glyph.index] & 0xc0 != 0x80);
                try t.expect(std.math.isFinite(glyph.position.x.value) and std.math.isFinite(glyph.position.y.value));
            }
        }
    }
}

test "Linux desktop Fontconfig discovery, generic faces, lazy file loading and system fallback" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    var backend = try Linux.init(a, t.io, "IBM Plex Sans");
    defer backend.deinit();
    const api = backend.platform();
    const names = try api.allFontNames(a);
    defer p.freeFontNames(a, names);
    try t.expect(names.len > 0);
    for (names[1..], 1..) |name, i| try t.expect(std.mem.lessThan(u8, names[i - 1], name));
    const family = api.genericFontFamily(.sans_serif) orelse return error.MissingSystemSans;
    const mono = api.genericFontFamily(.monospace) orelse return error.MissingSystemMono;
    try t.expectEqual(0, backend.state.opened.items.len);
    const sans_id = try api.fontId(font(family));
    const mono_id = try api.fontId(font(mono));
    try t.expect(backend.state.opened.items.len > 0);
    try api.addFonts(&.{color});
    const custom = try api.fontId(font("GpuiTestColor"));
    try api.prewarmFonts(&.{ sans_id, mono_id, custom });
    const fallback = (try api.fallbackFont(custom, 'x', &.{})) orelse return error.MissingSystemFallback;
    try t.expect(try api.glyphForChar(fallback, 'x') != null);
    var data = (try api.fontData(fallback)).?;
    defer data.deinit();
    try t.expect(data.data.len > 0);
    var line = try layout(api, custom, "Ax", 18);
    defer line.deinit(a);
    try t.expectEqual(fallback, line.fontIdForIndex(1).?);
    const key = try keyFor(api, fallback, 'x', 18);
    var image = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
    defer image.deinit(a);
    try t.expect(image.data.len > 0);
}

test "Linux isolated Fontconfig catalog opens files lazily and supplies automatic script fallback" {
    const n = @import("native.zig");
    var backend = try init();
    defer backend.deinit();
    const state = &backend.state;
    try state.api.loadFontconfig();
    const lib = &state.api.libs[3];
    const create = lib.lookup(*const fn () callconv(.c) ?n.Config, "FcConfigCreate") orelse return error.MissingNativeSymbol;
    const add = lib.lookup(*const fn (n.Config, [*:0]const u8) callconv(.c) c_int, "FcConfigAppFontAddFile") orelse return error.MissingNativeSymbol;
    {
        const cfg = create() orelse return error.OutOfMemory;
        errdefer state.api.fc.ConfigDestroy(cfg);
        for ([_][:0]const u8{
            "src/linux_text/fixtures/plex/IBMPlexSans-Regular.ttf",
            "src/linux_text/fixtures/noto/NotoSansHebrew-Regular.ttf",
            "src/font/fixtures/lilex/Lilex-Regular.ttf",
        }) |path| try t.expect(add(cfg, path) != 0);
        try state.useConfig(cfg, 1);
    }
    const api = backend.platform();
    const names = try api.allFontNames(a);
    defer p.freeFontNames(a, names);
    try t.expectEqual(3, names.len);
    try t.expectEqualStrings("Lilex", api.genericFontFamily(.monospace).?);
    try t.expectEqual(0, state.opened.items.len);
    const id = try api.fontId(font("IBM Plex Sans"));
    try t.expectEqual(1, state.opened.items.len);
    try api.prewarmFonts(&.{id});
    const other = (try api.fallbackFont(id, 'א', &.{})).?;
    try t.expect(try api.fallbackFont(id, 'א', &.{other}) == null);
    var file = (try api.fontData(other)).?;
    defer file.deinit();
    try t.expectEqualSlices(u8, hebrew, file.data);
    var line = try layout(api, id, "aאב", 16);
    defer line.deinit(a);
    try expectClusters(&line, &.{ 0, 3, 1 });
    try t.expectEqual(other, line.fontIdForIndex(1).?);
}

test "Linux symbol cmap remaps low bytes and a Mac Roman-only face cannot be primary" {
    const ot = @import("../font/opentype.zig");
    var bytes = format13.*;
    const table = ot.Directory.init(&bytes, 0).?.table("cmap".*).?;
    const start = @intFromPtr(table.ptr) - @intFromPtr(&bytes);
    const cmap = bytes[start..][0..table.len];
    const group = ot.be32(cmap, 8) + 16;
    // Keep just the private-use group and let the symbol cmap map 'm'
    // through U+F06D. Other platform IDs must not get this remapping.
    @memcpy(cmap[group..][0..12], cmap[group + 12 ..][0..12]);
    std.mem.writeInt(u32, cmap[group - 4 ..][0..4], 1, .big);
    std.mem.writeInt(u16, cmap[6..8], 0, .big);
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{&bytes});
    const id = try api.fontId(font("GpuiTestFormat13"));
    try t.expectEqual((try api.glyphForChar(id, 0xf06d)).?, (try api.glyphForChar(id, 'm')).?);
    var roman = try init();
    defer roman.deinit();
    std.mem.writeInt(u16, cmap[4..6], 1, .big);
    try roman.addFonts(&.{&bytes});
    try t.expectError(error.FontNotFound, roman.fontId(font("GpuiTestFormat13")));
}

test "Linux proportional wrapping and truncation agree on the IBM Plex threshold" {
    var backend = try init();
    defer backend.deinit();
    var system = try ts.TextSystem.init(a, t.io, backend.platform());
    defer system.deinit();
    try system.addFonts(&.{plex});
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const text = "i iW";
    const runs = [_]f.TextRun{.{ .font = font("IBM Plex Sans"), .len = text.len }};
    const width = px(16.256);
    const lines = try window.shapeText(text, px(16), &runs, width, null);
    defer ts.WrappedLine.deinitMany(a, lines);
    try t.expectEqual(3, lines[0].layout.rowCount());
    var handle = try system.lineWrapper(runs[0].font, px(16));
    defer handle.deinit();
    var truncated = try handle.wrapper.truncateWrappedLine(text, width, 2, "…", &runs, .end);
    defer truncated.deinit(a);
    try t.expect(std.mem.endsWith(u8, truncated.text, "…"));
    const shortened = try window.shapeText(truncated.text, px(16), truncated.runs, width, null);
    defer ts.WrappedLine.deinitMany(a, shortened);
    try t.expectEqual(2, shortened[0].layout.rowCount());
    var breaks = try handle.wrapper.wrapLine(&.{.fromText(text)}, width, .no_indent);
    try t.expectEqual(2, (try breaks.next()).?.ix);
    try t.expectEqual(3, (try breaks.next()).?.ix);
    try t.expect(try breaks.next() == null);
    const mixed = "first line\nא\u{1c}A";
    const hard = try window.shapeText(mixed, px(14), &.{.{ .len = mixed.len }}, null, null);
    defer ts.WrappedLine.deinitMany(a, hard);
    try t.expectEqual(2, hard.len);
    try t.expectEqual("א\u{1c}A".len, hard[1].len());
    try t.expect(hard[1].layout.width().value > 0);
}

const MaskWindow = struct {
    const Run = struct { id: Id, size: g.Pixels };
    const Point = g.Point(g.Pixels);
    api: Api,
    clip: [4]i32,
    visible: usize = 0,
    painted: ?g.Bounds(g.DevicePixels) = null,
    active: bool = false,

    pub fn beginTextLayer(self: *MaskWindow) !void {
        try t.expect(!self.active);
        self.active = true;
    }

    pub fn endTextLayer(self: *MaskWindow) void {
        self.active = false;
    }

    pub fn glyphPaintState(_: *MaskWindow) bool {
        return true;
    }

    pub fn prepareGlyphRun(_: *MaskWindow, _: *bool, id: Id, size: g.Pixels, _: f.Hsla) !Run {
        return .{ .id = id, .size = size };
    }

    pub fn paintGlyphWithState(self: *MaskWindow, detail: *const Run, origin: Point, glyph: f.GlyphId) !void {
        const key: f.RenderGlyphParams = .{ .font_id = detail.id, .font_size = detail.size, .glyph_id = glyph, .scale_factor = 1 };
        var bounds = try self.api.glyphRasterBounds(key);
        var image = try self.api.rasterizeGlyph(a, key, bounds);
        defer image.deinit(a);
        bounds.origin.x.value += @intFromFloat(@floor(origin.x.value));
        bounds.origin.y.value += @intFromFloat(@floor(origin.y.value));
        const width: usize = @intCast(image.size.width.value);
        for (image.data, 0..) |alpha, index| {
            if (alpha == 0) continue;
            const x = bounds.origin.x.value + @as(i32, @intCast(index % width));
            const y = bounds.origin.y.value + @as(i32, @intCast(index / width));
            if (x >= self.clip[0] and x < self.clip[2] and y >= self.clip[1] and y < self.clip[3]) self.visible += 1;
        }
        self.painted = bounds;
    }

    pub fn paintEmojiWithState(_: *MaskWindow, _: *const bool, _: Point, _: Id, _: f.GlyphId, _: g.Pixels) !void {
        return error.UnexpectedEmoji;
    }
    pub fn paintUnderline(_: *MaskWindow, _: Point, _: g.Pixels, _: f.UnderlineStyle) !void {
        return error.UnexpectedUnderline;
    }
    pub fn paintStrikethrough(_: *MaskWindow, _: Point, _: g.Pixels, _: f.StrikethroughStyle) !void {
        return error.UnexpectedStrike;
    }
};

test "Linux masked line paint preserves italic overhang, variable stem and descender ink" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    try system.addFonts(&.{ plex, italic, variable });
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const Case = struct { f.Font, []const u8, f32, f32, [4]i32 };
    for ([_]Case{
        .{ font("IBM Plex Sans").italic(), "j", 10, 50, .{ 20, 10, 60, 70 } },
        .{ font("GpuiTestVariable").bold(), "l", 80, 50, .{ 68, 80, 70, 140 } },
        .{ font("IBM Plex Sans"), "p", 150, 160, .{ 20, 225, 120, 295 } },
    }) |example| {
        const descriptor, const text, const y, const height, const clip = example;
        var line = try window.shapeLine(text, px(40), &.{.{ .font = descriptor, .len = 1 }}, null);
        defer line.deinit();
        const first = line.layout.runs.items[0];
        const glyph = first.glyphs.items()[0];
        const baseline = (height - line.layout.ascent.value - line.layout.descent.value) / 2 + line.layout.ascent.value;
        var direct = MaskWindow{ .api = api, .clip = clip };
        try direct.paintGlyphWithState(&.{ .id = first.font_id, .size = px(40) }, g.point(px(60 + glyph.position.x.value), px(y + baseline + glyph.position.y.value)), glyph.id);
        var painted = MaskWindow{ .api = api, .clip = clip };
        try line.paint(g.point(px(60), px(y)), px(height), .left, null, &painted);
        try t.expect(!painted.active and painted.visible > 0);
        try t.expectEqual(direct.visible, painted.visible);
        try t.expectEqual(direct.painted, painted.painted);
    }
}

test "Linux embedded sbix PNG best-fit scaling and straight BGRA pixels" {
    // A 2x2 RGBA PNG with red/green and blue/white rows, stored uncompressed.
    const png = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 2, 0, 0, 0, 2, 8, 6, 0, 0, 0, 114, 182, 13, 36, 0, 0, 0, 29, 73, 68, 65, 84, 120, 1, 1, 18, 0, 237, 255, 0, 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255, 255, 73, 200, 9, 247, 173, 171, 86, 27, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130 };
    // Four glyphs, with image data only for glyph 1. Replace the fixture's
    // final optional post table to keep the SFNT directory sorted.
    const sbix = [_]u8{
        0, 1,  0, 1,   0,   0,   0,   1,   0, 0, 0, 12,
        0, 16, 0, 72,  0,   0,   0,   24,  0, 0, 0, 24,
        0, 0,  0, 118, 0,   0,   0,   118, 0, 0, 0, 118,
        0, 0,  0, 0,   'p', 'n', 'g', ' ',
    } ++ png;
    var bytes = v1.* ++ sbix;
    const count = std.mem.readInt(u16, bytes[4..6], .big);
    const entry = bytes[12 + (count - 1) * 16 ..][0..16];
    try t.expectEqualStrings("post", entry[0..4]);
    @memcpy(entry[0..4], "sbix");
    std.mem.writeInt(u32, entry[8..12], v1.len, .big);
    std.mem.writeInt(u32, entry[12..16], sbix.len, .big);
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{&bytes});
    const id = try api.fontId(font("GpuiTestColorV1"));
    var line = try layout(api, id, "A", 16);
    defer line.deinit(a);
    try t.expect(line.runs.items[0].glyphs.items()[0].is_emoji);
    var key = try keyFor(api, id, 'A', 16);
    key.is_emoji = true;
    var image = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
    defer image.deinit(a);
    try t.expectEqual(2, image.size.width.value);
    try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 255, 255, 255, 255 }, image.data);
    key.font_size = px(8);
    var small = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
    defer small.deinit(a);
    try t.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, small.data);
}

test "Linux sink replacement can proceed during a report" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{plex});
    const Worker = struct {
        api: Api,
        id: Id,
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn report(ctx: *anyopaque, allocator: std.mem.Allocator, batch: []f.MissingGlyph) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer f.MissingGlyph.deinitMany(allocator, batch);
            self.entered.set(t.io);
            self.release.waitUncancelable(t.io);
        }

        fn shape(self: *@This()) void {
            var line = layout(self.api, self.id, Collector.uncovered, 18) catch |err| {
                self.failure = err;
                return;
            };
            line.deinit(a);
        }
    };
    var worker = Worker{ .api = api, .id = try api.fontId(.{}) };
    api.setMissingGlyphSink(.{ .context = &worker, .report_fn = Worker.report });
    {
        const thread = try std.Thread.spawn(.{}, Worker.shape, .{&worker});
        defer thread.join();
        defer worker.release.set(t.io);
        try worker.entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        // A blocked callback must not keep the shaping lock held.
        try t.expect(backend.lock.tryLock(t.io));
        backend.lock.unlock(t.io);
        api.setMissingGlyphSink(null);
    }
    if (worker.failure) |err| return err;
}

test "Linux caller-owned pixels survive backend teardown and failed copies leave the pending image intact" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const dest = arena.allocator();
    var owned = blk: {
        var backend = try init();
        defer backend.deinit();
        const api = backend.platform();
        try api.addFonts(&.{plex});
        const key = try keyFor(api, try api.fontId(.{}), 'A', 24);
        const box = try api.glyphRasterBounds(key);
        const pending = backend.pending.?.data.ptr;
        var fail = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, api.rasterizeGlyph(fail.allocator(), key, box));
        try t.expectEqual(pending, backend.pending.?.data.ptr);
        const image = try api.rasterizeGlyph(dest, key, box);
        try t.expect(image.data.ptr != pending and backend.pending == null);
        break :blk image;
    };
    defer owned.deinit(dest);
    try t.expect(std.mem.indexOfNone(u8, owned.data, &.{0}) != null);
}

test "Linux feature settings survive borrowed input mutation and carry into a newly added fallback" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{color});
    var name = "GpuiTestColor".*;
    var fallback_name = "GpuiTestFeatures".*;
    var entries = [_]f.FontFeature{.{ .tag = .expectValid("dlig".*), .value = 1 }};
    const id = try api.fontId(.{ .family = &name, .fallbacks = .fromFonts(&.{&fallback_name}), .features = .init(&entries) });
    @memset(&name, 'X');
    @memset(&fallback_name, 'Y');
    entries[0].value = 0;
    try t.expect(try api.fallbackFont(id, 'i', &.{}) == null);
    try api.addFonts(&.{features});
    const fallback = (try api.fallbackFont(id, 'i', &.{})).?;
    var line = try layout(api, id, "Ai", 18);
    defer line.deinit(a);
    try t.expectEqual(fallback, line.fontIdForIndex(1).?);
    const glyph = line.glyph(line.glyphForIndex(1).?);
    try t.expect(!glyph.id.eql((try api.glyphForChar(fallback, 'i')).?));
    try t.expectEqual(id, try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"GpuiTestFeatures"}), .features = .init(&.{.{ .tag = .expectValid("dlig".*), .value = 1 }}) }));
}

test "Linux unhinted full-em advances fit twelve glyphs at exactly 192 pixels" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{plex});
    const id = try api.fontId(font("IBM Plex Sans"));
    // Plex has a 1000-unit em space. Multiplying the *accumulated* 12000
    // units by f32(16 / 1000) instead produces 192.00001525878906.
    const em_space = (try api.glyphForChar(id, 0x2003)).?;
    try t.expectEqual(1000, (try api.advance(id, em_space)).width);
    const spaces: [25][3]u8 = @splat("\u{2003}".*);
    const sample = std.mem.asBytes(&spaces);
    var line = try layout(api, id, sample, 16);
    defer line.deinit(a);
    try t.expectEqual(400, line.width.value);
    for (0..25) |i| try t.expectEqual(@as(f32, @floatFromInt(16 * i)), line.xForIndex(3 * i).value);
    var rows = try line.wrapped(a, sample, px(192), null);
    defer rows.deinit(a);
    try t.expectEqual(3, rows.rowCount());
    try t.expectEqual(36, rows.row(0).endIndex());
    try t.expectEqual(72, rows.row(1).endIndex());
    var tight = try line.wrapped(a, sample, px(191.999), null);
    defer tight.deinit(a);
    try t.expectEqual(33, tight.row(0).endIndex());
}

test "Linux text_scripts Chinese sample wraps at the upstream full-em boundaries" {
    // The large upstream OFL asset is provisioned by the visual test job.
    const cjk = std.Io.Dir.cwd().readFileAlloc(t.io, "src/visual_tests/fonts/noto/NotoSansCJKsc-Regular.otf", a, .limited(32 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer a.free(cjk);
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, arabic, hebrew, devanagari, cjk, tofu });
    const id = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{ "Noto Sans Arabic", "Noto Sans Hebrew", "Noto Sans Devanagari", "Noto Sans CJK SC", "GpuiVisualTofu" }) });
    const rows = [_][]const u8{ "这是一段用于测试自动换行", "的中文文本，每个汉字之间", "都可以断行。" };
    const sample = "这是一段用于测试自动换行的中文文本，每个汉字之间都可以断行。";
    var line = try layout(api, id, sample, 16);
    defer line.deinit(a);
    var wrapped = try line.wrapped(a, sample, px(192), null);
    defer wrapped.deinit(a);
    try t.expectEqual(rows.len, wrapped.rowCount());
    var offset: usize = 0;
    for (rows, 0..) |expected, i| {
        const row = wrapped.row(i);
        try t.expectEqualStrings(expected, sample[offset..row.endIndex()]);
        try t.expectEqual(@as(f32, @floatFromInt(expected.len / 3 * 16)), row.width().value);
        offset = row.endIndex();
    }
    for (line.runs.items) |part| {
        var data = (try api.fontData(part.font_id)).?;
        defer data.deinit();
        try t.expectEqualSlices(u8, cjk, data.data);
        for (part.glyphs.items()) |glyph| try t.expect(glyph.id.value != 0);
    }
}

test "Linux text_scripts private use pairs keep four distinct clusters on the format 13 face" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, arabic, hebrew, devanagari, tofu });
    const id = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{ "Noto Sans Arabic", "Noto Sans Hebrew", "Noto Sans Devanagari", "Noto Sans CJK SC", "GpuiVisualTofu" }) });
    const last = try api.fontId(font("GpuiVisualTofu"));
    const text = "private use \u{e000}\u{e001}, \u{f0000}\u{f0001}";
    var receiver: Collector = .{};
    api.setMissingGlyphSink(.{ .context = &receiver, .report_fn = Collector.receive });
    var line = try layout(api, id, text, 20);
    defer line.deinit(a);
    try t.expectEqual(0, receiver.count);
    try t.expectEqual(4, line.runs.items.len);
    for ([_]usize{ 12, 15, 20, 24 }) |index| {
        const glyph = line.glyph(line.glyphForIndex(index).?);
        try t.expectEqual(index, glyph.index);
        try t.expectEqual(last, line.fontIdForIndex(index).?);
        try t.expectEqual(1, glyph.id.value);
        try t.expect(!glyph.is_emoji);
    }
    try t.expectEqual(id, line.fontIdForIndex(18).?);
    try t.expectEqual(id, line.fontIdForIndex(19).?);
    try t.expectEqual(line.xForIndex(12).value + 12, line.xForIndex(15).value);
    try t.expectEqual(line.xForIndex(20).value + 12, line.xForIndex(24).value);
}

test "Linux Unix script preferences beat an earlier universal face and refresh cached coverage" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, tofu });
    const id = try api.fontId(font("IBM Plex Sans"));
    const last = try api.fontId(font("GpuiVisualTofu"));
    try t.expectEqual(last, (try api.fallbackFont(id, 'א', &.{})).?);
    try api.addFonts(&.{ hebrew, arabic, devanagari });
    const manual = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{ "Noto Sans Arabic", "Noto Sans Hebrew", "Noto Sans Devanagari" }) });
    const explicit_first = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{ "GpuiVisualTofu", "Noto Sans Hebrew" }) });
    try t.expectEqual(last, (try api.fallbackFont(explicit_first, 'א', &.{})).?);
    for ([_]struct { u21, []const u8, []const u8 }{
        .{ 'ש', "שלום", hebrew },
        .{ 'א', "אבגד", hebrew },
        .{ 'م', "مرحبا", arabic },
        .{ 'أ', "الأسطر", arabic },
        .{ 'ن', "نَصّ", arabic },
        .{ 'न', "नमस्ते", devanagari },
        .{ 'द', "दुनिया", devanagari },
    }) |sample| {
        const cp, const text, const file = sample;
        const selected = (try api.fallbackFont(id, cp, &.{})).?;
        try t.expect(!selected.eql(last));
        var data = (try api.fontData(selected)).?;
        defer data.deinit();
        try t.expectEqualSlices(u8, file, data.data);
        try t.expectEqual(last, (try api.fallbackFont(id, cp, &.{selected})).?);
        var shaped = try layout(api, id, text, 17.25);
        defer shaped.deinit(a);
        var configured = try layout(api, manual, text, 17.25);
        defer configured.deinit(a);
        try t.expectEqual(configured.width, shaped.width);
        try t.expectEqual(1, shaped.runs.items.len);
        try t.expectEqual(selected, shaped.runs.items[0].font_id);
        const glyphs = shaped.runs.items[0].glyphs.items();
        for (glyphs) |glyph| try t.expect(glyph.id.value != 0);
        try t.expectEqualSlices(l.ShapedGlyph, configured.runs.items[0].glyphs.items(), glyphs);
    }
}

test "Linux missing mark reshapes the full run, replaces the complete cluster and retains its neighbors" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, plex });
    const primary = try api.fontId(font("GpuiTestColor"));
    const secondary = try api.fontId(font("IBM Plex Sans"));
    const text = "mA\u{301}m";
    var line = try layout(api, primary, text, 18);
    defer line.deinit(a);
    try t.expectEqual(3, line.runs.items.len);
    try t.expectEqual(primary, line.runs.items[0].font_id);
    try t.expectEqual(secondary, line.runs.items[1].font_id);
    try t.expectEqual(primary, line.runs.items[2].font_id);
    const composed = line.runs.items[1].glyphs.items();
    try t.expectEqual(1, composed.len);
    try t.expectEqual(1, composed[0].index);
    try t.expectEqual((try api.glyphForChar(secondary, 'Á')).?, composed[0].id);
    try t.expectEqual(4, line.runs.items[2].glyphs.items()[0].index);
}

test "Linux color classification and fractional advances match the text_shaping scene" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ color, lilex });
    const id = try api.fontId(.{ .family = "GpuiTestColor", .fallbacks = .fromFonts(&.{"Lilex"}) });
    const fallback = try api.fontId(font("Lilex"));
    for ([_]f32{ 16, 32, 48 }) |size| {
        var line = try layout(api, id, "AmbAm", size);
        defer line.deinit(a);
        const advance = size * @as(f32, 0.6);
        try t.expectEqual(3, line.runs.items.len);
        var x: f32 = 0;
        for ("AmbAm", 0..) |cp, i| {
            const glyph = line.glyph(line.glyphForIndex(i).?);
            try t.expectEqual(if (i == 2) fallback else id, line.fontIdForIndex(i).?);
            try t.expectEqual(cp == 'A', glyph.is_emoji);
            try t.expectEqual(x, glyph.position.x.value);
            try t.expectEqual(0, glyph.position.y.value);
            x += advance;
        }
        try t.expectEqual(x, line.width.value);
        try t.expectEqual(size * @as(f32, 0.8), line.ascent.value);
        try t.expectEqual(size * @as(f32, 0.2), line.descent.value);
    }
}

test "Linux randomized fractional Lilex advances retain the unhinted f32 pen" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{lilex});
    const id = try api.fontId(.{ .family = "Lilex", .features = .disableLigatures() });
    var generator = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const random = generator.random();
    var digits: [96]u8 = undefined;
    for (0..64) |_| {
        const size = @as(f32, @floatFromInt(random.uintLessThan(u16, 1536))) / 16;
        const text = digits[0 .. 1 + random.uintLessThan(usize, digits.len)];
        for (text) |*byte| byte.* = '0' + random.uintLessThan(u8, 10);
        var line = try layout(api, id, text, size);
        defer line.deinit(a);
        try t.expectEqual(1, line.runs.items.len);
        const glyphs = line.runs.items[0].glyphs.items();
        try t.expectEqual(text.len, glyphs.len);
        var x: f32 = 0;
        for (glyphs, 0..) |glyph, i| {
            try t.expectEqual(i, glyph.index);
            try t.expectEqual(x, glyph.position.x.value);
            x += size * @as(f32, 0.6);
        }
        try t.expectEqual(x, line.width.value);
    }
}

test "Linux RTL placement subtracts advances from the measured right edge" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, hebrew });
    const base = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{"Noto Sans Hebrew"}) });
    const alef = (try api.fallbackFont(base, 'א', &.{})).?;
    const text = "א א א א א";
    for ([_]f32{ 12, 17.375, 20, 39.75 }) |size| {
        var line = try layout(api, base, text, size);
        defer line.deinit(a);
        try expectClusters(&line, &.{ 12, 11, 9, 8, 6, 5, 3, 2, 0 });
        var x = line.width.value;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepointSlice()) |bytes| {
            const index = it.i - bytes.len;
            const space = bytes[0] == ' ';
            const face = if (space) base else alef;
            const units: f32 = if (space) 236 else 632;
            x -= size * (units / 1000);
            try t.expectEqual(face, line.fontIdForIndex(index).?);
            try t.expectEqual(x, line.xForIndex(index).value);
        }
        try close(0, x);
    }
}

test "Linux mixed metadata retains kerning, programming ligatures and automatic fallback features" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex, color });
    const base = try api.fontId(font("IBM Plex Sans"));
    const same = try api.fontId(.{ .family = "IBM Plex Sans", .fallbacks = .fromFonts(&.{"Lilex"}) });
    var kerned = try layout(api, base, "AV", 28);
    defer kerned.deinit(a);
    var mixed = try api.layoutLine(a, "AV", px(28), &.{ run(base, 1), run(same, 1) });
    defer mixed.deinit(a);
    try t.expectEqual(2, mixed.runs.items.len);
    try t.expectEqual(same, mixed.fontIdForIndex(1).?);
    try t.expectEqual(kerned.width, mixed.width);
    try t.expectEqual(kerned.xForIndex(1), mixed.xForIndex(1));
    const no_kern = try api.fontId(.{ .family = "IBM Plex Sans", .features = .init(&.{.{ .tag = .expectValid("kern".*), .value = 0 }}) });
    var separate = try layout(api, no_kern, "AV", 28);
    defer separate.deinit(a);
    try t.expect(separate.width.value > kerned.width.value);

    const mono = try api.fontId(font("Lilex"));
    const plain = try api.fontId(.{ .family = "Lilex", .features = .disableLigatures() });
    for ([_][]const u8{ "->", "!=", "=>" }) |pair| {
        var enabled = try layout(api, mono, pair, 18);
        defer enabled.deinit(a);
        var disabled = try layout(api, plain, pair, 18);
        defer disabled.deinit(a);
        const glyphs = disabled.runs.items[0].glyphs.items();
        try t.expectEqual(pair.len, glyphs.len);
        for (glyphs, pair) |glyph, cp| try t.expectEqual((try api.glyphForChar(plain, cp)).?, glyph.id);
        const active = enabled.runs.items[0].glyphs.items();
        try t.expect(active.len != glyphs.len or !active[0].id.eql(glyphs[0].id) or !active[1].id.eql(glyphs[1].id));
    }

    var isolated = try init();
    defer isolated.deinit();
    try isolated.addFonts(&.{ color, features });
    const target = try isolated.fontId(font("GpuiTestFeatures"));
    const source = try isolated.fontId(.{ .family = "GpuiTestColor", .features = .init(&.{.{ .tag = .expectValid("dlig".*), .value = 1 }}) });
    var automatic = try layout(isolated.platform(), source, "i", 18);
    defer automatic.deinit(a);
    try t.expectEqual(target, automatic.fontIdForIndex(0).?);
    const nominal = (try isolated.glyphForChar(target, 'i')).?;
    try t.expect(!nominal.eql(automatic.runs.items[0].glyphs.items()[0].id));
}

test "Linux metrics use raw design values and explicit run heights before fallback ink" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ plex, lilex, color, arabic });
    const ibm = try api.fontId(font("IBM Plex Sans"));
    const mono = try api.fontId(font("Lilex"));
    for ([_]Id{ ibm, mono }, [_]f32{ -95, -140 }) |id, underline| {
        const metrics = try api.fontMetrics(id);
        try t.expectEqual(1000, metrics.units_per_em);
        try t.expectEqual(1025, metrics.ascent);
        try t.expectEqual(-275, metrics.descent);
        try t.expectEqual(0, metrics.line_gap);
        try t.expectEqual(underline, metrics.underline_position);
        try t.expectEqual(60, metrics.underline_thickness);
        try t.expectEqual(516, metrics.x_height);
        try t.expectEqual(698, metrics.cap_height);
        const size: f32 = 13.375;
        var line = try layout(api, id, "السطر", size);
        defer line.deinit(a);
        try t.expectEqual(metrics.ascentPx(px(size)), line.ascent);
        try t.expectEqual(-metrics.descentPx(px(size)).value, line.descent.value);
    }
    // A default (no explicit run) takes its metrics from the faces used.
    var automatic = try api.layoutLine(a, "مرحبا", px(20), &.{});
    defer automatic.deinit(a);
    const actual = try api.fontMetrics(automatic.runs.items[0].font_id);
    try t.expectEqual(actual.ascentPx(px(20)), automatic.ascent);
    try t.expectEqual(-actual.descentPx(px(20)).value, automatic.descent.value);
}

test "Linux format 13 fallback uses unassigned hints at all four text_scripts scales" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{ tofu, regular, plex });
    const id = try api.fontId(font("GpuiVisualTofu"));
    const mapped = try api.fontId(font("GpuiTestFallback"));
    const instructed = try api.fontId(font("IBM Plex Sans"));
    try t.expect((try backend.state.get(mapped)).face.scaler_data == null);
    try t.expect((try backend.state.get(instructed)).face.scaler_data == null);
    const scaler = (try backend.state.get(id)).face.scaler_data.?;
    var key = try keyFor(api, id, 0xe000, 20);
    // Hinted outer stems in 26.6 at zero phase. Sampling the first
    // scanline checks both horizontal hinting and the top alignment.
    const Row = struct { scale: f32, left: i32, right: i32, top: i32 };
    for ([_]Row{
        .{ .scale = 1, .left = 116, .right = 694, .top = 896 },
        .{ .scale = 1.25, .left = 128, .right = 832, .top = 1120 },
        .{ .scale = 1.5, .left = 155, .right = 997, .top = 1344 },
        .{ .scale = 2, .left = 197, .right = 1337, .top = 1792 },
    }) |row| {
        key.scale_factor = row.scale;
        const box = try api.glyphRasterBounds(key);
        var image = try api.rasterizeGlyph(a, key, box);
        defer image.deinit(a);
        const height = (row.top + 63) >> 6;
        const width = ((row.right + 63) >> 6) - (row.left >> 6);
        try t.expectEqual(row.left >> 6, box.origin.x.value);
        try t.expectEqual(-height, box.origin.y.value);
        try t.expectEqual(width, box.size.width.value);
        try t.expectEqual(height, box.size.height.value);
        for (image.data[0..@intCast(width)], 0..) |alpha, i| {
            const x = ((row.left >> 6) + @as(i32, @intCast(i))) * 64;
            const dx = @min(x + 64, row.right) - @max(x, row.left);
            const dy = row.top - (height - 1) * 64;
            try t.expectEqual(@as(u8, @intCast(@min(255, (dx * dy) >> 4))), alpha);
        }
        try t.expect((try backend.state.get(id)).face.scaler_data.?.asRef().bytes.ptr == scaler.asRef().bytes.ptr);
    }
    try t.expectEqual(key.glyph_id, (try api.glyphForChar(id, 0xf0001)).?);
    var data = (try api.fontData(id)).?;
    defer data.deinit();
    try t.expectEqualSlices(u8, tofu, data.data);
}

test "Linux many-to-one Unicode maps keep independent outlines and supplementary-plane coverage" {
    // Reuse real outlines with three distinct glyph IDs and disjoint
    // ranges. A scaler-only substitution must never enter the shaper.
    const ot = @import("../font/opentype.zig");
    var bytes = regular[0..regular.len].*;
    const table = ot.Directory.init(&bytes, 0).?.table("cmap".*).?;
    const start = @intFromPtr(table.ptr) - @intFromPtr(&bytes);
    const cmap = bytes[start..][0..table.len];
    try t.expect(cmap.len >= 64);
    @memcpy(cmap[0..12], &[_]u8{ 0, 0, 0, 1, 0, 3, 0, 10, 0, 0, 0, 12 });
    const words = [_]u32{
        13 << 16, 52,   0,       3,
        0x20,     0x20, 1,       'a',
        'z',      2,    0xf0000, 0xffffd,
        3,
    };
    for (words, 0..) |word, i| std.mem.writeInt(u32, cmap[12 + 4 * i ..][0..4], word, .big);
    var retained = blk: {
        var backend = try init();
        defer backend.deinit();
        const api = backend.platform();
        try api.addFonts(&.{&bytes});
        const id = try api.fontId(font("GpuiTestFallback"));
        const view = (try backend.state.get(id)).face.scaler_data.?;
        const filtered = ot.Directory.init(view.asRef().bytes, 0).?.table("cmap".*).?;
        try t.expectEqual(1, ot.be16(filtered, 2));
        try t.expectEqual(12, ot.be16(filtered, 12));
        try t.expectEqual(0, ot.be32(filtered, 24));
        try t.expect(try api.glyphForChar(id, 'A') == null);
        try t.expectEqual(1, (try api.glyphForChar(id, ' ')).?.value);
        for ([_]u21{ 'a', 'm', 'z', 0xf0000, 0xf0081, 0xffffd }) |cp| {
            const key = try keyFor(api, id, cp, 27);
            try t.expectEqual(@as(u32, if (cp < 128) 2 else 3), key.glyph_id.value);
            var image = try api.rasterizeGlyph(a, key, try api.glyphRasterBounds(key));
            defer image.deinit(a);
            try t.expect(image.data.len > 0);
        }
        var line = try layout(api, id, "m\u{f0000}z", 27);
        defer line.deinit(a);
        for ([_]usize{ 0, 1, 5 }, [_]u32{ 2, 3, 2 }) |index, glyph| {
            try t.expectEqual(glyph, line.glyph(line.glyphForIndex(index).?).id.value);
        }
        break :blk (try api.fontData(id)).?;
    };
    defer retained.deinit();
    try t.expectEqualSlices(u8, &bytes, retained.data);
}

fn registerAutohintFace(allocator: std.mem.Allocator) !void {
    var backend = try Linux.initWithoutSystemFonts(allocator, t.io, "GpuiTestFormat13");
    defer backend.deinit();
    var collection: [24 + format13.len + regular.len + tofu.len]u8 = undefined;
    makeCollection(&collection, &.{ format13, regular, tofu });
    try backend.platform().addFonts(&.{&collection});
    const faces = backend.state.custom.items;
    try t.expectEqual(3, faces.len);
    try t.expect(faces[1].scaler_data == null);
    const left = faces[0].scaler_data.?.asRef().bytes;
    const right = faces[2].scaler_data.?.asRef().bytes;
    try t.expectEqual(left.ptr, right.ptr);
    try t.expectEqual(collection.len, left.len);
    try t.expectEqualSlices(u8, &collection, faces[0].file.data);
    const ot = @import("../font/opentype.zig");
    for ([_]u32{ 0, 2 }) |index| {
        const cmap = ot.Directory.init(left, index).?.table("cmap".*).?;
        try t.expectEqual(12, ot.be16(cmap, 12));
        try t.expectEqual(0, ot.be32(cmap, 24));
    }
}

test "Linux scaler shares one filtered TTC across affected faces and rolls back on allocation failure" {
    try t.checkAllAllocationFailures(a, registerAutohintFace, .{});
}

test "Linux text_wrap preserves the kerning before an ellipsis and resets it for the suffix" {
    const TruncateFrom = @import("../line_wrapper.zig").TruncateFrom;
    var backend = try init();
    defer backend.deinit();
    var system = try ts.TextSystem.init(a, t.io, backend.platform());
    defer system.deinit();
    try system.addFonts(&.{plex});
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const text = "The quick brown fox jumps over the lazy dog near the riverbank.";
    const runs = [_]f.TextRun{.{ .font = font("IBM Plex Sans"), .len = text.len }};
    const size = px(13);
    var handle = try system.lineWrapper(runs[0].font, size);
    defer handle.deinit();
    const Case = struct { direction: TruncateFrom, result: []const u8, start: usize, units: f32 };
    // IBM Plex Sans kerns f… by -30 units. The break after … suppresses
    // the +5 for …a and -45 for …v, including on an unwrapped line.
    for ([_]Case{
        .{ .direction = .start, .result = "…azy dog near the riverbank.", .start = "…".len, .units = 803 },
        .{ .direction = .middle, .result = "The quick brown f…verbank.", .start = "The quick brown f…".len, .units = 8755 },
    }) |case| {
        var cut = try handle.wrapper.truncateLine(text, px(170), "…", &runs, case.direction);
        defer cut.deinit(a);
        try t.expectEqualStrings(case.result, cut.text);
        const lines = try window.shapeText(cut.text, size, cut.runs, null, null);
        defer ts.WrappedLine.deinitMany(a, lines);
        try t.expectEqual(1, lines.len);
        const line = lines[0].layout.unwrapped_layout;
        const x = line.xForIndex(case.start).value;
        try t.expectApproxEqAbs(size.value * (case.units / 1000), x, 0.0001);
        // Splitting at the break must not disable kerning within the
        // remaining word. Compare all suffix positions to a fresh shape.
        const suffix = cut.text[case.start..];
        var alone = try layout(backend.platform(), handle.wrapper.font_id, suffix, size.value);
        defer alone.deinit(a);
        for (suffix, 0..) |_, i| {
            try t.expectApproxEqAbs(x + alone.xForIndex(i).value, line.xForIndex(case.start + i).value, 0.0001);
        }
    }
}

test "Linux text_baselines keeps Lilex 16 on the half-pixel boundary at fractional scales" {
    const grid = @import("../layout/rounding.zig");
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{lilex});
    const id = try api.fontId(font("Lilex"));
    var line = try layout(api, id, "Mono", 16);
    defer line.deinit(a);
    // GPUI normalizes the metrics to ems before scaling. Multiplying
    // the design ascent by (size / em) instead moves the 1.25× row one
    // pixel up because the measured baseline becomes 23.5000019.
    try t.expectEqual(px(16.4), line.ascent);
    try t.expectEqual(px(4.4), line.descent);
    const logical = g.phi().toPixels(.from(px(16)), px(16));
    for ([_]f32{ 1, 1.25, 1.5, 2 }, [_]f32{ 19, 23.5, 28.5, 38 }, [_]f32{ 19, 23, 28, 38 }) |scale, expected, snapped| {
        const height = px(grid.roundToDevicePixel(logical.value, scale) / scale);
        const baseline = line.baselineOffset(height);
        try t.expectEqual(expected, baseline.value * scale);
        try t.expectEqual(snapped, grid.roundToDevicePixel(baseline.value, scale));
    }
}

test "Linux scaler keeps a usable format 4 mapping when the shaper prefers format 13" {
    const ot = @import("../font/opentype.zig");
    var bytes = axis.*;
    const table = ot.Directory.init(&bytes, 0).?.table("cmap".*).?;
    const start = @intFromPtr(table.ptr) - @intFromPtr(&bytes);
    const cmap = bytes[start..][0..table.len];
    try t.expectEqual(92, cmap.len);
    const records = [_]u16{
        0,   2,      3,                 1, 0, 20, 3, 10,  0,      52,
        // The BMP map has one letter m -> glyph 5 and the sentinel.
        4,   32,     0,                 4, 4, 1,  0, 'm', 0xffff, 0,
        'm', 0xffff, 0x10000 - 'm' + 5, 1, 0, 0,
    };
    for (records, 0..) |word, i| std.mem.writeInt(u16, cmap[2 * i ..][0..2], word, .big);
    const full = [_]u32{ 13 << 16, 40, 0, 2, 32, 126, 2, 0xf0000, 0xffffd, 3 };
    for (full, 0..) |word, i| std.mem.writeInt(u32, cmap[52 + 4 * i ..][0..4], word, .big);
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{&bytes});
    const id = try api.fontId(font("GpuiTestWeightAxis"));
    try t.expectEqual(2, (try api.glyphForChar(id, 'm')).?.value);
    try t.expectEqual(3, (try api.glyphForChar(id, 0xf0000)).?.value);
    const view = (try backend.state.get(id)).face.scaler_data.?;
    const filtered = ot.Directory.init(view.asRef().bytes, 0).?.table("cmap".*).?;
    try t.expectEqualSlices(u8, cmap[0..12], filtered[0..12]);
    try t.expectEqual(0xffff, ot.be16(filtered, 12));
    try t.expectEqualSlices(u8, cmap[14..], filtered[14..]);
}

test "Linux fractional primary weights resolve before rounding across a font generation" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();

    const family = "GpuiTestFallback";
    const request = f.Font{ .family = family, .weight = .init(500.25) };
    const runs = [_]f.TextRun{.{ .font = request, .len = 1 }};
    try system.addFonts(&.{regular});
    const normal = try api.fontId(font(family));
    var before = try window.shapeLine("y", px(16), &runs, null);
    defer before.deinit();
    try t.expectEqual(normal, before.layout.fontIdForIndex(0).?);

    // font-kit selects from the original f32. The split at 500 is
    // observable even when both requests round to the same u16.
    try system.addFonts(&.{bold});
    const heavy = try api.fontId(font(family).bold());
    try t.expect(!normal.eql(heavy));
    for ([_]f32{ 499.75, 500, 500.25, 501, 500, 500.25 }, [_]Id{ normal, normal, heavy, heavy, normal, heavy }) |weight, expected| {
        try t.expectEqual(expected, try window.resolveFont(.{ .family = family, .weight = .init(weight) }));
    }
    var after = try window.shapeLine("y", px(16), &runs, null);
    defer after.deinit();
    try t.expectEqual(heavy, after.layout.fontIdForIndex(0).?);
    try t.expectEqual(normal, before.layout.fontIdForIndex(0).?);
}

test "Linux measures missing OS/2 version 1 cap and x heights in design units" {
    var backend = try init();
    defer backend.deinit();
    const api = backend.platform();
    try api.addFonts(&.{@embedFile("../apple_text/fixtures/GpuiTestOS2Version1.ttf")});
    const metrics = try api.fontMetrics(try api.fontId(font("GpuiTestOS2Version1")));
    try t.expectEqual(700, metrics.cap_height);
    try t.expectEqual(500, metrics.x_height);
}
