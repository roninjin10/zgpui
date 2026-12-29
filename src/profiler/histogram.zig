//! Frame histograms for crates/gpui/src/profiler.rs, rewritten in Zig
//! under Apache-2.0. HDR layout with three significant digits, lowest
//! discernible value 1. The first 2048 counts are exact, then each doubling
//! of the value range adds 1024 counts. Space is bounded even for u64.max.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const Histogram = struct {
    counts: []u64 = &.{},
    total: u64 = 0,

    fn index(v: u64) usize {
        const shift: u6 = @intCast((64 - @clz(v)) -| 11);
        return (@as(usize, shift) << 10) + @as(usize, @intCast(v >> shift));
    }
    fn exponent(i: usize) u6 {
        return @intCast((i >> 10) -| 1);
    }
    fn low(i: usize) u64 {
        const shift = exponent(i);
        return @as(u64, i - (@as(usize, shift) << 10)) << shift;
    }
    fn high(i: usize) u64 {
        return low(i) | ((@as(u64, 1) << exponent(i)) - 1);
    }

    pub fn deinit(self: *Histogram, a: Allocator) void {
        a.free(self.counts);
        self.* = .{};
    }
    pub fn clone(self: Histogram, a: Allocator) !Histogram {
        return .{ .counts = try a.dupe(u64, self.counts), .total = self.total };
    }
    pub fn len(self: Histogram) u64 {
        return self.total;
    }
    pub fn isEmpty(self: Histogram) bool {
        return self.total == 0;
    }

    pub fn reserve(self: *Histogram, a: Allocator, value: u64) !void {
        const i = index(value);
        if (i < self.counts.len) return;
        const old_len = self.counts.len;
        const new_len = @max(2048, std.mem.alignForward(usize, i + 1, 1024));
        self.counts = try a.realloc(self.counts, new_len);
        @memset(self.counts[old_len..], 0);
    }
    pub fn recordReserved(self: *Histogram, value: u64) void {
        self.counts[index(value)] +|= 1;
        self.total +|= 1;
    }
    pub fn record(self: *Histogram, a: Allocator, value: u64) !void {
        try self.reserve(a, value);
        self.recordReserved(value);
    }
    pub fn countBetween(self: Histogram, lower: u64, upper: u64) u64 {
        const start = index(lower);
        const end = @min(self.counts.len, index(upper) + 1);
        if (start >= end) return 0;
        var count: u64 = 0;
        for (self.counts[start..end]) |n| count +|= n;
        return count;
    }
    pub fn valueAtQuantile(self: Histogram, q: f64) u64 {
        if (self.isEmpty()) return 0;
        const quantile = std.math.clamp(q, 0.0, 1.0);
        const rank = @ceil(quantile * @as(f64, @floatFromInt(self.total)));
        var remaining: u64 = @max(1, std.math.lossyCast(u64, rank));
        for (self.counts, 0..) |n, i| {
            if (n >= remaining) return if (quantile == 0) low(i) else high(i);
            remaining -= n;
        }
        return 0;
    }
    pub fn max(self: Histogram) u64 {
        return self.valueAtQuantile(1);
    }
    pub fn min(self: Histogram) u64 {
        return self.valueAtQuantile(0);
    }
    pub fn mean(self: Histogram) f64 {
        if (self.isEmpty()) return 0;
        var sum: f64 = 0;
        for (self.counts, 0..) |n, i| {
            if (n == 0) continue;
            const median = low(i) + ((@as(u64, 1) << exponent(i)) >> 1);
            sum += @as(f64, @floatFromInt(median)) * @as(f64, @floatFromInt(n));
        }
        return sum / @as(f64, @floatFromInt(self.total));
    }

    /// An invalid baseline (reset, or different histogram) falls back to
    /// the current distribution without partially applying the subtraction.
    pub fn since(self: Histogram, a: Allocator, old: Histogram) !Histogram {
        var delta = try self.clone(a);
        for (old.counts, 0..) |n, i| {
            if (n != 0 and (i >= delta.counts.len or n > delta.counts[i])) return delta;
        }
        for (old.counts, 0..) |n, i| {
            if (n != 0) delta.counts[i] -= n;
        }
        delta.total -|= old.total;
        return delta;
    }
};

/// Each bound is inclusive. Adjacent bounds can cover the same HDR bucket.
/// The caller owns the returned slice, including the final overflow count.
pub fn histogramBucketCounts(a: Allocator, histogram: Histogram, bounds: []const u64) ![]u64 {
    const result = try a.alloc(u64, bounds.len + 1);
    var counted: u64 = 0;
    for (bounds, 0..) |bound, i| {
        const cumulative = histogram.countBetween(0, bound);
        result[i] = cumulative -| counted;
        counted = @max(counted, cumulative);
    }
    result[bounds.len] = histogram.len() -| counted;
    return result;
}

test "HDR quantization, bucket collisions, large values and delta baselines" {
    const a = testing.allocator;
    var h: Histogram = .{};
    defer h.deinit(a);
    for ([_]u64{ 0, 1, 2047, 2048, 2049 }) |v| try h.record(a, v);
    try testing.expectEqual(0, h.min());
    try testing.expectEqual(2049, h.max());
    try testing.expectEqual(2047, h.valueAtQuantile(0.5));
    try testing.expectEqual(@as(f64, 6146.0 / 5.0), h.mean());
    const counts = try histogramBucketCounts(a, h, &.{ 0, 2048, 2049, 1 });
    defer a.free(counts);
    try testing.expectEqualSlices(u64, &.{ 1, 4, 0, 0, 0 }, counts);
    var base = try h.clone(a);
    defer base.deinit(a);
    try h.record(a, std.math.maxInt(u64));
    var delta = try h.since(a, base);
    defer delta.deinit(a);
    try testing.expectEqual(1, delta.len());
    try testing.expectEqual(std.math.maxInt(u64), delta.max());
    var reset = try base.since(a, h);
    defer reset.deinit(a);
    try testing.expectEqual(base.total, reset.total);
}
