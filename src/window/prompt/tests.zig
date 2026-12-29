//! Headless tests of GPUI window/prompts.rs and window.rs, Zig rewrite
//! under Apache-2.0 at zed-industries/gpui 8033604e6b36.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../prompt.zig");
const gpui = @import("../../root.zig");
const Window = gpui.Window;
const App = gpui.App;
const gp = @import("../../application.zig");
const wc = @import("../../window_context.zig");
const sim = @import("../../test_platform.zig");
const exec = @import("../../executor.zig");
const scheduler = @import("../../scheduler.zig");
const Empty = @import("../../view.zig").EmptyView;
const Entity = @import("../../entity.zig").Entity;
const g = @import("../../geometry.zig");
const px = g.px;
const Div = @import("../../div.zig").Div(Window);
const FocusHandle = @import("../../focus.zig").FocusHandle;
const Context = @import("../../app.zig").Context;
const ClickEvent = @import("../../interactive.zig").ClickEvent;
const types = @import("../../platform_types.zig");
const PromptButton = types.PromptButton;

const Fixture = struct {
    clock: scheduler.TestRuntime,
    platform: sim.TestPlatform,
    application: gp.Application,
    cx: *App,
    handle: gp.WindowHandle(Empty),
    native: sim.TestWindow,
    window: *Window,

    fn build(_: *Window, cx: *App) !Entity(Empty) {
        return cx.create(Empty{});
    }

    fn init(self: *Fixture) !void {
        return self.initWithAllocators(a, a);
    }

    fn initWithAllocators(self: *Fixture, platform_allocator: std.mem.Allocator, app_allocator: std.mem.Allocator) !void {
        self.clock = try scheduler.TestRuntime.init(a, t.io, .{});
        errdefer self.clock.deinit();
        const fg = exec.ForegroundExecutor.fromLocal(self.clock.scheduler().foreground());
        defer fg.deinit();
        self.platform = try sim.TestPlatform.init(platform_allocator, fg);
        errdefer self.platform.deinit();
        self.application = try gp.Application.init(app_allocator, t.io, self.platform.platform());
        errdefer self.application.deinit();
        self.application.setQuitMode(.explicit);
        self.cx = self.application.runtime.appContext();
        self.handle = try self.cx.openWindow(.{ .window_bounds = .{ .windowed = .{ .size = .init(px(600), px(400)) } } }, build);
        self.window = (try self.handle.erase().resolve(self.cx)).window;
        self.native = self.platform.expectWindow(self.handle.id);
        self.native.simulateActiveStatusChange(true);
        self.native.simulateMouseEnter(.{});
    }

    fn deinit(self: *Fixture) void {
        self.native.deinit();
        self.application.deinit();
        self.platform.deinit();
        self.clock.deinit();
    }

    fn frame(self: *Fixture) !void {
        self.native.forceFrame();
        try self.application.check();
    }
};

test "PromptKit native, forced fallback, reset, async and missing window" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    var native = try w.promptLabels(.info, "Continue?", "This is native", &.{ "ok", "cancel" }, f.cx);
    defer native.deinit();
    try t.expect(!w.hasActivePrompt());
    try t.expectEqualStrings("Continue?", f.platform.pendingPrompt().?.message);
    try t.expectEqualStrings("This is native", f.platform.pendingPrompt().?.detail);
    try f.platform.simulatePromptAnswer("Cancel");
    try f.clock.scheduler().run();
    try t.expectEqual(1, native.poll(.noop).ready);
    try t.expectEqual(error.AlreadyConsumed, native.poll(.noop).failed);

    var context = try w.toAsync();
    defer context.deinit();
    try f.cx.setPromptBuilder(gpui.fallbackPromptRenderer);
    var rendered = try context.promptLabels(a, .critical, "Continue?", "More details", &.{ "ok", "cancel" });
    defer rendered.deinit();
    try t.expect(!f.platform.hasPendingPrompt());
    try t.expect(w.hasActivePrompt() and w.pointer.prompt_active);
    try t.expect(rendered.poll(.noop) == .pending);
    try f.frame();
    try t.expect(w.hasFocus());
    try t.expect(w.scene().quads.items.len >= 4);
    f.cx.resetPromptBuilder();
    try t.expect(w.hasActivePrompt());
    w.cancelPrompt();
    try t.expect(!w.hasActivePrompt() and !w.pointer.prompt_active);
    try t.expect(rendered.poll(.noop) == .cancelled);
    try t.expectEqual(error.AlreadyConsumed, rendered.poll(.noop).failed);
    var again = context.prompt(.warning, "Again", null, &.{.initOk(.newStatic("Yes"))});
    defer again.deinit();
    try f.platform.simulatePromptAnswer("Yes");
    try f.clock.scheduler().run();
    try t.expectEqual(0, again.poll(.noop).ready);
    try f.handle.close(f.cx);
    var missing = context.prompt(.warning, "Closed", null, &.{});
    defer missing.deinit();
    try t.expect(missing.poll(.noop) == .cancelled);
    try f.application.check();
}

const colors = @import("../../color.zig");
const deferred = @import("../../deferred.zig").deferred;

test "PromptKit fallback owns text, paints above deferred content and answers by button index" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    var previous = try f.cx.focusHandle();
    defer previous.deinit();
    try w.focus(&previous, f.cx);
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    var title = "Discard unsaved changes to the document?".*;
    var detail = "This operation cannot be undone.".*;
    var label = "Keep this document open for editing".*;
    var answer = try w.promptLabels(.warning, &title, &detail, &.{ "Cancel", &label, "Cancel" }, f.cx);
    defer answer.deinit();
    @memset(&title, 'x');
    @memset(&detail, 'y');
    @memset(&label, 'z');
    const focus = w.focusedId().?;
    try t.expect(focus != previous.id);
    f.native.simulateAccessibilityActivation();
    f.native.simulateScaleFactorChange(2);
    const behind = (try Div.init(a)).sizeFull().bg(colors.red());
    const scene = try w.draw((try Div.init(a)).sizeFull().child((try deferred(Window, behind)).priority(99)));
    const quads = scene.quads.items;
    // Root and backdrop, a rounded card (center and four strips), and
    // four border strips for each of the three transparent button rows.
    try t.expectEqual(2 + 5 + 4 * 3, quads.len);
    for (quads[7..]) |strip| {
        try t.expectEqual(colors.opaqueGrey(0.2, 0.5), strip.border_color);
        try t.expectEqual(w.scaleFactor(), strip.border_widths.top.value);
    }
    try t.expectEqual(colors.red(), quads[0].background.solid);
    try t.expectEqual(colors.opaqueGrey(0.5, 0.6), quads[1].background.solid);
    try t.expectEqual(w.viewportSize().scale(w.scaleFactor()), quads[1].bounds.size);
    try t.expectEqual(colors.white(), quads[2].background.solid);
    try t.expectEqual(18 * w.remSize().value * w.scaleFactor(), quads[2].bounds.size.width.value);
    try t.expectEqual(quads[1].bounds.center(), quads[2].bounds.center());
    try t.expect(w.isFocused(focus) and w.hasFocus());
    try t.expect(w.wasViewRendered(w.active_prompt.?.view.entityId()));
    const tree = w.tree_update.?;
    const dialog = tree.get(tree.focus).?;
    try t.expectEqual(.alert_dialog, dialog.role);
    try t.expectEqualStrings("Discard unsaved changes to the document?", dialog.label.?);
    try t.expectEqualStrings("This operation cannot be undone.", dialog.description.?);
    try t.expectEqual(3, dialog.children.len);
    for (dialog.children, 0..) |id, i| {
        const button = tree.get(id).?;
        try t.expectEqual(.button, button.role);
        try t.expect(button.supportsAction(.click));
        try t.expectEqualStrings(if (i == 1) "Keep this document open for editing" else "Cancel", button.label.?);
    }
    const target = w.a11y.node_bounds.get(dialog.children[2]).?.center();
    const outside = g.Point(g.Pixels).init(px(1), px(1));
    _ = f.native.simulateInput(.{ .mouse_down = .{ .position = target } });
    _ = f.native.simulateInput(.{ .mouse_up = .{ .position = outside } });
    _ = f.native.simulateInput(.{ .mouse_down = .{ .position = target, .button = .right } });
    _ = f.native.simulateInput(.{ .mouse_up = .{ .position = target, .button = .right } });
    try t.expect(answer.poll(.noop) == .pending);
    _ = f.native.simulateInput(.{ .mouse_move = .{ .position = target } });
    try t.expectEqual(.pointing_hand, w.pointer.cursorStyle().?);
    _ = f.native.simulateInput(.{ .mouse_down = .{ .position = target } });
    try f.frame();
    try t.expect(f.native.simulateInput(.{ .mouse_up = .{ .position = target } }));
    try t.expectEqual(2, answer.poll(.noop).ready);
    try t.expect(w.isFocused(previous.id) and !w.hasActivePrompt());
    try f.frame();
    try t.expectEqual(0, w.scene().quads.items.len);
}

test "PromptKit fallback accessibility invokes real click dispatch and has no implied shortcuts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    var answer = try w.promptLabels(.info, "Options", null, &.{ "ok", "cancel" }, f.cx);
    defer answer.deinit();
    f.native.simulateAccessibilityActivation();
    _ = try w.draw(Window.E.Empty{});
    const tree = w.tree_update.?;
    const dialog = tree.get(tree.focus).?;
    try t.expect(dialog.description == null);
    try t.expectEqualStrings("OK", tree.get(dialog.children[0]).?.label.?);
    for ([_][]const u8{ "enter", "escape", "space" }) |key| {
        _ = f.native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = key } } });
        _ = f.native.simulateInput(.{ .key_up = .{ .keystroke = .{ .key = key } } });
    }
    try t.expect(answer.poll(.noop) == .pending);
    const callbacks = w.a11y.callbacks(null).?;
    var owned = callbacks;
    defer owned.deinit();
    try owned.action(.{ .target_node = dialog.children[1], .action = .click });
    try f.frame();
    try t.expectEqual(1, answer.poll(.noop).ready);
    try t.expect(!w.hasActivePrompt());
    try t.expectEqual(null, w.focusedId());
}

const Custom = struct {
    focus: FocusHandle,
    fail_draw: bool = false,

    pub fn focusHandle(self: *const Custom, _: *const App) FocusHandle {
        return self.focus.clone();
    }
    pub fn deinit(self: *Custom) void {
        self.focus.deinit();
    }

    const Select = struct {
        id: gpui.EntityId,
        pub fn call(self: *const Select, event: *const ClickEvent, w: *Window, cx: *App) !void {
            w.pointer.stopPropagation();
            try cx.emit(self.id, gpui.PromptResponse{ .index = if (event.isKeyboard()) 1 else 0 });
        }
    };

    pub fn render(self: *Custom, _: *Window, cx: *Context(Custom)) !Div {
        if (self.fail_draw) {
            self.fail_draw = false;
            return error.CustomDrawFailed;
        }
        const child = try deferred(Window, (try Div.init(a)).size(px(20)).bg(colors.blue()));
        return (try Div.init(a)).id("choice").trackFocus(&self.focus).bg(colors.white()).onClick(Select{ .id = cx.entityId() }).child(child);
    }

    fn respondTwice(_: *Custom, cx: *Context(Custom)) !void {
        try cx.emit(gpui.PromptResponse{ .index = 87 });
        try cx.emit(gpui.PromptResponse{ .index = 11 });
    }
};

const Builder = struct {
    count: usize = 0,
    fail_build: bool = false,
    fail_draw: bool = false,

    pub fn call(self: *Builder, level: types.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const PromptButton, handle: gpui.PromptHandle, window: *Window, cx: *App) !gpui.RenderablePromptHandle {
        try t.expectEqual(.warning, level);
        try t.expectEqualStrings("Custom?", message);
        try t.expectEqualStrings("Details", detail.?);
        try t.expect(answers[0] == .ok and answers[1].isCancel());
        try t.expectEqualStrings("Abort", answers[1].label().asStr());
        try t.expectError(error.ReentrantPrompt, window.prompt(.info, "nested", null, &.{}, cx));
        self.count += 1;
        if (self.fail_build) return error.BuilderFailed;
        var view = try cx.new(Custom, struct {
            fn make(context: *Context(Custom)) !Custom {
                return .{ .focus = try context.app.focusHandle() };
            }
        }.make);
        errdefer view.deinit();
        if (self.fail_draw) try cx.updateEntity(&view, struct {
            fn fail(value: *Custom, _: *Context(Custom)) void {
                value.fail_draw = true;
            }
        }.fail);
        return handle.withView(view, window, cx);
    }
};

fn showCustom(w: *Window) !gpui.PromptReceiver {
    return w.prompt(.warning, "Custom?", "Details", &.{ .initOk(.newStatic("Save")), .initCancel(.newStatic("Abort")) }, w.app);
}

test "PromptKit custom view is a separate root with deferred paint and keyboard click semantics" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    var builder = Builder{};
    try f.cx.setPromptBuilder(&builder);
    var answer = try showCustom(w);
    defer answer.deinit();
    try t.expectEqual(1, builder.count);
    try t.expect(!f.platform.hasPendingPrompt());
    const underneath = (try deferred(Window, (try Div.init(a)).sizeFull().bg(colors.red()))).priority(99);
    const scene = try w.draw((try Div.init(a)).sizeFull().child(underneath));
    try t.expectEqual(3, scene.quads.items.len);
    try t.expectEqual(colors.red(), scene.quads.items[0].background.solid);
    try t.expectEqual(colors.white(), scene.quads.items[1].background.solid);
    try t.expectEqual(w.viewportSize().scale(w.scaleFactor()), scene.quads.items[1].bounds.size);
    try t.expectEqual(colors.blue(), scene.quads.items[2].background.solid);
    _ = f.native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = "enter" }, .is_held = true } });
    _ = f.native.simulateInput(.{ .key_up = .{ .keystroke = .{ .key = "enter" } } });
    _ = f.native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = "space", .modifiers = .controlKey() } } });
    _ = f.native.simulateInput(.{ .key_up = .{ .keystroke = .{ .key = "space" } } });
    _ = f.native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = "enter" } } });
    w.blur();
    try w.focus(&w.active_prompt.?.focus, f.cx);
    _ = f.native.simulateInput(.{ .key_up = .{ .keystroke = .{ .key = "enter" } } });
    try t.expect(answer.poll(.noop) == .pending);
    _ = f.native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = "space" } } });
    try f.frame();
    try t.expect(f.native.simulateInput(.{ .key_up = .{ .keystroke = .{ .key = "space" } } }));
    try t.expectEqual(1, answer.poll(.noop).ready);
    try t.expect(!w.hasActivePrompt());
    try f.application.check();
}

test "PromptKit failure leaves previous view live, replacement cancels and stale or duplicate responses are inert" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    var builder = Builder{};
    try f.cx.setPromptBuilder(&builder);
    var previous = try f.cx.focusHandle();
    defer previous.deinit();
    try w.focus(&previous, f.cx);
    var first = try showCustom(w);
    defer first.deinit();
    var erased = try w.active_prompt.?.anyView();
    var retained: gpui.Prompt(Custom) = try erased.downcast(Custom);
    defer retained.deinit();
    const initial = w.focusedId().?;
    builder.fail_build = true;
    try t.expectError(error.BuilderFailed, showCustom(w));
    try t.expect(w.isFocused(initial) and first.poll(.noop) == .pending);
    builder.fail_build = false;
    builder.fail_draw = true;
    var second = try showCustom(w);
    defer second.deinit();
    try t.expectEqual(3, builder.count);
    try t.expect(first.poll(.noop) == .cancelled);
    try f.cx.updateEntity(&retained, Custom.respondTwice);
    try t.expect(w.hasActivePrompt() and second.poll(.noop) == .pending);
    try t.expectError(error.CustomDrawFailed, w.draw(Window.E.Empty{}));
    try t.expect(w.hasActivePrompt());
    try f.frame();
    var next = try w.active_prompt.?.anyView();
    var live = try next.downcast(Custom);
    defer live.deinit();
    try f.cx.updateEntity(&live, Custom.respondTwice);
    try t.expectEqual(87, second.poll(.noop).ready);
    try t.expectEqual(error.AlreadyConsumed, second.poll(.noop).failed);
    try t.expect(w.isFocused(previous.id) and !w.hasActivePrompt());
    try f.application.check();
}

test "PromptKit platform decline falls through to the built-in view and empty actions remain unanswered" {
    // TestPlatform supports native prompts. Fail just its FIFO allocation,
    // leaving the separate App allocator available to the GPUI fallback.
    var native_allocator = t.FailingAllocator.init(a, .{});
    var f: Fixture = undefined;
    try f.initWithAllocators(native_allocator.allocator(), a);
    defer f.deinit();
    var context = wc.WindowContext.init(f.cx, f.handle.erase());
    defer context.deinit();
    native_allocator.fail_index = native_allocator.alloc_index;
    var answer = context.prompt(.critical, "", "", &.{});
    native_allocator.fail_index = std.math.maxInt(usize);
    defer answer.deinit();
    try t.expectError(error.OutOfMemory, f.platform.check());
    try t.expect(!f.platform.hasPendingPrompt() and f.window.hasActivePrompt());
    try t.expect(f.window.active_prompt.?.view.entityType().is(gpui.FallbackPromptRenderer));
    try f.frame();
    try t.expect(answer.poll(.noop) == .pending);
    try f.handle.close(f.cx);
    try t.expect(answer.poll(.noop) == .cancelled);
    try f.application.check();
}

test "PromptKit renderer can close its own window and the receiver survives application shutdown" {
    const Close = struct {
        drops: *usize,
        close: bool,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn call(self: *@This(), level: types.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const PromptButton, handle: api.PromptHandle, window: *Window, cx: *App) !api.RenderablePromptHandle {
            if (self.close) window.removeWindow();
            return api.fallbackPromptRenderer(level, message, detail, answers, handle, window, cx);
        }
    };
    var drops: usize = 0;
    var receiver: api.PromptReceiver = .{};
    defer receiver.deinit();
    {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.cx.setPromptBuilder(Close{ .drops = &drops, .close = false });
        try f.cx.setPromptBuilder(Close{ .drops = &drops, .close = true });
        try t.expectEqual(1, drops);
        receiver = try f.window.prompt(.info, "Close", null, &.{}, f.cx);
        try t.expect(!f.handle.isOpen(f.cx));
    }
    try t.expectEqual(2, drops);
    try t.expect(receiver.poll(.noop) == .cancelled);
}

test "PromptKit receiver replacement, wakeup and abandonment leave the UI usable" {
    const Counter = struct {
        const Waker = scheduler.Waker;
        refs: usize = 0,
        wakes: usize = 0,
        fn get(w: Waker) *@This() {
            return @ptrCast(@alignCast(w.context));
        }
        fn clone(w: Waker) Waker {
            get(w).refs += 1;
            return w;
        }
        fn drop(w: Waker) void {
            get(w).refs -= 1;
        }
        fn wake(w: Waker) void {
            get(w).wakes += 1;
        }
        fn waker(self: *@This()) Waker {
            return .{ .context = self, .vtable = &.{ .clone = clone, .wake = wake, .drop = drop } };
        }
    };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    var first = Counter{};
    var second = Counter{};
    var answer = try f.window.prompt(.warning, "Wait", null, &.{}, f.cx);
    defer answer.deinit();
    try t.expect(answer.poll(first.waker()) == .pending);
    try t.expectEqual(1, first.refs);
    try t.expect(answer.poll(second.waker()) == .pending);
    try t.expectEqual(0, first.refs);
    try t.expectEqual(1, second.refs);
    f.window.cancelPrompt();
    try t.expectEqual(1, second.wakes);
    try t.expectEqual(0, second.refs);
    try t.expect(answer.poll(first.waker()) == .cancelled);
    try t.expectEqual(0, first.refs);
    var abandoned = try f.window.promptLabels(.info, "Wait", null, &.{"yes"}, f.cx);
    try t.expect(abandoned.poll(first.waker()) == .pending);
    abandoned.deinit();
    try t.expectEqual(0, first.refs);
    try t.expect(f.window.hasActivePrompt());
    try f.frame();
    const target = f.window.pointer.recordedHitboxes()[1].bounds.center();
    _ = f.native.simulateInput(.{ .mouse_down = .{ .position = target } });
    try t.expect(f.native.simulateInput(.{ .mouse_up = .{ .position = target } }));
    try t.expect(!f.window.hasActivePrompt());
    try t.expectEqual(0, first.wakes);
    try f.application.check();
}

test "PromptKit default offscreen fallback displaces drag preview, restores it and accepts direct input" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = try Window.create(f.cx, f.application.textSystem(), .{ .viewport = .init(px(600), px(400)) });
    defer w.destroy();
    w.pointer.startLocalDrag(try .init(a, @as(u32, 3)));
    _ = try w.draw(Window.E.Empty{});
    try t.expect(w.pointer.drag_preview != null);
    var answer = try w.promptLabels(.warning, "Changes", null, &.{ "yes", "no" }, f.cx);
    defer answer.deinit();
    _ = try w.draw(Window.E.Empty{});
    try t.expect(w.pointer.drag_preview == null and w.pointer.hasActiveDrag());
    try t.expect(!f.window.hasActivePrompt() and !f.platform.hasPendingPrompt());
    w.cancelPrompt();
    try t.expect(answer.poll(.noop) == .cancelled);
    _ = try w.draw(Window.E.Empty{});
    try t.expect(w.pointer.drag_preview != null);
    try t.expect(w.pointer.stopActiveDrag());
    var direct = try w.promptLabels(.info, "Direct", null, &.{"Okay"}, f.cx);
    defer direct.deinit();
    _ = try w.draw(Window.E.Empty{});
    const position = w.pointer.recordedHitboxes()[1].bounds.center();
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = position } });
    const result = try w.dispatchEvent(&.{ .mouse_up = .{ .position = position } });
    try t.expect(!result.propagate);
    try t.expectEqual(0, direct.poll(.noop).ready);
    try f.application.check();
}

test "PromptKit failed binding, invalid UTF-8, reentrancy and async errors preserve the existing prompt" {
    const Reject = struct {
        fn call(level: types.PromptLevel, message: []const u8, detail: ?[]const u8, buttons: []const PromptButton, handle: api.PromptHandle, w: *Window, cx: *App) !api.RenderablePromptHandle {
            var prompt = try api.fallbackPromptRenderer(level, message, detail, buttons, handle, w, cx);
            errdefer prompt.deinit();
            try t.expect(w.isFocused(prompt.focus.id));
            var duplicate = try prompt.anyView();
            var view = try duplicate.downcast(api.FallbackPromptRenderer);
            defer view.deinit();
            try t.expectError(error.PromptAlreadyBound, handle.withView(view, w, cx));
            cx.resetPromptBuilder();
            try t.expectError(error.ReentrantPrompt, w.prompt(.info, "Again", null, &.{}, cx));
            return error.Rejected;
        }
    };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    var first = try w.promptLabels(.warning, "First", null, &.{"Keep"}, f.cx);
    defer first.deinit();
    const original = w.focusedId().?;
    try t.expectError(error.InvalidUtf8, w.promptLabels(.info, "Brief", null, &.{ "An allocated label longer than 23 bytes", "\xff" }, f.cx));
    try t.expectError(error.InvalidUtf8, w.prompt(.info, "\xe0", null, &.{}, f.cx));
    try t.expectError(error.InvalidUtf8, w.prompt(.info, "Title", "\xc0", &.{}, f.cx));
    try f.cx.setPromptBuilder(Reject.call);
    try t.expectError(error.Rejected, w.prompt(.info, "Ignored", null, &.{}, f.cx));
    try t.expect(w.isFocused(original));
    var context = try wc.toAsync(w);
    defer context.deinit();
    var failed = context.prompt(.info, "Rejected", null, &.{});
    defer failed.deinit();
    try t.expect(failed.poll(.noop) == .cancelled);
    try t.expectError(error.Rejected, f.application.check());
    try t.expect(w.isFocused(original) and first.poll(.noop) == .pending);
    w.cancelPrompt();
    try t.expect(first.poll(.noop) == .cancelled);
    try f.application.check();
}

test "PromptKit each allocation failure during presentation rolls back and the builder stays reusable" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = t.FailingAllocator.init(a, .{});
        var f: Fixture = undefined;
        try f.initWithAllocators(a, failing.allocator());
        defer f.deinit();
        const w = f.window;
        var focus = try f.cx.focusHandle();
        defer focus.deinit();
        try w.focus(&focus, f.cx);
        try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
        // Isolate presentation allocations from the enclosing effect flush.
        f.cx.startUpdate();
        failing.fail_index = failing.alloc_index + offset;
        const attempt = w.promptLabels(.info, "An allocated message longer than 23 bytes", "A long explanation for this prompt", &.{ "A long label for this button", "cancel" }, f.cx);
        failing.fail_index = std.math.maxInt(usize);
        f.cx.finishUpdate();
        try f.application.check();
        if (attempt) |value| {
            var answer = value;
            defer answer.deinit();
            try t.expect(!failing.has_induced_failure);
            try t.expect(w.hasActivePrompt());
            w.cancelPrompt();
            try t.expect(answer.poll(.noop) == .cancelled);
            break;
        } else |err| try t.expectEqual(error.OutOfMemory, err);
        try t.expect(!w.hasActivePrompt() and w.isFocused(focus.id));
        var retry = try w.prompt(.warning, "Retry", null, &.{}, f.cx);
        defer retry.deinit();
        try t.expect(w.hasActivePrompt() and !f.platform.hasPendingPrompt());
        w.cancelPrompt();
        try t.expect(w.isFocused(focus.id));
    }
}

test "PromptKit randomized answer indices, replacement, cancellation and resize preserve focus" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.window;
    var previous = try f.cx.focusHandle();
    defer previous.deinit();
    try w.focus(&previous, f.cx);
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    var prng = std.Random.DefaultPrng.init(0x8033604e);
    const random = prng.random();
    const labels = [_][]const u8{ "ok", "cancel", "Other", "cancel", "保存", "more" };
    for (0..64) |_| {
        const count = random.uintLessThan(usize, labels.len) + 1;
        const selected = random.uintLessThan(usize, count);
        const width: f32 = @floatFromInt(400 + random.uintLessThan(usize, 250));
        f.native.simulateResize(.init(px(width), px(500)));
        f.native.simulateScaleFactorChange(if (random.boolean()) 1 else 2);
        var answer = try w.promptLabels(.info, "Message", if (random.boolean()) "Detail" else null, labels[0..count], f.cx);
        defer answer.deinit();
        try f.frame();
        if (random.boolean()) {
            var next = try w.promptLabels(.critical, "Replaced", null, labels[0..count], f.cx);
            try t.expect(answer.poll(.noop) == .cancelled);
            std.mem.swap(api.PromptReceiver, &next, &answer);
            next.deinit();
            try f.frame();
        }
        if (random.uintLessThan(u8, 4) == 0) {
            w.cancelPrompt();
            try t.expect(answer.poll(.noop) == .cancelled);
        } else {
            const hits = w.pointer.recordedHitboxes();
            try t.expectEqual(count + 1, hits.len);
            const point = hits[selected + 1].bounds.center();
            _ = f.native.simulateInput(.{ .mouse_down = .{ .position = point } });
            if (random.boolean()) try f.frame();
            try t.expect(f.native.simulateInput(.{ .mouse_up = .{ .position = point } }));
            try t.expectEqual(selected, answer.poll(.noop).ready);
        }
        try t.expect(!w.hasActivePrompt() and w.isFocused(previous.id));
        try t.expectEqual(error.AlreadyConsumed, answer.poll(.noop).failed);
    }
    try f.application.check();
}

test "PromptKit explicit labels outlive a caller arena and preserve their original role" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    const label = "Ignore changes and leave this document";
    var receiver = blk: {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var action = PromptButton.initCancel(try .init(arena.allocator(), label));
        defer action.deinit();
        break :blk try f.window.prompt(.info, "Close?", null, &.{action}, f.cx);
    };
    defer receiver.deinit();
    var erased = try f.window.active_prompt.?.anyView();
    var entity = try erased.downcast(gpui.FallbackPromptRenderer);
    defer entity.deinit();
    const view = entity.read(f.cx);
    try t.expect(view.actions[0].isCancel());
    try t.expectEqualStrings(label, view.actions[0].label().asStr());
    try f.frame();
    try f.handle.close(f.cx);
    try t.expect(receiver.poll(.noop) == .cancelled);
    // Retaining the entity after window destruction cannot keep the
    // subscription alive or cause a late response to touch a freed window.
    try f.cx.emit(entity.entityId(), api.PromptResponse{ .index = 0 });
    try f.cx.flush();
}

test "PromptKit partial fallback trees release every div, copied string and click callback on allocation failure" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.cx.setPromptBuilder(api.fallbackPromptRenderer);
    var answer = try f.window.promptLabels(.critical, "This title must survive redraw", "The details also have shared storage", &.{ "OK", "The alternative is long enough to allocate" }, f.cx);
    defer answer.deinit();
    var erased = try f.window.active_prompt.?.anyView();
    var view = try erased.downcast(api.FallbackPromptRenderer);
    defer view.deinit();
    const Build = struct {
        fn checkTree(node: *Div) !void {
            try node.check();
            for (node.items.items) |*item| {
                if (try item.downcastMut(Div)) |child| try checkTree(child);
            }
        }

        fn construct(allocator: std.mem.Allocator, w: *Window, handle: *const Entity(api.FallbackPromptRenderer)) !void {
            var cx = Context(api.FallbackPromptRenderer){ .app = w.app, .handle = handle };
            // Borrow the entity's immutable data, isolating tree allocations.
            var borrowed = handle.read(w.app).*;
            borrowed.allocator = allocator;
            var tree = try borrowed.render(w, &cx);
            defer tree.deinit();
            try checkTree(&tree);
        }
    };
    try t.checkAllAllocationFailures(a, Build.construct, .{ f.window, &view });
    try f.frame();
    try t.expect(answer.poll(.noop) == .pending);
}
