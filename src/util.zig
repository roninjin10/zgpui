//! Zig rewrite under Apache-2.0 of zed-industries/gpui crates/gpui/src/util.rs
//! and the native pollster::block_on export in crates/gpui/src/gpui.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use withTimeout(future, duration, &background) to start the deadline now.
//! Drive the returned future like any scheduler future. In deterministic
//! tests, use the scheduler or foreground executor to advance virtual time.
//! Native blockOn waits for wakes without driving any executor queues.
//!
//!     var timed = try withTimeout(work, .fromSeconds(1), &background);
//!     defer timed.deinit();
//!     var result = try foreground.blockOn(&timed);
//!     defer result.deinit();
//!     const output = try result.take();
//!
//! An owned work value moves only on successful construction. Pass &work
//! to retain it across a timeout. The caller owns a successfully taken output.

const std = @import("std");
const rounding = @import("layout/rounding.zig");
const future = @import("util/future.zig");

pub const FutureExt = future.FutureExt;
pub const withTimeout = FutureExt.withTimeout;
pub const WithTimeout = future.WithTimeout;
pub const Timeout = future.Timeout;
pub const TimeoutResult = future.TimeoutResult;
pub const blockOn = @import("util/block_on.zig").blockOn;

/// Consuming conditional transformations shared with all GPUI elements.
pub const FluentBuilder = @import("element/protocol.zig").FluentBuilder;

// Keep one pixel grid across layout, painting and standalone utility users.
pub const roundHalfTowardZero = rounding.roundHalfTowardZero;
pub const roundHalfTowardZeroF64 = rounding.roundHalfTowardZeroF64;
pub const roundToDevicePixel = rounding.roundToDevicePixel;
pub const roundStrokeToDevicePixel = rounding.roundStrokeToDevicePixel;
pub const floorToDevicePixel = rounding.floorToDevicePixel;
pub const ceilToDevicePixel = rounding.ceilToDevicePixel;

/// Acquire a reference only if the count is still positive. Returns its new
/// value, or zero if the last owner already released it. The counter's storage
/// must remain live throughout the attempt, including after the count hits zero.
pub fn atomicIncrIfNotZero(counter: *std.atomic.Value(usize)) usize {
    var current = counter.load(.seq_cst);
    while (current != 0) {
        if (current == std.math.maxInt(usize)) @panic("reference count overflow");
        const next = current + 1;
        current = counter.cmpxchgWeak(current, next, .seq_cst, .seq_cst) orelse return next;
    }
    return 0;
}

const t = std.testing;

test "fluent transformations call only the selected branch and borrow optional inputs" {
    const Ops = struct {
        calls: usize = 0,

        pub fn call(self: *@This(), n: usize) usize {
            self.calls += 1;
            return n + 1;
        }
        fn add(n: usize, m: u8) usize {
            return n + m;
        }
        fn even(n: usize) bool {
            return n % 2 == 0;
        }
    };
    const Builder = FluentBuilder(usize);
    var a: Ops = .{};
    var b: Ops = .{};
    const some: ?u8 = 4;
    const none: ?u8 = null;
    var n = Builder.when(0, false, &a);
    n = Builder.when(n, true, &b);
    n = Builder.whenElse(n, true, &a, &b);
    n = Builder.whenElse(n, false, &a, &b);
    n = Builder.whenSome(n, some, Ops.add);
    n = Builder.whenSome(n, none, Ops.add);
    n = Builder.whenNone(n, some, &a);
    n = Builder.whenNone(n, none, &b);
    try t.expectEqual(1, a.calls);
    try t.expectEqual(3, b.calls);
    try t.expectEqual(8, n);
    try t.expect(Builder.map(n, Ops.even));
}

test "atomic increment never resurrects a released counter and returns the new count" {
    var count = std.atomic.Value(usize).init(0);
    try t.expectEqual(0, atomicIncrIfNotZero(&count));
    try t.expectEqual(0, count.load(.seq_cst));
    count.store(std.math.maxInt(usize) - 1, .seq_cst);
    try t.expectEqual(std.math.maxInt(usize), atomicIncrIfNotZero(&count));

    const Worker = struct {
        fn acquire(counter: *std.atomic.Value(usize), results: []usize) void {
            for (results) |*value| value.* = atomicIncrIfNotZero(counter);
        }
    };
    count.store(1, .seq_cst);
    const batch = 1024;
    var results: [4][batch]usize = undefined;
    {
        var threads: [results.len]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, &results) |*thread, *row| {
            thread.* = try std.Thread.spawn(.{}, Worker.acquire, .{ &count, row });
            started += 1;
        }
    }
    var seen = std.StaticBitSet(results.len * batch).empty;
    for (&results) |*row| {
        for (row) |n| {
            try t.expect(n >= 2 and n <= seen.capacity() + 1);
            try t.expect(!seen.isSet(n - 2));
            seen.set(n - 2);
        }
    }
    try t.expectEqual(seen.capacity() + 1, count.load(.seq_cst));
}

test "weak upgrades racing the last release either acquire a live reference or observe zero" {
    const Counter = std.atomic.Value(usize);
    const Worker = struct {
        fn upgrade(start: *std.Io.Event, counters: []Counter, results: []usize) void {
            start.waitUncancelable(t.io);
            for (counters, results) |*counter, *result| {
                result.* = atomicIncrIfNotZero(counter);
                if (result.* != 0) _ = counter.fetchSub(1, .seq_cst);
            }
        }
    };
    var counters: [2048]Counter = @splat(.init(1));
    var results: [counters.len]usize = undefined;
    var start: std.Io.Event = .unset;
    const worker = try std.Thread.spawn(.{}, Worker.upgrade, .{ &start, &counters, &results });
    start.set(t.io);
    for (0..counters.len) |i| _ = counters[counters.len - 1 - i].fetchSub(1, .seq_cst);
    worker.join();
    for (&counters, &results) |*counter, acquired| {
        try t.expect(acquired == 0 or acquired == 2);
        try t.expectEqual(0, counter.load(.seq_cst));
    }
}

test {
    t.refAllDecls(@This());
}
