//! Windows PlatformWindow. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_windows/src/{window.rs,window/*,keyboard.rs,graphics.rs,vsync*.rs}
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Link user32, kernel32, gdi32, shell32, ole32, oleaut32, shcore, ntdll,
//! dwmapi, uxtheme, imm32, uiautomationcore and advapi32, plus the renderer.
//! Run on an OLE-initialized UI thread. Pass InputMethods.forHandler(T) for
//! the same T the application stores in p.AnyInputHandler.
const std = @import("std");
const w = @import("windows_window/win32.zig");
const p = @import("platform.zig");
pub const vsync = @import("windows_window/vsync.zig");
pub const VsyncWorker = vsync.VsyncWorker;
pub const VSyncProvider = vsync.VSyncProvider;
pub const Graphics = @import("windows_window/graphics.zig").Graphics;
pub const Renderer = @import("windows_window/graphics.zig").Renderer;
pub const keyboard = @import("windows_window/keyboard.zig");
pub const WindowsKeyboardLayout = keyboard.WindowsKeyboardLayout;
pub const WindowsKeyboardMapper = keyboard.WindowsKeyboardMapper;
const Allocator = std.mem.Allocator;
const t = p.types;
const events = @import("interactive.zig");
const keys = @import("keystroke.zig");
const H = w.Handle;
const native = @import("platform/window.zig");
const a11y = @import("a11y.zig");
const geometry = @import("windows_window/geometry.zig");
const ime = @import("windows_window/ime.zig");
const dm = @import("windows_window/direct_manipulation.zig");
const drag = @import("windows_window/drag.zig");
const accessibility = @import("windows_window/accessibility.zig");
const messages = @import("windows_window/events.zig");
pub const InputMethods = ime.InputMethods;
pub const WindowRegistry = @import("windows_window/registry.zig").WindowRegistry;

/// Borrowed platform integrations. Keep the registry, foreground apartment and
/// service contexts alive through the last WM_NCDESTROY. The optional platform
/// is borrowed and provides display snapshots, appearance and clipboard data.
/// A prompt service can delay destruction while its native owner is busy by
/// accepting close_owner and calling finishDestroy on the UI thread when idle.
pub const Services = struct {
    registry: *WindowRegistry,
    graphics: ?Graphics = null,
    platform: ?p.Platform = null,
    platform_hwnd: usize = 0,
    icon: usize = 0,
    windows_build_number: ?u32 = null,
    context: ?*anyopaque = null,
    input: ?InputMethods = null,
    cursor_handle: ?*const fn (?*anyopaque) usize = null,
    restore_cursor_visibility: ?*const fn (?*anyopaque) bool = null,
    drain_during_resize: ?*const fn (?*anyopaque) void = null,
    prompt: ?*const fn (?*anyopaque, usize, t.PromptLevel, []const u8, ?[]const u8, []const t.PromptButton) ?p.PromptTask = null,
    close_owner: ?*const fn (?*anyopaque, *Window) bool = null,
    owner_destroyed: ?*const fn (?*anyopaque, usize) void = null,
    report_error: ?*const fn (?*anyopaque, anyerror) void = null,
};

/// Open a hidden HWND, create its swap chain, associate OLE and register it.
/// The initial presentation is posted so that GPUI can install callbacks first.
/// The UI loop must call registry.translateAccelerator before TranslateMessage.
pub fn openWindow(allocator: Allocator, id: t.WindowId, params: t.WindowParams, services: Services) !p.PlatformWindow {
    if (!w.windows) return error.UnsupportedPlatform;
    return create(allocator, id, params, services, false);
}
const class_name = w.wide("GPUI::Window");
const Callbacks = struct {
    frame: p.Slot(p.FrameCallback) = .{},
    input: p.Slot(p.InputCallback) = .{},
    active: p.Slot(p.BoolCallback) = .{},
    visible: p.Slot(p.VisibilityCallback) = .{},
    hover: p.Slot(p.BoolCallback) = .{},
    resize: p.Slot(p.ResizeCallback) = .{},
    moved: p.Slot(p.VoidCallback) = .{},
    display: p.Slot(p.VoidCallback) = .{},
    should_close: p.Slot(p.PredicateCallback) = .{},
    close: p.Slot(p.VoidCallback) = .{},
    hit: p.Slot(p.ControlCallback) = .{},
    appearance: p.Slot(p.VoidCallback) = .{},
    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
};
/// WM_USER messages share the platform validation number. WM_APP messages
/// replace queued executor tasks and belong to one particular HWND lifetime.
pub const Message = enum(u32) {
    force = 0x404,
    device = 0x406,
    presentability = 0x407,
    drag = 0x408,
    menu = 0x409,
    move = 0x40a,
    show = 0x8050,
    activate,
    attention,
    resize,
    bounds,
    fullscreen,
    focus,
    visibility,
    display,
    cancel_caption,
    paste,
    drag_ended,
    destroy,
};
const Placement = union(enum) { resize: p.DeviceSize, bounds: struct { frame: p.Bounds, id: ?t.DisplayId } };
/// A retained accessibility callback can request a frame off the UI thread.
/// Borrow only the atomic demand flag, stable HWND and synchronized worker.
/// Close revokes the borrow before unregistering the window or its worker.
const Weak = struct {
    refs: std.atomic.Value(usize) = .init(1),
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    target: ?struct { frames: *vsync.FrameState, hwnd: H, worker: *VsyncWorker },

    fn disconnect(self: *Weak) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.target = null;
    }
    fn release(self: *Weak) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
    fn wake(ctx: ?*anyopaque, _: p.FrameWaker.Args) !void {
        const self: *Weak = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const target = self.target orelse return;
        if (target.frames.request() and w.shown(target.hwnd)) target.worker.wake();
    }
    fn drop(ctx: ?*anyopaque) void {
        const self: *Weak = @ptrCast(@alignCast(ctx.?));
        self.release();
    }
};

/// Stable UI-thread allocation. The adapter, native HWND and each in-flight
/// message hold independent references, including during nested destruction.
pub const Window = struct {
    allocator: Allocator,
    services: Services,
    id: t.WindowId,
    hwnd: H = undefined,
    instance: H,
    message_token: usize,
    refs: usize = 1,
    weak: ?*Weak = null,
    attached: bool = false,
    registered: bool = false,
    destroyed: bool = false,
    closing: bool = false,
    create_error: ?anyerror = null,
    modal_owner: ?H = null,
    hidden_title: bool,
    movable: bool,
    resizable: bool,
    minimizable: bool,
    popup: bool,
    minimum: ?p.Size,
    build: u32,
    appearance: t.WindowAppearance,
    background: t.WindowBackgroundAppearance = .@"opaque",
    title: []const u8 = "",
    debug_arena: std.heap.ArenaAllocator,
    frames: vsync.FrameState = .{},
    force: bool = false,
    minimized: bool = false,
    callbacks: Callbacks = .{},
    keyboard_state: keyboard.State = .{},
    text: ime.State = .{},
    mouse: messages.Mouse = .{},
    last_visibility: ?t.WindowVisibility = null,
    manipulation: ?dm.DirectManipulation = null,
    drop_target: ?*drag.Target = null,
    external: ?drag.Files = null,
    access: ?*accessibility.Bridge = null,
    renderer: ?Renderer = null,
    unrendered: ?@import("atlas.zig").SharedHeadlessAtlas = null,
    frame: w.Rect = .{},
    client: w.Rect = .{},
    scale: f32,
    monitor: geometry.Monitor,
    border: geometry.Border,
    restore: ?geometry.Restore = null,
    pending_dpi: ?w.Rect = null,
    pending_show: ?i32 = null,
    placements: std.ArrayList(Placement) = .empty,
    pub fn retain(self: *Window) void {
        self.refs += 1;
    }
    fn disconnectWakers(self: *Window) void {
        const weak = self.weak orelse return;
        self.weak = null;
        weak.disconnect();
        weak.release();
    }
    pub fn release(self: *Window) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        std.debug.assert(!self.attached and !self.registered and self.weak == null);
        self.callbacks.deinit();
        self.text.deinit(self.allocator);
        if (self.access) |bridge| bridge.disconnect();
        if (self.manipulation) |*handler| handler.deinit();
        if (self.external) |*files| files.deinit();
        self.mouse.clearTheme();
        if (self.renderer) |*renderer| renderer.deinit();
        if (self.unrendered) |*atlas| atlas.deinit();
        self.placements.deinit(self.allocator);
        self.allocator.free(self.title);
        self.debug_arena.deinit();
        self.allocator.destroy(self);
    }
    pub fn report(self: *Window, err: anyerror) void {
        if (self.services.report_error) |cb| cb(self.services.context, err) else std.log.err("Windows window error {s}", .{@errorName(err)});
    }
    pub fn tokenFor(self: *const Window, msg: Message) usize {
        return if (@backingInt(msg) >= @backingInt(Message.show)) self.message_token else self.services.registry.validation_number;
    }
    pub fn post(self: *Window, msg: Message, lp: isize) !void {
        if (self.destroyed or !self.attached) return error.WindowClosed;
        if (w.PostMessageW(self.hwnd, @backingInt(msg), self.tokenFor(msg), lp) == 0) return error.PostFailed;
    }
    pub fn enqueue(self: *Window, msg: Message, lp: isize) void {
        self.post(msg, lp) catch |err| self.report(err);
    }
    pub fn input(self: *Window, event: events.PlatformInput) ?p.DispatchEventResult {
        if (self.destroyed or self.closing) return null;
        return self.callbacks.input.invoke(.{&event});
    }
    /// Call on the UI thread before TranslateMessage, including WM_SYSKEYDOWN.
    pub fn handleKeydownMsg(self: *Window, wp: usize, lp: isize) isize {
        self.retain();
        defer self.release();
        return messages.key(self, wp, lp, true, false) orelse 1;
    }
    pub fn canActivate(self: *Window) bool {
        return self.registered and !self.destroyed and w.IsWindowVisible(self.hwnd) != 0 and w.IsWindowEnabled(self.hwnd) != 0;
    }
    pub fn activateApplication(self: *Window) void {
        self.enqueue(.activate, 0);
    }
    pub fn activateNow(self: *Window, show: bool) void {
        if (show) self.showInitially();
        if (!self.canActivate()) return;
        if (w.IsIconic(self.hwnd) != 0) _ = w.ShowWindowAsync(self.hwnd, 9);
        if (self.canActivate()) _ = w.SetForegroundWindow(self.hwnd);
    }
    pub fn showInitially(self: *Window) void {
        if (!self.registered) return;
        const command = self.pending_show orelse return;
        self.pending_show = null;
        _ = self.callbacks.frame.invoke(.{.{ .require_presentation = true }});
        if (!self.registered) return;
        _ = w.ShowWindow(self.hwnd, command);
        if (self.registered) self.syncAfterPlacement();
    }
    pub fn applyCursor(self: *Window, cursor: usize) bool {
        if (self.destroyed or self.mouse.resizing or w.IsWindowEnabled(self.hwnd) == 0) return false;
        _ = w.SetCursor(@ptrFromInt(cursor));
        return true;
    }
    pub fn isHovered(self: *Window) bool {
        return self.mouse.hovered;
    }
    pub fn applyAppearance(self: *Window, value: t.WindowAppearance) void {
        if (self.destroyed or value == self.appearance) return;
        self.retain();
        defer self.release();
        self.appearance = value;
        geometry.darkMode(self.hwnd, self.build, value);
        _ = self.callbacks.appearance.invoke(.{});
    }
    pub fn wakeIfShown(self: *Window) void {
        if (self.registered and w.shown(self.hwnd)) self.services.registry.worker.wake();
    }
    pub fn requestFrame(self: *Window) void {
        if (self.frames.request()) self.wakeIfShown();
    }
    pub fn visibility(self: *Window) t.WindowVisibility {
        return if (!self.destroyed and w.shown(self.hwnd) and !w.cloaked(self.hwnd)) .visible else .hidden;
    }
    pub fn reportVisibility(self: *Window) void {
        if (self.last_visibility != null and self.registered) self.enqueue(.visibility, 0);
    }
    pub fn fullscreen(self: *const Window) bool {
        return if (self.restore) |restore| restore.fullscreen_style != null else false;
    }
    pub fn maximized(self: *const Window) bool {
        return !self.destroyed and !self.fullscreen() and w.IsZoomed(self.hwnd) != 0;
    }
    pub fn contentSize(self: *Window) p.Size {
        return self.client.logical(self.scale).size;
    }
    pub fn restoreFrame(self: *Window) geometry.RestoreFrame {
        if (self.restore) |saved| {
            if (saved.fullscreen_style == null and !self.destroyed) return geometry.normalPlacement(self) orelse saved.frame;
            return saved.frame;
        }
        return .init(self.frame, self.monitor);
    }
    fn updateRestore(self: *Window) void {
        if (self.fullscreen()) return;
        if (self.maximized()) {
            self.restore = .{ .frame = geometry.normalPlacement(self) orelse if (self.restore) |r| r.frame else geometry.RestoreFrame.init(self.frame, self.monitor) };
        } else if (self.restore) |r| {
            self.restore = null;
            if (w.MonitorFromWindow(self.hwnd, 0) == r.frame.monitor and r.frame.currentScale() != self.scale) self.pending_dpi = r.frame.rect;
        }
    }
    pub fn syncGeometry(self: *Window) bool {
        if (self.destroyed or w.IsIconic(self.hwnd) != 0) return false;
        self.updateRestore();
        if (geometry.measure(self)) |r| self.frame = r;
        return w.GetClientRect(self.hwnd, &self.client) != 0;
    }
    pub fn syncAfterPlacement(self: *Window) void {
        const prev = self.frame;
        _ = self.syncGeometry();
        if (!self.destroyed and !std.meta.eql(prev, self.frame)) _ = self.callbacks.moved.invoke(.{});
    }
    pub fn resizeRenderer(self: *Window) void {
        if (self.renderer) |r| r.resize(r.context, .init(.init(self.client.width()), .init(self.client.height()))) catch |err| self.report(err);
    }
    pub fn sizeChange(self: *Window, resize_renderer: bool) void {
        if (!self.syncGeometry()) return;
        if (resize_renderer) self.resizeRenderer();
        _ = self.callbacks.resize.invoke(.{ self.contentSize(), self.scale });
    }
    pub fn reconcileDisplay(self: *Window, always: bool) void {
        if (self.destroyed) return;
        const h = w.MonitorFromWindow(self.hwnd, 0) orelse return;
        const monitor = geometry.Monitor.fromHandle(h) orelse return;
        const changed = self.monitor.handle != h;
        self.monitor = monitor;
        if (changed or always) {
            self.services.registry.worker.wake();
            self.enqueue(.display, 0);
        }
    }
    pub fn outer(self: *Window, r: w.Rect) w.Rect {
        return self.border.windowRect(r, geometry.thickness(self.hwnd) orelse 1);
    }
    fn placeFrame(self: *Window, r: w.Rect, flags: u32) !void {
        self.pending_dpi = r;
        defer self.pending_dpi = null;
        try geometry.setRect(self.hwnd, self.outer(r), flags);
    }
    pub fn placeMaximized(self: *Window, monitor: H) !void {
        const m = geometry.Monitor.fromHandle(monitor) orelse return error.MissingMonitor;
        try geometry.setRect(self.hwnd, m.info.work.dilate(self.border.left), 32);
    }
    fn initialPlacement(self: *Window, requested: w.Rect) !void {
        const thickness = geometry.thickness(self.hwnd) orelse 1;
        const old = self.border.top;
        if (!self.popup and self.hidden_title and self.build >= 22000) self.border.top = thickness;
        if (self.fullscreen()) return;
        errdefer self.border.top = old;
        const rect = self.monitor.workspace(self.border.windowRect(requested, thickness), self.popup, false);
        var placement = geometry.placement(self.hwnd) orelse return error.PlacementFailed;
        if (!std.meta.eql(placement.normal, rect)) {
            placement.normal = rect;
            placement.show = 0;
            if (w.SetWindowPlacement(self.hwnd, &placement) == 0) return error.PlacementFailed;
        }
        if (old != self.border.top) geometry.notifyFrame(self.hwnd);
    }
    pub fn toggleMaximize(self: *Window) void {
        _ = w.ShowWindowAsync(self.hwnd, if (self.maximized()) 1 else 3);
    }
    pub fn toggleFullscreenNow(self: *Window) !void {
        const style = geometry.style(self.hwnd);
        if (self.fullscreen()) {
            const saved = self.restore.?;
            self.restore = null;
            geometry.nonRude(self.hwnd, true);
            _ = w.SetWindowLongW(self.hwnd, -16, @bitCast((style & ~@as(u32, geometry.windowed_style)) | saved.fullscreen_style.?));
            self.border.update(self.hwnd, w.GetDpiForWindow(self.hwnd), self.hidden_title);
            if (self.maximized()) {
                self.restore = .{ .frame = saved.frame };
                try self.placeMaximized(self.monitor.handle);
            } else try self.placeFrame(saved.frame.rect, 32);
        } else {
            self.restore = .{ .frame = self.restoreFrame(), .fullscreen_style = style & geometry.windowed_style };
            geometry.nonRude(self.hwnd, false);
            _ = w.SetWindowLongW(self.hwnd, -16, @bitCast(style & ~@as(u32, geometry.frame_style)));
            try geometry.setRect(self.hwnd, self.monitor.info.bounds, 32);
        }
        self.syncAfterPlacement();
    }
    fn queuePlacement(self: *Window, request: Placement) !void {
        try self.placements.append(self.allocator, request);
        errdefer _ = self.placements.pop();
        try self.post(if (request == .resize) .resize else .bounds, 0);
    }
    pub fn placeNext(self: *Window) !void {
        if (self.placements.items.len == 0) return;
        switch (self.placements.orderedRemove(0)) {
            .resize => |size| {
                if (w.SetWindowPos(self.hwnd, null, 0, 0, size.width.value, size.height.value, 2) == 0) return error.PlacementFailed;
            },
            .bounds => |b| {
                if (self.maximized() or self.fullscreen() or w.IsIconic(self.hwnd) != 0) return;
                const scale = if (b.id) |id| (geometry.Monitor.fromId(id) orelse return).scale else self.scale;
                try self.placeFrame(.fromBounds(b.frame, scale), 0);
                self.reconcileDisplay(false);
            },
        }
        self.syncAfterPlacement();
    }
    pub fn recover(self: *Window, session: H) !void {
        if (self.renderer) |r| {
            try r.recover(r.context, session);
            self.force = true;
            self.requestFrame();
        }
    }
    pub fn paint(self: *Window, force: bool) ?isize {
        const registry = self.services.registry;
        if (registry.drawing) {
            self.force = self.force or force;
            _ = w.ValidateRect(self.hwnd, null);
            self.requestFrame();
            return 0;
        }
        if (self.callbacks.frame.value == null or self.minimized) return null;
        registry.drawing = true;
        defer registry.drawing = false;
        _ = w.ValidateRect(self.hwnd, null);
        if (self.manipulation) |*handler| {
            handler.update() catch |err| self.report(err);
            if (self.destroyed) return 0;
            var queue = handler.drain();
            defer queue.deinit(self.allocator);
            for (queue.items) |event| _ = self.input(event);
            if (self.destroyed) return 0;
            if (handler.needsUpdates()) self.requestFrame();
        }
        const forced = force or self.force;
        self.force = false;
        if (forced) if (self.renderer) |r| r.mark_drawable(r.context);
        const signal = self.frames.signal.take();
        _ = self.callbacks.frame.invoke(.{.{ .force_render = forced, .signal_at = if (signal) |s| s.at else null, .signal_source = if (signal) |s| s.source else .native_callback }});
        if (self.registered) self.text.syncEnabled(self.hwnd);
        return 0;
    }
    pub fn close(self: *Window) void {
        if (!(self.callbacks.should_close.invoke(.{}) orelse true)) return;
        _ = self.callbacks.close.invokeOnce(.{});
    }
    fn restoreOwner(self: *Window) void {
        if (self.modal_owner) |h| {
            self.modal_owner = null;
            _ = w.EnableWindow(h, 1);
            _ = w.SetForegroundWindow(h);
        }
    }
    pub fn nativeDestroy(self: *Window) void {
        if (self.destroyed) return;
        self.destroyed = true;
        self.disconnectWakers();
        self.services.registry.remove(self);
        if (self.manipulation) |*handler| {
            handler.deinit();
            self.manipulation = null;
        }
        if (self.drop_target) |target| {
            self.drop_target = null;
            target.revoke();
        }
        if (self.access) |bridge| {
            self.access = null;
            bridge.disconnect();
        }
        self.restoreOwner();
        _ = self.callbacks.close.invokeOnce(.{});
    }
    /// Called by the dialog service after the last prompt has relinquished its owner.
    pub fn finishDestroy(self: *Window) void {
        if (self.destroyed or !self.attached) return;
        self.retain();
        defer self.release();
        if (w.DestroyWindow(self.hwnd) == 0) self.report(error.DestroyWindowFailed);
    }
    fn beginClose(self: *Window) void {
        if (self.destroyed or self.closing) return;
        self.closing = true;
        self.disconnectWakers();
        self.services.registry.remove(self);
        self.callbacks.active.deinit();
        self.callbacks.visible.deinit();
        self.callbacks.frame.deinit();
        _ = w.ShowWindowAsync(self.hwnd, 0);
        if (self.services.close_owner) |close_owner| if (close_owner(self.services.context, self)) return;
        if (self.services.close_owner != null or self.services.registry.drawing) {
            self.post(.destroy, 0) catch self.finishDestroy();
        } else self.finishDestroy();
    }
};

fn registerClass(icon: usize) !H {
    var instance: ?H = null;
    if (w.GetModuleHandleExW(6, class_name, &instance) == 0) return error.ModuleUnavailable;
    const wc = w.WindowClass{ .instance = instance.?, .proc = windowProcedure, .icon = @ptrFromInt(icon), .background = w.GetStockObject(4), .name = class_name };
    if (w.RegisterClassW(&wc) == 0) {
        if (w.GetLastError() != 1410) return error.RegisterWindowClass;
        var existing: w.WindowClass = undefined;
        if (w.GetClassInfoW(instance.?, class_name, &existing) == 0 or existing.proc != wc.proc)
            return error.WindowClassConflict;
    }
    return instance.?;
}
fn attach(win: *Window, hwnd: H) !void {
    win.hwnd = hwnd;
    const dpi = w.GetDpiForWindow(hwnd);
    if (dpi > 0) win.scale = @as(f32, @floatFromInt(dpi)) / 96;
    if (win.services.graphics) |graphics| win.renderer = try graphics.create(graphics.context, win.allocator, @ptrCast(hwnd));
    win.manipulation = try .init(win.allocator, hwnd, win.scale);
    win.mouse.settings(0);
    _ = w.SetWindowLongPtrW(hwnd, -21, w.address(win));
    if (w.GetWindowLongPtrW(hwnd, -21) != w.address(win)) return error.AttachWindow;
    win.retain();
    win.attached = true;
    win.services.registry.live_hwnds += 1;
}
fn windowProcedure(hwnd: H, msg: u32, wp: usize, lp: isize) callconv(w.cc) isize {
    if (msg == 0x81) {
        // CREATESTRUCTW.lpCreateParams is its first member.
        if (lp == 0) return 0;
        const win = w.ptr(?*Window, lp).* orelse return 0;
        attach(win, hwnd) catch |err| {
            win.create_error = err;
            return 0;
        };
        return w.DefWindowProcW(hwnd, msg, wp, lp);
    }
    const addr = w.GetWindowLongPtrW(hwnd, -21);
    if (addr == 0) return w.DefWindowProcW(hwnd, msg, wp, lp);
    const win = w.ptr(Window, addr);
    win.retain();
    defer win.release();
    if (msg == 0x82) {
        _ = w.SetWindowLongPtrW(hwnd, -21, 0);
        win.nativeDestroy();
        win.attached = false;
        win.services.registry.live_hwnds -= 1;
        if (win.services.owner_destroyed) |cb| cb(win.services.context, @intFromPtr(hwnd));
        win.release();
        return w.DefWindowProcW(hwnd, msg, wp, lp);
    }
    if (win.destroyed) return w.DefWindowProcW(hwnd, msg, wp, lp);
    const handled = messages.dispatch(win, msg, wp, lp) catch |err| blk: {
        win.report(err);
        break :blk @as(?isize, 0);
    };
    const result = handled orelse if (win.attached) w.DefWindowProcW(hwnd, msg, wp, lp) else 0;
    if (msg == 0x47 or msg == 0x7d or msg == 5) win.wakeIfShown();
    return result;
}
fn create(a: Allocator, id: t.WindowId, params: t.WindowParams, services: Services, test_hidden: bool) !p.PlatformWindow {
    if (params.kind == .anchored_popup) return error.PopupNotSupported;
    if (params.kind == .layer_shell) return error.LayerShellUnsupported;
    if (services.graphics == null and (!@import("builtin").is_test or !test_hidden or params.show)) return error.D3D11Required;
    const instance = try registerClass(services.icon);
    const owner: ?H = switch (params.kind) {
        .dialog => w.GetActiveWindow(),
        .floating => blk: {
            const active = services.registry.get(@intFromPtr(w.GetActiveWindow())) orelse break :blk null;
            break :blk if (active.canActivate() and !active.popup) active.hwnd else null;
        },
        else => null,
    };
    const hidden = if (params.titlebar) |bar| bar.appears_transparent else true;
    const title = if (params.titlebar) |bar| if (bar.title) |value| value.asStr() else "" else "";
    const name = try std.unicode.utf8ToUtf16LeAllocZ(a, title);
    defer a.free(name);
    const styles = geometry.Styles.init(params, owner != null, if (services.graphics) |graphics| graphics.direct_composition else false);
    const target = try geometry.Monitor.target(params.display_id);
    const initial = geometry.Initial.resolve(target, params.window_bounds);
    const border = try geometry.Border.init(styles, @intFromFloat(@round(initial.monitor.scale * 96)), hidden);
    const fullscreen = params.window_bounds == .fullscreen;
    const monitor = if (fullscreen) target else initial.monitor;
    const rect = if (fullscreen) target.info.bounds else border.windowRect(initial.frame, 1);
    const saved = geometry.RestoreFrame.init(initial.frame, initial.monitor);
    const win = try a.create(Window);
    win.* = .{
        .allocator = a,
        .services = services,
        .id = id,
        .instance = instance,
        .message_token = services.registry.nextMessageToken(),
        .monitor = monitor,
        .scale = monitor.scale,
        .frame = initial.frame,
        .border = border,
        .hidden_title = hidden,
        .movable = params.is_movable,
        .resizable = params.is_resizable,
        .minimizable = params.is_minimizable,
        .popup = params.kind == .pop_up,
        .minimum = params.window_min_size,
        .build = services.windows_build_number orelse geometry.buildNumber(),
        .appearance = if (services.platform) |platform| platform.windowAppearance() else .light,
        .debug_arena = .init(a),
        .text = .{ .methods = services.input },
        .restore = switch (params.window_bounds) {
            .windowed => null,
            .maximized => .{ .frame = saved },
            .fullscreen => .{ .frame = saved, .fullscreen_style = styles.normal & geometry.windowed_style },
        },
    };
    errdefer win.release();
    if (services.registry.profile_frames) win.frames.signal = .init(services.registry.io);
    if (test_hidden) win.unrendered = try .init(a);
    const style: u32 = switch (params.window_bounds) {
        .windowed => styles.normal,
        .maximized => styles.normal | 0x01000000,
        .fullscreen => (styles.normal & ~@as(u32, geometry.frame_style)) | 0x80000000,
    };
    if (params.kind == .dialog) if (owner) |h| {
        win.modal_owner = h;
        _ = w.EnableWindow(h, 0);
    };
    errdefer win.restoreOwner();
    const result = w.CreateWindowExW(styles.extended, class_name, name, style, rect.left, rect.top, rect.width(), rect.height(), owner, null, instance, win);
    if (win.create_error) |err| return err;
    const h = result orelse return error.CreateWindowFailed;
    if (!win.attached or win.destroyed) return error.DestroyedDuringCreation;
    errdefer win.finishDestroy();
    win.drop_target = try .init(win);
    geometry.nonRude(h, !fullscreen);
    geometry.darkMode(h, win.build, win.appearance);
    if (win.popup and win.build >= 22000) {
        const none: u32 = 0xfffffffe;
        _ = w.DwmSetWindowAttribute(h, 34, &none, 4);
    }
    win.initialPlacement(initial.frame) catch |err| win.report(err);
    if (win.maximized() and initial.monitor.handle != target.handle) {
        win.updateRestore();
        try win.placeMaximized(target.handle);
    }
    if (win.syncGeometry()) win.resizeRenderer();
    try services.registry.register(win);
    win.wakeIfShown();
    win.pending_show = if (params.show and !params.focus) 8 else if (win.maximized()) 3 else 5;
    if (params.show) try win.post(.show, 0);
    return try p.PlatformWindow.initOwned(a, Backend{ .inner = win });
}

/// The table lives in PlatformWindow, while native dispatch pins the separate Window.
const Backend = struct {
    inner: *Window,
    pub fn deinit(self: *Backend) void {
        const win = self.inner;
        win.beginClose();
        win.release();
    }
    pub fn windowHandle(self: Backend) !native.NativeWindowHandle {
        if (self.inner.destroyed) return error.HandleUnavailable;
        return .{ .win32 = .{ .hwnd = self.inner.hwnd, .instance = self.inner.instance } };
    }
    pub fn displayHandle(_: Backend) !native.NativeDisplayHandle {
        return .windows;
    }
    pub fn getRawHandle(self: Backend) ?H {
        return if (self.inner.destroyed) null else self.inner.hwnd;
    }
    pub fn bounds(self: Backend) p.Bounds {
        return self.inner.frame.logical(self.inner.scale);
    }
    pub fn windowBounds(self: Backend) t.WindowBounds {
        const win = self.inner;
        if (win.restore == null) return .{ .windowed = self.bounds() };
        const b = win.restoreFrame().logical();
        return if (win.fullscreen()) .{ .fullscreen = b } else .{ .maximized = b };
    }
    pub fn isMaximized(self: Backend) bool {
        return self.inner.maximized();
    }
    pub fn isFullscreen(self: Backend) bool {
        return self.inner.fullscreen();
    }
    pub fn contentSize(self: Backend) p.Size {
        return self.inner.contentSize();
    }
    pub fn resize(self: Backend, size: p.Size) !void {
        // Capture device size and borders together, before a queued DPI change.
        const b = self.inner.border;
        var outer_size = size.toDevicePixels(self.inner.scale);
        outer_size.width.value +|= b.left +| b.right;
        outer_size.height.value +|= b.top +| b.bottom;
        try self.inner.queuePlacement(.{ .resize = outer_size });
    }
    pub fn setBounds(self: Backend, b: p.Bounds, id: ?t.DisplayId) !void {
        try self.inner.queuePlacement(.{ .bounds = .{ .frame = b, .id = id } });
    }
    pub fn scaleFactor(self: Backend) f32 {
        return self.inner.scale;
    }
    pub fn appearance(self: Backend) t.WindowAppearance {
        return self.inner.appearance;
    }
    pub fn display(self: Backend) ?p.PlatformDisplay {
        if (self.inner.services.platform) |platform| for (platform.displays()) |d| if (d.id() == self.inner.monitor.id()) return d;
        return .init(&self.inner.monitor);
    }
    pub fn mousePosition(self: Backend) p.Point {
        return if (self.inner.destroyed) self.inner.mouse.position else w.Point.cursor(self.inner.hwnd).logical(self.inner.scale);
    }
    pub fn modifiers(_: Backend) keys.Modifiers {
        return keyboard.currentModifiers();
    }
    pub fn capslock(_: Backend) keys.Capslock {
        return keyboard.currentCapslock();
    }
    pub fn setTextInputConfiguration(_: Backend, _: @import("input.zig").TextInputConfiguration) void {}
    pub fn setInputHandler(self: Backend, h: p.AnyInputHandler) void {
        self.inner.text.set(h);
    }
    pub fn takeInputHandler(self: Backend) ?p.AnyInputHandler {
        return self.inner.text.take();
    }
    pub fn prompt(self: Backend, level: t.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const t.PromptButton) ?p.PromptTask {
        const win = self.inner;
        if (win.destroyed) return null;
        const cb = win.services.prompt orelse return null;
        return cb(win.services.context, @intFromPtr(win.hwnd), level, message, detail, answers);
    }
    pub fn activate(self: Backend) void {
        if (!self.inner.destroyed) self.inner.enqueue(.activate, 1);
    }
    pub fn requestAttention(self: Backend) void {
        if (!self.isActive() and !self.inner.destroyed) self.inner.enqueue(.attention, 0);
    }
    pub fn isActive(self: Backend) bool {
        return !self.inner.destroyed and w.GetActiveWindow() == self.inner.hwnd;
    }
    pub fn visibility(self: Backend) t.WindowVisibility {
        return self.inner.visibility();
    }
    pub fn isHovered(self: Backend) bool {
        return self.inner.isHovered();
    }
    pub fn backgroundAppearance(self: Backend) t.WindowBackgroundAppearance {
        return self.inner.background;
    }
    pub fn setBackgroundAppearance(self: Backend, next: t.WindowBackgroundAppearance) void {
        const win = self.inner;
        if (!win.destroyed) geometry.background(win.hwnd, win.build, &win.background, next) catch |err| win.report(err);
    }
    pub fn getTitle(self: Backend) []const u8 {
        const win = self.inner;
        if (win.destroyed) return "";
        const length = w.GetWindowTextLengthW(win.hwnd);
        if (length <= 0) return "";
        const buf = win.allocator.alloc(u16, @as(usize, @intCast(length)) + 1) catch return win.title;
        defer win.allocator.free(buf);
        const n = w.GetWindowTextW(win.hwnd, buf.ptr, length +| 1);
        if (n <= 0) return "";
        const value = std.unicode.wtf16LeToWtf8Alloc(win.allocator, buf[0..@intCast(n)]) catch return win.title;
        std.unicode.wtf8ToUtf8Lossy(value, value) catch unreachable;
        win.allocator.free(win.title);
        win.title = value;
        return value;
    }
    pub fn setTitle(self: Backend, value: []const u8) !void {
        const win = self.inner;
        if (win.destroyed) return error.WindowClosed;
        const name = try std.unicode.utf8ToUtf16LeAllocZ(win.allocator, value);
        defer win.allocator.free(name);
        if (w.SetWindowTextW(win.hwnd, name) == 0) return error.SetWindowTextFailed;
    }
    pub fn minimize(self: Backend) void {
        const win = self.inner;
        if (win.pending_show != null) {
            win.pending_show = 7;
        } else if (win.registered) _ = w.ShowWindowAsync(win.hwnd, 6);
    }
    pub fn zoom(self: Backend) !void {
        const win = self.inner;
        if (win.destroyed) return error.WindowClosed;
        if (w.IsWindowVisible(win.hwnd) != 0) win.toggleMaximize() else if (win.pending_show != null) {
            win.pending_show = 3;
        }
    }
    pub fn toggleFullscreen(self: Backend) !void {
        try self.inner.post(.fullscreen, 0);
    }
    pub fn onRequestFrame(self: Backend, c: p.FrameCallback) void {
        self.inner.callbacks.frame.replace(c);
    }
    pub fn onInput(self: Backend, c: p.InputCallback) void {
        self.inner.callbacks.input.replace(c);
    }
    pub fn onActiveStatusChange(self: Backend, c: p.BoolCallback) void {
        self.inner.callbacks.active.replace(c);
    }
    pub fn onVisibilityChange(self: Backend, c: p.VisibilityCallback) void {
        self.inner.last_visibility = self.visibility();
        self.inner.callbacks.visible.replace(c);
    }
    pub fn onHoverStatusChange(self: Backend, c: p.BoolCallback) void {
        self.inner.callbacks.hover.replace(c);
    }
    pub fn onResize(self: Backend, c: p.ResizeCallback) void {
        self.inner.callbacks.resize.replace(c);
    }
    pub fn onMoved(self: Backend, c: p.VoidCallback) void {
        self.inner.callbacks.moved.replace(c);
    }
    pub fn onDisplayChanged(self: Backend, c: p.VoidCallback) void {
        self.inner.callbacks.display.replace(c);
    }
    pub fn onShouldClose(self: Backend, c: p.PredicateCallback) void {
        self.inner.callbacks.should_close.replace(c);
    }
    pub fn onClose(self: Backend, c: p.VoidCallback) void {
        self.inner.callbacks.close.replace(c);
    }
    pub fn onAppearanceChanged(self: Backend, c: p.VoidCallback) void {
        self.inner.callbacks.appearance.replace(c);
    }
    pub fn onHitTestWindowControl(self: Backend, c: p.ControlCallback) void {
        self.inner.callbacks.hit.replace(c);
    }
    pub fn draw(self: Backend, scene: *const p.Scene) t.DrawOutcome {
        const win = self.inner;
        if (win.destroyed) return .deferred;
        win.retain();
        defer win.release();
        // A frame that did not reach Present must be retried. Keep the
        // existing vsync wakeup even when the compositor rejects the frame.
        defer if (!win.destroyed) win.requestFrame();
        if (win.renderer) |r| {
            r.draw(r.context, scene, win.background) catch |err| {
                if (err != error.RecoveringDevice) win.report(err);
                return .deferred;
            };
        }
        return .presented;
    }
    pub fn scheduleFrame(self: Backend) !void {
        self.inner.requestFrame();
    }
    pub fn frameWaker(self: Backend) !?p.FrameWaker {
        const win = self.inner;
        if (!win.registered or win.closing or win.destroyed) return null;
        if (win.weak == null) {
            const weak = try win.allocator.create(Weak);
            weak.* = .{
                .allocator = win.allocator,
                .io = win.services.registry.io,
                .target = .{ .frames = &win.frames, .hwnd = win.hwnd, .worker = &win.services.registry.worker },
            };
            win.weak = weak;
        }
        const weak = win.weak.?;
        _ = weak.refs.fetchAdd(1, .monotonic);
        return .{ .context = weak, .call = Weak.wake, .release = Weak.drop };
    }
    pub fn spriteAtlas(self: Backend) p.PlatformAtlas {
        if (self.inner.renderer) |r| return r.sprite_atlas(r.context);
        return self.inner.unrendered.?.platform();
    }
    pub fn gpuSpecs(self: Backend) !?p.GpuSpecs {
        const r = self.inner.renderer orelse return null;
        return r.gpu_specs(r.context, self.inner.allocator);
    }
    pub fn renderToImage(self: Backend, scene: *const p.Scene) !p.BgraImage {
        const r = self.inner.renderer orelse return error.UnrenderedTestWindow;
        return r.render_to_image(r.context, self.inner.allocator, scene, self.inner.background);
    }
    pub fn isSubpixelRenderingSupported(_: Backend) bool {
        return true;
    }
    pub fn updateImePosition(self: Backend, b: p.Bounds) void {
        if (!self.inner.destroyed) ime.position(self.inner.hwnd, b, self.inner.scale);
    }
    pub fn showWindowMenu(self: Backend, pt: p.Point) void {
        const win = self.inner;
        if (win.destroyed) return;
        var pos: w.Point = .{ .x = w.coord(@round(pt.x.value * win.scale)), .y = w.coord(@round(pt.y.value * win.scale)) };
        if (w.ClientToScreen(win.hwnd, &pos) != 0) win.enqueue(.menu, pos.pack());
    }
    pub fn startWindowMove(self: Backend) void {
        if (self.inner.movable and self.inner.registered) self.inner.enqueue(.move, 2);
    }
    pub fn startWindowResize(self: Backend, edge: t.ResizeEdge) void {
        if (!self.inner.resizable or self.inner.maximized() or !self.inner.registered) return;
        self.inner.enqueue(.move, switch (edge) {
            .top => 12,
            .top_right => 14,
            .right => 11,
            .bottom_right => 17,
            .bottom => 15,
            .bottom_left => 16,
            .left => 10,
            .top_left => 13,
        });
    }
    pub fn canStartExternalDrag(self: Backend) bool {
        return self.inner.registered;
    }
    pub fn startExternalDrag(self: Backend, payload: *const events.ExternalDragPayload) bool {
        const win = self.inner;
        if (!win.registered) return false;
        var files = drag.Files.init(win.allocator, payload.files) catch return false;
        win.post(.drag, 0) catch {
            files.deinit();
            return false;
        };
        if (win.external) |*prev| prev.deinit();
        win.external = files;
        return true;
    }
    pub fn playSystemBell(_: Backend) void {
        _ = w.MessageBeep(0);
    }
    pub fn a11yInit(self: Backend, callbacks: p.A11yCallbacks) void {
        const win = self.inner;
        if (win.destroyed) return p.discard(callbacks);
        const bridge = accessibility.Bridge.init(win.allocator, win.hwnd, callbacks) catch |err| {
            p.discard(callbacks);
            win.report(err);
            return;
        };
        const old = win.access;
        win.access = bridge;
        if (old) |b| b.disconnect();
    }
    pub fn a11yTreeUpdate(self: Backend, update: a11y.TreeUpdate) void {
        if (self.inner.access) |bridge| bridge.update(update) else p.discard(update);
    }
    pub fn debugState(self: Backend) std.json.Value {
        return @import("windows_window/debug.zig").snapshot(self.inner) catch .null;
    }
};

test {
    _ = w;
    _ = vsync;
    _ = keyboard;
    _ = geometry;
    _ = ime;
    _ = dm;
    _ = drag;
    _ = accessibility;
    _ = @import("windows_window/uia_text.zig");
    _ = @import("windows_window/text_document.zig");
    _ = messages;
    if (w.windows) {
        std.testing.refAllDecls(WindowRegistry);
        std.testing.refAllDecls(Window);
        std.testing.refAllDecls(WindowsKeyboardLayout);
        _ = &openWindow;
    }
}
fn hiddenParams() t.WindowParams {
    const opts: t.WindowOptions = .{ .show = false, .focus = false, .titlebar = null, .window_bounds = .{ .windowed = .{ .size = .init(.init(480), .init(320)) } } };
    return opts.toParams(null, t.DisplaySet{});
}
test "openWindow reports unavailable backends and never shows an unrendered window" {
    var registry = WindowRegistry.init(std.testing.allocator, std.testing.io, 7);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    const id: t.WindowId = @fromBackingInt(101);
    if (!w.windows) return std.testing.expectError(error.UnsupportedPlatform, openWindow(std.testing.allocator, id, params, .{ .registry = &registry }));
    try std.testing.expectError(error.D3D11Required, openWindow(std.testing.allocator, id, params, .{ .registry = &registry }));
    params.show = true;
    try std.testing.expectError(error.D3D11Required, create(std.testing.allocator, id, params, .{ .registry = &registry }, true));
}
test "Windows hidden HWND routes key, title, size, hit, paint and close through PlatformWindow" {
    if (!w.windows) return error.SkipZigTest;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    const a = std.testing.allocator;
    var registry = WindowRegistry.init(a, std.testing.io, 0xcafe);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    params.window_min_size = .init(.init(220), .init(120));
    var handle = try create(a, @fromBackingInt(41), params, .{ .registry = &registry }, true);
    var owned = true;
    defer if (owned) handle.deinit();
    const h = handle.getRawHandle().?;
    try std.testing.expect(w.IsWindow(h) != 0 and w.IsWindowVisible(h) == 0);
    try std.testing.expectEqual(h, (try handle.windowHandle()).win32.hwnd);
    try std.testing.expect((try handle.displayHandle()) == .windows);
    try handle.setTitle("GPUI hidden 日本");
    try std.testing.expectEqualStrings("GPUI hidden 日本", handle.getTitle());
    const Listener = struct {
        keys_seen: usize = 0,
        paints: usize = 0,
        frames: usize = 0,
        closes: usize = 0,
        allow: bool = false,
        fn receive(self: *@This(), event: *const events.PlatformInput) p.DispatchEventResult {
            const stroke = switch (event.*) {
                .key_down => |down| down.keystroke,
                .key_up => |up| up.keystroke,
                else => return .{},
            };
            if (std.mem.eql(u8, stroke.key, "f5")) self.keys_seen += 1;
            return .{ .propagate = false };
        }
        fn frame(self: *@This(), options: t.RequestFrameOptions) void {
            self.paints += 1;
            if (options.force_render) self.frames += 1;
        }
        fn close(self: *@This()) void {
            self.closes += 1;
        }
        fn shouldClose(self: *@This()) bool {
            return self.allow;
        }
    };
    var listener: Listener = .{};
    handle.onInput(.init(&listener, Listener.receive));
    handle.onRequestFrame(.init(&listener, Listener.frame));
    handle.onClose(.init(&listener, Listener.close));
    handle.onShouldClose(.init(&listener, Listener.shouldClose));
    try std.testing.expect(registry.translateAccelerator(@intFromPtr(h), 0x100, 116, 0));
    _ = w.SendMessageW(h, 0x101, 116, 0);
    try std.testing.expectEqual(2, listener.keys_seen);
    const generation = registry.worker.snapshot();
    _ = w.SendMessageW(h, 0x7e, 0, 0);
    try std.testing.expect(registry.worker.snapshot() != generation);
    var mm = std.mem.zeroes(w.MinMax);
    _ = w.SendMessageW(h, 0x24, 0, w.address(&mm));
    try std.testing.expect(mm.min_track.x >= 220 and mm.min_track.y >= 120);
    try std.testing.expectEqual(@as(isize, w.no_interface), w.SendMessageW(h, 0x3d, 0, -2));
    _ = w.SendMessageW(h, 0x404, 0, 0);
    try std.testing.expectEqual(0, listener.frames);
    _ = w.SendMessageW(h, 0x404, 0xcafe, 0);
    try std.testing.expectEqual(1, listener.frames);
    // Two WM_SIZE/SIZE_MINIMIZED notifications must leave the frame
    // callback available to the first WM_PAINT after restoration.
    const before_minimize = listener.paints;
    for (0..2) |_| {
        _ = w.SendMessageW(h, 0x05, 1, 0);
        _ = w.SendMessageW(h, 0x0f, 0, 0);
        try std.testing.expectEqual(before_minimize, listener.paints);
    }
    _ = w.SendMessageW(h, 0x05, 0, 0);
    const restored = listener.paints;
    _ = w.SendMessageW(h, 0x0f, 0, 0);
    try std.testing.expectEqual(restored + 1, listener.paints);
    _ = w.SendMessageW(h, 0x10, 0, 0);
    try std.testing.expectEqual(0, listener.closes);
    listener.allow = true;
    _ = w.SendMessageW(h, 0x10, 0, 0);
    _ = w.SendMessageW(h, 0x10, 0, 0);
    try std.testing.expectEqual(1, listener.closes);
    try std.testing.expect(handle.debugState().object.get("native").? == .object);
    var wake = (try handle.frameWaker()).?;
    defer wake.deinit();
    handle.deinit();
    owned = false;
    try wake.invoke(.{});
    try std.testing.expect(w.IsWindow(h) == 0 and registry.get(@intFromPtr(h)) == null);
}

test "deferred command identities survive wrap without accepting platform messages" {
    var registry = WindowRegistry.init(std.testing.allocator, std.testing.io, 1);
    defer registry.deinit();
    registry.sequence = std.math.maxInt(usize) - 1;
    const first = registry.nextMessageToken();
    const next = registry.nextMessageToken();
    try std.testing.expect(first != next and first != 0 and next != 0);
    try std.testing.expect(first != registry.validation_number and next != registry.validation_number);
}

test "Windows renderer creation failure escapes WM_NCCREATE without publishing a window" {
    if (!w.windows) return error.SkipZigTest;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    const Failure = struct {
        calls: usize = 0,
        fn createRenderer(raw: *anyopaque, _: Allocator, _: std.os.windows.HWND) !Renderer {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.SwapChainCreationFailed;
        }
    };
    var failure: Failure = .{};
    const a = std.testing.allocator;
    var registry = WindowRegistry.init(a, std.testing.io, 67);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    try std.testing.expectError(error.SwapChainCreationFailed, openWindow(a, @fromBackingInt(1), params, .{
        .registry = &registry,
        .graphics = .{ .context = &failure, .create = Failure.createRenderer, .direct_composition = false },
    }));
    try std.testing.expectEqual(1, failure.calls);
    try std.testing.expectEqual(0, registry.live_hwnds);
    try std.testing.expectEqual(0, registry.windows.items.len);
}

test "Windows nested frame requests and destruction during a registry visit" {
    if (!w.windows) return error.SkipZigTest;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    const a = std.testing.allocator;
    const token = 12345;
    var registry = WindowRegistry.init(a, std.testing.io, token);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    var first = try create(a, @fromBackingInt(100), params, .{ .registry = &registry }, true);
    defer first.deinit();
    var second = try create(a, @fromBackingInt(101), params, .{ .registry = &registry }, true);
    defer second.deinit();
    const h1 = first.getRawHandle().?;
    const h2 = second.getRawHandle().?;
    const win1 = registry.get(@intFromPtr(h1)).?;
    const win2 = registry.get(@intFromPtr(h2)).?;
    const Call = struct {
        other: *Window,
        visited: usize = 0,
        changes: usize = 0,
        forced: usize = 0,
        fn nested(self: *@This(), _: t.RequestFrameOptions) void {
            _ = w.SendMessageW(self.other.hwnd, @backingInt(Message.force), token, 0);
        }
        fn frame(self: *@This(), options: t.RequestFrameOptions) void {
            if (options.force_render) self.forced += 1;
        }
        fn display(self: *@This()) void {
            self.changes += 1;
        }
        fn visit(self: *@This(), _: *Window) void {
            self.visited += 1;
            self.other.finishDestroy();
        }
    };
    var ctx: Call = .{ .other = win2 };
    first.onRequestFrame(.init(&ctx, Call.nested));
    second.onRequestFrame(.init(&ctx, Call.frame));
    second.onDisplayChanged(.init(&ctx, Call.display));
    _ = w.SendMessageW(h2, @backingInt(Message.display), win1.message_token, 0);
    try std.testing.expectEqual(0, ctx.changes);
    _ = w.SendMessageW(h2, @backingInt(Message.display), win2.message_token, 0);
    try std.testing.expectEqual(1, ctx.changes);
    _ = w.SendMessageW(h1, @backingInt(Message.force), token, 0);
    try std.testing.expect(win2.force and win2.frames.requested.load(.acquire));
    try std.testing.expectEqual(0, ctx.forced);
    _ = w.SendMessageW(h2, 0xf, 0, 0);
    try std.testing.expect(!win2.force and !registry.drawing);
    try std.testing.expectEqual(1, ctx.forced);
    try registry.forEachLiveWindow(&ctx, Call.visit);
    try std.testing.expectEqual(1, ctx.visited);
    try std.testing.expect(win2.destroyed and win2.manipulation == null and win2.drop_target == null);
    try std.testing.expect(second.getRawHandle() == null and registry.get(@intFromPtr(h2)) == null);
    try std.testing.expect(second.debugState().object.get("native").? == .null);
    try std.testing.expectError(error.WindowClosed, second.resize(.init(.init(400), .init(200))));
    try std.testing.expectEqual(0, win2.placements.items.len);
}

test "Windows hidden window routes mouse, DPI, presentation and device recovery through the renderer hooks" {
    if (!w.windows) return error.SkipZigTest;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    const a = std.testing.allocator;
    var registry = WindowRegistry.init(a, std.testing.io, 9);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    const Probe = struct {
        const Self = @This();
        const Bg = t.WindowBackgroundAppearance;
        atlas: @import("atlas.zig").SharedHeadlessAtlas,
        sizes: usize = 0,
        last_size: ?p.DeviceSize = null,
        draw_count: usize = 0,
        draw_error: ?anyerror = null,
        reported: ?anyerror = null,
        restores: usize = 0,
        destroyed: usize = 0,
        marks: usize = 0,
        forced: usize = 0,
        moves: usize = 0,
        wheel: f32 = 0,
        position: p.Point = .{},
        fn get(raw: *anyopaque) *Self {
            return @ptrCast(@alignCast(raw));
        }
        fn createRenderer(raw: *anyopaque, _: Allocator, _: std.os.windows.HWND) !Renderer {
            return .{
                .context = raw,
                .destroy = destroy,
                .resize = resize,
                .draw = draw,
                .recover = recover,
                .mark_drawable = mark,
                .sprite_atlas = spriteAtlas,
                .gpu_specs = specs,
                .render_to_image = capture,
            };
        }
        fn destroy(raw: *anyopaque) void {
            get(raw).destroyed += 1;
        }
        fn resize(raw: *anyopaque, size: p.DeviceSize) !void {
            get(raw).sizes += 1;
            get(raw).last_size = size;
        }
        fn draw(raw: *anyopaque, _: *const p.Scene, _: Bg) !void {
            const self = get(raw);
            self.draw_count += 1;
            if (self.draw_error) |err| return err;
        }
        fn report(raw: ?*anyopaque, err: anyerror) void {
            get(raw.?).reported = err;
        }
        fn recover(raw: *anyopaque, session: *anyopaque) !void {
            if (session != raw) return error.WrongSession;
            get(raw).restores += 1;
        }
        fn mark(raw: *anyopaque) void {
            get(raw).marks += 1;
        }
        fn spriteAtlas(raw: *anyopaque) p.PlatformAtlas {
            return get(raw).atlas.platform();
        }
        fn specs(_: *anyopaque, _: Allocator) !?p.GpuSpecs {
            return null;
        }
        fn capture(_: *anyopaque, _: Allocator, _: *const p.Scene, _: Bg) !p.BgraImage {
            return error.CaptureFailed;
        }
        fn frame(self: *Self, options: t.RequestFrameOptions) void {
            if (options.force_render) self.forced += 1;
        }
        fn input(self: *Self, event: *const events.PlatformInput) p.DispatchEventResult {
            switch (event.*) {
                .mouse_move => |m| {
                    self.moves += 1;
                    self.position = m.position;
                },
                .scroll => |scroll| self.wheel += scroll.delta.lines.x,
                else => {},
            }
            return .{ .propagate = false };
        }
    };
    var probe = Probe{ .atlas = try .init(a) };
    defer probe.atlas.deinit();
    var scene = p.Scene.init(a);
    defer scene.deinit();
    {
        var handle = try openWindow(a, @fromBackingInt(32), params, .{
            .registry = &registry,
            .context = &probe,
            .report_error = Probe.report,
            .graphics = .{ .context = &probe, .create = Probe.createRenderer, .direct_composition = false },
        });
        defer handle.deinit();
        const h = handle.getRawHandle().?;
        const win = registry.get(@intFromPtr(h)).?;
        handle.onInput(.init(&probe, Probe.input));
        handle.onRequestFrame(.init(&probe, Probe.frame));
        const pt: w.Point = .{ .x = -18, .y = 75 };
        for ([_]usize{ 0, 0, 1 }) |wp| _ = w.SendMessageW(h, 0x200, wp, pt.pack());
        try std.testing.expectEqual(2, probe.moves);
        try std.testing.expectEqual(pt.logical(handle.scaleFactor()), probe.position);
        try std.testing.expect(handle.isHovered());
        win.mouse.chars = 3;
        _ = w.SendMessageW(h, 0x20e, 60 << 16, pt.pack());
        try std.testing.expectEqual(-1.5, probe.wheel);
        const old = probe.sizes;
        var rect: w.Rect = .{};
        try std.testing.expect(w.GetWindowRect(h, &rect) != 0);
        const dpi = w.GetDpiForWindow(h);
        _ = w.SendMessageW(h, 0x2e0, dpi | (dpi << 16), w.address(&rect));
        try std.testing.expect(probe.sizes > old);
        try std.testing.expectEqual(win.client.width(), probe.last_size.?.width.value);
        try std.testing.expectEqual(win.client.height(), probe.last_size.?.height.value);
        try std.testing.expectEqual(t.DrawOutcome.presented, handle.draw(&scene));
        try std.testing.expectEqual(1, probe.draw_count);
        probe.draw_error = error.PresentFailed;
        win.frames.requested.store(false, .release);
        try std.testing.expectEqual(t.DrawOutcome.deferred, handle.draw(&scene));
        try std.testing.expect(win.frames.requested.load(.acquire));
        try std.testing.expectEqual(@as(?anyerror, error.PresentFailed), probe.reported);
        probe.reported = null;
        probe.draw_error = error.RecoveringDevice;
        try std.testing.expectEqual(t.DrawOutcome.deferred, handle.draw(&scene));
        try std.testing.expect(probe.reported == null);
        probe.draw_error = null;
        try std.testing.expectEqual(t.DrawOutcome.presented, handle.draw(&scene));
        try std.testing.expectEqual(4, probe.draw_count);
        try std.testing.expectError(error.CaptureFailed, handle.renderToImage(&scene));
        try std.testing.expect(!registry.requestFrames(null, .native_callback));
        try std.testing.expect(win.frames.requested.load(.acquire));
        _ = w.SendMessageW(h, @backingInt(Message.device), 0, w.address(&probe));
        try std.testing.expectEqual(0, probe.restores);
        _ = w.SendMessageW(h, @backingInt(Message.device), registry.validation_number, w.address(&probe));
        try std.testing.expectEqual(1, probe.restores);
        for (0..2) |_| _ = w.SendMessageW(h, 0xf, 0, 0);
        try std.testing.expectEqual(1, probe.forced);
        try std.testing.expectEqual(1, probe.marks);
        try std.testing.expect(w.IsWindowVisible(h) == 0);
    }
    try std.testing.expectEqual(1, probe.destroyed);
}

test "Windows Unicode IME and supplementary characters commit through AnyInputHandler" {
    if (!w.windows) return error.SkipZigTest;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    const a = std.testing.allocator;
    const Range = @import("input.zig").UTF16Range;
    const Editor = struct {
        commits: std.ArrayList(u8) = .empty,
        pub fn deinit(self: *@This()) void {
            self.commits.deinit(std.testing.allocator);
        }
        pub fn replaceTextInRange(self: *@This(), _: ?Range, value: []const u8) !void {
            try self.commits.appendSlice(std.testing.allocator, value);
        }
        pub fn queryAcceptsTextInput(_: *@This()) bool {
            return true;
        }
        pub fn queryAcceptsFocusedTextInput(_: *@This()) bool {
            return false;
        }
        pub fn selectedTextRange(_: *@This(), _: bool) ?@import("input.zig").UTF16Selection {
            return null;
        }
        pub fn boundsForRange(_: *@This(), _: Range) ?p.Bounds {
            return null;
        }
        pub fn focusId(_: *@This()) ?u64 {
            return null;
        }
        pub fn replaceAndMarkTextInRange(_: *@This(), _: ?Range, _: []const u8, _: ?Range) !void {
            return error.UnexpectedMark;
        }
        pub fn paste(_: *@This(), item: @import("clipboard.zig").ClipboardItem) !void {
            p.discard(item);
            return error.UnexpectedPaste;
        }
    };
    var params = hiddenParams();
    defer params.deinit();
    var registry = WindowRegistry.init(a, std.testing.io, 818);
    defer registry.deinit();
    var handle = try create(a, @fromBackingInt(48), params, .{
        .registry = &registry,
        .input = InputMethods.forHandler(Editor),
    }, true);
    defer handle.deinit();
    handle.setInputHandler(try p.AnyInputHandler.init(a, Editor{}));
    const h = handle.getRawHandle().?;
    // DefWindowProcW may post WM_CHAR in response to WM_IME_CHAR. Process
    // only character messages for this HWND, without entering a modal loop.
    const Queue = struct {
        const Msg = extern struct { hwnd: ?H, id: u32, wp: usize, lp: isize, time: u32, point: w.Point, private: u32 };
        extern "user32" fn PeekMessageW(*Msg, H, u32, u32, u32) callconv(w.cc) i32;
        extern "user32" fn DispatchMessageW(*const Msg) callconv(w.cc) isize;
    };
    _ = w.SendMessageW(h, 0x286, 'é', 1);
    var msg: Queue.Msg = undefined;
    if (Queue.PeekMessageW(&msg, h, 0x102, 0x102, 1) != 0 and msg.id == 0x102) _ = Queue.DispatchMessageW(&msg);
    for ([_]usize{ 0xd83d, 0xde00 }) |unit| _ = w.SendMessageW(h, 0x102, unit, 1);
    var handler = handle.takeInputHandler().?;
    defer handler.deinit();
    try std.testing.expectEqualStrings("é😀", handler.get(Editor).?.commits.items);
    try std.testing.expect(handle.takeInputHandler() == null);
}

test "Windows WM_GETOBJECT balances activation when nested destruction closes the HWND" {
    if (!w.windows) return error.SkipZigTest;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    const a = std.testing.allocator;
    var registry = WindowRegistry.init(a, std.testing.io, 0xcafe);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    var builder = a11y.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame("nested activation", null);
    var tree = try builder.finalize();
    defer tree.deinit();

    const Probe = struct {
        hwnd: H,
        result: ?*const a11y.TreeUpdate,
        starts: usize = 0,
        stops: usize = 0,
        releases: usize = 0,
        destroyed: bool = false,
        fn get(raw: H) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn activate(raw: H) ?a11y.TreeUpdate {
            const self = get(raw);
            self.starts += 1;
            self.destroyed = w.DestroyWindow(self.hwnd) != 0;
            return if (self.result) |initial| initial.clone() else null;
        }
        fn deactivate(raw: H) void {
            get(raw).stops += 1;
        }
        fn action(_: H, _: a11y.ActionRequest) void {}
        fn drop(raw: H) void {
            get(raw).releases += 1;
        }
    };
    for ([_]bool{ true, false }) |accepted| {
        var probe: Probe = undefined;
        var native_window = try create(a, @fromBackingInt(57), params, .{ .registry = &registry }, true);
        defer native_window.deinit();
        const hwnd = (try native_window.windowHandle()).win32.hwnd;
        probe = .{ .hwnd = hwnd, .result = if (accepted) &tree else null };
        native_window.a11yInit(.{ .context = &probe, .activation = Probe.activate, .deactivation = Probe.deactivate, .action = Probe.action, .destroy = Probe.drop });
        const result = w.SendMessageW(hwnd, 0x3d, 0, -25); // WM_GETOBJECT, UiaRootObjectId
        try std.testing.expectEqual(0, result);
        try std.testing.expect(probe.destroyed);
        try std.testing.expectEqual(1, probe.starts);
        try std.testing.expectEqual(@as(usize, @intFromBool(accepted)), probe.stops);
        try std.testing.expectEqual(1, probe.releases);
        try std.testing.expectEqual(0, registry.live_hwnds);
        try std.testing.expectError(error.HandleUnavailable, native_window.windowHandle());
        try std.testing.expect(native_window.getRawHandle() == null);
    }
}

test "Windows WM_DESTROY releases accessibility state with a retained UIA provider" {
    if (!w.windows) return error.SkipZigTest;
    const testing = std.testing;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    var registry = WindowRegistry.init(testing.allocator, testing.io, 0xbeef);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    const Probe = struct {
        stops: usize = 0,
        drops: usize = 0,
        fn activate(_: H) ?a11y.TreeUpdate {
            return null;
        }
        fn action(_: H, _: a11y.ActionRequest) void {}
        fn deactivate(raw: H) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.stops += 1;
        }
        fn drop(raw: H) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drops += 1;
        }
    };
    var probe: Probe = .{};
    var handle = try create(testing.allocator, @fromBackingInt(58), params, .{ .registry = &registry }, true);
    defer handle.deinit();
    const hwnd = (try handle.windowHandle()).win32.hwnd;
    handle.a11yInit(.{ .context = &probe, .activation = Probe.activate, .deactivation = Probe.deactivate, .action = Probe.action, .destroy = Probe.drop });
    const bridge = registry.get(@intFromPtr(hwnd)).?.access.?;
    var builder = a11y.A11yNodeBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.beginFrame("retained", null);
    _ = try builder.pushLeaf(1, .{ .role = .button, .actions = .initOne(.click) });
    bridge.tree = try builder.finalize();
    const provider = try accessibility.Provider.create(bridge, 1);
    defer _ = accessibility.Interface.drop(&provider.simple);
    try testing.expect(provider.node() != null);
    try testing.expect(w.DestroyWindow(hwnd) != 0);
    try testing.expectEqual(1, probe.stops);
    try testing.expectEqual(1, probe.drops);
    try testing.expect(bridge.tree == null);
    try testing.expect(provider.node() == null);
    try testing.expectEqual(accessibility.unavailable, provider.action(.click, null));
}

test "Windows worker frame wake disconnects at WM_DESTROY before the final adapter release" {
    if (!w.windows) return error.SkipZigTest;
    const testing = std.testing;
    try w.check(w.OleInitialize(null));
    defer w.OleUninitialize();
    var registry = WindowRegistry.init(testing.allocator, testing.io, 0xbeef);
    defer registry.deinit();
    var params = hiddenParams();
    defer params.deinit();
    var adapter = try create(testing.allocator, @fromBackingInt(53), params, .{ .registry = &registry }, true);
    defer adapter.deinit();
    const hwnd = adapter.getRawHandle().?;
    const pinned = registry.get(@intFromPtr(hwnd)).?;
    pinned.retain();
    defer pinned.release();
    pinned.frames.requested.store(false, .release);

    const Worker = struct {
        waker: p.FrameWaker,
        delivered: std.Io.Event = .unset,
        closing: std.Io.Event = .unset,
        closed: std.Io.Event = .unset,
        failed: bool = false,

        fn signal(self: *@This()) void {
            self.waker.invoke(.{}) catch {
                self.failed = true;
            };
        }
        fn run(self: *@This()) void {
            defer self.waker.deinit();
            self.signal();
            self.delivered.set(testing.io);
            self.closing.waitUncancelable(testing.io);
            for (0..512) |_| self.signal();
            self.closed.waitUncancelable(testing.io);
            self.signal();
        }
    };
    var later = (try adapter.frameWaker()).?;
    defer later.deinit();
    var worker: Worker = .{ .waker = (try adapter.frameWaker()).? };
    const thread = std.Thread.spawn(.{}, Worker.run, .{&worker}) catch |err| {
        worker.waker.deinit();
        return err;
    };
    {
        defer {
            worker.closing.set(testing.io);
            worker.closed.set(testing.io);
            thread.join();
        }
        worker.delivered.waitUncancelable(testing.io);
        try testing.expect(pinned.frames.requested.load(.acquire));
        worker.closing.set(testing.io);
        try testing.expect(w.DestroyWindow(hwnd) != 0);
        // The adapter is deliberately retained. A callback arriving now
        // must not mark the dead surface dirty or touch its registry.
        pinned.frames.requested.store(false, .release);
    }
    try testing.expect(!worker.failed);
    try later.invoke(.{});
    try testing.expect(!pinned.frames.requested.load(.acquire));
    try testing.expect((try adapter.frameWaker()) == null);
}
