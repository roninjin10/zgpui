//! Bind the active platform text handler to window keyboard dispatch. See
//! crates/gpui/src/window.rs at 8033604e6b36 (paint, replay and IME).
const std = @import("std");
const input = @import("../input.zig");
const WindowKeyboard = @import("../window_keyboard.zig").WindowKeyboard;

/// Handler is an input.PlatformInputHandler specialization. Backend owns the
/// active handler and implements takeInputHandler / setInputHandler. The host
/// window supplies the current focus and isFocused. Connect once at a stable
/// address and keep the adapter alive for the keyboard's lifetime.
///
/// At the start of each paint, move beginFrame's result back to frame records.
/// Store each non-null handleInput result there. Transfer the last registration
/// to finishFrame, or pass null to reset configuration and native focus state.
pub fn WindowTextInput(comptime Handler: type, comptime Backend: type) type {
    const State = input.TextInputState(Handler);
    const Id = Handler.FocusId;
    return struct {
        const Self = @This();

        window: *Handler.Window,
        app: *Handler.App,
        backend: *Backend,
        state: State = .{},

        pub fn init(window: *Handler.Window, app: *Handler.App, backend: *Backend) Self {
            return .{ .window = window, .app = app, .backend = backend };
        }

        pub fn connect(self: *Self, keyboard: *WindowKeyboard) void {
            keyboard.hooks.text_input_context = self;
            keyboard.hooks.accepts_text_input = accepts;
            keyboard.hooks.prefers_ime_for_printable_keys = prefers;
            keyboard.hooks.dispatch_input = commit;
        }

        pub fn beginFrame(self: *Self) ?Handler {
            return self.backend.takeInputHandler();
        }

        /// Takes ownership, including when another input has focus.
        pub fn handleInput(self: *Self, id: Id, handler: Handler) ?Handler {
            return State.handleInput(id, handler, self.window);
        }

        pub fn finishFrame(self: *Self, painted: ?Handler) void {
            self.state.finishFrame(painted, self.window, self.app, self.backend);
        }

        pub fn notifyTextInputChanged(self: *const Self, id: Id) void {
            self.state.notifyTextInputChanged(id, self.window, self.backend);
        }

        pub fn notifyTextSelectionChanged(self: *const Self, id: Id) void {
            self.state.notifyTextSelectionChanged(id, self.window, self.backend);
        }

        pub fn updateImePosition(self: *Self) void {
            State.updateImePosition(self.window, self.app, self.backend);
        }

        fn adapter(ctx: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(ctx.?));
        }

        // These run inside a window update, so query the handler directly.
        // The async query methods would try to re-enter the current update.
        fn accepts(ctx: ?*anyopaque) bool {
            const self = adapter(ctx);
            var handler = self.backend.takeInputHandler() orelse return false;
            defer self.backend.setInputHandler(handler);
            return handler.acceptsTextInput(self.window, self.app);
        }

        fn prefers(ctx: ?*anyopaque) bool {
            const self = adapter(ctx);
            var handler = self.backend.takeInputHandler() orelse return false;
            defer self.backend.setInputHandler(handler);
            return handler.handler.prefersImeForPrintableKeys(self.window, self.app);
        }

        fn commit(ctx: ?*anyopaque, text: []const u8) std.mem.Allocator.Error!bool {
            const self = adapter(ctx);
            var handler = self.backend.takeInputHandler() orelse return false;
            defer self.backend.setInputHandler(handler);
            try handler.dispatchInput(text, self.window, self.app);
            return true;
        }
    };
}
