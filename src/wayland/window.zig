//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland/
//! window.rs, popup.rs, layer_shell.rs, and toplevel_icon.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const ev = @import("../interactive.zig");
const k = @import("../keystroke.zig");
const geo = @import("../geometry.zig");
const px = geo.px;
const a11y = @import("../a11y.zig");
const w = @import("protocol.zig");
const m = @import("model.zig");
const n = @import("native.zig");
const input_api = @import("input.zig");
const Client = @import("client.zig").State;
const Obj = w.Obj;
const send = w.send;

pub const CompositorGpuHint = struct { vendor_id: u32, device_id: u32 };

/// The renderer retains neither the configuration nor an extra surface reference.
/// The native handles stay valid until destroy returns. draw submits and presents
/// on success, including the surface commit carrying our frame callback.
pub const RenderConfig = struct {
    display: *anyopaque,
    surface: *anyopaque,
    shm: *anyopaque,
    size: p.DeviceSize,
    transparent: bool = true,
    prefer_mailbox: bool = true,
    compositor_device: ?u64,
    compositor_gpu: ?CompositorGpuHint = null,
};
/// The atlas is a borrowed view of the renderer's atlas. A successful draw
/// commits the surface. Returning false leaves presentation due for retry.
pub const Renderer = struct {
    context: *anyopaque,
    atlas: p.PlatformAtlas,
    max_texture_size: i32,
    dual_source_blending: bool = false,
    /// Re-query when the renderer can switch adapters after device loss.
    query_dual_source_blending: ?*const fn (*anyopaque) bool = null,
    destroy: *const fn (*anyopaque) void,
    resize: *const fn (*anyopaque, p.DeviceSize) void,
    transparency: *const fn (*anyopaque, bool) void,
    subpixel_bgr: *const fn (*anyopaque, bool) void,
    draw: *const fn (*anyopaque, *const p.Scene) anyerror!bool,
    needs_redraw: ?*const fn (*anyopaque) bool = null,
    device_lost: ?*const fn (*anyopaque) bool = null,
    recover: ?*const fn (*anyopaque, RenderConfig) anyerror!void = null,
    gpu_specs: ?*const fn (*anyopaque) anyerror!?p.GpuSpecs = null,
    render_to_image: ?*const fn (*anyopaque, *const p.Scene, t.WindowBackgroundAppearance) anyerror!p.BgraImage = null,
};
pub const RendererFactory = struct {
    context: ?*anyopaque = null,
    create: *const fn (?*anyopaque, Allocator, RenderConfig) anyerror!Renderer,
};
/// Linux accessibility adapter owns the callbacks once create succeeds.
pub const Accessibility = struct {
    context: *anyopaque,
    destroy: *const fn (*anyopaque) void,
    focus: *const fn (*anyopaque, bool) void,
    update: *const fn (*anyopaque, a11y.TreeUpdate) void,
};
const Void = p.Slot(p.VoidCallback);
const Callbacks = struct {
    frame: p.Slot(p.FrameCallback) = .{},
    input: p.Slot(p.InputCallback) = .{},
    focus: p.Slot(p.BoolCallback) = .{},
    visibility: p.Slot(p.VisibilityCallback) = .{},
    hover: p.Slot(p.BoolCallback) = .{},
    resize: p.Slot(p.ResizeCallback) = .{},
    moved: Void = .{},
    display: Void = .{},
    should_close: p.Slot(p.PredicateCallback) = .{},
    close: Void = .{},
    appearance: Void = .{},
    buttons: Void = .{},
    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
};
const Region = struct {
    proxy: Obj,
    pub fn add(self: Region, r: m.Rect) void {
        if (r.width > 0 and r.height > 0) send(self.proxy, 1, &r.args());
    }
};
/// Owned through a PlatformWindow handle. The client registry and parent links
/// are weak, and native dispatch retains a handle until user callbacks return.
pub const WaylandWindow = struct {
    const Self = @This();
    client: *Client,
    id: t.WindowId,
    handle: p.PlatformWindow = undefined,
    surface: Obj,
    xdg: ?Obj = null,
    top: ?Obj = null,
    layer: ?Obj = null,
    popup: ?Obj = null,
    dialog: ?Obj = null,
    decoration: ?Obj = null,
    viewport: ?Obj = null,
    fractional: ?Obj = null,
    effect: ?Obj = null,
    blur: ?Obj = null,
    exported: ?Obj = null,
    identifier: ?[]u8 = null,
    parent: ?*Self = null,
    modal: bool = false,
    closed: bool = false,
    placement: ?t.popup.PopupOptions = null,
    reposition: u32 = 0,
    anchor: t.layer_shell.Anchor = .{},
    requested: [2]u32 = .{ 0, 0 },
    title: ?[:0]u8 = null,
    app_id: ?[:0]u8 = null,
    renderer: ?Renderer = null,
    callbacks: Callbacks = .{},
    content_hint: u32 = 0,
    handler: @import("../input/slot.zig").HandlerSlot(p.AnyInputHandler) = .{},
    access: ?Accessibility = null,
    current: p.Bounds,
    restore: p.Bounds,
    scale: f32 = 1,
    active: bool = false,
    hovered: bool = false,
    current_visibility: t.WindowVisibility = .visible,
    background: t.WindowBackgroundAppearance = .@"opaque",
    decorations: t.WindowDecorations = .client,
    tiling: t.Tiling = .{},
    fullscreen: bool = false,
    maximized: bool = false,
    pending: ?m.Configure = null,
    throttle: bool = false,
    controls: t.WindowControls = .{},
    pending_controls: ?t.WindowControls = null,
    inset: geo.Pixels = px(0),
    radii: m.Radii = .{},
    frame_callback: ?Obj = null,
    frames: m.Frames = .{},
    outputs: std.ArrayList(Obj) = .empty,
    primary: ?Obj = null,
    monitor: ?p.PlatformDisplay = null,
    pending_size: ?p.Size = null,
    pub fn open(c: *Client, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
        if (c.lookup(id) != null) return error.DuplicateWindowId;
        const parent = if (params.kind == .anchored_popup) c.lookup(params.kind.anchored_popup.parent) orelse return error.PopupParentNotFound else c.key_focus;
        const surface = try c.create(c.g.compositor.?, 0, &w.surface, &.{});
        const initial = params.window_bounds.getBounds();
        var handle = p.PlatformWindow.initOwned(c.a, Self{ .client = c, .id = id, .surface = surface, .current = initial, .restore = initial, .parent = parent, .modal = params.kind == .dialog }) catch |err| {
            w.release(surface, 0);
            return err;
        };
        c.retain();
        errdefer handle.deinit();
        const self: *Self = @ptrCast(@alignCast(handle.impl.context));
        self.handle = handle;
        try self.createRole(params);
        if (c.g.viewporter) |manager| self.viewport = try w.create(manager, 1, &w.viewport, &.{.{ .o = surface }});
        if (c.g.scales) |manager| if (self.viewport != null) {
            self.fractional = try c.create(manager, 1, &w.scale, &.{.{ .o = surface }});
        };
        const factory = c.renderer orelse return error.RendererRequired;
        self.renderer = try factory.create(factory.context, c.a, self.renderConfig());
        if (self.top) |top| {
            const max = @max(1, self.renderer.?.max_texture_size);
            send(top, 7, &.{ .{ .i = max }, .{ .i = max } });
            if (c.g.exporter) |manager| self.exported = c.create(manager, 1, &w.exported, &.{.{ .o = surface }}) catch null;
        }
        try c.windows.append(c.a, self);
        c.gpu_device = null;
        c.gpu_hint = null;
        self.commit();
        if (self.top != null) c.consumeToken(surface);
        return handle;
    }
    fn renderConfig(self: *Self) RenderConfig {
        return .{
            .display = self.client.display,
            .surface = self.surface,
            .shm = self.client.g.shm.?,
            .size = m.deviceSize(self.current.size, self.scale),
            .transparent = self.decorations == .client or self.background != .@"opaque",
            .compositor_device = self.client.gpu_device,
            .compositor_gpu = self.client.gpu_hint,
        };
    }
    fn createRole(self: *Self, params: t.WindowParams) !void {
        const c = self.client;
        const g = c.g;
        if (params.app_id) |s| self.app_id = try n.string(c.a, s.asStr());
        if (params.titlebar) |bar| if (bar.title) |title| {
            self.title = try n.string(c.a, title.asStr());
        };
        if (params.kind == .layer_shell) {
            const opts = params.kind.layer_shell;
            const manager = g.layers orelse return error.LayerShellNotSupported;
            const ns = try n.string(c.a, opts.namespace.asStr());
            defer c.a.free(ns);
            const target = if (params.display_id) |id| c.outputProxy(id) else null;
            const layer = try c.create(manager, 0, &w.layer, &.{ .{ .o = self.surface }, .{ .o = target }, .{ .u = @backingInt(opts.layer) }, .{ .s = ns.ptr } });
            self.layer = layer;
            self.anchor = opts.anchor;
            send(layer, 1, &.{.{ .u = opts.anchor.bits() & 15 }});
            const keyboard = @backingInt(opts.keyboard_interactivity);
            send(layer, 4, &.{.{ .u = if (keyboard == 2 and w.wl_proxy_get_version(layer) < 4) 0 else keyboard }});
            if (opts.margin) |r| send(layer, 3, &.{ .{ .i = r[0].toI32() }, .{ .i = r[1].toI32() }, .{ .i = r[2].toI32() }, .{ .i = r[3].toI32() } });
            if (opts.exclusive_zone) |z| send(layer, 2, &.{.{ .i = z.toI32() }});
            if (opts.exclusive_edge) |edge| _ = self.applyEdge(edge);
            self.requestLayerSize(self.current.size);
            self.current.size = m.clampSize(self.current.size);
            self.restore = self.current;
            return;
        }
        const xdg = try c.create(g.wm.?, 2, &w.xdg_surface, &.{.{ .o = self.surface }});
        self.xdg = xdg;
        if (params.kind == .anchored_popup) {
            const parent = self.parent.?;
            self.placement = params.kind.anchored_popup;
            const positioner = try self.buildPositioner(self.current.size);
            defer w.release(positioner, 0);
            const popup = try c.create(xdg, 2, &w.popup, &.{ .{ .o = parent.xdg }, .{ .o = positioner } });
            self.popup = popup;
            if (parent.layer) |layer| send(layer, 5, &.{.{ .o = popup }});
            const serial = @max(c.serials.get(.mouse_press), c.serials.get(.key_press));
            if (self.placement.?.grab and serial != 0) send(popup, 1, &.{ .{ .o = g.seat }, .{ .u = serial } });
            return;
        }
        const top = try c.create(xdg, 1, &w.toplevel, &.{});
        self.top = top;
        if (self.title) |s| send(top, 2, &.{.{ .s = s.ptr }});
        if (self.app_id) |s| send(top, 3, &.{.{ .s = s.ptr }});
        if (g.icons) |manager| if (params.icon) |icon| n.setIcon(c.a, g.shm.?, manager, top, icon) catch |err| std.log.warn("Wayland icon skipped ({t})", .{err});
        if (self.modal or params.kind == .floating) send(top, 1, &.{.{ .o = if (self.parent) |parent| parent.top else null }});
        if (self.modal) if (g.dialogs) |manager| {
            self.dialog = try w.create(manager, 1, &w.dialog, &.{.{ .o = top }});
            send(self.dialog.?, 1, &.{});
        };
        if (params.window_min_size) |s| send(top, 8, &.{ .{ .i = @max(0, s.width.toI32()) }, .{ .i = @max(0, s.height.toI32()) } });
        if (g.decorations) |manager| self.decoration = try c.create(manager, 1, &w.decoration, &.{.{ .o = top }});
    }
    fn buildPositioner(self: *Self, size: p.Size) !Obj {
        const opts = self.placement.?;
        const parent = self.parent orelse return error.PopupParentNotFound;
        const obj = try w.create(self.client.g.wm.?, 1, &w.positioner, &.{});
        const rect = m.anchorRect(opts.anchor_rect, parent.geometry(parent.current.size));
        send(obj, 1, &.{ .{ .i = @max(1, size.width.toI32()) }, .{ .i = @max(1, size.height.toI32()) } });
        send(obj, 2, &rect.args());
        send(obj, 3, &.{.{ .u = @backingInt(opts.anchor) }});
        send(obj, 4, &.{.{ .u = @backingInt(opts.gravity) }});
        send(obj, 5, &.{.{ .u = opts.constraint_adjustment.bits() & 63 }});
        send(obj, 6, &.{ .{ .i = opts.offset.x.toI32() }, .{ .i = opts.offset.y.toI32() } });
        return obj;
    }
    fn requestLayerSize(self: *Self, size: p.Size) void {
        self.requested = .{ size.width.toU32(), size.height.toU32() };
        if (self.requested[0] == 0 and !(self.anchor.left and self.anchor.right)) self.requested[0] = 1;
        if (self.requested[1] == 0 and !(self.anchor.top and self.anchor.bottom)) self.requested[1] = 1;
        send(self.layer.?, 0, &.{ .{ .u = self.requested[0] }, .{ .u = self.requested[1] } });
    }
    fn applyEdge(self: *Self, edge: t.layer_shell.Anchor) bool {
        const layer = self.layer orelse return false;
        if (w.wl_proxy_get_version(layer) < 5 or !m.validEdge(self.anchor, edge)) return false;
        send(layer, 9, &.{.{ .u = edge.bits() }});
        return true;
    }
    fn commit(self: *Self) void {
        send(self.surface, 6, &.{});
    }
    pub fn deinit(self: *Self) void {
        const c = self.client;
        c.forget(self);
        const final_callback = self.callbacks.close.take();
        self.close();
        for (c.windows.items) |other| if (other.parent == self) {
            other.parent = null;
        };
        self.handler.deinit();
        if (self.access) |adapter| adapter.destroy(adapter.context);
        if (self.renderer) |r| r.destroy(r.context);
        self.callbacks.deinit();
        self.outputs.deinit(c.a);
        if (self.monitor) |*d| d.deinit();
        if (self.title) |s| c.a.free(s);
        if (self.app_id) |s| c.a.free(s);
        if (self.identifier) |s| c.a.free(s);
        if (self.frame_callback) |obj| w.wl_proxy_destroy(obj);
        w.release(self.exported, 0);
        w.release(self.blur, 2);
        w.release(self.effect, 0);
        w.release(self.decoration, 0);
        w.release(self.dialog, 0);
        w.release(self.popup, 0);
        w.release(self.top, 0);
        w.release(self.xdg, 0);
        w.release(self.layer, 7);
        w.release(self.fractional, 0);
        w.release(self.viewport, 0);
        w.release(self.surface, 0);
        if (final_callback) |cb| {
            if (c.hooks.defer_close) |enqueue| enqueue(c.hooks.context, cb) else cb.invokeOnce(.{});
        }
        c.release();
    }
    pub fn blocked(self: *Self) bool {
        for (self.client.windows.items) |child| if (child.parent == self and child.modal and !child.closed) return true;
        return false;
    }
    fn close(self: *Self) void {
        if (self.closed) return;
        self.closed = true;
        self.frames.state = .parked;
        self.pending_size = null;
        while (true) {
            var i = self.client.windows.items.len;
            while (i > 0) {
                i -= 1;
                const child = self.client.windows.items[i];
                if (child.parent != self or child.closed or !(child.modal or child.popup != null)) continue;
                var guard = child.handle.clone();
                child.close();
                guard.deinit();
                break;
            } else break;
        }
        // A parent can be dropped while the application still retains a
        // handle to a dismissed popup. Retire the popup role in stack order
        // before destroying the parent, independent of handle lifetimes.
        if (self.popup) |obj| {
            w.release(obj, 0);
            self.popup = null;
        }
        _ = self.callbacks.close.invokeOnce(.{});
    }
    pub fn input(self: *Self, value: ev.PlatformInput) void {
        if (self.blocked() or self.closed) return;
        var guard = self.handle.clone();
        defer guard.deinit();
        if (self.callbacks.input.invoke(.{&value})) |result| if (!result.propagate) return;
        if (value == .key_down) {
            const stroke = value.key_down.keystroke;
            if (stroke.modifiers.isSubsetOf(.shiftKey())) if (stroke.key_char) |text| self.edit(.{ .insert = text });
        }
    }
    pub fn edit(self: *Self, value: input_api.Edit) void {
        if (self.blocked() or self.closed) return;
        const bridge = self.client.bridge orelse return;
        var guard = self.handle.clone();
        defer guard.deinit();
        var h = self.handler.borrow() orelse return;
        defer h.finish(!self.closed);
        bridge.edit(h.value, value) catch |err| self.client.report(err);
    }
    pub fn imeArea(self: *Self) ?p.Bounds {
        const bridge = self.client.bridge orelse return null;
        var guard = self.handle.clone();
        defer guard.deinit();
        var h = self.handler.borrow() orelse return null;
        defer h.finish(!self.closed);
        const area = bridge.area(h.value);
        return if (h.current() and !self.closed) area else null;
    }
    fn updateIme(self: *Self) void {
        if (!self.active) return;
        var accepts = false;
        if (self.client.bridge) |bridge| if (self.handler.borrow()) |value| {
            var h = value;
            defer h.finish(!self.closed);
            accepts = bridge.accepts(h.value);
            if (!h.current() or self.closed or !self.active) return;
        };
        self.client.ime.update(self.client, accepts, self.content_hint);
    }
    pub fn focus(self: *Self, active: bool) void {
        if (active == self.active) return;
        var guard = self.handle.clone();
        defer guard.deinit();
        self.active = active;
        _ = self.callbacks.focus.invoke(.{active});
        if (self.access) |adapter| adapter.focus(adapter.context, active);
    }
    pub fn hover(self: *Self, inside: bool) void {
        self.hovered = inside;
        _ = self.callbacks.hover.invoke(.{inside});
    }
    pub fn redraw(self: *Self) void {
        self.frames.redraw = true;
        self.scheduleFrame();
    }
    pub fn scheduleFrame(self: *Self) void {
        if (self.closed) return;
        const previous = self.frames.state;
        self.frames.schedule();
        if (previous == .parked) self.client.wake();
    }
    fn arm(self: *Self) !void {
        if (self.frame_callback == null) self.frame_callback = try self.client.create(self.surface, 3, &w.wl_callback_interface, &.{});
    }
    pub fn frame(self: *Self, at: ?std.Io.Timestamp, source: t.FrameRequestSource) void {
        if (self.closed) return;
        self.frames.state = .ticking;
        self.throttle = false;
        if (self.callbacks.frame.invoke(.{.{ .force_render = self.frames.redraw, .require_presentation = self.frames.required, .signal_at = at, .signal_source = source }}) == null) {
            self.frames.state = .parked;
            return;
        }
        self.updateIme();
        if (self.frames.complete(n.now())) {
            self.arm() catch |err| {
                self.client.report(err);
                return;
            };
            self.commit();
        }
    }
    pub fn draw(self: *Self, scene: *const p.Scene) t.DrawOutcome {
        if (self.closed) return .deferred;
        const r = self.renderer.?;
        if (self.frames.state == .unconfigured) {
            self.frames.redraw = true;
            return .deferred;
        }
        if (r.device_lost) |lost| if (lost(r.context)) {
            if (r.recover) |recover| recover(r.context, self.renderConfig()) catch |err| std.log.warn("Wayland GPU recovery failed ({t})", .{err});
            self.redraw();
            return .deferred;
        };
        self.arm() catch |err| {
            self.client.report(err);
            return .deferred;
        };
        self.frames.redraw = false;
        const success = r.draw(r.context, scene) catch false;
        const more = if (r.needs_redraw) |needs| needs(r.context) else false;
        self.frames.drawn(success, more or self.frames.redraw);
        return if (success) .presented else .deferred;
    }
    fn effectiveInset(self: *Self) f32 {
        return if (self.decorations == .client) self.inset.value else 0;
    }
    fn geometry(self: *Self, size: p.Size) p.Bounds {
        return m.insetByTiling(size, self.effectiveInset(), self.tiling);
    }
    fn setGeometry(self: *Self, size: p.Size) void {
        const xdg = self.xdg orelse return;
        var r = m.Rect.from(self.geometry(size));
        r.width = @max(1, r.width);
        r.height = @max(1, r.height);
        send(xdg, 3, &r.args());
    }
    fn update(self: *Self) void {
        const g = self.client.g;
        const transparent = self.decorations == .client or self.background != .@"opaque";
        if (self.renderer) |r| r.transparency(r.context, transparent);
        const area = m.Rect.from(self.geometry(self.current.size));
        const region = Region{ .proxy = w.create(g.compositor.?, 1, &w.wl_region_interface, &.{}) catch return };
        defer w.release(region.proxy, 0);
        if (!transparent) region.add(area);
        send(self.surface, 4, &.{.{ .o = if (transparent) null else region.proxy }});
        if (g.effects) |manager| {
            if (self.background == .blurred) {
                if (self.effect == null) self.effect = w.create(manager, 1, &w.effect, &.{.{ .o = self.surface }}) catch return;
                m.roundedRect(area, self.radii, region);
                send(self.effect.?, 1, &.{.{ .o = region.proxy }});
            } else {
                w.release(self.effect, 0);
                self.effect = null;
            }
        } else if (g.blurs) |manager| {
            if (self.background == .blurred) {
                if (self.blur == null) self.blur = w.create(manager, 0, &w.blur, &.{.{ .o = self.surface }}) catch return;
                send(self.blur.?, 0, &.{});
            } else if (self.blur != null) {
                send(manager, 1, &.{.{ .o = self.surface }});
                w.release(self.blur, 2);
                self.blur = null;
            }
        }
    }
    pub fn setSize(self: *Self, value: p.Size, scale: f32) void {
        const size = m.clampSize(value);
        if (size.eql(self.current.size) and scale == self.scale) return;
        self.current.size = size;
        self.scale = scale;
        self.refreshDisplay();
        const r = self.renderer.?;
        r.resize(r.context, m.deviceSize(size, scale));
        _ = self.callbacks.resize.invoke(.{ size, scale });
        if (self.viewport) |obj| send(obj, 2, &.{ .{ .i = size.width.toI32() }, .{ .i = size.height.toI32() } });
        self.update();
    }
    fn configure(self: *Self, serial: u32) void {
        if (self.pending_controls) |controls| {
            self.pending_controls = null;
            self.controls = controls;
            _ = self.callbacks.appearance.invoke(.{});
        }
        var throttled = false;
        if (self.pending) |cfg| {
            self.pending = null;
            const was_max = self.maximized;
            const full_changed = self.fullscreen != cfg.fullscreen;
            const visibility_changed = self.current_visibility != cfg.visibility;
            self.fullscreen = cfg.fullscreen;
            self.maximized = cfg.maximized;
            self.tiling = cfg.tiling;
            self.current_visibility = cfg.visibility;
            throttled = cfg.resizing and self.throttle;
            if (cfg.resizing) self.throttle = true;
            var size = cfg.size;
            if (!throttled and !cfg.maximized and !cfg.fullscreen) {
                if (self.xdg != null) size = cfg.windowedSize(self.effectiveInset(), if (was_max) self.restore.size else null);
                if (size) |s| self.restore = .{ .size = s };
            }
            const resized = size != null and !size.?.eql(self.current.size);
            if (visibility_changed) _ = self.callbacks.visibility.invoke(.{cfg.visibility});
            if (!throttled) if (size) |s| self.setSize(s, self.scale);
            if (full_changed) _ = self.callbacks.resize.invoke(.{ self.current.size, self.scale });
            if (!throttled and !full_changed and was_max != cfg.maximized and !resized) _ = self.callbacks.moved.invoke(.{});
        }
        if (self.layer) |layer| send(layer, 6, &.{.{ .u = serial }}) else send(self.xdg.?, 4, &.{.{ .u = serial }});
        if (throttled) return;
        self.setGeometry(self.current.size);
        self.update();
        if (self.frames.state == .unconfigured) self.frame(null, .native_callback) else self.redraw();
    }
    pub fn refreshDisplay(self: *Self) void {
        const c = self.client;
        // Before enter, a sole output is unambiguous. Use this window's
        // fractional scale even when the global wl_output scale is integral.
        const fallback = if (c.displays.items.len == 1) c.outputProxy(c.displays.items[0].id()) else null;
        const output = c.output(self.primary orelse fallback) orelse {
            if (self.monitor) |*old| old.deinit();
            self.monitor = null;
            if (self.renderer) |r| r.subpixel_bgr(r.context, false);
            return;
        };
        const snapshot = output.display(self.client.a, self.scale) catch return;
        if (self.monitor) |*old| old.deinit();
        self.monitor = snapshot;
        if (self.renderer) |r| r.subpixel_bgr(r.context, output.subpixel == 3);
    }
    pub fn outputScale(self: *Self) i32 {
        var scale: i32 = 1;
        for (self.outputs.items) |obj| if (self.client.output(obj)) |out| {
            scale = @max(scale, out.scale);
        };
        return scale;
    }
    pub fn outputChanged(self: *Self, obj: Obj, enter: ?bool) !void {
        const index = std.mem.findScalar(Obj, self.outputs.items, obj);
        if (enter) |inside| {
            if (inside and index == null) try self.outputs.append(self.client.a, obj);
            if (!inside and index != null) _ = self.outputs.swapRemove(index.?);
        } else if (index == null) return;
        const prev = self.primary;
        if (self.outputs.items.len > 0) {
            if (prev == null or std.mem.findScalar(Obj, self.outputs.items, prev.?) == null) self.primary = self.outputs.items[0];
            for (self.outputs.items) |candidate| {
                const out = self.client.output(candidate) orelse continue;
                if (self.client.output(self.primary) == null or out.scale > self.client.output(self.primary).?.scale) self.primary = candidate;
            }
        }
        self.refreshDisplay();
        if (w.wl_proxy_get_version(self.surface) < 6 and self.fractional == null) self.integerScale(self.outputScale());
        if (prev != self.primary) _ = self.callbacks.display.invoke(.{});
        self.redraw();
    }
    fn integerScale(self: *Self, factor: i32) void {
        if (factor <= 0 or self.fractional != null) return;
        send(self.surface, 8, &.{.{ .i = factor }});
        self.setSize(self.current.size, @floatFromInt(factor));
        self.redraw();
    }
    pub fn owns(self: *Self, obj: Obj) bool {
        return obj == self.surface or obj == self.xdg or obj == self.top or obj == self.layer or obj == self.popup or obj == self.fractional or obj == self.decoration or obj == self.frame_callback or obj == self.exported;
    }
    pub fn event(self: *Self, obj: Obj, op: u32, args: [*]w.Arg) !void {
        if (obj == self.frame_callback) {
            self.frame_callback = null;
            w.wl_proxy_destroy(obj);
            if (self.frames.state == .awaiting) self.frame(n.now(), .native_callback);
        } else if (self.closed) {
            return;
        } else if (obj == self.surface) switch (op) {
            0, 1 => try self.outputChanged(args[0].o orelse return, op == 0),
            2 => self.integerScale(args[0].i),
            else => {},
        } else if (obj == self.xdg) self.configure(args[0].u) else if (obj == self.top) switch (op) {
            0 => self.pending = m.Configure.toplevel(args[0].i, args[1].i, args[2].a.bytes()),
            1 => if (self.callbacks.should_close.invoke(.{}) orelse true) self.close(),
            3 => self.pending_controls = m.controls(args[0].a.bytes()),
            else => {},
        } else if (obj == self.popup) switch (op) {
            0 => self.pending = m.Configure.toplevel(args[2].i, args[3].i, &.{}),
            1 => self.close(),
            else => {},
        } else if (obj == self.layer) {
            if (op == 1) return self.close();
            self.pending = .{ .size = .init(m.layerAxis(self.requested[0], args[1].u, self.current.size.width), m.layerAxis(self.requested[1], args[2].u, self.current.size.height)) };
            self.configure(args[0].u);
        } else if (obj == self.fractional and args[0].u > 0) {
            self.setSize(self.current.size, @as(f32, @floatFromInt(args[0].u)) / 120);
            self.redraw();
        } else if (obj == self.decoration) {
            self.decorations = switch (args[0].u) {
                1 => .client,
                2 => .server,
                else => return,
            };
            _ = self.callbacks.appearance.invoke(.{});
            self.update();
            self.redraw();
        } else if (obj == self.exported) {
            const id = try std.fmt.allocPrint(self.client.a, "wayland:{s}", .{args[0].str()});
            if (self.identifier) |old| self.client.a.free(old);
            self.identifier = id;
        }
    }
    /// The initial empty commit requested the first configure at construction.
    /// A later map request can only schedule a draw of that configured surface.
    pub fn mapWindow(self: *Self) !void {
        if (self.closed) return error.WindowClosed;
        self.redraw();
    }
    pub fn windowHandle(self: *Self) !p.NativeWindowHandle {
        return .{ .wayland = self.surface };
    }
    pub fn displayHandle(self: *Self) !p.NativeDisplayHandle {
        return .{ .wayland = self.client.display };
    }
    pub fn bounds(self: *Self) p.Bounds {
        return self.current;
    }
    pub fn isMaximized(self: *Self) bool {
        return self.maximized;
    }
    pub fn isFullscreen(self: *Self) bool {
        return self.fullscreen;
    }
    pub fn windowBounds(self: *Self) t.WindowBounds {
        if (self.fullscreen) return .{ .fullscreen = self.restore };
        if (self.maximized) return .{ .maximized = self.restore };
        return .{ .windowed = self.current };
    }
    pub fn innerWindowBounds(self: *Self) t.WindowBounds {
        if (self.fullscreen or self.maximized) return self.windowBounds();
        return .{ .windowed = self.current.inset(px(self.effectiveInset())) };
    }
    pub fn contentSize(self: *Self) p.Size {
        return self.current.size;
    }
    pub fn resize(self: *Self, size: p.Size) !void {
        if (self.closed) return error.WindowClosed;
        if (self.layer != null) {
            self.requestLayerSize(size);
            self.commit();
            return;
        }
        if (self.popup) |obj| {
            if (self.frames.state == .unconfigured or w.wl_proxy_get_version(obj) < 3) return;
            const pos = try self.buildPositioner(size);
            defer w.release(pos, 0);
            send(obj, 2, &.{ .{ .o = pos }, .{ .u = self.reposition } });
            self.reposition +%= 1;
            return;
        }
        self.setGeometry(size);
        self.pending_size = size;
        self.client.wake();
    }
    pub fn scaleFactor(self: *Self) f32 {
        return self.scale;
    }
    pub fn appearance(self: *Self) t.WindowAppearance {
        return self.client.appearance;
    }
    pub fn display(self: *Self) ?p.PlatformDisplay {
        if (self.monitor == null) self.refreshDisplay();
        return self.monitor;
    }
    pub fn mousePosition(self: *Self) p.Point {
        return self.client.pointer.location;
    }
    pub fn modifiers(self: *Self) k.Modifiers {
        return self.client.keyboard.mods;
    }
    pub fn capslock(self: *Self) k.Capslock {
        return self.client.keyboard.caps;
    }
    pub fn setTextInputConfiguration(self: *Self, configuration: @import("../input.zig").TextInputConfiguration) void {
        // Apply after the frame, once the active handler is known.
        self.content_hint = input_api.contentHint(configuration);
    }
    pub fn setInputHandler(self: *Self, h: p.AnyInputHandler) void {
        self.handler.replace(h);
    }
    pub fn takeInputHandler(self: *Self) ?p.AnyInputHandler {
        return self.handler.take();
    }
    /// Native Wayland has no prompt primitive. GPUI supplies its in-app prompt.
    pub fn prompt(_: *Self, _: t.PromptLevel, _: []const u8, _: ?[]const u8, _: []const t.PromptButton) ?p.PromptTask {
        return null;
    }
    pub fn activate(self: *Self) void {
        self.client.requestActivation(self, false);
    }
    pub fn requestAttention(self: *Self) void {
        if (!self.active) self.client.requestActivation(self, true);
    }
    pub fn isActive(self: *Self) bool {
        return self.active;
    }
    pub fn visibility(self: *Self) t.WindowVisibility {
        return self.current_visibility;
    }
    pub fn isHovered(self: *Self) bool {
        return self.hovered;
    }
    pub fn backgroundAppearance(self: *Self) t.WindowBackgroundAppearance {
        return self.background;
    }
    pub fn setBackgroundAppearance(self: *Self, bg: t.WindowBackgroundAppearance) void {
        if (self.background == bg) return;
        self.background = bg;
        self.update();
        self.redraw();
    }
    pub fn getTitle(self: *Self) []const u8 {
        return self.title orelse "";
    }
    pub fn setTitle(self: *Self, title: []const u8) !void {
        const top = self.top orelse return;
        const copy = try n.string(self.client.a, title);
        if (self.title) |old| self.client.a.free(old);
        self.title = copy;
        send(top, 2, &.{.{ .s = copy.ptr }});
    }
    pub fn setAppId(self: *Self, id: []const u8) void {
        const copy = n.string(self.client.a, id) catch return;
        if (self.app_id) |old| self.client.a.free(old);
        self.app_id = copy;
        if (self.top) |top| send(top, 3, &.{.{ .s = copy.ptr }});
    }
    pub fn minimize(self: *Self) void {
        if (self.top) |top| send(top, 13, &.{});
    }
    pub fn zoom(self: *Self) !void {
        if (self.top) |top| send(top, if (self.maximized) 10 else 9, &.{});
    }
    pub fn toggleFullscreen(self: *Self) !void {
        const top = self.top orelse return;
        if (self.fullscreen) send(top, 12, &.{}) else send(top, 11, &.{.{ .o = null }});
    }
    pub fn onRequestFrame(self: *Self, cb: p.FrameCallback) void {
        self.callbacks.frame.replace(cb);
    }
    pub fn onInput(self: *Self, cb: p.InputCallback) void {
        self.callbacks.input.replace(cb);
    }
    pub fn onActiveStatusChange(self: *Self, cb: p.BoolCallback) void {
        self.callbacks.focus.replace(cb);
    }
    pub fn onVisibilityChange(self: *Self, cb: p.VisibilityCallback) void {
        self.callbacks.visibility.replace(cb);
    }
    pub fn onHoverStatusChange(self: *Self, cb: p.BoolCallback) void {
        self.callbacks.hover.replace(cb);
    }
    pub fn onResize(self: *Self, cb: p.ResizeCallback) void {
        self.callbacks.resize.replace(cb);
    }
    pub fn onMoved(self: *Self, cb: p.VoidCallback) void {
        self.callbacks.moved.replace(cb);
    }
    pub fn onDisplayChanged(self: *Self, cb: p.VoidCallback) void {
        self.callbacks.display.replace(cb);
    }
    pub fn onShouldClose(self: *Self, cb: p.PredicateCallback) void {
        self.callbacks.should_close.replace(cb);
    }
    pub fn onClose(self: *Self, cb: p.VoidCallback) void {
        self.callbacks.close.replace(cb);
    }
    pub fn onAppearanceChanged(self: *Self, cb: p.VoidCallback) void {
        self.callbacks.appearance.replace(cb);
    }
    pub fn onButtonLayoutChanged(self: *Self, cb: p.VoidCallback) void {
        self.callbacks.buttons.replace(cb);
    }
    pub fn spriteAtlas(self: *Self) p.PlatformAtlas {
        return self.renderer.?.atlas;
    }
    pub fn isSubpixelRenderingSupported(self: *Self) bool {
        const r = self.renderer.?;
        return if (r.query_dual_source_blending) |query| query(r.context) else r.dual_source_blending;
    }
    pub fn gpuSpecs(self: *Self) !?p.GpuSpecs {
        const r = self.renderer.?;
        return if (r.gpu_specs) |cb| cb(r.context) else null;
    }
    pub fn renderToImage(self: *Self, scene: *const p.Scene) !p.BgraImage {
        const r = self.renderer.?;
        return (r.render_to_image orelse return error.UnsupportedReadback)(r.context, scene, self.background);
    }
    pub fn showWindowMenu(self: *Self, pt: p.Point) void {
        if (self.top) |obj| send(obj, 4, &.{ .{ .o = self.client.g.seat orelse return }, .{ .u = self.client.serials.get(.mouse_press) }, .{ .i = pt.x.toI32() }, .{ .i = pt.y.toI32() } });
    }
    pub fn startWindowMove(self: *Self) void {
        if (self.top) |obj| send(obj, 5, &.{ .{ .o = self.client.g.seat orelse return }, .{ .u = self.client.serials.get(.mouse_press) } });
    }
    pub fn startWindowResize(self: *Self, edge: t.ResizeEdge) void {
        const code: u32 = switch (edge) {
            .top => 1,
            .bottom => 2,
            .left => 4,
            .top_left => 5,
            .bottom_left => 6,
            .right => 8,
            .top_right => 9,
            .bottom_right => 10,
        };
        if (self.top) |obj| send(obj, 6, &.{ .{ .o = self.client.g.seat orelse return }, .{ .u = self.client.serials.get(.mouse_press) }, .{ .u = code } });
    }
    pub fn canStartExternalDrag(_: *Self) bool {
        return true;
    }
    pub fn startExternalDrag(self: *Self, payload: *const ev.ExternalDragPayload) bool {
        return self.client.clipboard.startDrag(self.client, self.surface, payload) catch false;
    }
    pub fn updateImePosition(self: *Self, b: p.Bounds) void {
        if (self.active and self.client.keyboard.marked == null) self.client.ime.position(b, true);
    }
    pub fn playSystemBell(self: *Self) void {
        if (self.client.g.bell) |obj| send(obj, 1, &.{.{ .o = if (self.top != null) self.surface else null }});
    }
    pub fn windowControls(self: *Self) t.WindowControls {
        return self.controls;
    }
    pub fn windowDecorations(self: *Self) t.Decorations {
        return if (self.decorations == .server) .server else .{ .client = .{ .tiling = self.tiling } };
    }
    pub fn requestDecorations(self: *Self, value: t.WindowDecorations) void {
        if (self.decoration) |obj| {
            send(obj, 1, &.{.{ .u = if (value == .server) 2 else 1 }});
            self.decorations = value;
        } else self.decorations = .client;
        self.update();
        self.redraw();
    }
    pub fn setClientInset(self: *Self, inset: geo.Pixels) void {
        if (self.inset.eql(inset)) return;
        self.inset = inset;
        self.update();
        self.redraw();
    }
    pub fn setClientCornerRadii(self: *Self, radii: m.Radii) void {
        if (std.meta.eql(self.radii, radii)) return;
        self.radii = radii;
        self.update();
        self.redraw();
    }
    pub fn setInputRegion(self: *Self, rects: ?[]const p.Bounds) void {
        if (rects) |items| {
            const region = Region{ .proxy = w.create(self.client.g.compositor.?, 1, &w.wl_region_interface, &.{}) catch return };
            defer w.release(region.proxy, 0);
            for (items) |rect| region.add(m.Rect.from(rect));
            send(self.surface, 5, &.{.{ .o = region.proxy }});
        } else send(self.surface, 5, &.{.{ .o = null }});
        self.commit();
    }
    pub fn setExclusiveZone(self: *Self, zone: geo.Pixels) void {
        const layer = self.layer orelse return;
        send(layer, 2, &.{.{ .i = zone.toI32() }});
        self.commit();
    }
    pub fn setExclusiveEdge(self: *Self, edge: t.layer_shell.Anchor) void {
        if (self.applyEdge(edge)) self.commit();
    }
    pub fn a11yInit(self: *Self, callbacks: p.A11yCallbacks) void {
        const hooks = self.client.hooks;
        const factory = hooks.accessibility orelse return p.discard(callbacks);
        const adapter = factory(hooks.accessibility_context orelse hooks.context, self.id, callbacks) catch return p.discard(callbacks);
        if (self.access) |old| old.destroy(old.context);
        self.access = adapter;
        adapter.focus(adapter.context, self.active);
    }
    pub fn a11yTreeUpdate(self: *Self, tree: a11y.TreeUpdate) void {
        if (self.access) |adapter| adapter.update(adapter.context, tree) else p.discard(tree);
    }
};

test "Wayland draw reports failed and lost frames as deferred and reads live GPU capabilities" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const Probe = struct {
        result: enum { failed, skipped, success } = .failed,
        draws: usize = 0,
        lost: bool = false,
        dual_source: bool = true,

        fn get(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn query(raw: *anyopaque) bool {
            return get(raw).dual_source;
        }
        fn deviceLost(raw: *anyopaque) bool {
            return get(raw).lost;
        }
        fn draw(raw: *anyopaque, _: *const p.Scene) !bool {
            const self = get(raw);
            self.draws += 1;
            return switch (self.result) {
                .failed => error.FrameRejected,
                .skipped => false,
                .success => true,
            };
        }
        fn destroy(_: *anyopaque) void {}
        fn resize(_: *anyopaque, _: p.DeviceSize) void {}
        fn setting(_: *anyopaque, _: bool) void {}
    };
    // A callback already armed by the compositor keeps these paths entirely
    // local. No proxy operations or client access are required.
    var probe = Probe{};
    var window = WaylandWindow{
        .client = undefined,
        .surface = @ptrCast(&probe),
        .frame_callback = @ptrCast(&probe),
        .id = @fromBackingInt(1),
        .current = .{},
        .restore = .{},
        .frames = .{ .state = .ticking },
        .renderer = .{
            .context = &probe,
            .atlas = undefined,
            .max_texture_size = 4096,
            .dual_source_blending = true,
            .query_dual_source_blending = Probe.query,
            .device_lost = Probe.deviceLost,
            .draw = Probe.draw,
            .destroy = Probe.destroy,
            .resize = Probe.resize,
            .transparency = Probe.setting,
            .subpixel_bgr = Probe.setting,
        },
    };
    const check = std.testing;
    var scene = p.Scene.init(check.allocator);
    defer scene.deinit();
    try scene.finish();
    try check.expect(window.isSubpixelRenderingSupported());
    try check.expectEqual(t.DrawOutcome.deferred, window.draw(&scene));
    try check.expect(window.frames.required and !window.frames.presented);
    probe.result = .skipped;
    try check.expectEqual(t.DrawOutcome.deferred, window.draw(&scene));
    probe.lost = true;
    window.frames.state = .ticking;
    try check.expectEqual(t.DrawOutcome.deferred, window.draw(&scene));
    try check.expect(window.frames.redraw);
    try check.expectEqual(2, probe.draws);
    probe.lost = false;
    probe.dual_source = false;
    probe.result = .success;
    try check.expect(!window.isSubpixelRenderingSupported());
    try check.expectEqual(t.DrawOutcome.presented, window.draw(&scene));
    try check.expect(!window.frames.required and window.frames.presented);
    window.renderer.?.query_dual_source_blending = null;
    try check.expect(window.isSubpixelRenderingSupported());
}
