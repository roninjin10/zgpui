//! GPUI coordinates, layout lengths and axis-aligned shapes.
//!
//! Logical pixels describe a layout. Scaling produces floating device
//! coordinates for the renderer. Use toDevicePixels to snap a rectangle
//! to the nearest integer when talking to the window system.
//!
//!     const frame = bounds(point(px(10), px(20)), size(px(100), px(30)));
//!     const hit = frame.localize(point(px(18), px(25))).?;
//!     // hit is (8px, 5px)
const std = @import("std");
const units = @import("geometry/units.zig");
const lengths = @import("geometry/lengths.zig");

pub const Pixels = units.Pixels;
pub const PrecisePixels = units.PrecisePixels;
pub const ScaledPixels = units.ScaledPixels;
pub const DevicePixels = units.DevicePixels;
pub const Rems = units.Rems;
pub const Radians = units.Radians;
pub const Percentage = units.Percentage;
pub const px = units.px;
pub const rems = units.rems;
pub const radians = units.radians;
pub const degrees = units.degrees;
pub const gradians = units.gradians;
pub const turns = units.turns;
pub const percentage = units.percentage;
pub const canonicalFloatBits = units.canonicalFloatBits;
pub const canonicalFloatCmp = units.canonicalFloatCmp;

pub const AbsoluteLength = lengths.AbsoluteLength;
pub const DefiniteLength = lengths.DefiniteLength;
pub const Length = lengths.Length;
pub const relative = lengths.relative;
pub const phi = lengths.phi;
pub const auto = lengths.auto;

const records = @import("geometry/json.zig");
const axes = @import("geometry/axes.zig");
const arith = @import("geometry/arithmetic.zig");
const Updates = @import("geometry/refinement.zig").Updates;
const Writer = std.Io.Writer;

pub const Axis = axes.Axis;
pub const Anchor = axes.Anchor;
pub const GridLocation = axes.GridLocation;
pub const GridPlacement = axes.GridPlacement;
pub const Half = arith.Half;
pub const IsZero = arith.IsZero;
pub const half = arith.half;
pub const isZero = arith.isZero;

/// Read or transform an axis without assuming a particular coordinate type.
/// For edges, reading sums both sides and transforming visits each separately.
pub fn Along(comptime T: type) type {
    return struct {
        pub const Unit = @typeInfo(@TypeOf(arith.Value(T).along)).@"fn".return_type.?;

        pub fn along(value: T, axis: Axis) Unit {
            return value.along(axis);
        }

        pub fn applyAlong(value: T, axis: Axis, f: anytype) arith.Value(T) {
            return value.applyAlong(axis, f);
        }
    };
}

pub fn along(value: anytype, axis: Axis) Along(@TypeOf(value)).Unit {
    return Along(@TypeOf(value)).along(value, axis);
}

pub fn applyAlong(value: anytype, axis: Axis, f: anytype) arith.Value(@TypeOf(value)) {
    return Along(@TypeOf(value)).applyAlong(value, axis, f);
}

/// Unsuffixed literal pairs should remain usable at run time.
fn Coordinate(comptime T: type) type {
    return switch (T) {
        comptime_int => i32,
        comptime_float => f32,
        else => T,
    };
}

pub fn point(x: anytype, y: anytype) Point(Coordinate(@TypeOf(x, y))) {
    return .init(x, y);
}

pub fn size(width: anytype, height: anytype) Size(Coordinate(@TypeOf(width, height))) {
    return .init(width, height);
}

pub fn bounds(origin: anytype, extent: Size(@TypeOf(origin.x))) Bounds(@TypeOf(origin.x)) {
    return .init(origin, extent);
}

pub fn PointRefinement(comptime T: type) type {
    return struct {
        x: ?T = null,
        y: ?T = null,

        pub const Refinement = @This();
        const Update = Updates(@This(), Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;
        pub const isEmpty = Update.isEmpty;
        pub const isSome = Update.isSome;
        pub const jsonStringify = Update.jsonStringify;
        pub const json_schema = records.recordSchema(@This());
    };
}

/// A location or translation. The screen's positive y direction is down.
pub fn Point(comptime T: type) type {
    return struct {
        x: T = arith.zero(T),
        y: T = arith.zero(T),

        const Self = @This();
        pub const json_schema = records.recordSchema(Self);
        pub const jsonParse = records.Record(Self).parse;
        pub const jsonParseFromValue = records.Record(Self).parseFromValue;
        pub const Refinement = PointRefinement(T);
        const Update = Updates(Self, Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;

        pub fn fromRefinement(change: Refinement) Self {
            return refined(.{}, change);
        }

        pub fn hash(self: Self) u64 {
            return arith.hashPair(self.x, self.y);
        }

        pub fn init(x: T, y: T) Self {
            return .{ .x = x, .y = y };
        }

        pub fn fromSize(extent: Size(T)) Self {
            return .init(extent.width, extent.height);
        }

        pub fn toSize(self: Self) Size(T) {
            return .init(self.x, self.y);
        }

        pub fn eql(self: Self, other: Self) bool {
            return arith.eql(self.x, other.x) and arith.eql(self.y, other.y);
        }

        pub fn isZero(self: Self) bool {
            return arith.isZero(self.x) and arith.isZero(self.y);
        }

        pub fn map(self: Self, f: anytype) Point(@TypeOf(f(self.x))) {
            return .init(f(self.x), f(self.y));
        }

        pub fn along(self: Self, axis: Axis) T {
            return if (axis == .horizontal) self.x else self.y;
        }

        pub fn applyAlong(self: Self, axis: Axis, f: anytype) Self {
            return switch (axis) {
                .horizontal => .init(f(self.x), self.y),
                .vertical => .init(self.x, f(self.y)),
            };
        }

        pub fn scale(self: Self, factor: f32) Point(ScaledPixels) {
            return .init(self.x.scale(factor), self.y.scale(factor));
        }

        pub fn toDevicePixels(self: Self, factor: f32) Point(DevicePixels) {
            return .init(self.x.toDevicePixels(factor), self.y.toDevicePixels(factor));
        }

        pub fn toPixels(self: Self, factor: f32) Point(Pixels) {
            return .init(self.x.toPixels(factor), self.y.toPixels(factor));
        }

        /// GPUI squares the components at f32 precision before widening the sum.
        pub fn magnitude(self: Self) f64 {
            const x = self.x.asF32();
            const y = self.y.asF32();
            return @sqrt(@as(f64, x * x + y * y));
        }

        pub fn relativeTo(self: Self, origin: Self) Self {
            return self.sub(origin);
        }

        pub fn add(self: Self, rhs: Self) Self {
            return .init(arith.plus(self.x, rhs.x), arith.plus(self.y, rhs.y));
        }

        pub fn sub(self: Self, rhs: Self) Self {
            return .init(arith.minus(self.x, rhs.x), arith.minus(self.y, rhs.y));
        }

        pub fn addAssign(self: *Self, rhs: Self) void {
            self.* = self.add(rhs);
        }

        pub fn subAssign(self: *Self, rhs: Self) void {
            self.* = self.sub(rhs);
        }

        pub fn neg(self: Self) Self {
            return .init(arith.negative(self.x), arith.negative(self.y));
        }

        pub fn mul(self: Self, scalar: anytype) Self {
            return .init(arith.times(self.x, scalar), arith.times(self.y, scalar));
        }

        pub fn mulAssign(self: *Self, scalar: anytype) void {
            self.* = self.mul(scalar);
        }

        pub fn div(self: Self, scalar: anytype) Self {
            return .init(arith.divide(self.x, scalar), arith.divide(self.y, scalar));
        }

        pub fn max(self: Self, other: Self) Self {
            return .init(arith.larger(self.x, other.x), arith.larger(self.y, other.y));
        }

        pub fn min(self: Self, other: Self) Self {
            return .init(arith.smaller(self.x, other.x), arith.smaller(self.y, other.y));
        }

        pub fn clamp(self: Self, lower: Self, upper: Self) Self {
            return self.max(lower).min(upper);
        }

        pub fn format(self: Self, writer: *Writer) Writer.Error!void {
            try writer.writeAll("(");
            try arith.display(self.x, writer);
            try writer.writeAll(", ");
            try arith.display(self.y, writer);
            try writer.writeAll(")");
        }
    };
}

pub fn SizeRefinement(comptime T: type) type {
    return struct {
        width: ?T = null,
        height: ?T = null,

        pub const Refinement = @This();
        const Update = Updates(@This(), Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;
        pub const isEmpty = Update.isEmpty;
        pub const isSome = Update.isSome;
        pub const jsonStringify = Update.jsonStringify;
        pub const json_schema = records.recordSchema(@This());
    };
}

pub fn Size(comptime T: type) type {
    return struct {
        width: T = arith.zero(T),
        height: T = arith.zero(T),

        const Self = @This();
        pub const json_schema = records.recordSchema(Self);
        pub const jsonParse = records.Record(Self).parse;
        pub const jsonParseFromValue = records.Record(Self).parseFromValue;
        pub const Refinement = SizeRefinement(T);
        const Update = Updates(Self, Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;

        pub fn fromRefinement(change: Refinement) Self {
            return refined(.{}, change);
        }

        pub fn hash(self: Self) u64 {
            return arith.hashPair(self.width, self.height);
        }

        pub fn init(width: T, height: T) Self {
            return .{ .width = width, .height = height };
        }

        pub fn fromPoint(position: Point(T)) Self {
            return .init(position.x, position.y);
        }

        pub fn toPoint(self: Self) Point(T) {
            return .init(self.width, self.height);
        }

        pub fn toAbsoluteLength(self: Self) Size(AbsoluteLength) {
            return .init(.from(self.width), .from(self.height));
        }

        pub fn toDefiniteLength(self: Self) Size(DefiniteLength) {
            return .init(.from(self.width), .from(self.height));
        }

        pub fn full() Self {
            return .init(.from(relative(1)), .from(relative(1)));
        }

        pub fn auto() Self {
            return .init(.auto, .auto);
        }

        pub fn eql(self: Self, other: Self) bool {
            return arith.eql(self.width, other.width) and arith.eql(self.height, other.height);
        }

        /// A zero width OR a zero height makes the area zero.
        pub fn isZero(self: Self) bool {
            return arith.isZero(self.width) or arith.isZero(self.height);
        }

        pub fn map(self: Self, f: anytype) Size(@TypeOf(f(self.width))) {
            return .init(f(self.width), f(self.height));
        }

        pub fn center(self: Self) Point(T) {
            return .init(arith.half(self.width), arith.half(self.height));
        }

        pub fn scale(self: Self, factor: f32) Size(ScaledPixels) {
            return .init(self.width.scale(factor), self.height.scale(factor));
        }

        pub fn toDevicePixels(self: Self, factor: f32) Size(DevicePixels) {
            return .init(self.width.toDevicePixels(factor), self.height.toDevicePixels(factor));
        }

        pub fn toPixels(self: Self, factor: f32) Size(Pixels) {
            return .init(self.width.toPixels(factor), self.height.toPixels(factor));
        }

        pub fn along(self: Self, axis: Axis) T {
            return if (axis == .horizontal) self.width else self.height;
        }

        pub fn applyAlong(self: Self, axis: Axis, f: anytype) Self {
            return switch (axis) {
                .horizontal => .init(f(self.width), self.height),
                .vertical => .init(self.width, f(self.height)),
            };
        }

        pub fn add(self: Self, rhs: Self) Self {
            return .init(arith.plus(self.width, rhs.width), arith.plus(self.height, rhs.height));
        }

        pub fn sub(self: Self, rhs: Self) Self {
            return .init(arith.minus(self.width, rhs.width), arith.minus(self.height, rhs.height));
        }

        pub fn neg(self: Self) Self {
            return .init(arith.negative(self.width), arith.negative(self.height));
        }

        /// A size of dimensionless factors times a pixel value becomes a
        /// pixel size. Multiplication by a numeric scalar keeps the unit.
        pub fn mul(self: Self, factor: anytype) Size(@TypeOf(arith.times(self.width, factor))) {
            return .init(arith.times(self.width, factor), arith.times(self.height, factor));
        }

        pub fn mulAssign(self: *Self, scalar: anytype) void {
            self.* = self.mul(scalar);
        }

        pub fn div(self: Self, scalar: anytype) Self {
            return .init(arith.divide(self.width, scalar), arith.divide(self.height, scalar));
        }

        pub fn max(self: Self, other: Self) Self {
            return .init(
                if (arith.le(other.width, self.width)) self.width else other.width,
                if (arith.le(other.height, self.height)) self.height else other.height,
            );
        }

        pub fn min(self: Self, other: Self) Self {
            return .init(
                if (arith.le(other.width, self.width)) other.width else self.width,
                if (arith.le(other.height, self.height)) other.height else self.height,
            );
        }

        pub fn format(self: Self, writer: *Writer) Writer.Error!void {
            try arith.display(self.width, writer);
            try writer.writeAll(" × ");
            try arith.display(self.height, writer);
        }
    };
}

pub fn BoundsRefinement(comptime T: type) type {
    return struct {
        origin: ?Point(T) = null,
        size: ?Size(T) = null,

        pub const Refinement = @This();
        const Update = Updates(@This(), Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;
        pub const isEmpty = Update.isEmpty;
        pub const isSome = Update.isSome;
        pub const jsonStringify = Update.jsonStringify;
        pub const json_schema = records.recordSchema(@This());
    };
}

/// Axis-aligned rectangle with half-open hit testing. Construction preserves
/// negative extents. Empty rectangles have at least one non-positive extent.
pub fn Bounds(comptime T: type) type {
    return struct {
        origin: Point(T) = .{},
        size: Size(T) = .{},

        const Self = @This();
        pub const json_schema = records.recordSchema(Self);
        pub const jsonParse = records.Record(Self).parse;
        pub const jsonParseFromValue = records.Record(Self).parseFromValue;
        pub const Refinement = BoundsRefinement(T);
        const Update = Updates(Self, Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;

        pub fn fromRefinement(change: Refinement) Self {
            return refined(.{}, change);
        }

        pub fn hash(self: Self) u64 {
            return arith.hashPair(self.origin, self.size);
        }

        pub fn init(origin: Point(T), extent: Size(T)) Self {
            return .{ .origin = origin, .size = extent };
        }

        pub fn fromCorners(top_left: Point(T), bottom_right: Point(T)) Self {
            return .init(top_left, bottom_right.sub(top_left).toSize());
        }

        pub fn fromAnchorAndSize(anchor: Anchor, location: Point(T), extent: Size(T)) Self {
            const x = switch (anchor) {
                .top_left, .bottom_left, .left_center => location.x,
                .top_center, .bottom_center => arith.minus(location.x, arith.half(extent.width)),
                .top_right, .bottom_right, .right_center => arith.minus(location.x, extent.width),
            };
            const y = switch (anchor) {
                .top_left, .top_right, .top_center => location.y,
                .left_center, .right_center => arith.minus(location.y, arith.half(extent.height)),
                .bottom_left, .bottom_right, .bottom_center => arith.minus(location.y, extent.height),
            };
            return .init(.init(x, y), extent);
        }

        pub fn centeredAt(location: Point(T), extent: Size(T)) Self {
            return .init(location.sub(extent.center()), extent);
        }

        pub fn eql(self: Self, other: Self) bool {
            return self.origin.eql(other.origin) and self.size.eql(other.size);
        }

        pub fn top(self: Self) T {
            return self.origin.y;
        }

        pub fn bottom(self: Self) T {
            return arith.plus(self.origin.y, self.size.height);
        }

        pub fn left(self: Self) T {
            return self.origin.x;
        }

        pub fn right(self: Self) T {
            return arith.plus(self.origin.x, self.size.width);
        }

        pub fn topRight(self: Self) Point(T) {
            return .init(self.right(), self.top());
        }

        pub fn bottomRight(self: Self) Point(T) {
            return self.origin.add(self.size.toPoint());
        }

        pub fn bottomLeft(self: Self) Point(T) {
            return .init(self.left(), self.bottom());
        }

        pub fn center(self: Self) Point(T) {
            return self.origin.add(self.size.center());
        }

        pub fn topCenter(self: Self) Point(T) {
            return .init(arith.plus(self.left(), arith.half(self.size.width)), self.top());
        }

        pub fn bottomCenter(self: Self) Point(T) {
            return .init(arith.plus(self.left(), arith.half(self.size.width)), self.bottom());
        }

        pub fn leftCenter(self: Self) Point(T) {
            return .init(self.left(), arith.plus(self.top(), arith.half(self.size.height)));
        }

        pub fn rightCenter(self: Self) Point(T) {
            return .init(self.right(), arith.plus(self.top(), arith.half(self.size.height)));
        }

        pub fn corner(self: Self, anchor: Anchor) Point(T) {
            return switch (anchor) {
                .top_left => self.origin,
                .top_right => self.topRight(),
                .bottom_left => self.bottomLeft(),
                .bottom_right => self.bottomRight(),
                .top_center => self.topCenter(),
                .bottom_center => self.bottomCenter(),
                .left_center => self.leftCenter(),
                .right_center => self.rightCenter(),
            };
        }

        pub fn halfPerimeter(self: Self) T {
            return arith.plus(self.size.width, self.size.height);
        }

        pub fn dilate(self: Self, amount: T) Self {
            return self.extend(.all(amount));
        }

        pub fn extend(self: Self, amount: Edges(T)) Self {
            return .init(
                self.origin.sub(.init(amount.left, amount.top)),
                self.size.add(.init(amount.along(.horizontal), amount.along(.vertical))),
            );
        }

        pub fn inset(self: Self, amount: T) Self {
            return self.dilate(arith.negative(amount));
        }

        /// Strict overlap on both axes. A shared edge alone does not count.
        pub fn intersects(self: Self, other: Self) bool {
            return arith.lt(self.left(), other.right()) and arith.lt(other.left(), self.right()) and
                arith.lt(self.top(), other.bottom()) and arith.lt(other.top(), self.bottom());
        }

        /// Preserve the later origin and clamp disjoint extents to zero.
        pub fn intersect(self: Self, other: Self) Self {
            const first = self.origin.max(other.origin);
            const last = self.bottomRight().min(other.bottomRight()).max(first);
            return .fromCorners(first, last);
        }

        /// The bounding rectangle enclosing both pairs of corners. This
        /// includes empty rectangles, whose origin can still enlarge it.
        pub fn unite(self: Self, other: Self) Self {
            return .fromCorners(self.origin.min(other.origin), self.bottomRight().max(other.bottomRight()));
        }

        pub const @"union" = unite;

        /// Like unite, ignoring empty rectangles.
        pub fn join(self: Self, other: Self) Self {
            if (self.isEmpty()) return other;
            if (other.isEmpty()) return self;
            return self.unite(other);
        }

        pub fn spaceWithin(self: Self, outer: Self) Edges(T) {
            return .{
                .top = arith.minus(self.top(), outer.top()),
                .right = arith.minus(outer.right(), self.right()),
                .bottom = arith.minus(outer.bottom(), self.bottom()),
                .left = arith.minus(self.left(), outer.left()),
            };
        }

        pub fn contains(self: Self, p: Point(T)) bool {
            return arith.le(self.left(), p.x) and arith.lt(p.x, self.right()) and
                arith.le(self.top(), p.y) and arith.lt(p.y, self.bottom());
        }

        /// GPUI tests both corner points. Consequently a rectangle sharing
        /// the outer right or bottom edge fails this check.
        pub fn isContainedWithin(self: Self, other: Self) bool {
            return other.contains(self.origin) and other.contains(self.bottomRight());
        }

        pub fn localize(self: Self, p: Point(T)) ?Point(T) {
            if (!self.contains(p)) return null;
            return p.relativeTo(self.origin);
        }

        pub fn isEmpty(self: Self) bool {
            return arith.le(self.size.width, arith.zero(T)) or arith.le(self.size.height, arith.zero(T));
        }

        pub fn isZero(self: Self) bool {
            return self.size.isZero();
        }

        pub fn map(self: Self, f: anytype) Bounds(@TypeOf(f(self.origin.x))) {
            return .init(self.origin.map(f), self.size.map(f));
        }

        pub fn mapOrigin(self: Self, f: anytype) Self {
            return .init(self.origin.map(f), self.size);
        }

        pub fn mapSize(self: Self, f: anytype) Self {
            return .init(self.origin, self.size.map(f));
        }

        pub fn add(self: Self, offset: Point(T)) Self {
            return .init(self.origin.add(offset), self.size);
        }

        pub fn sub(self: Self, offset: Point(T)) Self {
            return .init(self.origin.sub(offset), self.size);
        }

        pub fn mul(self: Self, scalar: anytype) Self {
            return .init(self.origin.mul(scalar), self.size.mul(scalar));
        }

        pub fn mulAssign(self: *Self, scalar: anytype) void {
            self.* = self.mul(scalar);
        }

        pub fn div(self: Self, scalar: anytype) Self {
            return .init(self.origin.div(scalar), self.size.div(scalar));
        }

        pub fn scale(self: Self, factor: f32) Bounds(ScaledPixels) {
            return .init(self.origin.scale(factor), self.size.scale(factor));
        }

        /// Round origin and extent independently, not the two corners.
        pub fn toDevicePixels(self: Self, factor: f32) Bounds(DevicePixels) {
            return .init(self.origin.toDevicePixels(factor), self.size.toDevicePixels(factor));
        }

        pub fn toPixels(self: Self, factor: f32) Bounds(Pixels) {
            return .init(self.origin.toPixels(factor), self.size.toPixels(factor));
        }

        pub fn format(self: Self, writer: *Writer) Writer.Error!void {
            try writer.print("{f} - {f} (size {f})", .{ self.origin, self.bottomRight(), self.size });
        }
    };
}

pub fn EdgesRefinement(comptime T: type) type {
    return struct {
        top: ?T = null,
        right: ?T = null,
        bottom: ?T = null,
        left: ?T = null,

        pub const Refinement = @This();
        const Update = Updates(@This(), Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;
        pub const isEmpty = Update.isEmpty;
        pub const isSome = Update.isSome;
        pub const jsonStringify = Update.jsonStringify;
        pub const json_schema = records.recordSchema(@This());
    };
}

/// Per-side values in clockwise order, starting at the top.
pub fn Edges(comptime T: type) type {
    return struct {
        top: T = arith.zero(T),
        right: T = arith.zero(T),
        bottom: T = arith.zero(T),
        left: T = arith.zero(T),

        const Self = @This();
        pub const json_schema = records.recordSchema(Self);
        pub const jsonParse = records.Record(Self).parse;
        pub const jsonParseFromValue = records.Record(Self).parseFromValue;
        pub const Refinement = EdgesRefinement(T);
        const Update = Updates(Self, Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;

        pub fn fromRefinement(change: Refinement) Self {
            return refined(.{}, change);
        }

        pub fn all(value: T) Self {
            return .{ .top = value, .right = value, .bottom = value, .left = value };
        }

        pub fn from(value: anytype) Self {
            if (@TypeOf(value) == Self) return value;
            if (@TypeOf(value) == T) return all(value);
            return all(T.from(value));
        }

        pub fn zero() Self {
            return .{};
        }

        pub fn auto() Self {
            return all(.auto);
        }

        pub fn eql(self: Self, other: Self) bool {
            return arith.eql(self.top, other.top) and arith.eql(self.right, other.right) and
                arith.eql(self.bottom, other.bottom) and arith.eql(self.left, other.left);
        }

        pub fn isZero(self: Self) bool {
            return arith.isZero(self.top) and arith.isZero(self.right) and
                arith.isZero(self.bottom) and arith.isZero(self.left);
        }

        pub fn map(self: Self, f: anytype) Edges(@TypeOf(f(self.top))) {
            return .{ .top = f(self.top), .right = f(self.right), .bottom = f(self.bottom), .left = f(self.left) };
        }

        pub fn any(self: Self, predicate: anytype) bool {
            return predicate(self.top) or predicate(self.right) or predicate(self.bottom) or predicate(self.left);
        }

        pub fn add(self: Self, other: Self) Self {
            return .{
                .top = arith.plus(self.top, other.top),
                .right = arith.plus(self.right, other.right),
                .bottom = arith.plus(self.bottom, other.bottom),
                .left = arith.plus(self.left, other.left),
            };
        }

        /// Either multiply by a scalar or combine two sets of edge weights.
        pub fn mulAssign(self: *Self, factor: anytype) void {
            self.* = self.mul(factor);
        }

        pub fn mul(self: Self, factor: anytype) Self {
            const rhs = if (@TypeOf(factor) == Self) factor else Edges(@TypeOf(factor)).all(factor);
            return .{
                .top = arith.times(self.top, rhs.top),
                .right = arith.times(self.right, rhs.right),
                .bottom = arith.times(self.bottom, rhs.bottom),
                .left = arith.times(self.left, rhs.left),
            };
        }

        pub fn along(self: Self, axis: Axis) T {
            return switch (axis) {
                .horizontal => arith.plus(self.left, self.right),
                .vertical => arith.plus(self.top, self.bottom),
            };
        }

        pub fn applyAlong(self: Self, axis: Axis, f: anytype) Self {
            var result = self;
            switch (axis) {
                .horizontal => {
                    result.right = f(self.right);
                    result.left = f(self.left);
                },
                .vertical => {
                    result.top = f(self.top);
                    result.bottom = f(self.bottom);
                },
            }
            return result;
        }

        /// For absolute lengths supply the rem size. For definite lengths
        /// supply the parent size and rem size, in that order.
        pub const toPixels = if (T == DefiniteLength) resolveDefinite else resolveAbsolute;

        fn resolveDefinite(self: Self, parent: Size(AbsoluteLength), rem_size: Pixels) Edges(Pixels) {
            return .{
                .top = self.top.toPixels(parent.height, rem_size),
                .right = self.right.toPixels(parent.width, rem_size),
                .bottom = self.bottom.toPixels(parent.height, rem_size),
                .left = self.left.toPixels(parent.width, rem_size),
            };
        }

        fn resolveAbsolute(self: Self, rem_size: Pixels) Edges(Pixels) {
            return .{
                .top = self.top.toPixels(rem_size),
                .right = self.right.toPixels(rem_size),
                .bottom = self.bottom.toPixels(rem_size),
                .left = self.left.toPixels(rem_size),
            };
        }

        pub fn scale(self: Self, factor: f32) Edges(ScaledPixels) {
            return .{
                .top = self.top.scale(factor),
                .right = self.right.scale(factor),
                .bottom = self.bottom.scale(factor),
                .left = self.left.scale(factor),
            };
        }

        pub fn max(self: Self) T {
            return arith.larger(arith.larger(arith.larger(self.top, self.right), self.bottom), self.left);
        }
    };
}

pub fn CornersRefinement(comptime T: type) type {
    return struct {
        top_left: ?T = null,
        top_right: ?T = null,
        bottom_right: ?T = null,
        bottom_left: ?T = null,

        pub const Refinement = @This();
        const Update = Updates(@This(), Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;
        pub const isEmpty = Update.isEmpty;
        pub const isSome = Update.isSome;
        pub const jsonStringify = Update.jsonStringify;
        pub const json_schema = records.recordSchema(@This());
    };
}

/// Per-corner values, clockwise from top left.
pub fn Corners(comptime T: type) type {
    return struct {
        top_left: T = arith.zero(T),
        top_right: T = arith.zero(T),
        bottom_right: T = arith.zero(T),
        bottom_left: T = arith.zero(T),

        const Self = @This();
        pub const json_schema = records.recordSchema(Self);
        pub const jsonParse = records.Record(Self).parse;
        pub const jsonParseFromValue = records.Record(Self).parseFromValue;
        pub const Refinement = CornersRefinement(T);
        const Update = Updates(Self, Refinement);
        pub const refine = Update.refine;
        pub const refined = Update.refined;
        pub const fromCascade = Update.fromCascade;
        pub const isSupersetOf = Update.isSupersetOf;
        pub const subtract = Update.subtract;

        pub fn fromRefinement(change: Refinement) Self {
            return refined(.{}, change);
        }

        pub fn all(value: T) Self {
            return .{ .top_left = value, .top_right = value, .bottom_right = value, .bottom_left = value };
        }

        pub fn from(value: anytype) Self {
            if (@TypeOf(value) == Self) return value;
            if (@TypeOf(value) == T) return all(value);
            return all(T.from(value));
        }

        pub fn eql(self: Self, other: Self) bool {
            return arith.eql(self.top_left, other.top_left) and arith.eql(self.top_right, other.top_right) and
                arith.eql(self.bottom_right, other.bottom_right) and arith.eql(self.bottom_left, other.bottom_left);
        }

        pub fn isZero(self: Self) bool {
            return arith.isZero(self.top_left) and arith.isZero(self.top_right) and
                arith.isZero(self.bottom_right) and arith.isZero(self.bottom_left);
        }

        pub fn map(self: Self, f: anytype) Corners(@TypeOf(f(self.top_left))) {
            return .{
                .top_left = f(self.top_left),
                .top_right = f(self.top_right),
                .bottom_right = f(self.bottom_right),
                .bottom_left = f(self.bottom_left),
            };
        }

        /// At an edge midpoint, average the two adjacent corner values.
        pub fn corner(self: Self, anchor: Anchor) T {
            return switch (anchor) {
                .top_left => self.top_left,
                .top_right => self.top_right,
                .bottom_left => self.bottom_left,
                .bottom_right => self.bottom_right,
                .top_center => arith.half(arith.plus(self.top_left, self.top_right)),
                .bottom_center => arith.half(arith.plus(self.bottom_left, self.bottom_right)),
                .left_center => arith.half(arith.plus(self.top_left, self.bottom_left)),
                .right_center => arith.half(arith.plus(self.top_right, self.bottom_right)),
            };
        }

        pub fn mulAssign(self: *Self, factor: anytype) void {
            self.* = self.mul(factor);
        }

        pub fn mul(self: Self, factor: anytype) Self {
            const rhs = if (@TypeOf(factor) == Self) factor else Corners(@TypeOf(factor)).all(factor);
            return .{
                .top_left = arith.times(self.top_left, rhs.top_left),
                .top_right = arith.times(self.top_right, rhs.top_right),
                .bottom_right = arith.times(self.bottom_right, rhs.bottom_right),
                .bottom_left = arith.times(self.bottom_left, rhs.bottom_left),
            };
        }

        pub fn toPixels(self: Self, rem_size: Pixels) Corners(Pixels) {
            return .{
                .top_left = self.top_left.toPixels(rem_size),
                .top_right = self.top_right.toPixels(rem_size),
                .bottom_right = self.bottom_right.toPixels(rem_size),
                .bottom_left = self.bottom_left.toPixels(rem_size),
            };
        }

        pub fn scale(self: Self, factor: f32) Corners(ScaledPixels) {
            return .{
                .top_left = self.top_left.scale(factor),
                .top_right = self.top_right.scale(factor),
                .bottom_right = self.bottom_right.scale(factor),
                .bottom_left = self.bottom_left.scale(factor),
            };
        }

        pub fn max(self: Self) T {
            return arith.larger(arith.larger(arith.larger(self.top_left, self.top_right), self.bottom_right), self.bottom_left);
        }

        /// Clamp each radius independently to half the shorter dimension.
        pub fn clampRadiiForQuadSize(self: Self, extent: Size(T)) Self {
            const limit = arith.half(arith.smaller(extent.width, extent.height));
            return .{
                .top_left = arith.smaller(self.top_left, limit),
                .top_right = arith.smaller(self.top_right, limit),
                .bottom_right = arith.smaller(self.bottom_right, limit),
                .bottom_left = arith.smaller(self.bottom_left, limit),
            };
        }
    };
}

test {
    _ = @import("geometry/tests.zig");
}
