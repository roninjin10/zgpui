//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/window/events.rs
//! and click tracking in window.rs (zed-industries/gpui 8033604e).
//! A null result delegates the original message to DefWindowProcW.
const std = @import("std");
const w = @import("win32.zig");
const root = @import("../windows_window.zig");
const Window = root.Window;
const Message = root.Message;
const geo = @import("geometry.zig");
const keyboard = @import("keyboard.zig");
const p = @import("../platform.zig");
const e = @import("../interactive.zig");
const Button = e.MouseButton;
const modifiers = keyboard.currentModifiers;
const px = @import("../geometry.zig").px;

/// Native message identifiers from WinUser.h and DirectManipulation.h.
const NativeMessage = enum(u32) {
    create = 0x0001,
    destroy = 0x0002,
    move = 0x0003,
    size = 0x0005,
    activate = 0x0006,
    paint = 0x000f,
    close = 0x0010,
    show_window = 0x0018,
    setting_change = 0x001a,
    set_cursor = 0x0020,
    mouse_activate = 0x0021,
    get_min_max_info = 0x0024,
    get_object = 0x003d,
    input_language_change = 0x0051,
    display_change = 0x007e,
    nc_calc_size = 0x0083,
    nc_hit_test = 0x0084,
    nc_mouse_move = 0x00a0,
    nc_left_down = 0x00a1,
    nc_left_up = 0x00a2,
    nc_left_double_click = 0x00a3,
    nc_right_down = 0x00a4,
    nc_right_up = 0x00a5,
    nc_middle_down = 0x00a7,
    nc_middle_up = 0x00a8,
    key_up = 0x0101,
    char = 0x0102,
    sys_key_up = 0x0105,
    sys_char = 0x0106,
    ime_start_composition = 0x010d,
    ime_composition = 0x010f,
    sys_command = 0x0112,
    timer = 0x0113,
    mouse_move = 0x0200,
    left_down = 0x0201,
    left_up = 0x0202,
    right_down = 0x0204,
    right_up = 0x0205,
    middle_down = 0x0207,
    middle_up = 0x0208,
    mouse_wheel = 0x020a,
    x_down = 0x020b,
    x_up = 0x020c,
    mouse_h_wheel = 0x020e,
    enter_menu_loop = 0x0211,
    exit_menu_loop = 0x0212,
    capture_changed = 0x0215,
    enter_size_move = 0x0231,
    exit_size_move = 0x0232,
    dm_pointer_hit_test = 0x0250,
    nc_mouse_leave = 0x02a2,
    mouse_leave = 0x02a3,
    dpi_changed = 0x02e0,
    paste = 0x0302,
    theme_changed = 0x031a,
    _,
};

const Clicks = struct {
    button: Button = .left,
    position: w.Point = .{},
    last: u64 = 0,
    count: usize = 0,
    interval: std.Io.Duration = .zero,
    width: i32 = 0,
    height: i32 = 0,
    fn update(self: *Clicks, btn: Button, pos: w.Point, now: u64) usize {
        const close = @abs(@as(i64, pos.x) - self.position.x) <= self.width and @abs(@as(i64, pos.y) - self.position.y) <= self.height;
        self.count = if (self.button.eql(btn) and close and now -% self.last < self.interval.toMilliseconds()) self.count +| 1 else 1;
        self.button = btn;
        self.position = pos;
        self.last = now;
        return self.count;
    }
};
pub const Mouse = struct {
    clicks: Clicks = .{},
    position: p.Point = .{},
    hovered: bool = false,
    tracking_nc: ?bool = null,
    resizing: bool = false,
    held: ?usize = null,
    cancel_generation: usize = 0,
    theme: ?w.Handle = null,
    lines: u32 = 0,
    chars: u32 = 0,
    pub fn clearTheme(self: *Mouse) void {
        if (self.theme) |theme| _ = w.CloseThemeData(theme);
        self.theme = null;
    }
    pub fn settings(self: *Mouse, action: usize) void {
        if (action == 0 or action == 29) self.clicks.width = w.GetSystemMetrics(36);
        if (action == 0 or action == 30) self.clicks.height = w.GetSystemMetrics(37);
        if (action == 0 or action == 32) self.clicks.interval = .fromMilliseconds(w.GetDoubleClickTime());
        if (action == 0 or action == 105 or action == 109) {
            _ = w.SystemParametersInfoW(104, 0, &self.lines, 0);
            _ = w.SystemParametersInfoW(108, 0, &self.chars, 0);
        }
    }
};
fn wheel(horizontal: bool, notches: f32, amount: u32) e.ScrollDelta {
    const page = amount == 0xffffffff;
    const d = if (page) notches else notches * @as(f32, @floatFromInt(amount));
    const delta = @import("../geometry.zig").Point(f32).init(if (horizontal) d else 0, if (horizontal) 0 else d);
    return if (page) .{ .pages = delta } else .{ .lines = delta };
}
fn held(flags: usize) ?Button {
    for ([_]usize{ 1, 2, 16, 32, 64 }, Button.all()) |flag, btn| if (flags & flag != 0) return btn;
    return null;
}
fn button(msg: NativeMessage, wp: usize) ?Button {
    return switch (msg) {
        .left_down, .left_up, .nc_left_down, .nc_left_up, .nc_left_double_click => .left,
        .right_down, .right_up, .nc_right_down, .nc_right_up => .right,
        .middle_down, .middle_up, .nc_middle_down, .nc_middle_up => .middle,
        .x_down, .x_up => .{ .navigate = switch ((wp >> 16) & 65535) {
            1 => .back,
            2 => .forward,
            else => return null,
        } },
        else => null,
    };
}
fn result(input: ?p.DispatchEventResult, nc: bool) ?isize {
    if (input) |r| if (!r.propagate) return 0;
    return if (nc) null else 1;
}
pub fn key(win: *Window, wp: usize, lp: isize, down: bool, sys: bool) ?isize {
    const vk: u16 = @truncate(wp);
    var scratch: keyboard.Scratch = .{};
    const event = win.keyboard_state.event(vk, lp, down, &scratch);
    const r = if (event) |value| win.input(value) else null;
    if (sys) return if (r != null or vk == 18 or vk == 164 or vk == 165 or vk == 121) 0 else null;
    return result(r, false);
}
fn cursor(win: *Window) bool {
    const cb = win.services.cursor_handle orelse return false;
    return win.applyCursor(cb(win.services.context));
}
fn restoreCursor(win: *Window, apply: bool) void {
    if (win.services.restore_cursor_visibility) |restore| if (restore(win.services.context) and apply) {
        _ = cursor(win);
    };
}
fn motion(win: *Window, nc: bool, wp: usize, lp: isize) ?isize {
    const m = &win.mouse;
    if (m.tracking_nc != nc) {
        var tracking: w.Track = .{ .hwnd = win.hwnd, .flags = if (nc) 0x12 else 2 };
        if (w.TrackMouseEvent(&tracking) != 0) m.tracking_nc = nc;
    }
    if (!m.hovered) {
        m.hovered = true;
        _ = win.callbacks.hover.invoke(.{true});
    }
    if (!win.registered) return 0;
    const raw = w.Point.unpack(lp);
    const position = (if (nc) raw.client(win.hwnd) else raw).logical(win.scale);
    const pressed = if (nc) null else held(wp);
    if (!nc and pressed == null and position.eql(m.position)) return 1;
    restoreCursor(win, true);
    m.position = position;
    return result(win.input(.{ .mouse_move = .{ .position = position, .pressed_button = pressed, .modifiers = modifiers() } }), nc);
}
fn leave(win: *Window) void {
    win.mouse.tracking_nc = null;
    var pt: w.Point = .{};
    if (w.GetCursorPos(&pt) != 0 and w.WindowFromPoint(pt) == win.hwnd) return;
    win.mouse.hovered = false;
    restoreCursor(win, false);
    if (!win.registered) return;
    _ = win.callbacks.hover.invoke(.{false});
    _ = win.input(.{ .mouse_exited = .{ .position = win.mouse.position, .modifiers = modifiers() } });
}
fn captionButton(hit: usize) bool {
    return hit == 8 or hit == 9 or hit == 20;
}
fn resizeHit(win: *Window, screen: w.Point) ?isize {
    var r: w.Rect = .{};
    if (w.GetWindowRect(win.hwnd, &r) == 0) return null;
    const pt: w.Point = .{ .x = screen.x -| r.left, .y = screen.y -| r.top };
    if (win.mouse.theme == null) win.mouse.theme = w.openThemeDataForDpi(win.hwnd, w.wide("WINDOW"), w.GetDpiForWindow(win.hwnd));
    if (win.mouse.theme) |theme| {
        const caption: w.Rect = .{ .right = r.width(), .bottom = win.border.caption };
        var hit: u16 = 0;
        if (w.HitTestThemeBackground(theme, null, 30, 1, 0x170, &caption, null, pt, &hit) >= 0) return hit;
    }
    const b = win.border.left;
    if (pt.y < 0 or pt.y >= b) return null;
    return if (pt.x < b) 13 else if (pt.x >= r.width() - b) 14 else 12;
}
fn chooseHit(area: ?p.WindowControlArea, movable: bool, resizable: bool, minimizable: bool, edge: ?isize) ?isize {
    const hit: ?isize = if (area) |value| switch (value) {
        .close => 20,
        .max => if (resizable) 9 else if (movable) 2 else 0,
        .min => if (minimizable) 8 else if (movable) 2 else 0,
        .drag => if (movable) 2 else null,
    } else null;
    if (edge) |side| switch (side) {
        12, 13, 14 => return side,
        10, 11 => if (!captionButton(@intCast(hit orelse 0))) return side,
        else => {},
    };
    return hit;
}
fn hitTest(win: *Window, screen: w.Point) ?isize {
    if (win.fullscreen() or !win.registered) return null;
    var point = screen;
    const area = if (w.ScreenToClient(win.hwnd, &point) != 0) win.callbacks.hit.invoke(.{point.logical(win.scale)}) orelse null else null;
    if (!win.registered) return null;
    const edge = if (win.hidden_title and win.resizable and !win.maximized()) resizeHit(win, screen) else null;
    return chooseHit(area, win.movable, win.resizable, win.minimizable, edge);
}
fn press(win: *Window, msg: NativeMessage, wp: usize, lp: isize) ?isize {
    const btn = button(msg, wp) orelse return 1;
    const nc = @backingInt(msg) < @backingInt(NativeMessage.mouse_move);
    const m = &win.mouse;
    m.cancel_generation +%= 1;
    var captured = false;
    if (!nc) {
        _ = w.SetCapture(win.hwnd);
    } else if (btn == .left and win.hidden_title and captionButton(wp)) {
        _ = w.SetCapture(win.hwnd);
        captured = w.GetCapture() == win.hwnd;
        if (captured) m.held = wp;
    }
    if (win.callbacks.input.value != null and win.registered) {
        const raw = w.Point.unpack(lp);
        const pos = if (nc) raw.client(win.hwnd) else raw;
        const count = m.clicks.update(btn, pos, w.GetTickCount64());
        const r = win.input(.{ .mouse_down = .{ .button = btn, .position = pos.logical(win.scale), .modifiers = modifiers(), .click_count = count } });
        if (r != null and !r.?.propagate) {
            if (captured and m.held != null) m.held = 0;
            return 0;
        }
    }
    return if (captured) 0 else if (nc) null else 1;
}
fn mouseUp(win: *Window, btn: Button, position: p.Point, count: usize) ?p.DispatchEventResult {
    return win.input(.{ .mouse_up = .{ .button = btn, .position = position, .modifiers = modifiers(), .click_count = count } });
}
fn release(win: *Window, msg: NativeMessage, wp: usize, lp: isize) ?isize {
    const btn = button(msg, wp) orelse return 1;
    const nc = @backingInt(msg) < @backingInt(NativeMessage.mouse_move);
    const m = &win.mouse;
    if (!nc and m.held == null and w.GetCapture() == win.hwnd) _ = w.ReleaseCapture();
    const raw = w.Point.unpack(lp);
    const pt = if (nc) raw.client(win.hwnd) else raw;
    const pressed = if (btn == .left) m.held else null;
    if (btn == .left) {
        m.held = null;
        m.cancel_generation +%= 1;
    }
    const r = mouseUp(win, btn, pt.logical(win.scale), if (nc) 1 else m.clicks.count);
    if (nc and btn == .right and win.hidden_title and wp == 2) {
        if (win.registered and (r == null or (r.?.propagate and !r.?.default_prevented))) win.enqueue(.menu, lp);
        return 0;
    }
    const control = pressed orelse return result(r, nc);
    if (w.GetCapture() != win.hwnd) return 0;
    _ = w.ReleaseCapture();
    if (control == 0 or r == null or !r.?.propagate or !win.registered) return 0;
    var screen = pt;
    const end = if (nc) wp else blk: {
        if (w.ClientToScreen(win.hwnd, &screen) == 0) return 0;
        break :blk w.bits(hitTest(win, screen) orelse return 0);
    };
    if (end == control and win.registered) switch (control) {
        8 => if (win.minimizable) {
            _ = w.ShowWindowAsync(win.hwnd, 6);
        },
        9 => if (win.resizable) win.toggleMaximize(),
        20 => {
            _ = w.PostMessageW(win.hwnd, 16, 0, 0);
        },
        else => {},
    };
    return 0;
}
fn showMenu(win: *Window, pt: w.Point) void {
    if (win.fullscreen() or win.visibility() != .visible) return;
    const zoom = win.maximized();
    const menu = w.GetSystemMenu(win.hwnd, 0) orelse return;
    const allowed = [_]bool{ zoom, win.movable and !zoom, win.resizable and !zoom, win.minimizable, win.resizable and !zoom };
    for ([_]u32{ 0xf120, 0xf010, 0xf000, 0xf020, 0xf030 }, allowed) |cmd, enabled| _ = w.EnableMenuItem(menu, cmd, if (enabled) 0 else 3);
    _ = w.SetMenuDefaultItem(menu, 0xf060, 0);
    const cmd = w.TrackPopupMenu(menu, 0x102, pt.x, pt.y, 0, win.hwnd, null);
    if (cmd > 0 and win.registered) _ = w.PostMessageW(win.hwnd, 0x112, @intCast(cmd), 0);
}
fn custom(win: *Window, msg: Message, wp: usize, lp: isize) !?isize {
    if (wp != win.tokenFor(msg)) return null;
    if (win.closing and msg != .destroy) return 0;
    switch (msg) {
        .show => win.showInitially(),
        .activate => win.activateNow(lp != 0),
        .attention => if (win.registered and w.GetActiveWindow() != win.hwnd) {
            _ = w.FlashWindowEx(&.{ .hwnd = win.hwnd });
        },
        .resize, .bounds => try win.placeNext(),
        .fullscreen => try win.toggleFullscreenNow(),
        .focus => if (win.registered) {
            if (win.access) |bridge| bridge.focus(lp != 0);
            if (win.registered) _ = win.callbacks.active.invoke(.{lp != 0});
        },
        .visibility => {
            const now = win.visibility();
            if (win.last_visibility != now) {
                win.last_visibility = now;
                _ = win.callbacks.visible.invoke(.{now});
            }
        },
        .display => {
            _ = win.callbacks.display.invoke(.{});
        },
        .cancel_caption => if (win.mouse.cancel_generation == w.bits(lp)) {
            _ = mouseUp(win, .left, .init(px(-1), px(-1)), win.mouse.clicks.count);
            if (win.registered) leave(win);
        },
        .paste => try win.text.deliverPaste(),
        .destroy => if (win.closing) win.finishDestroy(),
        .force => return win.paint(true),
        .device => {
            if (lp == 0) return null;
            try win.recover(@ptrFromInt(w.bits(lp)));
        },
        .presentability => win.reportVisibility(),
        .drag => {
            var files = win.external orelse return null;
            win.external = null;
            defer files.deinit();
            files.run(win.hwnd) catch |err| win.report(err);
            if (win.input(.{ .file_drop = .ended }) == null and win.registered) win.enqueue(.drag_ended, 0);
        },
        .drag_ended => {
            _ = win.input(.{ .file_drop = .ended });
        },
        .menu => showMenu(win, w.Point.unpack(lp)),
        .move => {
            if (win.fullscreen() or win.visibility() != .visible or w.GetKeyState(1) >= 0) return 0;
            if (lp != 2 and (lp < 10 or lp > 17)) return 0;
            const pos = w.GetMessagePos();
            if (w.GetCapture() == win.hwnd) _ = w.ReleaseCapture();
            if (win.registered) _ = w.DefWindowProcW(win.hwnd, 0xa1, w.bits(lp), @bitCast(@as(usize, pos)));
        },
    }
    return 0;
}
pub fn dispatch(win: *Window, msg: u32, wp: usize, lp: isize) !?isize {
    const h = win.hwnd;
    switch (msg) {
        @backingInt(Message.force), @backingInt(Message.device)...@backingInt(Message.move), @backingInt(Message.show)...@backingInt(Message.destroy) => return custom(win, @fromBackingInt(msg), wp, lp),
        else => {},
    }
    const native: NativeMessage = @fromBackingInt(msg);
    switch (native) {
        .mouse_activate => return 1, // WM_MOUSEACTIVATE, including consumed caption presses
        .create => if (win.hidden_title) {
            geo.notifyFrame(h);
            return 0;
        },
        .destroy => win.nativeDestroy(),
        .move => {
            _ = win.syncGeometry();
            win.reconcileDisplay(false);
            _ = win.callbacks.moved.invoke(.{});
        },
        .size => {
            win.reportVisibility();
            const restored = win.minimized;
            win.minimized = wp == 1;
            if (!win.minimized) win.sizeChange(!restored);
        },
        .activate => {
            const active = wp & 65535 != 0;
            if (active) {
                win.keyboard_state.last_caps = null;
                win.keyboard_state.last_modifiers = null;
                _ = win.input(.{ .modifiers_changed = .{ .modifiers = modifiers(), .capslock = keyboard.currentCapslock() } });
            } else restoreCursor(win, false);
            if (win.attached) win.enqueue(.focus, @intFromBool(active));
            return null;
        },
        .paint => return win.paint(false),
        .close => win.close(),
        .show_window => {
            win.reportVisibility();
            if (wp == 1) _ = win.paint(false);
            return null;
        },
        .setting_change => {
            if (wp != 0) {
                win.mouse.settings(wp);
                win.border.update(h, w.GetDpiForWindow(h), win.hidden_title);
            } else if (lp != 0 and win.services.platform != null) {
                const name: [*:0]const u16 = @ptrFromInt(w.bits(lp));
                if (std.mem.eql(u16, std.mem.span(name), w.wide("ImmersiveColorSet"))) win.applyAppearance(win.services.platform.?.windowAppearance());
            }
        },
        .set_cursor => {
            const hit = w.low(lp);
            win.mouse.resizing = hit >= 10 and hit <= 17;
            return if (cursor(win)) 1 else null;
        },
        .get_min_max_info => {
            const min = win.minimum orelse return null;
            if (lp == 0) return null;
            w.ptr(w.MinMax, lp).min_track = .{ .x = w.coord(min.width.value * win.scale) +| win.border.left +| win.border.right, .y = w.coord(min.height.value * win.scale) +| win.border.top +| win.border.bottom };
        },
        .get_object => {
            const object: i32 = @truncate(lp);
            if (win.hidden_title and object == -2) return w.no_interface;
            if (win.access) |bridge| return bridge.getObject(wp, lp);
            return null;
        },
        .input_language_change => if (win.services.platform_hwnd != 0) {
            _ = w.PostMessageW(@ptrFromInt(win.services.platform_hwnd), 0x405, win.services.registry.validation_number, 0);
        },
        .display_change => win.reconcileDisplay(true),
        .nc_calc_size => {
            if (!win.hidden_title or win.fullscreen() or lp == 0) return null;
            const r = w.ptr(w.Rect, lp);
            const saved = r.*;
            const res = w.DefWindowProcW(h, msg, wp, lp);
            r.top = saved.top +| if (win.maximized()) r.left -| saved.left else win.border.top;
            return res;
        },
        .nc_hit_test => return hitTest(win, w.Point.unpack(lp)),
        .nc_mouse_move, .mouse_move => return motion(win, native == .nc_mouse_move, wp, lp),
        .nc_left_down, .nc_left_double_click, .nc_right_down, .nc_middle_down, .left_down, .right_down, .middle_down, .x_down => return press(win, native, wp, lp),
        .nc_left_up, .nc_right_up, .nc_middle_up, .left_up, .right_up, .middle_up, .x_up => return release(win, native, wp, lp),
        .key_up, .sys_key_up => return key(win, wp, lp, false, native == .sys_key_up),
        .char => {
            var buf: [4]u8 = undefined;
            const s = win.keyboard_state.character(@truncate(wp), &buf) orelse return null;
            _ = try win.text.replace(s);
        },
        .sys_char => return if (wp == 32 or (wp == 13 and w.IsIconic(h) != 0)) null else 0,
        .ime_start_composition => win.text.setCaret(h, win.scale),
        .ime_composition => if (!try win.text.composition(win.allocator, h, @truncate(w.bits(lp)))) return null,
        .sys_command => return if (wp & 0xfff0 == 0xf100 and lp != 32) 0 else null,
        .timer => {
            if (wp != 1) return null;
            if (win.services.drain_during_resize) |drain| drain(win.services.context);
            return if (win.registered) win.paint(false) else 0;
        },
        .mouse_wheel, .mouse_h_wheel => {
            const mods = modifiers();
            const horizontal = native == .mouse_h_wheel or mods.shift;
            const steps = @as(f32, @floatFromInt(@as(i16, @bitCast(@as(u16, @truncate(wp >> 16)))))) / 120;
            const delta = wheel(horizontal, if (native == .mouse_h_wheel) -steps else steps, if (horizontal) win.mouse.chars else win.mouse.lines);
            return result(win.input(.{ .scroll = .{ .position = w.Point.unpack(lp).client(h).logical(win.scale), .delta = delta, .modifiers = mods } }), false);
        },
        .enter_menu_loop, .enter_size_move => {
            _ = w.SetTimer(h, 1, 10, null);
            return null;
        },
        .exit_menu_loop, .exit_size_move => {
            _ = w.KillTimer(h, 1);
            return null;
        },
        .capture_changed => {
            if (w.bits(lp) != @intFromPtr(h) and win.mouse.held != null) {
                win.mouse.held = null;
                win.mouse.cancel_generation +%= 1;
                win.enqueue(.cancel_caption, @bitCast(win.mouse.cancel_generation));
            }
            return null;
        },
        .dm_pointer_hit_test => {
            if (win.manipulation) |*handler| handler.pointerHitTest(wp);
            return null;
        },
        .nc_mouse_leave, .mouse_leave => if (win.mouse.tracking_nc == null or win.mouse.tracking_nc == (native == .nc_mouse_leave)) leave(win),
        .dpi_changed => {
            const dpi: u32 = @intCast(wp & 65535);
            if (dpi == 0 or lp == 0) return null;
            win.mouse.clearTheme();
            const maximized = win.maximized();
            win.scale = @as(f32, @floatFromInt(dpi)) / 96;
            win.border.update(h, dpi, win.hidden_title);
            if (win.manipulation) |*handler| handler.setScaleFactor(win.scale);
            if (maximized) {
                try win.placeMaximized(w.MonitorFromWindow(h, 2) orelse win.monitor.handle);
            } else if (win.pending_dpi) |frame| {
                win.pending_dpi = null;
                try geo.setRect(h, win.outer(frame), 32);
            } else try geo.setRect(h, w.ptr(w.Rect, lp).*, 0);
            win.sizeChange(true);
            win.reconcileDisplay(false);
        },
        .paste => if (!try win.text.postPaste(win)) return null,
        .theme_changed => {
            win.mouse.clearTheme();
            return null;
        },
        else => return null,
    }
    return 0;
}
test "click interval is exclusive and spatial tolerance inclusive" {
    var state = Clicks{ .width = 4, .height = 3, .interval = .fromMilliseconds(500) };
    try std.testing.expectEqual(1, state.update(.left, .{}, 1));
    try std.testing.expectEqual(2, state.update(.left, .{ .x = -4, .y = 3 }, 500));
    try std.testing.expectEqual(1, state.update(.left, .{}, 1000));
    try std.testing.expectEqual(1, state.update(.right, .{}, 1001));
    try std.testing.expectEqual(1, state.update(.right, .{ .x = 5 }, 1002));
    try std.testing.expectEqual(1, state.update(.right, .{ .x = 5, .y = 4 }, 1003));
}
test "page wheels, fractional horizontal wheels, button priority and caption borders" {
    try std.testing.expectEqual(-0.5, wheel(false, -0.5, 0xffffffff).pages.y);
    try std.testing.expectEqual(1.5, wheel(true, 0.5, 3).lines.x);
    try std.testing.expect(held(3).? == .left and held(64).?.navigate == .forward);
    try std.testing.expectEqual(@as(?isize, 12), chooseHit(.close, true, true, true, 12));
    try std.testing.expectEqual(@as(?isize, 20), chooseHit(.close, true, true, true, 11));
    try std.testing.expectEqual(@as(?isize, 2), chooseHit(.max, true, false, false, null));
    try std.testing.expectEqual(@as(?isize, 0), chooseHit(.min, false, true, false, null));
}
