//! Native Zig callback storage for crates/gpui/src/window_context.rs,
//! rewritten under Apache-2.0. Generic functions stay comptime-known.
const std = @import("std");
const e = @import("../entity.zig");
const drop = @import("../element/common.zig").drop;

pub fn capture(f: anytype) Captured(@TypeOf(f), if (@typeInfo(@TypeOf(f)) == .@"fn") f else {}) {
    return .{ .value = if (@typeInfo(@TypeOf(f)) == .@"fn") {} else f };
}

fn Captured(comptime F: type, comptime function: if (@typeInfo(F) == .@"fn") F else void) type {
    const is_fn = @typeInfo(F) == .@"fn";
    return struct {
        const Self = @This();
        value: if (is_fn) void else F,

        /// Immediate callbacks borrow the caller's state.
        pub fn run(self: *const Self, args: anytype) @TypeOf(e.invoke(if (is_fn) function else self.value, args)) {
            return e.invoke(if (is_fn) function else self.value, args);
        }

        /// A queued callback owns value captures and can mutate them in place.
        pub fn runOwned(self: *Self, args: anytype) @TypeOf(e.invoke(if (is_fn) function else if (@typeInfo(F) == .pointer) self.value else &self.value, args)) {
            const f = if (is_fn) function else if (@typeInfo(F) == .pointer) self.value else &self.value;
            return e.invoke(f, args);
        }

        pub fn deinit(self: *Self, a: std.mem.Allocator) void {
            if (!is_fn) drop(a, &self.value);
        }
    };
}
