//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland/
//! serial.rs, display.rs, popup.rs, layer_shell.rs and window.rs. Pure protocol
//! state is independent of native objects so transitions can be replayed.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const geo = @import("../geometry.zig");
const px = geo.px;
const Allocator = std.mem.Allocator;
const w = @import("protocol.zig");
pub const SerialKind = enum { data_device, input_method, mouse_enter, mouse_press, key_press };
pub const Serials = struct {
    values: [5]u32 = @splat(0),
    selection: ?u32 = null,
    surface: ?w.Obj = null,
    pub fn update(self: *Serials, kind: SerialKind, serial: u32, focus: ?w.Obj) void {
        self.values[@backingInt(kind)] = serial;
        if (kind == .key_press or kind == .mouse_press) {
            self.selection = serial;
            self.surface = focus;
        }
    }
    pub fn get(self: Serials, kind: SerialKind) u32 {
        return self.values[@backingInt(kind)];
    }
};

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    pub fn from(b: p.Bounds) Rect {
        return .{ .x = b.origin.x.toI32(), .y = b.origin.y.toI32(), .width = b.size.width.toI32(), .height = b.size.height.toI32() };
    }
    pub fn args(r: Rect) [4]w.Arg {
        return .{ .{ .i = r.x }, .{ .i = r.y }, .{ .i = r.width }, .{ .i = r.height } };
    }
};
pub fn insetByTiling(s: p.Size, inset: f32, tiling: t.Tiling) p.Bounds {
    const x = if (tiling.left) 0 else inset;
    const y = if (tiling.top) 0 else inset;
    return .init(.init(px(x), px(y)), .init(px(s.width.value - x - (if (tiling.right) @as(f32, 0) else inset)), px(s.height.value - y - (if (tiling.bottom) @as(f32, 0) else inset))));
}
pub fn anchorRect(rect: p.Bounds, parent: p.Bounds) Rect {
    const start = rect.origin.sub(parent.origin);
    const x = @max(0, @min(parent.size.width.value - 1, start.x.value));
    const y = @max(0, @min(parent.size.height.value - 1, start.y.value));
    return .{ .x = px(x).toI32(), .y = px(y).toI32(), .width = px(@max(1, @min(parent.size.width.value, start.x.value + rect.size.width.value) - x)).toI32(), .height = px(@max(1, @min(parent.size.height.value, start.y.value + rect.size.height.value) - y)).toI32() };
}
pub fn validEdge(anchor: t.layer_shell.Anchor, edge: t.layer_shell.Anchor) bool {
    return @popCount(edge.bits()) == 1 and !edge.containsUnknownBits() and anchor.contains(edge);
}
pub fn layerAxis(request: u32, suggestion: u32, current: geo.Pixels) geo.Pixels {
    if (request != 0) return px(@as(f32, @floatFromInt(request)));
    return if (suggestion != 0) px(@as(f32, @floatFromInt(suggestion))) else current;
}
pub fn clampSize(s: p.Size) p.Size {
    return .init(px(@max(1, s.width.value)), px(@max(1, s.height.value)));
}
pub fn deviceSize(s: p.Size, scale: f32) p.DeviceSize {
    return .init(.init(@max(1, s.width.toDevicePixels(scale).value)), .init(@max(1, s.height.toDevicePixels(scale).value)));
}
pub fn controls(bytes: []const u8) t.WindowControls {
    var result: t.WindowControls = .{ .maximize = false, .minimize = false, .fullscreen = false, .window_menu = false };
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) switch (std.mem.bytesToValue(u32, bytes[i..][0..4])) {
        1 => result.window_menu = true,
        2 => result.maximize = true,
        3 => result.fullscreen = true,
        4 => result.minimize = true,
        else => {},
    };
    return result;
}
pub const Configure = struct {
    size: ?p.Size = null,
    maximized: bool = false,
    fullscreen: bool = false,
    resizing: bool = false,
    tiling: t.Tiling = .{},
    visibility: t.WindowVisibility = .visible,
    pub fn toplevel(width: i32, height: i32, states: []const u8) Configure {
        var result: Configure = .{};
        if (width > 0 and height > 0) result.size = .init(px(@as(f32, @floatFromInt(width))), px(@as(f32, @floatFromInt(height))));
        var i: usize = 0;
        while (i + 4 <= states.len) : (i += 4) switch (std.mem.bytesToValue(u32, states[i..][0..4])) {
            1 => result.maximized = true,
            2 => result.fullscreen = true,
            3 => result.resizing = true,
            5 => result.tiling.left = true,
            6 => result.tiling.right = true,
            7 => result.tiling.top = true,
            8 => result.tiling.bottom = true,
            9 => result.visibility = .hidden,
            else => {},
        };
        if (result.maximized or result.fullscreen) result.tiling = .tiled();
        return result;
    }
    pub fn windowedSize(self: Configure, inset: f32, restore: ?p.Size) ?p.Size {
        return insetByTiling(self.size orelse return restore, -inset, self.tiling).size;
    }
};
/// A successful present is the only guarantee that a frame callback will arrive.
/// Retry the first failed present on a timer. Once mapped let the compositor
/// pace further failures to avoid spinning while occluded.
pub const Frames = struct {
    pub const State = enum { unconfigured, ticking, reschedule, failed, awaiting, scheduled, retry, parked };
    state: State = .unconfigured,
    presented: bool = false,
    required: bool = false,
    redraw: bool = false,
    retry_at: std.Io.Timestamp = .zero,
    pub fn schedule(self: *Frames) void {
        switch (self.state) {
            .parked => self.state = .scheduled,
            .ticking => self.state = .reschedule,
            else => {},
        }
    }
    pub fn drawn(self: *Frames, success: bool, redraw: bool) void {
        self.redraw = redraw;
        self.presented = self.presented or success;
        self.required = !success;
        self.state = if (success) .awaiting else .failed;
    }
    pub fn complete(self: *Frames, now: std.Io.Timestamp) bool {
        if (self.state == .awaiting) return false;
        if (self.state == .failed and self.presented) {
            self.state = .awaiting;
            return true;
        }
        if (self.required or self.redraw or self.state == .reschedule) {
            self.state = .retry;
            self.retry_at = now.addDuration(.fromMicroseconds(16667));
        } else self.state = .parked;
        return false;
    }
};
pub fn refreshIntervalFromMillihertz(mhz: i32) ?std.Io.Duration {
    return t.refreshIntervalFromHz(@as(f64, @floatFromInt(mhz)) / 1000);
}
/// A snapshot retains its name independently of output hotplug and mode changes.
pub const WaylandDisplay = struct {
    display_id: t.DisplayId,
    name: ?@import("../shared_string.zig").SharedString = null,
    rect: p.Bounds = .{},
    interval: ?std.Io.Duration = null,
    pub fn id(self: *WaylandDisplay) t.DisplayId {
        return self.display_id;
    }
    pub fn bounds(self: *WaylandDisplay) p.Bounds {
        return self.rect;
    }
    pub fn refreshInterval(self: *WaylandDisplay) ?std.Io.Duration {
        return self.interval;
    }
    pub fn uuid(self: *WaylandDisplay) ![16]u8 {
        const name = self.name orelse return error.UnnamedWaylandDisplay;
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(&.{ 0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8 });
        h.update(name.asStr());
        var digest: [20]u8 = undefined;
        h.final(&digest);
        digest[6] = digest[6] & 15 | 0x50;
        digest[8] = digest[8] & 63 | 0x80;
        return digest[0..16].*;
    }
    pub fn deinit(self: *WaylandDisplay) void {
        if (self.name) |*name| name.deinit();
    }
};
pub const Output = struct {
    global: u32,
    proxy: w.Obj,
    id: t.DisplayId,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    scale: i32 = 1,
    subpixel: i32 = 0,
    have_position: bool = false,
    interval: ?std.Io.Duration = null,
    name: ?@import("../shared_string.zig").SharedString = null,
    snapshot: ?p.PlatformDisplay = null,
    pub fn display(self: *const Output, a: Allocator, scale: f32) !p.PlatformDisplay {
        var d: WaylandDisplay = .{ .display_id = self.id, .name = if (self.name) |s| s.clone() else null, .interval = self.interval, .rect = .init(.init(unit(self.x, scale), unit(self.y, scale)), .init(unit(self.width, scale), unit(self.height, scale))) };
        errdefer d.deinit();
        return .initOwned(a, d);
    }
    fn unit(n: i32, scale: f32) geo.Pixels {
        return px(@as(f32, @floatFromInt(n)) / scale);
    }
    pub fn deinit(self: *Output) void {
        if (self.name) |*s| s.deinit();
        if (self.snapshot) |*d| d.deinit();
        if (w.wl_proxy_get_version(self.proxy) >= 3) w.release(self.proxy, 0) else w.wl_proxy_destroy(self.proxy);
    }
};
pub const Radii = geo.Corners(geo.Pixels);
fn corner(radius: i32, row: i32) i32 {
    if (row >= radius) return 0;
    const r: f64 = @floatFromInt(radius);
    const y = r - (@as(f64, @floatFromInt(row)) + 0.5);
    return @intFromFloat(@ceil(r - @sqrt(r * r - y * y) - 0.5));
}
pub fn roundedRect(area: Rect, radii: Radii, sink: anytype) void {
    if (area.width <= 0 or area.height <= 0) return;
    const limit = @divTrunc(@min(area.width, area.height), 2);
    var heights: [2]i32 = undefined;
    for ([_]geo.Pixels{ radii.top_left, radii.bottom_left }, [_]geo.Pixels{ radii.top_right, radii.bottom_right }, 0..) |l, r, k| {
        const left = std.math.clamp(l.toI32(), 0, limit);
        const right = std.math.clamp(r.toI32(), 0, limit);
        heights[k] = @max(left, right);
        var row: i32 = 0;
        while (row < heights[k]) : (row += 1) {
            const offset = corner(left, row);
            const width = area.width - offset - corner(right, row);
            if (width > 0) sink.add(.{ .x = area.x +| offset, .y = area.y +| (if (k == 0) row else area.height - row - 1), .width = width, .height = 1 });
        }
    }
    const height = area.height - heights[0] - heights[1];
    if (height > 0) sink.add(.{ .x = area.x, .y = area.y +| heights[0], .width = area.width, .height = height });
}
pub fn argb8888(a: Allocator, icon: t.WindowIcon) ![]u8 {
    if (!icon.isSquare()) return error.NonSquareIcon;
    const raw = icon.pixels.asRef();
    if (raw.len > std.math.maxInt(i32)) return error.IconTooLarge;
    const out = try a.dupe(u8, raw);
    var i: usize = 0;
    while (i < out.len) : (i += 4) for (out[i..][0..3]) |*channel| {
        channel.* = @intCast((@as(u16, channel.*) * out[i + 3] + 127) / 255);
    };
    return out;
}
const test_utils = std.testing;
test "Wayland serials use press arrival order across wrap, including zero" {
    var s: Serials = .{};
    s.update(.mouse_enter, 40, null);
    try test_utils.expect(s.selection == null);
    s.update(.mouse_press, 0xfffffff0, null);
    s.update(.key_press, 0, null);
    s.update(.input_method, 200, null);
    s.update(.data_device, 555, null);
    try test_utils.expectEqual(0, s.selection.?);
    try test_utils.expectEqual(0xfffffff0, s.get(.mouse_press));
}
test "Wayland frame retry distinguishes initial mapping, occlusion and throttling" {
    var f: Frames = .{};
    f.schedule();
    try test_utils.expectEqual(.unconfigured, f.state);
    f.state = .ticking;
    f.drawn(false, false);
    try test_utils.expect(!f.complete(.zero) and f.state == .retry and f.required);
    try test_utils.expectEqual(16667000, f.retry_at.nanoseconds);
    f.drawn(true, false);
    try test_utils.expect(!f.complete(.zero) and f.state == .awaiting and !f.required);
    f.drawn(false, false);
    try test_utils.expect(f.complete(.zero) and f.state == .awaiting);
    f.state = .ticking;
    try test_utils.expect(!f.complete(.zero) and f.state == .retry);
    f.required = false;
    f.state = .ticking;
    f.schedule();
    try test_utils.expect(!f.complete(.zero) and f.state == .retry);
}
test "Wayland display names use DNS UUID v5 and millihertz refresh" {
    var display: WaylandDisplay = .{ .display_id = .init(45) };
    const d = p.PlatformDisplay.init(&display);
    try test_utils.expectError(error.UnnamedWaylandDisplay, d.uuid());
    display.name = .newStatic("www.example.com");
    try test_utils.expectEqualSlices(u8, &.{ 0x2e, 0xd6, 0x65, 0x7d, 0xe9, 0x27, 0x56, 0x8b, 0x95, 0xe1, 0x26, 0x65, 0xa8, 0xae, 0xa6, 0xa2 }, &(try d.uuid()));
    for ([_]i32{ 60000, 59940, 143998 }, [_]i64{ 16666, 16683, 6944 }) |rate, value| try test_utils.expectEqual(value, refreshIntervalFromMillihertz(rate).?.toMicroseconds());
    try test_utils.expect(refreshIntervalFromMillihertz(-1) == null and refreshIntervalFromMillihertz(0) == null);
}
test "Wayland icon is square and premultiplied with nearest rounding" {
    const a = test_utils.allocator;
    var icon = try t.WindowIcon.init(a, .init(.init(2), .init(2)), &.{ 10, 20, 30, 255, 200, 100, 1, 128, 255, 255, 255, 0, 255, 255, 255, 1 });
    defer icon.deinit();
    const pixels = try argb8888(a, icon);
    defer a.free(pixels);
    try test_utils.expectEqualSlices(u8, &.{ 10, 20, 30, 255, 100, 50, 1, 128, 0, 0, 0, 0, 1, 1, 1, 1 }, pixels);
    icon.size.width = .init(1);
    try test_utils.expectError(error.NonSquareIcon, argb8888(a, icon));
}
test "Wayland configure state, layer axes and exclusive edges" {
    const flags = [_]u32{ 1, 9, 55 };
    const full = Configure.toplevel(92, 50, std.mem.asBytes(&flags));
    try test_utils.expect(full.maximized and full.visibility == .hidden and full.tiling.bottom);
    const restore = p.Size.init(px(1280), px(860));
    try test_utils.expect(Configure.toplevel(0, 5, &.{}).windowedSize(10, restore).?.eql(restore));
    try test_utils.expect(Configure.toplevel(3042, 1670, &.{}).windowedSize(10, restore).?.eql(.init(px(3062), px(1690))));
    try test_utils.expectEqual(34, layerAxis(34, 90, px(43)).value);
    try test_utils.expectEqual(90, layerAxis(0, 90, px(43)).value);
    try test_utils.expectEqual(43, layerAxis(0, 0, px(43)).value);
    try test_utils.expect(validEdge(.{ .top = true, .left = true }, .{ .left = true }));
    try test_utils.expect(!validEdge(.all(), .{ .left = true, .right = true }));
}
test "Wayland popup clipping and tiling inverse over random rectangles" {
    var prng = std.Random.DefaultPrng.init(0xdf55b2);
    const random = prng.random();
    for (0..2000) |_| {
        const sz = p.Size.init(px(@as(f32, @floatFromInt(random.int(u8))) + 1), px(@as(f32, @floatFromInt(random.int(u8))) + 1));
        const rect = p.Bounds.init(.init(px(@as(f32, @floatFromInt(random.int(i16)))), px(@as(f32, @floatFromInt(random.int(i16))))), sz);
        const result = anchorRect(rect, .{ .origin = .init(px(10), px(8)), .size = sz });
        try test_utils.expect(result.x >= 0 and result.y >= 0 and result.width > 0 and result.height > 0 and result.x + result.width <= sz.width.toI32() and result.y + result.height <= sz.height.toI32());
        const c: Configure = .{ .size = sz, .tiling = .{ .left = random.boolean(), .right = random.boolean(), .top = random.boolean(), .bottom = random.boolean() } };
        try test_utils.expect(insetByTiling(c.windowedSize(5, null).?, 5, c.tiling).size.eql(sz));
    }
}

test "Wayland blur masks clamp corner radii and preserve asymmetric rows" {
    const Sink = struct {
        rows: [16]Rect = undefined,
        count: usize = 0,
        pub fn add(self: *@This(), r: Rect) void {
            self.rows[self.count] = r;
            self.count += 1;
        }
    };
    const area: Rect = .{ .x = 10, .y = 20, .width = 8, .height = 8 };
    var square: Sink = .{};
    roundedRect(area, .all(px(-1)), &square);
    try test_utils.expectEqual(1, square.count);
    try test_utils.expectEqual(area, square.rows[0]);
    var sink: Sink = .{};
    roundedRect(area, .{ .top_left = px(4), .bottom_right = px(100) }, &sink);
    try test_utils.expectEqual(8, sink.count);
    for ([_]i32{ 12, 11, 10, 10, 10, 10, 10, 10 }, [_]i32{ 20, 21, 22, 23, 27, 26, 25, 24 }, [_]i32{ 6, 7, 8, 8, 6, 7, 8, 8 }, 0..) |x, y, width, i| {
        try test_utils.expectEqual(Rect{ .x = x, .y = y, .width = width, .height = 1 }, sink.rows[i]);
    }
    roundedRect(.{ .x = 0, .y = 0, .width = 0, .height = 100 }, .all(px(30)), &sink);
    try test_utils.expectEqual(8, sink.count);
}
test "Wayland ignores trailing and unknown state bytes, parses capabilities independently" {
    const states = [_]u32{ 3, 5, 8, 0xffff, 9 };
    const c = Configure.toplevel(1024, 768, std.mem.asBytes(&states)[0..19]);
    try test_utils.expect(c.resizing and c.tiling.left and c.tiling.bottom and c.visibility == .visible);
    const caps = [_]u32{ 1, 3, 55 };
    const parsed = controls(std.mem.asBytes(&caps));
    try test_utils.expect(parsed.window_menu and parsed.fullscreen and !parsed.minimize and !parsed.maximize);
}
test "Wayland display snapshots retain output names and scale independently" {
    const a = test_utils.allocator;
    var out: Output = .{ .global = 10, .id = .init(9), .proxy = undefined, .x = -120, .width = 1440, .height = 900, .scale = 2, .name = try .init(a, "DP-3") };
    var snapshot = try out.display(a, 1.5);
    defer snapshot.deinit();
    const id = try snapshot.uuid();
    out.name.?.deinit();
    out.name = null;
    out.width = 0;
    try test_utils.expectEqual(id, try snapshot.uuid());
    try test_utils.expectEqual(-80, snapshot.bounds().origin.x.value);
    try test_utils.expectEqual(960, snapshot.bounds().size.width.value);
}
