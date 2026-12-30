//! Platform menus and keyboard work owned by the application. Zig rewrite
//! of GPUI's app/actions.rs, platform/app_menu.rs and window.rs, Apache-2.0.
const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const Window = @import("../window.zig").Window;
const Host = @import("host.zig").Host;
const p = @import("../platform.zig");
const t = p.types;
const Action = @import("../action.zig").Action;
const keyboard = @import("../window_keyboard.zig");
const scheduler = @import("../scheduler.zig");

/// Keep an independent snapshot even on backends without native menus.
pub const Menus = struct {
    items: ?[]t.Menu = null,
    routes: [3]bool = @splat(false),

    pub fn deinit(self: *Menus, a: Allocator) void {
        if (self.items) |items| {
            for (items) |*menu| menu.deinit(a);
            a.free(items);
        }
        self.items = null;
    }

    pub fn set(self: *Menus, cx: *App, menus: []const t.Menu) !void {
        const rt = cx.runtime orelse return error.NoApplication;
        const a = cx.allocator;
        const copy = try a.alloc(t.Menu, menus.len);
        var count: usize = 0;
        errdefer {
            for (copy[0..count]) |*menu| menu.deinit(a);
            a.free(copy);
        }
        for (menus, copy) |*menu, *out| {
            out.* = try menu.clone(a);
            count += 1;
        }
        rt.platform.installMenus(copy, &cx.keymap);
        self.deinit(a);
        self.items = copy;
    }
};

const Dispatch = struct {
    action: Action,
    pub fn call(self: *const Dispatch, cx: *App) void {
        cx.dispatchAction(self.action);
    }
};

const Validation = struct {
    allocator: Allocator,
    action: Action,

    pub fn call(self: *const Validation, cx: *const App) !?t.MenuCommandState {
        const rt = cx.runtime orelse return null;
        const a = self.allocator;
        const active = rt.active();
        if (active) |host| if (host.busy) return null;
        const bindings = if (active) |host|
            try host.window.keyboard.bindingsForAction(a, self.action)
        else
            try cx.keymap.bindingsForActionInContext(a, self.action, &.{});
        defer a.free(bindings);
        return .{
            .enabled = cx.isActionAvailable(self.action),
            .binding = if (bindings.len != 0) try bindings[bindings.len - 1].clone(a) else null,
        };
    }
};

const Route = struct {
    weak: app.AsyncApp,
    index: usize,

    pub fn deinit(self: *Route) void {
        // Replacement (including replacement by a later application) revokes
        // our right to touch this slot. The platform owns this weak handle.
        const cell = self.weak.cell.?;
        if (cell.strong != 0) {
            if (cell.app.runtime) |rt| rt.menus.routes[self.index] = false;
        }
        self.weak.deinit();
    }
};

fn willOpen(route: *Route) void {
    route.weak.tryUpdate(App.clearPendingKeystrokes) catch {};
}
fn validate(route: *Route, a: Allocator, action: *const Action) Allocator.Error!?t.MenuCommandState {
    const request = Validation{ .allocator = a, .action = action.* };
    return route.weak.tryRead(&request) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}
fn execute(route: *Route, action: *const Action) void {
    const request = Dispatch{ .action = action.* };
    route.weak.tryUpdate(&request) catch {};
}

fn bind(comptime Callback: type, cx: *App, index: usize, comptime function: anytype) !Callback {
    var weak = cx.toAsync();
    errdefer weak.deinit();
    return Callback.initOwned(cx.allocator, Route{ .weak = weak, .index = index }, function);
}

/// Allocate all captures before replacing any callbacks. Old backends can
/// safely finish delivery after shutdown because all captures are weak.
pub fn install(cx: *App, platform: p.Platform) !void {
    var open = try bind(p.VoidCallback, cx, 0, willOpen);
    errdefer open.deinit();
    var query = try bind(p.ValidateMenuCallback, cx, 1, validate);
    errdefer query.deinit();
    const action = try bind(p.MenuActionCallback, cx, 2, execute);
    cx.runtime.?.menus.routes = @splat(true);
    platform.onWillOpenAppMenu(open);
    platform.onValidateAppMenuCommand(query);
    platform.onAppMenuAction(action);
}

/// Replacing a slot releases its capture synchronously when idle. These
/// callbacks own no storage and tolerate late native menu messages.
pub fn uninstall(rt: *gp.Runtime) void {
    const Empty = struct {
        fn open(_: ?*anyopaque, _: p.VoidCallback.Args) void {}
        fn query(_: ?*anyopaque, _: p.ValidateMenuCallback.Args) Allocator.Error!?t.MenuCommandState {
            return null;
        }
        fn action(_: ?*anyopaque, _: p.MenuActionCallback.Args) void {}
    };
    if (rt.menus.routes[0]) rt.platform.onWillOpenAppMenu(.{ .call = Empty.open });
    if (rt.menus.routes[1]) rt.platform.onValidateAppMenuCommand(.{ .call = Empty.query });
    if (rt.menus.routes[2]) rt.platform.onAppMenuAction(.{ .call = Empty.action });
}

fn window(ptr: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(ptr.?));
}
fn now(ptr: ?*anyopaque) u64 {
    const h = window(ptr).host orelse return 0;
    return @intCast(@max(0, h.rt.foreground.inner.now().nanoseconds));
}
fn hideCursor(ptr: ?*anyopaque) void {
    const h = window(ptr).host orelse return;
    h.rt.platform.hideCursorUntilMouseMoves();
}
fn hasGlobal(ptr: ?*anyopaque, def: *const @import("../action.zig").Definition) bool {
    return window(ptr).app.global_actions.has(def);
}

const Drain = struct {
    id: t.WindowId,
    pub fn call(self: *const Drain, cx: *App) !void {
        const rt = cx.runtime orelse return;
        const h = rt.lookup(self.id) orelse return;
        h.keyboard_scheduled = false;
        const previous = h.busy;
        h.busy = true;
        defer if (!previous) h.leave();
        try h.window.keyboard.flushDeferred();
    }
};

fn requestDeferred(ptr: ?*anyopaque) void {
    const w = window(ptr);
    const h = w.host orelse return;
    if (h.closing or h.keyboard_scheduled) return;
    w.app.deferCallback(Drain{ .id = h.id }) catch |err| return w.app.recordEffectError(err);
    h.keyboard_scheduled = true;
}

pub const TimeoutTask = scheduler.Task(void);
const Timeout = struct {
    pub const Output = void;
    host: *Host,
    ticket: keyboard.TimerTicket,
    long_press: bool = false,
    timer: ?scheduler.Timer = null,

    pub fn deinit(self: *Timeout) void {
        if (self.timer) |*timer| timer.deinit();
    }

    // The host cancels this thread-affine task before releasing the window.
    // Clear its handle before replay can replace it or close the window.
    pub fn poll(self: *Timeout, waker: scheduler.Waker) scheduler.Poll(void) {
        const h = self.host;
        const w = h.window;
        if (self.timer == null) {
            const delay = self.ticket.deadline_ns -| now(w);
            self.timer = h.rt.foreground.inner.timer(.fromNanoseconds(delay)) catch |err| {
                w.app.recordEffectError(err);
                return .{ .failed = err };
            };
        }
        switch (self.timer.?.poll(waker)) {
            .ready => {},
            else => |result| return result,
        }
        const slot = if (self.long_press) &h.press_timer else &h.key_timer;
        if (slot.*) |*task| task.detach();
        slot.* = null;
        const cx = w.app;
        cx.startUpdate();
        defer cx.finishUpdate();
        const previous = h.busy;
        h.busy = true;
        defer if (!previous) h.leave();
        const fired = if (self.long_press) w.pointer.longPressTimerFired(self.ticket.token) else w.keyboard.timerFired(self.ticket.token);
        _ = fired catch |err| {
            cx.recordEffectError(err);
            return .{ .failed = err };
        };
        if (self.long_press) w.interactions.checkCallbacks() catch |err| cx.recordEffectError(err);
        return .{ .ready = {} };
    }
};

fn timerChanged(ptr: ?*anyopaque, ticket: ?keyboard.TimerTicket) void {
    const h = window(ptr).host orelse return;
    if (h.key_timer) |*task| task.deinit();
    h.key_timer = null;
    if (ticket) |value| {
        h.key_timer = h.rt.foreground.spawn(Timeout{ .host = h, .ticket = value }) catch |err| return h.window.app.recordEffectError(err);
    }
}

const Propagation = @import("../key_dispatch.zig").Propagation;

fn keyEvent(comptime before: bool, ptr: ?*anyopaque, event: keyboard.KeystrokeEvent, propagation: *Propagation) void {
    const w = window(ptr);
    const cx = w.app;
    const rt = cx.runtime orelse return;
    const saved = cx.active_propagation;
    defer cx.active_propagation = saved;
    cx.active_propagation = &propagation.active;
    if (before) rt.events.emit(cx, .{ .intercept_key = .{ .event = &event, .window = w } }) else rt.events.emit(cx, .{ .observe_key = .{ .event = &event, .window = w } });
}
fn intercept(ptr: ?*anyopaque, event: keyboard.KeystrokeEvent, propagation: *Propagation) void {
    keyEvent(true, ptr, event, propagation);
}
fn observe(ptr: ?*anyopaque, event: keyboard.KeystrokeEvent, propagation: *Propagation) void {
    keyEvent(false, ptr, event, propagation);
}
fn longPressChanged(ptr: ?*anyopaque, ticket: ?@import("../window_pointer.zig").LongPressTicket) void {
    const h = window(ptr).host orelse return;
    if (h.press_timer) |*task| task.deinit();
    h.press_timer = null;
    const value = ticket orelse return;
    h.press_timer = h.rt.foreground.spawn(Timeout{
        .host = h,
        .long_press = true,
        .ticket = .{ .token = value.token, .deadline_ns = value.deadline_ns },
    }) catch |err| return h.window.app.recordEffectError(err);
}
fn mousePosition(ptr: ?*anyopaque) p.Point {
    const w = window(ptr);
    return if (w.host) |host| host.native.mousePosition() else w.pointer.mousePosition();
}
fn cursor(ptr: ?*anyopaque, style: @import("../style.zig").CursorStyle) void {
    const h = window(ptr).host orelse return;
    if (!h.closing) h.rt.platform.setCursorStyle(style);
}
fn activate(ptr: ?*anyopaque) void {
    window(ptr).activateWindow();
}
fn canDrag(ptr: ?*anyopaque) bool {
    const h = window(ptr).host orelse return false;
    return !h.closing and h.native.canStartExternalDrag();
}
fn startDrag(ptr: ?*anyopaque, payload: *const @import("../interactive.zig").ExternalDragPayload) bool {
    const h = window(ptr).host orelse return false;
    return !h.closing and h.native.startExternalDrag(payload);
}
fn drawIfDirty(ptr: ?*anyopaque) void {
    const h = window(ptr).host orelse return;
    if (h.closing or h.drawInProgress() or !h.isDirty()) return;
    h.draw(false) catch |err| h.window.app.recordEffectError(err);
}
pub fn connect(w: *Window) void {
    const host = w.host.?;
    const input = &w.pointer.hooks;
    input.window_id = host.id;
    input.drag_state = &w.app.drag;
    input.mouse_position = mousePosition;
    input.now_ns = now;
    input.activate = activate;
    input.set_cursor_style = cursor;
    input.can_start_external_drag = canDrag;
    input.start_external_drag = startDrag;
    input.long_press_timer_changed = longPressChanged;
    input.draw_if_dirty = drawIfDirty;
    w.keyboard.hooks.os = host.rt.platform.platformInfo().os;
    const hooks = &w.keyboard.hooks;
    hooks.observe = observe;
    hooks.intercept = intercept;
    hooks.now_ns = now;
    hooks.hide_cursor_until_mouse_moves = hideCursor;
    hooks.has_global_listener = hasGlobal;
    hooks.timer_changed = timerChanged;
    hooks.request_deferred = requestDeferred;
}
