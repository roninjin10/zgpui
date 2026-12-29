//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/display.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const platform = @import("../platform_types.zig");
const geo = @import("../geometry.zig");
const native = @import("native.zig");
const send = native.send;
const Object = native.Object;
const Rect = native.Rect;
const Bounds = geo.Bounds(geo.Pixels);
const Duration = std.Io.Duration;
const px = geo.px;
const t = std.testing;

extern fn CGGetActiveDisplayList(capacity: u32, list: [*]u32, count: *u32) i32;
extern fn CGDisplayBounds(id: u32) Rect;
extern fn CGDisplayCreateUUIDFromDisplayID(id: u32) ?Object;
extern fn CFUUIDGetUUIDBytes(uuid: Object) extern struct { bytes: [16]u8 };
extern fn CFRelease(value: Object) void;
extern fn CGDisplayCopyDisplayMode(id: u32) ?Object;
extern fn CGDisplayModeGetRefreshRate(mode: Object) f64;
extern fn CGDisplayModeRelease(mode: Object) void;

/// A single CoreGraphics snapshot, including the upstream 32-display cap.
pub const DisplayIterator = struct {
    ids: [32]u32 = undefined,
    count: u32 = 0,
    index: u32 = 0,

    pub fn next(self: *DisplayIterator) ?MacDisplay {
        if (self.index >= self.count) return null;
        defer self.index += 1;
        return .{ .display_id = self.ids[self.index] };
    }
};

/// A copyable CGDirectDisplayID. Operations consulting NSScreen are main-only.
pub const MacDisplay = struct {
    display_id: u32,

    pub fn all() DisplayIterator {
        var list: DisplayIterator = .{};
        const code = CGGetActiveDisplayList(list.ids.len, &list.ids, &list.count);
        if (code != 0) {
            std.log.warn("CGGetActiveDisplayList returned {d}", .{code});
            list.count = 0;
        }
        return list;
    }

    pub fn findById(wanted: platform.DisplayId) ?MacDisplay {
        var displays = all();
        while (displays.next()) |display| {
            if (display.id() == wanted) return display;
        }
        return null;
    }

    /// AppKit's first screen owns the menu bar. The active display list may
    /// be empty independently of this list, particularly during sleep.
    pub fn primary() ?MacDisplay {
        native.mainThread();
        const pool = native.Pool.init();
        defer pool.deinit();
        const screens = send(Object, native.class("NSScreen"), "screens", .{});
        const screen = send(?Object, screens, "firstObject", .{}) orelse return null;
        return .{ .display_id = number(screen, native.string("NSScreenNumber")) orelse 0 };
    }

    fn number(screen: Object, key: Object) ?u32 {
        const dictionary = send(Object, screen, "deviceDescription", .{});
        const value = send(?Object, dictionary, "objectForKey:", .{key}) orelse return null;
        return send(u32, value, "unsignedIntValue", .{});
    }

    /// Borrowed for the duration of the caller's autorelease pool.
    fn getNSScreen(self: MacDisplay) ?Object {
        native.mainThread();
        const screens = send(Object, native.class("NSScreen"), "screens", .{});
        const key = native.string("NSScreenNumber");
        for (0..send(usize, screens, "count", .{})) |i| {
            const screen = send(Object, screens, "objectAtIndex:", .{i});
            if (number(screen, key) == self.display_id) return screen;
        }
        return null;
    }

    pub fn id(self: MacDisplay) platform.DisplayId {
        return .init(self.display_id);
    }

    /// Returns the persistent UUID in CFUUID byte order.
    pub fn uuid(self: MacDisplay) error{DisplayUuidUnavailable}![16]u8 {
        return takeUuid(CGDisplayCreateUUIDFromDisplayID(self.display_id));
    }

    pub fn bounds(self: MacDisplay) Bounds {
        return localBounds(CGDisplayBounds(self.display_id));
    }

    pub fn visibleBounds(self: MacDisplay) Bounds {
        const pool = native.Pool.init();
        defer pool.deinit();
        const screen = self.getNSScreen() orelse return self.bounds();
        return visibleInDisplay(send(Rect, screen, "frame", .{}), send(Rect, screen, "visibleFrame", .{}));
    }

    /// Prefer the ProMotion maximum. The CG mode can report zero even on a
    /// working panel. Missing, zero and nonsensical readings are unknown.
    pub fn refreshInterval(self: MacDisplay) ?Duration {
        const pool = native.Pool.init();
        defer pool.deinit();
        var maximum: isize = 0;
        if (self.getNSScreen()) |screen| {
            if (native.responds(screen, "maximumFramesPerSecond")) {
                maximum = send(isize, screen, "maximumFramesPerSecond", .{});
            }
        }
        return intervalFor(@floatFromInt(maximum), self);
    }

    fn modeHz(self: MacDisplay) ?f64 {
        const mode = CGDisplayCopyDisplayMode(self.display_id) orelse return null;
        defer CGDisplayModeRelease(mode);
        return CGDisplayModeGetRefreshRate(mode);
    }

    /// Independent of the native screen and suitable for platform.DisplaySet.
    pub fn snapshot(self: MacDisplay) platform.DisplayInfo {
        return .{
            .id = self.id(),
            .uuid = self.uuid() catch null,
            .bounds = self.bounds(),
            .visible_bounds = self.visibleBounds(),
            .refresh_interval = self.refreshInterval(),
        };
    }
};

fn takeUuid(owned: ?Object) error{DisplayUuidUnavailable}![16]u8 {
    const value = owned orelse return error.DisplayUuidUnavailable;
    defer CFRelease(value);
    return CFUUIDGetUUIDBytes(value).bytes;
}

fn intervalFor(maximum: f64, display: anytype) ?Duration {
    if (platform.checkedRefreshIntervalFromHz(maximum) catch null) |interval| return interval;
    return platform.checkedRefreshIntervalFromHz(display.modeHz() orelse return null) catch null;
}

fn localBounds(frame: Rect) Bounds {
    return .init(.{}, geo.size(px(@floatCast(frame.size.width)), px(@floatCast(frame.size.height))));
}

/// Cocoa coordinates use the primary's lower left. GPUI uses this screen's
/// upper left. Preserve AppKit's fractional offsets and upstream cast order.
fn visibleInDisplay(screen: Rect, visible: Rect) Bounds {
    const x = @as(f32, @floatCast(visible.origin.x)) - @as(f32, @floatCast(screen.origin.x));
    const y = screen.size.height - visible.origin.y - visible.size.height + screen.origin.y;
    return .init(geo.point(px(x), px(@floatCast(y))), localBounds(visible).size);
}

test "Apple display coordinates use each screen's top left, including negative and fractional positions" {
    var rng = std.Random.DefaultPrng.init(0x32cafe);
    const random = rng.random();
    for (0..1000) |_| {
        const x: f64 = @floatFromInt(random.int(i16));
        const y: f64 = @floatFromInt(random.int(i16));
        const left = @as(f64, @floatFromInt(random.int(u8))) / 2;
        const bottom = @as(f64, @floatFromInt(random.int(u8))) / 2;
        const top = @as(f64, @floatFromInt(random.int(u8))) / 2;
        const screen: Rect = .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = 1440, .height = 900 } };
        const visible: Rect = .{ .origin = .{ .x = x + left, .y = y + bottom }, .size = .{ .width = 1440 - left, .height = 900 - bottom - top } };
        try t.expectEqual(geo.bounds(geo.point(px(0), px(0)), geo.size(px(1440), px(900))), localBounds(screen));
        try t.expectEqual(localBounds(screen), visibleInDisplay(screen, screen));
        try t.expectEqual(geo.bounds(geo.point(px(@floatCast(left)), px(@floatCast(top))), geo.size(px(@floatCast(1440 - left)), px(@floatCast(900 - bottom - top)))), visibleInDisplay(screen, visible));
    }
}

test "Apple display native list, primary, lookup, UUID, mode and usable area" {
    var displays = MacDisplay.all();
    try t.expect(displays.count <= 32);
    const first = MacDisplay.primary();
    var found = false;
    while (displays.next()) |display| {
        const info = display.snapshot();
        try t.expectEqual(display, MacDisplay.findById(info.id).?);
        try t.expectEqual(geo.point(px(0), px(0)), info.bounds.origin);
        try t.expect(info.bounds.size.width.value > 0 and info.bounds.size.height.value > 0);
        try t.expect(info.visibleBounds().size.width.value > 0 and info.visibleBounds().size.height.value > 0);
        if (info.refresh_interval) |interval| try t.expect(interval.nanoseconds > 0);
        try t.expectEqual(try display.uuid(), info.uuid.?);
        if (first) |p| {
            if (p.id() == display.id()) found = true;
        }
    }
    if (first != null and displays.count != 0) try t.expect(found);
    try t.expectEqual(null, displays.next());
    try t.expectEqual(null, MacDisplay.findById(.init(0x100000001)));
    const missing: MacDisplay = .{ .display_id = 0xffffffff };
    const unavailable = missing.snapshot();
    try t.expectEqual(unavailable.bounds, unavailable.visibleBounds());
    try t.expectEqual(null, unavailable.refresh_interval);
    try t.expectEqual(unavailable.uuid, missing.uuid() catch null);
}

extern fn CFUUIDCreateFromString(allocator: ?Object, string: Object) ?Object;

test "Apple display UUID conversion preserves all native bytes without a connected display" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const text = native.string("00112233-4455-6677-8899-AABBCCDDEEFF");
    const bytes = try takeUuid(CFUUIDCreateFromString(null, text));
    for (bytes, 0..) |byte, index| try t.expectEqual(index * 17, byte);
    try t.expectError(error.DisplayUuidUnavailable, takeUuid(null));
}

test "Apple display prefers the maximum, falls back lazily and tolerates unusable modes" {
    const Mode = struct {
        hz: ?f64 = null,
        reads: usize = 0,

        fn modeHz(self: *@This()) ?f64 {
            self.reads += 1;
            return self.hz;
        }
    };
    var mode = Mode{ .hz = 59.94 };
    try t.expectEqual(Duration.fromNanoseconds(8_333_333), intervalFor(120, &mode).?);
    try t.expectEqual(0, mode.reads);
    try t.expectEqual(Duration.fromNanoseconds(16_683_350), intervalFor(0, &mode).?);
    try t.expectEqual(1, mode.reads);
    for ([_]?f64{ null, -1, 0, std.math.inf(f64), std.math.nan(f64), std.math.floatMin(f64) }) |value| {
        mode.hz = value;
        try t.expectEqual(null, intervalFor(-1, &mode));
    }
    var list: DisplayIterator = .{ .count = 32 };
    for (&list.ids, 0..) |*id, i| id.* = @intCast(i + 1);
    for (1..33) |id| try t.expectEqual(platform.DisplayId.init(id), list.next().?.id());
    try t.expectEqual(null, list.next());
}
