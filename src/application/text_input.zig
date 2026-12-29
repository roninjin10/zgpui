//! Per-frame text input handoff, following GPUI's window.rs and platform.rs.
//! Native text services can retain the active handler until the next paint.
//! The platform, frame records and temporary checkout share a single box.
const std = @import("std");
const p = @import("../platform.zig");
const app = @import("../app.zig");
const ime = @import("../input.zig");
const focus = @import("../focus.zig");
const Window = @import("../window.zig").Window;
const Context = @import("handles.zig").AsyncWindowContext;

pub const EditorContext = struct {
    owner: ?Context,

    pub fn deinit(self: *EditorContext) void {
        if (self.owner) |*owner| owner.deinit();
    }

    /// Translate the root-aware asynchronous window callback into the
    /// editor's window-only callback without borrowing the root entity.
    pub fn update(self: *EditorContext, callback: anytype) !void {
        const owner = self.owner orelse return error.WindowClosed;
        const Adapter = struct {
            callback_ptr: @TypeOf(callback),
            pub fn call(job: *const @This(), _: *const Window.Views.AnyView, window: *Window, cx: *app.App) void {
                job.callback_ptr.call(window, cx);
            }
        };
        const job = Adapter{ .callback_ptr = callback };
        try owner.update(&job);
    }
};

pub const Handler = ime.PlatformInputHandler(Window.InputHandler, EditorContext, focus.FocusId);
pub const Bridge = @import("../window_keyboard.zig").WindowTextInput(Handler, Backend);

pub const Backend = struct {
    native: p.PlatformWindow,
    checked_out: ?p.AnyInputHandler = null,

    fn checkout(self: *Backend, boxed: p.AnyInputHandler) Handler {
        std.debug.assert(self.checked_out == null);
        self.checked_out = boxed;
        const ptr = boxed.get(Handler).?;
        const value = ptr.*;
        ptr.* = undefined;
        return value;
    }

    pub fn takeInputHandler(self: *Backend) ?Handler {
        if (self.checked_out != null) return null;
        const boxed = self.native.takeInputHandler() orelse return null;
        return self.checkout(boxed);
    }

    pub fn setInputHandler(self: *Backend, value: Handler) void {
        const boxed = self.checked_out.?;
        boxed.get(Handler).?.* = value;
        self.checked_out = null;
        self.native.setInputHandler(boxed);
    }
    pub fn setTextInputConfiguration(self: *Backend, config: ime.TextInputConfiguration) void {
        self.native.setTextInputConfiguration(config);
    }
    pub fn textInputStateChanged(self: *Backend, change: ime.TextInputStateChange) void {
        self.native.textInputStateChanged(change);
    }
    pub fn updateImePosition(self: *Backend, rect: ime.Bounds) void {
        self.native.updateImePosition(rect);
    }
    pub fn beginFrame(self: *Backend, w: *Window) void {
        const value = self.native.takeInputHandler() orelse return;
        w.rendered_frame.records.restoreInputHandler(value);
    }
    pub fn publish(self: *Backend, bridge: *Bridge) void {
        const records = &bridge.window.rendered_frame.records;
        const handler = if (records.takeInputHandler()) |boxed| self.checkout(boxed) else null;
        bridge.finishFrame(handler);
    }
};

pub fn register(w: *Window, handle: *const focus.FocusHandle, input: Window.InputHandler) !void {
    var handler = Handler.init(.{ .owner = if (w.windowHandle()) |id| .init(w.app, id) else null }, input);
    if (w.phase != .paint) {
        handler.deinit();
        return error.OutsidePaint;
    }
    const focused = ime.TextInputState(Handler).handleInput(handle.id, handler, w) orelse return;
    var boxed = p.AnyInputHandler.init(w.allocator, focused) catch |err| {
        var old = focused;
        old.deinit();
        return err;
    };
    errdefer boxed.deinit();
    try w.rendered_frame.records.pushInputHandler(boxed);
}
