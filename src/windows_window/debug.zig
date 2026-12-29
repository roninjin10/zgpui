//! Native and cached diagnostics. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_windows/src/window.rs (8033604e).
const std = @import("std");
const w = @import("win32.zig");
const geo = @import("geometry.zig");
const Window = @import("../windows_window.zig").Window;
const Size = struct { width: i32, height: i32 };
const Frame = struct { origin: w.Point, size: Size };
fn size(r: w.Rect) Size {
    return .{ .width = r.width(), .height = r.height() };
}
fn frame(r: w.Rect) Frame {
    return .{ .origin = .{ .x = r.left, .y = r.top }, .size = size(r) };
}
const Placement = struct { show_cmd: u32, flags: u32, normal_position: Frame };
const Native = struct {
    frame: ?Frame,
    client_size: ?Size,
    dpi: ?u32,
    scale_factor: ?f32,
    monitor_matches_cache: ?bool,
    monitor_bounds: ?Frame,
    active: bool,
    visible: bool,
    minimized: bool,
    maximized: bool,
    cloaked: ?bool,
    placement: ?Placement,
    fn read(win: *Window) Native {
        const h = win.hwnd;
        const dpi = w.GetDpiForWindow(h);
        var client: w.Rect = .{};
        const monitor = w.MonitorFromWindow(h, 0);
        var info: w.MonitorInfo = .{};
        var cloak: u32 = 0;
        return .{
            .frame = if (geo.measure(win)) |r| frame(r) else null,
            .client_size = if (w.GetClientRect(h, &client) != 0) size(client) else null,
            .dpi = if (dpi != 0) dpi else null,
            .scale_factor = if (dpi != 0) @as(f32, @floatFromInt(dpi)) / 96 else null,
            .monitor_matches_cache = if (monitor) |m| m == win.monitor.handle else null,
            .monitor_bounds = if (monitor != null and w.GetMonitorInfoW(monitor.?, &info) != 0) frame(info.bounds) else null,
            .active = w.GetActiveWindow() == h,
            .visible = w.IsWindowVisible(h) != 0,
            .minimized = w.IsIconic(h) != 0,
            .maximized = w.IsZoomed(h) != 0,
            .cloaked = if (w.DwmGetWindowAttribute(h, 14, &cloak, 4) >= 0) cloak != 0 else null,
            .placement = if (geo.placement(h)) |v| .{ .show_cmd = v.show, .flags = v.flags, .normal_position = frame(v.normal) } else null,
        };
    }
};
/// The returned value borrows window storage until the next debug snapshot.
pub fn snapshot(win: *Window) !std.json.Value {
    _ = win.debug_arena.reset(.retain_capacity);
    const a = win.debug_arena.allocator();
    const Restore = struct { mode: []const u8, frame: Frame, capture_scale: f32 };
    const restore: ?Restore = if (win.restore) |r| .{ .mode = if (win.fullscreen()) "fullscreen" else "maximized", .frame = frame(r.frame.rect), .capture_scale = r.frame.scale } else null;
    const visibility: ?[]const u8 = if (win.last_visibility) |v| if (v == .visible) "Visible" else "Hidden" else null;
    const native: ?Native = if (win.destroyed) null else .read(win);
    const bytes = try std.json.Stringify.valueAlloc(a, .{
        .destroyed = win.destroyed,
        .geometry_units = "device_pixels",
        .native = native,
        .cached = .{
            .frame = frame(win.frame),
            .client_size = size(win.client),
            .scale_factor = win.scale,
            .monitor_bounds = frame(win.monitor.info.bounds),
            .restore = restore,
            .last_visibility = visibility,
            .frame_requested = win.frames.requested.load(.monotonic),
            .force_render_pending = win.force,
        },
    }, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}
