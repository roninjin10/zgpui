//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/window.rs at 8033604e6b36.
//! Native window kinds, nested dialogs, resize, timed hide and prompts.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Bounds = gpui.Bounds(gpui.Pixels);
const px = gpui.px;
const Quit = gpui.UnitAction("window::Quit");
const mac = @import("builtin").os.tag == .macos;
const question = "Are you sure?";

fn centered(cx: *App, size: gpui.Size(gpui.Pixels), headless: bool) gpui.WindowBounds {
    return if (headless) .{ .windowed = .{ .size = size } } else .centered(null, size, cx.platform().displayContext());
}

const Command = enum {
    normal,
    popup,
    floating,
    dialog,
    custom,
    invisible,
    unmovable,
    unresizable,
    unminimizable,
    hide,
    resize,
    prompt,
    translated,
    nested,
    close,
    ok,
    cancel,

    fn label(self: Command) []const u8 {
        return switch (self) {
            .normal => "Normal",
            .popup => "Popup",
            .floating => "Floating",
            .dialog => "Dialog",
            .custom => "Custom Titlebar",
            .invisible => "Invisible",
            .unmovable => "Unmovable",
            .unresizable => "Unresizable",
            .unminimizable => "Unminimizable",
            .hide => "Hide Application",
            .resize => "Resize",
            .prompt => "Prompt",
            .translated => "Prompt (non-English)",
            .nested => "Open Nested Dialog",
            .close => "Close",
            .ok => "OK",
            .cancel => "Cancel",
        };
    }

    fn open(self: Command, cx: *App, headless: bool) !void {
        const extent = if (self == .nested) gpui.size(px(250), px(200)) else gpui.size(px(300), px(300));
        var opts = gpui.WindowOptions{ .window_bounds = centered(cx, extent, headless) };
        switch (self) {
            .normal => {},
            .popup => opts.kind = .pop_up,
            .floating => opts.kind = .floating,
            .dialog, .nested => opts.kind = .dialog,
            .custom => opts.titlebar = null,
            .invisible => opts.show = false,
            .unmovable => {
                opts.is_movable = false;
                opts.titlebar = null;
            },
            .unresizable => opts.is_resizable = false,
            .unminimizable => opts.is_minimizable = false,
            else => unreachable,
        }
        const builder = SubWindow{ .headless = headless, .custom_titlebar = self == .custom, .is_dialog = opts.kind == .dialog };
        _ = try cx.openWindow(opts, &builder);
    }

    pub fn call(self: *const Command, _: *const gpui.ClickEvent, w: *Window, cx: *App) !void {
        switch (self.*) {
            .close => w.removeWindow(),
            .nested => {
                var parent = try w.root(SubWindow) orelse return error.MissingRoot;
                defer parent.deinit();
                try self.open(cx, parent.read(cx).headless);
            },
            .resize => {
                const content = w.viewportSize();
                try w.requestResize(.init(content.height, content.width));
            },
            .hide, .prompt, .translated, .ok, .cancel => {
                var view = try w.root(WindowDemo) orelse return error.MissingRoot;
                defer view.deinit();
                try view.update(cx, Interaction{ .command = self.*, .window = w });
            },
            else => {
                var parent = try w.root(WindowDemo) orelse return error.MissingRoot;
                defer parent.deinit();
                try self.open(cx, parent.read(cx).headless);
            },
        }
    }
};

const main_buttons = [_]Command{ .normal, .popup, .floating, .dialog, .custom, .invisible, .unmovable, .unresizable, .unminimizable, .hide, .resize, .prompt, .translated };

fn button(a: std.mem.Allocator, command: Command, label: []const u8) !Div {
    return (try gpui.div(Window, a)).id(label).role(.button).ariaLabel(label).tabIndex(0).flexNone().px2()
        .bg(gpui.rgb(0xf7f7f7)).active(gpui.StyleRefinement{ .opacity = 0.85 }).border1()
        .borderColor(gpui.rgb(0xe0e0e0)).focusVisible(gpui.styled(gpui.StyleRefinement{}).borderColor(gpui.blue()).finish())
        .roundedSm().cursorPointer().child(gpui.text(@src(), label)).onClick(command);
}

const SubWindow = struct {
    headless: bool,
    custom_titlebar: bool,
    is_dialog: bool,

    pub fn call(self: *const SubWindow, _: *Window, cx: *App) !gpui.Entity(SubWindow) {
        return cx.create(self.*);
    }

    pub fn render(self: *SubWindow, _: *Window, cx: *gpui.Context(SubWindow)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).flex().flexCol().bg(gpui.white()).sizeFull().gap2();
        errdefer root.deinit();
        if (self.custom_titlebar) {
            var title = (try gpui.div(Window, a)).id("title").role(.title_bar).flex().h(px(32)).px4()
                .bg(gpui.blue()).textColor(gpui.white()).wFull();
            errdefer title.deinit();
            title = title.child((try gpui.div(Window, a)).flex().itemsCenter().justifyCenter().sizeFull()
                .child(gpui.text(@src(), "Custom Titlebar")));
            root = root.child(title);
        }
        var panel = (try gpui.div(Window, a)).p8().flex().flexCol().gap2().child(gpui.text(@src(), "SubWindow"));
        errdefer panel.deinit();
        if (self.is_dialog) panel = panel.child(try button(a, .nested, Command.nested.label()));
        panel = panel.child(try button(a, .close, Command.close.label()));
        return root.child(panel);
    }
};

const Restore = struct {
    pub const Output = void;
    context: gpui.AsyncWindowContext,
    timer: gpui.Timer,
    const delay: std.Io.Duration = .fromSeconds(3);

    pub fn deinit(self: *Restore) void {
        self.context.deinit();
        self.timer.deinit();
    }

    fn activate(_: *const Window.Views.AnyView, _: *Window, cx: *App) void {
        cx.activate(false);
    }

    pub fn poll(self: *Restore, waker: gpui.Waker) gpui.Poll(void) {
        switch (self.timer.poll(waker)) {
            .ready => self.context.update(activate) catch |err| return .{ .failed = err },
            else => |result| return result,
        }
        return .{ .ready = {} };
    }
};

fn printAnswer(index: usize) void {
    std.debug.print("You have clicked {s}\n", .{if (index == 0) "Ok" else "Cancel"});
}

const Answer = struct {
    pub const Output = void;
    task: gpui.platform.PromptTask,

    pub fn deinit(self: *Answer) void {
        self.task.deinit();
    }

    pub fn poll(self: *Answer, waker: gpui.Waker) gpui.Poll(void) {
        switch (self.task.poll(waker)) {
            .ready => |index| printAnswer(index),
            .pending => return .pending,
            .failed => |err| return .{ .failed = err },
            .cancelled => return .cancelled,
        }
        return .{ .ready = {} };
    }
};

const Prompt = enum {
    english,
    chinese,

    fn buttons(self: Prompt) [2]gpui.PromptButton {
        return switch (self) {
            .english => .{ .{ .ok = .newStatic("OK") }, .{ .cancel = .newStatic("Cancel") } },
            .chinese => .{ .{ .ok = .newStatic("确定") }, .{ .cancel = .newStatic("取消") } },
        };
    }

    fn key(e: *const gpui.KeyDownEvent, w: *Window, cx: *App) !void {
        if (e.is_held or e.keystroke.modifiers.modified()) return;
        const command: Command = if (std.mem.eql(u8, e.keystroke.key, "enter")) .ok else if (std.mem.eql(u8, e.keystroke.key, "escape")) .cancel else return;
        var entity = try w.root(WindowDemo) orelse return error.MissingRoot;
        defer entity.deinit();
        // A focused button synthesizes its own click on key-up. Only
        // activate the default answer while focus is on the dialog itself.
        if (command == .ok and !w.isFocused(entity.read(cx).prompt_focus.id)) return;
        try entity.update(cx, Interaction{ .window = w, .command = command });
        w.pointer.stopPropagation();
    }

    fn render(self: Prompt, a: std.mem.Allocator, focus: *const gpui.FocusHandle) !Div {
        var root = (try gpui.div(Window, a)).id("prompt").role(.alert_dialog).ariaLabel(question).trackFocus(focus)
            .onKeyDown(key).sizeFull().bg(gpui.white()).flex().flexCol().gap3().justifyCenter().itemsCenter().child(gpui.text(@src(), question));
        errdefer root.deinit();
        var row = (try gpui.div(Window, a)).flex().gap2();
        errdefer row.deinit();
        const labels = self.buttons();
        row = row.child(try button(a, .ok, labels[0].label().asStr()));
        row = row.child(try button(a, .cancel, labels[1].label().asStr()));
        return root.child(row);
    }
};

const Interaction = struct {
    command: Command,
    window: *Window,

    pub fn call(self: Interaction, demo: *WindowDemo, cx: *gpui.Context(WindowDemo)) !void {
        const app = cx.app;
        const w = self.window;
        switch (self.command) {
            .hide => {
                const timer = try app.foregroundExecutor().inner.timer(if (demo.headless) .zero else Restore.delay);
                var job = Restore{ .context = .init(app, w.windowHandle().?), .timer = timer };
                errdefer job.deinit();
                const task = try app.spawn(job);
                if (demo.restore) |*previous| previous.deinitOnOwner();
                demo.restore = task;
                app.hide();
            },
            .prompt, .translated => {
                const prompt: Prompt = if (self.command == .prompt) .english else .chinese;
                const labels = prompt.buttons();
                // Headless interactions use the translated in-window
                // fallback even on platforms with a mock prompt queue.
                const native = if (demo.headless) null else w.host.?.native.prompt(.info, question, null, &labels);
                if (native) |answer| {
                    var job = Answer{ .task = answer };
                    errdefer job.deinit();
                    var task = try app.spawn(job);
                    task.detach();
                } else {
                    try w.focus(&demo.prompt_focus, app);
                    demo.prompt = prompt;
                    demo.last_answer = null;
                    cx.notify();
                }
            },
            .ok, .cancel => {
                const prompt = demo.prompt orelse return;
                try w.focus(&demo.triggers[@backingInt(prompt)], app);
                const index: usize = if (self.command == .ok) 0 else 1;
                demo.prompt = null;
                demo.last_answer = index;
                printAnswer(index);
                cx.notify();
            },
            else => unreachable,
        }
    }
};

const WindowDemo = struct {
    headless: bool,
    prompt_focus: gpui.FocusHandle,
    // Keep the invoking control alive while the fallback replaces the panel.
    triggers: [2]gpui.FocusHandle,
    prompt: ?Prompt = null,
    last_answer: ?usize = null,
    restore: ?gpui.Task(void) = null,
    last_bounds: ?Bounds = null,

    pub fn deinit(self: *WindowDemo) void {
        if (self.restore) |*task| task.deinitOnOwner();
        self.prompt_focus.deinit();
        for (&self.triggers) |*item| item.deinit();
    }

    fn boundsChanged(self: *WindowDemo, w: *Window, _: *gpui.Context(WindowDemo)) void {
        const bounds = w.bounds();
        self.last_bounds = bounds;
        std.debug.print("Window bounds changed: {f}, {f} {f} × {f}\n", .{
            bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height,
        });
    }

    pub fn render(self: *WindowDemo, _: *Window, cx: *gpui.Context(WindowDemo)) !Div {
        const a = cx.app.allocator;
        if (self.prompt) |prompt| return prompt.render(a, &self.prompt_focus);
        var root = (try gpui.div(Window, a)).p4().flex().flexWrap().bg(gpui.white()).sizeFull()
            .justifyCenter().contentCenter().gap2();
        errdefer root.deinit();
        for (main_buttons) |command| {
            if (!mac and command == .hide) continue;
            var control = try button(a, command, command.label());
            if (command == .prompt) control = control.trackFocus(&self.triggers[@backingInt(Prompt.english)]);
            if (command == .translated) control = control.trackFocus(&self.triggers[@backingInt(Prompt.chinese)]);
            root = root.child(control);
        }
        return root;
    }
};

const Build = struct {
    headless: bool,
    pub fn call(self: *const Build, w: *Window, cx: *App) !gpui.Entity(WindowDemo) {
        const init = Init{ .headless = self.headless, .window = w };
        return cx.new(WindowDemo, &init);
    }

    const Init = struct {
        headless: bool,
        window: *Window,
        pub fn call(self: *const Init, cx: *gpui.Context(WindowDemo)) !WindowDemo {
            var focus = try cx.app.focusHandle();
            errdefer focus.deinit();
            var english = (try cx.app.focusHandle()).tabIndex(0).tabStop(true);
            errdefer english.deinit();
            var chinese = (try cx.app.focusHandle()).tabIndex(0).tabStop(true);
            errdefer chinese.deinit();
            var observer = try cx.observeWindowBounds(self.window, WindowDemo.boundsChanged);
            observer.detach();
            return .{ .headless = self.headless, .prompt_focus = focus, .triggers = .{ english, chinese } };
        }
    };
};

fn quit(_: *const Quit, cx: *App) void {
    cx.quit();
}

const Click = struct {
    index: usize,
    pub fn call(self: Click, _: *const Window.Views.AnyView, w: *Window, _: *App) !void {
        const boxes = w.pointer.recordedHitboxes();
        if (self.index >= boxes.len) return error.ButtonNotRendered;
        const p = boxes[self.index].bounds.center();
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = p } });
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = p } });
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = p } });
    }
};

fn click(cx: *App, h: gpui.AnyWindowHandle, index: usize) !void {
    try h.update(cx, Click{ .index = index });
}

fn lastWindow(cx: *App, count: usize) !gpui.AnyWindowHandle {
    const windows = try cx.windows(cx.allocator);
    defer cx.allocator.free(windows);
    if (windows.len != count) return error.WrongWindowCount;
    return windows[count - 1];
}

fn checkSubWindow(cx: *App, command: Command) !void {
    const h = try lastWindow(cx, 2);
    const host = try h.resolve(cx);
    const opts = host.windowOptions();
    const sub = try h.downcast(SubWindow).?.read(cx);
    const kind: gpui.WindowKind = switch (command) {
        .popup => .pop_up,
        .floating => .floating,
        .dialog => .dialog,
        else => .normal,
    };
    if (!opts.kind.eql(kind) or !host.native.contentSize().eql(.init(px(300), px(300))) or
        opts.is_resizable != (command != .unresizable) or opts.is_minimizable != (command != .unminimizable) or
        opts.is_movable != (command != .unmovable) or opts.show != (command != .invisible) or
        (opts.titlebar == null) != (command == .custom or command == .unmovable) or
        sub.custom_titlebar != (command == .custom) or sub.is_dialog != (command == .dialog)) return error.WrongWindowOptions;
    if (command == .dialog) {
        try click(cx, h, 0);
        const child = try lastWindow(cx, 3);
        const nested = try child.resolve(cx);
        if (nested.options.kind != .dialog or !nested.native.contentSize().eql(.init(px(250), px(200)))) return error.WrongNestedDialog;
        try click(cx, child, 1);
        if (child.isOpen(cx) or !h.isOpen(cx)) return error.IncorrectDialogClosed;
    }
    try click(cx, h, @intFromBool(command == .dialog));
    if (h.isOpen(cx)) return error.SubWindowStillOpen;
}

fn checkQuit(w: *Window, cx: *App) !void {
    var key = try gpui.Keystroke.parse(cx.allocator, "cmd-q");
    defer key.deinit(cx.allocator);
    const result = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = key } });
    if (result.propagate) return error.UnhandledQuit;
}

fn exercise(cx: *App, handle: gpui.WindowHandle(WindowDemo)) !void {
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    try tabs.press(w, "shift-tab");
    try host.draw(true);
    const translated = (try handle.read(cx)).triggers[@backingInt(Prompt.chinese)].id;
    if (!w.isFocused(translated)) return error.ControlPanelTraversalFailed;
    try tabs.press(w, "enter");
    try host.draw(true);
    if ((try handle.read(cx)).prompt != .chinese) return error.KeyboardPromptNotOpened;
    try tabs.press(w, "escape");
    try host.draw(true);
    if ((try handle.read(cx)).last_answer != 1 or !w.isFocused(translated)) return error.EscapeDidNotCancel;
    var index: usize = 0;
    for (main_buttons) |command| {
        if (!mac and command == .hide) continue;
        try click(cx, handle.erase(), index);
        index += 1;
        switch (command) {
            .hide => if ((try handle.read(cx)).restore == null) return error.RestoreNotScheduled,
            .resize => {
                // The test platform applies geometry on its foreground turn.
                if (cx.foregroundExecutor().scheduler().asTest()) |driver| try driver.run();
                if (!host.native.contentSize().eql(.init(px(600), px(800)))) return error.IncorrectResize;
                if (!w.viewportSize().eql(host.native.contentSize())) try w.boundsChanged();
                const reported = (try handle.read(cx)).last_bounds orelse return error.BoundsChangeMissed;
                if (!reported.size.eql(host.native.contentSize())) return error.IncorrectReportedBounds;
                try host.draw(true);
            },
            .prompt, .translated => {
                const demo = try handle.read(cx);
                const prompt: Prompt = if (command == .prompt) .english else .chinese;
                if (demo.prompt != prompt) return error.PromptNotShown;
                try host.draw(true);
                const answer: usize = @intFromBool(command == .translated);
                const boxes = host.window.pointer.recordedHitboxes();
                if (boxes.len < 2) return error.PromptButtonsMissing;
                try click(cx, handle.erase(), boxes.len - 2 + answer);
                if (demo.prompt != null or demo.last_answer != answer) return error.IncorrectAnswer;
                try host.draw(true);
                const trigger = demo.triggers[@backingInt(prompt)].id;
                if (!w.isFocused(trigger)) return error.PromptFocusNotRestored;
                try tabs.press(w, "enter");
                try host.draw(true);
                try tabs.press(w, "shift-tab");
                try host.draw(true);
                if (w.isFocused(demo.prompt_focus.id)) return error.PromptTraversalFailed;
                try tabs.press(w, "enter");
                if (demo.prompt != null or demo.last_answer != 1) return error.CancelActivatedDefault;
                try host.draw(true);
                if (!w.isFocused(trigger)) return error.KeyboardFocusNotRestored;
                try tabs.press(w, "enter");
                try host.draw(true);
                try tabs.press(w, "enter");
                if (demo.prompt != null or demo.last_answer != 0) return error.DefaultAnswerNotActivated;
                try host.draw(true);
            },
            else => try checkSubWindow(cx, command),
        }
    }
    if (!cx.hasGlobalActionListener(.unit(Quit.action_name))) return error.MissingQuit;
    try host.window.onNextFrame(checkQuit);
}

/// Present the control panel and bind the application-wide quit command.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try tabs.enableTraversal(cx);
    const builder = Build{ .headless = headless };
    const handle = try cx.openWindow(.{ .window_bounds = centered(cx, .init(px(800), px(600)), headless) }, &builder);
    cx.activate(true);
    try cx.onAction(Quit, quit);
    var binding = try gpui.KeyBinding.init(cx.allocator, "cmd-q", .unit(Quit.action_name), null);
    defer binding.deinit(cx.allocator);
    try cx.bindKeys(&.{binding});
    if (headless) try exercise(cx, handle);
}

test "translated prompt preserves roles even when labels are localized" {
    const buttons = Prompt.chinese.buttons();
    try std.testing.expect(buttons[0] == .ok and buttons[1].isCancel());
    try std.testing.expectEqualStrings("确定", buttons[0].label().asStr());
    try std.testing.expectEqualStrings("取消", buttons[1].label().asStr());
}

test "window commands open nested dialogs and dispatch prompt actions during the active window lease" {
    try tabs.testLaunch(launch);
}
