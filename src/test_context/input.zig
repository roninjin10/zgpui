//! Input synthesis shared by both test backends. Zig rewrite of
//! crates/gpui/src/app/test_input.rs under Apache-2.0.
const std = @import("std");
const p = @import("../platform.zig");
const input = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const Action = @import("../action.zig").Action;
const Handle = @import("../application.zig").AnyWindowHandle;
const App = @import("../app.zig").App;
const Window = @import("../window.zig").Window;
const View = Window.Views.AnyView;
pub const Keystroke = keys.Keystroke;

pub fn drawIfDirty(w: *Window) !void {
    const h = w.host orelse return error.WindowClosed;
    if (h.isDirty()) {
        w.host_delivered_callbacks = true;
        try h.draw(false);
    }
    if (h.closing) return error.WindowClosed;
}

const Command = struct {
    action: Action,
    pub fn call(self: *const Command, _: *const View, w: *Window, _: *App) !void {
        try drawIfDirty(w);
        try w.keyboard.dispatchAction(self.action);
    }
};

pub fn dispatchAction(cx: anytype, handle: Handle, value: anytype) !void {
    const a = cx.state.allocator;
    const boxed = @TypeOf(value) == Action;
    const action = if (boxed) value else try Action.init(a, value);
    defer if (!boxed) action.deinit(a);
    try cx.updateWindow(handle, &Command{ .action = action });
    try cx.runUntilParked();
}

const Key = struct {
    stroke: Keystroke,
    up: bool = false,
    pub fn call(self: *const Key, _: *const View, w: *Window, _: *App) !void {
        try drawIfDirty(w);
        if (self.up) {
            _ = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = self.stroke } });
        } else {
            _ = try w.keyboard.dispatchKeystroke(self.stroke);
            w.pointer.last_input_modality = w.keyboard.last_input_modality;
            try w.interactions.checkCallbacks();
        }
    }
};

/// The two borrows intentionally flush effects between down and up.
pub fn dispatchKeystroke(cx: anytype, handle: Handle, stroke: Keystroke) !void {
    try cx.updateWindow(handle, &Key{ .stroke = stroke });
    cx.updateWindow(handle, &Key{ .stroke = stroke, .up = true }) catch |err| switch (err) {
        error.WindowClosed => {},
        else => return err,
    };
    try cx.check();
}

pub fn parseKeystroke(a: std.mem.Allocator, source: []const u8, os: keys.OperatingSystem) !Keystroke {
    return Keystroke.parseWithOs(a, source, os) catch |err| {
        if (err == error.InvalidKeystroke) std.log.warn("invalid test keystroke \"{s}\". {s}", .{ source, keys.keystroke_parse_expected_message });
        return err;
    };
}

// Rust str::split_whitespace uses the Unicode White_Space property.
fn whitespace(c: u21) bool {
    return switch (c) {
        9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub fn simulateKeystrokes(cx: anytype, handle: Handle, strokes: []const u8) !void {
    const os = try cx.read(struct {
        fn operatingSystem(app: *const App) keys.OperatingSystem {
            return app.platform().platformInfo().os;
        }
    }.operatingSystem);
    const a = cx.state.allocator;
    var it = (try std.unicode.Utf8View.init(strokes)).iterator();
    var start: usize = 0;
    while (start < strokes.len) {
        const end = it.i;
        if (it.nextCodepoint()) |cp| {
            if (!whitespace(cp)) continue;
        }
        if (end > start) {
            var key = try parseKeystroke(a, strokes[start..end], os);
            defer key.deinit(a);
            try cx.dispatchKeystroke(handle, key);
        }
        start = it.i;
    }
    try cx.runUntilParked();
}

/// The keystroke borrows the exact scalar's UTF-8 bytes for both fields.
pub fn simulateInput(cx: anytype, handle: Handle, literal: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(literal)).iterator();
    while (it.i < literal.len) {
        const start = it.i;
        _ = it.nextCodepoint().?;
        const text = literal[start..it.i];
        try cx.dispatchKeystroke(handle, .{ .key = text, .key_char = text });
    }
    try cx.runUntilParked();
}

pub fn platformInput(event: anytype) input.PlatformInput {
    if (@typeInfo(@TypeOf(event)) == .pointer) return platformInput(event.*);
    if (@TypeOf(event) == input.PlatformInput) return event;
    return event.toPlatformInput();
}
pub fn mouseMove(position: p.Point, pressed: ?input.MouseButton, modifiers: keys.Modifiers) input.MouseMoveEvent {
    return .{ .position = position, .pressed_button = pressed, .modifiers = modifiers };
}
pub fn mouseDown(position: p.Point, button: input.MouseButton, modifiers: keys.Modifiers) input.MouseDownEvent {
    return .{ .position = position, .button = button, .modifiers = modifiers, .click_count = 1, .first_mouse = false };
}
pub fn mouseUp(position: p.Point, button: input.MouseButton, modifiers: keys.Modifiers) input.MouseUpEvent {
    return .{ .position = position, .button = button, .modifiers = modifiers, .click_count = 1 };
}
