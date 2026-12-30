//! GPUI crates/gpui/src/svg_renderer.rs, Zig rewrite under Apache-2.0.
//! Golden cases adapted from tiny-skia 0.12.0 tests/integration/{fill,
//! stroke,hairline,dash}.rs and tests/images. Copyright 2011 Google Inc.,
//! 2020 Yevhenii Reizner. BSD-3-Clause, see LICENSE.
//!
//! CRC32 values are over the unpadded, row-major alpha channel from the
//! corresponding reference PNG. No decoder, font or external file is used.

const std = @import("std");
const t = std.testing;
const z2d = @import("z2d");
const coverage = @import("../coverage.zig");
const Path = z2d.Path;
const Surface = z2d.Surface;
const alloc = t.allocator;
const ink = z2d.Pattern{ .opaque_pattern = .{ .pixel = .{ .rgba = .{ .r = 39, .g = 100, .b = 118, .a = 200 } } } };
const white = z2d.Pattern{ .opaque_pattern = .{ .pixel = .{ .rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 } } } };

fn expectStroke(path: *const Path, w: i32, h: i32, opts: z2d.painter.StrokeOptions, crc: u32) !void {
    var target = try Surface.init(.image_surface_alpha8, alloc, w, h);
    defer target.deinit(alloc);
    try coverage.stroke(alloc, &target, &ink, path.nodes.items, opts);
    try t.expectEqual(crc, std.hash.Crc32.hash(target.image_surface_alpha8.buf));
}

fn expectFill(path: *const Path, opts: z2d.painter.FillOptions, crc: u32) !void {
    var target = try Surface.init(.image_surface_alpha8, alloc, 100, 100);
    defer target.deinit(alloc);
    try coverage.fill(alloc, &target, &ink, path.nodes.items, opts, .identity);
    try t.expectEqual(crc, std.hash.Crc32.hash(target.image_surface_alpha8.buf));
}

fn rect(path: *Path, x0: f64, y0: f64, x1: f64, y1: f64) !void {
    try path.moveTo(alloc, x0, y0);
    try path.lineTo(alloc, x1, y0);
    try path.lineTo(alloc, x1, y1);
    try path.lineTo(alloc, x0, y1);
    try path.close(alloc);
}

test "GPUI alpha atlas uses fractional path coverage and luminance masks" {
    const ts = @import("../../text_system.zig");
    const svg = @import("../../svg_renderer.zig");
    const size = @import("../../atlas.zig").deviceSize;
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(alloc, t.io, .init(&noop));
    defer system.deinit();
    var renderer = svg.SvgRenderer.init(alloc, .empty, &system);
    defer renderer.deinit();
    const shape = "<svg width='3' height='2'><rect x='.25' y='.25' width='1.5' height='1.5'/></svg>";
    const fractional = (try renderer.renderAlphaMask("fractional", shape, size(3, 2), .init(8192))).?;
    defer fractional.deinit();
    try t.expectEqualSlices(u8, &.{ 144, 144, 0, 144, 144, 0 }, fractional.bytes);

    const masked = "<svg width='2' height='1'><defs>" ++
        "<mask id='m' maskUnits='userSpaceOnUse' x='0' y='0' width='2' height='1'>" ++
        "<rect width='2' height='1' fill='red'/></mask></defs>" ++
        "<rect width='2' height='1' mask='url(#m)'/></svg>";
    const luma = (try renderer.renderAlphaMask("luminance", masked, size(2, 1), .init(8192))).?;
    defer luma.deinit();
    try t.expectEqualSlices(u8, &.{ 55, 55 }, luma.bytes);
}

test "tiny-skia fill/star-aa winding crossings and fractional endpoints" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 50, 7.5);
    try path.lineTo(alloc, 75, 87.5);
    try path.lineTo(alloc, 10, 37.5);
    try path.lineTo(alloc, 90, 37.5);
    try path.lineTo(alloc, 25, 87.5);
    try path.close(alloc);
    try expectFill(&path, .{ .fill_rule = .even_odd }, 0x71edd7d9);
}

test "tiny-skia fill/quad recovers degree elevation" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 10, 15);
    try path.curveTo(alloc, 10 + 170.0 / 3.0, 15 + 40.0 / 3.0, 75 + 40.0 / 3.0, 90 - 110.0 / 3.0, 75, 90);
    try path.close(alloc);
    try expectFill(&path, .{ .fill_rule = .even_odd, .anti_aliasing_mode = .none }, 0xa7c7b146);
}

test "tiny-skia fill/cubic and both clipped cubic regressions" {
    const Case = struct { coords: [8]f64, crc: u32 };
    for ([_]Case{
        .{ .coords = .{ 10, 15, 95, 35, 0, 75, 75, 90 }, .crc = 0x345bf9be },
        .{ .coords = .{ 10, 50, 0, 175, 195, 70, 75, 20 }, .crc = 0x960869e8 },
        .{ .coords = .{ 10, 50, 10, 40, 90, 120, 125, 20 }, .crc = 0xd70b0ceb },
    }) |case| {
        const p = case.coords;
        var path: Path = .empty;
        defer path.deinit(alloc);
        try path.moveTo(alloc, p[0], p[1]);
        try path.curveTo(alloc, p[2], p[3], p[4], p[5], p[6], p[7]);
        try path.close(alloc);
        try expectFill(&path, .{ .anti_aliasing_mode = .none }, case.crc);
    }
}

test "tiny-skia stroke/round-caps-and-large-scale uses unscaled conics" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    path.transformation = z2d.Transformation.identity.scale(16, 16);
    try path.moveTo(alloc, 60.0 / 16.0, 100.0 / 16.0);
    try path.lineTo(alloc, 140.0 / 16.0, 100.0 / 16.0);
    try expectStroke(&path, 200, 200, .{ .line_width = 6, .line_cap_mode = .round, .transformation = path.transformation }, 0xf6b6e745);
}

test "tiny-skia stroke/zero-len-subpath cap variants" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 50, 50);
    try path.lineTo(alloc, 50, 50);
    try expectStroke(&path, 100, 100, .{ .line_width = 20, .line_cap_mode = .round }, 0x82dfbc3a);
    try expectStroke(&path, 100, 100, .{ .line_width = 20, .line_cap_mode = .square }, 0x557c232e);
    const empty: [10000]u8 = @splat(0);
    try expectStroke(&path, 100, 100, .{ .line_width = 20, .line_cap_mode = .butt }, std.hash.Crc32.hash(&empty));
}

test "tiny-skia stroke/round-cap-join tangent reversal" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 170, 30);
    try path.lineTo(alloc, 30.553378, 99.048418);
    try path.curveTo(alloc, 30.563658, 99.066835, 30.546308, 99.280724, 30.557592, 99.305282);
    try expectStroke(&path, 200, 200, .{ .line_width = 30, .line_cap_mode = .round, .line_join_mode = .round }, 0x2e224164);
}

test "right angle meets the miter limit, bevel, clipped miter and round join" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 2, 8);
    try path.lineTo(alloc, 8, 8);
    try path.lineTo(alloc, 8, 2);
    var target = try Surface.init(.image_surface_alpha8, alloc, 12, 12);
    defer target.deinit(alloc);
    const joins = [_]z2d.options.JoinMode{ .miter, .miter, .bevel, .round, .miter_clip };
    var corners: [joins.len]u8 = undefined;
    for (joins, [_]f64{ 4, 1, 4, 4, 1.25 }, &corners) |join, limit, *alpha| {
        @memset(target.image_surface_alpha8.buf, 0);
        try coverage.stroke(alloc, &target, &white, path.nodes.items, .{
            .line_join_mode = join,
            .line_width = 4,
            .miter_limit = limit,
        });
        alpha.* = target.getPixel(9, 9).?.alpha8.a;
        try t.expectEqual(255, target.getPixel(8, 8).?.alpha8.a);
    }
    try t.expectEqualSlices(u8, &.{ 255, 0, 0 }, corners[0..3]);
    try t.expect(corners[3] > 0 and corners[3] < corners[4] and corners[4] < 255);
}

test "anisotropic stroke transforms the square caps and pen in user space" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 3, 3.5);
    try path.lineTo(alloc, 7, 3.5);
    var target = try Surface.init(.image_surface_alpha8, alloc, 10, 7);
    defer target.deinit(alloc);
    try coverage.stroke(alloc, &target, &white, path.nodes.items, .{
        .line_width = 1,
        .line_cap_mode = .square,
        .transformation = z2d.Transformation.identity.scale(2, 3),
    });
    for (0..7) |y| {
        for (0..10) |x| {
            const expected: u8 = if (x >= 2 and x < 8 and y >= 2 and y < 5) 255 else 0;
            try t.expectEqual(expected, target.getPixel(@intCast(x), @intCast(y)).?.alpha8.a);
        }
    }
}

test "tiny-skia hairline/hline-05-aa, round caps and slanted major axis" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 10, 10);
    try path.lineTo(alloc, 90, 10);
    try expectStroke(&path, 100, 100, .{ .line_width = 0.5 }, 0x8b88dc1f);
    try expectStroke(&path, 100, 100, .{ .line_width = 0.5, .line_cap_mode = .round }, 0x35951243);
    var sloped: Path = .empty;
    defer sloped.deinit(alloc);
    try sloped.moveTo(alloc, 10, 10);
    try sloped.lineTo(alloc, 90, 70);
    try expectStroke(&sloped, 100, 100, .{ .line_width = 0.5 }, 0x56f5d757);
}

test "tiny-skia hairline clips along all four edges and across both major axes" {
    const Case = struct { points: [4]f64, width: f64 = 1, crc: u32 };
    for ([_]Case{
        .{ .points = .{ -1, 0, 101, 0 }, .crc = 0x71622f9a },
        .{ .points = .{ -1, 100, 101, 100 }, .crc = 0x3e215900 },
        .{ .points = .{ 0, -1, 0, 101 }, .crc = 0xb837a321 },
        .{ .points = .{ 100, -1, 100, 101 }, .crc = 0xc79e925e },
        .{ .points = .{ -10, 10, 110, 70 }, .width = 0.5, .crc = 0x2c848431 },
        .{ .points = .{ 10, 10, 70, 90 }, .width = 0.5, .crc = 0x66c5c553 },
    }) |case| {
        var path: Path = .empty;
        defer path.deinit(alloc);
        try path.moveTo(alloc, case.points[0], case.points[1]);
        try path.lineTo(alloc, case.points[2], case.points[3]);
        try expectStroke(&path, 100, 100, .{ .line_width = case.width }, case.crc);
    }
}

test "tiny-skia hairline/cubic-width-05-aa-round and quad-width-05-aa" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 25, 80);
    try path.curveTo(alloc, 55, 25, 155, 75, 175, 20);
    try expectStroke(&path, 200, 100, .{ .line_width = 0.5, .line_cap_mode = .round }, 0xac8da6d8);
    var quad: Path = .empty;
    defer quad.deinit(alloc);
    try quad.moveTo(alloc, 25, 80);
    try quad.curveTo(alloc, 25 + 260.0 / 3.0, 80 - 10.0 / 3.0, 175 - 40.0 / 3.0, 20 + 110.0 / 3.0, 175, 20);
    try expectStroke(&quad, 200, 100, .{ .line_width = 0.5 }, 0x9b93a295);
}

test "tiny-skia dash/line, quad and cubic retain original curves across cuts" {
    const opts = z2d.painter.StrokeOptions{ .anti_aliasing_mode = .none, .line_width = 2, .dashes = &.{ 5, 10 } };
    var line: Path = .empty;
    defer line.deinit(alloc);
    try line.moveTo(alloc, 10, 20);
    try line.lineTo(alloc, 90, 80);
    try expectStroke(&line, 100, 100, opts, 0x9e7bc685);
    var quad: Path = .empty;
    defer quad.deinit(alloc);
    try quad.moveTo(alloc, 10, 20);
    try quad.curveTo(alloc, 10 + 50.0 / 3.0, 20 + 110.0 / 3.0, 90 - 110.0 / 3.0, 80 - 10.0 / 3.0, 90, 80);
    try expectStroke(&quad, 100, 100, opts, 0x91cc6074);
    var cubic: Path = .empty;
    defer cubic.deinit(alloc);
    try cubic.moveTo(alloc, 10, 20);
    try cubic.curveTo(alloc, 95, 35, 0, 75, 75, 90);
    try expectStroke(&cubic, 100, 100, opts, 0x2acac4a0);
}

test "quarter-grid rectangles match independent subpixel counts and respect padded mask rows" {
    var random = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const r = random.random();
    var surface = try Surface.init(.image_surface_alpha8, alloc, 7, 5);
    defer surface.deinit(alloc);
    for (0..256) |_| {
        const x0 = r.intRangeAtMost(i32, -9, 30);
        const y0 = r.intRangeAtMost(i32, -9, 22);
        const x1 = x0 + r.intRangeAtMost(i32, 1, 36);
        const y1 = y0 + r.intRangeAtMost(i32, 1, 28);
        var path: Path = .empty;
        defer path.deinit(alloc);
        try rect(&path, @as(f64, @floatFromInt(x0)) / 4, @as(f64, @floatFromInt(y0)) / 4, @as(f64, @floatFromInt(x1)) / 4, @as(f64, @floatFromInt(y1)) / 4);
        @memset(surface.image_surface_alpha8.buf, 0);
        try coverage.fill(alloc, &surface, &white, path.nodes.items, .{}, .identity);
        for (0..5) |row| {
            const y: i32 = @intCast(row);
            for (0..7) |column| {
                const x: i32 = @intCast(column);
                var sum: u32 = 0;
                for (0..4) |j| {
                    const sy = y * 4 + @as(i32, @intCast(j));
                    if (sy < y0 or sy >= y1) continue;
                    var samples: u32 = 0;
                    for (0..4) |k| {
                        const sx = x * 4 + @as(i32, @intCast(k));
                        if (sx >= x0 and sx < x1) samples += 1;
                    }
                    sum += if (j == 3 and samples == 4) 63 else samples * 16;
                }
                try t.expectEqual(@as(u8, @intCast(sum)), surface.getPixel(x, y).?.alpha8.a);
            }
            try t.expectEqual(0, surface.image_surface_alpha8.buf[row * 8 + 7]);
        }
    }
}

test "opposite winding, parity and source-over overlap in premultiplied RGBA" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try rect(&path, 0, 0, 5, 5);
    try rect(&path, 1, 1, 4, 4);
    var target = try Surface.init(.image_surface_rgba, alloc, 5, 5);
    defer target.deinit(alloc);
    try coverage.fill(alloc, &target, &ink, path.nodes.items, .{ .fill_rule = .even_odd }, .identity);
    try t.expectEqual(0, target.getPixel(2, 2).?.rgba.a);
    try coverage.fill(alloc, &target, &ink, path.nodes.items, .{}, .identity);
    try t.expectEqual(200, target.getPixel(2, 2).?.rgba.a);
    try t.expectEqual(243, target.getPixel(0, 0).?.rgba.a);
    try t.expectEqual(48, target.getPixel(0, 0).?.rgba.r);
    var reversed: Path = .empty;
    defer reversed.deinit(alloc);
    try rect(&reversed, 0, 0, 5, 5);
    try rect(&reversed, 4, 1, 1, 4);
    try coverage.fill(alloc, &target, &white, reversed.nodes.items, .{}, .identity);
    try t.expectEqual(200, target.getPixel(2, 2).?.rgba.a);
    try t.expectEqual(255, target.getPixel(0, 0).?.rgba.a);
}

test "mask transforms cut the true parallelogram and luminance rounds upward" {
    var source = try Surface.initPixel(.{ .rgba = .{ .r = 255, .g = 0, .b = 0, .a = 255 } }, alloc, 5, 3);
    defer source.deinit(alloc);
    var mask = try Surface.init(.image_surface_alpha8, alloc, 5, 3);
    defer mask.deinit(alloc);
    var shear = z2d.Transformation.identity;
    shear.by = 1;
    try t.expect(try coverage.maskRegion(alloc, &source, &mask, shear, .{ 0, 0, 2, 3 }, false));
    try t.expectEqual(0, mask.getPixel(0, 2).?.alpha8.a);
    try t.expectEqual(255, mask.getPixel(3, 2).?.alpha8.a);
    try t.expect(mask.getPixel(2, 2).?.alpha8.a > 0 and mask.getPixel(2, 2).?.alpha8.a < 255);
    @memset(mask.image_surface_alpha8.buf, 0);
    try t.expect(try coverage.maskRegion(alloc, &source, &mask, .identity, .{ 0, 0, 5, 3 }, true));
    coverage.applyMask(&source, &mask);
    try t.expectEqual(55, source.getPixel(4, 2).?.rgba.a);
    try t.expectEqual(55, source.getPixel(4, 2).?.rgba.r);
    try t.expectEqual(0, mask.image_surface_alpha8.buf[7]);
}

test "tiles straddling the signed fixed-point limit and crisp edges" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try rect(&path, 8190.25, 0, 8191.75, 1);
    var surface = try Surface.init(.image_surface_alpha8, alloc, 8192, 1);
    defer surface.deinit(alloc);
    try coverage.fill(alloc, &surface, &white, path.nodes.items, .{}, .identity);
    try t.expectEqualSlices(u8, &.{ 0, 192, 192 }, surface.image_surface_alpha8.buf[8189..]);
    @memset(surface.image_surface_alpha8.buf, 0);
    try coverage.fill(alloc, &surface, &white, path.nodes.items, .{ .anti_aliasing_mode = .none }, .identity);
    try t.expectEqualSlices(u8, &.{ 0, 255, 255 }, surface.image_surface_alpha8.buf[8189..]);
}

test "invalid pen and invalid premultiplied color retain the painter errors" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try rect(&path, 0, 0, 2, 2);
    var target = try Surface.init(.image_surface_rgba, alloc, 2, 2);
    defer target.deinit(alloc);
    try t.expectError(error.InvalidMatrix, coverage.stroke(alloc, &target, &white, path.nodes.items, .{ .transformation = z2d.Transformation.identity.scale(0, 1) }));
    const bad = z2d.Pattern{ .opaque_pattern = .{ .pixel = .{ .rgba = .{ .r = 200, .g = 0, .b = 0, .a = 30 } } } };
    try t.expectError(error.PixelSourceNotPreMultiplied, coverage.fill(alloc, &target, &bad, path.nodes.items, .{}, .identity));
}

test "unsupported stroke leaves every destination byte for the original painter" {
    var path: Path = .empty;
    defer path.deinit(alloc);
    try path.moveTo(alloc, 1, 1);
    try path.lineTo(alloc, 6, 3);
    var target = try Surface.init(.image_surface_alpha8, alloc, 7, 5);
    defer target.deinit(alloc);
    const sentinel: [40]u8 = @splat(91);
    @memcpy(target.image_surface_alpha8.buf, &sentinel);
    for ([_]z2d.painter.StrokeOptions{
        .{ .precision = .float },
        .{ .operator = .dst_in },
        .{ .anti_aliasing_mode = .supersample_4x },
        .{ .dashes = &.{ 0, 0 } },
    }) |options| {
        try t.expect(!try coverage.tryStroke(alloc, &target, &white, path.nodes.items, options));
        try t.expectEqualSlices(u8, &sentinel, target.image_surface_alpha8.buf);
    }
    try t.expectError(error.PathNotClosed, coverage.fill(alloc, &target, &white, path.nodes.items, .{}, .identity));
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var path: Path = .empty;
    defer path.deinit(allocator);
    try path.moveTo(allocator, 1, 1);
    try path.curveTo(allocator, 4, 10, 7, -2, 12, 9);
    try path.lineTo(allocator, 14, 4);
    try path.close(allocator);
    var surface = try Surface.init(.image_surface_rgba, allocator, 16, 12);
    defer surface.deinit(allocator);
    try coverage.fill(allocator, &surface, &ink, path.nodes.items, .{}, .identity);
    try coverage.stroke(allocator, &surface, &ink, path.nodes.items, .{
        .line_width = 2.5,
        .line_join_mode = .round,
        .line_cap_mode = .round,
        .dashes = &.{ 5, 3 },
        .dash_offset = -1,
    });
}

test "every allocation failure releases the path, dash measure, contours and edges" {
    try t.checkAllAllocationFailures(alloc, allocationCase, .{});
}
