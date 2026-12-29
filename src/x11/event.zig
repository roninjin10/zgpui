//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/event.rs
//! and the XI2, click and XDND logic from x11/client.rs.
const std = @import("std");
const input = @import("../interactive.zig");
const geo = @import("../geometry.zig");
const p = @import("../platform.zig");
const keys = @import("../keystroke.zig");
const Button = input.MouseButton;
const Delta = geo.Point(f32);

pub const ButtonOrScroll = union(enum) { button: Button, scroll: Delta };

pub fn buttonOrScrollFromEventDetail(detail: u32) ?ButtonOrScroll {
    return switch (detail) {
        1 => .{ .button = .left },
        2 => .{ .button = .middle },
        3 => .{ .button = .right },
        4 => .{ .scroll = .init(0, 3) },
        5 => .{ .scroll = .init(0, -3) },
        6 => .{ .scroll = .init(3, 0) },
        7 => .{ .scroll = .init(-3, 0) },
        8 => .{ .button = .{ .navigate = .back } },
        9 => .{ .button = .{ .navigate = .forward } },
        else => null,
    };
}

pub fn modifiersFromState(mask: u32) keys.Modifiers {
    return .{ .shift = mask & 1 != 0, .control = mask & 4 != 0, .alt = mask & 8 != 0, .platform = mask & 64 != 0 };
}

pub fn pressedButtonFromMask(mask: u32) ?Button {
    if (mask & 2 != 0) return .left;
    if (mask & 4 != 0) return .middle;
    if (mask & 8 != 0) return .right;
    return null;
}

/// The packed values array contains one entry per set bit, in ascending order.
/// libXi uses byte masks whereas the wire protocol specifies 32-bit words.
pub fn getValuatorAxisIndex(mask: []const u8, number: usize) ?usize {
    const index = number / 8;
    const bit = @as(u8, 1) << @truncate(number);
    if (index >= mask.len or mask[index] & bit == 0) return null;
    var count: usize = @popCount(mask[index] & (bit - 1));
    for (mask[0..index]) |byte| count += @popCount(byte);
    return count;
}

pub const Axis = struct {
    number: ?usize = null,
    increment: f64 = 1,
    previous: ?f64 = null,

    /// Subtract cumulative positions before narrowing to preserve fractional
    /// movement. Account for signed 32.32 wraparound on long-lived devices.
    pub fn update(self: *Axis, mask: []const u8, values: []const f64) ?f32 {
        const index = getValuatorAxisIndex(mask, self.number orelse return null) orelse return null;
        if (index >= values.len or self.increment == 0 or !std.math.isFinite(values[index])) return null;
        defer self.previous = values[index];
        var diff = (self.previous orelse return null) - values[index];
        if (diff >= 2147483648) diff -= 4294967296;
        if (diff < -2147483648) diff += 4294967296;
        return @floatCast(diff * 3 / self.increment);
    }
};
pub const Pointer = struct {
    horizontal: Axis = .{},
    vertical: Axis = .{},
    pub fn reset(self: *Pointer) void {
        self.horizontal.previous = null;
        self.vertical.previous = null;
    }
    pub fn update(self: *Pointer, mask: []const u8, values: []const f64) ?Delta {
        const x = self.horizontal.update(mask, values);
        const y = self.vertical.update(mask, values);
        if (x == null and y == null) return null;
        return .init(x orelse 0, y orelse 0);
    }
};

pub fn scroll(position: p.Point, delta: Delta, mods: keys.Modifiers) input.PlatformInput {
    return .{ .scroll = .{ .position = position, .modifiers = mods, .delta = .{ .lines = if (mods.shift) .init(delta.y, 0) else delta } } };
}

pub fn positionAt(x: f64, y: f64, scale: f32) p.Point {
    return .init(geo.px(@as(f32, @floatCast(x)) / scale), geo.px(@as(f32, @floatCast(y)) / scale));
}

pub const Clicks = struct {
    count: usize = 0,
    last: u32 = 0,
    location: p.Point = .{},
    button: ?Button = null,

    pub fn press(self: *Clicks, time: u32, position: p.Point, button: Button) usize {
        const repeated = time -% self.last < 400 and self.button != null and self.button.?.eql(button) and
            @abs(position.x.value - self.location.x.value) <= 5 and @abs(position.y.value - self.location.y.value) <= 5;
        self.* = .{ .last = time, .location = position, .button = button, .count = if (repeated) self.count +| 1 else 1 };
        return self.count;
    }
};

pub fn preferredAtom(offered: []const u32, uri: u32, text: []const u32) u32 {
    var fallback: u32 = 0;
    for (offered) |atom| {
        if (atom == uri) return atom;
        if (fallback == 0 and std.mem.indexOfScalar(u32, text, atom) != null) fallback = atom;
    }
    return fallback;
}

/// Decode local file URIs in place. Remote hosts, comments, relative paths
/// and embedded NULs cannot be represented by a local file drop.
pub fn filePath(line: []u8) ?[]const u8 {
    if (line.len < 6 or !std.ascii.eqlIgnoreCase(line[0..5], "file:")) return null;
    var path = line[5..];
    if (std.mem.startsWith(u8, path, "//")) {
        const slash = std.mem.indexOfScalarPos(u8, path, 2, '/') orelse return null;
        if (slash != 2 and !std.ascii.eqlIgnoreCase(path[2..slash], "localhost")) return null;
        path = path[slash..];
    }
    if (path.len == 0 or path[0] != '/') return null;
    var i: usize = 0;
    var n: usize = 0;
    while (i < path.len and path[i] != '?' and path[i] != '#') : (i += 1) {
        if (path[i] == '%' and i + 2 < path.len and std.ascii.isHex(path[i + 1]) and std.ascii.isHex(path[i + 2])) {
            path[n] = std.fmt.parseInt(u8, path[i + 1 ..][0..2], 16) catch return null;
            i += 2;
        } else path[n] = path[i];
        if (path[n] == 0) return null;
        n += 1;
    }
    return path[0..n];
}

test "XI2 sparse valuator arrays match a linear scan" {
    var random = std.Random.DefaultPrng.init(0x2102);
    var mask: [37]u8 = undefined;
    for (0..128) |_| {
        random.random().bytes(&mask);
        var n: usize = 0;
        for (0..mask.len * 8) |bit| {
            const set = mask[bit / 8] >> @truncate(bit) & 1 != 0;
            try std.testing.expectEqual(if (set) @as(?usize, n) else null, getValuatorAxisIndex(&mask, bit));
            n += @intFromBool(set);
        }
        try std.testing.expectEqual(null, getValuatorAxisIndex(&mask, mask.len * 8));
    }
}
test "scroll retains fractional movement and resets on leave" {
    var device: Pointer = .{ .vertical = .{ .number = 34 } };
    const mask = [_]u8{ 3, 0, 0, 0, 4 };
    try std.testing.expectEqual(null, device.update(&mask, &.{ 0, 0, 123456789 }));
    try std.testing.expectEqual(-0.375, device.update(&mask, &.{ 0, 0, 123456789.125 }).?.y);
    device.reset();
    try std.testing.expectEqual(null, device.update(&mask, &.{ 0, 0, 2147483647.875 }));
    try std.testing.expectEqual(-0.375, device.update(&mask, &.{ 0, 0, -2147483648 }).?.y);
    try std.testing.expectEqual(null, device.update(&mask, &.{}));
    try std.testing.expectEqual(3, scroll(.{}, .init(1, 3), .{ .shift = true }).scroll.delta.lines.x);
}
test "clicks distinguish buttons, wrap time and enforce strict timeout" {
    var clicks: Clicks = .{};
    try std.testing.expectEqual(1, clicks.press(0xfffffff0, .{}, .left));
    try std.testing.expectEqual(2, clicks.press(8, positionAt(10, 10, 2), .left));
    try std.testing.expectEqual(1, clicks.press(408, .{}, .left));
    try std.testing.expectEqual(1, clicks.press(410, .{}, .right));
    try std.testing.expectEqual(1, clicks.press(411, positionAt(0, -5.1, 1), .right));
    try std.testing.expectEqual(.left, std.meta.activeTag(pressedButtonFromMask(14).?));
    try std.testing.expectEqual(.forward, buttonOrScrollFromEventDetail(9).?.button.navigate);
    try std.testing.expectEqual(null, buttonOrScrollFromEventDetail(0));
    try std.testing.expect(modifiersFromState(0xff00).eql(.{}));
}
test "XDND prioritizes file lists and accepts only local paths" {
    try std.testing.expectEqual(3, preferredAtom(&.{ 1, 2, 3 }, 3, &.{ 2, 1 }));
    try std.testing.expectEqual(1, preferredAtom(&.{ 1, 2 }, 3, &.{ 2, 1 }));
    try std.testing.expectEqual(0, preferredAtom(&.{5}, 3, &.{ 2, 1 }));
    var line = "file://localhost/tmp/%C3%A9%20x#ignored".*;
    try std.testing.expectEqualStrings("/tmp/é x", filePath(&line).?);
    var remote = "file://host/a".*;
    try std.testing.expectEqual(null, filePath(&remote));
    var invalid = "file:///tmp/%00".*;
    try std.testing.expectEqual(null, filePath(&invalid));
}
