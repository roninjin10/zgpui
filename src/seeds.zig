//! Zig rewrite under Apache-2.0 of zed-industries/gpui crates/gpui/src/seeds.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use the same lazy iterator as the test runner. Copies advance independently
//! and borrow the explicit seed slice. Invalid overrides and overflowing
//! sequences are reported before the first case runs.
const std = @import("std");
const testing = @import("testing.zig");

pub const Environment = testing.Environment;
pub const Seeds = testing.Seeds;
pub const envSeed = testing.envSeed;
pub const calculateSeeds = testing.calculateSeeds;

/// Select seeds without consulting the environment. ITERATIONS has already
/// been applied to iterations by the caller.
pub fn seeds(iterations: u64, explicit_seeds: []const u64, env_seed: ?u64) !Seeds {
    return .init(iterations, explicit_seeds, .{ .seed = env_seed });
}

fn check(iterations: u64, explicit: []const u64, start: ?u64, expected: []const u64) !void {
    var it = try seeds(iterations, explicit, start);
    var copy = it;
    try std.testing.expectEqual(expected.len > 1, it.is_multiple_runs);
    for (expected) |seed| try std.testing.expectEqual(seed, it.next().?);
    try std.testing.expectEqual(null, it.next());
    try std.testing.expectEqual(null, it.next());
    for (expected) |seed| try std.testing.expectEqual(seed, copy.next().?);
}

test "GPUI seeds follow iterations, explicit order and overrides" {
    try check(1, &.{}, null, &.{0});
    try check(3, &.{}, null, &.{ 0, 1, 2 });
    try check(1, &.{ 10, 20 }, null, &.{ 10, 20 });
    try check(2, &.{10}, null, &.{ 0, 1, 10 });
    try check(1, &.{10}, 7, &.{7});
    try check(2, &.{10}, 7, &.{ 7, 8 });
    try check(0, &.{ 10, 10 }, null, &.{ 10, 10 });
    try check(0, &.{10}, 7, &.{});
    try check(1, &.{10}, null, &.{10});
    try check(1, &.{}, std.math.maxInt(u64), &.{std.math.maxInt(u64)});
    try std.testing.expectError(error.SeedOverflow, seeds(2, &.{}, std.math.maxInt(u64)));
    var it = try Seeds.init(1, &.{99}, try Environment.parse("+42", "02"));
    try std.testing.expectEqual(@as(?u64, 42), it.next());
    try std.testing.expectEqual(@as(?u64, 43), it.next());
    try std.testing.expectEqual(null, it.next());
    for ([_][]const u8{ "", " ", "1_0", "-1", "+", "0xff", "18446744073709551616" }) |invalid| {
        try std.testing.expectError(error.InvalidSeed, Environment.parse(invalid, null));
        try std.testing.expectError(error.InvalidIterations, Environment.parse(null, invalid));
    }
    _ = try calculateSeeds(1, &.{});
}
