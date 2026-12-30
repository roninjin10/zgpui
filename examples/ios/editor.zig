//! Drive the existing editor example through the real UIKit responder.
//! Keep protocol calls outside the application's exclusive update lease.
const gpui = @import("zgpui");
const Window = gpui.Window;
const App = gpui.App;

extern fn zgpui_status([*:0]const u8) void;
extern fn zgpui_input_probe(view: *anyopaque, refocused: bool) void;
extern fn zgpui_input_result() c_int;
extern fn zgpui_input_active(view: *anyopaque) bool;

pub fn launch(cx: *App) !void {
    try @import("editor").launch(cx, false);
    const handles = try cx.windows(cx.allocator);
    defer cx.allocator.free(handles);
    if (handles.len != 1) return error.BadEditorWindowCount;
    const host = try handles[0].resolve(cx);
    zgpui_status("editor");
    try host.window.onNextFrame(Check{});
}

const Check = struct {
    phase: enum { initial, editing, resigned, blurred, refocused, validating } = .initial,
    field: ?gpui.FocusId = null,
    frames: usize = 0,

    pub fn call(self: *Check, w: *Window, cx: *App) void {
        self.advance(w, cx) catch |err| zgpui_status(@errorName(err).ptr);
    }

    fn advance(self: *Check, w: *Window, cx: *App) !void {
        try cx.checkEffects();
        self.frames += 1;
        if (self.frames > 900) return error.EditorTimeout;
        const host = w.host orelse return error.NoEditorWindow;
        const view = (try host.native.windowHandle()).ui_kit;
        if (w.isWindowActive()) switch (self.phase) {
            .initial => if (zgpui_input_active(view)) {
                self.field = w.focusedId() orelse return error.NativeWithoutGpuiFocus;
                zgpui_input_probe(view, false);
                self.phase = .editing;
            },
            .editing, .validating => switch (zgpui_input_result()) {
                0 => {},
                1 => {
                    if (self.phase == .validating) {
                        zgpui_status("passed");
                        return;
                    }
                    // Repaint with the same GPUI field. The native responder
                    // resigned on its own and must stay inactive.
                    w.refresh();
                    self.phase = .resigned;
                },
                else => return,
            },
            .resigned => {
                if (zgpui_input_active(view)) return error.RepaintReclaimedResponder;
                w.blur();
                w.refresh();
                self.phase = .blurred;
            },
            .blurred => if (!w.hasFocus()) {
                var focus = cx.focus_registry.get(self.field.?) orelse return error.FieldReleased;
                defer focus.deinit();
                try w.focus(&focus, cx);
                w.refresh();
                self.phase = .refocused;
            },
            .refocused => if (zgpui_input_active(view)) {
                zgpui_input_probe(view, true);
                self.phase = .validating;
            },
        };
        try w.onNextFrame(self.*);
    }
};
