//! Apache-2.0 Zig rewrite of crates/gpui_platform_ios/src/ios/events.rs
//! and the gesture state in ios/window.rs at 8033604e6b36.
const std = @import("std");
const e = @import("../interactive.zig");
const p = @import("../platform.zig");
const keys = @import("../keystroke.zig");
const n = @import("native.zig");
const send = n.send;
const Id = n.Id;
const testing = std.testing;

pub fn touchPhase(phase: isize) e.TouchPhase {
    return switch (phase) {
        0 => .started,
        1, 2 => .moved,
        3 => .ended,
        else => .cancelled,
    };
}

fn scrollPhase(state: isize) ?e.TouchPhase {
    return switch (state) {
        1 => .started,
        2 => .moved,
        3 => .ended,
        4, 5 => .cancelled,
        else => null,
    };
}

fn modifiers(flags: usize) keys.Modifiers {
    return .{
        .shift = flags & (1 << 17) != 0,
        .control = flags & (1 << 18) != 0,
        .alt = flags & (1 << 19) != 0,
        .platform = flags & (1 << 20) != 0,
    };
}

fn force(value: f64, maximum: f64) ?f32 {
    if (maximum <= 0) return null;
    return @floatCast(std.math.clamp(value / maximum, 0, 1));
}

/// UIKit's boot-relative sample clock differs from GPUI's clock epoch.
fn sampledAt(now: e.Instant, uptime: f64, sampled: f64) ?e.Instant {
    const age = @max(0, uptime - sampled);
    if (!std.math.isFinite(age) or age >= 0x1p64) return null;
    const elapsed = std.Io.Duration.fromNanoseconds(@intFromFloat(@round(age * std.time.ns_per_s)));
    if (elapsed.nanoseconds > now.nanoseconds) return null;
    return .fromNanoseconds(now.nanoseconds - elapsed.nanoseconds);
}

pub fn location(obj: Id, view: Id) p.Point {
    return send(n.Point, obj, "locationInView:", .{view}).logical();
}

/// UIKit delivers the latest sample. Replaying coalesced samples here would
/// change the pan recognizer's velocity and prediction inputs.
pub fn touch(obj: Id, view: Id, now: e.Instant) e.TouchEvent {
    const process_info = n.get(n.class("NSProcessInfo"), "processInfo");
    return .{
        .id = .init(@intFromPtr(obj)),
        .phase = touchPhase(send(isize, obj, "phase", .{})),
        .position = location(obj, view),
        .force = force(send(f64, obj, "force", .{}), send(f64, obj, "maximumPossibleForce", .{})),
        .timestamp = if (process_info) |info| sampledAt(now, send(f64, info, "systemUptime", .{}), send(f64, obj, "timestamp", .{})) else null,
    };
}

pub fn scroll(recognizer: Id, view: Id) ?e.ScrollEvent {
    const phase = scrollPhase(send(isize, recognizer, "state", .{})) orelse return null;
    const translation = send(n.Point, recognizer, "translationInView:", .{view});
    send(void, recognizer, "setTranslation:inView:", .{ n.Point{}, view });
    return .{
        .position = location(recognizer, view),
        .delta = .{ .pixels = translation.logical() },
        .touch_phase = phase,
        .source = .pointer,
        .modifiers = modifiers(send(usize, recognizer, "modifierFlags", .{})),
    };
}

fn backStep(state: isize, right: bool, width: f64, translation: f64, velocity: f64, start: p.Point) ?e.BackGestureEvent {
    const direction: f64 = if (right) -1 else 1;
    const progress = std.math.clamp(translation * direction / @max(1, width), 0, 1);
    const speed = velocity * direction;
    return .{
        .phase = switch (state) {
            1, 2 => .progressed,
            3 => if (speed > 300 or (progress > 0.5 and speed > -300)) .committed else .cancelled,
            4, 5 => .cancelled,
            else => return null,
        },
        .start_position = start,
        .progress = @floatCast(progress),
    };
}

pub fn back(recognizer: Id, view: Id, start: p.Point) ?e.BackGestureEvent {
    const state = send(isize, recognizer, "state", .{});
    return backStep(state, send(usize, recognizer, "edges", .{}) == 8, send(n.Rect, view, "bounds", .{}).size.width, send(n.Point, recognizer, "translationInView:", .{view}).x, if (state == 3) send(n.Point, recognizer, "velocityInView:", .{view}).x else 0, start);
}

pub const Keyboard = struct {
    height: f32 = 0,
    contact: ?struct { id: e.TouchId, start: p.Point } = null,

    pub fn setHeight(self: *Keyboard, value: f32) bool {
        const height = @max(0, value);
        if (@abs(self.height - height) <= 0.5) return false;
        self.height = height;
        if (height == 0) self.contact = null;
        return true;
    }

    /// Only the first contact may dismiss. Secondary fingers cannot end it.
    pub fn dismiss(self: *Keyboard, event: e.TouchEvent) bool {
        if (self.height <= 0) {
            self.contact = null;
            return false;
        }
        const first = self.contact orelse {
            if (event.phase == .started) self.contact = .{ .id = event.id, .start = event.position };
            return false;
        };
        if (first.id != event.id) return false;
        switch (event.phase) {
            .started => {},
            .moved => {
                const delta = event.position.sub(first.start);
                if (delta.y.value >= 24 and delta.y.value > @abs(delta.x.value) * 1.25) {
                    self.contact = null;
                    return true;
                }
            },
            .ended, .cancelled => self.contact = null,
        }
        return false;
    }
};

pub fn coveredBottomEdge(view: p.Bounds, keyboard: p.Bounds) f32 {
    const covered = view.intersect(keyboard);
    return if (covered.isEmpty()) 0 else view.bottom().value - covered.top().value;
}

test "ios.events phases, modifiers, sample age and normalized pressure" {
    for ([_]e.TouchPhase{ .started, .moved, .moved, .ended, .cancelled, .cancelled }, 0..) |expected, raw| {
        try testing.expectEqual(expected, touchPhase(@intCast(raw)));
    }
    try testing.expectEqual(null, scrollPhase(0));
    for ([_]e.TouchPhase{ .started, .moved, .ended, .cancelled, .cancelled }, 1..) |expected, raw|
        try testing.expectEqual(expected, scrollPhase(@intCast(raw)).?);
    try testing.expectEqual(keys.Modifiers{ .control = true, .alt = true, .platform = true, .shift = true }, modifiers(~@as(usize, 0)));
    try testing.expectEqual(keys.Modifiers.shiftKey(), modifiers(1 << 17));
    try testing.expectEqual(null, force(1, 0));
    try testing.expectEqual(0.5, force(1, 2).?);
    try testing.expectEqual(0, force(-5, 2).?);
    try testing.expectEqual(1, force(3, 2).?);
    const now: e.Instant = .fromNanoseconds(500_000_000);
    try testing.expectEqual(now, sampledAt(now, 10, 11).?);
    try testing.expectEqual(250_000_000, sampledAt(now, 10, 9.75).?.nanoseconds);
    try testing.expectEqual(null, sampledAt(now, 10, 5));
    try testing.expectEqual(null, sampledAt(now, std.math.inf(f64), 0));
}

test "ios.events back flick thresholds, direction and progress" {
    try testing.expectEqual(null, backStep(0, false, 1, 0, 0, .{}));
    try testing.expectEqual(.cancelled, backStep(3, false, 100, 50, 300, .{}).?.phase);
    try testing.expectEqual(.committed, backStep(3, true, 100, -10, -301, .{}).?.phase);
    try testing.expectEqual(.committed, backStep(3, false, 100, 51, -299, .{}).?.phase);
    try testing.expectEqual(.cancelled, backStep(3, true, 100, -90, 300, .{}).?.phase);
    try testing.expectEqual(.cancelled, backStep(5, true, 100, -90, -301, .{}).?.phase);
    try testing.expectEqual(1, backStep(2, false, 0, 200, 0, .{}).?.progress);
    try testing.expectEqual(0, backStep(1, false, 0, -200, 0, .{}).?.progress);
    var random = std.Random.DefaultPrng.init(0xbac4);
    for (0..1000) |_| {
        const x = random.random().float(f64) * 250 - 100;
        const v = random.random().float(f64) * 1000 - 500;
        const a = backStep(3, false, 100, x, v, .{}).?;
        try testing.expectEqualDeep(a, backStep(3, true, 100, -x, -v, .{}).?);
        try testing.expect(a.progress >= 0 and a.progress <= 1);
    }
}

test "ios.events keyboard overlap, jitter and multi-touch dismissal" {
    const view = (n.Rect{ .size = .{ .width = 400, .height = 800 } }).logical();
    var rect = n.Rect{ .origin = .{ .y = 500 }, .size = .{ .width = 400, .height = 300 } };
    try testing.expectEqual(300, coveredBottomEdge(view, rect.logical()));
    rect.origin.y = 800;
    try testing.expectEqual(0, coveredBottomEdge(view, rect.logical()));
    rect.origin = .{ .x = 400, .y = 500 };
    try testing.expectEqual(0, coveredBottomEdge(view, rect.logical()));
    rect.origin = .{ .x = -200, .y = 700 };
    try testing.expectEqual(100, coveredBottomEdge(view, rect.logical()));
    var k = Keyboard{};
    try testing.expect(k.setHeight(100));
    try testing.expect(!k.setHeight(100.5));
    try testing.expect(!k.dismiss(.{ .phase = .started }));
    try testing.expect(!k.dismiss(.{ .id = .init(2), .phase = .started }));
    try testing.expect(!k.dismiss(.{ .id = .init(2), .phase = .ended }));
    try testing.expect(!k.dismiss(.{ .position = (n.Point{ .x = 20, .y = 25 }).logical() }));
    try testing.expect(!k.dismiss(.{ .position = (n.Point{ .y = 23 }).logical() }));
    try testing.expect(k.dismiss(.{ .position = (n.Point{ .y = 24 }).logical() }));
    try testing.expect(!k.dismiss(.{ .position = (n.Point{ .y = 25 }).logical() }));
    try testing.expect(!k.dismiss(.{ .phase = .started }));
    try testing.expect(k.setHeight(-10));
    try testing.expectEqual(null, k.contact);
}
