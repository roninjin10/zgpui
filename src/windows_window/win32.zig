//! Win32 ABI for the Zig rewrite of crates/gpui_platform_windows/src/window.rs
//! and window/* (Apache-2.0, zed-industries/gpui 8033604e).
const std = @import("std");
const g = @import("../geometry.zig");
const p = @import("../platform.zig");
pub const windows = @import("builtin").os.tag == .windows;
pub const cc: std.builtin.CallingConvention = if (windows) .winapi else .c;
pub const Handle = *anyopaque;
pub const Guid = std.os.windows.GUID;
pub const wide = std.unicode.utf8ToUtf16LeStringLiteral;
pub const no_interface: i32 = @bitCast(@as(u32, 0x80004002));
pub const pointer_error: i32 = @bitCast(@as(u32, 0x80004003));
pub const out_of_memory: i32 = @bitCast(@as(u32, 0x8007000e));
pub const unknown = Guid.parse("{00000000-0000-0000-c000-000000000046}");
pub fn is(id: *const Guid, value: Guid) bool {
    return std.meta.eql(id.*, value);
}
pub fn method(comptime F: type, obj: Handle, comptime index: usize) *const F {
    const table: *const [*]const *const anyopaque = @ptrCast(@alignCast(obj));
    return @ptrCast(@alignCast(table.*[index]));
}
pub fn release(obj: Handle) void {
    _ = method(fn (Handle) callconv(cc) u32, obj, 2)(obj);
}
pub fn check(hr: i32) !void {
    if (hr == out_of_memory) return error.OutOfMemory;
    if (hr < 0) return error.ComFailure;
}
pub fn com(class: Guid, iid: Guid) !Handle {
    var out: ?Handle = null;
    try check(CoCreateInstance(&class, null, 1, &iid, &out));
    return out orelse error.NoInterface;
}
pub fn coord(n: f32) i32 {
    if (std.math.isNan(n)) return 0;
    return @intFromFloat(std.math.clamp(@as(f64, n), std.math.minInt(i32), std.math.maxInt(i32)));
}
pub fn low(n: isize) u16 {
    return @truncate(@as(usize, @bitCast(n)));
}
pub const Point = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    pub fn unpack(lp: isize) Point {
        return .{ .x = @as(i16, @bitCast(low(lp))), .y = @as(i16, @bitCast(low(lp >> 16))) };
    }
    pub fn pack(pt: Point) isize {
        const raw = (@as(u32, @bitCast(pt.y)) << 16) | (@as(u32, @bitCast(pt.x)) & 65535);
        return @bitCast(@as(usize, raw));
    }
    pub fn logical(pt: Point, scale: f32) p.Point {
        return .init(g.px(@as(f32, @floatFromInt(pt.x)) / scale), g.px(@as(f32, @floatFromInt(pt.y)) / scale));
    }
    pub fn client(pt: Point, h: Handle) Point {
        var v = pt;
        _ = ScreenToClient(h, &v);
        return v;
    }
    pub fn cursor(h: Handle) Point {
        var pt: Point = .{};
        _ = GetCursorPos(&pt);
        return pt.client(h);
    }
};
pub const Rect = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
    pub fn width(r: Rect) i32 {
        return r.right -| r.left;
    }
    pub fn height(r: Rect) i32 {
        return r.bottom -| r.top;
    }
    pub fn fromBounds(b: p.Bounds, s: f32) Rect {
        const x = coord(@round(b.origin.x.asF32() * s));
        const y = coord(@round(b.origin.y.asF32() * s));
        return .{ .left = x, .top = y, .right = x +| coord(@round(b.size.width.asF32() * s)), .bottom = y +| coord(@round(b.size.height.asF32() * s)) };
    }
    pub fn logical(r: Rect, s: f32) p.Bounds {
        const pos: Point = .{ .x = r.left, .y = r.top };
        const size: Point = .{ .x = r.width(), .y = r.height() };
        const v = size.logical(s);
        return .init(pos.logical(s), .init(v.x, v.y));
    }
    pub fn offset(r: Rect, x: i32, y: i32) Rect {
        return .{ .left = r.left +| x, .right = r.right +| x, .top = r.top +| y, .bottom = r.bottom +| y };
    }
    pub fn dilate(r: Rect, d: i32) Rect {
        return .{ .left = r.left -| d, .right = r.right +| d, .top = r.top -| d, .bottom = r.bottom +| d };
    }
};
pub const WindowClass = extern struct {
    style: u32 = 3,
    proc: *const fn (Handle, u32, usize, isize) callconv(cc) isize,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: Handle,
    icon: ?Handle = null,
    cursor: ?Handle = null,
    background: ?Handle = null,
    menu: ?[*:0]const u16 = null,
    name: [*:0]const u16,
};
pub const Placement = extern struct { length: u32 = @sizeOf(Placement), flags: u32 = 0, show: u32 = 0, min: Point = .{}, max: Point = .{}, normal: Rect = .{} };
/// MONITORINFOEXW includes the device name in the same snapshot as the bounds.
pub const MonitorInfo = extern struct {
    size: u32 = @sizeOf(MonitorInfo),
    bounds: Rect = .{},
    work: Rect = .{},
    flags: u32 = 0,
    device: [32]u16 = @splat(0),
};
pub const MinMax = extern struct { reserved: Point, max_size: Point, max_position: Point, min_track: Point, max_track: Point };
pub const Flash = extern struct { size: u32 = @sizeOf(Flash), hwnd: Handle, flags: u32 = 3, count: u32 = 1, timeout: u32 = 0 };
pub const Track = extern struct { size: u32 = @sizeOf(Track), flags: u32, hwnd: Handle, time: u32 = 0xffffffff };
pub extern "ole32" fn CoCreateInstance(*const Guid, ?Handle, u32, *const Guid, *?Handle) callconv(cc) i32;
pub extern "ole32" fn OleInitialize(?Handle) callconv(cc) i32;
pub extern "ole32" fn OleUninitialize() callconv(cc) void;
pub extern "kernel32" fn GetModuleHandleExW(u32, [*:0]const u16, *?Handle) callconv(cc) i32;
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(cc) ?Handle;
pub extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(cc) ?*const anyopaque;
pub extern "kernel32" fn GetCurrentThreadId() callconv(cc) u32;
pub extern "kernel32" fn GetLastError() callconv(cc) u32;
pub extern "kernel32" fn GetTickCount64() callconv(cc) u64;
pub extern "gdi32" fn GetStockObject(i32) callconv(cc) ?Handle;
pub extern "user32" fn RegisterClassW(*const WindowClass) callconv(cc) u16;
pub extern "user32" fn GetClassInfoW(Handle, [*:0]const u16, *WindowClass) callconv(cc) i32;
pub extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, ?Handle, ?Handle, Handle, Handle) callconv(cc) ?Handle;
pub extern "user32" fn DefWindowProcW(Handle, u32, usize, isize) callconv(cc) isize;
pub extern "user32" fn GetWindowLongPtrW(Handle, i32) callconv(cc) isize;
pub extern "user32" fn SetWindowLongPtrW(Handle, i32, isize) callconv(cc) isize;
pub extern "user32" fn GetWindowLongW(Handle, i32) callconv(cc) i32;
pub extern "user32" fn SetWindowLongW(Handle, i32, i32) callconv(cc) i32;
pub extern "user32" fn GetWindowTextLengthW(Handle) callconv(cc) i32;
pub extern "user32" fn GetWindowTextW(Handle, [*]u16, i32) callconv(cc) i32;
pub extern "user32" fn SetWindowTextW(Handle, [*:0]const u16) callconv(cc) i32;
pub extern "user32" fn ShowWindow(Handle, i32) callconv(cc) i32;
pub extern "user32" fn ShowWindowAsync(Handle, i32) callconv(cc) i32;
pub extern "user32" fn DestroyWindow(Handle) callconv(cc) i32;
pub extern "user32" fn GetWindowRect(Handle, *Rect) callconv(cc) i32;
pub extern "user32" fn GetClientRect(Handle, *Rect) callconv(cc) i32;
pub extern "user32" fn SetWindowPos(Handle, ?Handle, i32, i32, i32, i32, u32) callconv(cc) i32;
pub extern "user32" fn GetWindowPlacement(Handle, *Placement) callconv(cc) i32;
pub extern "user32" fn SetWindowPlacement(Handle, *const Placement) callconv(cc) i32;
pub extern "user32" fn GetDpiForWindow(Handle) callconv(cc) u32;
pub extern "user32" fn AdjustWindowRectExForDpi(*Rect, u32, i32, u32, u32) callconv(cc) i32;
pub extern "user32" fn SetPropW(Handle, [*:0]const u16, Handle) callconv(cc) i32;
pub extern "user32" fn RemovePropW(Handle, [*:0]const u16) callconv(cc) ?Handle;
pub extern "user32" fn IsIconic(Handle) callconv(cc) i32;
pub extern "user32" fn IsZoomed(Handle) callconv(cc) i32;
pub extern "user32" fn IsWindow(Handle) callconv(cc) i32;
pub extern "user32" fn IsWindowVisible(Handle) callconv(cc) i32;
pub extern "user32" fn IsWindowEnabled(Handle) callconv(cc) i32;
pub extern "user32" fn EnableWindow(Handle, i32) callconv(cc) i32;
pub extern "user32" fn GetActiveWindow() callconv(cc) ?Handle;
pub extern "user32" fn GetForegroundWindow() callconv(cc) ?Handle;
pub extern "user32" fn SetForegroundWindow(Handle) callconv(cc) i32;
pub extern "user32" fn FlashWindowEx(*const Flash) callconv(cc) i32;
pub extern "user32" fn GetFocus() callconv(cc) ?Handle;
pub extern "user32" fn GetKeyState(i32) callconv(cc) i16;
pub extern "user32" fn GetCursorPos(*Point) callconv(cc) i32;
pub extern "user32" fn ScreenToClient(Handle, *Point) callconv(cc) i32;
pub extern "user32" fn ClientToScreen(Handle, *Point) callconv(cc) i32;
pub extern "user32" fn WindowFromPoint(Point) callconv(cc) ?Handle;
pub extern "user32" fn TrackMouseEvent(*Track) callconv(cc) i32;
pub extern "user32" fn SetCursor(?Handle) callconv(cc) ?Handle;
pub extern "user32" fn SetCapture(Handle) callconv(cc) ?Handle;
pub extern "user32" fn ReleaseCapture() callconv(cc) i32;
pub extern "user32" fn GetCapture() callconv(cc) ?Handle;
pub extern "user32" fn GetMessagePos() callconv(cc) u32;
pub extern "user32" fn GetPointerType(u32, *u32) callconv(cc) i32;
pub extern "user32" fn GetSystemMetrics(i32) callconv(cc) i32;
pub extern "user32" fn GetDoubleClickTime() callconv(cc) u32;
pub extern "user32" fn SystemParametersInfoW(u32, u32, ?Handle, u32) callconv(cc) i32;
pub extern "user32" fn PostMessageW(Handle, u32, usize, isize) callconv(cc) i32;
pub extern "user32" fn SendMessageW(Handle, u32, usize, isize) callconv(cc) isize;
pub extern "user32" fn MessageBeep(u32) callconv(cc) i32;
pub extern "user32" fn GetSystemMenu(Handle, i32) callconv(cc) ?Handle;
pub extern "user32" fn EnableMenuItem(Handle, u32, u32) callconv(cc) i32;
pub extern "user32" fn SetMenuDefaultItem(Handle, u32, u32) callconv(cc) i32;
pub extern "user32" fn TrackPopupMenu(Handle, u32, i32, i32, i32, Handle, ?*const Rect) callconv(cc) i32;
pub extern "user32" fn SetTimer(Handle, usize, u32, ?Handle) callconv(cc) usize;
pub extern "user32" fn KillTimer(Handle, usize) callconv(cc) i32;
pub extern "user32" fn ValidateRect(Handle, ?*const Rect) callconv(cc) i32;
pub extern "user32" fn InvalidateRect(Handle, ?*const Rect, i32) callconv(cc) i32;
pub extern "user32" fn RedrawWindow(Handle, ?*const Rect, ?Handle, u32) callconv(cc) i32;
pub extern "user32" fn MonitorFromWindow(Handle, u32) callconv(cc) ?Handle;
pub extern "user32" fn MonitorFromPoint(Point, u32) callconv(cc) ?Handle;
pub extern "user32" fn MonitorFromRect(*const Rect, u32) callconv(cc) ?Handle;
pub extern "user32" fn GetMonitorInfoW(Handle, *MonitorInfo) callconv(cc) i32;
pub extern "user32" fn EnumDisplayMonitors(?Handle, ?*const Rect, *const fn (Handle, ?Handle, *Rect, isize) callconv(cc) i32, isize) callconv(cc) i32;
pub extern "user32" fn EnumThreadWindows(u32, *const fn (Handle, isize) callconv(cc) i32, isize) callconv(cc) i32;
pub extern "shcore" fn GetDpiForMonitor(Handle, u32, *u32, *u32) callconv(cc) i32;
/// UXTheme exports this function on newer Windows builds. Some import
/// libraries omit it. The caller also handles machines without visual styles.
pub fn openThemeDataForDpi(hwnd: Handle, name: [*:0]const u16, dpi: u32) ?Handle {
    const module = GetModuleHandleW(wide("uxtheme.dll")) orelse return null;
    const open: *const fn (Handle, [*:0]const u16, u32) callconv(cc) ?Handle =
        @ptrCast(@alignCast(GetProcAddress(module, "OpenThemeDataForDpi") orelse return null));
    return open(hwnd, name, dpi);
}
pub extern "uxtheme" fn CloseThemeData(Handle) callconv(cc) i32;
pub extern "uxtheme" fn HitTestThemeBackground(Handle, ?Handle, i32, i32, u32, *const Rect, ?Handle, Point, *u16) callconv(cc) i32;
pub extern "dwmapi" fn DwmGetWindowAttribute(Handle, u32, Handle, u32) callconv(cc) i32;
pub extern "dwmapi" fn DwmSetWindowAttribute(Handle, u32, *const anyopaque, u32) callconv(cc) i32;
pub fn shown(h: Handle) bool {
    return IsWindowVisible(h) != 0 and IsIconic(h) == 0;
}
pub fn cloaked(h: Handle) bool {
    var value: u32 = 0;
    return DwmGetWindowAttribute(h, 14, &value, 4) >= 0 and value != 0;
}
pub fn bits(lp: isize) usize {
    return @bitCast(lp);
}
pub fn address(v: anytype) isize {
    return @bitCast(@intFromPtr(v));
}
pub fn ptr(comptime T: type, lp: isize) *T {
    return @ptrFromInt(bits(lp));
}

test "signed message coordinates preserve negative screens" {
    var rng = std.Random.DefaultPrng.init(0x792a1);
    for (0..4096) |_| {
        const pt = Point{ .x = rng.random().int(i16), .y = rng.random().int(i16) };
        try std.testing.expectEqual(pt, Point.unpack(pt.pack()));
    }
    try std.testing.expectEqual(44, @sizeOf(Placement));
    if (@sizeOf(usize) == 8) try std.testing.expectEqual(72, @sizeOf(WindowClass));
}
