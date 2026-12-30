//! Hosted pointer and keyboard delivery. Zig rewrite under Apache-2.0
//! of crates/gpui/src/window.rs and app/drag.rs at 8033604e6b36.
//! The recognizer, drag state and frame records stay in WindowPointer.
const Window = @import("../../window.zig").Window;
const App = @import("../../app.zig").App;
const Host = @import("../../application/host.zig").Host;
const pointer = @import("../../window_pointer.zig");
const platform = @import("../../platform.zig");
const input = @import("../../interactive.zig");
const scheduler = @import("../../scheduler.zig");
const Scope = @import("dispatch.zig").Scope;

/// Called once by Host.create after assigning the host and keyboard clock.
pub fn connect(w: *Window) void {
    const host = w.host.?;
    if (!host.native.isHovered()) _ = w.pointer.pointer.leave();
    const hooks = &w.pointer.hooks;
    hooks.window_id = host.id;
    hooks.now_ns = w.keyboard.hooks.now_ns;
    hooks.mouse_position = mousePosition;
    hooks.activate = activate;
    hooks.set_cursor_style = setCursor;
    hooks.can_start_external_drag = canStart;
    hooks.start_external_drag = start;
    hooks.long_press_timer_changed = timerChanged;
    hooks.draw_if_dirty = drawAfterTap;
    w.keyboard.hooks.os = host.rt.platform.platformInfo().os;
    w.keyboard.hooks.prepare_key = drawIfDirty;
    if (host.rt.platform.gestures()) |gestures| {
        hooks.tuning = gestures.tuning();
        w.pointer.touch_gestures = .init(hooks.tuning);
    }
}

fn window(raw: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(raw.?));
}
fn mousePosition(raw: ?*anyopaque) platform.Point {
    const w = window(raw);
    return if (w.host) |host| host.native.mousePosition() else w.mousePosition();
}
fn activate(raw: ?*anyopaque) void {
    window(raw).app.activate(true);
}
fn setCursor(raw: ?*anyopaque, cursor: @import("../../style.zig").CursorStyle) void {
    const host = window(raw).host orelse return;
    if (!host.closing) host.rt.platform.setCursorStyle(cursor);
}
fn canStart(raw: ?*anyopaque) bool {
    const host = window(raw).host orelse return false;
    return !host.closing and host.native.canStartExternalDrag();
}
fn start(raw: ?*anyopaque, payload: *const input.ExternalDragPayload) bool {
    const host = window(raw).host orelse return false;
    return !host.closing and host.native.startExternalDrag(payload);
}
fn drawAfterTap(raw: ?*anyopaque) void {
    drawIfDirty(raw) catch |err| window(raw).interactions.report(err);
}

fn drawIfDirty(raw: ?*anyopaque) anyerror!void {
    const w = window(raw);
    const host = w.host orelse return;
    if (host.closing or host.drawInProgress() or !w.dirty or host.root == null) return;
    // A manually drawn tree has no reusable root. Replacing it with the
    // host's view here would route a reserved native key to another tree.
    if (host.drawn_generation != w.generation) return;
    // Hosted next-frame callbacks are delivered only by a platform tick.
    try host.draw(false);
    if (host.closing) return error.WindowClosed;
}

// WindowPointer coalesces momentum requests. An onNextFrame callback is
// consumed before a new one is queued, never once per input or paint.
pub fn requestMomentum(raw: ?*anyopaque) void {
    const w = window(raw);
    w.onNextFrame(momentum) catch |err| {
        w.pointer.momentum_requested = false;
        w.app.recordEffectError(err);
    };
}
fn momentum(w: *Window, _: *App) !void {
    var scope = Scope.init(w);
    defer scope.deinit();
    _ = try w.pointer.tickMomentum();
    try w.interactions.checkCallbacks();
}

fn timerChanged(raw: ?*anyopaque, ticket: ?pointer.LongPressTicket) void {
    const host = window(raw).host orelse return;
    if (host.press_timer) |*task| task.deinit();
    host.press_timer = null;
    const pending = ticket orelse return;
    if (host.closing) return;
    host.press_timer = host.rt.foreground.spawn(LongPress{ .host = host, .ticket = pending }) catch |err| {
        host.window.pointer.long_press_timer = null;
        host.window.app.recordEffectError(err);
        return;
    };
}

// Host.destroy cancels the foreground task before releasing the window.
// Detach the completed task before delivery so a new contact or close
// inside a listener cannot cancel the currently executing future.
const LongPress = struct {
    pub const Output = void;
    host: *Host,
    ticket: pointer.LongPressTicket,
    timer: ?scheduler.Timer = null,

    pub fn deinit(self: *LongPress) void {
        if (self.timer) |*timer| timer.deinit();
    }
    fn retire(self: *LongPress, delivered: bool) void {
        const host = self.host;
        const current = host.window.pointer.long_press_timer orelse return;
        if (current.token != self.ticket.token) return;
        if (host.press_timer) |*task| task.detach();
        host.press_timer = null;
        // On success the recognizer consumes the ticket, or rearms it
        // if the platform timer woke early.
        if (!delivered) host.window.pointer.long_press_timer = null;
    }
    pub fn poll(self: *LongPress, waker: scheduler.Waker) scheduler.Poll(void) {
        const host = self.host;
        const w = host.window;
        const cx = w.app;
        if (self.timer == null) {
            const delay = self.ticket.deadline_ns -| w.pointer.hooks.now_ns(w.pointer.hooks.context);
            self.timer = host.rt.foreground.inner.timer(.fromNanoseconds(delay)) catch |err| {
                self.retire(false);
                cx.recordEffectError(err);
                return .{ .failed = err };
            };
        }
        switch (self.timer.?.poll(waker)) {
            .ready => {},
            .pending => return .pending,
            .cancelled => {
                self.retire(false);
                return .cancelled;
            },
            .failed => |err| {
                self.retire(false);
                cx.recordEffectError(err);
                return .{ .failed = err };
            },
        }
        self.retire(!host.closing);
        if (host.closing) return .{ .ready = {} };
        var scope = Scope.init(w);
        defer scope.deinit();
        _ = w.pointer.longPressTimerFired(self.ticket.token) catch |err| {
            cx.recordEffectError(err);
            return .{ .failed = err };
        };
        w.interactions.checkCallbacks() catch |err| cx.recordEffectError(err);
        return .{ .ready = {} };
    }
};
