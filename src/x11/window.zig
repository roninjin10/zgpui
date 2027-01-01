//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/window.rs.
//! The platform handle owns one reference. Event dispatch pins the native
//! state across reentrant callbacks, including destruction of the last handle.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const g = @import("../geometry.zig");
const k = @import("../keystroke.zig");
const a11y = @import("../a11y.zig");
const input = @import("../interactive.zig");
const handles = @import("../platform/window.zig");
const n = @import("native.zig");
const ime = @import("xim_handler.zig");
const Client = @import("client.zig").State;
const Display = @import("display.zig").X11Display;
const Cursor = @import("../style.zig").CursorStyle;
const Allocator = std.mem.Allocator;
const root_mask = (1 << 19) | (1 << 20);
const event_mask = (1 << 15) | (1 << 16) | (1 << 17) | (1 << 21) | (1 << 22) | 3;

/// Borrowed native handles. The optional DRI3 device descriptor is valid
/// only during create. The renderer can duplicate it to retain the hint.
pub const Surface = struct {
    display: *n.Display,
    connection: *n.Connection,
    screen: i32,
    window: u32,
    visual_id: u32,
    size: p.DeviceSize,
    bgr: bool,
    transparent: bool = false,
    device_fd: ?i32 = null,
};
/// A successful create transfers renderer ownership. Destroy releases all
/// surface resources before the X window and its connection are destroyed.
pub const Renderer = struct {
    context: *anyopaque,
    destroy: *const fn (*anyopaque) void,
    resize: *const fn (*anyopaque, p.DeviceSize) void,
    transparency: *const fn (*anyopaque, bool) void,
    draw: *const fn (*anyopaque, *const p.Scene) t.DrawOutcome,
    atlas: *const fn (*anyopaque) p.PlatformAtlas,
    max_texture_size: u32,
    dual_source_blending: bool = false,
    /// Re-query when the renderer can switch adapters after device loss.
    query_dual_source_blending: ?*const fn (*anyopaque) bool = null,
    needs_redraw: ?*const fn (*anyopaque) bool = null,
    device_lost: ?*const fn (*anyopaque) bool = null,
    recover: ?*const fn (*anyopaque, Surface) anyerror!void = null,
    gpu_specs: ?*const fn (*anyopaque) anyerror!?p.GpuSpecs = null,
    render_to_image: ?*const fn (*anyopaque, *const p.Scene) anyerror!p.BgraImage = null,
};
pub const RendererFactory = struct {
    context: ?*anyopaque = null,
    create: *const fn (?*anyopaque, Surface) anyerror!Renderer,
};
/// Linux accessibility transport. init and update consume their payloads.
pub const Accessibility = struct {
    context: *anyopaque,
    init: *const fn (*anyopaque, u32, p.A11yCallbacks) void,
    update: *const fn (*anyopaque, u32, a11y.TreeUpdate) void,
    focus: *const fn (*anyopaque, u32, bool) void,
    bounds: *const fn (*anyopaque, u32, [4]f64, [4]f64) void,
    destroy: *const fn (*anyopaque, u32) void,
};
const Callbacks = struct {
    frame: p.Slot(p.FrameCallback) = .{},
    input: p.Slot(p.InputCallback) = .{},
    active: p.Slot(p.BoolCallback) = .{},
    visible: p.Slot(p.VisibilityCallback) = .{},
    hover: p.Slot(p.BoolCallback) = .{},
    resize: p.Slot(p.ResizeCallback) = .{},
    moved: p.Slot(p.VoidCallback) = .{},
    should_close: p.Slot(p.PredicateCallback) = .{},
    close: p.Slot(p.VoidCallback) = .{},
    appearance: p.Slot(p.VoidCallback) = .{},
    buttons: p.Slot(p.VoidCallback) = .{},
    display: p.Slot(p.VoidCallback) = .{},
    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
};

pub const WmState = struct {
    active: bool = false,
    hidden: bool = false,
    fullscreen: bool = false,
    vertical: bool = false,
    horizontal: bool = false,
    pub fn parse(atoms: *const n.Atoms, words: []const u32) WmState {
        var state: WmState = .{};
        for (words) |atom| {
            if (atom == atoms._NET_WM_STATE_HIDDEN) state.hidden = true;
            if (atom == atoms._NET_WM_STATE_FOCUSED) state.active = true;
            if (atom == atoms._NET_WM_STATE_FULLSCREEN) state.fullscreen = true;
            if (atom == atoms._NET_WM_STATE_MAXIMIZED_VERT) state.vertical = true;
            if (atom == atoms._NET_WM_STATE_MAXIMIZED_HORZ) state.horizontal = true;
        }
        return state;
    }
    pub fn maximized(self: WmState) bool {
        return self.vertical and self.horizontal;
    }
    pub fn visibility(self: WmState, mapped: bool, obscured: bool) t.WindowVisibility {
        return if (mapped and !obscured and !self.hidden) .visible else .hidden;
    }
    pub fn tiling(self: WmState, edges: ?u32) t.Tiling {
        if (self.fullscreen) return .tiled();
        if (edges) |mask| return .{ .top = mask & 1 != 0, .right = mask & 4 != 0, .bottom = mask & 16 != 0, .left = mask & 64 != 0 };
        return .{ .top = self.vertical, .bottom = self.vertical, .left = self.horizontal, .right = self.horizontal };
    }
    pub fn insets(self: WmState, edges: ?u32, dp: u32) [4]u32 {
        const tiled = self.tiling(edges);
        return .{ if (tiled.left) 0 else dp, if (tiled.right) 0 else dp, if (tiled.top) 0 else dp, if (tiled.bottom) 0 else dp };
    }
};
fn minSizeHints(minimum: ?p.Size, scale: f32, maximum: u32) [18]u32 {
    var hints: [18]u32 = @splat(0);
    hints[0] = 1 << 5;
    hints[7] = maximum;
    hints[8] = maximum;
    if (minimum) |size| {
        const min = size.toDevicePixels(scale);
        hints[0] |= 1 << 4;
        hints[5] = @intCast(@max(0, min.width.value));
        hints[6] = @intCast(@max(0, min.height.value));
    }
    return hints;
}
fn extent(c: *n.Connection, w: u32) !p.DeviceSize {
    const reply = n.xcb_get_geometry_reply(c, n.xcb_get_geometry(c, w), null) orelse return error.GeometryUnavailable;
    defer n.free(reply);
    return .init(.init(reply.width), .init(reply.height));
}
fn selectEvents(client: *Client, id: u32) !void {
    var pointer = [_]u8{ 0xf0, 1, 0, if (client.gestures) 0x38 else 0 };
    var devices = [_]u8{ 2, 8 };
    var masks = [_]n.XiMask{ .{ .device = 1, .len = pointer.len, .bytes = &pointer }, .{ .device = 0, .len = devices.len, .bytes = &devices } };
    if (n.XISelectEvents(client.d, id, &masks, 2) != 0) return error.SelectInputFailed;
    _ = n.XFlush(client.d);
}
pub const Window = struct {
    client: *Client,
    id: u32,
    handle: t.WindowId,
    screen: *Display,
    visual: u32,
    colormap: u32,
    refs: usize = 1,
    attached: bool = false,
    destroyed: bool = false,
    closing: bool = false,
    frame: p.Bounds,
    title: []const u8 = "",
    appearance: t.WindowAppearance,
    background: t.WindowBackgroundAppearance = .@"opaque",
    decorations: t.WindowDecorations = .server,
    wm: WmState = .{},
    edges: ?u32 = null,
    insets: [4]u32 = @splat(0),
    allow_move: bool,
    hovered: bool = false,
    mapped: bool = false,
    obscured: bool = false,
    visible: t.WindowVisibility = .hidden,
    redraw: bool = false,
    exposed: bool = false,
    next_frame: ?i64 = null,
    parent: ?u32 = null,
    cursor: Cursor = .arrow,
    callbacks: Callbacks = .{},
    handler: @import("../input/slot.zig").HandlerSlot(p.AnyInputHandler) = .{},
    xim: ime.XimHandler,
    renderer: Renderer,
    counter: n.Xid,
    pending_sync: ?n.SyncValue = null,
    accessibility: bool = false,

    pub fn create(client: *Client, handle: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
        if (params.kind == .anchored_popup) return error.PopupNotSupported;
        const a = client.a;
        const d = client.d;
        const c = client.c;
        const idx = if (params.display_id) |did| std.math.cast(usize, did.toU64()) orelse return error.InvalidDisplay else client.primary;
        if (idx >= client.screens.len) return error.InvalidDisplay;
        const screen = &client.screens[idx];
        const win = try a.create(Window);
        errdefer a.destroy(win);
        const id = n.xcb_generate_id(c);
        var visual_info: n.Visual = undefined;
        const argb = n.XMatchVisualInfo(d, screen.screen, 32, 4, &visual_info) != 0 and visual_info.red == 0xff0000 and visual_info.green == 0xff00 and visual_info.blue == 0xff;
        const visual: u32 = @intCast(if (argb) visual_info.id else n.XVisualIDFromVisual(n.XDefaultVisual(d, screen.screen)));
        const depth: u8 = @intCast(if (argb) visual_info.depth else n.XDefaultDepth(d, screen.screen));
        const colormap: u32 = if (argb) n.xcb_generate_id(c) else @intCast(n.XDefaultColormap(d, screen.screen));
        if (argb) try n.check(c, n.xcb_create_colormap_checked(c, 0, colormap, screen.root, visual));
        errdefer if (argb) {
            _ = n.xcb_free_colormap(c, colormap);
        };
        var device = params.window_bounds.getBounds().toDevicePixels(client.scale);
        if (device.size.width.value <= 0 or device.size.height.value <= 0) device.size = .init(.init(800), .init(600));
        const attributes = [_]u32{ 0, @intFromBool(params.kind == .pop_up), event_mask, colormap };
        try n.check(c, n.xcb_create_window_checked(
            c,
            depth,
            id,
            screen.root,
            std.math.lossyCast(i16, device.origin.x.value),
            std.math.lossyCast(i16, device.origin.y.value),
            std.math.lossyCast(u16, device.size.width.value),
            std.math.lossyCast(u16, device.size.height.value),
            0,
            1,
            visual,
            (1 << 3) | (1 << 9) | (1 << 11) | (1 << 13),
            &attributes,
        ));
        errdefer {
            _ = n.xcb_destroy_window(c, id);
            _ = n.xcb_flush(c);
        }
        const atoms = &client.atoms;
        try n.change(c, id, atoms._NET_WM_PID, 6, u32, &.{@intCast(n.getpid())});
        try n.change(c, id, atoms.XdndAware, 4, u32, &.{5});
        if (params.kind == .pop_up) try n.change(c, id, atoms._NET_WM_WINDOW_TYPE, 4, u32, &.{atoms._NET_WM_WINDOW_TYPE_NOTIFICATION});
        if (params.kind == .dialog or params.kind == .floating) {
            if (client.focused) |parent| try n.change(c, id, 68, 33, u32, &.{parent});
        }
        if (params.kind == .dialog) {
            try n.change(c, id, atoms._NET_WM_WINDOW_TYPE, 4, u32, &.{atoms._NET_WM_WINDOW_TYPE_DIALOG});
            try n.change(c, id, atoms._NET_WM_STATE, 4, u32, &.{atoms._NET_WM_STATE_MODAL});
        }
        try n.change(c, id, atoms.WM_PROTOCOLS, 4, u32, &.{ atoms.WM_DELETE_WINDOW, atoms._NET_WM_SYNC_REQUEST });
        const counter = n.XSyncCreateCounter(d, .{ .hi = 0, .lo = 0 });
        if (counter == 0) return error.SyncCounterFailed;
        errdefer _ = n.XSyncDestroyCounter(d, counter);
        _ = n.XFlush(d);
        try n.change(c, id, atoms._NET_WM_SYNC_REQUEST_COUNTER, 6, u32, &.{@intCast(counter)});
        try selectEvents(client, id);
        const surface = Surface{
            .display = d,
            .connection = c,
            .screen = screen.screen,
            .window = id,
            .visual_id = visual,
            .size = try extent(c, id),
            .bgr = client.bgr,
            .device_fd = client.gpu_fd,
        };
        const factory = client.options.renderer;
        const renderer = try factory.create(factory.context, surface);
        errdefer renderer.destroy(renderer.context);
        client.closeGpuHint();
        const hints = minSizeHints(params.window_min_size, client.scale, renderer.max_texture_size);
        try n.change(c, id, 40, 41, u32, &hints);
        if (params.icon) |icon| {
            const pixels = icon.pixels.asRef();
            const words = try a.alloc(u32, pixels.len / 4 + 2);
            defer a.free(words);
            words[0] = @intCast(icon.size.width.value);
            words[1] = @intCast(icon.size.height.value);
            for (words[2..], 0..) |*pixel, i| pixel.* = std.mem.readInt(u32, pixels[i * 4 ..][0..4], .little);
            try n.change(c, id, atoms._NET_WM_ICON, 6, u32, words);
        }
        win.* = .{
            .client = client,
            .handle = handle,
            .id = id,
            .screen = screen,
            .visual = visual,
            .colormap = if (argb) colormap else 0,
            .counter = counter,
            .renderer = renderer,
            .frame = device.toPixels(client.scale),
            .appearance = client.options.appearance,
            .allow_move = params.kind != .pop_up and screen.supports_move,
            .parent = if (params.kind == .dialog) client.focused else null,
            .xim = .{ .allocator = a },
        };
        errdefer win.xim.deinit();
        if (client.im) |im| {
            const mask = win.xim.attach(im, id);
            if (mask != 0) try n.check(c, n.xcb_change_window_attributes_checked(c, id, 1 << 11, &[_]u32{event_mask | @as(u32, @intCast(mask))}));
        }
        const backend = X11Window{ .w = win };
        errdefer a.free(win.title);
        if (params.titlebar) |bar| if (bar.title) |title| try backend.setTitle(title.asStr());
        if (params.app_id) |app| backend.setAppId(app.asStr());
        win.readState();
        try client.windows.put(a, id, win);
        errdefer _ = client.windows.remove(id);
        const adapter = try p.PlatformWindow.initOwned(a, backend);
        win.attached = true;
        client.retain();
        return adapter;
    }
    pub fn retain(self: *Window) void {
        self.refs += 1;
    }
    pub fn release(self: *Window) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const client = self.client;
        if (self.accessibility) if (client.options.accessibility) |acc| acc.destroy(acc.context, self.id);
        self.callbacks.deinit();
        self.handler.deinit();
        self.xim.deinit();
        self.renderer.destroy(self.renderer.context);
        _ = n.XSyncDestroyCounter(client.d, self.counter);
        _ = n.XFlush(client.d);
        if (!self.destroyed) n.check(client.c, n.xcb_destroy_window_checked(client.c, self.id)) catch |err| client.report(err);
        if (self.colormap != 0) _ = n.xcb_free_colormap(client.c, self.colormap);
        _ = n.xcb_flush(client.c);
        client.a.free(self.title);
        client.a.destroy(self);
        client.release();
    }
    pub fn close(self: *Window) void {
        if (self.closing) return;
        self.closing = true;
        while (true) {
            var iter = self.client.windows.valueIterator();
            const child = while (iter.next()) |slot| {
                if (slot.*.parent == self.id and !slot.*.closing) break slot.*;
            } else break;
            child.retain();
            child.close();
            child.release();
        }
        _ = self.callbacks.close.invokeOnce(.{});
    }
    pub fn blocked(self: *Window) bool {
        var iter = self.client.windows.valueIterator();
        while (iter.next()) |slot| if (slot.*.parent == self.id and !slot.*.closing) return true;
        return false;
    }
    pub fn edit(self: *Window, edit_value: ime.Edit) void {
        if (!self.attached or self.blocked()) return;
        var handler = self.handler.borrow() orelse return;
        defer handler.finish(self.attached);
        self.client.options.input.edit(handler.value, edit_value) catch |err| self.client.report(err);
    }
    pub fn updateSpot(self: *Window) void {
        var handler = self.handler.borrow() orelse return;
        defer handler.finish(self.attached);
        const bounds = self.client.options.input.area(handler.value) orelse return;
        if (!handler.current() or !self.attached) return;
        self.xim.position(bounds, self.client.scale);
    }
    pub fn dispatch(self: *Window, value: input.PlatformInput) void {
        if (!self.attached or self.blocked()) return;
        if (self.callbacks.input.invoke(.{&value})) |result| if (!result.propagate) return;
        if (value == .key_down) {
            const key = value.key_down.keystroke;
            if (!key.modifiers.control and !key.modifiers.alt and !key.modifiers.platform and !key.modifiers.function)
                self.edit(.{ .insert = key.key_char orelse return });
        }
    }
    pub fn updateVisibility(self: *Window) void {
        const next = self.wm.visibility(self.mapped, self.obscured);
        if (self.visible == next) return;
        self.visible = next;
        self.next_frame = if (next == .visible) n.now() else null;
        _ = self.callbacks.visible.invoke(.{next});
    }
    pub fn refresh(self: *Window, at: i64, present: bool) void {
        if (!self.attached) return;
        if (self.visible != .visible) {
            self.redraw = true;
            return;
        }
        if (self.callbacks.frame.value == null) return;
        const force = self.redraw;
        self.redraw = false;
        _ = self.callbacks.frame.invoke(.{.{ .force_render = force, .require_presentation = present, .signal_at = .fromNanoseconds(at), .signal_source = if (present) .native_callback else .local_schedule }});
    }
    fn urgent(self: *Window, on: bool) void {
        var data: [9]u32 = @splat(0);
        if (n.property(self.client.c, self.id, 35, 35, false)) |prop| {
            defer n.free(prop);
            const words = prop.words();
            const len = @min(words.len, data.len);
            @memcpy(data[0..len], words[0..len]);
        }
        if (on) data[0] |= 256 else data[0] &= ~@as(u32, 256);
        self.change(35, 35, &data);
    }
    fn change(self: *Window, atom: u32, kind: u32, words: []const u32) void {
        n.change(self.client.c, self.id, atom, kind, u32, words) catch |err| self.client.report(err);
    }
    fn readState(self: *Window) void {
        const prop = n.property(self.client.c, self.id, self.client.atoms._NET_WM_STATE, 4, false) orelse return;
        defer n.free(prop);
        const old = self.wm;
        self.wm = WmState.parse(&self.client.atoms, prop.words());
        if (self.wm.active and !old.active) self.urgent(false);
        if (old.maximized() != self.wm.maximized()) _ = self.callbacks.moved.invoke(.{});
        if (old.fullscreen != self.wm.fullscreen) _ = self.callbacks.resize.invoke(.{ self.frame.size, self.client.scale });
        self.updateVisibility();
    }
    pub fn property(self: *Window, atom: u32) void {
        if (atom == self.client.atoms._NET_WM_STATE) self.readState() else if (atom == self.client.atoms._GTK_EDGE_CONSTRAINTS) {
            const prop = n.property(self.client.c, self.id, atom, 6, false) orelse return;
            defer n.free(prop);
            self.edges = if (prop.words().len > 0) prop.words()[0] else null;
        }
    }
    pub fn configure(self: *Window, e: *const n.Event) !void {
        const old = self.frame;
        const shape = e.structure;
        const scale = self.client.scale;
        const origin: ?[2]i32 = if (shape.h.synthetic != 0) .{ shape.x, shape.y } else n.translate(self.client.c, self.id, self.screen.root, 0, 0);
        if (origin) |point| self.frame.origin = @import("event.zig").positionAt(@floatFromInt(point[0]), @floatFromInt(point[1]), scale);
        self.frame.size = .init(g.px(@as(f32, @floatFromInt(shape.width)) / scale), g.px(@as(f32, @floatFromInt(shape.height)) / scale));
        self.renderer.resize(self.renderer.context, try extent(self.client.c, self.id));
        if (self.pending_sync) |value| {
            _ = n.XSyncSetCounter(self.client.d, self.counter, value);
            self.pending_sync = null;
        }
        if (!old.size.eql(self.frame.size)) _ = self.callbacks.resize.invoke(.{ self.frame.size, scale }) else if (!old.origin.eql(self.frame.origin)) _ = self.callbacks.moved.invoke(.{});
    }
    fn send(self: *Window, atom: u32, data: [5]u32) !void {
        try n.message(self.client.c, self.screen.root, self.id, root_mask, atom, data);
    }
    fn wmMessage(self: *Window, atom: u32, data: [5]u32) void {
        self.send(atom, data) catch |err| self.client.report(err);
    }
    fn pointer(self: *Window, root: bool) ?[2]i32 {
        return n.pointer(self.client.c, self.id, root);
    }
    fn moveResize(self: *Window, direction: u32) void {
        _ = n.XUngrabPointer(self.client.d, 0);
        _ = n.XFlush(self.client.d);
        const pos = self.pointer(true) orelse return;
        self.wmMessage(self.client.atoms._NET_WM_MOVERESIZE, .{ @bitCast(pos[0]), @bitCast(pos[1]), direction, 0, 0 });
    }
};

/// Concrete p.PlatformWindow backend. The platform handle is its sole owner.
pub const X11Window = struct {
    w: *Window,
    pub fn deinit(self: *X11Window) void {
        const w = self.w;
        w.attached = false;
        w.client.remove(w.id);
        w.close();
        w.release();
    }
    pub fn windowHandle(self: X11Window) !handles.NativeWindowHandle {
        return .{ .x11 = .{ .window = self.w.id, .visual_id = self.w.visual } };
    }
    pub fn displayHandle(self: X11Window) !handles.NativeDisplayHandle {
        return .{ .x11 = .{ .display = self.w.client.d, .screen = self.w.screen.screen } };
    }
    pub fn bounds(self: X11Window) p.Bounds {
        return self.w.frame;
    }
    pub fn isMaximized(self: X11Window) bool {
        return self.w.wm.maximized();
    }
    pub fn windowBounds(self: X11Window) t.WindowBounds {
        return if (self.isMaximized()) .{ .maximized = self.bounds() } else .{ .windowed = self.bounds() };
    }
    pub fn innerWindowBounds(self: X11Window) t.WindowBounds {
        if (self.isMaximized()) return self.windowBounds();
        var b = self.bounds();
        var offsets: [4]f32 = undefined;
        for (self.w.insets, &offsets) |dp, *v| v.* = @as(f32, @floatFromInt(dp)) / self.scaleFactor();
        b.origin.x.value += offsets[0];
        b.origin.y.value += offsets[2];
        b.size.width.value -= offsets[0] + offsets[1];
        b.size.height.value -= offsets[2] + offsets[3];
        return .{ .windowed = b };
    }
    pub fn contentSize(self: X11Window) p.Size {
        return self.w.frame.size;
    }
    pub fn resize(self: X11Window, size: p.Size) !void {
        const dp = size.toDevicePixels(self.scaleFactor());
        const values = [_]u32{ @intCast(@max(dp.width.value, 1)), @intCast(@max(dp.height.value, 1)) };
        try n.check(self.w.client.c, n.xcb_configure_window_checked(self.w.client.c, self.w.id, 12, &values));
    }
    pub fn setBounds(self: X11Window, frame: p.Bounds, _: ?t.DisplayId) !void {
        if (self.isMaximized() or self.isFullscreen()) return;
        const dp = frame.toDevicePixels(self.scaleFactor());
        const values = [_]u32{ @bitCast(dp.origin.x.value), @bitCast(dp.origin.y.value), @intCast(@max(dp.size.width.value, 1)), @intCast(@max(dp.size.height.value, 1)) };
        if (self.w.allow_move and self.w.mapped) try self.w.send(self.w.client.atoms._NET_MOVERESIZE_WINDOW, .{0x1f0a} ++ values) else try n.check(self.w.client.c, n.xcb_configure_window_checked(self.w.client.c, self.w.id, 15, &values));
    }
    pub fn scaleFactor(self: X11Window) f32 {
        return self.w.client.scale;
    }
    pub fn appearance(self: X11Window) t.WindowAppearance {
        return self.w.appearance;
    }
    pub fn display(self: X11Window) ?p.PlatformDisplay {
        return self.w.client.monitors[@intCast(self.w.screen.screen)];
    }
    pub fn mousePosition(self: X11Window) p.Point {
        const pt = self.w.pointer(false) orelse return .{};
        return @import("event.zig").positionAt(@floatFromInt(pt[0]), @floatFromInt(pt[1]), self.scaleFactor());
    }
    pub fn modifiers(self: X11Window) k.Modifiers {
        return self.w.client.modifiers;
    }
    pub fn capslock(self: X11Window) k.Capslock {
        return self.w.client.capslock;
    }
    pub fn setTextInputConfiguration(_: X11Window, _: @import("../input.zig").TextInputConfiguration) void {}
    pub fn setInputHandler(self: X11Window, handler: p.AnyInputHandler) void {
        self.w.handler.replace(handler);
    }
    pub fn takeInputHandler(self: X11Window) ?p.AnyInputHandler {
        return self.w.handler.take();
    }
    /// X11 has no native prompt protocol. GPUI supplies its own prompt.
    pub fn prompt(_: X11Window, _: t.PromptLevel, _: []const u8, _: ?[]const u8, _: []const t.PromptButton) ?p.PromptTask {
        return null;
    }
    pub fn activate(self: X11Window) void {
        self.w.wmMessage(self.w.client.atoms._NET_ACTIVE_WINDOW, .{ 1, 0, 0, 0, 0 });
    }
    pub fn requestAttention(self: X11Window) void {
        if (!self.isActive()) self.w.urgent(true);
    }
    pub fn isActive(self: X11Window) bool {
        return self.w.wm.active;
    }
    pub fn visibility(self: X11Window) t.WindowVisibility {
        return self.w.visible;
    }
    pub fn isHovered(self: X11Window) bool {
        return self.w.hovered;
    }
    pub fn getTitle(self: X11Window) []const u8 {
        return self.w.title;
    }
    pub fn setTitle(self: X11Window, title: []const u8) !void {
        const s = self.w.client;
        const copy = try s.a.dupe(u8, title);
        errdefer s.a.free(copy);
        try n.change(s.c, self.w.id, 39, 31, u8, title);
        try n.change(s.c, self.w.id, s.atoms._NET_WM_NAME, s.atoms.UTF8_STRING, u8, title);
        s.a.free(self.w.title);
        self.w.title = copy;
    }
    pub fn setAppId(self: X11Window, name: []const u8) void {
        const s = self.w.client;
        const class = std.mem.concat(s.a, u8, &.{ name, "\x00", name, "\x00" }) catch |err| return s.report(err);
        defer s.a.free(class);
        n.change(s.c, self.w.id, 67, 31, u8, class) catch |err| s.report(err);
    }
    pub fn mapWindow(self: X11Window) !void {
        try n.check(self.w.client.c, n.xcb_map_window_checked(self.w.client.c, self.w.id));
    }
    pub fn backgroundAppearance(self: X11Window) t.WindowBackgroundAppearance {
        return self.w.background;
    }
    pub fn setBackgroundAppearance(self: X11Window, value: t.WindowBackgroundAppearance) void {
        self.w.background = value;
        self.w.renderer.transparency(self.w.renderer.context, value != .@"opaque");
    }
    pub fn minimize(self: X11Window) void {
        self.w.wmMessage(self.w.client.atoms.WM_CHANGE_STATE, .{ 3, 0, 0, 0, 0 });
    }
    pub fn zoom(self: X11Window) !void {
        const atoms = &self.w.client.atoms;
        try self.w.send(atoms._NET_WM_STATE, .{ 2, atoms._NET_WM_STATE_MAXIMIZED_VERT, atoms._NET_WM_STATE_MAXIMIZED_HORZ, 1, 0 });
    }
    pub fn toggleFullscreen(self: X11Window) !void {
        const atoms = &self.w.client.atoms;
        try self.w.send(atoms._NET_WM_STATE, .{ 2, atoms._NET_WM_STATE_FULLSCREEN, 0, 1, 0 });
    }
    pub fn isFullscreen(self: X11Window) bool {
        return self.w.wm.fullscreen;
    }
    pub fn onRequestFrame(self: X11Window, cb: p.FrameCallback) void {
        self.w.callbacks.frame.replace(cb);
    }
    pub fn onInput(self: X11Window, cb: p.InputCallback) void {
        self.w.callbacks.input.replace(cb);
    }
    pub fn onActiveStatusChange(self: X11Window, cb: p.BoolCallback) void {
        self.w.callbacks.active.replace(cb);
    }
    pub fn onVisibilityChange(self: X11Window, cb: p.VisibilityCallback) void {
        self.w.callbacks.visible.replace(cb);
    }
    pub fn onHoverStatusChange(self: X11Window, cb: p.BoolCallback) void {
        self.w.callbacks.hover.replace(cb);
    }
    pub fn onResize(self: X11Window, cb: p.ResizeCallback) void {
        self.w.callbacks.resize.replace(cb);
    }
    pub fn onMoved(self: X11Window, cb: p.VoidCallback) void {
        self.w.callbacks.moved.replace(cb);
    }
    pub fn onDisplayChanged(self: X11Window, cb: p.VoidCallback) void {
        self.w.callbacks.display.replace(cb);
    }
    pub fn onShouldClose(self: X11Window, cb: p.PredicateCallback) void {
        self.w.callbacks.should_close.replace(cb);
    }
    pub fn onClose(self: X11Window, cb: p.VoidCallback) void {
        self.w.callbacks.close.replace(cb);
    }
    pub fn onAppearanceChanged(self: X11Window, cb: p.VoidCallback) void {
        self.w.callbacks.appearance.replace(cb);
    }
    pub fn onButtonLayoutChanged(self: X11Window, cb: p.VoidCallback) void {
        self.w.callbacks.buttons.replace(cb);
    }
    pub fn draw(self: X11Window, scene: *const p.Scene) t.DrawOutcome {
        const w = self.w;
        const r = w.renderer;
        if (r.device_lost != null and r.device_lost.?(r.context)) {
            w.redraw = true;
            const recover = r.recover orelse return .deferred;
            recover(r.context, .{
                .display = w.client.d,
                .connection = w.client.c,
                .window = w.id,
                .screen = w.screen.screen,
                .visual_id = w.visual,
                .bgr = w.client.bgr,
                .size = extent(w.client.c, w.id) catch w.frame.size.toDevicePixels(w.client.scale),
                .transparent = w.background != .@"opaque",
            }) catch |err| {
                w.client.report(err);
                return .deferred;
            };
            // Recovery may only have started its backoff. Even when the
            // device was replaced, the old scene's atlas entries are stale.
            return .deferred;
        }
        const outcome = r.draw(r.context, scene);
        if (outcome == .deferred or (r.needs_redraw != null and r.needs_redraw.?(r.context))) w.redraw = true;
        return outcome;
    }
    pub fn scheduleFrame(self: X11Window) !void {
        self.w.redraw = true;
    }
    pub fn spriteAtlas(self: X11Window) p.PlatformAtlas {
        return self.w.renderer.atlas(self.w.renderer.context);
    }
    pub fn renderToImage(self: X11Window, scene: *const p.Scene) !p.BgraImage {
        const f = self.w.renderer.render_to_image orelse return error.ReadbackUnavailable;
        return f(self.w.renderer.context, scene);
    }
    pub fn isSubpixelRenderingSupported(self: X11Window) bool {
        const r = self.w.renderer;
        return if (r.query_dual_source_blending) |query| query(r.context) else r.dual_source_blending;
    }
    pub fn gpuSpecs(self: X11Window) !?p.GpuSpecs {
        const f = self.w.renderer.gpu_specs orelse return null;
        return f(self.w.renderer.context);
    }
    pub fn showWindowMenu(self: X11Window, position: p.Point) void {
        const w = self.w;
        _ = n.XUngrabPointer(w.client.d, 0);
        _ = n.XFlush(w.client.d);
        const point = position.toDevicePixels(w.client.scale);
        const root = n.translate(w.client.c, w.id, w.screen.root, point.x.value, point.y.value) orelse return;
        w.wmMessage(w.client.atoms._GTK_SHOW_WINDOW_MENU, .{ 1, @bitCast(root[0]), @bitCast(root[1]), 0, 0 });
    }
    pub fn startWindowMove(self: X11Window) void {
        self.w.moveResize(8);
    }
    pub fn startWindowResize(self: X11Window, edge: t.ResizeEdge) void {
        self.w.moveResize((@as(u32, @backingInt(edge)) + 1) % 8);
    }
    pub fn windowDecorations(self: X11Window) t.Decorations {
        if (!self.w.screen.client_decorations or self.w.decorations == .server) return .server;
        return .{ .client = .{ .tiling = self.w.wm.tiling(self.w.edges) } };
    }
    pub fn requestDecorations(self: X11Window, mode: t.WindowDecorations) void {
        const w = self.w;
        const atom = w.client.atoms._MOTIF_WM_HINTS;
        const enabled = mode == .client and w.screen.client_decorations;
        n.change(w.client.c, w.id, atom, atom, u32, &.{ 2, 0, @intFromBool(!enabled), 0, 0 }) catch |err| return w.client.report(err);
        w.decorations = if (enabled) .client else .server;
        self.setBackgroundAppearance(w.background);
        _ = w.callbacks.appearance.invoke(.{});
    }
    pub fn setInputRegion(self: X11Window, region: ?[]const p.Bounds) void {
        const s = self.w.client;
        if (!s.shape) return;
        const bounds_list = region orelse {
            n.XShapeCombineMask(s.d, self.w.id, 2, 0, 0, 0, 0);
            return;
        };
        const rects = s.a.alloc(n.Rectangle, bounds_list.len) catch |err| return s.report(err);
        defer s.a.free(rects);
        var count: usize = 0;
        for (bounds_list) |b| {
            const rect = b.toDevicePixels(s.scale);
            if (rect.size.width.value <= 0 or rect.size.height.value <= 0) continue;
            rects[count] = .{
                .x = std.math.cast(i16, rect.origin.x.value) orelse return s.report(error.RegionOverflow),
                .y = std.math.cast(i16, rect.origin.y.value) orelse return s.report(error.RegionOverflow),
                .width = std.math.cast(u16, rect.size.width.value) orelse return s.report(error.RegionOverflow),
                .height = std.math.cast(u16, rect.size.height.value) orelse return s.report(error.RegionOverflow),
            };
            count += 1;
        }
        n.XShapeCombineRectangles(s.d, self.w.id, 2, 0, 0, rects.ptr, @intCast(count), 0, 0);
    }
    pub fn setClientInset(self: X11Window, inset: g.Pixels) void {
        const w = self.w;
        const values = w.wm.insets(w.edges, std.math.lossyCast(u32, inset.value * w.client.scale));
        if (std.mem.eql(u32, &values, &w.insets)) return;
        n.change(w.client.c, w.id, w.client.atoms._GTK_FRAME_EXTENTS, 6, u32, &values) catch |err| return w.client.report(err);
        w.insets = values;
    }
    pub fn updateImePosition(self: X11Window, area: p.Bounds) void {
        if (!self.w.xim.composing) self.w.xim.position(area, self.scaleFactor());
    }
    pub fn playSystemBell(self: X11Window) void {
        _ = n.XBell(self.w.client.d, 0);
    }
    pub fn a11yInit(self: X11Window, callbacks: p.A11yCallbacks) void {
        const bridge = self.w.client.options.accessibility orelse return p.discard(callbacks);
        if (self.w.accessibility) bridge.destroy(bridge.context, self.w.id);
        self.w.accessibility = true;
        bridge.init(bridge.context, self.w.id, callbacks);
    }
    pub fn a11yTreeUpdate(self: X11Window, update: a11y.TreeUpdate) void {
        if (!self.w.accessibility) return p.discard(update);
        const bridge = self.w.client.options.accessibility.?;
        bridge.update(bridge.context, self.w.id, update);
    }
    pub fn a11yUpdateWindowBounds(self: X11Window) void {
        if (!self.w.accessibility) return;
        const bridge = self.w.client.options.accessibility.?;
        const b = self.w.frame;
        const scale = self.scaleFactor();
        const corner = b.bottomRight();
        const outer = [4]f64{ b.origin.x.value * scale, b.origin.y.value * scale, corner.x.value * scale, corner.y.value * scale };
        var inner = outer;
        for ([_]usize{ 0, 2, 1, 3 }, self.w.insets) |i, dp| inner[i] += if (i < 2) @as(f64, @floatFromInt(dp)) else -@as(f64, @floatFromInt(dp));
        bridge.bounds(bridge.context, self.w.id, outer, inner);
    }
};

test "minimizing retains maximization and per-edge CSD extents" {
    var atoms = std.mem.zeroes(n.Atoms);
    atoms._NET_WM_STATE_MAXIMIZED_HORZ = 11;
    atoms._NET_WM_STATE_MAXIMIZED_VERT = 12;
    atoms._NET_WM_STATE_HIDDEN = 13;
    const state = WmState.parse(&atoms, &.{ 11, 12, 13 });
    try std.testing.expect(state.maximized());
    try std.testing.expectEqual(.hidden, state.visibility(true, false));
    try std.testing.expectEqual([4]u32{ 0, 0, 0, 0 }, state.insets(null, 7));
    try std.testing.expectEqual([4]u32{ 7, 0, 0, 7 }, state.insets(5, 7));
    try std.testing.expectEqual(.hidden, (WmState{}).visibility(false, false));
    try std.testing.expectEqual(.hidden, (WmState{}).visibility(true, true));
    try std.testing.expectEqual(.visible, (WmState{}).visibility(true, false));
    const hints = minSizeHints(.init(g.px(100), g.px(80)), 1.5, 8192);
    try std.testing.expectEqualSlices(u32, &.{ 150, 120, 8192, 8192 }, hints[5..9]);
}

test "blocked windows, propagation and reentrant AnyInputHandler replacement" {
    const Probe = struct {
        count: usize = 0,
        stop: bool = false,
        replace: ?*Window = null,
        withdraw: ?*Window = null,
        fn inputEvent(self: *@This(), _: *const input.PlatformInput) p.DispatchEventResult {
            self.count += 1;
            return .{ .propagate = !self.stop };
        }
        fn apply(handler: p.AnyInputHandler, change: ime.Edit) !void {
            const self = handler.get(@This()) orelse return error.InvalidHandler;
            if (change == .insert) self.count += change.insert.len;
            if (self.withdraw) |win| {
                const backend = X11Window{ .w = win };
                try std.testing.expect(backend.takeInputHandler() == null);
            }
            if (self.replace) |win| {
                const backend = X11Window{ .w = win };
                backend.setInputHandler(try p.AnyInputHandler.init(std.testing.allocator, @This(){ .count = 13 }));
            }
        }
        fn area(_: p.AnyInputHandler) ?p.Bounds {
            return null;
        }
    };
    const a = std.testing.allocator;
    // Restrict the fixture to code paths that never access a native handle.
    var client: Client = undefined;
    client.windows = .empty;
    client.options.input = .{ .edit = Probe.apply, .area = Probe.area };
    defer client.windows.deinit(a);
    var w: Window = undefined;
    w.id = 9;
    w.attached = true;
    w.client = &client;
    w.callbacks = .{};
    defer w.callbacks.deinit();
    w.handler = .{ .value = try p.AnyInputHandler.init(a, Probe{}) };
    defer w.handler.deinit();
    var probe: Probe = .{};
    w.callbacks.input.replace(.init(&probe, Probe.inputEvent));
    var key = input.PlatformInput{ .key_down = .{ .keystroke = .{ .key = "a", .key_char = "A", .modifiers = .{ .shift = true } } } };
    var child: Window = undefined;
    child.parent = w.id;
    child.closing = false;
    try client.windows.put(a, 10, &child);
    w.dispatch(key);
    try std.testing.expectEqual(0, probe.count);
    _ = client.windows.remove(10);
    probe.stop = true;
    w.dispatch(key);
    try std.testing.expectEqual(0, w.handler.value.?.get(Probe).?.count);
    probe.stop = false;
    w.dispatch(key);
    try std.testing.expectEqual(1, w.handler.value.?.get(Probe).?.count);
    key.key_down.keystroke.modifiers.control = true;
    w.dispatch(key);
    try std.testing.expectEqual(1, w.handler.value.?.get(Probe).?.count);
    w.handler.value.?.get(Probe).?.replace = &w;
    w.edit(.{ .insert = "replacement" });
    try std.testing.expectEqual(13, w.handler.value.?.get(Probe).?.count);
    w.handler.value.?.get(Probe).?.withdraw = &w;
    w.edit(.{ .insert = "withdrawal" });
    try std.testing.expect(w.handler.value == null);
}
test "hidden frame is forced once on return, expose requires presentation" {
    const Frames = struct {
        last: ?t.RequestFrameOptions = null,
        fn record(self: *@This(), request: t.RequestFrameOptions) void {
            self.last = request;
        }
    };
    var frames: Frames = .{};
    var w: Window = undefined;
    w.attached = true;
    w.visible = .hidden;
    w.redraw = false;
    w.callbacks = .{};
    defer w.callbacks.deinit();
    w.callbacks.frame.replace(.init(&frames, Frames.record));
    w.refresh(10, true);
    try std.testing.expectEqual(null, frames.last);
    w.visible = .visible;
    w.refresh(21, false);
    try std.testing.expect(frames.last.?.force_render);
    try std.testing.expectEqual(.local_schedule, frames.last.?.signal_source);
    try std.testing.expectEqual(21, frames.last.?.signal_at.?.nanoseconds);
    w.refresh(22, true);
    try std.testing.expect(!frames.last.?.force_render and frames.last.?.require_presentation);
    try std.testing.expectEqual(.native_callback, frames.last.?.signal_source);
}
