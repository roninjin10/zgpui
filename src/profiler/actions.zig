//! Action statistics. Zig rewrite of crates/gpui/src/profiler/actions.rs
//! under Apache-2.0. Names are interned or static, as in GPUI's registry.
const std = @import("std");
const common = @import("common.zig");
const Instant = std.Io.Timestamp;
const Duration = std.Io.Duration;
const testing = std.testing;

pub const ActionTiming = struct {
    name: []const u8,
    start: Instant,
    end: Instant,

    pub fn duration(self: ActionTiming) Duration {
        return common.elapsed(self.start, self.end);
    }
    pub const runtime = duration;
};

pub const RunningAction = struct { name: []const u8, start: Instant };

/// Value iterator. Taking statistics preserves the live action in both copies.
pub const ActionIterator = struct {
    items: [6]ActionTiming = undefined,
    len: usize = 0,
    index: usize = 0,

    pub fn next(self: *ActionIterator) ?ActionTiming {
        if (self.index == self.len) return null;
        defer self.index += 1;
        return self.items[self.index];
    }
};

pub const ActionStatistics = struct {
    runtime_to_beat: Duration = .fromMicroseconds(100),
    timings: [5]ActionTiming = undefined,
    count: usize = 0,
    running: ?RunningAction = null,

    pub fn take(self: *ActionStatistics) ActionStatistics {
        const taken = self.*;
        self.* = .{ .running = taken.running };
        return taken;
    }
    pub fn isEmpty(self: *const ActionStatistics) bool {
        return self.count == 0;
    }
    pub fn updateRunningAction(self: *ActionStatistics, name: []const u8, started: Instant) void {
        if (!common.enabled) return;
        self.running = .{ .name = name, .start = started };
    }
    pub fn saveActionTiming(self: *ActionStatistics, now: Instant) void {
        if (!common.enabled) return;
        const action = self.running orelse return;
        self.running = null;
        const timing: ActionTiming = .{ .name = action.name, .start = action.start, .end = now };
        const ns = timing.runtime().nanoseconds;
        if (ns < self.runtime_to_beat.nanoseconds) return;
        var index = self.count;
        if (index == self.timings.len) {
            // Preserve the source's boolean min_by_key: false sorts before
            // true, ties select the first element.
            index = 0;
            for (self.timings, 0..) |old, i| {
                if (ns < old.runtime().nanoseconds) {
                    index = i;
                    break;
                }
            }
        } else self.count += 1;
        self.timings[index] = timing;
        self.runtime_to_beat = timing.runtime();
        for (self.timings[0..self.count]) |t|
            self.runtime_to_beat.nanoseconds = @min(self.runtime_to_beat.nanoseconds, t.runtime().nanoseconds);
    }
    pub fn longestRuntimesAt(self: *const ActionStatistics, include_running: bool, now: Instant) ActionIterator {
        var out: ActionIterator = .{ .len = self.count };
        @memcpy(out.items[0..self.count], self.timings[0..self.count]);
        if (include_running) {
            if (self.running) |r| {
                out.items[out.len] = .{ .name = r.name, .start = r.start, .end = now };
                out.len += 1;
            }
        }
        return out;
    }
    pub fn longestRuntimes(self: *const ActionStatistics, include_running: bool) ActionIterator {
        return self.longestRuntimesAt(include_running, common.systemNow());
    }
    fn less(_: void, a: ActionTiming, b: ActionTiming) bool {
        return a.runtime().nanoseconds < b.runtime().nanoseconds;
    }
    pub fn format(self: ActionStatistics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("Actions that blocked the longest\n");
        var values = self.longestRuntimes(true);
        std.mem.sort(ActionTiming, values.items[0..values.len], {}, less);
        while (values.len != 0) {
            values.len -= 1;
            const action = values.items[values.len];
            var buf: [80]u8 = undefined;
            const formatted = std.fmt.bufPrint(&buf, "{f}", .{action.runtime()}) catch unreachable;
            try writer.print("{s:<20} - {s}\n", .{ formatted, action.name });
        }
    }
};

var lock: common.SpinLock = .{};
var statistics: ActionStatistics = .{};

pub fn updateRunningAction(name: []const u8, started: Instant) void {
    lock.lock();
    defer lock.unlock();
    statistics.updateRunningAction(name, started);
}
pub fn saveActionTiming(ended: Instant) void {
    lock.lock();
    defer lock.unlock();
    statistics.saveActionTiming(ended);
}
pub fn takeActionStats() ActionStatistics {
    if (!common.enabled) return .{};
    lock.lock();
    defer lock.unlock();
    return statistics.take();
}

test "legacy action threshold, boolean replacement and running snapshot" {
    var stats: ActionStatistics = .{};
    stats.saveActionTiming(.zero);
    for ([_]i96{ 99, 100, 400, 500, 600, 700, 300 }) |us| {
        stats.updateRunningAction("edit", .zero);
        stats.saveActionTiming(.fromNanoseconds(us * 1000));
    }
    try testing.expectEqual(5, stats.count);
    try testing.expectEqual(300, stats.timings[1].runtime().toMicroseconds());
    stats.updateRunningAction("pending", .zero);
    const taken = stats.take();
    try testing.expect(stats.isEmpty());
    var iter = taken.longestRuntimesAt(true, .fromNanoseconds(42));
    try testing.expectEqual(6, iter.len);
    for (0..5) |_| _ = iter.next().?;
    try testing.expectEqual(42, iter.next().?.duration().nanoseconds);
    try testing.expect(iter.next() == null);
    stats.saveActionTiming(.fromNanoseconds(999999));
    try testing.expectEqual(1, stats.longestRuntimes(false).len);
    const formatted = try std.fmt.allocPrint(testing.allocator, "{f}", .{stats});
    defer testing.allocator.free(formatted);
    try testing.expect(std.mem.endsWith(u8, formatted, "pending\n"));
}
