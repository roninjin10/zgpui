//! Zig rewrite under Apache-2.0 of the text input hooks in crates/gpui/src/platform.rs
//! and the frame and notification behavior in crates/gpui/src/window.rs exercised
//! by crates/gpui/src/input.rs, zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const input = @import("../input.zig");
const Configuration = input.TextInputConfiguration;
const Change = input.TextInputStateChange;

/// Borrow a platform window and provide GPUI's optional text input and mobile
/// geometry defaults. An implemented registration hook takes ownership of its
/// callback. With no hook, the callback is dropped immediately.
pub fn TextInputWindow(comptime Backend: type) type {
    return struct {
        const Self = @This();
        backend: *Backend,

        pub fn init(backend: *Backend) Self {
            return .{ .backend = backend };
        }

        pub fn showSoftKeyboard(self: Self) void {
            if (@hasDecl(Backend, "showSoftKeyboard")) self.backend.showSoftKeyboard();
        }

        pub fn hideSoftKeyboard(self: Self) void {
            if (@hasDecl(Backend, "hideSoftKeyboard")) self.backend.hideSoftKeyboard();
        }

        /// Required by macOS windows when presenting the character palette.
        pub fn showCharacterPalette(self: Self) void {
            self.backend.showCharacterPalette();
        }

        pub fn setTextInputConfiguration(self: Self, configuration: Configuration) void {
            if (@hasDecl(Backend, "setTextInputConfiguration")) self.backend.setTextInputConfiguration(configuration);
        }

        pub fn textInputStateChanged(self: Self, change: Change) void {
            if (@hasDecl(Backend, "textInputStateChanged")) self.backend.textInputStateChanged(change);
        }

        pub fn insets(self: Self) input.WindowInsets {
            return if (@hasDecl(Backend, "insets")) self.backend.insets() else .{};
        }

        pub fn onInsetsChanged(self: Self, callback: anytype) void {
            if (@hasDecl(Backend, "onInsetsChanged")) return self.backend.onInsetsChanged(callback);
            dropCallback(callback);
        }

        pub fn visualViewportBounds(self: Self) input.Bounds {
            if (@hasDecl(Backend, "visualViewportBounds")) return self.backend.visualViewportBounds();
            return .init(.{}, self.backend.contentSize());
        }

        pub fn onVisualViewportChanged(self: Self, callback: anytype) void {
            if (@hasDecl(Backend, "onVisualViewportChanged")) return self.backend.onVisualViewportChanged(callback);
            dropCallback(callback);
        }

        pub fn prepareFrame(self: Self) bool {
            return if (@hasDecl(Backend, "prepareFrame")) self.backend.prepareFrame() else false;
        }

        fn dropCallback(callback: anytype) void {
            if (std.meta.hasFn(@TypeOf(callback), "deinit")) {
                var owned = callback;
                owned.deinit();
            }
        }
    };
}

/// Hold one value per window. Frame records and the platform window transfer
/// ownership via setInputHandler(handler) and takeInputHandler() ?Handler.
/// Window.focus is the current ?FocusId. Backends may omit the optional hooks
/// supplied by TextInputWindow.
pub fn TextInputState(comptime Handler: type) type {
    const Id = Handler.FocusId;
    const Window = Handler.Window;
    const App = Handler.App;
    return struct {
        const Self = @This();
        last_text_input_configuration: ?Configuration = null,
        focused_text_input: ?Id = null,

        /// During paint, retain the result in the frame's input records. An
        /// unfocused registration is discarded, including its owned handler.
        pub fn handleInput(id: Id, handler: Handler, window: *Window) ?Handler {
            if (window.isFocused(id)) return handler.withFocus(id);
            var unused = handler;
            unused.deinit();
            return null;
        }

        /// Return the previous handler to frame records before painting. Pass
        /// the last painted registration here afterward, transferring ownership.
        pub fn finishFrame(self: *Self, painted: ?Handler, window: *Window, app: *App, backend: anytype) void {
            var focused: ?Id = null;
            if (painted) |value| {
                var handler = value;
                const accepts = handler.acceptsTextInput(window, app);
                backend.setInputHandler(handler);
                if (accepts) focused = if (comptime std.meta.hasFn(Window, "focusedId")) window.focusedId() else window.focus;
            }
            const platform = TextInputWindow(@TypeOf(backend.*)).init(backend);
            const configuration = if (backend.takeInputHandler()) |value| config: {
                var handler = value;
                const config = handler.textInputConfiguration(window, app);
                backend.setInputHandler(handler);
                break :config config;
            } else Configuration{};
            if (self.last_text_input_configuration == null or !self.last_text_input_configuration.?.eql(configuration)) {
                platform.setTextInputConfiguration(configuration);
                self.last_text_input_configuration = configuration;
            }

            const was_active = self.focused_text_input != null;
            self.focused_text_input = focused;
            if (was_active != (focused != null)) {
                platform.textInputStateChanged(if (was_active) .focus_lost else .focus_gained);
            }
        }

        /// Application-driven edits must refer to both the registered input
        /// and the live focus. The latter may already have moved before repaint.
        pub fn notifyTextInputChanged(self: *const Self, id: Id, window: *Window, backend: anytype) void {
            self.notify(id, window, backend, .content_changed);
        }

        pub fn notifyTextSelectionChanged(self: *const Self, id: Id, window: *Window, backend: anytype) void {
            self.notify(id, window, backend, .selection_changed);
        }

        fn notify(self: *const Self, id: Id, window: *Window, backend: anytype, change: Change) void {
            const registered = self.focused_text_input orelse return;
            if (std.meta.eql(registered, id) and window.isFocused(id)) {
                TextInputWindow(@TypeOf(backend.*)).init(backend).textInputStateChanged(change);
            }
        }

        /// Push native candidate geometry during an existing window update.
        pub fn updateImePosition(window: *Window, app: *App, backend: anytype) void {
            var handler = backend.takeInputHandler() orelse return;
            defer backend.setInputHandler(handler);
            if (handler.selectedBounds(window, app)) |bounds| backend.updateImePosition(bounds);
        }
    };
}
