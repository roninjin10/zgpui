//! Compare the outputs of cases.rs with the implementation under test.
const std = @import("std");
const color = @import("color.zig");
const Colors = @import("colors.zig").Colors;
const easing = @import("easing.zig");
const spring = @import("spring.zig");

const count = 4096;
const data = @embedFile("cases.bin");

fn seconds(duration: std.Io.Duration) f32 {
    if (duration.nanoseconds == std.Io.Duration.max.nanoseconds) return 0x1p64;
    const ns = duration.nanoseconds;
    return @as(f32, @floatFromInt(@divTrunc(ns, 1_000_000_000))) +
        @as(f32, @floatFromInt(@mod(ns, 1_000_000_000))) / 1e9;
}

const Comparison = struct {
    offset: usize = 0,
    index: usize = 0,
    exact: usize = 0,
    approximate: usize = 0,
    max_error: f32 = 0,

    fn word(self: *Comparison) u32 {
        defer self.offset += 4;
        return std.mem.readInt(u32, data[self.offset..][0..4], .little);
    }

    fn number(self: *Comparison) f32 {
        return @bitCast(self.word());
    }

    fn checkBits(self: *Comparison, name: []const u8, actual: u32) !void {
        const expected = self.word();
        self.exact += 1;
        if (expected != actual) {
            std.debug.print("case {d} {s}: expected 0x{x}, got 0x{x}\n", .{ self.index, name, expected, actual });
            return error.OutputMismatch;
        }
    }

    fn check(self: *Comparison, name: []const u8, actual: f32, tolerance: f32) !void {
        const expected = self.number();
        const err = @abs(actual - expected) / @max(1, @abs(expected));
        self.approximate += 1;
        if (!std.math.isFinite(err) or err > tolerance) {
            std.debug.print("case {d} {s}: expected {d}, got {d}, scaled error {e} exceeds {e}\n", .{
                self.index, name, expected, actual, err, tolerance,
            });
            return error.OutputMismatch;
        }
        self.max_error = @max(self.max_error, err);
    }

    fn compareOne(self: *Comparison) !void {
        const first = self.word();
        const second = self.word();
        const a = color.rgba(first);
        const b = color.rgba(second);
        const h = a.toHsla();
        var pixel: [4]u8 = undefined;
        std.mem.writeInt(u32, &pixel, first, .big);
        color.swapRgbaPaToBgra(&pixel);
        try self.checkBits("straight BGRA", std.mem.readInt(u32, &pixel, .big));
        try self.checkBits("HSLA round trip", h.toRgb().toU32());
        try self.checkBits("blend", a.blend(b).toU32());

        const x = self.number();
        const mix = spring.AnimationPhase.init(x).interpolate(h, b.toHsla());
        inline for (.{ "h", "s", "l", "a" }) |channel| {
            try self.check("conversion " ++ channel, @field(h, channel), 1e-6);
        }
        inline for (.{ "h", "s", "l", "a" }) |channel| {
            try self.check("interpolation " ++ channel, @field(mix, channel), 1e-6);
        }
        try self.check("linear", easing.linear(x), 1e-6);
        try self.check("quadratic", easing.quadratic(x), 1e-6);
        try self.check("easeInOut", easing.easeInOut(x), 1e-6);
        try self.check("easeOutQuint", easing.easeOutQuint(x), 1e-6);
        try self.check("heartbeat", easing.heartbeat(x), 1e-6);
        try self.check("bounce", easing.bounce(easing.easeInOut).sample(x), 1e-6);
        try self.check("pulsatingBetween", easing.pulsatingBetween(0.04, 0.24).sample(x), 1e-6);

        const stiffness = self.number();
        const damping = self.number();
        const mass = self.number();
        const config = spring.SpringConfig.init(stiffness, damping, mass);
        const position = self.number();
        const velocity = self.number();
        const state = spring.SpringState{ .position = position, .velocity = velocity };
        const target = self.number();
        const speed = self.number();
        const time = self.number();
        const fixed = config.step(state, target, time);
        const ramp = config.stepRamp(state, target, speed, time);
        const duration = config.settleTime(state, target, 0.001);
        const ease = spring.sampledEasing(config, 0.001);
        try self.check("fixed position", fixed.position, 2e-4);
        try self.check("fixed velocity", fixed.velocity, 2e-4);
        try self.check("ramp position", ramp.position, 2e-4);
        try self.check("ramp velocity", ramp.velocity, 2e-4);
        try self.check("settling time", seconds(duration), 2e-4);
        try self.check("easing duration", seconds(ease.duration), 2e-4);
        try self.check("sampled spring", ease.sample(x), 2e-4);
    }
};

test "GPUI numerical comparison" {
    try std.testing.expectEqual((16 + count * 36) * 4, data.len);
    var cmp: Comparison = .{};
    for ([_]Colors{ Colors.light(), Colors.dark() }) |palette| {
        inline for (.{ "text", "selected_text", "background", "disabled", "selected", "border", "separator", "container" }) |name| {
            try cmp.checkBits(name, @field(palette, name).toU32());
        }
    }
    for (0..count) |i| {
        cmp.index = i;
        try cmp.compareOne();
    }
    try std.testing.expectEqual(data.len, cmp.offset);
    std.debug.print("{d} cases, {d} exact checks, {d} float checks, maximum scaled error {e}\n", .{
        count, cmp.exact, cmp.approximate, cmp.max_error,
    });
}
