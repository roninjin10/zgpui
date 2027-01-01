//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/client.rs.
//! The main loop owns Xlib's event queue. The associated XCB connection
//! issues checked requests and is borrowed by the renderer and xkbcommon.
const std = @import("std");
const n = @import("native.zig");
const p = @import("../platform.zig");
const t = p.types;
const k = @import("../keystroke.zig");
const Cursor = @import("../style.zig").CursorStyle;
const clip = @import("../clipboard.zig");
const clipboard = @import("clipboard.zig");
const displays_api = @import("display.zig");
const win = @import("window.zig");
const Window = win.Window;
const ime = @import("xim_handler.zig");
const kb = @import("keyboard.zig");
const event = @import("event.zig");
const Allocator = std.mem.Allocator;
const Cache = @import("cursor.zig").Cache;

/// The renderer, accessibility transport and error callback borrow their
/// contexts until the last window is released. The application sets the
/// process locale before opening a display when using a locale-based XIM.
pub const Options = struct {
    renderer: win.RendererFactory,
    input: ime.InputBridge,
    accessibility: ?win.Accessibility = null,
    appearance: t.WindowAppearance = .light,
    enable_xim: bool = true,
    context: ?*anyopaque = null,
    on_error: ?*const fn (?*anyopaque, anyerror) void = null,
    layout_changed: ?*const fn (?*anyopaque) void = null,
};
pub const Poll = struct { fd: i32, events: i16 = 1, timeout: ?std.Io.Duration = null };
const Setting = union(enum) { window_appearance: t.WindowAppearance, button_layout, text_rendering_mode };
const Drag = struct { source: u32 = 0, window: u32 = 0, target: u32 = 0, position: p.Point = .{}, retrieved: bool = false, requested: bool = false };
const Devices = std.AutoHashMapUnmanaged(i32, event.Pointer);
const DriReply = extern struct { kind: u8, nfd: u8, sequence: u16, length: u32, pad: [24]u8 };
extern fn xcb_dri3_open(*n.Connection, u32, u32) n.Cookie;
extern fn xcb_dri3_open_reply(*n.Connection, n.Cookie, ?*?*anyopaque) ?*DriReply;
extern fn xcb_dri3_open_reply_fds(*n.Connection, *DriReply) [*]c_int;
extern fn close(c_int) c_int;
fn gpuHint(d: *n.Display, c: *n.Connection, root: u32) ?i32 {
    var op: c_int = 0;
    var base: c_int = 0;
    var err: c_int = 0;
    if (n.XQueryExtension(d, "DRI3", &op, &base, &err) == 0) return null;
    const reply = xcb_dri3_open_reply(c, xcb_dri3_open(c, root, 0), null) orelse return null;
    defer n.free(reply);
    if (reply.nfd == 0) return null;
    const fds = xcb_dri3_open_reply_fds(c, reply);
    for (fds[1..reply.nfd]) |fd| _ = close(fd);
    return fds[0];
}

pub const State = struct {
    a: Allocator,
    refs: usize = 1,
    options: Options,
    d: *n.Display,
    c: *n.Connection,
    name: [:0]u8,
    environment: ?t.GraphicalEnvironmentFor(.linux) = null,
    atoms: n.Atoms,
    primary: usize,
    screens: []displays_api.X11Display,
    monitors: []p.PlatformDisplay,
    keyboard: kb.Keyboard,
    im: ?*ime.IM,
    clipboard: *clipboard.Clipboard,
    async_handover: bool = false,
    xi_opcode: c_int,
    gestures: bool,
    shape: bool,
    bgr: bool,
    scale: f32,
    gpu_fd: ?i32 = null,
    windows: std.AutoHashMapUnmanaged(u32, *Window) = .empty,
    pointers: Devices = .empty,
    stack: std.ArrayList(t.WindowId) = .empty,
    identifier: [32]u8 = undefined,
    modifiers: k.Modifiers = .{},
    capslock: k.Capslock = .{},
    last_mods: k.Modifiers = .{},
    last_lock: bool = false,
    focused: ?u32 = null,
    hovered: ?u32 = null,
    cursors: Cache = .{},
    clicks: event.Clicks = .{},
    pinch: f64 = 1,
    drag: Drag = .{},
    pumping: bool = false,
    layout_slot: p.Slot(p.VoidCallback) = .{},

    fn init(a: Allocator, io: std.Io, name: []const u8, options: Options) !*State {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null or !std.unicode.utf8ValidateSlice(name)) return error.InvalidDisplayName;
        const self = try a.create(State);
        errdefer a.destroy(self);
        const owned = try a.dupeSentinel(u8, name, 0);
        errdefer a.free(owned);
        const d = n.XOpenDisplay(owned.ptr) orelse return error.ConnectFailed;
        errdefer _ = n.XCloseDisplay(d);
        const c = n.XGetXCBConnection(d) orelse return error.XcbUnavailable;
        var op: c_int = 0;
        var base: c_int = 0;
        var err: c_int = 0;
        if (n.XQueryExtension(d, "XInputExtension", &op, &base, &err) == 0) return error.XInputRequired;
        var major: c_int = 2;
        var minor: c_int = 4;
        if (n.XIQueryVersion(d, &major, &minor) != 0 or major < 2) return error.XInputRequired;
        const gestures = major > 2 or minor >= 4;
        if (n.XSyncInitialize(d, &major, &minor) == 0) return error.SyncRequired;
        const shape = n.XShapeQueryExtension(d, &base, &err) != 0;
        const atoms = try n.Atoms.init(c);
        var keyboard = try kb.Keyboard.init(d, c);
        errdefer keyboard.deinit();
        const primary = n.XDefaultScreen(d);
        const count = n.XScreenCount(d);
        if (count <= 0 or primary < 0 or primary >= count) return error.InvalidDisplay;
        const scale = try displays_api.scaleFactor(d, primary);
        const screens = try a.alloc(displays_api.X11Display, @intCast(count));
        errdefer a.free(screens);
        const monitors = try a.alloc(p.PlatformDisplay, screens.len);
        errdefer a.free(monitors);
        for (screens, monitors, 0..) |*screen, *display, i| {
            screen.* = .init(d, c, &atoms, @intCast(i), scale);
            display.* = .init(screen);
        }
        const root = screens[@intCast(primary)].root;
        const service = try clipboard.Clipboard.init(a, io, owned, root, atoms);
        self.* = .{
            .a = a,
            .d = d,
            .c = c,
            .name = owned,
            .atoms = atoms,
            .options = options,
            .primary = @intCast(primary),
            .screens = screens,
            .monitors = monitors,
            .scale = scale,
            .keyboard = keyboard,
            .im = null,
            .clipboard = service,
            .xi_opcode = op,
            .gestures = gestures,
            .shape = shape,
            .bgr = std.ascii.eqlIgnoreCase(displays_api.resource(d, "Xft.rgba") orelse "", "bgr"),
            .gpu_fd = gpuHint(d, c, root),
        };
        if (options.enable_xim) ime.XimHandler.open(d, &self.im);
        self.devices() catch |failure| self.report(failure);
        _ = n.XFlush(d);
        return self;
    }
    pub fn report(self: *State, err: anyerror) void {
        if (self.options.on_error) |cb| cb(self.options.context, err) else std.log.warn("X11 {s}", .{@errorName(err)});
    }
    pub fn retain(self: *State) void {
        self.refs += 1;
    }
    pub fn release(self: *State) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        std.debug.assert(self.windows.count() == 0);
        self.closeGpuHint();
        self.layout_slot.deinit();
        self.windows.deinit(self.a);
        self.pointers.deinit(self.a);
        self.stack.deinit(self.a);
        self.cursors.deinit(self.d);
        if (self.im) |im| ime.XimHandler.close(im);
        self.keyboard.deinit();
        if (self.async_handover) self.clipboard.startHandover() else self.clipboard.deinit();
        _ = n.XCloseDisplay(self.d);
        if (self.environment) |*env| env.deinit(self.a);
        self.a.free(self.name);
        self.a.free(self.monitors);
        self.a.free(self.screens);
        self.a.destroy(self);
    }
    pub fn closeGpuHint(self: *State) void {
        if (self.gpu_fd) |fd| _ = close(fd);
        self.gpu_fd = null;
    }
    pub fn remove(self: *State, id: u32) void {
        _ = self.windows.remove(id);
        if (self.focused == id) self.focused = null;
        if (self.hovered == id) self.hovered = null;
        if (self.cursors.hidden == id) self.cursors.hidden = null;
        if (self.drag.window == id) self.drag = .{};
    }
    fn devices(self: *State) !void {
        var count: c_int = 0;
        const all = n.XIQueryDevice(self.d, 0, &count) orelse return error.QueryDevicesFailed;
        defer n.XIFreeDeviceInfo(all);
        var next: Devices = .empty;
        errdefer next.deinit(self.a);
        for (all[0..@intCast(count)]) |device| {
            if (device.use != 3) continue;
            const old = self.pointers.get(device.id) orelse event.Pointer{};
            var pointer: event.Pointer = .{};
            for (device.classes[0..@intCast(device.nclasses)]) |class| {
                if (class.kind != 3) continue;
                const axis: *const n.XiScroll = @ptrCast(@alignCast(class));
                if (axis.number < 0 or axis.increment == 0) continue;
                const horizontal = axis.axis == 2;
                const previous = if (horizontal) old.horizontal else old.vertical;
                const dest = if (horizontal) &pointer.horizontal else &pointer.vertical;
                dest.* = .{ .number = @intCast(axis.number), .increment = axis.increment, .previous = previous.previous };
            }
            if (pointer.horizontal.number != null or pointer.vertical.number != null) try next.put(self.a, device.id, pointer);
        }
        self.pointers.deinit(self.a);
        self.pointers = next;
    }
    fn resetScroll(self: *State) void {
        var iter = self.pointers.valueIterator();
        while (iter.next()) |ptr| ptr.reset();
    }
    fn restoreCursor(self: *State) void {
        const id = self.cursors.hidden orelse return;
        self.cursors.hidden = null;
        const w = self.windows.get(id) orelse return;
        self.cursors.show(self.d, id, w.cursor);
    }
    fn pin(self: *State, id: n.Xid) ?*Window {
        const w = self.windows.get(@truncate(id)) orelse return null;
        w.retain();
        return w;
    }
    fn updateMods(self: *State, mask: c_int) k.Modifiers {
        self.modifiers = event.modifiersFromState(@bitCast(mask));
        return self.modifiers;
    }
    fn xi(self: *State, cookie: *n.Generic) !void {
        if (cookie.extension != self.xi_opcode or n.XGetEventData(self.d, cookie) == 0) return;
        defer n.XFreeEventData(self.d, cookie);
        const ptr = cookie.data orelse return;
        switch (cookie.event_type) {
            1 => {
                const e: *n.XiChanged = @ptrCast(@alignCast(ptr));
                if (self.pointers.getPtr(e.source)) |pointer| pointer.reset();
            },
            11 => {
                const e: *n.XiHierarchy = @ptrCast(@alignCast(ptr));
                for (e.info[0..@intCast(e.count)]) |info| if (info.use == 3) {
                    _ = self.pointers.remove(info.device);
                };
                try self.devices();
            },
            7, 8 => {
                const e: *n.XiCrossing = @ptrCast(@alignCast(ptr));
                if (e.mode != 0) return;
                const w = self.pin(e.head.window) orelse return;
                defer w.release();
                const entered = cookie.event_type == 7;
                if (entered) {
                    self.hovered = w.id;
                    self.restoreCursor();
                } else {
                    self.resetScroll();
                    self.hovered = null;
                    w.dispatch(.{ .mouse_exited = .{ .position = event.positionAt(e.head.x, e.head.y, self.scale), .pressed_button = event.pressedButtonFromMask(e.buttons.first()), .modifiers = self.updateMods(e.mods.effective) } });
                }
                w.hovered = entered;
                _ = w.callbacks.hover.invoke(.{entered});
            },
            27...29 => {
                if (!self.gestures) return;
                const e: *n.XiPinch = @ptrCast(@alignCast(ptr));
                const w = self.pin(e.head.window) orelse return;
                defer w.release();
                const update = cookie.event_type == 28;
                const delta = if (update) e.scale - self.pinch else 0;
                self.pinch = if (update) e.scale else 1;
                w.dispatch(.{ .pinch = .{ .phase = switch (cookie.event_type) {
                    27 => .started,
                    28 => .moved,
                    else => .ended,
                }, .position = event.positionAt(e.head.x, e.head.y, self.scale), .modifiers = self.updateMods(e.mods.effective), .delta = @floatCast(delta) } });
            },
            4...6 => {
                const e: *n.XiEvent = @ptrCast(@alignCast(ptr));
                const w = self.pin(e.head.window) orelse return;
                defer w.release();
                const pos = event.positionAt(e.head.x, e.head.y, self.scale);
                const mods = self.updateMods(e.mods.effective);
                if (cookie.event_type == 6) {
                    self.restoreCursor();
                    if (w.blocked() and w.cursor != .arrow) {
                        w.cursor = .arrow;
                        self.cursors.show(self.d, w.id, .arrow);
                    }
                    if (e.valuators.first() & 3 != 0) w.dispatch(.{ .mouse_move = .{ .position = pos, .pressed_button = event.pressedButtonFromMask(e.buttons.first()), .modifiers = mods } });
                    const device = self.pointers.getPtr(e.head.source) orelse return;
                    const mask = e.valuators.slice();
                    var len: usize = 0;
                    for (mask) |bits| len += @popCount(bits);
                    const values = e.values orelse return;
                    if (device.update(mask, values[0..len])) |delta| w.dispatch(event.scroll(pos, delta, mods));
                    return;
                }
                const down = cookie.event_type == 4;
                if (down) {
                    if (w.xim.composing) {
                        w.xim.keepOnPress(@truncate(e.head.time));
                        w.xim.reset();
                        w.edit(.unmark);
                    } else if (self.keyboard.pending) |text| {
                        self.keyboard.reset();
                        w.edit(.{ .commit_on_pointer = text });
                    }
                }
                switch (event.buttonOrScrollFromEventDetail(@bitCast(e.head.detail)) orelse return) {
                    .button => |button| {
                        if (down) {
                            const count = self.clicks.press(@truncate(e.head.time), pos, button);
                            w.dispatch(.{ .mouse_down = .{ .button = button, .position = pos, .click_count = count, .modifiers = mods } });
                        } else w.dispatch(.{ .mouse_up = .{ .button = button, .position = pos, .click_count = self.clicks.count, .modifiers = mods } });
                    },
                    .scroll => |delta| if (down and e.flags & (1 << 16) == 0) w.dispatch(event.scroll(pos, delta, mods)),
                }
            },
            else => {},
        }
    }
    fn dragMessage(self: *State, w: *Window, atom: u32, data: [5]u32) !void {
        const a = &self.atoms;
        const source = data[0];
        if (atom == a.XdndEnter) {
            self.drag = .{ .source = source, .window = w.id };
            const text = [_]u32{ a.@"text/plain;charset=utf-8", a.@"text/plain", a.UTF8_STRING, a.TEXT, 31 };
            if (data[1] & 1 != 0) {
                const prop = n.property(self.c, source, a.XdndTypeList, 4, false) orelse return;
                defer n.free(prop);
                self.drag.target = event.preferredAtom(prop.words(), a.@"text/uri-list", &text);
            } else self.drag.target = event.preferredAtom(data[2..], a.@"text/uri-list", &text);
            return;
        }
        if (source != self.drag.source or w.id != self.drag.window) return;
        if (atom == a.XdndLeave) {
            w.dispatch(.{ .file_drop = .{ .pending = .{ .position = self.drag.position } } });
            w.dispatch(.{ .file_drop = .exited });
            self.drag = .{};
        } else if (atom == a.XdndPosition) {
            const rx: i16 = @bitCast(@as(u16, @truncate(data[2] >> 16)));
            const ry: i16 = @bitCast(@as(u16, @truncate(data[2])));
            if (n.translate(self.c, w.screen.root, w.id, rx, ry)) |point|
                self.drag.position = event.positionAt(@floatFromInt(point[0]), @floatFromInt(point[1]), self.scale);
            if (!self.drag.retrieved and !self.drag.requested and self.drag.target != 0) {
                _ = n.xcb_convert_selection(self.c, w.id, a.XdndSelection, self.drag.target, a.XDND_DATA, data[3]);
                self.drag.requested = true;
            }
            try n.message(self.c, source, source, 0, a.XdndStatus, .{ w.id, @intFromBool(self.drag.target != 0), 0, 0, data[4] });
            w.dispatch(.{ .file_drop = .{ .pending = .{ .position = self.drag.position } } });
        } else if (atom == a.XdndDrop) {
            try n.message(self.c, source, source, 0, a.XdndFinished, .{ w.id, @intFromBool(self.drag.target != 0), a.XdndActionCopy, 0, 0 });
            w.dispatch(.{ .file_drop = .{ .submit = .{ .position = self.drag.position } } });
            self.drag = .{};
        }
    }
    fn dropData(self: *State, w: *Window, e: *const n.Event) !void {
        if (e.selection.selection != self.atoms.XdndSelection or self.drag.window != w.id or e.selection.target != self.drag.target) return;
        self.drag.requested = false;
        if (e.selection.property != self.atoms.XDND_DATA) return;
        const prop = n.property(self.c, w.id, self.atoms.XDND_DATA, 0, true) orelse return;
        defer n.free(prop);
        const bytes = prop.bytes();
        if (prop.format != 8 or !std.unicode.utf8ValidateSlice(bytes)) return;
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(self.a);
        var start: usize = 0;
        while (start < bytes.len) {
            const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
            const line = bytes[start..if (end > start and bytes[end - 1] == '\r') end - 1 else end];
            if (event.filePath(line)) |path| try paths.append(self.a, path);
            start = end + 1;
        }
        self.drag.retrieved = true;
        w.dispatch(.{ .file_drop = .{ .entered = .{ .position = self.drag.position, .paths = .init(paths.items) } } });
    }

    fn layoutChanged(self: *State) void {
        _ = self.layout_slot.invoke(.{});
        if (self.options.layout_changed) |cb| cb(self.options.context);
    }
    fn xkbEvent(self: *State, e: *const n.Event) void {
        if (e.xkb.event_type != 2) return;
        const before = self.keyboard.layout();
        const mask = self.keyboard.sync(e);
        const changed = !std.mem.eql(u8, before, self.keyboard.layout());
        self.modifiers = event.modifiersFromState(mask);
        self.capslock.on = mask & 2 != 0;
        if (!self.modifiers.eql(self.last_mods) or self.capslock.on != self.last_lock) {
            if (self.pin(self.focused orelse 0)) |w| {
                defer w.release();
                self.last_mods = self.modifiers;
                self.last_lock = self.capslock.on;
                w.dispatch(.{ .modifiers_changed = .{ .modifiers = self.modifiers, .capslock = self.capslock } });
            }
        }
        if (changed) self.layoutChanged();
    }
    fn deliverPreedit(self: *State) void {
        const w = self.pin(self.focused orelse return) orelse return;
        defer w.release();
        if (w.xim.failure) |err| {
            w.xim.failure = null;
            self.report(err);
        }
        if (!w.xim.preedit.changed) return;
        w.xim.preedit.changed = false;
        w.edit(ime.Edit.preedit(w.xim.preedit.bytes.items));
        if (w.attached) w.updateSpot();
    }
    fn handle(self: *State, e: *n.Event) !void {
        if (e.kind == 35) return self.xi(&e.generic);
        if (e.kind == self.keyboard.event_base) return self.xkbEvent(e);
        if (self.im != null) {
            const filtered = ime.XFilterEvent(e, 0) != 0;
            self.deliverPreedit();
            if (filtered) return;
        }
        const id = switch (e.kind) {
            17, 18, 19, 22 => e.structure.window,
            31 => e.selection.requestor,
            2, 3, 9, 10, 12, 15, 28, 33 => e.any.window,
            else => return,
        };
        const w = self.pin(id) orelse return;
        defer w.release();
        switch (e.kind) {
            2, 3 => {
                w.xim.keyReturned(@truncate(e.key.time));
                const down = e.kind == 2;
                if (down) {
                    const commit = try w.xim.lookup(&e.key);
                    defer if (commit) |text| self.a.free(text);
                    self.deliverPreedit();
                    if (commit) |text| {
                        if (w.xim.duplicateCommit(text)) return;
                        w.edit(.{ .insert = text });
                        return;
                    }
                }
                self.modifiers = event.modifiersFromState(e.key.state);
                var buf: kb.Buffer = .{};
                const key = self.keyboard.key(&buf, e.key.code, e.key.state, down, w) orelse return;
                if (down) w.dispatch(.{ .key_down = .{ .keystroke = key } }) else w.dispatch(.{ .key_up = .{ .keystroke = key } });
            },
            9, 10 => {
                const active = e.kind == 9;
                if (active) {
                    self.focused = w.id;
                    w.xim.focus(true);
                    w.updateSpot();
                } else {
                    if (self.focused == w.id) self.focused = null;
                    self.resetScroll();
                    self.keyboard.reset();
                    self.restoreCursor();
                    w.xim.focus(false);
                    w.xim.reset();
                    w.edit(.delete_marked);
                }
                _ = w.callbacks.active.invoke(.{active});
                if (w.accessibility) {
                    const bridge = self.options.accessibility.?;
                    bridge.focus(bridge.context, w.id, active);
                }
            },
            12 => w.exposed = true,
            15 => {
                w.obscured = e.visibility.state == 2;
                w.updateVisibility();
            },
            17 => {
                w.destroyed = true;
                w.mapped = false;
                w.updateVisibility();
                w.close();
            },
            18, 19 => {
                w.mapped = e.kind == 19;
                w.updateVisibility();
            },
            22 => try w.configure(e),
            28 => w.property(@truncate(e.property.atom)),
            31 => try self.dropData(w, e),
            33 => {
                if (e.message.format != 32) return;
                var data: [5]u32 = undefined;
                for (&data, e.message.data) |*word, v| word.* = @truncate(@as(c_ulong, @bitCast(v)));
                if (e.message.atom == self.atoms.WM_PROTOCOLS) {
                    if (data[0] == self.atoms.WM_DELETE_WINDOW) {
                        if (w.callbacks.should_close.invoke(.{}) orelse true) w.close();
                    } else if (data[0] == self.atoms._NET_WM_SYNC_REQUEST)
                        w.pending_sync = .{ .lo = data[2], .hi = @bitCast(data[3]) };
                } else try self.dragMessage(w, @truncate(e.message.atom), data);
            },
            else => {},
        }
    }
    fn reload(self: *State) void {
        const old = self.a.dupe(u8, self.keyboard.layout()) catch |err| return self.report(err);
        defer self.a.free(old);
        self.keyboard.reload(self.c) catch |err| return self.report(err);
        if (!std.mem.eql(u8, old, self.keyboard.layout())) self.layoutChanged();
    }
    fn ids(self: *State) ![]u32 {
        const copy = try self.a.alloc(u32, self.windows.count());
        var it = self.windows.keyIterator();
        for (copy) |*id| id.* = it.next().?.*;
        return copy;
    }
    fn frames(self: *State) !void {
        const now = n.now();
        var it = self.windows.valueIterator();
        const due = while (it.next()) |w| {
            if (w.*.exposed or (w.*.next_frame orelse std.math.maxInt(i64)) <= now) break true;
        } else false;
        if (!due) return;
        const list = try self.ids();
        defer self.a.free(list);
        for (list) |id| {
            const w = self.pin(id) orelse continue;
            defer w.release();
            const expose = w.exposed;
            w.exposed = false;
            const scheduled = w.next_frame orelse std.math.maxInt(i64);
            if (scheduled <= now) {
                const period: i64 = @intCast(w.screen.interval.toNanoseconds());
                w.next_frame = nextDeadline(scheduled, now, period);
            }
            if (expose or scheduled <= now) w.refresh(if (expose) now else scheduled, expose);
        }
    }
    fn pump(self: *State) !void {
        if (self.pumping) return;
        self.retain();
        defer self.release();
        self.pumping = true;
        defer self.pumping = false;
        var remap = false;
        while (n.XPending(self.d) > 0) {
            var e: n.Event = undefined;
            _ = n.XNextEvent(self.d, &e);
            if (e.kind == self.keyboard.event_base and (e.xkb.event_type == 0 or e.xkb.event_type == 1)) {
                remap = true;
                continue;
            }
            if (remap and (e.kind == 2 or e.kind == 3)) {
                self.reload();
                remap = false;
            }
            if (e.kind == 3 and n.XPending(self.d) > 0) {
                var next: n.Event = undefined;
                _ = n.XPeekEvent(self.d, &next);
                if (next.kind == 2 and kb.isRepeat(e.key, next.key)) continue;
            }
            self.handle(&e) catch |err| self.report(err);
        }
        if (remap) self.reload();
        try self.frames();
        _ = n.XFlush(self.d);
        if (n.xcb_connection_has_error(self.c) != 0) return error.Disconnected;
    }
};
fn nextDeadline(scheduled: i64, now: i64, period: i64) i64 {
    if (scheduled > now) return scheduled;
    return now + period - @mod(now - scheduled, period);
}

pub const X11Client = ClientFor(null);
/// Linux supplies its concrete poll and portal types. Standalone users can
/// dispatch the same client via prepare/dispatch and afterRunnable.
pub fn ClientFor(comptime linux: ?type) type {
    return struct {
        const Self = @This();
        const PollResult = if (linux) |l| l.Poll else Poll;
        const SettingEvent = if (linux) |l| l.portal.Event else Setting;
        state: *State,
        /// Open the supplied display. This client never implicitly connects
        /// to a different display when the name is invalid or unavailable.
        pub fn init(a: Allocator, io: std.Io, display: []const u8, options: Options) !Self {
            return .{ .state = try State.init(a, io, display, options) };
        }
        pub fn deinit(self: *Self) void {
            // A retained window can outlast LinuxPlatform's handover drain.
            // In that case join at final release instead of queuing too late.
            if (self.state.refs > 1) self.state.async_handover = false;
            self.state.layout_slot.deinit();
            self.state.release();
            self.* = undefined;
        }
        pub fn hasWindows(self: Self) bool {
            return self.state.windows.count() != 0;
        }
        pub fn compositorName(_: Self) []const u8 {
            return "X11";
        }
        /// Borrowed, and deliberately excludes the one-shot activation token.
        pub fn graphicalEnvironment(self: Self) t.GraphicalEnvironmentFor(.linux) {
            return self.state.environment orelse .{ .x11_display = self.state.name };
        }
        pub fn displays(self: Self) []const p.PlatformDisplay {
            return self.state.monitors;
        }
        pub fn primaryDisplay(self: Self) ?p.PlatformDisplay {
            return self.state.monitors[self.state.primary];
        }
        pub fn keyboardLayout(self: Self) k.PlatformKeyboardLayout {
            const name = self.state.keyboard.layout();
            return .{ .id = name, .name = name };
        }
        pub fn onKeyboardLayoutChange(self: Self, cb: p.VoidCallback) void {
            self.state.layout_slot.replace(cb);
        }
        /// Returns an unmapped owner. Install callbacks before mapWindow.
        pub fn openWindow(self: Self, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
            return Window.create(self.state, id, params);
        }
        pub fn activeWindow(self: Self) ?t.WindowId {
            return (self.state.windows.get(self.state.focused orelse return null) orelse return null).handle;
        }
        pub fn windowIdentifier(self: Self) ?[]const u8 {
            const id = self.state.focused orelse return null;
            return std.fmt.bufPrint(&self.state.identifier, "x11:{x}", .{id}) catch null;
        }
        pub fn windowStack(self: Self) ?[]const t.WindowId {
            const s = self.state;
            const prop = n.property(s.c, s.screens[s.primary].root, s.atoms._NET_CLIENT_LIST_STACKING, 33, false) orelse return null;
            defer n.free(prop);
            s.stack.clearRetainingCapacity();
            const words = prop.words();
            var i = words.len;
            while (i != 0) {
                i -= 1;
                const w = s.windows.get(words[i]) orelse continue;
                s.stack.append(s.a, w.handle) catch return null;
            }
            return s.stack.items;
        }
        pub fn setCursorStyle(self: Self, style: Cursor) void {
            const s = self.state;
            const w = s.windows.get(s.hovered orelse return) orelse return;
            if (w.cursor == style or w.blocked()) return;
            w.cursor = style;
            if (s.cursors.hidden != w.id) s.cursors.show(s.d, w.id, style);
        }
        pub fn hideCursorUntilMouseMoves(self: Self) void {
            self.state.cursors.hide(self.state.d, self.state.hovered orelse return);
        }
        pub fn isCursorVisible(self: Self) bool {
            return self.state.cursors.hidden == null;
        }
        pub fn writeClipboard(self: Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            self.state.clipboard.set(kind, item, .none) catch |err| self.state.report(err);
        }
        pub fn readClipboard(self: Self, kind: clip.ClipboardKind, prefs: *const clip.ClipboardImagePreferences) ?clip.ClipboardItem {
            return self.state.clipboard.getAny(kind, prefs) catch |err| {
                self.state.report(err);
                return null;
            };
        }
        pub fn prepare(self: Self) !PollResult {
            const s = self.state;
            if (n.xcb_connection_has_error(s.c) != 0) return error.Disconnected;
            var poll: PollResult = .{ .fd = n.XConnectionNumber(s.d) };
            if (n.XPending(s.d) != 0) {
                poll.timeout = .zero;
                return poll;
            }
            var iter = s.windows.valueIterator();
            var deadline: ?i64 = null;
            while (iter.next()) |w| {
                if (w.*.exposed) {
                    poll.timeout = .zero;
                    return poll;
                }
                const next = w.*.next_frame orelse continue;
                deadline = @min(deadline orelse next, next);
            }
            if (deadline) |at| poll.timeout = .fromNanoseconds(@max(0, at - n.now()));
            return poll;
        }
        pub fn dispatch(self: Self, revents: i16) !void {
            if (revents & 0x38 != 0) return error.Disconnected;
            try self.state.pump();
        }
        pub fn afterRunnable(self: Self) void {
            self.state.retain();
            defer self.state.release();
            self.state.pump() catch |err| self.state.report(err);
        }
        pub fn onSetting(self: Self, setting: SettingEvent) void {
            const s = self.state;
            s.retain();
            defer s.release();
            if (setting == .window_appearance) s.options.appearance = setting.window_appearance;
            const list = s.ids() catch |err| return s.report(err);
            defer s.a.free(list);
            for (list) |id| {
                const w = s.pin(id) orelse continue;
                defer w.release();
                if (setting == .window_appearance) {
                    w.appearance = s.options.appearance;
                    _ = w.callbacks.appearance.invoke(.{});
                } else if (setting == .button_layout) {
                    _ = w.callbacks.buttons.invoke(.{});
                } else if (setting == .text_rendering_mode) w.redraw = true;
            }
        }
    };
}

/// Supply the public linux_platform module and stable borrowed options.
/// The Linux platform owns event-loop registration and desktop URI services.
pub fn factory(comptime linux: type, options: *const Options) linux.Factory {
    const Adapter = struct {
        fn attach(raw: ?*anyopaque, request: linux.Attach) anyerror!linux.Client {
            const config: *const Options = @ptrCast(@alignCast(raw.?));
            var opts = config.*;
            opts.appearance = request.common.appearance;
            var client = try ClientFor(linux).init(request.allocator, request.io, request.environment.x11_display orelse return error.InvalidDisplayName, opts);
            errdefer client.deinit();
            var environment = request.environment;
            environment.activation_token = null;
            client.state.environment = try environment.clone(request.allocator);
            client.onKeyboardLayoutChange(.init(request.common, layoutChanged));
            const bound = try linux.Client.initOwned(request.allocator, client);
            client.state.async_handover = true;
            return bound;
        }
        fn layoutChanged(common: *linux.LinuxCommon) void {
            _ = common.callbacks.keyboard_layout_change.invoke(.{});
        }
        fn wait(_: ?*anyopaque) void {
            clipboard.waitForClipboardHandovers();
        }
    };
    return .{ .context = @ptrCast(@constCast(options)), .attach = Adapter.attach, .wait_for_clipboard_handovers = Adapter.wait };
}

test "frame schedule skips missed intervals without drift" {
    try std.testing.expectEqual(132, nextDeadline(100, 131, 16));
    try std.testing.expectEqual(148, nextDeadline(100, 132, 16));
    try std.testing.expectEqual(100, nextDeadline(100, 99, 16));
}
