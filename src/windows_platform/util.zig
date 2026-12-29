//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/util.rs.
const std = @import("std");
const p = @import("../platform.zig");
const g = @import("../geometry.zig");
const CursorStyle = @import("../style.zig").CursorStyle;
const Appearance = p.types.WindowAppearance;
const abi = @import("abi.zig");
const rt = @import("winrt.zig");

fn bits(value: anytype) usize {
    return switch (@typeInfo(@TypeOf(value))) {
        .comptime_int => @bitCast(@as(isize, value)),
        .int => |int| if (int.signedness == .signed) @bitCast(@as(isize, value)) else value,
        else => @compileError("expected a WPARAM or LPARAM"),
    };
}

pub fn hiword(value: anytype) u16 {
    return @truncate(bits(value) >> 16);
}
pub fn loword(value: anytype) u16 {
    return @truncate(bits(value));
}
pub fn signedHiword(value: anytype) i16 {
    return @bitCast(hiword(value));
}
pub fn signedLoword(value: anytype) i16 {
    return @bitCast(loword(value));
}

extern "user32" fn GetWindowLongPtrW(usize, i32) callconv(.winapi) isize;
extern "user32" fn SetWindowLongPtrW(usize, i32, isize) callconv(.winapi) isize;
extern "user32" fn GetWindowLongW(usize, i32) callconv(.winapi) i32;
extern "user32" fn SetWindowLongW(usize, i32, i32) callconv(.winapi) i32;
extern "user32" fn LoadCursorW(usize, usize) callconv(.winapi) usize;
extern "dwmapi" fn DwmSetWindowAttribute(usize, u32, *const i32, u32) callconv(.winapi) i32;
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ntdll" fn RtlGetVersion(*Version) callconv(.winapi) i32;
const Version = extern struct {
    size: u32 = @sizeOf(Version),
    major: u32 = 0,
    minor: u32 = 0,
    build: u32 = 0,
    platform: u32 = 0,
    service_pack: [128]u16 = @splat(0),
};

pub fn getWindowLong(hwnd: usize, index: i32) isize {
    return if (@sizeOf(usize) == 8) GetWindowLongPtrW(hwnd, index) else GetWindowLongW(hwnd, index);
}

/// Values installed at pointer indices must remain valid through removal.
pub fn setWindowLong(hwnd: usize, index: i32, value: isize) isize {
    return if (@sizeOf(usize) == 8) SetWindowLongPtrW(hwnd, index, value) else SetWindowLongW(hwnd, index, value);
}

pub fn cursorId(style: CursorStyle) u16 {
    return switch (style) {
        .arrow, .closed_hand, .open_hand, .drag_copy, .contextual_menu => 32512,
        .i_beam, .i_beam_cursor_for_vertical_layout => 32513,
        .crosshair => 32515,
        .pointing_hand, .drag_link => 32649,
        .resize_left, .resize_right, .resize_left_right, .resize_column => 32644,
        .resize_up, .resize_down, .resize_up_down, .resize_row => 32645,
        .resize_up_left_down_right => 32642,
        .resize_up_right_down_left => 32643,
        .operation_not_allowed => 32648,
    };
}

/// The system owns the shared cursor.
pub fn loadCursor(style: CursorStyle) !usize {
    const handle = LoadCursorW(0, cursorId(style));
    return if (handle == 0) error.LoadCursorFailed else handle;
}

pub fn darkModeAttribute(build: u32) ?u32 {
    return if (build >= 18985) 20 else if (build >= 17763) 19 else null;
}

pub fn configureDwmDarkMode(hwnd: usize, appearance: Appearance, build: u32) void {
    const attribute = darkModeAttribute(build) orelse return;
    const enabled: i32 = @intFromBool(appearance == .dark or appearance == .vibrant_dark);
    if (DwmSetWindowAttribute(hwnd, attribute, &enabled, @sizeOf(i32)) < 0)
        std.log.warn("DWM rejected dark mode attribute {d}", .{attribute});
}

pub fn logicalPoint(x: f32, y: f32, scale: f32) p.Point {
    return g.point(g.px(x / scale), g.px(y / scale));
}

pub fn isColorLight(r: u8, green: u8, b: u8) bool {
    return 5 * @as(u32, green) + 2 * @as(u32, r) + b > 8 * 128;
}

pub fn systemAppearance() !Appearance {
    const color = try rt.foregroundColor();
    return if (isColorLight(color.r, color.g, color.b)) .dark else .light;
}

pub fn windowsBuildNumber() u32 {
    var version: Version = .{};
    return if (RtlGetVersion(&version) >= 0) version.build else 0;
}

/// Thread-affine guard. S_FALSE still increments the COM initialization count.
pub const ComApartment = struct {
    thread: std.Thread.Id,

    pub fn init(model: u32) !ComApartment {
        if (CoInitializeEx(null, model) < 0) return error.ComInitializationFailed;
        return .{ .thread = std.Thread.getCurrentId() };
    }
    pub fn deinit(self: *ComApartment) void {
        std.debug.assert(self.thread == std.Thread.getCurrentId());
        CoUninitialize();
        self.* = undefined;
    }
};

test "windows.util signed LPARAM words ignore sign extension and pointer high bits" {
    var random = std.Random.DefaultPrng.init(0xdeadbeef);
    for (0..1000) |_| {
        const word = random.random().int(usize);
        const other: isize = @bitCast(word);
        try std.testing.expectEqual(@as(u16, @truncate(word)), loword(other));
        try std.testing.expectEqual(@as(u16, @truncate(word >> 16)), hiword(other));
        try std.testing.expectEqual(@as(i16, @bitCast(loword(word))), signedLoword(other));
        try std.testing.expectEqual(@as(i16, @bitCast(hiword(word))), signedHiword(other));
    }
    try std.testing.expectEqual(-1, signedHiword(-1));
    try std.testing.expectEqual(-32768, signedLoword(0x8000));
}

test "windows.util cursor aliases and dark frame thresholds" {
    try std.testing.expectEqual(cursorId(.arrow), cursorId(.drag_copy));
    try std.testing.expectEqual(cursorId(.pointing_hand), cursorId(.drag_link));
    try std.testing.expectEqual(cursorId(.resize_row), cursorId(.resize_down));
    try std.testing.expect(darkModeAttribute(17762) == null);
    try std.testing.expectEqual(19, darkModeAttribute(17763).?);
    try std.testing.expectEqual(19, darkModeAttribute(18984).?);
    try std.testing.expectEqual(20, darkModeAttribute(18985).?);
    try std.testing.expect(!isColorLight(128, 128, 128));
    try std.testing.expect(isColorLight(128, 128, 129));
}
