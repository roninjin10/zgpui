//! Tests for the Apache-2.0 Zig rewrite of crates/gpui/src/path.rs and
//! path/winding.rs. The scene clip test exercises the PathTiles boundary.
const std = @import("std");
const g = @import("../geometry.zig");
const path = @import("../path.zig");
const Builder = path.PathBuilder;
const Vec = path.PathPoint;
const Curve = path.PathCurve;
const Path = path.Path;
const px = g.px;
const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const eq = testing.expectEqual;
const margin = @import("winding.zig").margin;

fn point(x: f32, y: f32) g.Point(g.Pixels) {
    return .init(px(x), px(y));
}
fn rectangle(left: f32, top: f32, right: f32, bottom: f32) !Path {
    var b = Builder.fill(allocator);
    defer b.deinit();
    try b.addPolygon(&.{ point(left, top), point(right, top), point(right, bottom), point(left, bottom) }, true);
    return b.build();
}

test "rectangle is nine tiles at 1.25x, four strips, four corners and interior" {
    var p = try rectangle(100, 40, 900, 600);
    defer p.deinit();
    var tiles = try p.bin(allocator, 1.25);
    defer tiles.deinit();
    try eq(9, tiles.tiles().len);
    try eq(12, tiles.curves().len);
    try eq(125, tiles.bounds().origin.x.value);
    try eq(50, tiles.bounds().origin.y.value);
    try eq(1000, tiles.bounds().size.width.value);
    try eq(700, tiles.bounds().size.height.value);
    try eq(125 - margin, tiles.paintedBounds().origin.x.value);
    try eq(700 + 2 * margin, tiles.paintedBounds().size.height.value);
    const center = tiles.tiles()[4];
    try eq(0, center.curve_count);
    try eq(-1, center.backdrop);
    try eq(std.math.inf(f32), center.curves_top_left.x);
    try eq(-std.math.inf(f32), center.curves_bottom_right.y);
    try eq(Vec.init(124, 49), tiles.tiles()[0].reference);
    try eq(Vec.init(125 - margin, 50 - margin), tiles.tiles()[0].top_left);
    try eq(Vec.init(125 - margin - 1.0 / 16.0, 50 - margin - 1.0 / 16.0), tiles.tiles()[0].curves_top_left);
}

test "huge path retains only visible tiles, with strict clipping" {
    var p = try rectangle(-20000, -20000, 20000, 20000);
    defer p.deinit();
    var tiles = try p.bin(allocator, 1.5);
    defer tiles.deinit();
    try expect(tiles.tiles().len < 10000);
    const curves = tiles.curves().len;
    const bounds = g.bounds(point(300, 200), g.size(px(120), px(90)));
    tiles.retainVisible(bounds.scale(1.5));
    try expect(tiles.tiles().len > 0 and tiles.tiles().len < 20);
    try eq(curves, tiles.curves().len);
    const corner = tiles.tiles()[0].bottom_right;
    tiles.retainVisible(.init(corner.toScaled(), .init(.init(1), .init(1))));
    try eq(0, tiles.tiles().len);
    try eq(tiles.bounds(), tiles.paintedBounds());
}

test "overflowing paths are skipped and invalid scale fails" {
    const r = std.math.floatMax(f32) / 4;
    var p = try rectangle(-r, -r, r, r);
    defer p.deinit();
    var visible = try p.bin(allocator, 1);
    defer visible.deinit();
    try expect(visible.tiles().len > 0);
    var hidden = try p.bin(allocator, 4);
    defer hidden.deinit();
    try eq(0, hidden.tiles().len);
    var large = try rectangle(-3 * r, -3 * r, 3 * r, 3 * r);
    defer large.deinit();
    var skipped = try large.bin(allocator, 1);
    defer skipped.deinit();
    try eq(0, skipped.tiles().len);
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |k| try testing.expectError(error.InvalidScale, p.bin(allocator, k));
}

test "a non-finite point fails the entire fill" {
    var b = try Builder.fromSvg(allocator, "M0 0 L10 0 10 10 M20 0");
    defer b.deinit();
    try b.lineTo(point(std.math.nan(f32), 5));
    try b.lineTo(point(30, 10));
    try testing.expectError(error.NonFinitePoint, b.build());
}

fn balance(p: Path) !void {
    var counts: std.AutoHashMapUnmanaged(u64, i32) = .empty;
    defer counts.deinit(allocator);
    try expect(p.curves().len > 0);
    for (p.curves()) |c| {
        try expect(c.p0.isFinite() and c.p1.isFinite() and c.a.isFinite() and c.b.isFinite());
        try expect(c.p0.y <= c.p1.y and !c.p0.eql(c.p1));
        try expect(c.sign == 1 or c.sign == -1);
        try eq(0, c.pad);
        for ([_]Vec{ c.p0, c.p1 }, [_]i32{ c.step(), -c.step() }) |pt, step| {
            const entry = try counts.getOrPut(allocator, @as(u64, @as(u32, @bitCast(pt.x))) << 32 | @as(u32, @bitCast(pt.y)));
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += step;
        }
    }
    var it = counts.valueIterator();
    while (it.next()) |value| try eq(0, value.*);
}

test "upstream curved fill, cubic stroke and dashed arc have bit-identical shared endpoints" {
    var fill = Builder.fill(allocator);
    defer fill.deinit();
    try fill.moveTo(point(450.3, 280.7));
    try fill.curveTo(point(530.3, 230.7), point(450.3, 230.7));
    try fill.arcTo(point(30, 30), px(0), false, false, point(590.3, 230.7));
    try fill.close();
    var stroke = Builder.stroke(allocator, px(2));
    defer stroke.deinit();
    try stroke.moveTo(point(80.3, 500.7));
    try stroke.cubicBezierTo(point(900, 250), point(300, 50), point(700, 800));
    var dashed = Builder.stroke(allocator, px(3));
    defer dashed.deinit();
    try dashed.dashArray(&.{ px(9), px(4) });
    try dashed.moveTo(point(50.3, 10.7));
    try dashed.arcTo(point(40, 40), px(0), false, true, point(90.3, 50.7));
    for ([_]*Builder{ &fill, &stroke, &dashed }) |b| {
        var p = try b.build();
        defer p.deinit();
        try balance(p);
    }
}

fn near(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, 0.0005);
}

fn expectPoint(expected: Vec, actual: Vec) !void {
    try near(expected.x, actual.x);
    try near(expected.y, actual.y);
}

test "builder closes open fills, reopens at close, and shares immutable output" {
    var b = Builder.init(allocator);
    defer b.deinit();
    try b.close();
    try b.addPolygon(&.{}, true);
    var empty = try b.build();
    defer empty.deinit();
    try expect(empty.evenOdd());
    try eq(0, empty.curves().len);
    var none = try empty.bin(allocator, 1);
    defer none.deinit();
    try eq(g.Bounds(g.ScaledPixels){}, none.bounds());
    try b.lineTo(point(4, 5));
    try b.lineTo(point(4, 5));
    try b.curveTo(point(4, 5), point(4, 5));
    try b.lineTo(point(10, 5));
    try b.close();
    try b.close();
    try b.lineTo(point(4, -5));
    try b.moveTo(point(20, 30));
    try b.lineTo(point(23, 30));
    var p = try b.build();
    const copy = p.clone();
    var owned = copy;
    defer owned.deinit();
    try expect(owned.curves().ptr == p.curves().ptr);
    p.deinit();
    try eq(6, owned.curves().len);
    try eq(Curve.line(.init(4, 5), .init(10, 5)), owned.curves()[0]);
    try eq(Curve.line(.init(4, 5), .init(4, -5)), owned.curves()[2]);
    try eq(Curve.line(.init(23, 30), .init(20, 30)), owned.curves()[5]);
    try balance(owned);
    var imported = try Builder.fromSegments(allocator, b.segments());
    defer imported.deinit();
    try imported.dashArray(&.{px(1)});
    var p2 = try imported.build();
    defer p2.deinit();
    try testing.expectEqualSlices(Curve, owned.curves(), p2.curves());
}

test "stable shader offsets and horizontal curves, vertex and root conventions" {
    try eq(40, @sizeOf(Curve));
    try eq(56, @sizeOf(path.PathTile));
    try eq(32, @offsetOf(Curve, "sign"));
    try eq(12, @offsetOf(path.PathTile, "backdrop"));
    try eq(32, @offsetOf(path.PathTile, "reference"));
    var b = try Builder.fromSvg(allocator, "M0 0 Q10 20 20 0");
    defer b.deinit();
    var p = try b.build();
    defer p.deinit();
    try eq(3, p.curves().len);
    const a = p.curves()[0];
    const z = p.curves()[1];
    try eq(Vec.init(10, 10), a.p1);
    try eq(a.p1, z.p1);
    try eq(Vec.init(0, -10), a.a);
    try eq(Vec.init(10, 20), a.b);
    try eq(@as(f32, -1), z.sign);
    try expect(a.crosses(0) and !a.crosses(10));
    try near(5, a.xAtY(7.5));
    try near(15, z.xAtY(7.5));
    try eq([2]f32{ 10, 15 }, z.xRange(7.5, 12));
    try eq(Curve.line(.init(20, 0), .init(0, 0)), p.curves()[2]);
}

test "transform order, replacement and stroke width in transformed logical space" {
    var b = try Builder.fromSvg(allocator, "M1 2 L5 2");
    defer b.deinit();
    b.translate(point(3, -1));
    b.scale(2);
    b.rotate(90);
    var p = try b.build();
    defer p.deinit();
    try expectPoint(.init(-2, 8), p.curves()[0].p0);
    try expectPoint(.init(-2, 16), p.curves()[0].p1);
    b.transform(.{ .m11 = 2, .m21 = 3, .m32 = -4 });
    b.style = .{ .stroke = .{ .line_width = 6 } };
    var s = try b.build();
    defer s.deinit();
    try expect(!s.evenOdd());
    var tiles = try s.bin(allocator, 2);
    defer tiles.deinit();
    try eq(16, tiles.bounds().origin.x.value);
    try eq(-10, tiles.bounds().origin.y.value);
    try eq(16, tiles.bounds().size.width.value);
    try eq(12, tiles.bounds().size.height.value);
}

test "SVG numbers, implicit moves, relative commands and smooth control reflection" {
    var b = try Builder.fromSvg(allocator, "m.5-.5 1e1,+2.5h-1v3q1 1 2 0t2 0c1 1 2 2 3 0s2-2 3 0z l4 5");
    defer b.deinit();
    const s = b.segments();
    try eq(11, s.len);
    try eq(Vec.init(0.5, -0.5), s[0].to);
    try eq(Vec.init(10.5, 2), s[1].to);
    try eq(Vec.init(9.5, 5), s[3].to);
    try eq(Vec.init(12.5, 4), s[5].c1);
    try eq(Vec.init(17.5, 3), s[7].c1);
    try eq(s[0], s[9]);
    try eq(point(4.5, 4.5), b.currentPosition());
    var explicit = try Builder.fromSvg(allocator, "M.5 -.5 L10.5 2 H9.5 V5 Q10.5 6 11.5 5 T13.5 5 C14.5 6 15.5 7 16.5 5 S18.5 3 19.5 5 Z L4.5 4.5");
    defer explicit.deinit();
    try testing.expectEqualSlices(path.Segment, explicit.segments(), s);
    try b.appendSvg("M0 0 T3 3 S5 5 6 6");
    try eq(Vec.init(3, 3), b.segments()[13].c1);
}

test "invalid SVG rolls back all commands and parser state" {
    var b = try Builder.fromSvg(allocator, "M8 9 H12");
    defer b.deinit();
    for ([_][]const u8{
        "H0",        "Z",        "M",          ",M0 0",      "M,0 0",     "M0,,0",    "M0 0,",      "M0 0 A1 2 0 2 1 3 4", "M0 0A1 1 0 0.0 1 1",
        "M0 0Z 1 2", "M0 0L. .", "M0 0q1 2 3", "M0 0 1e- 0", "M0 0 B1 2", "M0 0\x00", "M0 0L--1 0",
    }) |data| {
        try testing.expectError(error.InvalidSvgPath, b.appendSvg(data));
        try eq(2, b.segments().len);
        try eq(point(12, 9), b.currentPosition());
    }
    try testing.expectError(error.NonFinitePoint, b.appendSvg("M0 0 L1e99 1"));
    try b.close();
    try eq(point(8, 9), b.currentPosition());
    try b.appendSvg("   \n");
}

test "SVG ellipse radii correction, rotation, packed flags and exact end" {
    var small = try Builder.fromSvg(allocator, "M10 0A10 5 0 010 5");
    defer small.deinit();
    try eq(3, small.segments().len);
    try expectPoint(.init(7.071068, 3.535534), small.segments()[1].to);
    try eq(point(0, 5), small.currentPosition());
    var large = try Builder.fromSvg(allocator, "M10 0A10 5 0 1 1 0 5");
    defer large.deinit();
    try eq(7, large.segments().len);
    var rotated = try Builder.fromSvg(allocator, "M5 6a2 1 90 0 0 0 20l5-1");
    defer rotated.deinit();
    try eq(point(10, 25), rotated.currentPosition());
    try expectPoint(.init(0, 16), rotated.segments()[2].to);
    var zero = try Builder.fromSvg(allocator, "M1 2A2 2 0 0 1 1 2A0 3 90 0 0 10 8");
    defer zero.deinit();
    try eq(2, zero.segments().len);
    try eq(path.Segment.line(.init(10, 8)), zero.segments()[1]);
}

test "absolute and relative builder arcs agree for every flag and negative radius" {
    for ([_]bool{ false, true }) |large| {
        for ([_]bool{ false, true }) |sweep| {
            var a = Builder.fill(allocator);
            defer a.deinit();
            var b = Builder.fill(allocator);
            defer b.deinit();
            try a.moveTo(point(5.25, -2));
            try b.moveTo(point(5.25, -2));
            try a.arcTo(point(-17, 29), px(23), large, sweep, point(26.25, 10));
            try b.relativeArcTo(point(17, 29), px(23), large, sweep, point(21, 12));
            try testing.expectEqualSlices(path.Segment, a.segments(), b.segments());
            try expect(a.segments().len > 1 and a.segments().len <= 10);
            var p = try a.build();
            defer p.deinit();
            try balance(p);
        }
    }
    var degenerate = Builder.fill(allocator);
    defer degenerate.deinit();
    try degenerate.moveTo(point(1, 2));
    try degenerate.arcTo(point(0.00001, 4), px(45), false, true, point(8, 4));
    try eq(path.Segment.line(.init(8, 4)), degenerate.segments()[1]);
}

test "fill rules diverge inside nested same-direction contours" {
    var b = try Builder.fromSvg(allocator, "M0 0H500V500H0Z M100 100H400V400H100Z");
    defer b.deinit();
    for ([_]path.FillRule{ .even_odd, .non_zero }) |rule| {
        b.style = .{ .fill = .{ .fill_rule = rule } };
        var p = try b.build();
        defer p.deinit();
        var data = try p.bin(allocator, 1);
        defer data.deinit();
        data.retainVisible(.init(.init(.init(248), .init(248)), .init(.init(4), .init(4))));
        try eq(@as(usize, @intFromBool(rule == .non_zero)), data.tiles().len);
        if (rule == .non_zero) try eq(-2, data.tiles()[0].backdrop);
    }
}

fn strokeSvg(data: []const u8, options: path.StrokeOptions, pattern: []const g.Pixels) !Path {
    var b = (try Builder.fromSvg(allocator, data)).withStyle(.{ .stroke = options });
    defer b.deinit();
    try b.dashArray(pattern);
    return b.build();
}

fn contains(p: Path, x: f32, y: f32) bool {
    var sum: i32 = 0;
    for (p.curves()) |c| {
        if (c.crosses(y) and c.xAtY(y) <= x) sum += c.step();
    }
    return if (p.evenOdd()) sum & 1 != 0 else sum != 0;
}

test "tiny-skia-path stroker auto_close triangle golden contour vertices" {
    // The dependency's auto_close fixture checks both sides of a closed
    // miter stroke including the bevel fallback at the acute corner.
    var p = try strokeSvg("M10 10 L20 50 30 10 Z", .{}, &.{});
    defer p.deinit();
    const a = [_]Vec{
        .init(10.485071, 9.878732),  .init(20.485071, 49.878731), .init(20, 50),
        .init(19.514929, 49.878731), .init(29.514929, 9.878732),  .init(30, 10),
        .init(30, 10.5),             .init(10, 10.5),             .init(10, 10),
    };
    const b = [_]Vec{
        .init(9.3596115, 9.5),       .init(30.640388, 9.5),      .init(20.485071, 50.121269),
        .init(19.514929, 50.121269), .init(9.514929, 10.121268),
    };
    try eq(a.len + b.len, p.curves().len);
    var index: usize = 0;
    for ([_][]const Vec{ &a, &b }) |contour| {
        for (contour, 0..) |v, i| {
            const expected = Curve.line(v, contour[(i + 1) % contour.len]);
            try eq(expected, p.curves()[index]);
            index += 1;
        }
    }
}

test "butt, round and square open caps and zero-length dots" {
    for ([_]path.LineCap{ .butt, .round, .square }) |cap| {
        const opts = path.StrokeOptions{ .line_width = 4, .line_cap = cap };
        var p = try strokeSvg("M0 0H20", opts, &.{});
        defer p.deinit();
        try balance(p);
        try expect(contains(p, 10, 1.99));
        try expect(!contains(p, 10, 2.01));
        try eq(cap != .butt, contains(p, -1.8, 0));
        try eq(cap != .butt, contains(p, 21.8, 0));
        try eq(cap == .square, contains(p, 21.8, 1.8));
        for ([_][]const u8{ "M5 6Z", "M5 6L5 6", "M5 6Q5 6 5 6Z", "M5 6C5 6 5 6 5 6" }) |d| {
            var dot = try strokeSvg(d, opts, &.{});
            defer dot.deinit();
            try eq(cap != .butt, contains(dot, 5, 6));
            try eq(cap == .square, contains(dot, 6.8, 7.8));
            try expect(!contains(dot, 7.1, 6));
        }
    }
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |width| {
        var invalid = try strokeSvg("M0 0L10 20", .{ .line_width = width }, &.{});
        defer invalid.deinit();
        try eq(0, invalid.curves().len);
    }
}

test "miter clipping, bevel fallback, round corners and reversed joins" {
    const Case = struct { join: path.LineJoin, limit: f32, inner: bool, corner: bool };
    for ([_]Case{
        .{ .join = .bevel, .limit = 4, .inner = false, .corner = false },
        .{ .join = .miter, .limit = 1, .inner = false, .corner = false },
        .{ .join = .miter, .limit = 1.2, .inner = false, .corner = false },
        .{ .join = .miter, .limit = 4, .inner = true, .corner = true },
        .{ .join = .miter_clip, .limit = 1.2, .inner = true, .corner = false },
        .{ .join = .round, .limit = 4, .inner = true, .corner = false },
    }) |case| {
        const opts = path.StrokeOptions{ .line_width = 2, .line_join = case.join, .miter_limit = case.limit };
        for ([_][]const u8{ "M0 0H10V10", "M10 10V0H0" }) |d| {
            var p = try strokeSvg(d, opts, &.{});
            defer p.deinit();
            try balance(p);
            try eq(case.inner, contains(p, 10.6, -0.6));
            try eq(case.corner, contains(p, 10.95, -0.95));
            try expect(!contains(p, 8.9, 1.1));
        }
    }
}

test "owned odd dash list doubles, resets per subpath and cuts at boundaries" {
    var b = try Builder.fromSvg(allocator, "M0 0 H36 M0 5 H36");
    defer b.deinit();
    b.style = .{ .stroke = .{} };
    var pattern = [_]g.Pixels{ px(5), px(3), px(2) };
    try b.dashArray(&pattern);
    pattern[0] = px(10);
    var p = try b.build();
    defer p.deinit();
    try b.dashArray(&.{ px(5), px(3), px(2), px(5), px(3), px(2) });
    var doubled = try b.build();
    defer doubled.deinit();
    try testing.expectEqualSlices(Curve, doubled.curves(), p.curves());
    for (0..36) |i| {
        const x: f32 = @as(f32, @floatFromInt(i)) + 0.5;
        const n = i % 20;
        const on = n < 5 or (n >= 8 and n < 10) or (n >= 15 and n < 18);
        try eq(on, contains(p, x, 0));
        try eq(on, contains(p, x, 5));
    }
}

test "invalid and excessive dashes fall back to solid, zero-length on intervals give dots" {
    var solid = try strokeSvg("M0 0H50", .{}, &.{});
    defer solid.deinit();
    for ([_][]const g.Pixels{
        &.{ px(0), px(0) }, &.{ px(-1), px(2) }, &.{px(std.math.inf(f32))}, &.{px(std.math.nan(f32))}, &.{px(0.000001)},
    }) |pattern| {
        var p = try strokeSvg("M0 0H50", .{}, pattern);
        defer p.deinit();
        try testing.expectEqualSlices(Curve, solid.curves(), p.curves());
    }
    var dots = try strokeSvg("M0 0H50", .{ .line_cap = .round, .line_width = 4 }, &.{ px(0), px(10) });
    defer dots.deinit();
    try balance(dots);
    try expect(contains(dots, 0, 0) and contains(dots, 20.5, 0));
    try expect(!contains(dots, 5, 0) and !contains(dots, 50, 0));
    var seam = try strokeSvg("M0 0H10V10H0Z", .{ .line_width = 2 }, &.{ px(7), px(5) });
    defer seam.deinit();
    try expect(contains(seam, -0.8, -0.8));
    try expect(!contains(seam, 8, 0));
}

test "degenerate reversals, cusps and stroke regression inputs remain closed" {
    const Case = struct { d: []const u8, width: f32 };
    for ([_]Case{
        .{ .d = "M0 0Q20 0 0 0", .width = 5 },
        .{ .d = "M0 0C30 0 -10 0 20 0", .width = 4 },
        .{ .d = "M0 0C10 10 0 10 10 0", .width = 8 },
        .{ .d = "M51.0161362 1511.52478 C51.0160980 1511.52478 51.0163651 1511.52478 51.0166969 1511.52466", .width = 0.394537568 },
        .{ .d = "M11776 -11776 L20480 -20480 17920 -17920 9216 -9216 11776 -11776Z", .width = 1.49679073e10 },
    }) |case| {
        var p = try strokeSvg(case.d, .{ .line_width = case.width }, &.{});
        defer p.deinit();
        try balance(p);
    }
    var q = try strokeSvg("M0 0Q20 0 0 0", .{ .line_width = 4 }, &.{});
    defer q.deinit();
    try expect(contains(q, 11.5, 0));
    try expect(!contains(q, 12.5, 0));
}

fn exerciseAllocations(a: std.mem.Allocator) !void {
    var b = try Builder.fromSvg(a, "M0 0 L4 1Q12 8 16 1C18 0 26 3 30 4A5 4 0 0 1 39 8Z");
    defer b.deinit();
    b.style = .{ .stroke = .{ .line_width = 3, .line_join = .round, .line_cap = .round } };
    b.translate(point(-3, 2));
    try b.dashArray(&.{ px(7), px(1), px(4) });
    var p = try b.build();
    defer p.deinit();
    var other = p.clone();
    defer other.deinit();
    var tiles = try other.bin(a, 2);
    defer tiles.deinit();
    try expect(tiles.tiles().len != 0);
}

test "all allocation failures release builder, dash, offset, path and bin storage" {
    try testing.checkAllAllocationFailures(allocator, exerciseAllocations, .{});
}

/// Scalar oracle for the two rays in gpui_renderer_wgpu/src/shaders.wgsl.
/// Solve by bisection in f64, independent of the binner's quadratic root.
fn rayHit(c: Curve, target: f32, horizontal: bool) f32 {
    const increasing = horizontal or c.p0.x < c.p1.x;
    const a: f64 = if (horizontal) c.a.y else c.a.x;
    const b: f64 = if (horizontal) c.b.y else c.b.x;
    const p: f64 = if (horizontal) c.p0.y else c.p0.x;
    var lo: f64 = 0;
    var hi: f64 = 1;
    for (0..32) |_| {
        const t = (lo + hi) * 0.5;
        if (((a * t + b) * t + p < target) == increasing) lo = t else hi = t;
    }
    const hit = c.sample(@floatCast((lo + hi) * 0.5));
    return if (horizontal) hit.x else hit.y;
}

const Rays = struct {
    winding: Vec = .{},
    weight: Vec = .{},

    fn crossRay(winding: *f32, weight: *f32, distance: f32, sign: f32) void {
        winding.* += sign * std.math.clamp(distance + 0.5, 0, 1);
        weight.* = @max(weight.*, 1 - 2 * @abs(distance));
    }
    fn add(self: *Rays, c: Curve, p: Vec) void {
        if (c.p0.y <= p.y and p.y < c.p1.y) {
            if (c.maxX() <= p.x - 0.5) {
                self.winding.x += c.sign;
            } else if (c.minX() < p.x + 0.5) {
                crossRay(&self.winding.x, &self.weight.x, p.x - rayHit(c, p.y, true), c.sign);
            }
        }
        if (c.minX() <= p.x and p.x < c.maxX()) {
            const sign = if (c.p1.x > c.p0.x) -c.sign else c.sign;
            if (c.p1.y <= p.y - 0.5) {
                self.winding.y += sign;
            } else if (c.p0.y < p.y + 0.5) {
                crossRay(&self.winding.y, &self.weight.y, p.y - rayHit(c, p.x, false), sign);
            }
        }
    }
    fn correct(self: *Rays, end: Vec, step: f32, ref: Vec, p: Vec) void {
        if (end.x <= ref.x) {
            if (end.y <= p.y) self.winding.x -= step;
            if (end.y <= ref.y) self.winding.x += step;
        }
        if (end.y <= ref.y and end.x <= p.x) self.winding.y += step;
    }
    fn coverage(self: Rays, even_odd: bool) f32 {
        const w = self.winding;
        const weighted = @abs(w.dot(self.weight)) / @max(self.weight.x + self.weight.y, 1.0 / 65536.0);
        const amount = @max(weighted, @min(@abs(w.x), @abs(w.y)));
        return if (even_odd) 1 - @abs(1 - @mod(amount, 2)) else @min(amount, 1);
    }
};

fn tileCoverage(tiles: *const path.PathTiles, p: Vec, even_odd: bool) !f32 {
    var result: ?f32 = null;
    for (tiles.tiles()) |tile| {
        if (p.x < tile.top_left.x or p.y < tile.top_left.y or p.x >= tile.bottom_right.x or p.y >= tile.bottom_right.y) continue;
        try expect(result == null); // No double-shaded pixels.
        const backdrop: f32 = @floatFromInt(tile.backdrop);
        var ray = Rays{ .winding = .init(backdrop, backdrop) };
        const list = tiles.curves()[tile.curve_start..][0..tile.curve_count];
        for (list) |c| {
            if (c.minX() >= p.x + 0.5) break;
            if (c.p0.y >= p.y + 0.5) continue;
            ray.add(c, p);
            ray.correct(c.p0, c.sign, tile.reference, p);
            ray.correct(c.p1, -c.sign, tile.reference, p);
        }
        result = ray.coverage(even_odd);
        if (p.x < tile.curves_top_left.x or p.y < tile.curves_top_left.y or p.x > tile.curves_bottom_right.x or p.y > tile.curves_bottom_right.y)
            try near(1, result.?);
    }
    return result orelse 0;
}

fn randomPoint(rng: std.Random) g.Point(g.Pixels) {
    return point(rng.float(f32) * 300 - 150, rng.float(f32) * 240 - 120);
}

test "randomized GPU tile coverage matches exhaustive dual-ray winding" {
    var prng = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const rng = prng.random();
    var scratch = path.Binner.init(allocator);
    defer scratch.deinit();
    var partial: usize = 0;
    for (0..48) |i| {
        var b = Builder.fill(allocator);
        defer b.deinit();
        if (i % 3 == 0) {
            b.style = .{ .stroke = .{ .line_width = 0.5 + rng.float(f32) * 14, .line_cap = .round, .line_join = .round } };
            if (i % 2 == 0) try b.dashArray(&.{ px(25), px(13) });
        } else if (i % 3 == 1) b.style = .{ .fill = .{ .fill_rule = .non_zero } };
        for (0..2) |j| {
            try b.moveTo(randomPoint(rng));
            try b.lineTo(randomPoint(rng));
            try b.curveTo(randomPoint(rng), randomPoint(rng));
            try b.cubicBezierTo(randomPoint(rng), randomPoint(rng), randomPoint(rng));
            if (j == 0) try b.close();
        }
        var p = try b.build();
        defer p.deinit();
        try balance(p);
        const scale = ([_]f32{ 0.75, 1, 1.25, 2.25 })[i % 4];
        var tiles = try scratch.bin(allocator, p.curves(), p.evenOdd(), scale);
        defer tiles.deinit();
        for (tiles.tiles()) |tile| {
            try eq(0, tile.paint);
            try expect(tile.top_left.x < tile.bottom_right.x and tile.top_left.y < tile.bottom_right.y);
            var low: f32 = -std.math.inf(f32);
            for (tiles.curves()[tile.curve_start..][0..tile.curve_count]) |c| {
                try expect(c.minX() >= low);
                low = c.minX();
            }
        }
        for (0..192) |j| {
            // Include targeted samples near edges to exercise subpixel margins.
            const v = if (j % 2 == 0) Vec.fromPixels(randomPoint(rng)) else p.curves()[rng.uintLessThan(usize, p.curves().len)].sample(rng.float(f32));
            const center = Vec.init(@floor(v.x * scale) + 0.5, @floor(v.y * scale) + 0.5);
            var full = Rays{};
            for (p.curves()) |c| full.add(c.scaled(scale), center);
            const expected = full.coverage(p.evenOdd());
            if (expected > 0 and expected < 1) partial += 1;
            const actual = try tileCoverage(&tiles, center, p.evenOdd());
            try testing.expectApproxEqAbs(expected, actual, 0.00002);
        }
    }
    try expect(partial > 1000);
}

test "random cubic approximation stays within a quarter pixel and each piece is xy-monotone" {
    var prng = std.Random.DefaultPrng.init(0x193b991c);
    const rng = prng.random();
    for (0..128) |_| {
        const a = rng.float(f32) * 800 - 400;
        const b = rng.float(f32) * 800 - 400;
        var builder = Builder.fill(allocator);
        defer builder.deinit();
        try builder.moveTo(point(0, 0));
        try builder.cubicBezierTo(point(300, 0), point(100, a), point(200, b));
        var p = try builder.build();
        defer p.deinit();
        try balance(p);
        for (p.curves()[0 .. p.curves().len - 1]) |c| {
            var prev = c.p0;
            for (1..33) |i| {
                const v = c.sample(@as(f32, @floatFromInt(i)) / 32);
                try expect(v.y + 0.0001 >= prev.y);
                try expect(if (c.p1.x > c.p0.x) v.x + 0.0001 >= prev.x else v.x <= prev.x + 0.0001);
                const t = v.x / 300;
                const reference = 3 * t * (1 - t) * ((1 - t) * a + t * b);
                try testing.expectApproxEqAbs(reference, v.y, 0.251);
                prev = v;
            }
        }
    }
}

test "SVG normalization avoids radius overflow, underflow and distant center cancellation" {
    var shallow = try Builder.fromSvg(allocator, "M0 0A1e30 1e30 0 0 1 100 0");
    defer shallow.deinit();
    try eq(2, shallow.segments().len);
    try expectPoint(.init(50, 0), shallow.segments()[1].c1);
    try eq(point(100, 0), shallow.currentPosition());
    var tiny = try Builder.fromSvg(allocator, "M0 0A1e-30 1e-30 0 0 1 100 0");
    defer tiny.deinit();
    try eq(5, tiny.segments().len);
    try expectPoint(.init(50, -50), tiny.segments()[2].to);
    var half = try tiny.build();
    defer half.deinit();
    try balance(half);
}

test "invalid stroke bounds discard even earlier valid contours" {
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), std.math.floatMax(f32) }) |extreme| {
        var b = Builder.stroke(allocator, px(2));
        defer b.deinit();
        try b.addPolygon(&.{ point(1, 2), point(10, 10) }, false);
        try b.moveTo(point(-extreme, 0));
        try b.lineTo(point(extreme, 1));
        var p = try b.build();
        defer p.deinit();
        try eq(0, p.curves().len);
    }
}

fn bits(x: u32, y: u32) g.Point(g.Pixels) {
    return point(@bitCast(x), @bitCast(y));
}

test "tiny-skia quadratic and cubic stroker one-off regression vectors" {
    var a = Builder.stroke(allocator, px(164.683548));
    defer a.deinit();
    try a.moveTo(bits(0x43c99223, 0x42b7417e));
    try a.curveTo(bits(0x43c941c8, 0x42b3ace3), bits(0x4285d839, 0x43ed6645));
    var b = Builder.stroke(allocator, px(42.835968));
    defer b.deinit();
    try b.moveTo(bits(0x433f5370, 0x43d1f4b3));
    try b.cubicBezierTo(bits(0x43f1cd32, 0x42802ec1), bits(0x4331cb76, 0x43ea3340), bits(0x4388f498, 0x42f7f08d));
    for ([_]*Builder{ &a, &b }) |builder| {
        var p = try builder.build();
        defer p.deinit();
        try balance(p);
    }
}

test "builder is reusable after allocation failure and preserves its previous pattern" {
    var failing = testing.FailingAllocator.init(allocator, .{});
    var b = try Builder.fromSvg(failing.allocator(), "M2 3L12 3");
    defer b.deinit();
    b.style = .{ .stroke = .{} };
    try b.dashArray(&.{px(2)});
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, b.dashArray(&.{ px(7), px(8) }));
    try testing.expectError(error.OutOfMemory, b.appendSvg("M0 0H4V8H4V8H4V8H4V8H4V8H4V8H4V8H4V8H4V8H4V8H4V8H4V8"));
    try eq(point(12, 3), b.currentPosition());
    try eq(2, b.segments().len);
    failing.fail_index = std.math.maxInt(usize);
    var p = try b.build();
    defer p.deinit();
    try expect(contains(p, 3, 3) and !contains(p, 5, 3));
}

test "reused binner preserves earlier upload buffers and recovers after OOM" {
    var p = try rectangle(-200, -100, 200, 100);
    defer p.deinit();
    var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = 3 });
    var scratch = path.Binner.init(failing.allocator());
    defer scratch.deinit();
    try testing.expectError(error.OutOfMemory, scratch.bin(allocator, p.curves(), true, 1));
    failing.fail_index = std.math.maxInt(usize);
    var a = try scratch.bin(allocator, p.curves(), true, 1);
    defer a.deinit();
    var b = try scratch.bin(allocator, p.curves(), true, 2);
    defer b.deinit();
    var reference = try p.bin(allocator, 1);
    defer reference.deinit();
    try testing.expectEqualSlices(path.PathTile, reference.tiles(), a.tiles());
    try testing.expectEqualSlices(Curve, reference.curves(), a.curves());
    try expect(a.curves().ptr != b.curves().ptr);
    try eq(2 * a.bounds().size.width.value, b.bounds().size.width.value);
}

test "random curved strokes bracket the analytic normal offset on both sides" {
    // Keep curvature radii larger than the widths so offsets cannot fold.
    // These reference derivatives are evaluated directly in Bernstein form.
    var prng = std.Random.DefaultPrng.init(0x4a266216);
    const rng = prng.random();
    for (0..64) |i| {
        const a = rng.float(f32) * 60 - 30;
        const b = rng.float(f32) * 60 - 30;
        const radius = 1 + rng.float(f32) * 7;
        const cubic = i % 2 == 0;
        var builder = Builder.stroke(allocator, px(2 * radius));
        defer builder.deinit();
        try builder.moveTo(point(0, 0));
        if (cubic) {
            try builder.cubicBezierTo(point(120, 0), point(40, a), point(80, b));
        } else {
            try builder.curveTo(point(120, 0), point(60, a));
        }
        var p = try builder.build();
        defer p.deinit();
        for (1..10) |j| {
            const t = @as(f32, @floatFromInt(j)) / 10;
            const u = 1 - t;
            const y = if (cubic) 3 * u * t * (u * a + t * b) else 2 * u * t * a;
            const dy = if (cubic) 3 * (u * u * a + 2 * u * t * (b - a) - t * t * b) else 2 * (u - t) * a;
            const base = Vec.init(120 * t, y);
            const normal = Vec.init(dy, -120);
            for ([_]f32{ 1, -1 }) |sign| {
                const inside = base.add(normal.mul(sign * (radius - 0.3) / normal.length()));
                const outside = base.add(normal.mul(sign * (radius + 0.3) / normal.length()));
                try expect(contains(p, inside.x, inside.y));
                try expect(!contains(p, outside.x, outside.y));
            }
        }
    }
}
