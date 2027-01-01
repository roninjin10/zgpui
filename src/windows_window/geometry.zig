//! Zig rewrite under Apache-2.0 of placement, DWM and frame logic in
//! crates/gpui_platform_windows/src/window.rs and window/events.rs (8033604e).
const std = @import("std");
const w = @import("win32.zig");
const p = @import("../platform.zig");
const t = p.types;
const H = w.Handle;
const Rect = w.Rect;
const Bg = t.WindowBackgroundAppearance;
pub const frame_style = 0x00cf0000;
pub const windowed_style = frame_style | 0x80000000;
pub const Styles = struct {
    normal: u32,
    extended: u32,
    pub fn init(params: t.WindowParams, owned: bool, composition: bool) Styles {
        var normal: u32 = 0x04c00000; // WS_CLIPSIBLINGS | WS_CAPTION
        var extended: u32 = 0x100;
        if (params.kind == .pop_up) {
            extended |= 0x88;
        } else {
            normal |= 0x80000;
            if (params.is_resizable) normal |= 0x50000;
            if (params.is_minimizable) normal |= 0x20000;
            if (params.kind == .dialog) {
                normal |= 0x80000000;
                extended |= 1;
            } else if (owned) normal |= 0x80000000 else extended |= 0x40000;
        }
        if (composition) extended |= 0x200000;
        return .{ .normal = normal, .extended = extended };
    }
};
pub fn style(hwnd: H) u32 {
    return @bitCast(w.GetWindowLongW(hwnd, -16));
}
pub const Border = struct {
    left: i32 = 0,
    right: i32 = 0,
    top: i32 = 0,
    bottom: i32 = 0,
    caption: i32 = 0,
    pub fn init(styles: Styles, dpi: u32, hidden: bool) !Border {
        var rect: Rect = .{};
        if (w.AdjustWindowRectExForDpi(&rect, styles.normal, 0, styles.extended, dpi) == 0) return error.InvalidFrame;
        return .{ .left = -rect.left, .right = rect.right, .top = if (hidden) 0 else -rect.top, .bottom = rect.bottom, .caption = -rect.top };
    }
    pub fn update(self: *Border, hwnd: H, dpi: u32, hidden: bool) void {
        const ex: u32 = @bitCast(w.GetWindowLongW(hwnd, -20));
        self.* = init(.{ .normal = style(hwnd), .extended = ex }, dpi, hidden) catch return;
        if (hidden and ex & 0x80 == 0) self.top = thickness(hwnd) orelse 0;
    }
    /// Only the invisible sides extend beyond a requested DWM frame.
    fn adjust(b: Border, r: Rect, visible: i32, sign: i32) Rect {
        return .{ .left = r.left -| (b.left - visible) * sign, .top = r.top, .right = r.right +| (b.right - visible) * sign, .bottom = r.bottom +| (b.bottom - visible) * sign };
    }
    pub fn windowRect(b: Border, r: Rect, visible: i32) Rect {
        return b.adjust(r, visible, 1);
    }
    pub fn frame(b: Border, r: Rect, visible: i32) Rect {
        return b.adjust(r, visible, -1);
    }
};
pub fn thickness(h: H) ?i32 {
    var v: i32 = 0;
    return if (w.DwmGetWindowAttribute(h, 37, &v, 4) >= 0) v else null;
}
pub fn notifyFrame(h: H) void {
    _ = w.SetWindowPos(h, null, 0, 0, 0, 0, 0x737);
}
pub fn setRect(h: H, r: Rect, flags: u32) !void {
    if (w.SetWindowPos(h, null, r.left, r.top, r.width(), r.height(), 0x14 | flags) == 0) return error.PlacementFailed;
}
pub fn placement(h: H) ?w.Placement {
    var value: w.Placement = .{};
    return if (w.GetWindowPlacement(h, &value) != 0) value else null;
}
pub fn scaleFor(h: H) ?f32 {
    var x: u32 = 0;
    var y: u32 = 0;
    if (w.GetDpiForMonitor(h, 0, &x, &y) < 0 or x == 0 or x != y) return null;
    return @as(f32, @floatFromInt(x)) / 96;
}
pub const Monitor = struct {
    handle: H,
    info: w.MonitorInfo,
    scale: f32,
    pub fn fromHandle(h: H) ?Monitor {
        var info: w.MonitorInfo = .{};
        if (w.GetMonitorInfoW(h, &info) == 0) return null;
        return .{ .handle = h, .info = info, .scale = scaleFor(h) orelse return null };
    }
    pub fn fromId(display_id: t.DisplayId) ?Monitor {
        const n = std.math.cast(usize, display_id.toU64()) orelse return null;
        return if (n != 0) fromHandle(@ptrFromInt(n)) else null;
    }
    pub fn target(display_id: ?t.DisplayId) !Monitor {
        if (display_id) |value| if (fromId(value)) |monitor| return monitor;
        return fromHandle(w.MonitorFromPoint(.{}, 1) orelse return error.MissingMonitor) orelse error.MissingMonitor;
    }
    pub fn id(self: Monitor) t.DisplayId {
        return .init(@intFromPtr(self.handle));
    }
    pub fn bounds(self: Monitor) p.Bounds {
        return self.info.bounds.logical(self.scale);
    }
    pub fn visibleBounds(self: Monitor) p.Bounds {
        return self.info.work.logical(self.scale);
    }
    pub fn uuid(self: Monitor) ![16]u8 {
        const Extended = extern struct { info: w.MonitorInfo = .{ .size = @sizeOf(@This()) }, device: [32]u16 = @splat(0) };
        var info: Extended = .{};
        if (w.GetMonitorInfoW(self.handle, &info.info) == 0) return error.MissingMonitor;
        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(&.{ 0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0, 0xc0, 0x4f, 0xd4, 0x30, 0xc8 });
        for (info.device) |unit| sha.update(&.{ @truncate(unit >> 8), @truncate(unit) });
        var digest: [20]u8 = undefined;
        sha.final(&digest);
        digest[6] = 0x50 | (digest[6] & 15);
        digest[8] = 0x80 | (digest[8] & 63);
        return digest[0..16].*;
    }
    pub fn refreshInterval(self: Monitor) ?std.Io.Duration {
        return intervalForHandle(self.handle);
    }
    pub fn intervalForHandle(handle: w.Handle) ?std.Io.Duration {
        const Extended = extern struct { info: w.MonitorInfo = .{ .size = @sizeOf(@This()) }, device: [32]u16 = @splat(0) };
        var info: Extended = .{};
        if (w.GetMonitorInfoW(handle, &info.info) == 0) return null;
        // DEVMODEW includes the two 32-WCHAR names, dmSize at 68 and dmDisplayFrequency at 184.
        var mode: [220]u8 align(4) = @splat(0);
        std.mem.writeInt(u16, mode[68..70], mode.len, .little);
        if (EnumDisplaySettingsW(&info.device, 0xffffffff, &mode) == 0) return null;
        const hz = std.mem.readInt(u32, mode[184..188], .little);
        return if (hz > 1) t.refreshIntervalFromHz(@floatFromInt(hz)) else null;
    }
    extern "user32" fn EnumDisplaySettingsW([*]const u16, u32, *[220]u8) callconv(w.cc) i32;
    pub fn workspace(self: Monitor, r: Rect, tool: bool, to_screen: bool) Rect {
        if (tool) return r;
        const sign: i32 = if (to_screen) 1 else -1;
        return r.offset((self.info.work.left - self.info.bounds.left) * sign, (self.info.work.top - self.info.bounds.top) * sign);
    }
    fn accepts(self: Monitor, b: p.Bounds) bool {
        return w.MonitorFromRect(&Rect.fromBounds(b, self.scale), 0) == self.handle;
    }
};
pub const RestoreFrame = struct {
    rect: Rect,
    monitor: H,
    scale: f32,
    pub fn init(r: Rect, m: Monitor) RestoreFrame {
        return .{ .rect = r, .monitor = m.handle, .scale = m.scale };
    }
    pub fn currentScale(self: RestoreFrame) f32 {
        return scaleFor(self.monitor) orelse self.scale;
    }
    pub fn logical(self: RestoreFrame) p.Bounds {
        return self.rect.logical(self.currentScale());
    }
};
pub const Restore = struct { frame: RestoreFrame, fullscreen_style: ?u32 = null };
pub const Initial = struct {
    monitor: Monitor,
    frame: Rect,
    fn find(h: H, _: ?H, _: *Rect, lp: isize) callconv(w.cc) i32 {
        const ctx = w.ptr(Search, lp);
        const m = Monitor.fromHandle(h) orelse return 1;
        if (!m.accepts(ctx.requested)) return 1;
        ctx.found = m;
        return 0;
    }
    const Search = struct { requested: p.Bounds, found: ?Monitor = null };
    pub fn resolve(target: Monitor, b: t.WindowBounds) Initial {
        const requested = b.getBounds();
        if (target.accepts(requested)) return .{ .monitor = target, .frame = .fromBounds(requested, target.scale) };
        if (b != .windowed) {
            var search: Search = .{ .requested = requested };
            _ = w.EnumDisplayMonitors(null, null, find, w.address(&search));
            if (search.found) |m| return .{ .monitor = m, .frame = .fromBounds(requested, m.scale) };
        }
        const screen = target.bounds();
        const fallback = p.Bounds.centeredAt(screen.center(), t.DEFAULT_WINDOW_SIZE.min(screen.size));
        return .{ .monitor = target, .frame = .fromBounds(fallback, target.scale) };
    }
};
const NormalSearch = struct {
    current: H,
    tool: bool,
    normal: Rect,
    result: ?RestoreFrame = null,
    fn find(h: H, _: ?H, _: *Rect, lp: isize) callconv(w.cc) i32 {
        const self = w.ptr(NormalSearch, lp);
        const m = Monitor.fromHandle(h) orelse return 1;
        const screen = m.workspace(self.normal, self.tool, true);
        if (w.MonitorFromRect(&screen, 2) == h) {
            self.result = .init(screen, m);
            if (h == self.current) return 0;
        }
        return 1;
    }
};
pub fn normalPlacement(win: anytype) ?RestoreFrame {
    var search: NormalSearch = .{ .current = win.monitor.handle, .tool = win.popup, .normal = (placement(win.hwnd) orelse return null).normal };
    _ = w.EnumDisplayMonitors(null, null, NormalSearch.find, w.address(&search));
    var frame = search.result orelse return null;
    if (frame.scale != win.scale) return null;
    frame.rect = win.border.frame(frame.rect, thickness(win.hwnd) orelse 1);
    return frame;
}
pub fn measure(win: anytype) ?Rect {
    var rect: Rect = .{};
    if (w.IsWindowVisible(win.hwnd) != 0 and w.DwmGetWindowAttribute(win.hwnd, 9, &rect, @sizeOf(Rect)) >= 0) return rect;
    if (w.GetWindowRect(win.hwnd, &rect) == 0) return null;
    if (win.fullscreen()) return rect;
    if (win.maximized()) return rect.dilate(-win.border.left);
    return win.border.frame(rect, thickness(win.hwnd) orelse 1);
}
pub fn nonRude(h: H, value: bool) void {
    const name = w.wide("NonRudeHWND");
    if (value) {
        _ = w.SetPropW(h, name, @ptrFromInt(1));
    } else {
        _ = w.RemovePropW(h, name);
    }
}
pub fn darkMode(h: H, build: u32, appearance: t.WindowAppearance) void {
    if (build < 17763) return;
    const dark: i32 = @intFromBool(appearance == .dark or appearance == .vibrant_dark);
    _ = w.DwmSetWindowAttribute(h, if (build < 18985) 19 else 20, &dark, 4);
}
pub fn backdrop(prev: Bg, next: Bg) ?u32 {
    return switch (next) {
        .mica_backdrop => 2,
        .mica_alt_backdrop => 4,
        else => if (prev == .mica_backdrop or prev == .mica_alt_backdrop) 1 else null,
    };
}
pub fn background(h: H, build: u32, current: *Bg, next: Bg) !void {
    if (build >= 22621) if (backdrop(current.*, next)) |kind| {
        if (w.DwmSetWindowAttribute(h, 38, &kind, 4) < 0) return error.BackdropFailed;
    };
    current.* = if (build < 22621 and (next == .mica_backdrop or next == .mica_alt_backdrop)) .@"opaque" else next;
    if (build < 17763) return;
    const state: u32 = switch (current.*) {
        .@"opaque" => 0,
        .transparent => 2,
        .blurred => 4,
        else => return,
    };
    const Policy = extern struct { state: u32, flags: u32, color: u32, animation: u32 = 0 };
    const Data = extern struct { attribute: u32 = 0x13, policy: *const Policy, size: usize = @sizeOf(Policy) };
    const module = w.GetModuleHandleW(w.wide("user32.dll")) orelse return;
    const set: *const fn (H, *Data) callconv(w.cc) i32 = @ptrCast(@alignCast(w.GetProcAddress(module, "SetWindowCompositionAttribute") orelse return));
    const policy: Policy = .{ .state = state, .flags = if (state == 4) 0 else 2, .color = if (state == 4) 0x01000000 else 0 };
    var data: Data = .{ .policy = &policy };
    _ = set(h, &data);
}
extern "ntdll" fn RtlGetVersion(*[71]u32) callconv(w.cc) i32;
pub fn buildNumber() u32 {
    var v: [71]u32 = @splat(0);
    v[0] = 284;
    return if (RtlGetVersion(&v) == 0) v[3] else 0;
}
test "frame conversion preserves visible top and asymmetric resize borders on multiple desktops" {
    var random = std.Random.DefaultPrng.init(0xb041d3);
    const r = random.random();
    for (0..3000) |_| {
        const b = Border{ .left = r.int(u6), .right = r.int(u6), .top = r.int(u6), .bottom = r.int(u6) };
        const frame = Rect{ .left = r.int(i16), .top = r.int(i16), .right = r.int(u16), .bottom = r.int(u16) };
        const visible = r.int(u3);
        const outer = b.windowRect(frame, visible);
        try std.testing.expectEqual(frame.top, outer.top);
        try std.testing.expectEqual(frame, b.frame(outer, visible));
    }
}
test "workspace offset excludes tool windows and Mica resets once" {
    var byte: u8 = 0;
    const monitor: Monitor = .{ .handle = &byte, .scale = 1.5, .info = .{ .bounds = .{ .left = -1500, .top = -900 }, .work = .{ .left = -1460, .top = -876 } } };
    const rect: Rect = .{ .left = -1390, .top = -810, .right = -100, .bottom = -10 };
    const work = monitor.workspace(rect, false, false);
    try std.testing.expectEqual(-1430, work.left);
    try std.testing.expectEqual(rect, monitor.workspace(work, false, true));
    try std.testing.expectEqual(rect, monitor.workspace(rect, true, true));
    try std.testing.expectEqual(@as(?u32, 1), backdrop(.mica_alt_backdrop, .transparent));
    try std.testing.expect(backdrop(.blurred, .@"opaque") == null);
    try std.testing.expectEqual(@as(?u32, 4), backdrop(.mica_backdrop, .mica_alt_backdrop));
}
