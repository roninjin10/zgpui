//! Reference cases from GPUI geometry.rs and regressions for unit conversions,
//! half-open bounds and Zig's numeric edge cases.
const std = @import("std");
const g = @import("../geometry.zig");
const t = std.testing;
const expect = t.expect;
const eq = t.expectEqual;
const expectFmt = t.expectFmt;
const math = std.math;
const px = g.px;
const rems = g.rems;
const Pixels = g.Pixels;
const ScaledPixels = g.ScaledPixels;
const DevicePixels = g.DevicePixels;
const PrecisePixels = g.PrecisePixels;

test "angle units preserve direction and revolutions" {
    const quarter = g.radians(math.pi / 2.0);
    const angles = [_]g.Radians{ g.degrees(90), g.gradians(100), g.turns(0.25) };
    for (angles) |a| try eq(quarter, a);
    try eq(quarter.neg(), g.degrees(-90));
    try eq(quarter.neg(), g.gradians(-100));
    try eq(quarter.neg(), g.turns(-0.25));
    try eq(g.radians(@as(f32, 2.5) * math.tau), g.turns(2.5));
    try eq(quarter, g.Radians.from(g.percentage(0.25)));
    try eq(quarter, quarter.add(quarter).div(2));
}

test "pixels to i32 truncate and saturate" {
    const cases = [_]struct { f32, i32 }{
        .{ 12.9, 12 },
        .{ -12.9, -12 },
        .{ math.floatMax(f32), math.maxInt(i32) },
        .{ -math.floatMax(f32), math.minInt(i32) },
        .{ math.inf(f32), math.maxInt(i32) },
        .{ -math.inf(f32), math.minInt(i32) },
        .{ math.nan(f32), 0 },
    };
    for (cases) |pair| try eq(pair[1], px(pair[0]).toI32());
    try eq(0, px(-42).toU32());
    try eq(math.maxInt(usize), Pixels.MAX.toUsize());
    try eq(math.maxInt(u32), Pixels.MAX.toU32());
    try eq(2, Pixels.from(@as(f64, 2.1)).toUsize());
    try eq(px(123), Pixels.from(@as(usize, 123)));
    try eq(-math.floatMax(f32), Pixels.MIN.asF32());
}

test "pixel equality, hashing and total order collapse signed zero and retain NaN payloads" {
    inline for (.{ Pixels, ScaledPixels }) |T| {
        const a = T.init(-0.0);
        const b = T.init(0.0);
        try expect(a.eql(b));
        try eq(a.bits(), b.bits());
        try eq(a.hash(), b.hash());
        try eq(math.Order.eq, a.cmp(b));

        const negative_nan = T.init(@bitCast(@as(u32, 0xffc00001)));
        const inf = T.init(math.inf(f32));
        const positive_nan = T.init(@bitCast(@as(u32, 0x7fc00001)));
        const next = T.init(@bitCast(@as(u32, 0x7fc00002)));
        const ordered = [_]T{ negative_nan, inf.neg(), T.init(-1), a, T.init(1), inf, positive_nan, next };
        for (ordered, 0..) |x, i| {
            try expect(x.eql(x));
            for (ordered[i + 1 ..]) |y| {
                try expect(!x.eql(y));
                try eq(math.Order.lt, x.cmp(y));
                try eq(math.Order.gt, y.cmp(x));
            }
        }
    }
}

test "logical, scaled, physical and precise pixel arithmetic" {
    const amount = px(-1.5);
    try eq(px(-2), amount.floor());
    try eq(px(-1), amount.ceil());
    try eq(px(-2), amount.round());
    try eq(px(1.5), amount.abs());
    try eq(-1, amount.signum());
    try eq(-1, px(-0.0).signum());
    try eq(1, px(0).signum());
    try expect(math.isNan(px(math.nan(f32)).signum()));
    try eq(px(9), px(3).pow(2));
    try eq(px(-0.5), amount.rem(px(1)));
    try eq(px(10), Pixels.sum(&.{ px(4), px(6) }));
    try eq(px(12), px(3).mul(@as(usize, 4)));
    try eq(4.0, px(12).div(px(3)));
    try eq(px(1.5), px(3).half());
    try eq(px(7), px(3).clamp(px(7), px(9)));
    try eq(px(-2), amount.sub(px(0.5)));
    try eq(-1.5, amount.toF64());

    const scaled = amount.scale(1.5);
    try eq(-2.25, scaled.asF32());
    try eq(amount, scaled.toPixels(1.5));
    try eq(DevicePixels.init(-2), DevicePixels.from(scaled));
    try eq(DevicePixels.init(3), DevicePixels.from(scaled.neg()));
    try eq(DevicePixels.init(2), amount.neg().toDevicePixels(1.5));
    try eq(ScaledPixels.init(-2), ScaledPixels.from(DevicePixels.init(-2)));
    try eq(-1, DevicePixels.init(-3).half().value);
    try eq(40, DevicePixels.init(10).toBytes(4));
    try eq(math.maxInt(u32), DevicePixels.init(-1).toU32());
    try eq(math.maxInt(u64), DevicePixels.init(-1).toU64());
    try eq(math.maxInt(usize), DevicePixels.init(-1).toUsize());
    try eq(-1, DevicePixels.from(@as(u64, math.maxInt(u64))).value);
    try eq(DevicePixels.init(8), DevicePixels.from(@as(u32, 8)));

    try eq(amount, Pixels.from(PrecisePixels.from(amount)));
    try eq(1.01, PrecisePixels.init(1.009).roundToHundredth().value);
    try eq(PrecisePixels.init(5), PrecisePixels.init(7).clamp(.ZERO, .init(5)));
    try eq(PrecisePixels.init(5), PrecisePixels.init(2.5).mul(@as(usize, 2)).max(.ZERO));
    try eq(2.5, PrecisePixels.init(5).div(PrecisePixels.init(2)));
}

test "fractional percentages round trip" {
    for ([_][]const u8{ "12.5%", "0.5%", "-12.5%", "150.25%" }) |str| {
        const length = try g.Length.parse(str);
        try expectFmt(str, "{f}", .{length});
    }
}

test "parse lengths with exact suffixes and explicit resolution context" {
    const abs = try g.AbsoluteLength.parse("-1.5rem");
    try eq(px(-24), abs.toPixels(px(16)));
    try eq(rems(-1.5), abs.toRems(px(16)));
    try eq(rems(2), g.AbsoluteLength.from(px(32)).toRems(px(16)));
    try eq(px(24), abs.neg().toPixels(px(16)));
    try eq(px(5), g.relative(0.25).toPixels(.from(rems(2)), px(10)));
    try eq(px(-5), g.relative(0.25).neg().toPixels(.from(px(20)), px(10)));
    try eq(px(12), g.DefiniteLength.from(px(12)).toPixels(.ZERO, px(16)));
    try eq(@as(f32, math.phi), g.phi().fraction);
    try expect(g.Length.from({}).isZero());
    try expect(g.Length.from(rems(0)).isZero());
    try expect(g.Length.from(g.relative(0)).isZero());
    try expect(!g.auto().isZero());
    try expectFmt("auto", "{f}", .{g.auto()});
    try expectFmt("-1.5rem", "{f}", .{abs});
    try expectFmt("12px", "{f}", .{try g.Length.parse("+1.2e1px")});
    try expectFmt("4px (scaled)", "{f}", .{px(2).scale(2)});
    try expectFmt("4 px (device)", "{f}", .{DevicePixels.init(4)});
    try t.expectError(error.InvalidUnit, g.AbsoluteLength.parse("1%"));
    try t.expectError(error.InvalidUnit, g.DefiniteLength.parse("auto"));
    for ([_][]const u8{ "", " 1px", "1px ", "0x10px", "1_0rem", "px", "rem", "1", "%", "Auto", "3em", "4PX" }) |s| {
        if (g.Length.parse(s)) |_| return error.AcceptedInvalidLength else |_| {}
    }
}

fn roundTrip(value: anytype, expected: []const u8) !void {
    const T = @TypeOf(value);
    const serialized = try std.json.Stringify.valueAlloc(t.allocator, value, .{});
    defer t.allocator.free(serialized);
    try t.expectEqualStrings(expected, serialized);
    var parsed = try std.json.parseFromSlice(T, t.allocator, serialized, .{});
    defer parsed.deinit();
    try expect(std.meta.eql(value, parsed.value));
    var dynamic = try std.json.parseFromSlice(std.json.Value, t.allocator, serialized, .{});
    defer dynamic.deinit();
    var from_dynamic = try std.json.parseFromValue(T, t.allocator, dynamic.value, .{});
    defer from_dynamic.deinit();
    try expect(std.meta.eql(value, from_dynamic.value));
}

test "numeric and length JSON formats" {
    try roundTrip(px(12.5), "12.5");
    try roundTrip(DevicePixels.init(7), "7");
    try roundTrip(g.AbsoluteLength.from(px(13)), "\"13px\"");
    try roundTrip(g.DefiniteLength.from(rems(0.5)), "\"0.5rem\"");
    try roundTrip(g.Length.from(g.relative(0.125)), "\"12.5%\"");
    try roundTrip(g.auto(), "\"auto\"");
    try t.expectError(error.UnexpectedToken, std.json.parseFromSlice(Pixels, t.allocator, "\"12\"", .{}));
    try t.expectError(error.UnexpectedToken, std.json.parseFromSlice(g.Length, t.allocator, "12", .{}));
    try t.expectError(error.InvalidNumber, std.json.parseFromSlice(g.Length, t.allocator, "\"12em\"", .{}));
    inline for (.{ g.AbsoluteLength, g.DefiniteLength, g.Length }) |T| {
        var schema = try std.json.parseFromSlice(std.json.Value, t.allocator, T.json_schema, .{});
        defer schema.deinit();
        try expect(schema.value.object.contains("pattern"));
    }
}

const point = g.point;
const size = g.size;
const bounds = g.bounds;
const Point = g.Point;
const Size = g.Size;
const Bounds = g.Bounds;
const Corners = g.Corners;
const Edges = g.Edges;

fn increment(x: i32) i32 {
    return x + 1;
}

fn asPixels(x: i32) Pixels {
    return Pixels.from(x);
}

fn isThree(x: i32) bool {
    return x == 3;
}

test "point and size coordinates, transforms, axis selection and formatting" {
    const a = point(3, 7);
    const b = point(5, 2);
    try eq(Point(i32), @TypeOf(a));
    try eq(Point(f32), @TypeOf(point(1.2, 3.0)));
    try eq(point(5, 7), a.max(b));
    try eq(point(3, 2), a.min(b));
    try eq(point(0, 25), point(-5, 30).clamp(point(0, 5), point(15, 25)));
    try eq(point(3, 8), a.applyAlong(.vertical, increment));
    try eq(point(4, 7), a.applyAlong(.horizontal, increment));
    try eq(3, a.along(.horizontal));
    try eq(7, a.along(.vertical));
    try eq(point(8, 9), a.add(b));
    try eq(point(-2, 5), a.relativeTo(b));
    try eq(point(-3, -7), a.neg());
    try eq(point(6, 14), a.mul(2));
    try eq(point(-1, -3), a.neg().div(2));
    try eq(point(px(3), px(7)), a.map(asPixels));
    try eq(5.0, point(px(3), px(4)).magnitude());
    try eq(@as(i32, -2), g.half(@as(i32, -5)));
    try eq(@as(f32, -2.5), g.half(@as(f32, -5)));
    try expect(g.isZero(point(px(0), px(0))));
    try expect(!point(px(0), px(1)).isZero());
    try expect(a.eql(point(3, 7)));
    try expect(!a.eql(b));
    try expectFmt("(3, 7)", "{f}", .{a});

    const s = size(30, 40);
    const other = size(50, 20);
    try eq(size(50, 40), s.max(other));
    try eq(size(30, 20), s.min(other));
    try eq(size(30, 41), s.applyAlong(.vertical, increment));
    try eq(size(31, 40), s.applyAlong(.horizontal, increment));
    try eq(30, s.along(.horizontal));
    try eq(40, s.along(.vertical));
    try eq(point(15, 20), s.center());
    try eq(s, s.toPoint().toSize());
    try eq(s, Size(i32).fromPoint(Point(i32).fromSize(s)));
    try eq(size(-20, 20), s.sub(other));
    try eq(size(-30, -40), s.neg());
    try eq(size(80, 60), s.add(other));
    try eq(size(-15, -20), s.neg().div(2));
    try eq(size(px(60), px(80)), s.mul(px(2)));
    try eq(size(px(30), px(40)), s.map(asPixels));
    try expect(s.eql(size(30, 40)));
    try expect(!s.eql(other));
    try expectFmt("30 × 40", "{f}", .{s});

    const full = Size(g.Length).full();
    try expect(full.width.eql(.from(g.relative(1))));
    try expect(full.width.eql(full.height));
    try expect(Size(g.Length).auto().width == .auto);
    try expect((Size(g.Length){}).isZero());
    try expect(size(px(0), px(120)).isZero());
    try expect(size(px(120), px(0)).isZero());
    try expect(!size(px(-1), px(2)).isZero());
    try eq(g.AbsoluteLength.from(px(30)), s.map(asPixels).toAbsoluteLength().width);
    try eq(g.DefiniteLength.from(px(40)), s.map(asPixels).toDefiniteLength().height);
}

test "bounds join and union distinguish empty inputs" {
    const b = bounds(point(5.0, 5.0), size(5.0, 5.0));
    const other = bounds(point(20.0, 0.0), size(5.0, 5.0));
    const empty = bounds(point(0.0, 0.0), size(0.0, 10.0));
    try eq(b.unite(other), b.join(other));
    try eq(bounds(point(5.0, 0.0), size(20.0, 10.0)), b.@"union"(other));
    try eq(b, b.join(empty));
    try eq(b, empty.join(b));
    try eq(b, (Bounds(f32){}).join(b));
    try expect(!b.unite(empty).eql(b));
    try expect(empty.isEmpty() and empty.isZero());
    const inverted = Bounds(i32).fromCorners(point(5, 7), point(2, 8));
    try eq(size(-3, 1), inverted.size);
    try expect(inverted.isEmpty() and !inverted.isZero());
}

test "bounds intersection and localization respect exclusive right and bottom edges" {
    const b = bounds(point(0.0, 0.0), size(5.0, 5.0));
    const overlap = bounds(point(4.0, 4.0), size(5.0, 5.0));
    const far = bounds(point(10.0, 10.0), size(5.0, 5.0));
    try expect(b.intersects(overlap));
    try expect(!b.intersects(far));
    try expect(b.intersects(b));
    try eq(bounds(point(4.0, 4.0), size(1.0, 1.0)), b.intersect(overlap));
    try eq(bounds(point(10.0, 10.0), size(0.0, 0.0)), b.intersect(far));
    const touching = bounds(point(5.0, 2.0), size(1.0, 4.0));
    try expect(!b.intersects(touching));
    try eq(bounds(point(5.0, 2.0), size(0.0, 3.0)), b.intersect(touching));

    const frame = bounds(point(px(10), px(20)), size(px(100), px(30)));
    try eq(point(px(8), px(5)), frame.localize(point(px(18), px(25))).?);
    try expect(frame.contains(frame.origin));
    try expect(frame.localize(frame.topRight()) == null);
    try expect(frame.localize(frame.bottomLeft()) == null);
    try expect(!frame.contains(frame.bottomRight()));
    try expect(!frame.contains(point(px(9), px(20))));
    try expect(!frame.isContainedWithin(frame));
    try expect(frame.inset(px(1)).isContainedWithin(frame));
    try expectFmt("(10px, 20px) - (110px, 50px) (size 100px × 30px)", "{f}", .{frame});
}

test "all eight anchors, opposites and midpoint radii" {
    const rect = bounds(point(-4, 7), size(11, 5));
    const corners: Corners(i32) = .{ .top_left = 2, .top_right = 4, .bottom_left = 8, .bottom_right = 16 };
    try eq(corners, Corners(i32).from(corners));
    const cases = [_]struct { g.Anchor, Point(i32), i32, g.Anchor, bool, bool }{
        .{ .top_left, point(-4, 7), 2, .bottom_right, false, false },
        .{ .top_right, point(7, 7), 4, .bottom_left, false, false },
        .{ .bottom_left, point(-4, 12), 8, .top_right, false, true },
        .{ .bottom_right, point(7, 12), 16, .top_left, false, true },
        .{ .top_center, point(1, 7), 3, .bottom_center, true, false },
        .{ .bottom_center, point(1, 12), 12, .top_center, true, true },
        .{ .left_center, point(-4, 9), 5, .right_center, true, false },
        .{ .right_center, point(7, 9), 10, .left_center, true, false },
    };
    try eq(std.meta.tags(g.Anchor).len, cases.len);
    for (cases) |case| {
        const anchor = case[0];
        try eq(case[1], rect.corner(anchor));
        try eq(rect, Bounds(i32).fromAnchorAndSize(anchor, case[1], rect.size));
        try eq(case[2], corners.corner(anchor));
        try eq(case[3], anchor.opposite());
        try eq(case[4], anchor.isCenter());
        try eq(case[5], anchor.isBottom());
        for (std.meta.tags(g.Axis)) |axis| {
            try eq(axis, axis.invert().invert());
            try eq(anchor, anchor.otherSideAlong(axis).otherSideAlong(axis));
            try eq(anchor.opposite(), anchor.otherSideAlong(axis).otherSideAlong(axis.invert()));
        }
    }
    try eq(g.Anchor.top_right, g.Anchor.top_left.otherSideAlong(.horizontal));
    try eq(g.Anchor.bottom_left, g.Anchor.top_left.otherSideAlong(.vertical));
    try eq(g.Anchor.top_center, g.Anchor.top_center.otherSideAlong(.horizontal));
    try eq(g.Anchor.left_center, g.Anchor.left_center.otherSideAlong(.vertical));
    try eq(rect, Bounds(i32).centeredAt(rect.center(), rect.size));
    try eq(point(1, 9), rect.center());
    try eq(16, rect.halfPerimeter());
}

test "bounds translations, expansion, transforms and device rounding" {
    const rect = bounds(point(10, 20), size(25, 30));
    const padding = Edges(i32){ .top = 1, .right = 2, .bottom = 3, .left = 4 };
    const outer = rect.extend(padding);
    try eq(bounds(point(6, 19), size(31, 34)), outer);
    try eq(padding, rect.spaceWithin(outer));
    try eq(rect, rect.inset(2).dilate(2));
    try eq(rect, rect.add(point(-1, 2)).sub(point(-1, 2)));
    try eq(rect, rect.mul(3).div(3));
    try eq(bounds(point(11, 21), rect.size), rect.mapOrigin(increment));
    try eq(bounds(rect.origin, size(26, 31)), rect.mapSize(increment));
    const logical = rect.map(asPixels);
    try eq(logical, logical.toDevicePixels(2).toPixels(2));
    try eq(logical, logical.scale(1.5).toPixels(1.5));
    try eq(logical, logical.mul(2.0).div(2.0));
    const fractional = bounds(point(px(-0.25), px(0.25)), size(px(2.25), px(3.25)));
    const physical = fractional.toDevicePixels(2);
    try eq(-1, physical.origin.x.value);
    try eq(1, physical.origin.y.value);
    try eq(5, physical.size.width.value);
    try eq(7, physical.size.height.value);
    try eq(px(0.5), physical.toPixels(2).origin.y);
}

test "edge axes and mixed length resolution" {
    const edges: Edges(i32) = .{ .top = 1, .right = 2, .bottom = 3, .left = 4 };
    try eq(edges, Edges(i32).from(edges));
    try eq(6, edges.along(.horizontal));
    try eq(4, edges.along(.vertical));
    try eq(Edges(i32){ .top = 1, .right = 3, .bottom = 3, .left = 5 }, edges.applyAlong(.horizontal, increment));
    try eq(Edges(i32){ .top = 2, .right = 2, .bottom = 4, .left = 4 }, edges.applyAlong(.vertical, increment));
    try expect(edges.any(isThree));
    try expect(!Edges(i32).all(2).any(isThree));
    try eq(edges.mul(2), edges.add(edges));
    try expect(edges.mul(Edges(i32).all(2)).eql(edges.mul(2)));
    try eq(px(4), edges.map(asPixels).max());
    try eq(ScaledPixels.init(10), edges.map(asPixels).scale(2.5).max());
    try eq(Edges(Pixels).all(px(2)), Edges(Pixels).from(2.0));
    try eq(Edges(Pixels).all(px(2)), Edges(Pixels).from(px(2)));

    try expect(Edges(g.Length).auto().left == .auto);
    inline for (.{ g.Length, g.DefiniteLength, g.AbsoluteLength }) |T| try expect(Edges(T).zero().isZero());
    const parent = Size(g.AbsoluteLength).init(.from(px(100)), .from(rems(2)));
    const mixed = Edges(g.DefiniteLength){
        .top = g.relative(0.25),
        .right = g.relative(0.5),
        .bottom = .from(px(7)),
        .left = .from(rems(0.5)),
    };
    try eq(Edges(Pixels){ .top = px(8), .right = px(50), .bottom = px(7), .left = px(8) }, mixed.toPixels(parent, px(16)));
    try eq(Edges(Pixels).all(px(24)), Edges(g.AbsoluteLength).all(.from(rems(1.5))).toPixels(px(16)));
}

test "corner radius clamping uses smaller dimension for all four radii" {
    const values: Corners(i32) = .{ .top_left = 1, .top_right = 5, .bottom_right = 10, .bottom_left = 25 };
    try expect(values.mul(2).eql(values.mul(Corners(i32).all(2))));
    const radii = values.map(asPixels);
    const expected: Corners(Pixels) = .{ .top_left = px(1), .top_right = px(5), .bottom_right = px(6), .bottom_left = px(6) };
    try eq(expected, radii.clampRadiiForQuadSize(size(px(30), px(12))));
    try eq(expected, radii.clampRadiiForQuadSize(size(px(12), px(30))));
    try eq(ScaledPixels.init(50), radii.scale(2).max());
    try eq(Corners(Pixels).all(px(8)), Corners(g.AbsoluteLength).all(.from(rems(0.5))).toPixels(px(16)));
    try eq(Corners(Pixels).all(px(8)), Corners(Pixels).from(8.0));
    try eq(Corners(Pixels).all(px(8)), Corners(Pixels).from(px(8)));
    try expect((Corners(Pixels){}).isZero());
    try expect(!radii.isZero());
}

test "refinement overlays preserve omitted fields and merge in cascade order" {
    const T = Point(Pixels);
    const Patch = T.Refinement;
    try eq(g.PointRefinement(Pixels), Patch);
    const empty: Patch = .{};
    const x: Patch = .{ .x = px(3) };
    const y: Patch = .{ .y = px(4) };
    const both: Patch = .{ .x = px(3), .y = px(4) };
    const expected = point(px(3), px(4));
    try expect(empty.isEmpty() and !empty.isSome());
    try expect(!x.isEmpty() and x.isSome());
    try eq(both, x.refined(y));
    try eq(both, Patch.fromCascade(&.{ x, null, y, empty }));
    try eq(expected, T.fromCascade(&.{ .{ .y = px(9) }, x, null, y, empty }));
    try eq(expected, T.fromRefinement(both));
    try eq(point(px(3), px(0)), T.fromRefinement(x));
    try expect(both.isSupersetOf(x) and both.isSupersetOf(empty));
    try expect(!x.isSupersetOf(both));
    try expect(!x.isSupersetOf(.{ .x = px(4) }));
    try expect(expected.isSupersetOf(both));
    try expect(!expected.isSupersetOf(.{ .y = px(5) }));
    try eq(y, both.subtract(x));
    try eq(y, expected.subtract(x));
    try eq(x, expected.subtract(y));
    try eq(empty, both.subtract(both));
    try eq(both, expected.subtract(.{ .x = px(5) }));
    try eq(empty, expected.subtract(both));
    var position = point(px(1), px(2));
    var change = x;
    change.refine(y);
    position.refine(change);
    try eq(expected, position);

    const optional = Point(?i32).init(1, 2);
    const remove_x: Point(?i32).Refinement = .{ .x = @as(?i32, null) };
    try eq(Point(?i32).init(null, 2), optional.refined(remove_x));
}

test "size, bounds, edge and corner refinements use the same optional-field contract" {
    const extent = size(30, 20).refined(.{ .width = 100 });
    try eq(size(100, 20), extent);
    const frame = bounds(point(-1, -1), extent);
    const patch = g.BoundsRefinement(i32){ .origin = point(4, 3) };
    const updated = frame.refined(patch);
    try eq(bounds(point(4, 3), extent), updated);
    try eq(g.BoundsRefinement(i32){ .size = extent }, updated.subtract(patch));
    try expect(updated.isSupersetOf(patch));
    try eq(Edges(i32){ .top = 3, .bottom = 40 }, Edges(i32).fromRefinement(.{ .top = 3, .bottom = 40 }));
    const radii = Corners(i32).all(10).refined(.{ .top_left = 5, .bottom_right = 8 });
    try eq(Corners(i32){ .top_left = 5, .top_right = 10, .bottom_right = 8, .bottom_left = 10 }, radii);
    try expect(radii.isSupersetOf(.{ .top_left = 5 }));
    try expect((g.CornersRefinement(i32){}).isEmpty());
}

test "JSON preserves axis and grid variant spelling, numeric units and omitted refinement keys" {
    try roundTrip(g.Axis.vertical, "\"Vertical\"");
    try roundTrip(g.Axis.horizontal, "\"Horizontal\"");
    const grid = g.GridLocation{ .row = .{ .start = .{ .line = -2 }, .end = .{ .span = 3 } } };
    try roundTrip(grid,
        \\{"row":{"start":{"Line":-2},"end":{"Span":3}},"column":{"start":"Auto","end":"Auto"}}
    );
    try roundTrip(bounds(point(px(1), px(2)), size(px(3), px(4))),
        \\{"origin":{"x":1,"y":2},"size":{"width":3,"height":4}}
    );
    try roundTrip(g.PointRefinement(Pixels){ .x = px(4) },
        \\{"x":4}
    );
    try roundTrip(g.SizeRefinement(g.Length){ .height = .auto },
        \\{"height":"auto"}
    );
    try roundTrip(g.CornersRefinement(g.AbsoluteLength){ .top_right = .from(rems(2)) },
        \\{"top_right":"2rem"}
    );
    try roundTrip(g.EdgesRefinement(Pixels){}, "{}");
}

test "pixel shapes retain upstream field offsets, sizes and alignment" {
    inline for (.{ Pixels, ScaledPixels, DevicePixels, PrecisePixels }) |T| {
        const stride = @sizeOf(T);
        try eq(if (T == PrecisePixels) 8 else 4, stride);
        inline for (.{ Point(T), Size(T), Bounds(T), Edges(T), Corners(T) }) |Shape| {
            try eq(@alignOf(T), @alignOf(Shape));
            const info = @typeInfo(Shape).@"struct";
            const step = if (Shape == Bounds(T)) 2 * stride else stride;
            try eq(step * info.field_names.len, @sizeOf(Shape));
            inline for (info.field_names, 0..) |field, i| {
                try eq(step * i, @offsetOf(Shape, field));
            }
        }
    }
}

test "rectangle operations agree with exhaustive integer hit tests" {
    const fixed = bounds(point(-1, -2), size(3, 4));
    for (0..8) |i| {
        for (0..8) |j| {
            const x = @as(i32, @intCast(i)) - 4;
            const y = @as(i32, @intCast(j)) - 4;
            for (1..5) |width| {
                for (1..5) |height| {
                    const rect = bounds(point(x, y), Size(i32).init(@intCast(width), @intCast(height)));
                    const overlap = fixed.intersect(rect);
                    const enclosing = fixed.unite(rect);
                    try eq(overlap, rect.intersect(fixed));
                    try eq(enclosing, rect.unite(fixed));
                    try eq(fixed.intersects(rect), rect.intersects(fixed));
                    var covered: i32 = 0;
                    for (0..12) |col| {
                        for (0..12) |row| {
                            const p = point(@as(i32, @intCast(col)) - 4, @as(i32, @intCast(row)) - 4);
                            const a = fixed.contains(p);
                            const b = rect.contains(p);
                            try eq(a and b, overlap.contains(p));
                            if (a and b) covered += 1;
                            if (a or b) try expect(enclosing.contains(p));
                        }
                    }
                    try eq(covered, overlap.size.width * overlap.size.height);
                    try eq(covered > 0, fixed.intersects(rect));
                }
            }
        }
    }
}

test "generic operations preserve dimensions, signed zero equality and hashes" {
    try eq(-3, g.half(-7));
    try eq(1.25, g.half(2.5));
    try eq(8, g.along(size(4, 8), .vertical));
    try eq(point(3, 4), g.applyAlong(point(2, 4), .horizontal, increment));
    try eq(size(px(24), px(8)), size(rems(1.5), rems(0.5)).mul(px(16)));
    try eq(size(ScaledPixels.init(12), ScaledPixels.init(4)), size(3.0, 1.0).mul(ScaledPixels.init(4)));
    const a = bounds(point(px(0), px(-0.0)), size(px(20), px(40)));
    const b = bounds(point(px(-0.0), px(0)), size(px(20), px(40)));
    try expect(a.eql(b));
    try eq(a.hash(), b.hash());
    try expect(a.hash() != a.dilate(px(1)).hash());
    try eq(point(1, 2).hash(), point(1, 2).hash());
    try eq(size(-0.0, 2.0).hash(), size(0.0, 2.0).hash());
}

test "serialized shapes require full fields while refinements accept omissions" {
    try t.expectError(error.MissingField, std.json.parseFromSlice(Point(Pixels), t.allocator, "{\"x\":2}", .{}));
    try t.expectError(error.MissingField, std.json.parseFromSlice(Bounds(i32), t.allocator, "{\"origin\":{\"x\":0,\"y\":0}}", .{}));
    try t.expectError(error.MissingField, std.json.parseFromSlice(g.GridLocation, t.allocator, "{}", .{}));
    try t.expectError(error.InvalidEnumTag, std.json.parseFromSlice(g.GridPlacement, t.allocator, "\"auto\"", .{}));
    try roundTrip(g.PointRefinement(Pixels){ .y = px(2) }, "{\"y\":2}");
    inline for (.{ Point(Pixels), g.GridLocation, g.PointRefinement(Pixels), g.EdgesRefinement(g.Length), g.CornersRefinement(g.AbsoluteLength) }) |T| {
        var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, T.json_schema, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const field_count = @typeInfo(T).@"struct".field_names.len;
        try eq(field_count, obj.get("properties").?.object.count());
        const required = if (T == Point(Pixels) or T == g.GridLocation) field_count else 0;
        try eq(required, obj.get("required").?.array.items.len);
    }
}

test "Half, Along and IsZero dispatch for borrowed units, numbers and custom coordinates" {
    const Cell = struct {
        span: i32,

        pub fn half(self: *const @This()) @This() {
            return .{ .span = @divFloor(self.span, 2) };
        }

        pub fn isZero(self: *const @This()) bool {
            return self.span <= 0;
        }
    };
    const odd: i32 = -5;
    try eq(-2, g.half(&odd));
    const cell = Cell{ .span = -5 };
    try eq(-3, g.Half(Cell).half(cell).span);
    try eq(-3, g.half(&cell).span);
    try expect(g.IsZero(Cell).isZero(cell));
    try expect(g.isZero(&cell));
    try expect(!g.isZero(&odd));
    try eq(@as(f32, -2.5), g.Half(f32).half(-5));
    try expect(math.signbit(g.half(px(-0.0)).value));

    const extent = size(px(6), px(0));
    try expect(g.isZero(&extent));
    try eq(Pixels, g.Along(@TypeOf(extent)).Unit);
    try eq(px(6), g.along(&extent, .horizontal));
    try eq(size(px(3), px(0)), g.applyAlong(&extent, .horizontal, Pixels.half));
    const sides = Edges(i32){ .top = 5, .left = -5, .right = 7, .bottom = 8 };
    const A = g.Along(*const Edges(i32));
    try eq(i32, A.Unit);
    try eq(2, A.along(&sides, .horizontal));
    try eq(Edges(i32){ .top = 5, .left = -2, .right = 3, .bottom = 8 }, A.applyAlong(&sides, .horizontal, g.half));
}

test "assignment arithmetic retains wrappers for dimensionless quotients" {
    inline for (.{ Pixels, ScaledPixels }) |T| {
        var x = T.init(-15);
        x.addAssign(.init(5));
        x.subAssign(.init(1));
        x.mulAssign(3);
        x.divAssign(T.init(2));
        try eq(T.init(-16.5), x);
        try eq(@as(f32, -8.25), x.div(T.init(2)));
        x.remAssign(.init(3));
        try eq(T.init(-1.5), x);
        x.divAssign(0.5);
        try eq(T.init(-3), x);
    }
    var pos = point(px(-4), px(2));
    pos.addAssign(point(px(6), px(3)));
    pos.subAssign(point(px(1), px(2)));
    pos.mulAssign(2.5);
    try eq(point(px(2.5), px(7.5)), pos);
    var extent = size(px(3), px(2));
    extent.mulAssign(1.5);
    try eq(size(px(4.5), px(3)), extent);
    var rect = bounds(pos, extent);
    rect.mulAssign(-2);
    try eq(bounds(point(px(-5), px(-15)), size(px(-9), px(-6))), rect);
    var sides = Edges(i32).all(3);
    sides.mulAssign(5);
    try eq(Edges(i32).all(15), sides);
    var radii = Corners(Pixels).all(px(5));
    radii.mulAssign(0.5);
    try eq(Corners(Pixels).all(px(2.5)), radii);
    try eq(size(px(10), px(20)), size(rems(1), rems(2)).mul(px(10)));
}

test "generic size multiplication infers a different output coordinate type" {
    const Fraction = struct {
        value: f32,

        pub fn default() @This() {
            return .{ .value = 0 };
        }

        pub fn mul(self: @This(), base: Pixels) Pixels {
            return base.mul(self.value);
        }
    };
    const fractions = Size(Fraction){ .height = .{ .value = 0.75 } };
    try eq(size(px(0), px(15)), fractions.mul(px(20)));
}
