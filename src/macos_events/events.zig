//! NSEvent conversion. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_macos/src/events.rs and the click normalization in
//! window.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const geo = @import("../geometry.zig");
const input = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const ns = @import("native.zig");
const ModifierFlags = @import("modifiers.zig").ModifierFlags;
const parseKeystroke = @import("keystrokes.zig").parseKeystroke;
const PlatformInput = input.PlatformInput;
const px = geo.px;

// NSEventType is an NSUInteger. Leave gaps and unsupported values unhandled,
// including private events that AppKit delivers outside the documented enum.
const Type = enum(usize) {
    left_down = 1,
    left_up = 2,
    right_down = 3,
    right_up = 4,
    moved = 5,
    left_dragged = 6,
    right_dragged = 7,
    exited = 9,
    key_down = 10,
    key_up = 11,
    flags_changed = 12,
    scroll_wheel = 22,
    other_down = 25,
    other_up = 26,
    other_dragged = 27,
    magnify = 30,
    swipe = 31,
    pressure = 34,
    _,
};

/// Convert a borrowed NSEvent synchronously. Pass null for window_height to
/// accept keyboard input only. Unknown events, unsupported buttons, unfinished
/// swipes and null pointers yield null. Deinit a returned PlatformInput with
/// the same allocator. No event, native string or autorelease pool is retained.
pub fn platformInputFromNative(allocator: std.mem.Allocator, native_event: ?ns.Object, window_height: ?geo.Pixels) !?PlatformInput {
    const event = native_event orelse return null;
    if (!ns.onMainThread()) return error.NotMainThread;
    const kind: Type = @fromBackingInt(ns.get(usize, event, "type"));
    switch (kind) {
        .flags_changed => {
            const flags = ModifierFlags.read(event);
            return .{ .modifiers_changed = .{ .modifiers = flags.modifiers(), .capslock = .{ .on = flags.caps_lock } } };
        },
        .key_down => return .{ .key_down = .{
            .keystroke = try parseKeystroke(allocator, event),
            .is_held = ns.get(bool, event, "isARepeat"),
            .prefer_character_input = false,
        } },
        .key_up => return .{ .key_up = .{ .keystroke = try parseKeystroke(allocator, event) } },
        .left_down, .right_down, .other_down, .left_up, .right_up, .other_up, .left_dragged, .right_dragged, .other_dragged => {
            const height = window_height orelse return null;
            const button = mouseButton(ns.get(isize, event, "buttonNumber")) orelse return null;
            const pointer = Pointer.read(event, height);
            switch (kind) {
                .left_down, .right_down, .other_down => return pointer.down(button, @bitCast(ns.get(isize, event, "clickCount"))),
                .left_up, .right_up, .other_up => return .{ .mouse_up = .{
                    .button = button,
                    .position = pointer.position,
                    .modifiers = pointer.modifiers,
                    .click_count = @bitCast(ns.get(isize, event, "clickCount")),
                } },
                else => return pointer.move(button),
            }
        },
        .moved, .exited, .pressure, .swipe, .magnify, .scroll_wheel => {
            const pointer = Pointer.read(event, window_height orelse return null);
            return switch (kind) {
                .moved => pointer.move(null),
                .exited => .{ .mouse_exited = .{ .position = pointer.position, .modifiers = pointer.modifiers, .pressed_button = null } },
                .pressure => pointer.pressure(ns.get(isize, event, "stage"), ns.get(f32, event, "pressure")),
                .swipe => pointer.swipe(ns.get(usize, event, "phase"), ns.get(f64, event, "deltaX")),
                .magnify => pointer.pinch(ns.get(usize, event, "phase"), ns.get(f64, event, "magnification")),
                .scroll_wheel => pointer.scroll(
                    ns.get(usize, event, "phase"),
                    ns.get(f64, event, "scrollingDeltaX"),
                    ns.get(f64, event, "scrollingDeltaY"),
                    ns.get(bool, event, "hasPreciseScrollingDeltas"),
                ),
                else => unreachable,
            };
        },
        else => return null,
    }
}

fn mouseButton(number: isize) ?input.MouseButton {
    return switch (number) {
        0 => .left,
        1 => .right,
        2 => .middle,
        3 => .{ .navigate = .back },
        4 => .{ .navigate = .forward },
        else => null,
    };
}

const began = 1 << 0;
const ended = 1 << 3;
const may_begin = 1 << 5;

fn touchPhase(phase: usize) input.TouchPhase {
    return switch (phase) {
        may_begin, began => .started,
        ended => .ended,
        else => .moved,
    };
}

const Pointer = struct {
    position: geo.Point(geo.Pixels),
    modifiers: keys.Modifiers,

    fn read(event: ns.Object, height: geo.Pixels) Pointer {
        return init(ns.get(ns.Point, event, "locationInWindow"), height, ModifierFlags.read(event).modifiers());
    }

    fn init(point: ns.Point, height: geo.Pixels, mods: keys.Modifiers) Pointer {
        // AppKit measures from the bottom left. Narrow before subtracting to
        // preserve the rounding of GPUI's f32 pixel coordinates.
        return .{ .position = .init(px(@floatCast(point.x)), height.sub(px(@floatCast(point.y)))), .modifiers = mods };
    }

    fn down(self: Pointer, button: input.MouseButton, count: usize) PlatformInput {
        return .{ .mouse_down = .{
            .button = button,
            .position = self.position,
            .modifiers = self.modifiers,
            .click_count = count,
            .first_mouse = false,
        } };
    }

    fn move(self: Pointer, button: ?input.MouseButton) PlatformInput {
        return .{ .mouse_move = .{ .position = self.position, .modifiers = self.modifiers, .pressed_button = button } };
    }

    fn pressure(self: Pointer, stage: isize, value: f32) PlatformInput {
        return .{ .mouse_pressure = .{
            .position = self.position,
            .modifiers = self.modifiers,
            .pressure = value,
            .stage = switch (stage) {
                1 => .normal,
                2 => .force,
                else => .zero,
            },
        } };
    }

    fn swipe(self: Pointer, phase: usize, x: f64) ?PlatformInput {
        if (phase != ended) return null;
        // Some mice encode navigation buttons as completed horizontal swipes.
        const direction: input.NavigationDirection = if (x > 0) .back else if (x < 0) .forward else return null;
        return self.down(.{ .navigate = direction }, 1);
    }

    fn pinch(self: Pointer, phase: usize, delta: f64) PlatformInput {
        return .{ .pinch = .{
            .position = self.position,
            .modifiers = self.modifiers,
            .phase = touchPhase(phase),
            .delta = @floatCast(delta),
        } };
    }

    fn scroll(self: Pointer, phase: usize, x: f64, y: f64, precise: bool) PlatformInput {
        const dx: f32 = @floatCast(x);
        const dy: f32 = @floatCast(y);
        return .{ .scroll = .{
            .position = self.position,
            .modifiers = self.modifiers,
            .delta = if (precise) .{ .pixels = .init(px(dx), px(dy)) } else .{ .lines = .init(dx, dy) },
            .touch_phase = touchPhase(phase),
            .source = .pointer,
        } };
    }
};

/// Optional window dispatch step, separate from raw conversion. Control-click
/// takes precedence over consuming the next focusing left press.
pub fn normalizeClick(event: *PlatformInput, first_mouse: *bool) void {
    switch (event.*) {
        inline .mouse_down, .mouse_up => |*click, tag| {
            if (click.button != .left) return;
            if (click.modifiers.control) {
                click.button = .right;
                click.modifiers.control = false;
                click.click_count = 1;
            } else if (tag == .mouse_down and first_mouse.*) {
                click.first_mouse = true;
                first_mouse.* = false;
            }
        },
        else => {},
    }
}

const testing = std.testing;
const alloc = testing.allocator;
const fixture = @import("native_test.zig");

test "native key down repeats, matching key up and flags changed without a window" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    try testing.expect(try platformInputFromNative(alloc, null, px(10)) == null);
    for (0..64) |i| {
        const mods: keys.Modifiers = @bitCast(@as(u5, @truncate(i)));
        const caps = i >= 32;
        const flags = (ModifierFlags{ .caps_lock = caps, .numeric_pad = true, .help = true }).withModifiers(mods);
        const event = try fixture.key(12, flags.raw(), "", false, 56);
        var changed = (try platformInputFromNative(alloc, event, null)).?;
        defer changed.deinit(alloc);
        try testing.expectEqual(caps, changed.modifiers_changed.capslock.on);
        try testing.expect(mods.eql(changed.modifiers_changed.modifiers));
    }
    for ([_]bool{ true, false }) |repeat| {
        const pressed = try fixture.key(10, 1 << 17, "\r", repeat, 36);
        const released = try fixture.key(11, 1 << 17, "\r", false, 36);
        var down = (try platformInputFromNative(alloc, pressed, null)).?;
        defer down.deinit(alloc);
        var up = (try platformInputFromNative(alloc, released, null)).?;
        defer up.deinit(alloc);
        try testing.expectEqual(repeat, down.key_down.is_held);
        try testing.expect(!down.key_down.prefer_character_input);
        try testing.expect(down.key_down.keystroke.eql(up.key_up.keystroke));
        try testing.expectEqualStrings("enter", up.key_up.keystroke.key);
        try testing.expectEqualStrings("\n", up.key_up.keystroke.key_char.?);
    }
}

test "native pointer events preserve counts and coordinates until window click normalization" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const point = ns.Point{ .x = -14.25, .y = 125.5 };
    const position = geo.point(px(-14.25), px(-25.5));
    const flags = ModifierFlags{ .control = true, .option = true, .function = true };
    var first = true;
    for ([_]usize{ 1, 2, 3, 4, 5, 6, 7 }) |kind| {
        const event = try fixture.mouse(kind, flags.raw(), point, 3);
        try testing.expect(try platformInputFromNative(alloc, event, null) == null);
        var result = (try platformInputFromNative(alloc, event, px(100))).?;
        defer result.deinit(alloc);
        // The AppKit factory can return buttonNumber 0 even for a right
        // event. The native button number takes precedence over event type.
        const left = kind == 5 or ns.get(isize, event, "buttonNumber") == 0;
        const button: input.MouseButton = if (left) .left else .right;
        switch (result) {
            inline .mouse_down, .mouse_up => |click, tag| {
                try testing.expectEqual(kind == 1 or kind == 3, tag == .mouse_down);
                try testing.expect(button.eql(click.button));
                try testing.expectEqual(3, click.click_count);
                try testing.expectEqualDeep(position, click.position);
                try testing.expect(flags.modifiers().eql(click.modifiers));
                if (tag == .mouse_down) try testing.expect(!click.first_mouse);
                normalizeClick(&result, &first);
                try testing.expect(first);
                const normalized = @field(result, @tagName(tag));
                try testing.expect(normalized.button == .right);
                try testing.expectEqual(@as(usize, if (left) 1 else 3), normalized.click_count);
                try testing.expectEqual(!left, normalized.modifiers.control);
                try testing.expect(normalized.modifiers.alt and normalized.modifiers.function);
            },
            .mouse_move => |move| {
                try testing.expectEqualDeep(position, move.position);
                if (kind == 5) {
                    try testing.expect(move.pressed_button == null);
                } else try testing.expect(button.eql(move.pressed_button.?));
            },
            else => return error.UnexpectedInput,
        }
    }
    const focus_click = try fixture.mouse(1, 0, point, 1);
    for ([_]bool{ true, false }) |expect_first| {
        var click = (try platformInputFromNative(alloc, focus_click, px(100))).?;
        defer click.deinit(alloc);
        normalizeClick(&click, &first);
        try testing.expectEqual(expect_first, click.mouse_down.first_mouse);
        try testing.expect(!first);
    }
    const enter = try fixture.crossing(8, 0, point);
    try testing.expect(try platformInputFromNative(alloc, enter, px(100)) == null);
    const exit = try fixture.crossing(9, flags.raw(), point);
    var out = (try platformInputFromNative(alloc, exit, px(100))).?;
    defer out.deinit(alloc);
    try testing.expectEqualDeep(position, out.mouse_exited.position);
    try testing.expect(out.mouse_exited.pressed_button == null);
    try testing.expect(flags.modifiers().eql(out.mouse_exited.modifiers));
}

test "native right, middle, navigation and untracked mouse down, up and drag" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const buttons = input.MouseButton.all();
    try testing.expect(mouseButton(-1) == null);
    for (1..7) |n| {
        const kinds: [3]u32 = if (n == 1) .{ 3, 4, 7 } else .{ 25, 26, 27 };
        for (kinds) |kind| {
            const event = try fixture.cgMouse(kind, @intCast(n), 1 << 20);
            const converted = try platformInputFromNative(alloc, event, px(300));
            if (n >= buttons.len) {
                try testing.expect(converted == null);
                continue;
            }
            var result = converted.?;
            defer result.deinit(alloc);
            const button = buttons[n];
            switch (kind) {
                3, 25 => {
                    try testing.expect(button.eql(result.mouse_down.button));
                    try testing.expect(result.mouse_down.modifiers.platform);
                    try testing.expectEqual(3, result.mouse_down.click_count);
                },
                4, 26 => try testing.expect(button.eql(result.mouse_up.button)),
                7, 27 => try testing.expect(button.eql(result.mouse_move.pressed_button.?)),
                else => unreachable,
            }
        }
    }
}

test "native wheel yields precise pixel and line deltas" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    for ([_]bool{ true, false }) |precise| {
        const event = try fixture.wheel(precise, -3, 6);
        var result = (try platformInputFromNative(alloc, event, px(300))).?;
        defer result.deinit(alloc);
        const scroll = result.scroll;
        try testing.expectEqual(precise, scroll.delta.precise());
        try testing.expectEqual(.pointer, scroll.source);
        try testing.expectEqual(.moved, scroll.touch_phase);
        if (precise) {
            try testing.expectEqualDeep(geo.point(px(-3), px(6)), scroll.delta.pixels);
        } else {
            try testing.expectEqualDeep(geo.Point(f32).init(-3, 6), scroll.delta.lines);
        }
    }
}

test "gesture phases compare exact masks, including cancelled and mixed phases" {
    const pointer = Pointer.init(.{ .x = 8, .y = 10 }, px(44), .commandShift());
    for (0..64) |phase| {
        const expected: input.TouchPhase = switch (phase) {
            1, 32 => .started,
            8 => .ended,
            else => .moved,
        };
        const pinch = pointer.pinch(phase, -0.125).pinch;
        try testing.expectEqual(expected, pinch.phase);
        try testing.expectEqual(-0.125, pinch.delta);
        try testing.expectEqualDeep(geo.point(px(8), px(34)), pinch.position);
        try testing.expect(pinch.modifiers.eql(.commandShift()));
        for ([_]bool{ true, false }) |precise| {
            const scroll = pointer.scroll(phase, 0.25, -2.5, precise).scroll;
            try testing.expectEqual(expected, scroll.touch_phase);
            try testing.expectEqualDeep(pinch.position, scroll.position);
            try testing.expect(scroll.modifiers.eql(pinch.modifiers));
            if (precise) {
                try testing.expectEqualDeep(geo.point(px(0.25), px(-2.5)), scroll.delta.pixels);
            } else {
                try testing.expectEqualDeep(geo.Point(f32).init(0.25, -2.5), scroll.delta.lines);
            }
        }
        for ([_]f64{ -1, 1, 0, -0.0, std.math.nan(f64) }) |dx| {
            const result = pointer.swipe(phase, dx);
            if (phase != 8 or !(dx > 0 or dx < 0)) {
                try testing.expect(result == null);
                continue;
            }
            const click = result.?.mouse_down;
            try testing.expectEqual(if (dx > 0) input.NavigationDirection.back else .forward, click.button.navigate);
            try testing.expectEqual(1, click.click_count);
            try testing.expect(!click.first_mouse);
            try testing.expectEqualDeep(pinch.position, click.position);
            try testing.expect(click.modifiers.eql(pinch.modifiers));
        }
    }
}

test "randomized fractional coordinates and pressure stages are not clamped" {
    var prng = std.Random.DefaultPrng.init(0x534e4556);
    const rand = prng.random();
    for (0..2048) |_| {
        const x = (rand.float(f64) - 0.5) * 1e5;
        const y = (rand.float(f64) - 0.5) * 1e5;
        const height = rand.float(f32) * 4000;
        const mods: keys.Modifiers = @bitCast(rand.int(u5));
        const pointer = Pointer.init(.{ .x = x, .y = y }, px(height), mods);
        const stage = rand.intRangeAtMost(isize, -2, 4);
        const value = rand.float(f32) * 1.5 - 0.25;
        const event = pointer.pressure(stage, value).mouse_pressure;
        try testing.expectEqual(@as(f32, @floatCast(x)), event.position.x.value);
        try testing.expectEqual(height - @as(f32, @floatCast(y)), event.position.y.value);
        try testing.expect(event.modifiers.eql(mods));
        try testing.expectEqual(value, event.pressure);
        const expected: input.PressureStage = if (stage == 1) .normal else if (stage == 2) .force else .zero;
        try testing.expectEqual(expected, event.stage);
    }
}

fn exerciseNativeOwnership(allocator: std.mem.Allocator) !void {
    var result = blk: {
        const pool = ns.objc_autoreleasePoolPush();
        defer ns.objc_autoreleasePoolPop(pool);
        const down = try fixture.key(10, 0, "a", true, 0);
        break :blk (try platformInputFromNative(allocator, down, null)).?;
    };
    defer result.deinit(allocator);
    try testing.expect(result.key_down.keystroke.key_char != null);
    var copy = try result.clone(allocator);
    defer copy.deinit(allocator);
    try testing.expect(copy.key_down.eql(result.key_down));
}

test "native events outlive autorelease pools and unwind each allocation failure" {
    try testing.checkAllAllocationFailures(alloc, exerciseNativeOwnership, .{});
}

test "Objective-C gesture selectors, missing window and private event filtering" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    var receiver = try fixture.GestureReceiver.init();
    defer receiver.deinit();
    const height = px(50);
    for ([_]usize{ 0, 8, 13, 18, 21, 32, 33, 35, 36, 37, 38, 40, std.math.maxInt(usize) }) |kind| {
        try testing.expect(try platformInputFromNative(alloc, receiver.event(kind), height) == null);
    }
    for ([_]usize{ 1, 2, 3, 4, 5, 6, 7, 9, 22, 25, 26, 27, 30, 31, 34 }) |kind| {
        try testing.expect(try platformInputFromNative(alloc, receiver.event(kind), null) == null);
    }
    const pinch = (try platformInputFromNative(alloc, receiver.event(30), height)).?.pinch;
    try testing.expectEqual(.ended, pinch.phase);
    try testing.expectEqual(-0.125, pinch.delta);
    try testing.expect(pinch.modifiers.eql(.altKey()));
    try testing.expectEqualDeep(geo.point(px(-1.5), px(38.75)), pinch.position);
    const swipe = (try platformInputFromNative(alloc, receiver.event(31), height)).?.mouse_down;
    try testing.expectEqual(.forward, swipe.button.navigate);
    try testing.expectEqualDeep(pinch.position, swipe.position);
    const force = (try platformInputFromNative(alloc, receiver.event(34), height)).?.mouse_pressure;
    try testing.expectEqual(.force, force.stage);
    try testing.expectEqual(0.625, force.pressure);
    try testing.expectEqualDeep(pinch.position, force.position);
}
