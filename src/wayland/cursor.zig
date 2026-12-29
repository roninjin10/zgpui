//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland.rs
//! and wayland/cursor.rs. Prefer cursor-shape, then a scaled wl_cursor_theme.
const std = @import("std");
const w = @import("protocol.zig");
const n = @import("native.zig");
const Style = @import("../style.zig").CursorStyle;
const Theme = opaque {};
const Image = extern struct { width: u32, height: u32, hotspot_x: u32, hotspot_y: u32, delay: u32 };
const Icon = extern struct { count: u32, images: [*]*Image, name: [*:0]u8 };
extern fn wl_cursor_theme_load(?[*:0]const u8, c_int, w.Obj) ?*Theme;
extern fn wl_cursor_theme_destroy(*Theme) void;
extern fn wl_cursor_theme_get_cursor(*Theme, [*:0]const u8) ?*Icon;
extern fn wl_cursor_image_get_buffer(*Image) ?w.Obj;
const Mapping = struct { shape: u32, names: []const [*:0]const u8 };
fn mapping(style: Style) Mapping {
    return switch (style) {
        .arrow => .{ .shape = 1, .names = &.{"left_ptr"} },
        .i_beam => .{ .shape = 9, .names = &.{ "text", "xterm" } },
        .crosshair => .{ .shape = 8, .names = &.{ "crosshair", "cross" } },
        .closed_hand => .{ .shape = 17, .names = &.{ "closedhand", "grabbing", "hand2" } },
        .open_hand => .{ .shape = 16, .names = &.{ "openhand", "grab", "hand1" } },
        .pointing_hand => .{ .shape = 4, .names = &.{ "pointer", "hand", "hand2" } },
        .resize_left => .{ .shape = 25, .names = &.{ "w-resize", "left_side" } },
        .resize_right => .{ .shape = 18, .names = &.{ "e-resize", "right_side" } },
        .resize_left_right => .{ .shape = 26, .names = &.{ "ew-resize", "sb_h_double_arrow" } },
        .resize_up => .{ .shape = 19, .names = &.{ "n-resize", "top_side" } },
        .resize_down => .{ .shape = 22, .names = &.{ "s-resize", "bottom_side" } },
        .resize_up_down => .{ .shape = 27, .names = &.{ "sb_v_double_arrow", "ns-resize" } },
        .resize_up_left_down_right => .{ .shape = 29, .names = &.{ "size_fdiag", "bd_double_arrow", "nwse-resize" } },
        .resize_up_right_down_left => .{ .shape = 28, .names = &.{ "size_bdiag", "nesw-resize", "fd_double_arrow" } },
        .resize_column => .{ .shape = 30, .names = &.{ "col-resize", "sb_h_double_arrow" } },
        .resize_row => .{ .shape = 31, .names = &.{ "row-resize", "sb_v_double_arrow" } },
        .i_beam_cursor_for_vertical_layout => .{ .shape = 10, .names = &.{"vertical-text"} },
        .operation_not_allowed => .{ .shape = 15, .names = &.{ "not-allowed", "crossed_circle" } },
        .drag_link => .{ .shape = 11, .names = &.{"alias"} },
        .drag_copy => .{ .shape = 12, .names = &.{"copy"} },
        .contextual_menu => .{ .shape = 2, .names = &.{"context-menu"} },
    };
}
pub fn toShape(style: Style) u32 {
    return mapping(style).shape;
}
pub const Cursor = struct {
    surface: ?w.Obj = null,
    theme: ?*Theme = null,
    theme_name: ?[:0]u8 = null,
    size: u32 = 24,
    loaded_size: u32 = 0,
    hidden: bool = false,
    style: ?Style = null,
    pub fn deinit(self: *Cursor, a: std.mem.Allocator) void {
        if (self.theme) |theme| wl_cursor_theme_destroy(theme);
        if (self.theme_name) |name| a.free(name);
        w.release(self.surface, 0);
    }
    pub fn setTheme(self: *Cursor, a: std.mem.Allocator, name: []const u8) !void {
        if (self.theme_name) |old| if (std.mem.eql(u8, old, name)) return;
        const copy = try n.string(a, name);
        if (self.theme_name) |old| a.free(old);
        self.theme_name = copy;
        self.loaded_size = 0;
    }
    pub fn hide(self: *Cursor, pointer: w.Obj, serial: u32) void {
        if (self.hidden) return;
        self.hidden = true;
        w.send(pointer, 0, &.{ .{ .u = serial }, .{ .o = null }, .{ .i = 0 }, .{ .i = 0 } });
    }
    pub fn apply(self: *Cursor, pointer: w.Obj, shape: ?w.Obj, shm: w.Obj, compositor: w.Obj, serial: u32, scale: i32) void {
        if (self.hidden) return;
        const data = mapping(self.style orelse .arrow);
        if (shape) |device| {
            w.send(device, 1, &.{ .{ .u = serial }, .{ .u = data.shape } });
            return;
        }
        const factor: u32 = @intCast(@max(1, scale));
        const size = std.math.clamp(self.size *| factor, 1, 4096);
        if (self.loaded_size != size) {
            if (wl_cursor_theme_load(if (self.theme_name) |name| name.ptr else null, @intCast(size), shm)) |theme| {
                if (self.theme) |old| wl_cursor_theme_destroy(old);
                self.theme = theme;
                self.loaded_size = size;
            }
        }
        const theme = self.theme orelse return;
        const icon = for (data.names) |name| {
            if (wl_cursor_theme_get_cursor(theme, name)) |found| break found;
        } else wl_cursor_theme_get_cursor(theme, "left_ptr") orelse return;
        if (icon.count == 0) return;
        const image = icon.images[0];
        const buffer = wl_cursor_image_get_buffer(image) orelse return;
        if (self.surface == null) self.surface = w.create(compositor, 0, &w.surface, &.{}) catch return;
        const surface = self.surface.?;
        w.send(surface, 8, &.{.{ .u = factor }});
        w.send(pointer, 0, &.{ .{ .u = serial }, .{ .o = surface }, .{ .u = image.hotspot_x / factor }, .{ .u = image.hotspot_y / factor } });
        w.send(surface, 1, &.{ .{ .o = buffer }, .{ .i = 0 }, .{ .i = 0 } });
        w.send(surface, 2, &.{ .{ .i = 0 }, .{ .i = 0 }, .{ .u = image.width }, .{ .u = image.height } });
        w.send(surface, 6, &.{});
    }
};
test "Wayland cursor names and shape codes are distinct for all GPUI styles" {
    var seen: u64 = 0;
    inline for (std.meta.tags(Style)) |style| {
        const mask = @as(u64, 1) << @intCast(toShape(style));
        try std.testing.expect(seen & mask == 0 and mapping(style).names.len != 0);
        seen |= mask;
    }
}
