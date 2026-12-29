const std = @import("std");

pub fn Payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}

/// Elements can use ordinary or fallible methods at protocol boundaries.
pub fn unwrap(result: anytype) anyerror!Payload(@TypeOf(result)) {
    return result;
}

/// Invoke the same destructor forms as Arena.alloc. Element state may be a
/// direct optional, e.g. an optional focus handle.
pub fn drop(allocator: std.mem.Allocator, ptr: anytype) void {
    const T = @TypeOf(ptr.*);
    if (@typeInfo(T) == .optional) {
        if (ptr.*) |*value| drop(allocator, value);
    } else if (comptime std.meta.hasFn(T, "deinit")) {
        const result = if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
            ptr.deinit(allocator)
        else
            ptr.deinit();
        if (@typeInfo(@TypeOf(result)) == .error_union)
            result catch |err| std.debug.panic("GPUI element destructor failed for {s} ({t})", .{ @typeName(T), err });
    }
}
