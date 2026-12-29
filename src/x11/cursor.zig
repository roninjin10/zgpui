//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/client.rs
//! and the cursor theme fallback lists in linux/platform.rs.
const std = @import("std");
const n = @import("native.zig");
const Style = @import("../style.zig").CursorStyle;
fn names(style: Style) []const [*:0]const u8 {
    return switch (style) {
        .arrow => &.{ "left_ptr", "default" },
        .i_beam => &.{ "text", "xterm" },
        .crosshair => &.{ "crosshair", "cross" },
        .closed_hand => &.{ "closedhand", "grabbing", "hand2" },
        .open_hand => &.{ "openhand", "grab", "hand1" },
        .pointing_hand => &.{ "pointer", "hand", "hand2" },
        .resize_left => &.{ "w-resize", "left_side" },
        .resize_right => &.{ "e-resize", "right_side" },
        .resize_left_right => &.{ "ew-resize", "sb_h_double_arrow" },
        .resize_up => &.{ "n-resize", "top_side" },
        .resize_down => &.{ "s-resize", "bottom_side" },
        .resize_up_down => &.{ "sb_v_double_arrow", "ns-resize" },
        .resize_up_left_down_right => &.{ "size_fdiag", "bd_double_arrow", "nwse-resize" },
        .resize_up_right_down_left => &.{ "size_bdiag", "nesw-resize", "fd_double_arrow" },
        .resize_column => &.{ "col-resize", "sb_h_double_arrow" },
        .resize_row => &.{ "row-resize", "sb_v_double_arrow" },
        .i_beam_cursor_for_vertical_layout => &.{"vertical-text"},
        .operation_not_allowed => &.{ "not-allowed", "crossed_circle" },
        .drag_link => &.{"alias"},
        .drag_copy => &.{"copy"},
        .contextual_menu => &.{"context-menu"},
    };
}
pub const Cache = struct {
    icons: [@typeInfo(Style).@"enum".field_names.len]?n.Xid = @splat(null),
    invisible: n.Xid = 0,
    hidden: ?u32 = null,
    pub fn deinit(self: *Cache, d: *n.Display) void {
        for (self.icons) |icon| if (icon) |id| {
            if (id != 0) _ = n.XFreeCursor(d, id);
        };
        if (self.invisible != 0) _ = n.XFreeCursor(d, self.invisible);
    }
    pub fn show(self: *Cache, d: *n.Display, window: u32, style: Style) void {
        const slot = &self.icons[@backingInt(style)];
        if (slot.* == null) {
            slot.* = 0;
            for (names(style)) |name| {
                const icon = n.XcursorLibraryLoadCursor(d, name);
                if (icon == 0) continue;
                slot.* = icon;
                break;
            }
        }
        if (slot.*.? == 0 and style != .arrow) return self.show(d, window, .arrow);
        _ = n.XDefineCursor(d, window, slot.*.?);
        _ = n.XFlush(d);
    }
    pub fn hide(self: *Cache, d: *n.Display, window: u32) void {
        if (self.hidden != null) return;
        if (self.invisible == 0) {
            const pixmap = n.XCreateBitmapFromData(d, window, "\x00", 1, 1);
            if (pixmap == 0) return;
            defer _ = n.XFreePixmap(d, pixmap);
            var black = std.mem.zeroes(n.Color);
            self.invisible = n.XCreatePixmapCursor(d, pixmap, pixmap, &black, &black, 0, 0);
            if (self.invisible == 0) return;
        }
        _ = n.XDefineCursor(d, window, self.invisible);
        _ = n.XFlush(d);
        self.hidden = window;
    }
};
