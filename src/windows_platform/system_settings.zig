//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/system_settings.rs.
const std = @import("std");

pub const WheelScrollAmount = union(enum) {
    page,
    units: u32,

    pub fn fromSystemParameter(value: u32) WheelScrollAmount {
        return if (value == std.math.maxInt(u32)) .page else .{ .units = value };
    }
};

pub const MouseWheelSettings = struct {
    wheel_scroll_chars: WheelScrollAmount = .{ .units = 0 },
    wheel_scroll_lines: WheelScrollAmount = .{ .units = 0 },

    fn refresh(self: *MouseWheelSettings, query: anytype) void {
        if (query(108)) |chars| self.wheel_scroll_chars = .fromSystemParameter(chars);
        if (query(104)) |lines| self.wheel_scroll_lines = .fromSystemParameter(lines);
    }
};

pub const WindowsSystemSettings = struct {
    mouse_wheel_settings: MouseWheelSettings = .{},

    pub fn init() WindowsSystemSettings {
        var result: WindowsSystemSettings = .{};
        result.mouse_wheel_settings.refresh(read);
        return result;
    }

    /// Handle WM_SETTINGCHANGE. A failed read preserves the last good axis.
    pub fn update(self: *WindowsSystemSettings, wparam: usize) void {
        self.updateWith(wparam, read);
    }

    fn updateWith(self: *WindowsSystemSettings, wparam: usize, query: anytype) void {
        switch (@as(u32, @truncate(wparam))) {
            105, 109 => self.mouse_wheel_settings.refresh(query),
            else => {},
        }
    }

    extern "user32" fn SystemParametersInfoW(u32, u32, *u32, u32) callconv(.winapi) i32;
    fn read(action: u32) ?u32 {
        var value: u32 = 0;
        return if (SystemParametersInfoW(action, 0, &value, 0) != 0) value else null;
    }
};

test "windows.settings page sentinel, zero, ignored broadcasts and independent failures" {
    const Queries = struct {
        fn first(key: u32) ?u32 {
            return if (key == 108) std.math.maxInt(u32) else 3;
        }
        fn second(key: u32) ?u32 {
            return if (key == 108) null else 0;
        }
    };
    var s: WindowsSystemSettings = .{};
    s.updateWith(104, Queries.first);
    try std.testing.expectEqual(0, s.mouse_wheel_settings.wheel_scroll_lines.units);
    s.updateWith(105, Queries.first);
    try std.testing.expectEqual(3, s.mouse_wheel_settings.wheel_scroll_lines.units);
    s.updateWith(109, Queries.second);
    try std.testing.expect(s.mouse_wheel_settings.wheel_scroll_chars == .page);
    try std.testing.expectEqual(0, s.mouse_wheel_settings.wheel_scroll_lines.units);
}
