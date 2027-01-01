//! Regression cases from GPUI svg_renderer.rs and elements/svg.rs.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const s = @import("../svg_renderer.zig");
const ts = @import("../text_system.zig");
const atlas = @import("../atlas.zig");
const size = atlas.deviceSize;
const fs = @import("../file_system.zig");

const square = "<svg width='2' height='2'><rect width='1' height='1' fill='red'/><rect x='1' width='1' height='1' fill='blue'/></svg>";

test "SVG raster retains a document and averages premultiplied samples" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var image = try renderer.renderSingleFrame(square, 1);
    defer image.deinit();
    try t.expect(image.hasSvg());
    try t.expectEqual(size(4, 4), image.size(0));
    const raster = try image.rasterizeForPaint(size(1, 1));
    defer raster.deinit();
    for ([_]usize{ 0, 2 }) |i| try t.expect(raster.bytes[i] >= 127 and raster.bytes[i] <= 129);
    try t.expectEqual(0, raster.bytes[1]);
    try t.expectEqual(128, raster.bytes[3]);
    const mask = (try renderer.renderAlphaMask("square", square, size(12, 9), .init(6))).?;
    defer mask.deinit();
    try t.expectEqual(size(6, 6), mask.size);
    try t.expectEqual(255, mask.bytes[0]);
    try t.expectEqual(0, mask.bytes[35]);
    try t.expectEqual(0, try renderer.measureTextWidth("abc", .{ .family = "Unknown", .size = 20 }));
}

test "SVG GPUI width, exact and logical sizes preserve device caps and the far edge" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var svg = try renderer.parseSvg("<svg width='24pt' height='12pt'><rect width='32' height='16'/></svg>");
    defer svg.deinit();
    try t.expectEqual(32, svg.intrinsicSize().width);
    var width = try renderer.renderParsed(&svg, .{ .size = size(24, 24) });
    defer width.deinit();
    try t.expectEqual(size(24, 12), width.size(0));
    try t.expect(!width.hasSvg());
    var scaled = try renderer.renderParsed(&svg, 1.5);
    defer scaled.deinit();
    try t.expectEqual(size(96, 48), scaled.size(0));
    try t.expectEqual(2, scaled.scale_factor);
    try t.expectError(error.InvalidSize, renderer.renderParsed(&svg, .{ .exact_size = size(0, 10_000) }));
    try t.expectError(error.InvalidSize, svg.renderAlphaMask(size(20, 0), .init(140)));
    try t.expectError(error.InvalidSize, svg.renderAlphaMask(size(20, 10), .init(0)));
    try t.expectError(error.InvalidSize, svg.intoImage(std.math.nan(f32)));
    try t.expectError(error.InvalidSize, svg.intoImage(-1));
    const mask = try svg.renderAlphaMask(size(2000, 32), .init(31));
    defer mask.deinit();
    try t.expectEqual(size(31, 15), mask.size);

    for ([_]atlas.DeviceSize{ size(1, 10_000), size(10_000, 1) }, [_]atlas.DeviceSize{ size(1, 8192), size(8192, 1) }) |requested, expected| {
        var image = try renderer.renderParsed(&svg, s.SvgSize{ .exact_size = requested });
        defer image.deinit();
        try t.expectEqual(expected, image.size(0));
    }
    var thin = try renderer.parseSvg("<svg width='2' height='10000'><rect x='1.3' width='0.7' height='10000'/></svg>");
    defer thin.deinit();
    var image = try renderer.renderParsed(&thin, .{ .exact_size = size(2, 10000) });
    defer image.deinit();
    try t.expectEqual(size(1, 8192), image.size(0));
    try t.expect(image.asBytes(0).?[3] > 0);
}

test "SVG GPUI supersampling budget and unsampled BGRA" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var wide = try renderer.parseSvg("<svg width='512' height='128'><rect width='.5' height='.5'/><rect x='.5' y='.5' width='.5' height='.5'/></svg>");
    defer wide.deinit();
    const wide_tile = try wide.rasterizeForPaint(size(512, 128));
    defer wide_tile.deinit();
    try t.expectEqual(size(512, 128), wide_tile.size);
    try t.expectEqual(128, wide_tile.bytes[3]);
    var svg = try renderer.parseSvg(square);
    defer svg.deinit();
    const tile = try svg.rasterizeForPaint(size(257, 300));
    defer tile.deinit();
    try t.expectEqual(size(257, 300), tile.size);
    try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, tile.bytes[0..4]);
}

test "SVG GPUI displacement map with a layer wider than the filter region" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var image = try renderer.renderSingleFrame(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="800" height="533.333">
        \\<filter id="f" x="-5" y="-5" width="100%" height="100%" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB">
        \\<feFlood flood-color="#808080" result="map"/>
        \\<feDisplacementMap in="SourceGraphic" in2="map" scale="5" xChannelSelector="R" yChannelSelector="G"/>
        \\</filter><rect width="8" height="8" transform="translate(557.05 436.333)" filter="url(#f)"/></svg>
    , 1);
    defer image.deinit();
    try t.expectEqual(size(1600, 1066), image.size(0));
    try t.expectEqual(255, image.asBytes(0).?[(880 * 1600 + 1122) * 4 + 3]);
}

test "SVG path, group transform, CSS, gradient, clip and mask" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var svg = try renderer.parseSvg(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 16">
        \\<defs>
        \\ <linearGradient id="colors"><stop offset="0" stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient>
        \\ <clipPath id="clip"><rect width="24" height="12"/></clipPath>
        \\ <mask id="mask"><rect width="24" height="8" fill="white"/></mask>
        \\</defs>
        \\<style>.grad { fill: url(#colors); }</style>
        \\<g transform="translate(4 2)" clip-path="url(#clip)" mask="url(#mask)">
        \\<path class="grad" d="M0,0 H24 V16 H0 Z"/>
        \\</g></svg>
    );
    defer svg.deinit();
    const raster = try svg.rasterizeForPaint(size(32, 16));
    defer raster.deinit();
    const pixel = std.mem.bytesAsSlice([4]u8, raster.bytes);
    try t.expectEqual(0, pixel[0][3]);
    try t.expectEqual(255, pixel[32 * 4 + 5][3]);
    try t.expect(pixel[32 * 4 + 5][2] > 220);
    try t.expect(pixel[32 * 4 + 26][0] > 220);
    try t.expectEqual(0, pixel[32 * 11 + 5][3]);
    try t.expectEqual(0, pixel[32 * 4 + 29][3]);
}

test "SVG embedded bitmap is decoded once and not rerasterized for paint" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var image = try renderer.renderSingleFrame(
        \\<svg width="4" height="4"><image width="4" height="4"
        \\ href="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="/></svg>
    , 1);
    defer image.deinit();
    try t.expect(!image.hasSvg());
    try t.expectEqual(255, image.asBytes(0).?[(8 * 4 + 4) * 4 + 3]);
}

const linked =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="32" height="16">
    \\<image href="tile.svg" width="16" height="16"/>
    \\<image href="./tile.svg" x="16" width="16" height="16"/>
    \\<image href="missing.png" width="16" height="16"/>
    \\<image href="https://example.com/image.png" width="16" height="16"/>
    \\<image href="file:///system/icon.svg" width="16" height="16"/>
    \\<image href="//server/path" width="16" height="16"/>
    \\</svg>
;
const child =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16">
    \\<rect width="8" height="16"/>
    \\<image href="nested.svg" width="16" height="16"/>
    \\</svg>
;
const Files = struct {
    count: usize = 0,
    denied: usize = 0,
    pub fn read(self: *Files, allocator: std.mem.Allocator, path: []const u8, limit: fs.ReadLimit) ![]u8 {
        self.count += 1;
        if (std.mem.eql(u8, path, "virtual/icon.svg") and limit == .unlimited) return allocator.dupe(u8, linked);
        if (std.mem.eql(u8, path, "virtual" ++ std.fs.path.sep_str ++ "tile.svg") and limit.bytes == 128 * 1024 * 1024) return allocator.dupe(u8, child);
        if (std.mem.eql(u8, path, "virtual" ++ std.fs.path.sep_str ++ "missing.png") and limit.bytes == 128 * 1024 * 1024 - child.len) return error.FileNotFound;
        self.denied += 1;
        return error.AccessDenied;
    }
};
test "SVG references require explicit access, enforce budget order and stop at nested documents" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var files: Files = .{};
    var untrusted = try renderer.parseSvg(linked);
    defer untrusted.deinit();
    const empty = try untrusted.renderAlphaMask(size(32, 16), .init(2048));
    defer empty.deinit();
    try t.expect(std.mem.allEqual(u8, empty.bytes, 0));
    var trusted = try renderer.loadSvg("virtual/icon.svg", .init(&files));
    defer trusted.deinit();
    const mask = try trusted.renderAlphaMask(size(32, 16), .init(2048));
    defer mask.deinit();
    try t.expectEqual(3, files.count);
    try t.expectEqual(0, files.denied);
    for (mask.bytes, 0..) |alpha, i| try t.expectEqual(@as(u8, if (i % 16 < 8) 255 else 0), alpha);
}

test "SVG reference count is capped at 64 distinct files even if denied" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var files: Files = .{};
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(a);
    try doc.appendSlice(a, "<svg width='1' height='1'>");
    for (0..73) |i| try doc.print(a, "<image width='1' height='1' href='denied-{d}.png'/>", .{i});
    try doc.appendSlice(a, "</svg>");
    var parsed = try renderer.prepareSvg(doc.items, "icons/file.svg", .init(&files));
    defer parsed.deinit();
    try t.expectEqual(64, files.denied);
}

test "SVG native text uses platform faces and survives renderer release" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const Font = s.SvgTextFont{ .family = "Missing, monospace", .size = 40 };
    var parsed = blk: {
        var native = @import("../apple_text.zig").AppleTextSystem.init(a, t.io);
        defer native.deinit();
        var system = try ts.TextSystem.init(a, t.io, native.platform());
        defer system.deinit();
        var renderer = s.SvgRenderer.init(a, .empty, &system);
        defer renderer.deinit();
        const m = try renderer.measureTextWidth("M", Font);
        try t.expect(m > 0);
        try t.expectApproxEqAbs(m * 4, try renderer.measureTextWidth("MMMM", Font), 0.01);
        try t.expectEqual(m, try renderer.measureTextWidth("M\u{200b}", Font));
        try t.expect(try renderer.measureTextWidth("<&\"\x01>", Font) > m);
        break :blk try renderer.parseSvg("<svg width='200' height='50'><text x='1' y='40' font-family='Missing, monospace' font-size='40'>MM</text></svg>");
    };
    defer parsed.deinit();
    const mask = try parsed.renderAlphaMask(size(200, 50), .init(200));
    defer mask.deinit();
    try t.expect(!std.mem.allEqual(u8, mask.bytes, 0));
}

test "SVGZ from GPUI inflates and malformed gzip returns an error" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    const gzip = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xb3, 0x29, 0x2e, 0x4b,
        0x57, 0xa8, 0xc8, 0xcd, 0xc9, 0x2b, 0xb6, 0x55, 0xca, 0x28, 0x29, 0x29, 0xb0, 0xd2,
        0xd7, 0x2f, 0x2f, 0x2f, 0xd7, 0x2b, 0x37, 0xd6, 0xcb, 0x2f, 0x4a, 0xd7, 0x37, 0x32,
        0x30, 0x30, 0xd0, 0x07, 0xaa, 0x50, 0x52, 0x28, 0xcf, 0x4c, 0x29, 0xc9, 0xb0, 0x55,
        0x32, 0x56, 0x52, 0xc8, 0x48, 0xcd, 0x4c, 0xcf, 0x28, 0xb1, 0x55, 0x32, 0x52, 0xd2,
        0xb7, 0x03, 0x00, 0x25, 0x08, 0xdc, 0x66, 0x3e, 0x00, 0x00, 0x00,
    };
    var image = try renderer.renderSingleFrame(&gzip, 1);
    defer image.deinit();
    try t.expectEqual(size(6, 4), image.size(0));
    try t.expectError(error.InvalidGzip, renderer.parseSvg(gzip[0..11]));
}

test "SVG resolves generic families, preserves styles and draws a format 13 glyph in a mixed run" {
    const f = @import("../font.zig");
    const platform = struct {
        fn generic(_: *anyopaque, family: ts.GenericFontFamily) ?[]const u8 {
            return if (family == .monospace) "Boxes" else null;
        }
        fn select(_: *anyopaque, d: f.Font) anyerror!f.FontId {
            if (!std.mem.eql(u8, d.family, "Boxes") or d.style != .italic or !d.weight.eql(.BOLD)) return error.FontUnavailable;
            return .init(1);
        }
        fn data(_: *anyopaque, id: f.FontId) anyerror!?ts.FontData {
            return try ts.FontData.init(a, if (id.value == 1) @embedFile("../apple_text/fixtures/GpuiTestFallback-Regular.ttf") else @embedFile("../apple_text/fixtures/GpuiTestFormat13.ttf"), 0);
        }
        fn glyph(_: *anyopaque, id: f.FontId, ch: u21) anyerror!?f.GlyphId {
            if (id.value == 1 and ch >= 0xE000) return null;
            return .init(1);
        }
        fn fallback(_: *anyopaque, _: f.FontId, ch: u21, excluded: []const f.FontId) anyerror!?f.FontId {
            if (ch >= 0xE000 and excluded.len == 1) return .init(2);
            return null;
        }
    };
    var noop: ts.NoopTextSystem = .{};
    var api: ts.PlatformTextSystem = .init(&noop);
    var table = api.vtable.*;
    table.genericFontFamily = platform.generic;
    table.fontId = platform.select;
    table.fontData = platform.data;
    table.glyphForChar = platform.glyph;
    table.fallbackFont = platform.fallback;
    api.vtable = &table;
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    const font: s.SvgTextFont = .{ .family = "Missing, monospace", .weight = "bold", .style = "italic", .size = 40 };
    try t.expectApproxEqAbs(@as(f32, 48), try renderer.measureTextWidth("m\u{e087}", font), 0.01);
    var parsed = try renderer.parseSvg(
        \\<svg width="60" height="50"><text x="1" y="40" font-family="Missing, monospace"
        \\ font-size="40" font-weight="bold" font-style="italic">m&#xe087;</text></svg>
    );
    defer parsed.deinit();
    const mask = try parsed.renderAlphaMask(size(60, 50), .init(60));
    defer mask.deinit();
    try t.expectEqual(255, mask.bytes[60 * 20 + 10]);
    try t.expectEqual(255, mask.bytes[60 * 20 + 34]);
    try t.expectEqual(0, mask.bytes[60 * 20 + 23]);
}

test "SVG unavailable resources leave sibling vectors visible without script evaluation" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    try t.expectError(error.InvalidSize, renderer.parseSvg("<svg width='0' height='4'/>"));
    var parsed = try renderer.parseSvg(
        \\<svg width="8" height="8"><script>throw 1</script>
        \\<image href="data:image/svg+xml,%3Cbogus%3E" width="8" height="8"/>
        \\<image href="data:unknown/broken;base64,invalid!" width="8" height="8"/>
        \\<text x="0" y="8" font-family="Unavailable">ignored</text>
        \\<rect width="4" height="4"/></svg>
    );
    defer parsed.deinit();
    const mask = try parsed.renderAlphaMask(size(8, 8), .init(1024));
    defer mask.deinit();
    try t.expectEqual(255, mask.bytes[0]);
    try t.expectEqual(0, mask.bytes[63]);
    const Width = struct {
        pub fn call(_: @This(), doc: *const s.ParsedSvg) !f32 {
            return doc.intrinsicSize().width;
        }
    };
    try t.expectEqual(8, (try renderer.withSvg(f32, "", .{ .parsed = &parsed }, Width{})).?);
    try t.expect(try renderer.withSvg(f32, "missing", .embedded, Width{}) == null);
}

test "SVG parsed handles can be retained after the source and renderer are gone" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var parsed = blk: {
        var renderer = s.SvgRenderer.init(a, .empty, &system);
        defer renderer.deinit();
        const owned = try a.dupe(u8, square);
        defer a.free(owned);
        var original = try renderer.parseSvg(owned);
        defer original.deinit();
        break :blk original.clone();
    };
    defer parsed.deinit();
    const pixel = try parsed.rasterizeForPaint(size(2, 2));
    defer pixel.deinit();
    try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 255, 0, 0, 255 }, pixel.bytes[0..8]);
}

// Mirror the real faces in gpui_visual_tests::scenes::images::TEXT_SVG
// without depending on a host font database or a desktop session.
const SvgFontFixture = struct {
    const f = @import("../font.zig");
    fn select(_: *anyopaque, descriptor: f.Font) anyerror!f.FontId {
        if (std.mem.eql(u8, descriptor.family, "Without Data")) return .init(99);
        if (std.mem.eql(u8, descriptor.family, "IBM Plex Sans")) return .init(1);
        if (std.mem.eql(u8, descriptor.family, "Lilex")) return .init(2);
        return error.FontUnavailable;
    }
    fn data(_: *anyopaque, id: f.FontId) anyerror!?ts.FontData {
        const file: []const u8 = switch (id.value) {
            1 => @embedFile("../visual_tests/fonts/ibm-plex-sans/IBMPlexSans-Regular.ttf"),
            2 => @embedFile("../visual_tests/fonts/lilex/Lilex-Regular.ttf"),
            3 => @embedFile("../apple_text/fixtures/GpuiTestFormat13.ttf"),
            else => return null,
        };
        return try ts.FontData.init(a, file, 0);
    }
    fn fallback(_: *anyopaque, id: f.FontId, ch: u21, excluded: []const f.FontId) anyerror!?f.FontId {
        if (id.value != 1 or excluded.len == 0 or excluded[0].value != 1) return null;
        if (ch == '│' and excluded.len == 1) return .init(2);
        if (ch == 0xe087 and excluded.len == 2 and excluded[1].value == 2) return .init(3);
        // A host returning an already tried face ends the search.
        return .init(1);
    }

    const options = s.SvgTextFont{ .family = "IBM Plex Sans, Lilex", .size = 16 };
    const svg_start = "<svg width='120' height='48' font-size='16' font-family='IBM Plex Sans, Lilex' text-anchor='middle'>";
    fn compare(renderer: *s.SvgRenderer, comptime sample: []const u8, comptime control: []const u8) !void {
        var parsed = try renderer.parseSvg(svg_start ++ sample ++ "</svg>");
        defer parsed.deinit();
        var reference = try renderer.parseSvg(svg_start ++ control ++ "</svg>");
        defer reference.deinit();
        for ([_]i32{ 120, 150, 180, 240 }) |width| {
            const mask = try parsed.renderAlphaMask(size(width, 48), .init(512));
            defer mask.deinit();
            const expected = try reference.renderAlphaMask(size(width, 48), .init(512));
            defer expected.deinit();
            try t.expect(!std.mem.allEqual(u8, expected.bytes, 0));
            try t.expectEqualSlices(u8, expected.bytes, mask.bytes);
        }
    }
};

test "SVG TrueType outlines preserve half-unit points at fractional device scales" {
    var noop: ts.NoopTextSystem = .{};
    var api: ts.PlatformTextSystem = .init(&noop);
    var table = api.vtable.*;
    table.fontId = SvgFontFixture.select;
    table.fontData = SvgFontFixture.data;
    api.vtable = &table;
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();
    var parsed = try renderer.parseSvg(
        \\<svg width="80" height="16" font-family="IBM Plex Sans" font-size="16">
        \\<text x="40" y="13" text-anchor="middle">WiMi 012</text></svg>
    );
    defer parsed.deinit();

    // Unpadded alpha CRCs for the embedded IBM Plex Sans Regular. The
    // reference draws read-fonts 0.47.0 unscaled quadratic outlines with
    // tiny-skia 0.12.0, winding fill, at 2x the four device scale factors.
    const checksums = [_]u32{ 0x9d67314e, 0x4557e148, 0xd5bb8fc9, 0x817f8e79 };
    for ([_]i32{ 160, 200, 240, 320 }, checksums) |width, expected| {
        const mask = try parsed.renderAlphaMask(size(width, @divExact(width, 5)), .init(512));
        defer mask.deinit();
        try t.expectEqual(expected, std.hash.Crc32.hash(mask.bytes));
    }
}

test "SVG chunk fallback selects a complete face across tspan boundaries and measures the resulting advances" {
    const fixture = SvgFontFixture;
    var noop: ts.NoopTextSystem = .{};
    var api: ts.PlatformTextSystem = .init(&noop);
    var table = api.vtable.*;
    table.fontId = fixture.select;
    table.fontData = fixture.data;
    table.fallbackFont = fixture.fallback;
    api.vtable = &table;
    var system = try ts.TextSystem.init(a, t.io, api);
    defer system.deinit();
    var renderer = s.SvgRenderer.init(a, .empty, &system);
    defer renderer.deinit();

    // Plex Å = 641 units. Lilex Å and │ = 600 each. Only Plex has ﬁ.
    // GpuiTestFormat13 maps U+E087 but neither Å nor │. The last
    // mixed sample keeps Plex for Å, Lilex for │ and 600 for U+E087.
    for ([_]struct { []const u8, f32 }{
        .{ "Å", 641 },
        .{ "Å│Å", 1800 },
        .{ "Å│ﬁ", 1808 },
        .{ "ﬁ", 567 },
        .{ "Å\u{0301}", 641 },
        .{ "Å│\u{e087}", 1841 },
        .{ "Å", 641 },
    }) |case| {
        try t.expectApproxEqAbs(case[1] * 16 / 1000, try renderer.measureTextWidth(case[0], fixture.options), 0.001);
    }
    const mono = "<text x='60' y='24' font-family='Lilex'>Å│Å</text>";
    try fixture.compare(&renderer, "<text x='60' y='24' font-family='Without Data, Lilex'>Å│Å</text>", mono);
    try fixture.compare(&renderer, "<text x='60' y='24'>Å│Å</text>", mono);
    try fixture.compare(&renderer, "<text x='60' y='24'><tspan>Å</tspan>│Å</text>", mono);
    try fixture.compare(&renderer, "<text x='60' y='24'>Å<tspan font-family='Lilex'>│</tspan>Å</text>", mono);

    // An absolute coordinate starts a new chunk. A sibling's fallback
    // must not replace the Plex glyphs in the other chunks.
    const separate = "<text x='20' y='24'>Å</text><text x='60' y='24' font-family='Lilex'>│</text><text x='100' y='24'>Å</text>";
    try fixture.compare(&renderer, "<text x='20 60 100' y='24'>Å│Å</text>", separate);
    try fixture.compare(&renderer, "<text x='20' y='24'>Å<tspan x='60'>│</tspan><tspan x='100'>Å</tspan></text>", separate);
}
