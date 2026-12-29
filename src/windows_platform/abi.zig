//! Shared Win32 ABI for the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_windows/src/{platform,display,dispatcher,util}.rs.
//! Handles are pointer-sized opaque values. Zero represents a null handle.
const std = @import("std");
pub const wide = std.unicode.utf8ToUtf16LeStringLiteral;
pub const Guid = std.os.windows.GUID;
pub const Point = extern struct { x: i32, y: i32 };
pub const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const Message = extern struct {
    hwnd: usize,
    message: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    pt: Point,
};
const callback_abi: std.builtin.CallingConvention = if (@import("builtin").os.tag == .windows) .winapi else .c;
pub const WndProc = *const fn (usize, u32, usize, isize) callconv(callback_abi) isize;
pub const WindowClass = extern struct {
    style: u32 = 0,
    procedure: WndProc,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: usize = 0,
    icon: usize = 0,
    cursor: usize = 0,
    background: usize = 0,
    menu_name: usize = 0,
    class_name: [*:0]const u16,
};
pub extern "user32" fn GetClassInfoW(usize, [*:0]const u16, *WindowClass) callconv(.winapi) i32;
pub extern "user32" fn RegisterClassW(*const WindowClass) callconv(.winapi) u16;
pub extern "user32" fn CreateWindowExW(u32, [*:0]const u16, ?[*:0]const u16, u32, i32, i32, i32, i32, usize, usize, usize, *anyopaque) callconv(.winapi) usize;
pub extern "user32" fn DestroyWindow(usize) callconv(.winapi) i32;
pub extern "user32" fn IsWindow(usize) callconv(.winapi) i32;
pub extern "user32" fn DefWindowProcW(usize, u32, usize, isize) callconv(.winapi) isize;
pub extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(.winapi) i32;
pub extern "user32" fn SendMessageW(usize, u32, usize, isize) callconv(.winapi) isize;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn MsgWaitForMultipleObjectsEx(u32, ?[*]const usize, u32, u32, u32) callconv(.winapi) u32;
pub extern "user32" fn GetMessageW(*Message, usize, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn PeekMessageW(*Message, usize, u32, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn TranslateMessage(*const Message) callconv(.winapi) i32;
pub extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
pub extern "user32" fn GetActiveWindow() callconv(.winapi) usize;
pub extern "user32" fn GetForegroundWindow() callconv(.winapi) usize;
pub extern "user32" fn GetCapture() callconv(.winapi) usize;
pub extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
pub extern "user32" fn WindowFromPoint(Point) callconv(.winapi) usize;
pub extern "user32" fn LoadImageW(usize, usize, u32, i32, i32, u32) callconv(.winapi) usize;
pub extern "user32" fn GetProcessWindowStation() callconv(.winapi) usize;
pub extern "user32" fn GetUserObjectInformationW(usize, i32, *[3]u32, u32, ?*u32) callconv(.winapi) i32;
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) usize;
pub extern "kernel32" fn GetProcAddress(usize, [*:0]const u8) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub extern "kernel32" fn ProcessIdToSessionId(u32, *u32) callconv(.winapi) i32;
pub extern "kernel32" fn GetCurrentPackageFullName(*u32, ?[*]u16) callconv(.winapi) i32;
pub extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
pub extern "kernel32" fn CloseHandle(usize) callconv(.winapi) i32;
pub extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn SetLastError(u32) callconv(.winapi) void;
pub extern "ole32" fn OleInitialize(?*anyopaque) callconv(.winapi) i32;
pub extern "ole32" fn OleUninitialize() callconv(.winapi) void;
pub extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;

pub fn param(ptr: *const anyopaque) isize {
    return @bitCast(@intFromPtr(ptr));
}

pub fn pointer(comptime T: type, value: isize) *T {
    return @ptrFromInt(@as(usize, @bitCast(value)));
}

test "windows.abi Win32 pointer-width layouts" {
    const wide_ptr = @sizeOf(usize) == 8;
    try std.testing.expectEqual(if (wide_ptr) @as(usize, 48) else 28, @sizeOf(Message));
    try std.testing.expectEqual(if (wide_ptr) @as(usize, 16) else 8, @offsetOf(Message, "wparam"));
    try std.testing.expectEqual(if (wide_ptr) @as(usize, 72) else 40, @sizeOf(WindowClass));
    try std.testing.expectEqual(if (wide_ptr) @as(usize, 24) else 16, @offsetOf(WindowClass, "instance"));
}
