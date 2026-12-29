//! Public Xlib, libXi and XCB ABIs used by the Apache-2.0 Zig rewrite of
//! gpui_platform_linux/src/linux/x11/{client,window,clipboard}.rs.
//! Xlib XIDs and event fields use C longs. XCB always uses wire-width IDs.
const std = @import("std");
pub const Display = opaque {};
pub const Connection = opaque {};
pub const Xid = c_ulong;
pub const Cookie = extern struct { sequence: c_uint };
pub const Header = extern struct { kind: c_int, serial: c_ulong, synthetic: c_int, display: *Display };
pub const Key = extern struct {
    h: Header,
    window: Xid,
    root: Xid,
    child: Xid,
    time: c_ulong,
    x: c_int,
    y: c_int,
    root_x: c_int,
    root_y: c_int,
    state: c_uint,
    code: c_uint,
    same_screen: c_int,
};
pub const Generic = extern struct { h: Header, extension: c_int, event_type: c_int, cookie: c_uint, data: ?*anyopaque };
pub const Event = extern union {
    kind: c_int,
    pad: [24]c_long,
    any: extern struct { h: Header, window: Xid },
    structure: extern struct { h: Header, event: Xid, window: Xid, x: c_int, y: c_int, width: c_int, height: c_int },
    visibility: extern struct { h: Header, window: Xid, state: c_int },
    property: extern struct { h: Header, window: Xid, atom: Xid, time: c_ulong, state: c_int },
    message: extern struct { h: Header, window: Xid, atom: Xid, format: c_int, data: [5]c_long },
    selection: extern struct { h: Header, requestor: Xid, selection: Xid, target: Xid, property: Xid, time: c_ulong },
    key: Key,
    generic: Generic,
    xkb: extern struct {
        h: Header,
        time: c_ulong,
        event_type: c_int,
        device: c_int,
        changed: c_uint,
        group: c_int,
        base_group: c_int,
        latched_group: c_int,
        locked_group: c_int,
        mods: c_uint,
        base_mods: c_uint,
        latched_mods: c_uint,
        locked_mods: c_uint,
    },
};

pub extern fn XOpenDisplay([*:0]const u8) ?*Display;
pub extern fn XCloseDisplay(*Display) c_int;
pub extern fn XGetXCBConnection(*Display) ?*Connection;
pub extern fn XConnectionNumber(*Display) c_int;
pub extern fn XScreenCount(*Display) c_int;
pub extern fn XDefaultScreen(*Display) c_int;
pub extern fn XRootWindow(*Display, c_int) Xid;
pub extern fn XDisplayWidth(*Display, c_int) c_int;
pub extern fn XDisplayHeight(*Display, c_int) c_int;
pub extern fn XDefaultVisual(*Display, c_int) *anyopaque;
pub extern fn XVisualIDFromVisual(*anyopaque) Xid;
pub extern fn XDefaultDepth(*Display, c_int) c_int;
pub extern fn XDefaultColormap(*Display, c_int) Xid;
pub const Visual = extern struct {
    visual: *anyopaque,
    id: Xid,
    screen: c_int,
    depth: c_int,
    class: c_int,
    red: Xid,
    green: Xid,
    blue: Xid,
    colormap_size: c_int,
    bits_per_rgb: c_int,
};
pub extern fn XMatchVisualInfo(*Display, c_int, c_int, c_int, *Visual) c_int;
pub extern fn XResourceManagerString(*Display) ?[*:0]const u8;
pub extern fn XQueryExtension(*Display, [*:0]const u8, *c_int, *c_int, *c_int) c_int;
pub extern fn XPending(*Display) c_int;
pub extern fn XNextEvent(*Display, *Event) c_int;
pub extern fn XPeekEvent(*Display, *Event) c_int;
pub extern fn XGetEventData(*Display, *Generic) c_int;
pub extern fn XFreeEventData(*Display, *Generic) void;
pub extern fn XFlush(*Display) c_int;
pub extern fn XFree(*anyopaque) c_int;
pub extern fn XUngrabPointer(*Display, c_ulong) c_int;
pub extern fn XBell(*Display, c_int) c_int;
pub extern fn XDefineCursor(*Display, Xid, Xid) c_int;
pub extern fn XFreeCursor(*Display, Xid) c_int;
pub extern fn XcursorLibraryLoadCursor(*Display, [*:0]const u8) Xid;
pub extern fn XCreateBitmapFromData(*Display, Xid, [*]const u8, c_uint, c_uint) Xid;
pub extern fn XFreePixmap(*Display, Xid) c_int;
pub const Color = extern struct { pixel: c_ulong, red: u16, green: u16, blue: u16, flags: u8, pad: u8 };
pub extern fn XCreatePixmapCursor(*Display, Xid, Xid, *Color, *Color, c_uint, c_uint) Xid;
pub extern fn XkbQueryExtension(*Display, *c_int, *c_int, *c_int, *c_int, *c_int) c_int;
pub extern fn XkbSelectEvents(*Display, c_uint, c_uint, c_uint) c_int;

pub const XiMask = extern struct { device: c_int, len: c_int, bytes: [*]u8 };
pub const XiButtons = extern struct {
    len: c_int,
    bytes: ?[*]const u8,
    pub fn slice(self: XiButtons) []const u8 {
        if (self.len <= 0) return &.{};
        return (self.bytes orelse return &.{})[0..@intCast(self.len)];
    }
    pub fn first(self: XiButtons) u8 {
        const mask = self.slice();
        return if (mask.len == 0) 0 else mask[0];
    }
};
const XiMods = extern struct { base: c_int, latched: c_int, locked: c_int, effective: c_int };
const XiHead = extern struct {
    h: Header,
    extension: c_int,
    event_type: c_int,
    time: c_ulong,
    device: c_int,
    source: c_int,
    detail: c_int,
    root: Xid,
    window: Xid,
    child: Xid,
    rx: f64,
    ry: f64,
    x: f64,
    y: f64,
};
pub const XiEvent = extern struct { head: XiHead, flags: c_int, buttons: XiButtons, valuators: XiButtons, values: ?[*]const f64, mods: XiMods, group: XiMods };
pub const XiCrossing = extern struct { head: XiHead, mode: c_int, focus: c_int, same_screen: c_int, buttons: XiButtons, mods: XiMods, group: XiMods };
pub const XiPinch = extern struct {
    head: XiHead,
    dx: f64,
    dy: f64,
    dx_raw: f64,
    dy_raw: f64,
    scale: f64,
    angle: f64,
    flags: c_int,
    mods: XiMods,
    group: XiMods,
};
pub const XiChanged = extern struct { h: Header, extension: c_int, event_type: c_int, time: c_ulong, device: c_int, source: c_int };
pub const XiHierarchy = extern struct { h: Header, extension: c_int, event_type: c_int, time: c_ulong, flags: c_int, count: c_int, info: [*]const extern struct {
    device: c_int,
    attachment: c_int,
    use: c_int,
    enabled: c_int,
    flags: c_int,
} };
pub const XiClass = extern struct { kind: c_int, source: c_int };
pub const XiScroll = extern struct { kind: c_int, source: c_int, number: c_int, axis: c_int, increment: f64, flags: c_int };
pub const XiDevice = extern struct { id: c_int, name: [*:0]const u8, use: c_int, attachment: c_int, enabled: c_int, nclasses: c_int, classes: [*]*XiClass };
pub extern fn XIQueryVersion(*Display, *c_int, *c_int) c_int;
pub extern fn XISelectEvents(*Display, Xid, [*]XiMask, c_int) c_int;
pub extern fn XIQueryDevice(*Display, c_int, *c_int) ?[*]XiDevice;
pub extern fn XIFreeDeviceInfo([*]XiDevice) void;

pub const SyncValue = extern struct { hi: i32, lo: u32 };
pub extern fn XSyncInitialize(*Display, *c_int, *c_int) c_int;
pub extern fn XSyncCreateCounter(*Display, SyncValue) Xid;
pub extern fn XSyncSetCounter(*Display, Xid, SyncValue) c_int;
pub extern fn XSyncDestroyCounter(*Display, Xid) c_int;
pub const Rectangle = extern struct { x: i16, y: i16, width: u16, height: u16 };
pub extern fn XShapeQueryExtension(*Display, *c_int, *c_int) c_int;
pub extern fn XShapeCombineRectangles(*Display, Xid, c_int, c_int, c_int, [*]Rectangle, c_int, c_int, c_int) void;
pub extern fn XShapeCombineMask(*Display, Xid, c_int, c_int, c_int, Xid, c_int) void;

pub extern fn xcb_connect([*:0]const u8, ?*c_int) ?*Connection;
pub extern fn xcb_disconnect(*Connection) void;
pub extern fn xcb_connection_has_error(*Connection) c_int;
pub extern fn xcb_get_file_descriptor(*Connection) c_int;
pub extern fn xcb_generate_id(*Connection) u32;
pub extern fn xcb_flush(*Connection) c_int;
pub extern fn xcb_get_maximum_request_length(*Connection) u32;
pub extern fn xcb_request_check(*Connection, Cookie) ?*anyopaque;
pub extern fn xcb_create_colormap_checked(*Connection, u8, u32, u32, u32) Cookie;
pub extern fn xcb_free_colormap(*Connection, u32) Cookie;
pub extern fn xcb_create_window_checked(*Connection, u8, u32, u32, i16, i16, u16, u16, u16, u16, u32, u32, ?*const anyopaque) Cookie;
pub extern fn xcb_destroy_window(*Connection, u32) Cookie;
pub extern fn xcb_destroy_window_checked(*Connection, u32) Cookie;
pub extern fn xcb_map_window_checked(*Connection, u32) Cookie;
pub extern fn xcb_configure_window_checked(*Connection, u32, u16, *const anyopaque) Cookie;
pub extern fn xcb_change_window_attributes_checked(*Connection, u32, u32, *const anyopaque) Cookie;
pub extern fn xcb_get_geometry(*Connection, u32) Cookie;
pub const Geometry = extern struct { response: u8, depth: u8, seq: u16, len: u32, root: u32, x: i16, y: i16, width: u16, height: u16, border: u16 };
pub extern fn xcb_get_geometry_reply(*Connection, Cookie, ?*?*anyopaque) ?*Geometry;
const Translation = extern struct { response: u8, same: u8, sequence: u16, length: u32, child: u32, x: i16, y: i16 };
extern fn xcb_translate_coordinates(*Connection, u32, u32, i16, i16) Cookie;
extern fn xcb_translate_coordinates_reply(*Connection, Cookie, ?*?*anyopaque) ?*Translation;
const Pointer = extern struct {
    response: u8,
    same: u8,
    sequence: u16,
    length: u32,
    root: u32,
    child: u32,
    root_x: i16,
    root_y: i16,
    x: i16,
    y: i16,
    mask: u16,
};
extern fn xcb_query_pointer(*Connection, u32) Cookie;
extern fn xcb_query_pointer_reply(*Connection, Cookie, ?*?*anyopaque) ?*Pointer;

/// A window may disappear between its last queued event and a query.
/// Checked XCB replies keep BadWindow away from Xlib's fatal error handler.
pub fn translate(c: *Connection, from: u32, to: u32, x: i32, y: i32) ?[2]i32 {
    const cookie = xcb_translate_coordinates(c, from, to, std.math.lossyCast(i16, x), std.math.lossyCast(i16, y));
    const reply = xcb_translate_coordinates_reply(c, cookie, null) orelse return null;
    defer free(reply);
    return if (reply.same != 0) .{ reply.x, reply.y } else null;
}
pub fn pointer(c: *Connection, win: u32, root: bool) ?[2]i32 {
    const reply = xcb_query_pointer_reply(c, xcb_query_pointer(c, win), null) orelse return null;
    defer free(reply);
    if (reply.same == 0) return null;
    return if (root) .{ reply.root_x, reply.root_y } else .{ reply.x, reply.y };
}
pub extern fn xcb_intern_atom(*Connection, u8, u16, [*]const u8) Cookie;
pub const IdReply = extern struct { response: u8, pad: u8, seq: u16, len: u32, id: u32 };
pub extern fn xcb_intern_atom_reply(*Connection, Cookie, ?*?*anyopaque) ?*IdReply;
pub extern fn xcb_get_atom_name(*Connection, u32) Cookie;
pub extern fn xcb_get_atom_name_reply(*Connection, Cookie, ?*?*anyopaque) ?*anyopaque;
pub extern fn xcb_get_atom_name_name(*anyopaque) [*]const u8;
pub extern fn xcb_get_atom_name_name_length(*anyopaque) c_int;
pub extern fn xcb_change_property_checked(*Connection, u8, u32, u32, u32, u8, u32, ?*const anyopaque) Cookie;
pub extern fn xcb_delete_property(*Connection, u32, u32) Cookie;
pub extern fn xcb_get_property(*Connection, u8, u32, u32, u32, u32, u32) Cookie;
pub const Property = extern struct {
    response: u8,
    format: u8,
    seq: u16,
    len: u32,
    kind: u32,
    after: u32,
    items: u32,
    pad: [12]u8,
    pub fn bytes(self: *Property) []u8 {
        const ptr: [*]u8 = @ptrCast(self);
        return ptr[32..][0..@min(@as(usize, self.items) * (self.format / 8), @as(usize, self.len) * 4)];
    }
    pub fn words(self: *Property) []const u32 {
        if (self.format != 32) return &.{};
        return std.mem.bytesAsSlice(u32, @as([]align(4) const u8, @alignCast(self.bytes())));
    }
};
pub extern fn xcb_get_property_reply(*Connection, Cookie, ?*?*anyopaque) ?*Property;
pub extern fn xcb_send_event_checked(*Connection, u8, u32, u32, *const anyopaque) Cookie;
pub extern fn xcb_convert_selection(*Connection, u32, u32, u32, u32, u32) Cookie;
pub extern fn xcb_get_selection_owner(*Connection, u32) Cookie;
pub extern fn xcb_get_selection_owner_reply(*Connection, Cookie, ?*?*anyopaque) ?*IdReply;
pub extern fn xcb_set_selection_owner_checked(*Connection, u32, u32, u32) Cookie;
pub extern fn xcb_poll_for_event(*Connection) ?*align(4) [32]u8;
pub extern fn free(?*anyopaque) void;
pub extern fn getpid() c_int;
pub extern fn getenv([*:0]const u8) ?[*:0]const u8;
pub const Poll = extern struct { fd: c_int, events: i16 = 1, revents: i16 = 0 };
pub extern fn poll([*]Poll, c_ulong, c_int) c_int;
const Timespec = extern struct { sec: c_long, nsec: c_long };
extern fn clock_gettime(c_int, *Timespec) c_int;

pub fn now() i64 {
    var ts: Timespec = undefined;
    if (clock_gettime(1, &ts) != 0) return 0;
    return ts.sec * std.time.ns_per_s + ts.nsec;
}

pub fn check(c: *Connection, cookie: Cookie) !void {
    if (xcb_request_check(c, cookie)) |err| {
        free(err);
        return error.X11RequestFailed;
    }
    if (xcb_connection_has_error(c) != 0) return error.Disconnected;
}
pub fn intern(c: *Connection, name: []const u8, only_existing: bool) !u32 {
    if (name.len > 65535) return error.AtomNameTooLong;
    const r = xcb_intern_atom_reply(c, xcb_intern_atom(c, @intFromBool(only_existing), @intCast(name.len), name.ptr), null) orelse return error.AtomFailed;
    defer free(r);
    return r.id;
}
pub fn owner(c: *Connection, selection: u32) !u32 {
    const r = xcb_get_selection_owner_reply(c, xcb_get_selection_owner(c, selection), null) orelse return error.SelectionFailed;
    defer free(r);
    return r.id;
}
pub fn property(c: *Connection, w: u32, atom: u32, kind: u32, delete: bool) ?*Property {
    return xcb_get_property_reply(c, xcb_get_property(c, @intFromBool(delete), w, atom, kind, 0, 0x1fffffff), null);
}
pub fn change(c: *Connection, w: u32, atom: u32, kind: u32, comptime T: type, values: []const T) !void {
    if (values.len > std.math.maxInt(u32) or values.len * @sizeOf(T) + 28 > @as(usize, xcb_get_maximum_request_length(c)) * 4) return error.PropertyTooLarge;
    try check(c, xcb_change_property_checked(c, 0, w, atom, kind, @bitSizeOf(T), @intCast(values.len), values.ptr));
}
pub fn message(c: *Connection, destination: u32, w: u32, mask: u32, atom: u32, data: [5]u32) !void {
    const msg = extern struct {
        kind: u8 = 33,
        format: u8 = 32,
        seq: u16 = 0,
        window: u32,
        atom: u32,
        data: [5]u32,
    }{ .window = w, .atom = atom, .data = data };
    try check(c, xcb_send_event_checked(c, 0, destination, mask, &msg));
}
pub const Atoms = struct {
    WM_PROTOCOLS: u32,
    WM_DELETE_WINDOW: u32,
    WM_CHANGE_STATE: u32,
    _NET_WM_STATE: u32,
    _NET_WM_STATE_FOCUSED: u32,
    _NET_WM_STATE_FULLSCREEN: u32,
    _NET_WM_STATE_HIDDEN: u32,
    _NET_WM_STATE_MAXIMIZED_VERT: u32,
    _NET_WM_STATE_MAXIMIZED_HORZ: u32,
    _NET_WM_STATE_MODAL: u32,
    _NET_WM_WINDOW_TYPE: u32,
    _NET_WM_WINDOW_TYPE_DIALOG: u32,
    _NET_WM_WINDOW_TYPE_NOTIFICATION: u32,
    _NET_WM_PID: u32,
    _NET_WM_ICON: u32,
    _NET_WM_NAME: u32,
    _NET_WM_SYNC_REQUEST: u32,
    _NET_WM_SYNC_REQUEST_COUNTER: u32,
    _NET_ACTIVE_WINDOW: u32,
    _NET_MOVERESIZE_WINDOW: u32,
    _NET_WM_MOVERESIZE: u32,
    _NET_CLIENT_LIST_STACKING: u32,
    _NET_SUPPORTED: u32,
    _NET_SUPPORTING_WM_CHECK: u32,
    _NET_WM_CM_OWNER: u32,
    _GTK_SHOW_WINDOW_MENU: u32,
    _GTK_FRAME_EXTENTS: u32,
    _GTK_EDGE_CONSTRAINTS: u32,
    _MOTIF_WM_HINTS: u32,
    XdndAware: u32,
    XdndEnter: u32,
    XdndPosition: u32,
    XdndStatus: u32,
    XdndLeave: u32,
    XdndDrop: u32,
    XdndFinished: u32,
    XdndSelection: u32,
    XdndTypeList: u32,
    XdndActionCopy: u32,
    XDND_DATA: u32,
    @"text/uri-list": u32,
    @"text/plain;charset=utf-8": u32,
    @"text/plain;charset=UTF-8": u32,
    @"text/plain": u32,
    UTF8_STRING: u32,
    TEXT: u32,
    CLIPBOARD: u32,
    CLIPBOARD_MANAGER: u32,
    SAVE_TARGETS: u32,
    TARGETS: u32,
    INCR: u32,
    ARBOARD_CLIPBOARD: u32,

    pub fn init(c: *Connection) !Atoms {
        const names = @typeInfo(Atoms).@"struct".field_names;
        var requests: [names.len]Cookie = undefined;
        for (names, 0..) |name, i| requests[i] = xcb_intern_atom(c, 0, @intCast(name.len), name.ptr);
        var atoms: Atoms = undefined;
        inline for (names, 0..) |name, i| {
            const reply = xcb_intern_atom_reply(c, requests[i], null) orelse return error.AtomFailed;
            @field(atoms, name) = reply.id;
            free(reply);
        }
        return atoms;
    }
    pub fn text(self: *const Atoms) [6]u32 {
        return .{ self.UTF8_STRING, self.@"text/plain;charset=utf-8", self.@"text/plain;charset=UTF-8", 31, self.TEXT, self.@"text/plain" };
    }
};
