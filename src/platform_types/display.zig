//! Zig rewrite under Apache-2.0 of display values and placement helpers in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! DEFAULT_WINDOW_SIZE comes from crates/gpui/src/window.rs and changesSince
//! follows DisplayState::changes_from in crates/gpui/src/app.rs at that revision.

const std = @import("std");
const geo = @import("../geometry.zig");
const Flags = @import("flags.zig").Flags;
const px = geo.px;
const Bounds = geo.Bounds(geo.Pixels);
const Size = geo.Size(geo.Pixels);
const Duration = std.Io.Duration;
const testing = std.testing;

pub const DEFAULT_WINDOW_SIZE = geo.size(px(1536), px(1095));

/// A platform identifier, distinct from a persistent display UUID.
pub const DisplayId = enum(u64) {
    _,

    pub fn init(raw: u64) DisplayId {
        return @fromBackingInt(raw);
    }

    pub fn toU64(self: DisplayId) u64 {
        return @backingInt(self);
    }

    pub fn format(self: DisplayId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("DisplayId({d})", .{self.toU64()});
    }
};

/// Flags changed on a still-connected display.
pub const DisplayChanges = packed struct(u8) {
    bounds: bool = false,
    refresh_interval: bool = false,
    _reserved: u6 = 0,

    const Ops = Flags(DisplayChanges, u8, 3);
    pub const empty = Ops.empty;
    pub const all = Ops.all;
    pub const bits = Ops.bits;
    pub const fromBits = Ops.fromBits;
    pub const fromBitsTruncate = Ops.fromBitsTruncate;
    pub const fromBitsRetain = Ops.fromBitsRetain;
    pub const fromName = Ops.fromName;
    pub const iter = Ops.iter;
    pub const iterNames = Ops.iterNames;
    pub const Iterator = Ops.Iterator;
    pub const NameIterator = Ops.NameIterator;
    pub const isEmpty = Ops.isEmpty;
    pub const isAll = Ops.isAll;
    pub const containsUnknownBits = Ops.containsUnknownBits;
    pub const contains = Ops.contains;
    pub const intersects = Ops.intersects;
    pub const bitOr = Ops.bitOr;
    pub const bitAnd = Ops.bitAnd;
    pub const bitXor = Ops.bitXor;
    pub const difference = Ops.difference;
    pub const complement = Ops.complement;
    pub const insert = Ops.insert;
    pub const remove = Ops.remove;
    pub const toggle = Ops.toggle;
    pub const set = Ops.set;
    pub const eql = Ops.eql;
};

pub const DisplayEvent = union(enum) {
    added: DisplayId,
    removed: DisplayId,
    changed: struct { id: DisplayId, changes: DisplayChanges },
};

/// Converts a reported frequency, rounding the f64 reciprocal to the
/// nearest nanosecond (ties to even, as in Duration::from_secs_f64).
/// Unknown rates return null. As in GPUI, a positive finite rate whose
/// reciprocal overflows Duration is a programming error. Use the checked
/// version for untrusted measurements.
pub fn refreshIntervalFromHz(hertz: f64) ?Duration {
    return checkedRefreshIntervalFromHz(hertz) catch @panic("refresh interval exceeds Duration range");
}

/// Distinguish unrepresentable durations from missing platform readings.
pub fn checkedRefreshIntervalFromHz(hertz: f64) error{DurationOverflow}!?Duration {
    if (!std.math.isFinite(hertz) or hertz <= 0) return null;
    const seconds = 1.0 / hertz;
    if (seconds >= 0x1p64) return error.DurationOverflow;
    // Widen before multiplying so an f64 product cannot double-round a tie.
    const nanos = @as(f128, seconds) * std.time.ns_per_s;
    const whole: i96 = @intFromFloat(nanos);
    const fraction = nanos - @as(f128, @floatFromInt(whole));
    const round_up = fraction > 0.5 or (fraction == 0.5 and whole & 1 != 0);
    return .fromNanoseconds(whole + @as(i96, @intFromBool(round_up)));
}

/// Portable snapshot supplied by a display backend. Null UUID or interval
/// means unavailable. A variable-rate display reports its fastest interval.
pub const DisplayInfo = struct {
    id: DisplayId,
    bounds: Bounds,
    uuid: ?[16]u8 = null,
    refresh_interval: ?Duration = null,
    visible_bounds: ?Bounds = null,
    default_bounds: ?Bounds = null,

    /// Usable area excluding the dock and taskbar, when reported.
    pub fn visibleBounds(self: DisplayInfo) Bounds {
        return self.visible_bounds orelse self.bounds;
    }

    /// The default frame uses the full monitor, including its screen origin.
    pub fn defaultBounds(self: DisplayInfo) Bounds {
        return self.default_bounds orelse Bounds.centeredAt(self.bounds.center(), DEFAULT_WINDOW_SIZE.min(self.bounds.size));
    }

    /// Compare the properties monitored by GPUI's display observer.
    pub fn changesSince(self: DisplayInfo, previous: DisplayInfo) DisplayChanges {
        return .{
            .bounds = !self.bounds.eql(previous.bounds),
            .refresh_interval = !std.meta.eql(self.refresh_interval, previous.refresh_interval),
        };
    }
};

/// Simple borrowed adapter. App integrations can provide their own
/// findDisplay(DisplayId) and primaryDisplay() returning ?DisplayInfo.
pub const DisplaySet = struct {
    displays: []const DisplayInfo = &.{},
    primary: ?DisplayId = null,

    pub fn findDisplay(self: DisplaySet, id: DisplayId) ?DisplayInfo {
        for (self.displays) |display| if (display.id == id) return display;
        return null;
    }

    pub fn primaryDisplay(self: DisplaySet) ?DisplayInfo {
        return self.findDisplay(self.primary orelse return null);
    }
};

pub fn resolveDisplay(id: ?DisplayId, cx: anytype) ?DisplayInfo {
    if (id) |value| if (cx.findDisplay(value)) |display| return display;
    return cx.primaryDisplay();
}

/// Bounds<Pixels>::centered, with per-axis clipping to the usable area.
pub fn centered(display_id: ?DisplayId, size: Size, cx: anytype) Bounds {
    const display = resolveDisplay(display_id, cx) orelse return .{ .size = size };
    const visible = display.visibleBounds();
    return .centeredAt(visible.center(), size.min(visible.size));
}

/// Bounds<Pixels>::maximized uses the whole screen, including reserved areas.
pub fn maximized(display_id: ?DisplayId, cx: anytype) Bounds {
    const display = resolveDisplay(display_id, cx) orelse return .{ .size = .init(px(1024), px(768)) };
    return display.bounds;
}

test "refresh intervals reject missing, negative, nonfinite and out-of-range measurements" {
    try testing.expectError(error.DurationOverflow, checkedRefreshIntervalFromHz(1e-300));
    try testing.expectError(error.DurationOverflow, checkedRefreshIntervalFromHz(0x1p-64));
    try testing.expect((try checkedRefreshIntervalFromHz(0x1p-63)).?.nanoseconds == @as(i96, 1 << 63) * std.time.ns_per_s);
    try testing.expectEqual(Duration.fromMilliseconds(20), refreshIntervalFromHz(50).?);
    try testing.expectEqual(8_333_333, refreshIntervalFromHz(120).?.toNanoseconds());
    try testing.expectEqual(16_666_667, refreshIntervalFromHz(60).?.toNanoseconds());
    try testing.expectEqual(0, refreshIntervalFromHz(3e9).?.toNanoseconds());
    try testing.expectEqual(1_953_125, refreshIntervalFromHz(512).?.toNanoseconds());
    // 1/1024 s is 976562.5 ns and 3/1024 s is 2929687.5 ns.
    try testing.expectEqual(976_562, refreshIntervalFromHz(1024).?.toNanoseconds());
    try testing.expectEqual(2_929_688, refreshIntervalFromHz(1024.0 / 3.0).?.toNanoseconds());
    for ([_]f64{ 0, -0.0, -60, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |hz| {
        try testing.expect(refreshIntervalFromHz(hz) == null);
    }
}

test "opaque IDs and changes keep their complete platform representations" {
    const id = DisplayId.init(std.math.maxInt(u64));
    try testing.expectEqual(std.math.maxInt(u64), id.toU64());
    var buffer: [40]u8 = undefined;
    try testing.expectEqualStrings("DisplayId(18446744073709551615)", try std.fmt.bufPrint(&buffer, "{f}", .{id}));
    const before = DisplayInfo{ .id = id, .bounds = .{} };
    var after = before;
    after.visible_bounds = .{};
    try testing.expectEqual(0, after.changesSince(before).bits());
    after.bounds.origin.x = px(1);
    after.refresh_interval = refreshIntervalFromHz(50);
    const event: DisplayEvent = .{ .changed = .{ .id = id, .changes = after.changesSince(before) } };
    try testing.expectEqual(3, event.changed.changes.bits());
    try testing.expect(DisplayChanges.fromBits(4) == null);
}

test "centered and maximized distinguish full, visible, fallback and absent displays" {
    const a: DisplayInfo = .{
        .id = .init(1),
        .bounds = .init(.init(px(-2000), px(20)), .init(px(2000), px(1200))),
        .visible_bounds = .init(.init(px(-1990), px(40)), .init(px(1980), px(1080))),
    };
    const b: DisplayInfo = .{ .id = .init(2), .bounds = .{ .size = .init(px(800), px(600)) } };
    const displays: DisplaySet = .{ .displays = &.{ a, b }, .primary = a.id };
    const requested: Size = .init(px(400), px(1400));
    const expected = Bounds.init(.init(px(-1200), px(40)), .init(px(400), px(1080)));
    try testing.expect(expected.eql(centered(null, requested, displays)));
    try testing.expect(expected.eql(centered(.init(9), requested, &displays)));
    try testing.expect(Bounds.init(.init(px(200), px(0)), .init(px(400), px(600))).eql(centered(b.id, requested, displays)));
    try testing.expect(a.bounds.eql(maximized(.init(9), displays)));
    try testing.expect(b.bounds.eql(maximized(b.id, displays)));
    try testing.expect(b.bounds.eql(b.defaultBounds()));
    try testing.expect(Bounds.init(.init(px(-1768), px(72.5)), DEFAULT_WINDOW_SIZE).eql(a.defaultBounds()));
    try testing.expect(Bounds.init(.{}, requested).eql(centered(a.id, requested, DisplaySet{})));
    try testing.expect(Bounds.init(.{}, .init(px(1024), px(768))).eql(maximized(null, DisplaySet{})));
}

test "display flags preserve unknown bits across value and named iteration" {
    const F = DisplayChanges;
    try testing.expect(F.fromName("bounds") == null);
    try testing.expect(F.fromName("_RESERVED") == null);
    try testing.expect(F.fromName("") == null);
    for (0..256) |word| {
        const raw: u8 = @intCast(word);
        const flags = F.fromBitsRetain(raw);
        var values = flags.iter();
        var names = flags.iterNames();
        try testing.expectEqual(raw, names.remaining().bits());
        inline for (.{ "BOUNDS", "REFRESH_INTERVAL" }, 0..) |name, index| {
            const bit: u8 = 1 << index;
            try testing.expectEqual(bit, F.fromName(name).?.bits());
            if (raw & bit != 0) {
                const entry = names.next().?;
                try testing.expectEqualStrings(name, entry.name);
                try testing.expectEqual(bit, entry.value.bits());
                try testing.expectEqual(bit, values.next().?.bits());
            }
        }
        try testing.expect(names.next() == null);
        const unknown = raw & ~F.all().bits();
        try testing.expectEqual(unknown, names.remaining().bits());
        if (unknown != 0) try testing.expectEqual(unknown, values.next().?.bits());
        try testing.expect(values.next() == null);
        try testing.expect(values.next() == null and names.next() == null);
    }
}
