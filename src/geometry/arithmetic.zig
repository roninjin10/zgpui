//! Shapes work with primitive numbers and with typed units. Keep their
//! arithmetic distinct so a logical coordinate cannot silently become a
//! physical one.
const std = @import("std");
const units = @import("units.zig");

pub fn zero(comptime T: type) T {
    if (comptime std.meta.hasFn(T, "default")) return T.default();
    return switch (@typeInfo(T)) {
        .optional => null,
        .bool => false,
        .int, .float, .comptime_int, .comptime_float => 0,
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "ZERO")) T.ZERO else if (@hasDecl(T, "default")) T.default else .{},
        else => std.mem.zeroes(T),
    };
}

/// Accept a borrowed geometry value anywhere a read-only operation is used.
pub fn Value(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| if (ptr.size == .one) ptr.child else T,
        else => T,
    };
}

/// Numeric zero for primitives, semantic zero for shapes and layout units.
pub fn IsZero(comptime T: type) type {
    return struct {
        pub fn isZero(value: T) bool {
            if (T != Value(T)) return IsZero(Value(T)).isZero(value.*);
            if (std.meta.hasFn(T, "isZero")) return value.isZero();
            return value == 0;
        }
    };
}

pub fn isZero(value: anytype) bool {
    return IsZero(@TypeOf(value)).isZero(value);
}

pub fn eql(a: anytype, b: @TypeOf(a)) bool {
    if (std.meta.hasFn(@TypeOf(a), "eql")) return a.eql(b);
    return std.meta.eql(a, b);
}

pub fn plus(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    if (std.meta.hasFn(@TypeOf(a), "add")) return a.add(b);
    return a + b;
}

pub fn minus(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    if (std.meta.hasFn(@TypeOf(a), "sub")) return a.sub(b);
    return a - b;
}

pub fn negative(a: anytype) @TypeOf(a) {
    if (std.meta.hasFn(@TypeOf(a), "neg")) return a.neg();
    return -a;
}

/// Like Rust's Mul::Output, a product can change units. Numeric factors
/// also support the reverse f32 * Pixels and usize * ScaledPixels forms.
pub fn times(a: anytype, b: anytype) if (std.meta.hasFn(@TypeOf(a), "mul"))
    @TypeOf(a.mul(b))
else switch (@TypeOf(b)) {
    units.Pixels, units.ScaledPixels => @TypeOf(b),
    else => @TypeOf(a),
} {
    if (std.meta.hasFn(@TypeOf(a), "mul")) return a.mul(b);
    if (@TypeOf(b) == units.Pixels or @TypeOf(b) == units.ScaledPixels) return b.mul(a);
    return a * units.numberAs(@TypeOf(a), b);
}

pub fn divide(a: anytype, b: anytype) @TypeOf(a) {
    const T = @TypeOf(a);
    if (std.meta.hasFn(T, "div")) return a.div(b);
    if (@typeInfo(T) == .int) return @divTrunc(a, units.numberAs(T, b));
    return a / units.numberAs(T, b);
}

/// A half retains the input unit. Integer division truncates toward zero.
pub fn Half(comptime T: type) type {
    return struct {
        pub fn half(value: T) Value(T) {
            if (T != Value(T)) return Half(Value(T)).half(value.*);
            if (T == comptime_int) return @divTrunc(value, 2);
            if (T == comptime_float) return value / 2.0;
            if (std.meta.hasFn(T, "half")) return value.half();
            return divide(value, 2);
        }
    };
}

pub fn half(value: anytype) Value(@TypeOf(value)) {
    if (@TypeOf(value) == comptime_int) return @divTrunc(value, 2);
    if (@TypeOf(value) == comptime_float) return value / 2.0;
    return Half(@TypeOf(value)).half(value);
}

pub fn lt(a: anytype, b: @TypeOf(a)) bool {
    if (std.meta.hasFn(@TypeOf(a), "cmp")) return a.cmp(b) == .lt;
    return a < b;
}

pub fn le(a: anytype, b: @TypeOf(a)) bool {
    if (std.meta.hasFn(@TypeOf(a), "cmp")) return a.cmp(b) != .gt;
    return a <= b;
}

pub fn smaller(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return if (le(a, b)) a else b;
}

pub fn larger(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return if (lt(b, a)) a else b;
}

pub fn display(value: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (std.meta.hasFn(@TypeOf(value), "format")) return value.format(writer);
    try writer.print("{d}", .{value});
}

/// Combine ordered components without reading struct padding or conflating
/// the bit patterns of signed zero. Nested geometry records hash recursively.
pub fn hashPair(a: anytype, b: anytype) u64 {
    var state = std.hash.Wyhash.init(0);
    inline for (.{ a, b }) |value| {
        const T = @TypeOf(value);
        if (std.meta.hasFn(T, "hash")) {
            const digest = value.hash();
            state.update(std.mem.asBytes(&digest));
        } else if (@typeInfo(T) == .float) {
            const normalized = if (value == 0) @as(T, 0) else value;
            state.update(std.mem.asBytes(&normalized));
        } else {
            std.hash.autoHash(&state, value);
        }
    }
    return state.final();
}
