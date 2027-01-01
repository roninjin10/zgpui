//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland/client.rs.
//! One UI thread owns the display queue. The client and every open window retain
//! the connection. Window dispatch holds a temporary native handle across callbacks.
const std = @import("std");
const scheduler = @import("../scheduler.zig");
const sys = @import("../linux_platform/unix.zig").system;
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const k = @import("../keystroke.zig");
const clip = @import("../clipboard.zig");
const Style = @import("../style.zig").CursorStyle;
const w = @import("protocol.zig");
const n = @import("native.zig");
const m = @import("model.zig");
const window = @import("window.zig");
const input = @import("input.zig");
const Window = window.WaylandWindow;
const Obj = w.Obj;
const Duration = std.Io.Duration;
const Time = std.Io.Timestamp;
const Clipboard = @import("clipboard.zig").Clipboard;
const Keyboard = @import("keyboard.zig").Keyboard;
const Cursor = @import("cursor.zig").Cursor;

extern fn getenv([*:0]const u8) ?[*:0]const u8;

pub const Poll = struct { fd: i32, events: i16, timeout: ?Duration };
pub const Setting = union(enum) { window_appearance: t.WindowAppearance, button_layout: []const u8, cursor_theme: []const u8, cursor_size: u32, text_rendering_mode: t.TextRenderingMode, text_scale_factor: f32 };
pub const Hooks = struct {
    context: ?*anyopaque = null,
    wakeup: ?*const fn (?*anyopaque) void = null,
    layout_changed: ?*const fn (?*anyopaque) void = null,
    displays_changed: ?*const fn (?*anyopaque) void = null,
    /// Takes ownership of a final window callback. Direct embedders can omit
    /// this hook for synchronous delivery after native teardown.
    defer_close: ?*const fn (?*anyopaque, p.VoidCallback) void = null,
    open: ?*const fn (?*anyopaque, bool, []const u8, n.Environment, ?[]const u8) void = null,
    accessibility_context: ?*anyopaque = null,
    accessibility: ?*const fn (?*anyopaque, t.WindowId, p.A11yCallbacks) anyerror!window.Accessibility = null,
};
pub const Options = struct {
    environment: n.Environment = .{},
    /// Moved on entry, including on failure. LinuxPlatform takes this socket
    /// from the startup environment and prevents inheritance across exec.
    socket: ?i32 = null,
    activation_token: ?[]const u8 = null,
    locale: ?[:0]const u8 = null,
    /// Disable per-user compose files and cursor themes in isolated embedders.
    desktop_files: bool = true,
    appearance: t.WindowAppearance = .light,
    renderer: ?window.RendererFactory = null,
    input_bridge: ?input.InputBridge = null,
    hooks: Hooks = .{},
};
const Globals = struct {
    compositor: ?Obj = null,
    shm: ?Obj = null,
    wm: ?Obj = null,
    seat: ?Obj = null,
    data: ?Obj = null,
    primary: ?Obj = null,
    activation: ?Obj = null,
    shapes: ?Obj = null,
    viewporter: ?Obj = null,
    scales: ?Obj = null,
    decorations: ?Obj = null,
    layers: ?Obj = null,
    blurs: ?Obj = null,
    effects: ?Obj = null,
    inputs: ?Obj = null,
    gestures: ?Obj = null,
    dialogs: ?Obj = null,
    bell: ?Obj = null,
    icons: ?Obj = null,
    exporter: ?Obj = null,
    dmabuf: ?Obj = null,
    fn deinit(self: *Globals) void {
        inline for (@typeInfo(Globals).@"struct".field_names) |name| if (@field(self, name)) |obj| w.wl_proxy_destroy(obj);
    }
};
const Activation = struct {
    proxy: Obj,
    target: ?Obj = null,
    path: ?[]u8 = null,
    reveal: bool = false,
    fn deinit(self: Activation, a: Allocator) void {
        if (self.path) |path| a.free(path);
        w.release(self.proxy, 4);
    }
};
pub const State = struct {
    a: Allocator,
    refs: usize = 1,
    display: Obj,
    registry: ?Obj = null,
    g: Globals = .{},
    environment: n.Environment,
    hooks: Hooks,
    appearance: t.WindowAppearance,
    renderer: ?window.RendererFactory,
    bridge: ?input.InputBridge,
    startup: ?[:0]u8 = null,
    locale: ?[:0]u8 = null,
    desktop_files: bool = true,
    prepared: bool = false,
    polling_transfers: bool = false,
    initialized: bool = false,
    dispatch_error: ?anyerror = null,
    seat_name: ?u32 = null,
    feedback: ?Obj = null,
    gpu_device: ?u64 = null,
    gpu_hint: ?window.CompositorGpuHint = null,
    outputs: std.ArrayList(m.Output) = .empty,
    displays: std.ArrayList(p.PlatformDisplay) = .empty,
    windows: std.ArrayList(*Window) = .empty,
    activations: std.ArrayList(Activation) = .empty,
    key_focus: ?*Window = null,
    mouse_focus: ?*Window = null,
    serials: m.Serials = .{},
    keyboard: Keyboard = .{},
    pointer: input.Pointer = .{},
    cursor: Cursor = .{},
    ime: input.Ime = .{},
    pointer_proxy: ?Obj = null,
    pinch: ?Obj = null,
    shape: ?Obj = null,
    clipboard: Clipboard,
    fn init(a: Allocator, options: Options) !*State {
        const fd = options.socket orelse try n.connect(a, options.environment);
        const flags = sys.fcntl(fd, sys.F.GETFD, @as(c_int, 0));
        if (sys.errno(flags) != .SUCCESS or sys.errno(sys.fcntl(fd, sys.F.SETFD, flags | 1)) != .SUCCESS) {
            n.close(fd);
            return error.InvalidWaylandSocket;
        }
        // libwayland takes ownership of fd on success and failure.
        const display = w.wl_display_connect_to_fd(fd) orelse return error.DisplayConnectionFailed;
        const c = blk: {
            errdefer w.wl_display_disconnect(display);
            const state = try a.create(State);
            errdefer a.destroy(state);
            var env = options.environment;
            env.activation_token = null;
            var owned = try env.clone(a);
            errdefer owned.deinit(a);
            state.* = .{ .a = a, .display = display, .environment = owned, .hooks = options.hooks, .appearance = options.appearance, .renderer = options.renderer, .bridge = options.input_bridge, .clipboard = try Clipboard.init(a) };
            break :blk state;
        };
        errdefer c.release();
        c.desktop_files = options.desktop_files;
        if (options.locale) |locale| {
            c.locale = try n.string(a, locale);
        } else if (options.desktop_files) {
            if (getenv("LC_CTYPE")) |locale| c.locale = try n.string(a, std.mem.span(locale));
        }
        const startup = options.activation_token orelse if (options.environment.activation_token) |v| v.asStr() else "";
        if (startup.len != 0) c.startup = try n.string(a, startup);
        c.registry = try c.create(display, 1, &w.wl_registry_interface, &.{});
        try c.roundtrip();
        if (c.g.compositor == null) return error.MissingCompositor;
        if (c.g.seat == null) return error.MissingSeat;
        if (c.g.shm == null) return error.MissingSharedMemory;
        if (c.g.wm == null) return error.MissingXdgShell;
        try c.devices();
        if (c.g.dmabuf) |manager| c.feedback = try c.create(manager, 2, &w.feedback, &.{});
        try c.roundtrip();
        c.initialized = true;
        return c;
    }
    fn roundtrip(self: *State) !void {
        if (w.wl_display_roundtrip(self.display) < 0) return error.WaylandRoundtripFailed;
        try self.check();
    }
    pub fn retain(self: *State) void {
        self.refs += 1;
    }
    pub fn release(self: *State) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        if (self.prepared) w.wl_display_cancel_read(self.display);
        const a = self.a;
        self.clipboard.deinit(a);
        self.cursor.deinit(a);
        self.keyboard.deinit(a);
        self.ime.deinit(a);
        self.dropPointer();
        for (self.activations.items) |req| req.deinit(a);
        self.activations.deinit(a);
        if (self.startup) |startup| a.free(startup);
        if (self.locale) |locale| a.free(locale);
        self.environment.deinit(a);
        self.windows.deinit(a);
        self.displays.deinit(a);
        for (self.outputs.items) |*out| out.deinit();
        self.outputs.deinit(a);
        w.release(self.feedback, 0);
        self.g.deinit();
        if (self.registry) |registry| w.wl_proxy_destroy(registry);
        _ = w.wl_display_flush(self.display);
        w.wl_display_disconnect(self.display);
        a.destroy(self);
    }
    pub fn report(self: *State, err: anyerror) void {
        if (self.dispatch_error == null) self.dispatch_error = err;
    }
    fn check(self: *State) !void {
        if (self.dispatch_error) |err| {
            self.dispatch_error = null;
            return err;
        }
    }
    pub fn wake(self: *State) void {
        if (self.hooks.wakeup) |cb| cb(self.hooks.context);
    }
    pub fn listen(self: *State, obj: Obj) !void {
        try w.listen(obj, self, onEvent);
    }
    pub fn create(self: *State, parent: Obj, op: u32, iface: *const w.Interface, args: []const w.Arg) !Obj {
        const obj = try w.create(parent, op, iface, args);
        errdefer w.wl_proxy_destroy(obj);
        try self.listen(obj);
        return obj;
    }
    fn onEvent(context: *anyopaque, obj: Obj, op: u32, _: *const w.Message, args: [*]w.Arg) callconv(.c) c_int {
        const self: *State = @ptrCast(@alignCast(context));
        self.event(obj, op, args) catch |err| self.report(err);
        return 0;
    }
    fn event(self: *State, obj: Obj, op: u32, args: [*]w.Arg) !void {
        if (obj == self.registry) {
            if (op == 0) return self.global(args[0].u, args[1].str(), args[2].u);
            return self.remove(args[0].u);
        }
        if (obj == self.g.wm) return w.send(obj, 3, &.{args[0]});
        if (obj == self.g.seat) {
            if (op == 0) try self.capabilities(args[0].u);
            return;
        }
        if (obj == self.keyboard.proxy) return self.keyboard.event(self, op, args);
        if (obj == self.pointer_proxy) return self.pointer.event(self, op, args);
        if (obj == self.pinch) return self.pointer.pinch(self, op, args);
        if (obj == self.ime.proxy) return self.ime.event(self, op, args);
        if (obj == self.feedback) {
            switch (op) {
                0 => {
                    w.release(obj, 0);
                    self.feedback = null;
                },
                1 => n.close(args[0].h),
                2 => {
                    const bytes = args[0].a.bytes();
                    if (bytes.len == 8) self.gpu_device = std.mem.bytesToValue(u64, bytes);
                },
                else => {},
            }
            return;
        }
        if (self.output(obj)) |out| return self.outputEvent(out, op, args);
        for (self.windows.items) |win| if (win.owns(obj)) {
            var guard = win.handle.clone();
            defer guard.deinit();
            return win.event(obj, op, args);
        };
        for (self.activations.items, 0..) |req, i| if (req.proxy == obj) {
            const removed = self.activations.swapRemove(i);
            defer removed.deinit(self.a);
            if (req.path) |path| {
                self.launch(req.reveal, path, args[0].str());
            } else if (self.fromSurface(req.target)) |win| {
                w.send(self.g.activation.?, 2, &.{ args[0], .{ .o = win.surface } });
            }
            return;
        };
        self.clipboard.event(self, obj, op, args) catch |err| switch (err) {
            error.PipeFailed, error.FcntlFailed => std.log.warn("Wayland transfer cancelled ({t})", .{err}),
            else => return err,
        };
    }
    fn global(self: *State, name: u32, interface: []const u8, v: u32) !void {
        if (std.mem.eql(u8, interface, "wl_output")) {
            const version = w.checkedVersion(v, 2, 4) catch |err| {
                if (self.initialized) return;
                return err;
            };
            try self.outputs.ensureUnusedCapacity(self.a, 1);
            const proxy = try w.bind(self.registry.?, name, &w.wl_output_interface, version);
            errdefer w.wl_proxy_destroy(proxy);
            try self.listen(proxy);
            self.outputs.appendAssumeCapacity(.{ .global = name, .proxy = proxy, .id = .init(w.wl_proxy_get_id(proxy)) });
            return;
        }
        inline for (@typeInfo(Globals).@"struct".field_names) |field| {
            const iface = if (comptime std.mem.eql(u8, field, "shm")) &w.wl_shm_interface else if (comptime std.mem.eql(u8, field, "data")) &w.wl_data_device_manager_interface else &@field(w, field);
            if (std.mem.eql(u8, interface, std.mem.span(iface.name))) {
                const slot = &@field(self.g, field);
                const seat = comptime std.mem.eql(u8, field, "seat");
                const compositor = comptime std.mem.eql(u8, field, "compositor");
                const min: u32 = if (seat) 5 else if (compositor or comptime std.mem.eql(u8, field, "data")) 3 else if (comptime std.mem.eql(u8, field, "dmabuf")) 4 else 1;
                const max: u32 = if (comptime std.mem.eql(u8, field, "shm")) 1 else if (comptime std.mem.eql(u8, field, "data")) 3 else @intCast(iface.version);
                if (v < min) {
                    if ((seat or compositor) and !self.initialized) return error.UnsupportedProtocolVersion;
                    return;
                }
                if (slot.* != null) {
                    if (!seat) return;
                    self.dropSeat();
                }
                const obj = try w.bind(self.registry.?, name, iface, @min(v, max));
                slot.* = obj;
                try self.listen(obj);
                if (seat) {
                    self.seat_name = name;
                    if (self.initialized) try self.devices();
                }
                return;
            }
        }
    }
    fn remove(self: *State, name: u32) !void {
        if (self.seat_name == name) {
            self.dropSeat();
            return;
        }
        for (self.outputs.items, 0..) |output_item, i| if (output_item.global == name) {
            var old = self.outputs.orderedRemove(i);
            defer old.deinit();
            if (old.snapshot != null) try self.refreshOutputs(old.proxy, true);
            break;
        };
    }
    fn devices(self: *State) !void {
        const seat = self.g.seat orelse return;
        if (self.g.data) |mgr| self.clipboard.selections[0].device = try self.create(mgr, 1, &w.wl_data_device_interface, &.{.{ .o = seat }});
        if (self.g.primary) |mgr| self.clipboard.selections[1].device = try self.create(mgr, 1, &w.primary_device, &.{.{ .o = seat }});
    }
    fn dropPointer(self: *State) void {
        w.release(self.pinch, 0);
        self.pinch = null;
        w.release(self.shape, 0);
        self.shape = null;
        w.release(self.pointer_proxy, 1);
        self.pointer_proxy = null;
        self.mouse_focus = null;
        self.pointer = .{};
        self.cursor.hidden = false;
    }
    fn dropSeat(self: *State) void {
        self.clipboard.dropDevices(self.a);
        self.keyboard.leave(self);
        self.keyboard.deinit(self.a);
        self.ime.deinit(self.a);
        self.dropPointer();
        self.serials = .{};
        w.release(self.g.seat, 3);
        self.g.seat = null;
        self.seat_name = null;
    }
    fn capabilities(self: *State, mask: u32) !void {
        const seat = self.g.seat.?;
        if (mask & 2 != 0) {
            if (self.keyboard.proxy == null) {
                self.keyboard.proxy = try self.create(seat, 1, &w.keyboard, &.{});
                if (self.g.inputs) |manager| self.ime.proxy = try self.create(manager, 1, &w.input, &.{.{ .o = seat }});
            }
        } else if (self.keyboard.proxy != null) {
            self.keyboard.leave(self);
            self.keyboard.deinit(self.a);
            self.ime.deinit(self.a);
        }
        if (mask & 1 != 0) {
            if (self.pointer_proxy == null) {
                const pointer = try self.create(seat, 0, &w.pointer, &.{});
                self.pointer_proxy = pointer;
                if (self.g.shapes) |mgr| self.shape = try w.create(mgr, 1, &w.shape, &.{.{ .o = pointer }});
                if (self.g.gestures) |mgr| self.pinch = try self.create(mgr, 1, &w.pinch, &.{.{ .o = pointer }});
            }
        } else if (self.pointer_proxy != null) {
            if (self.mouse_focus) |win| win.hover(false);
            self.dropPointer();
        }
    }
    pub fn output(self: *State, proxy: ?Obj) ?*m.Output {
        for (self.outputs.items) |*out| if (out.proxy == proxy) return out;
        return null;
    }
    pub fn outputProxy(self: *State, id: t.DisplayId) ?Obj {
        for (self.outputs.items) |out| if (out.id == id) return out.proxy;
        return null;
    }
    fn outputEvent(self: *State, out: *m.Output, op: u32, args: [*]w.Arg) !void {
        switch (op) {
            0 => {
                out.x = args[0].i;
                out.y = args[1].i;
                out.subpixel = args[4].i;
                out.have_position = true;
            },
            1 => if (args[0].u & 1 != 0) {
                out.width = args[1].i;
                out.height = args[2].i;
                out.interval = m.refreshIntervalFromMillihertz(args[3].i);
            },
            2 => {
                if (!out.have_position or out.width <= 0 or out.height <= 0) return;
                try self.displays.ensureTotalCapacity(self.a, self.outputs.items.len);
                const d = try out.display(self.a, @floatFromInt(out.scale));
                if (out.snapshot) |*prev| prev.deinit();
                out.snapshot = d;
                try self.refreshOutputs(out.proxy, false);
            },
            3 => out.scale = @max(1, args[0].i),
            4 => {
                const name = try @import("../shared_string.zig").SharedString.init(self.a, args[0].str());
                if (out.name) |*old| old.deinit();
                out.name = name;
            },
            else => {},
        }
    }
    fn refreshOutputs(self: *State, proxy: Obj, removed: bool) !void {
        self.displays.clearRetainingCapacity();
        for (self.outputs.items) |out| if (out.snapshot) |d| self.displays.appendAssumeCapacity(d);
        const snapshot = try self.snapshotWindows();
        defer self.releaseSnapshot(snapshot);
        for (snapshot) |h| {
            const win: *Window = @ptrCast(@alignCast(h.impl.context));
            try win.outputChanged(proxy, if (removed) false else null);
            if (removed and win.primary == proxy) {
                win.primary = null;
                win.refreshDisplay();
                _ = win.callbacks.display.invoke(.{});
            } else if (win.primary == null) {
                win.refreshDisplay();
            }
        }
        if (self.initialized) if (self.hooks.displays_changed) |cb| cb(self.hooks.context);
    }
    fn snapshotWindows(self: *State) ![]p.PlatformWindow {
        const list = try self.a.alloc(p.PlatformWindow, self.windows.items.len);
        for (self.windows.items, list) |win, *h| h.* = win.handle.clone();
        return list;
    }
    fn releaseSnapshot(self: *State, items: []p.PlatformWindow) void {
        for (items) |*h| h.deinit();
        self.a.free(items);
    }
    pub fn lookup(self: *State, id: t.WindowId) ?*Window {
        for (self.windows.items) |win| if (win.id == id) return win;
        return null;
    }
    pub fn fromSurface(self: *State, surface: ?Obj) ?*Window {
        for (self.windows.items) |win| if (win.surface == surface) return win;
        return null;
    }
    pub fn forget(self: *State, win: *Window) void {
        if (std.mem.findScalar(*Window, self.windows.items, win)) |i| _ = self.windows.orderedRemove(i);
        if (self.key_focus == win) {
            self.key_focus = null;
            self.keyboard.stop(self.a);
            self.keyboard.clearCompose(self.a);
            self.ime.cancelPreedit(self.a);
        }
        if (self.mouse_focus == win) {
            self.mouse_focus = null;
            self.cursor.hidden = false;
            self.pointer.pressed = null;
        }
        if (self.serials.surface == win.surface) self.serials.surface = null;
        for (self.activations.items) |*req| if (req.target == win.surface) {
            req.target = null;
        };
        self.clipboard.forget(self.a, win.surface);
    }
    pub fn applyCursor(self: *State) void {
        const win = self.mouse_focus orelse return;
        if (self.shape == null and !self.desktop_files) return;
        self.cursor.apply(self.pointer_proxy orelse return, self.shape, self.g.shm.?, self.g.compositor.?, self.serials.get(.mouse_enter), win.outputScale());
    }
    pub fn restoreCursor(self: *State) void {
        if (!self.cursor.hidden) return;
        self.cursor.hidden = false;
        self.applyCursor();
    }
    pub fn consumeToken(self: *State, surface: Obj) void {
        const token = self.startup orelse return;
        self.startup = null;
        defer self.a.free(token);
        if (self.g.activation) |activation| w.send(activation, 2, &.{ .{ .s = token.ptr }, .{ .o = surface } });
    }
    fn addContext(self: *State, token: Obj) bool {
        const surface = self.serials.surface orelse return false;
        const serial = self.serials.selection orelse return false;
        const seat = self.g.seat orelse return false;
        w.send(token, 0, &.{ .{ .u = serial }, .{ .o = seat } });
        w.send(token, 2, &.{.{ .o = surface }});
        return true;
    }
    pub fn requestActivation(self: *State, win: *Window, attention: bool) void {
        const manager = self.g.activation orelse return;
        const app = win.app_id orelse return;
        self.activations.ensureUnusedCapacity(self.a, 1) catch return;
        const token = self.create(manager, 1, &w.token, &.{}) catch return;
        self.activations.appendAssumeCapacity(.{ .proxy = token, .target = win.surface });
        w.send(token, 1, &.{.{ .s = app.ptr }});
        if (attention or !self.addContext(token)) w.send(token, 2, &.{.{ .o = win.surface }});
        w.send(token, 3, &.{});
    }
    fn launch(self: *State, reveal: bool, path: []const u8, token: ?[]const u8) void {
        if (self.hooks.open) |cb| cb(self.hooks.context, reveal, path, self.environment, token);
    }
    fn openExternal(self: *State, reveal: bool, path: []const u8) void {
        const manager = self.g.activation orelse return self.launch(reveal, path, null);
        if (self.serials.surface == null) return self.launch(reveal, path, null);
        self.activations.ensureUnusedCapacity(self.a, 1) catch return self.launch(reveal, path, null);
        const copy = self.a.dupe(u8, path) catch return self.launch(reveal, path, null);
        const token = self.create(manager, 1, &w.token, &.{}) catch {
            self.a.free(copy);
            return self.launch(reveal, path, null);
        };
        self.activations.appendAssumeCapacity(.{ .proxy = token, .path = copy, .reveal = reveal });
        _ = self.addContext(token);
        w.send(token, 3, &.{});
    }
    fn timeout(self: *State, now: Time) ?Duration {
        var deadline: ?Time = if (self.keyboard.held != null) self.keyboard.next else null;
        const transfer_deadline = if (self.polling_transfers) self.clipboard.deadline() else if (self.clipboard.busy()) now.addDuration(.fromMilliseconds(4)) else null;
        if (transfer_deadline) |tick| {
            if (deadline == null or deadline.?.nanoseconds > tick.nanoseconds) deadline = tick;
        }
        for (self.windows.items) |win| {
            if (win.frames.state == .scheduled or win.pending_size != null) return .zero;
            if (win.frames.state == .retry and (deadline == null or win.frames.retry_at.nanoseconds < deadline.?.nanoseconds)) deadline = win.frames.retry_at;
        }
        return .fromNanoseconds(@max(0, (deadline orelse return null).nanoseconds - now.nanoseconds));
    }
    fn prepare(self: *State) !Poll {
        if (self.prepared) return error.ReadAlreadyPrepared;
        try self.check();
        while (w.wl_display_prepare_read(self.display) < 0) {
            if (w.wl_display_dispatch_pending(self.display) < 0) return error.DispatchFailed;
            try self.check();
        }
        self.prepared = true;
        var events: i16 = sys.POLL.IN;
        if (w.wl_display_flush(self.display) < 0) {
            if (std.c.errno(@as(c_int, -1)) != .AGAIN) {
                self.prepared = false;
                w.wl_display_cancel_read(self.display);
                return error.FlushFailed;
            }
            events |= sys.POLL.OUT;
        }
        const fd = w.wl_display_get_fd(self.display);
        const set = self.clipboard.pollFd(fd, events);
        self.polling_transfers = set != null;
        return .{ .fd = set orelse fd, .events = if (set != null) sys.POLL.IN else events, .timeout = self.timeout(n.now()) };
    }
    fn dispatch(self: *State, events: i16) !void {
        if (!self.prepared) return error.ReadNotPrepared;
        self.prepared = false;
        const ready = if (self.polling_transfers) self.clipboard.displayReady(events) else events;
        self.polling_transfers = false;
        if (ready & sys.POLL.IN != 0) {
            if (w.wl_display_read_events(self.display) < 0) return error.ReadEventsFailed;
        } else w.wl_display_cancel_read(self.display);
        if (ready & (sys.POLL.ERR | sys.POLL.NVAL | sys.POLL.HUP) != 0) return error.DisplayDisconnected;
        if (w.wl_display_dispatch_pending(self.display) < 0) return error.DispatchFailed;
        try self.check();
        self.clipboard.pump(self);
        const now = n.now();
        self.keyboard.tick(self, now);
        if (self.timeout(now)) |duration| if (duration.nanoseconds == 0) {
            const list = try self.snapshotWindows();
            defer self.releaseSnapshot(list);
            for (list) |h| {
                const win: *Window = @ptrCast(@alignCast(h.impl.context));
                if (win.pending_size) |size| {
                    win.pending_size = null;
                    win.setSize(size, win.scale);
                }
                if (win.frames.state == .scheduled or (win.frames.state == .retry and win.frames.retry_at.nanoseconds <= now.nanoseconds)) win.frame(now, .local_schedule);
            }
        };
        try self.check();
    }
};

/// Bind to LinuxPlatform's Poll and portal.Event value types without importing
/// the sibling backend. All outputs are borrowed except windows and clipboard reads.
pub fn ClientFor(comptime PollType: type, comptime SettingType: type) type {
    return struct {
        const Self = @This();
        state: *State,
        pub fn init(a: Allocator, opts: Options) !Self {
            return .{ .state = try State.init(a, opts) };
        }
        pub fn deinit(self: *Self) void {
            const c = self.state;
            c.clipboard.workers = null;
            c.hooks = .{};
            if (c.prepared) {
                w.wl_display_cancel_read(c.display);
                c.prepared = false;
            }
            c.release();
            self.* = undefined;
        }
        pub fn hasWindows(self: Self) bool {
            return self.state.windows.items.len != 0;
        }
        pub fn displays(self: Self) []const p.PlatformDisplay {
            return self.state.displays.items;
        }
        pub fn primaryDisplay(_: Self) ?p.PlatformDisplay {
            return null;
        }
        pub fn keyboardLayout(self: Self) k.PlatformKeyboardLayout {
            const name = self.state.keyboard.layoutName();
            return .{ .id = name, .name = name };
        }
        pub fn openWindow(self: Self, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
            return Window.open(self.state, id, params);
        }
        pub fn activeWindow(self: Self) ?t.WindowId {
            return if (self.state.key_focus) |win| win.id else null;
        }
        pub fn windowStack(_: Self) ?[]const t.WindowId {
            return null;
        }
        pub fn compositorName(_: Self) []const u8 {
            return "Wayland";
        }
        pub fn graphicalEnvironment(self: Self) n.Environment {
            return self.state.environment;
        }
        pub fn windowIdentifier(self: Self) ?[]const u8 {
            return if (self.state.key_focus) |win| win.identifier else null;
        }
        pub fn setCursorStyle(self: Self, style: Style) void {
            const c = self.state;
            if (c.cursor.style == style) return;
            if (c.mouse_focus) |win| if (win.blocked()) return;
            c.cursor.style = style;
            c.applyCursor();
        }
        pub fn hideCursorUntilMouseMoves(self: Self) void {
            const c = self.state;
            if (c.mouse_focus != null) c.cursor.hide(c.pointer_proxy orelse return, c.serials.get(.mouse_enter));
        }
        pub fn isCursorVisible(self: Self) bool {
            return !self.state.cursor.hidden;
        }
        pub fn writeClipboard(self: Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            self.state.clipboard.write(self.state, kind, item) catch |err| std.log.warn("Wayland clipboard write failed ({t})", .{err});
        }
        pub fn readClipboard(self: Self, kind: clip.ClipboardKind, prefs: *const clip.ClipboardImagePreferences) ?clip.ClipboardItem {
            return self.state.clipboard.read(self.state, kind, prefs) catch null;
        }
        pub fn readClipboardAsync(self: Self, kind: clip.ClipboardKind, prefs: *const clip.ClipboardImagePreferences) p.ClipboardTask {
            return self.state.clipboard.readAsync(self.state, kind, prefs) catch .ready(.{ .failure = .unavailable });
        }
        pub fn invalidateClipboardReads(self: Self) void {
            self.state.clipboard.invalidate();
        }
        pub fn openUri(self: Self, uri: []const u8) void {
            self.state.openExternal(false, uri);
        }
        pub fn revealPath(self: Self, path: []const u8) void {
            self.state.openExternal(true, path);
        }
        /// Every successful prepare must be paired with dispatch, including
        /// timeouts, interrupted polls and wakes from the foreground executor.
        pub fn prepare(self: Self) !PollType {
            self.state.retain();
            defer self.state.release();
            const value = try self.state.prepare();
            return .{ .fd = value.fd, .events = value.events, .timeout = value.timeout };
        }
        pub fn dispatch(self: Self, events: i16) !void {
            self.state.retain();
            defer self.state.release();
            return self.state.dispatch(events);
        }
        pub fn onSetting(self: Self, event: SettingType) void {
            const c = self.state;
            c.retain();
            defer c.release();
            switch (event) {
                .cursor_size => |size| {
                    c.cursor.size = size;
                    c.applyCursor();
                    return;
                },
                .cursor_theme => |theme| {
                    c.cursor.setTheme(c.a, theme) catch return;
                    c.applyCursor();
                    return;
                },
                .window_appearance => |value| c.appearance = value,
                .text_scale_factor => return,
                else => {},
            }
            const list = c.snapshotWindows() catch return;
            defer c.releaseSnapshot(list);
            for (list) |h| {
                const win: *Window = @ptrCast(@alignCast(h.impl.context));
                switch (event) {
                    .window_appearance => _ = win.callbacks.appearance.invoke(.{}),
                    .button_layout => _ = win.callbacks.buttons.invoke(.{}),
                    .text_rendering_mode => win.redraw(),
                    else => {},
                }
            }
        }
    };
}
pub const WaylandClient = ClientFor(Poll, Setting);
/// The platform retains the factory configuration by reference. Renderer and
/// accessibility contexts must remain valid for all windows created from it.
pub const Config = struct {
    renderer: window.RendererFactory,
    input_bridge: input.InputBridge,
    locale: ?[:0]const u8 = null,
    desktop_services: bool = true,
    desktop_files: bool = true,
    accessibility_context: ?*anyopaque = null,
    accessibility: ?*const fn (?*anyopaque, t.WindowId, p.A11yCallbacks) anyerror!window.Accessibility = null,
};
/// After the platform switches to headless, this task must remain independent
/// of the Wayland connection and every native handle it used to own.
const CloseTask = struct {
    pub const Output = void;
    callback: p.VoidCallback,

    pub fn poll(self: *CloseTask, _: scheduler.Waker) scheduler.Poll(void) {
        self.callback.invoke(.{});
        return .{ .ready = {} };
    }
    pub fn deinit(self: *CloseTask) void {
        self.callback.deinit();
    }
};
/// The configuration is borrowed through attach. LinuxCommon remains owned by
/// LinuxPlatform and outlives the registered display connection.
pub fn factory(comptime linux: type, config: *const Config) linux.Factory {
    const Impl = struct {
        fn common(ctx: ?*anyopaque) *linux.LinuxCommon {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn wakeup(ctx: ?*anyopaque) void {
            common(ctx).signal.wakeup();
        }
        fn layout(ctx: ?*anyopaque) void {
            _ = common(ctx).callbacks.keyboard_layout_change.invoke(.{});
        }
        fn displays(ctx: ?*anyopaque) void {
            _ = common(ctx).callbacks.displays_changed.invoke(.{});
        }
        fn deferClose(ctx: ?*anyopaque, callback: p.VoidCallback) void {
            var task = common(ctx).foreground_executor.spawn(CloseTask{ .callback = callback }) catch return callback.invokeOnce(.{});
            task.detach();
        }
        fn open(ctx: ?*anyopaque, reveal: bool, path: []const u8, env: n.Environment, token: ?[]const u8) void {
            linux.services.open(common(ctx), if (reveal) .reveal else .uri, path, env, token) catch |err| std.log.warn("Wayland open failed ({t})", .{err});
        }
        fn attach(ctx: ?*anyopaque, request: linux.Attach) !linux.Client {
            const options: *const Config = @ptrCast(@alignCast(ctx.?));
            var client = try ClientFor(linux.Poll, linux.portal.Event).init(request.allocator, .{
                .environment = request.environment,
                .socket = request.takeSocket(),
                .activation_token = request.activation_token,
                .appearance = request.common.appearance,
                .locale = options.locale,
                .desktop_files = options.desktop_files,
                .renderer = options.renderer,
                .input_bridge = options.input_bridge,
                .hooks = .{
                    .context = request.common,
                    .wakeup = wakeup,
                    .layout_changed = layout,
                    .displays_changed = displays,
                    .defer_close = deferClose,
                    .open = if (options.desktop_services) open else null,
                    .accessibility_context = options.accessibility_context,
                    .accessibility = options.accessibility,
                },
            });
            errdefer client.deinit();
            client.state.clipboard.workers = .{ .io = request.io, .foreground = request.common.foreground_executor };
            if (client.state.gpu_device) |dev| {
                if (linux.compositorGpuHintFromDevT(request.io, dev)) |gpu| {
                    client.state.gpu_hint = .{ .vendor_id = gpu.vendor_id, .device_id = gpu.device_id };
                }
            }
            return linux.Client.initOwned(request.allocator, client);
        }
    };
    return .{ .context = @ptrCast(@constCast(config)), .attach = Impl.attach };
}
