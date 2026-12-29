//! GPUI's pixel grid and measurement limits. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/util.rs (rounding helpers) and crates/gpui/src/taffy.rs.

const std = @import("std");
const g = @import("../geometry.zig");

/// Nearest integer, with both positive and negative midpoints toward zero.
pub inline fn roundHalfTowardZero(value: f32) f32 {
    return std.math.copysign(@ceil(@abs(value) - 0.5), value);
}

/// Double-precision variant used for precise window coordinates.
pub inline fn roundHalfTowardZeroF64(value: f64) f64 {
    return std.math.copysign(@ceil(@abs(value) - 0.5), value);
}

/// Returns a device-pixel coordinate, still in physical units.
pub inline fn roundToDevicePixel(logical: f32, scale_factor: f32) f32 {
    return roundHalfTowardZero(logical * scale_factor);
}

/// A nonzero authored stroke occupies at least one physical pixel.
pub inline fn roundStrokeToDevicePixel(logical: f32, scale_factor: f32) f32 {
    if (logical == 0) return 0;
    return @max(roundToDevicePixel(@max(logical, 0), scale_factor), 1);
}

/// Near edge of a covering rectangle in device pixels.
pub inline fn floorToDevicePixel(logical: f32, scale_factor: f32) f32 {
    return @floor(logical * scale_factor);
}

/// Far edge of a covering rectangle in device pixels.
pub inline fn ceilToDevicePixel(logical: f32, scale_factor: f32) f32 {
    return @ceil(logical * scale_factor);
}

/// Division can round down even when the next logical value still fits.
/// For example, 36 / 1.2 rounds below 30 while 30 * 1.2 rounds to 36.
pub fn logicalMeasurementLimit(device: f32, scale_factor: f32) g.Pixels {
    const logical = device / scale_factor;
    const next = std.math.nextAfter(f32, logical, std.math.inf(f32));
    return g.px(if (next * scale_factor == device) next else logical);
}

fn snapMeasuredLength(length: g.Pixels, scale_factor: f32) f32 {
    const logical = @max(length.value, 0);
    const device = logical * scale_factor;
    const floor = @floor(device);
    // Conversely, 27 / 1.2 * 1.2 rounds slightly above 27. Returning
    // exactly the available logical width must never cost another pixel.
    return if (floor / scale_factor == logical) floor else @ceil(device);
}

/// Reserve enough whole device pixels to contain a custom leaf's content.
pub fn snapMeasuredSizeToDevicePixels(size: g.Size(g.Pixels), scale_factor: f32) g.Size(f32) {
    return .init(snapMeasuredLength(size.width, scale_factor), snapMeasuredLength(size.height, scale_factor));
}

test "midpoints go toward signed zero at both precisions" {
    for ([_]f32{ 0, 0.5, 1.4999, 1.5, 1.5001, 2.5, 2.5001, 3 }, [_]f32{ 0, 0, 1, 1, 2, 2, 3, 3 }) |x, expected| {
        for ([_]f32{ -1, 1 }) |sign| {
            try std.testing.expectEqual(sign * expected, roundHalfTowardZero(sign * x));
            try std.testing.expectEqual(@as(f64, sign * expected), roundHalfTowardZeroF64(sign * x));
        }
    }
    try std.testing.expect(std.math.signbit(roundHalfTowardZero(-0.5)));
    try std.testing.expectEqual(3.0, roundHalfTowardZeroF64(2.50000000001));
    try std.testing.expect(std.math.isNan(roundHalfTowardZero(std.math.nan(f32))));
    try std.testing.expectEqual(-std.math.inf(f32), roundHalfTowardZero(-std.math.inf(f32)));
}

test "device grid, stroke minimum and outward coverage" {
    const t = std.testing;
    try t.expectEqual(1, roundToDevicePixel(1, 1.5));
    try t.expectEqual(1, roundToDevicePixel(0.3, 2));
    try t.expectEqual(1, roundToDevicePixel(1.4, 1));
    try t.expectEqual(2, roundToDevicePixel(1.6, 1));
    for ([_]f32{ 0, 0.4, 0.5, 1.6, -1 }, [_]f32{ 0, 1, 1, 2, 1 }) |input, expected|
        try t.expectEqual(expected, roundStrokeToDevicePixel(input, 1));
    try t.expectEqual(1, roundStrokeToDevicePixel(1, 1.5));
    try t.expectEqual(0, floorToDevicePixel(0.3, 2));
    try t.expectEqual(1, ceilToDevicePixel(0.3, 2));
    try t.expectEqual(-3, floorToDevicePixel(-2.1, 1));
    try t.expectEqual(-2, ceilToDevicePixel(-2.1, 1));
    inline for (.{ roundToDevicePixel, floorToDevicePixel, ceilToDevicePixel }) |snap|
        try t.expectEqual(4, snap(2, 2));
}

test "measurement limit is the largest size that fits" {
    for ([_]f32{ 1, 1.2, 1.25, 1.3, 1.5, 1.75, 2 }) |scale| {
        for (1..4097) |i| {
            const device: f32 = @floatFromInt(i);
            const limit = logicalMeasurementLimit(device, scale);
            const next = std.math.nextAfter(f32, limit.value, std.math.inf(f32));
            const snapped = snapMeasuredSizeToDevicePixels(.init(limit, g.px(next)), scale);
            try std.testing.expectEqual(device, snapped.width);
            try std.testing.expectEqual(device + 1, snapped.height);
        }
    }
    const clamped = snapMeasuredSizeToDevicePixels(.init(g.px(-1), g.px(std.math.nan(f32))), 1);
    try std.testing.expectEqual(g.Size(f32){}, clamped);
}
