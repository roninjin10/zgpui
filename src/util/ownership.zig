//! Cleanup for the Zig rewrite under Apache-2.0 of crates/gpui/src/util.rs,
//! crates/gpui/src/executor.rs and crates/gpui_scheduler/src/executor.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");

/// Drop a scheduler value, including a success nested in error unions and
/// optionals. Pointers are borrowed. Owners supply a no-argument deinit.
pub fn dropValue(ptr: anytype) void {
    const T = @TypeOf(ptr.*);
    switch (@typeInfo(T)) {
        .optional => if (ptr.*) |*value| dropValue(value),
        .error_union => if (ptr.*) |*value| dropValue(value) else |_| {},
        else => if (comptime std.meta.hasFn(T, "deinit")) ptr.deinit(),
    }
}

/// Consume a detached task's ready output and return the error for TaskExt
/// to log. Only the outer result participates in error reporting. An owned
/// result type can expose taskError() while retaining its own destructor.
pub fn discardTaskResult(output: anytype) ?anyerror {
    const T = @TypeOf(output);
    var value = output;
    defer dropValue(&value);
    if (@typeInfo(T) == .error_union) {
        if (value) |_| {} else |err| return err;
    } else if (comptime std.meta.hasFn(T, "taskError")) {
        return value.taskError();
    }
    return null;
}

test "discard reports only outer errors and drops optional owned successes" {
    const t = std.testing;
    const Owner = struct {
        drops: *usize,

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Inner = error{Inner}!?Owner;
    const Outer = error{Outer}!Inner;
    var drops: usize = 0;
    const ok: Inner = Owner{ .drops = &drops };
    const absent: Inner = null;
    const failed: Inner = error.Inner;
    try t.expectEqual(null, discardTaskResult(@as(Outer, ok)));
    try t.expectEqual(null, discardTaskResult(@as(Outer, absent)));
    try t.expectEqual(null, discardTaskResult(@as(Outer, failed)));
    try t.expectEqual(error.Inner, discardTaskResult(failed).?);
    try t.expectEqual(error.Outer, discardTaskResult(@as(Outer, error.Outer)).?);
    try t.expectEqual(1, drops);
}
