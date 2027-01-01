//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/display.rs.
const std = @import("std");
const g = @import("../geometry.zig");
const p = @import("../platform.zig");
const t = p.types;
const w = @import("abi.zig");
const Allocator = std.mem.Allocator;
const DeviceBounds = g.Bounds(g.DevicePixels);

pub const MonitorInfo = extern struct {
    size: u32 = @sizeOf(MonitorInfo),
    monitor: w.Rect,
    work: w.Rect,
    flags: u32 = 0,
    device: [32]u16 = @splat(0),
};

// DEVMODEW contains two unions preceding and following these three fields.
const Mode = extern struct {
    prefix: [68]u8 = @splat(0),
    size: u16 = @sizeOf(Mode),
    attributes: [114]u8 = @splat(0),
    frequency: u32 = 0,
    tail: [32]u8 = @splat(0),
};
extern "user32" fn MonitorFromPoint(w.Point, u32) callconv(.winapi) usize;
extern "user32" fn MonitorFromRect(*const w.Rect, u32) callconv(.winapi) usize;
extern "user32" fn GetMonitorInfoW(usize, *MonitorInfo) callconv(.winapi) i32;
extern "user32" fn EnumDisplaySettingsW([*]const u16, u32, *Mode) callconv(.winapi) i32;
extern "user32" fn EnumDisplayMonitors(usize, ?*const w.Rect, *const fn (usize, usize, *w.Rect, *Enumeration) callconv(.winapi) i32, *Enumeration) callconv(.winapi) i32;
extern "shcore" fn GetDpiForMonitor(usize, u32, *u32, *u32) callconv(.winapi) i32;

pub fn getMonitorInfo(handle: usize) !MonitorInfo {
    var info: MonitorInfo = .{ .monitor = undefined, .work = undefined };
    if (GetMonitorInfoW(handle, &info) == 0) return error.GetMonitorInfoFailed;
    return info;
}

pub fn getScaleFactorForMonitor(handle: usize) !f32 {
    var x: u32 = 0;
    var y: u32 = 0;
    if (GetDpiForMonitor(handle, 0, &x, &y) < 0 or x == 0 or x != y) return error.InvalidMonitorDpi;
    return @as(f32, @floatFromInt(x)) / 96;
}

/// GPUI hashes all 32 UTF-16 code units, including trailing zeroes, in network order.
pub fn generateUuid(device: []const u16) [16]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(&.{ 0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0, 0xc0, 0x4f, 0xd4, 0x30, 0xc8 });
    for (device) |unit| sha.update(&.{ @truncate(unit >> 8), @truncate(unit) });
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    digest[6] = 0x50 | (digest[6] & 15);
    digest[8] = 0x80 | (digest[8] & 63);
    return digest[0..16].*;
}

fn physical(rect: w.Rect) DeviceBounds {
    const dp = g.DevicePixels.init;
    return .init(g.point(dp(rect.left), dp(rect.top)), g.size(dp(rect.right -| rect.left), dp(rect.bottom -| rect.top)));
}

fn interval(hz: u32) ?std.Io.Duration {
    return if (hz <= 1) null else t.refreshIntervalFromHz(@floatFromInt(hz));
}

/// The current mode can change without the monitor identity changing.
pub fn refreshIntervalForMonitor(handle: usize) ?std.Io.Duration {
    const info = getMonitorInfo(handle) catch return null;
    var mode: Mode = .{};
    if (EnumDisplaySettingsW(&info.device, 0xffffffff, &mode) == 0) return null;
    return interval(mode.frequency);
}

/// A monitor snapshot. Geometry and UUID stay stable across display changes.
/// Refresh interval looks up the current mode and may find a detached monitor.
pub const WindowsDisplay = struct {
    handle: usize,
    scale_factor: f32,
    frame: p.Bounds,
    work: p.Bounds,
    physical_bounds: DeviceBounds,
    device_uuid: [16]u8,

    pub fn init(display_id: t.DisplayId) !WindowsDisplay {
        const handle = std.math.cast(usize, display_id.toU64()) orelse return error.InvalidMonitor;
        return fromInfo(handle, try getMonitorInfo(handle), try getScaleFactorForMonitor(handle));
    }

    pub fn fromInfo(handle: usize, info: MonitorInfo, scale: f32) WindowsDisplay {
        const device = physical(info.monitor);
        return .{
            .handle = handle,
            .scale_factor = scale,
            .frame = device.toPixels(scale),
            .work = physical(info.work).toPixels(scale),
            .physical_bounds = device,
            .device_uuid = generateUuid(&info.device),
        };
    }
    pub fn primaryMonitor() ?WindowsDisplay {
        const handle = MonitorFromPoint(.{ .x = 0, .y = 0 }, 1);
        if (handle == 0) return null;
        return init(displayIdForMonitor(handle)) catch null;
    }

    pub fn displayIdForMonitor(handle: usize) t.DisplayId {
        return .init(handle);
    }
    pub fn id(self: WindowsDisplay) t.DisplayId {
        return displayIdForMonitor(self.handle);
    }
    pub fn scaleFactor(self: WindowsDisplay) f32 {
        return self.scale_factor;
    }
    pub fn dpi(self: WindowsDisplay) u32 {
        return @intFromFloat(@round(self.scale_factor * 96));
    }
    pub fn uuid(self: WindowsDisplay) ![16]u8 {
        return self.device_uuid;
    }
    pub fn bounds(self: WindowsDisplay) p.Bounds {
        return self.frame;
    }
    pub fn visibleBounds(self: WindowsDisplay) p.Bounds {
        return self.work;
    }
    pub fn physicalBounds(self: WindowsDisplay) DeviceBounds {
        return self.physical_bounds;
    }
    pub fn checkGivenBounds(self: WindowsDisplay, frame: p.Bounds) bool {
        const device = frame.toDevicePixels(self.scale_factor);
        const rect: w.Rect = .{ .left = device.left().value, .top = device.top().value, .right = device.left().value +| device.size.width.value, .bottom = device.top().value +| device.size.height.value };
        return self.handle != 0 and MonitorFromRect(&rect, 0) == self.handle;
    }
    pub fn refreshInterval(self: WindowsDisplay) ?std.Io.Duration {
        return refreshIntervalForMonitor(self.handle);
    }

    /// Own the returned slice and each adapter. Skip detached monitors.
    pub fn displays(a: Allocator) ![]p.PlatformDisplay {
        const handles = try availableMonitors(a);
        defer a.free(handles);
        var list: std.ArrayList(p.PlatformDisplay) = .empty;
        errdefer {
            for (list.items) |*item| item.deinit();
            list.deinit(a);
        }
        try list.ensureTotalCapacity(a, handles.len);
        for (handles) |handle| {
            const display = init(displayIdForMonitor(handle)) catch continue;
            list.appendAssumeCapacity(try .initOwned(a, display));
        }
        return list.toOwnedSlice(a);
    }
};

const Enumeration = struct {
    allocator: Allocator,
    monitors: std.ArrayList(usize) = .empty,
    failed: bool = false,

    fn collect(handle: usize, _: usize, _: *w.Rect, self: *Enumeration) callconv(.winapi) i32 {
        self.monitors.append(self.allocator, handle) catch {
            self.failed = true;
            return 0;
        };
        return 1;
    }
};
/// The caller owns the returned array of borrowed HMONITOR values.
pub fn availableMonitors(a: Allocator) ![]usize {
    var state: Enumeration = .{ .allocator = a };
    errdefer state.monitors.deinit(a);
    const result = EnumDisplayMonitors(0, null, Enumeration.collect, &state);
    if (state.failed) return error.OutOfMemory;
    if (result == 0 and state.monitors.items.len == 0) return error.EnumMonitorsFailed;
    return state.monitors.toOwnedSlice(a);
}

test "windows.display UUID v5 includes padding and big endian code units" {
    var name: [32]u16 = @splat(0);
    const device = w.wide("\\\\.\\DISPLAY1");
    @memcpy(name[0..device.len], device);
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 0x69, 0x20, 0x35, 0x3a, 0x04, 0x52, 0xf3, 0xa2, 0xbf, 0x11, 0x33, 0x15, 0x5a, 0xe8, 0x28 }, &generateUuid(&name));
}

test "windows.display mixed DPI, negative origin, work area and mode frequency" {
    try std.testing.expectEqual(220, @sizeOf(Mode));
    try std.testing.expectEqual(68, @offsetOf(Mode, "size"));
    try std.testing.expectEqual(184, @offsetOf(Mode, "frequency"));
    try std.testing.expectEqual(104, @sizeOf(MonitorInfo));
    const display = WindowsDisplay.fromInfo(17, .{
        .monitor = .{ .left = -1920, .top = -150, .right = 0, .bottom = 930 },
        .work = .{ .left = -1920, .top = -120, .right = -60, .bottom = 930 },
    }, 1.5);
    try std.testing.expectEqual(144, display.dpi());
    try std.testing.expectEqual(-1280, display.bounds().left().value);
    try std.testing.expectEqual(-80, display.visibleBounds().top().value);
    try std.testing.expectEqual(1240, display.visibleBounds().size.width.value);
    try std.testing.expectEqual(1080, display.physicalBounds().size.height.value);
    try std.testing.expectEqual(17, display.id().toU64());
    try std.testing.expect(interval(0) == null and interval(1) == null);
    try std.testing.expectEqual(16666667, interval(60).?.nanoseconds);
}
