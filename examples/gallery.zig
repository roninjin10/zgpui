//! Shared desktop entry point for the GPUI example catalog.
const std = @import("std");
const runner = @import("runner.zig");

pub const Examples = struct {
    pub const a11y = @import("a11y.zig");
    pub const active_state_bug = @import("active_state_bug.zig");
    pub const anchor = @import("anchor.zig");
    pub const animation = @import("animation.zig");
    pub const data_table = @import("data_table.zig");
    pub const drag_drop = @import("drag_drop.zig");
    pub const focus_visible = @import("focus_visible.zig");
    pub const gif_viewer = @import("gif_viewer.zig");
    pub const gradient = @import("gradient.zig");
    pub const grid_layout = @import("grid_layout.zig");
    pub const hello_world = @import("hello_world.zig");
    pub const image = @import("image.zig");
    pub const image_gallery = @import("image_gallery.zig");
    pub const image_loading = @import("image_loading.zig");
    pub const input = @import("input.zig");
    pub const layer_shell = @import("layer_shell.zig");
    pub const list_example = @import("list_example.zig");
    pub const mouse_pressure = @import("mouse_pressure.zig");
    pub const move_entity_between_windows = @import("move_entity_between_windows.zig");
    pub const native_view = @import("native_view.zig");
    pub const native_view_appkit_field = @import("native_view_appkit_field.zig");
    pub const on_window_close_quit = @import("on_window_close_quit.zig");
    pub const opacity = @import("opacity.zig");
    pub const ownership_post = @import("ownership_post.zig");
    pub const painting = @import("painting.zig");
    pub const paths_bench = @import("paths_bench.zig");
    pub const pattern = @import("pattern.zig");
    pub const popover = @import("popover.zig");
    pub const scrollable = @import("scrollable.zig");
    pub const set_menus = @import("set_menus.zig");
    pub const shadow = @import("shadow.zig");
    pub const svg = @import("svg.zig");
    pub const svg_animation = @import("svg_animation.zig");
    pub const system_notifications = @import("system_notifications.zig");
    pub const tab_stop = @import("tab_stop.zig");
    pub const testing = @import("testing.zig");
    pub const text = @import("text.zig");
    pub const text_layout = @import("text_layout.zig");
    pub const text_wrapper = @import("text_wrapper.zig");
    pub const toggle_headless = @import("toggle_headless.zig");
    pub const tree = @import("tree.zig");
    pub const uniform_list = @import("uniform_list.zig");
    pub const view_example = @import("view_example.zig");
    pub const window = @import("window.zig");
    pub const window_movable = @import("window_movable.zig");
    pub const window_positioning = @import("window_positioning.zig");
    pub const window_shadow = @import("window_shadow.zig");
};
const catalog = @typeInfo(Examples).@"struct".decl_names;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or std.mem.eql(u8, args[1], "--list")) {
        inline for (catalog) |entry| try std.Io.File.stdout().writeStreamingAll(init.io, entry ++ "\n");
        return;
    }
    inline for (catalog) |entry| {
        if (std.mem.eql(u8, args[1], entry))
            return runner.run(@field(Examples, entry), init, args[2..]);
    }
    std.debug.print("Unknown example '{s}'. Run gallery --list for names.\n", .{args[1]});
    return error.UnknownExample;
}

test "gallery entries have distinct names and a launch function" {
    try std.testing.expectEqual(47, catalog.len);
    inline for (catalog, 0..) |entry, i| {
        if (i != 0) try std.testing.expect(std.mem.lessThan(u8, catalog[i - 1], entry));
        _ = @field(Examples, entry).launch;
    }
}
