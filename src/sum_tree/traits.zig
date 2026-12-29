//! Zig rewrite under Apache-2.0 of crates/sum_tree/src/sum_tree.rs
//! (summary, dimension, item and target contracts).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;

/// At an exact boundary, attach to the item ending or starting there.
pub const Bias = enum {
    left,
    right,

    pub fn invert(self: Bias) Bias {
        return if (self == .left) .right else .left;
    }

    pub fn skip(self: Bias, comparison: Order) bool {
        return comparison == .gt or (comparison == .eq and self == .right);
    }
};

/// Identity summary for sequences that need no aggregate information.
pub const NoSummary = struct {
    pub fn zero() NoSummary {
        return .{};
    }
    pub fn addSummary(_: *NoSummary, _: *const NoSummary) void {}
};

pub fn Context(comptime S: type) type {
    return if (@hasDecl(S, "Context")) S.Context else void;
}

pub fn arity(comptime f: anytype) usize {
    return @typeInfo(@TypeOf(f)).@"fn".param_types.len;
}

pub fn zero(comptime D: type, cx: anytype) D {
    if (D == void) return {};
    if (comptime !std.meta.hasFn(D, "zero")) return std.mem.zeroes(D);
    return if (comptime arity(D.zero) == 0) D.zero() else D.zero(cx);
}

pub fn add(d: anytype, s: anytype, cx: anytype) void {
    const D = @TypeOf(d.*);
    if (D == void) return;
    if (comptime std.meta.hasFn(D, "addSummary")) {
        if (comptime arity(D.addSummary) == 2) d.addSummary(s) else d.addSummary(s, cx);
    } else {
        // A summary may define accumulation into a primitive dimension.
        s.addTo(d, cx);
    }
}

pub fn withAddedSummary(d: anytype, s: anytype, cx: anytype) @TypeOf(d) {
    var result = d;
    add(&result, s, cx);
    return result;
}

pub fn fromSummary(comptime D: type, s: anytype, cx: anytype) D {
    return withAddedSummary(zero(D, cx), s, cx);
}

/// Fold up to three dimensions together. Pass void for unused components.
/// A target of type A seeks by the first component.
pub fn Dimensions(comptime A: type, comptime B: type, comptime C: type) type {
    return struct {
        first: A,
        second: B,
        third: C,
        const Self = @This();
        pub const Primary = A;

        pub fn zero(cx: anytype) Self {
            const ops = @import("traits.zig");
            return .{ .first = ops.zero(A, cx), .second = ops.zero(B, cx), .third = ops.zero(C, cx) };
        }
        pub fn addSummary(self: *Self, s: anytype, cx: anytype) void {
            add(&self.first, s, cx);
            add(&self.second, s, cx);
            add(&self.third, s, cx);
        }
        pub fn order(self: Self, other: Self) Order {
            const one = compare(self.first, other.first);
            if (one != .eq) return one;
            const two = compare(self.second, other.second);
            return if (two == .eq) compare(self.third, other.third) else two;
        }
    };
}

// One type can be both an ordinarily ordered dimension and a custom
// target for a different dimension (e.g. count into a list summary).
fn acceptsPosition(comptime T: type, comptime D: type) bool {
    if (!std.meta.hasFn(T, "cmp")) return false;
    const params = @typeInfo(@TypeOf(T.cmp)).@"fn".param_types;
    if (params.len < 2) return false;
    const P = params[1] orelse return true;
    return P == *const D or P == *D;
}

pub fn compare(a: anytype, b: @TypeOf(a)) Order {
    const T = @TypeOf(a);
    if (comptime std.meta.hasFn(T, "order")) return a.order(b);
    if (comptime acceptsPosition(T, T) and arity(T.cmp) == 2) return a.cmp(&b);
    return switch (@typeInfo(T)) {
        .void => .eq,
        .@"enum" => std.math.order(@backingInt(a), @backingInt(b)),
        .bool => std.math.order(@intFromBool(a), @intFromBool(b)),
        .optional => if (a) |left| compare(left, b orelse return .gt) else if (b == null) .eq else .lt,
        .pointer => |p| if (p.size == .slice) std.mem.order(p.child, a, b) else @compileError("provide order for this key"),
        .array => |arr| std.mem.order(arr.child, &a, &b),
        .@"struct" => |info| result: {
            inline for (info.field_names) |field| {
                const o = compare(@field(a, field), @field(b, field));
                if (o != .eq) break :result o;
            }
            break :result .eq;
        },
        else => std.math.order(a, b),
    };
}

pub fn equal(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (comptime std.meta.hasFn(T, "eql")) return a.eql(b);
    if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice) return std.mem.eql(std.meta.Child(T), a, b);
    return std.meta.eql(a, b);
}

fn primary(comptime D: type) type {
    if (@typeInfo(D) == .@"struct" and @hasDecl(D, "Primary")) return D.Primary;
    return void;
}

pub fn cmp(target: anytype, position: anytype, cx: anytype) Order {
    const T = @TypeOf(target);
    const D = @TypeOf(position.*);
    if (comptime T == *D or T == *const D or T == *primary(D) or T == *const primary(D))
        return cmp(target.*, position, cx);
    if (comptime primary(D) != void and T == primary(D)) return cmp(target, &position.first, cx);
    if (comptime std.meta.hasMethod(T, "cmp")) {
        const Base = if (@typeInfo(T) == .pointer) std.meta.Child(T) else T;
        if (comptime acceptsPosition(Base, D))
            return if (comptime arity(Base.cmp) == 2) target.cmp(position) else target.cmp(position, cx);
    }
    return compare(@as(D, target), position.*);
}

pub fn checkOwnership(comptime Ops: type) void {
    if (comptime std.meta.hasFn(Ops, "cloneItem") != std.meta.hasFn(Ops, "deinitItem"))
        @compileError("define both cloneItem and deinitItem");
}

/// Insertion, copying and destruction use the same policy throughout,
/// including partially built nodes and slices returned by edit/items.
pub fn copy(comptime Ops: type, value: anytype, allocator: Allocator) Allocator.Error!@TypeOf(value.*) {
    if (comptime std.meta.hasFn(Ops, "cloneItem")) return Ops.cloneItem(value, allocator);
    return value.*;
}

pub fn drop(comptime Ops: type, value: anytype, allocator: Allocator) void {
    if (comptime std.meta.hasFn(Ops, "deinitItem")) Ops.deinitItem(value, allocator);
}

pub fn callable(comptime F: type) type {
    return if (@typeInfo(F) == .@"fn") *const F else F;
}

pub fn invoke(f: anytype, args: anytype) CallResult(@TypeOf(f)) {
    if (comptime std.meta.hasMethod(@TypeOf(f), "call")) return @call(.auto, method(@TypeOf(f)), .{f} ++ args);
    return @call(.auto, f, args);
}

fn method(comptime F: type) @TypeOf((if (@typeInfo(F) == .pointer) std.meta.Child(F) else F).call) {
    return (if (@typeInfo(F) == .pointer) std.meta.Child(F) else F).call;
}

pub fn CallResult(comptime F: type) type {
    const Func = if (std.meta.hasMethod(F, "call")) @TypeOf(method(F)) else if (@typeInfo(F) == .pointer) std.meta.Child(F) else F;
    return @typeInfo(Func).@"fn".return_type.?;
}
