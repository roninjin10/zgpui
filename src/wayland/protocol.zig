//! Native client protocol descriptions for crates/gpui_platform_linux/src/linux/wayland/{client,window}.rs.
//! Zig rewrite under Apache-2.0. The tables use libwayland's public wl_interface ABI.
//! Constructors pass the result interface explicitly. Event-created proxies require
//! the interface in the event's type table before libwayland decodes the message.
const std = @import("std");

pub const Proxy = opaque {};
pub const Obj = *Proxy;
pub const Array = extern struct {
    size: usize,
    capacity: usize,
    data: ?[*]const u8,
    pub fn bytes(self: *const Array) []const u8 {
        return if (self.data) |d| d[0..self.size] else &.{};
    }
};
pub const Arg = extern union {
    i: i32,
    u: u32,
    s: ?[*:0]const u8,
    o: ?Obj,
    a: *const Array,
    h: c_int,
    pub fn str(self: Arg) []const u8 {
        return std.mem.span(self.s orelse return "");
    }
    pub fn fixed(self: Arg) f32 {
        return @as(f32, @floatFromInt(self.i)) / 256;
    }
};
pub const Message = extern struct {
    name: [*:0]const u8,
    signature: [*:0]const u8,
    types: [*]const ?*const Interface,
};
pub const Interface = extern struct {
    name: [*:0]const u8,
    version: c_int,
    method_count: c_int,
    methods: [*]const Message,
    event_count: c_int,
    events: [*]const Message,
};
fn msg(name: [*:0]const u8, signature: [*:0]const u8) Message {
    return .{ .name = name, .signature = signature, .types = &@as([12]?*const Interface, @splat(null)) };
}
fn object(name: [*:0]const u8, signature: [*:0]const u8, types: []const ?*const Interface) Message {
    return .{ .name = name, .signature = signature, .types = types.ptr };
}
fn spec(name: [*:0]const u8, v: c_int, methods: []const Message, events: []const Message) Interface {
    return .{ .name = name, .version = v, .method_count = @intCast(methods.len), .methods = methods.ptr, .event_count = @intCast(events.len), .events = events.ptr };
}
const destroy = msg("destroy", "");
pub extern const wl_registry_interface: Interface;
pub extern const wl_shm_interface: Interface;
pub extern const wl_shm_pool_interface: Interface;
pub extern const wl_buffer_interface: Interface;
pub extern const wl_region_interface: Interface;
pub extern const wl_callback_interface: Interface;
pub extern const wl_output_interface: Interface;
pub extern const wl_data_device_manager_interface: Interface;
pub extern const wl_data_device_interface: Interface;
pub extern const wl_data_source_interface: Interface;

// Newer compositor and seat events also work with older libwayland-client builds.
pub const compositor = spec("wl_compositor", 6, &.{ msg("create_surface", "n"), msg("create_region", "n") }, &.{});
pub const surface = spec("wl_surface", 6, &.{ destroy, msg("attach", "?oii"), msg("damage", "iiii"), msg("frame", "n"), msg("set_opaque_region", "?o"), msg("set_input_region", "?o"), msg("commit", ""), msg("set_buffer_transform", "2i"), msg("set_buffer_scale", "3i"), msg("damage_buffer", "4iiii"), msg("offset", "5ii") }, &.{ object("enter", "o", &.{&wl_output_interface}), object("leave", "o", &.{&wl_output_interface}), msg("preferred_buffer_scale", "6i"), msg("preferred_buffer_transform", "6u") });
pub const seat = spec("wl_seat", 9, &.{ msg("get_pointer", "n"), msg("get_keyboard", "n"), msg("get_touch", "n"), msg("release", "5") }, &.{ msg("capabilities", "u"), msg("name", "2s") });
pub const pointer = spec("wl_pointer", 9, &.{ msg("set_cursor", "u?oii"), msg("release", "3") }, &.{ object("enter", "uoff", &.{ null, &surface, null, null }), object("leave", "uo", &.{ null, &surface }), msg("motion", "uff"), msg("button", "uuuu"), msg("axis", "uuf"), msg("frame", "5"), msg("axis_source", "5u"), msg("axis_stop", "5uu"), msg("axis_discrete", "5ui"), msg("axis_value120", "8ui"), msg("axis_relative_direction", "9uu") });
pub const keyboard = spec("wl_keyboard", 9, &.{msg("release", "3")}, &.{ msg("keymap", "uhu"), object("enter", "uoa", &.{ null, &surface, null }), object("leave", "uo", &.{ null, &surface }), msg("key", "uuuu"), msg("modifiers", "uuuuu"), msg("repeat_info", "4ii") });
pub const wm = spec("xdg_wm_base", 6, &.{ destroy, msg("create_positioner", "n"), msg("get_xdg_surface", "no"), msg("pong", "u") }, &.{msg("ping", "u")});
pub const positioner = spec("xdg_positioner", 6, &.{ destroy, msg("set_size", "ii"), msg("set_anchor_rect", "iiii"), msg("set_anchor", "u"), msg("set_gravity", "u"), msg("set_constraint_adjustment", "u"), msg("set_offset", "ii"), msg("set_reactive", "3"), msg("set_parent_size", "3ii"), msg("set_parent_configure", "3u") }, &.{});
pub const xdg_surface = spec("xdg_surface", 6, &.{ destroy, msg("get_toplevel", "n"), msg("get_popup", "n?oo"), msg("set_window_geometry", "iiii"), msg("ack_configure", "u") }, &.{msg("configure", "u")});
pub const toplevel = spec("xdg_toplevel", 6, &.{ destroy, msg("set_parent", "?o"), msg("set_title", "s"), msg("set_app_id", "s"), msg("show_window_menu", "ouii"), msg("move", "ou"), msg("resize", "ouu"), msg("set_max_size", "ii"), msg("set_min_size", "ii"), msg("set_maximized", ""), msg("unset_maximized", ""), msg("set_fullscreen", "?o"), msg("unset_fullscreen", ""), msg("set_minimized", "") }, &.{ msg("configure", "iia"), msg("close", ""), msg("configure_bounds", "4ii"), msg("wm_capabilities", "5a") });
pub const popup = spec("xdg_popup", 6, &.{ destroy, msg("grab", "ou"), msg("reposition", "3ou") }, &.{ msg("configure", "iiii"), msg("popup_done", ""), msg("repositioned", "3u") });
pub const layers = spec("zwlr_layer_shell_v1", 5, &.{ msg("get_layer_surface", "no?ous"), msg("destroy", "3") }, &.{});
pub const layer = spec("zwlr_layer_surface_v1", 5, &.{ msg("set_size", "uu"), msg("set_anchor", "u"), msg("set_exclusive_zone", "i"), msg("set_margin", "iiii"), msg("set_keyboard_interactivity", "u"), msg("get_popup", "o"), msg("ack_configure", "u"), destroy, msg("set_layer", "2u"), msg("set_exclusive_edge", "5u") }, &.{ msg("configure", "uuu"), msg("closed", "") });
pub const decorations = spec("zxdg_decoration_manager_v1", 1, &.{ destroy, msg("get_toplevel_decoration", "no") }, &.{});
pub const decoration = spec("zxdg_toplevel_decoration_v1", 1, &.{ destroy, msg("set_mode", "u"), msg("unset_mode", "") }, &.{msg("configure", "u")});
pub const dialogs = spec("xdg_wm_dialog_v1", 1, &.{ destroy, msg("get_xdg_dialog", "no") }, &.{});
pub const dialog = spec("xdg_dialog_v1", 1, &.{ destroy, msg("set_modal", ""), msg("unset_modal", "") }, &.{});
pub const icons = spec("xdg_toplevel_icon_manager_v1", 1, &.{ destroy, msg("create_icon", "n"), msg("set_icon", "o?o") }, &.{ msg("icon_size", "i"), msg("done", "") });
pub const icon = spec("xdg_toplevel_icon_v1", 1, &.{ destroy, msg("set_name", "s"), msg("add_buffer", "oi") }, &.{});
pub const bell = spec("xdg_system_bell_v1", 1, &.{ destroy, msg("ring", "?o") }, &.{});
pub const activation = spec("xdg_activation_v1", 1, &.{ destroy, msg("get_activation_token", "n"), msg("activate", "so") }, &.{});
pub const token = spec("xdg_activation_token_v1", 1, &.{ msg("set_serial", "uo"), msg("set_app_id", "s"), msg("set_surface", "o"), msg("commit", ""), destroy }, &.{msg("done", "s")});
pub const exporter = spec("zxdg_exporter_v2", 1, &.{ destroy, msg("export_toplevel", "no") }, &.{});
pub const exported = spec("zxdg_exported_v2", 1, &.{destroy}, &.{msg("handle", "s")});
pub const viewporter = spec("wp_viewporter", 1, &.{ destroy, msg("get_viewport", "no") }, &.{});
pub const viewport = spec("wp_viewport", 1, &.{ destroy, msg("set_source", "ffff"), msg("set_destination", "ii") }, &.{});
pub const scales = spec("wp_fractional_scale_manager_v1", 1, &.{ destroy, msg("get_fractional_scale", "no") }, &.{});
pub const scale = spec("wp_fractional_scale_v1", 1, &.{destroy}, &.{msg("preferred_scale", "u")});
pub const effects = spec("ext_background_effect_manager_v1", 1, &.{ destroy, msg("get_background_effect", "no") }, &.{msg("capabilities", "u")});
pub const effect = spec("ext_background_effect_surface_v1", 1, &.{ destroy, msg("set_blur_region", "?o") }, &.{});
pub const blurs = spec("org_kde_kwin_blur_manager", 1, &.{ msg("create", "no"), msg("unset", "o") }, &.{});
pub const blur = spec("org_kde_kwin_blur", 1, &.{ msg("commit", ""), msg("set_region", "?o"), msg("release", "") }, &.{});
pub const shapes = spec("wp_cursor_shape_manager_v1", 1, &.{ destroy, msg("get_pointer", "no"), msg("get_tablet_tool_v2", "no") }, &.{});
pub const shape = spec("wp_cursor_shape_device_v1", 1, &.{ destroy, msg("set_shape", "uu") }, &.{});
pub const gestures = spec("zwp_pointer_gestures_v1", 3, &.{ msg("get_swipe_gesture", "no"), msg("get_pinch_gesture", "no"), msg("release", "2"), msg("get_hold_gesture", "3no") }, &.{});
pub const pinch = spec("zwp_pointer_gesture_pinch_v1", 3, &.{destroy}, &.{ object("begin", "uuou", &.{ null, null, &surface, null }), msg("update", "uffff"), msg("end", "uui") });
pub const inputs = spec("zwp_text_input_manager_v3", 1, &.{ destroy, msg("get_text_input", "no") }, &.{});
pub const input = spec("zwp_text_input_v3", 1, &.{ destroy, msg("enable", ""), msg("disable", ""), msg("set_surrounding_text", "sii"), msg("set_text_change_cause", "u"), msg("set_content_type", "uu"), msg("set_cursor_rectangle", "iiii"), msg("commit", "") }, &.{ object("enter", "o", &.{&surface}), object("leave", "o", &.{&surface}), msg("preedit_string", "?sii"), msg("commit_string", "?s"), msg("delete_surrounding_text", "uu"), msg("done", "u") });
pub const primary = spec("zwp_primary_selection_device_manager_v1", 1, &.{ msg("create_source", "n"), msg("get_device", "no"), destroy }, &.{});
pub const primary_device = spec("zwp_primary_selection_device_v1", 1, &.{ msg("set_selection", "?ou"), destroy }, &.{ object("data_offer", "n", &.{&primary_offer}), object("selection", "?o", &.{&primary_offer}) });
pub const primary_source = spec("zwp_primary_selection_source_v1", 1, &.{ msg("offer", "s"), destroy }, &.{ msg("send", "sh"), msg("cancelled", "") });
pub const primary_offer = spec("zwp_primary_selection_offer_v1", 1, &.{ msg("receive", "sh"), destroy }, &.{msg("offer", "s")});
pub const dmabuf = spec("zwp_linux_dmabuf_v1", 4, &.{ destroy, msg("create_params", "n"), msg("get_default_feedback", "4n"), msg("get_surface_feedback", "4no") }, &.{ msg("format", "u"), msg("modifier", "3uuu") });
pub const feedback = spec("zwp_linux_dmabuf_feedback_v1", 4, &.{destroy}, &.{ msg("done", ""), msg("format_table", "hu"), msg("main_device", "a"), msg("tranche_done", ""), msg("tranche_target_device", "a"), msg("tranche_formats", "a"), msg("tranche_flags", "u") });

pub const Dispatcher = *const fn (*anyopaque, Obj, u32, *const Message, [*]Arg) callconv(.c) c_int;
pub extern fn wl_display_connect_to_fd(fd: c_int) ?Obj;
pub extern fn wl_display_disconnect(display: Obj) void;
pub extern fn wl_display_get_fd(display: Obj) c_int;
pub extern fn wl_display_roundtrip(display: Obj) c_int;
pub extern fn wl_display_flush(display: Obj) c_int;
pub extern fn wl_display_dispatch_pending(display: Obj) c_int;
pub extern fn wl_display_prepare_read(display: Obj) c_int;
pub extern fn wl_display_read_events(display: Obj) c_int;
pub extern fn wl_display_cancel_read(display: Obj) void;
pub extern fn wl_proxy_destroy(proxy: Obj) void;
pub extern fn wl_proxy_get_id(proxy: Obj) u32;
pub extern fn wl_proxy_get_version(proxy: Obj) u32;
extern fn wl_proxy_marshal_array_flags(proxy: Obj, op: u32, iface: ?*const Interface, v: u32, flags: u32, args: [*]const Arg) ?Obj;
extern fn wl_proxy_add_dispatcher(proxy: Obj, dispatcher: Dispatcher, implementation: *anyopaque, data: ?*anyopaque) c_int;

pub fn listen(obj: Obj, context: *anyopaque, callback: Dispatcher) !void {
    if (wl_proxy_add_dispatcher(obj, callback, context, null) < 0) return error.ListenerRegistrationFailed;
}
pub fn send(obj: Obj, op: u32, args: []const Arg) void {
    _ = wl_proxy_marshal_array_flags(obj, op, null, wl_proxy_get_version(obj), 0, args.ptr);
}
pub fn release(obj: ?Obj, op: u32) void {
    const target = obj orelse return;
    _ = wl_proxy_marshal_array_flags(target, op, null, wl_proxy_get_version(target), 1, &.{});
}
pub fn bind(reg: Obj, name: u32, iface: *const Interface, v: u32) !Obj {
    return wl_proxy_marshal_array_flags(reg, 0, iface, v, 0, &.{ .{ .u = name }, .{ .s = iface.name }, .{ .u = v }, .{ .o = null } }) orelse error.BindFailed;
}
pub fn create(parent: Obj, op: u32, iface: *const Interface, args: []const Arg) !Obj {
    var all: [10]Arg = undefined;
    all[0] = .{ .o = null };
    @memcpy(all[1..][0..args.len], args);
    return wl_proxy_marshal_array_flags(parent, op, iface, @max(1, wl_proxy_get_version(parent)), 0, &all) orelse error.ProxyCreationFailed;
}
pub fn checkedVersion(version: u32, min: u32, max: u32) !u32 {
    if (version < min) return error.UnsupportedProtocolVersion;
    return @min(max, version);
}

test "Wayland protocol negotiation and event-created objects" {
    try std.testing.expectError(error.UnsupportedProtocolVersion, checkedVersion(4, 5, 9));
    try std.testing.expectError(error.UnsupportedProtocolVersion, checkedVersion(1, 2, 4));
    try std.testing.expectEqual(9, try checkedVersion(23, 5, 9));
    try std.testing.expectEqualStrings("zwp_primary_selection_offer_v1", std.mem.span(primary_device.events[0].types[0].?.name));
    try std.testing.expectEqualStrings("5u", std.mem.span(layer.methods[9].signature));
}
