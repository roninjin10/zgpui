const std = @import("std");
const t = std.testing;
const a = t.allocator;
const scheduler = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const sim = @import("../test_platform.zig");
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const gp = @import("../application.zig");
const d = @import("../div.zig");
const px = @import("../geometry.zig").px;
const c = @import("../color.zig");

const Counter = struct {
    count: usize = 0,
    renders: usize = 0,
    fn make(window: *Window, cx: *App) !e.Entity(Counter) {
        try window.setWindowTitle("Counter");
        return cx.create(Counter{});
    }
    pub fn render(self: *Counter, _: *Window, cx: *app.Context(Counter)) !d.Div(Window) {
        self.renders += 1;
        return (try d.div(Window, cx.app.allocator)).id("counter").bg(c.red()).w(px(50)).h(px(50));
    }
    fn increment(self: *Counter, _: *Window, cx: *app.Context(Counter)) usize {
        self.count += 1;
        cx.notify();
        return self.count;
    }
};

test "ApplicationSession launch errors stop the platform and close partially opened windows" {
    const Fail = struct {
        open_window: bool,
        pub fn call(self: *@This(), cx: *App) !void {
            if (self.open_window) _ = try cx.openWindow(.{}, Counter.make);
            return error.LaunchFailed;
        }
    };
    for ([_]bool{ false, true }) |open| {
        var timer = try scheduler.TestRuntime.init(a, t.io, .{});
        defer timer.deinit();
        const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
        defer fg.deinit();
        var host = try sim.TestPlatform.init(a, fg);
        defer host.deinit();
        var application = try gp.Application.init(a, t.io, host.platform());
        defer application.deinit();
        application.setQuitMode(.explicit);
        var start = Fail{ .open_window = open };
        try t.expectError(error.LaunchFailed, application.run(&start));
        // The failed constructor need not pump the simulated dispatcher.
        try t.expect(application.runtime.shutting_down);
        try t.expectEqual(0, application.runtime.windows.count());
        try timer.scheduler().run();
        try application.check();
    }
}

test "ApplicationSession owns platform frames, root state, event wiring and stale handle lifetime" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const Start = struct {
        handle: gp.WindowHandle(Counter) = undefined,
        pub fn call(self: *@This(), cx: *App) !void {
            self.handle = try cx.openWindow(.{ .window_bounds = .{ .windowed = .{ .size = .init(px(400), px(300)) } } }, Counter.make);
            const list = try cx.windows(a);
            defer a.free(list);
            try t.expectEqual(1, list.len);
            try t.expect(list[0].downcast(u32) == null);
            try t.expectEqual(self.handle, list[0].downcast(Counter).?);
            try t.expectEqual(1, (try self.handle.read(cx)).renders);
        }
    };
    var start = Start{};
    try application.run(&start);
    const cx = application.runtime.appContext();
    const handle = start.handle;
    var async_window = gp.AsyncWindowContext.init(cx, handle.erase());
    defer async_window.deinit();
    var native = host.expectWindow(handle.id);
    defer native.deinit();
    try t.expectEqualStrings("Counter", native.title().?);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(1, native.drawCount());
    native.simulateActiveStatusChange(true);
    try t.expect(handle.isActive(cx).?);
    try t.expectEqual(1, try handle.update(cx, Counter.increment));
    try t.expect(native.frameScheduled());
    native.setNextDrawOutcome(.deferred);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(2, (try handle.read(cx)).renders);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(3, native.drawCount());
    try t.expectEqual(2, (try handle.read(cx)).renders);
    native.simulateResize(.init(px(320), px(240)));
    native.simulateScaleFactorChange(2);
    native.simulateAccessibilityActivation();
    native.forceFrame();
    const Probe = struct {
        fn check(_: *const Window.Views.AnyView, window: *Window, _: *App) !void {
            try t.expectEqual(px(320), window.viewportSize().width);
            try t.expectEqual(2, window.scaleFactor());
            try t.expect(window.isA11yActive());
            try t.expectEqual(1, window.scene().quads.items.len);
        }
    };
    try async_window.update(Probe.check);
    native.simulateClose();
    try t.expect(!handle.isOpen(cx));
    try t.expect(host.window(handle.id) == null);
    try t.expectError(error.WindowClosed, async_window.update(Probe.check));
    native.forceFrame();
    try application.check();
}

test "ApplicationSession rolls back open failure and defers removal through a leased update" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    const Fixture = struct {
        fn fail(_: *Window, _: *App) !e.Entity(Counter) {
            return error.CancelledOpen;
        }
        fn closeDuringEdit(counter: *Counter, window: *Window, context: *app.Context(Counter)) !void {
            const handle = window.windowHandle().?.downcast(Counter).?;
            try t.expectError(error.WindowBusy, handle.update(context.app, Counter.increment));
            window.removeWindow();
            try t.expect(!handle.isOpen(context.app));
            counter.count += 1;
            context.notify();
        }
    };
    try t.expectError(error.CancelledOpen, cx.openWindow(.{}, Fixture.fail));
    try t.expectEqual(0, host.state.registered.items.len);
    const handle = try cx.openWindow(.{}, Counter.make);
    var keep = try handle.entity(cx);
    defer keep.deinit();
    try handle.update(cx, Fixture.closeDuringEdit);
    try t.expectEqual(1, keep.read(cx).count);
    try t.expectEqual(0, host.state.registered.items.len);
    const fresh = try cx.openWindow(.{}, Counter.make);
    try t.expect(!handle.isOpen(cx) and fresh.isOpen(cx));
    try t.expectError(error.WindowClosed, handle.read(cx));
    try application.check();
}

fn exerciseLifecycle(allocator: std.mem.Allocator, host: *sim.TestPlatform) !void {
    var application = try gp.Application.init(allocator, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    const handle = try cx.openWindow(.{}, Counter.make);
    try handle.close(cx);
    try application.check();
}

test "ApplicationSession failed creation and first draw leave no dangling platform registrations" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    try t.checkAllAllocationFailures(a, exerciseLifecycle, .{&host});
    try t.expectEqual(0, host.state.registered.items.len);
}

test "ApplicationSession transfers focused text input through frame checkout, composition and blur" {
    const ime = @import("../input.zig");
    const canvas = @import("../canvas.zig");
    const focus = @import("../focus.zig");
    const Range = ime.UTF16Range;
    const Editor = struct {
        const Model = @This();
        focus_handle: focus.FocusHandle,
        marked: ?Range = null,
        text: [8]u8 = @splat(0),
        len: usize = 0,
        releases: usize = 0,

        const View = struct {
            model: *Model,
            pub fn render(self: *@This(), _: *Window, cx: *app.Context(@This())) !canvas.Canvas(Window, void) {
                return canvas.canvas(Window, cx.app.allocator, prepare, self.model);
            }
            fn prepare(_: ime.Bounds, _: *Window, _: *App) void {}
        };

        const Field = struct {
            model: *Model,
            pub fn selectedTextRange(self: *@This(), _: bool, _: *Window, _: *App) ?ime.UTF16Selection {
                return .{ .range = .caret(self.model.len) };
            }
            pub fn markedTextRange(self: *@This(), _: *Window, _: *App) ?Range {
                return self.model.marked;
            }
            pub fn textForRange(self: *@This(), alloc: std.mem.Allocator, range: Range, _: *?Range, _: *Window, _: *App) std.mem.Allocator.Error!?[]u8 {
                return try alloc.dupe(u8, self.model.text[range.start..range.end]);
            }
            pub fn replaceTextInRange(self: *@This(), _: ?Range, value: []const u8, w: *Window, _: *App) std.mem.Allocator.Error!void {
                @memcpy(self.model.text[0..value.len], value);
                self.model.len = value.len;
                self.model.marked = null;
                w.notifyTextInputChanged(&self.model.focus_handle);
            }
            pub fn replaceAndMarkTextInRange(self: *@This(), r: ?Range, value: []const u8, _: ?Range, w: *Window, cx: *App) std.mem.Allocator.Error!void {
                try self.replaceTextInRange(r, value, w, cx);
                self.model.marked = .init(0, value.len);
            }
            pub fn unmarkText(self: *@This(), _: *Window, _: *App) void {
                self.model.marked = null;
            }
            pub fn boundsForRange(_: *@This(), _: Range, _: *Window, _: *App) ?ime.Bounds {
                return .{ .size = .init(px(3), px(12)) };
            }
            pub fn characterIndexForPoint(_: *@This(), _: ime.Point, _: *Window, _: *App) ?usize {
                return 0;
            }
            pub fn prefersImeForPrintableKeys(_: *@This(), _: *Window, _: *App) bool {
                return true;
            }
            pub fn deinit(self: *@This()) void {
                self.model.releases += 1;
            }
        };
        pub fn call(self: *@This(), _: ime.Bounds, _: void, w: *Window, cx: *App) !void {
            try w.handleInput(&self.focus_handle, try .init(cx.allocator, Field{ .model = self }));
        }
        fn blur(_: *View, w: *Window, _: *app.Context(View)) void {
            w.blur();
        }
        const Builder = struct {
            model: *Model,
            pub fn call(self: *@This(), w: *Window, cx: *App) !e.Entity(View) {
                try w.focus(&self.model.focus_handle, cx);
                return cx.create(View{ .model = self.model });
            }
        };
    };

    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    var editor = Editor{ .focus_handle = try cx.focusHandle() };
    defer editor.focus_handle.deinit();
    var builder = Editor.Builder{ .model = &editor };
    const handle = try cx.openWindow(.{}, &builder);
    var native = host.expectWindow(handle.id);
    defer native.deinit();
    try t.expectEqual(ime.TextInputStateChange.focus_gained, native.textInputStateChanges()[0]);
    const owned = native.takeInputHandler().?;
    const field = owned.get(Window.PlatformInputHandler).?;
    try t.expect(field.queryAcceptsFocusedTextInput());
    try t.expect(field.queryPrefersImeForPrintableKeys());
    var key = try @import("../keystroke.zig").Keystroke.parse(a, "x");
    defer key.deinit(a);
    try t.expect(field.queryPrefersImeForKeystroke(&key));
    if (comptime @import("builtin").os.tag == .macos) {
        const Input = @import("../macos_window.zig").InputHandler;
        var bridged = Input.fromBox(owned.allocator, field);
        try t.expect(bridged.releaseBox(u8) == null);
        try t.expect(bridged.releaseBox(Window.PlatformInputHandler) == field);
    }
    try field.replaceAndMarkTextInRange(null, "test", .caret(4));
    try t.expectEqual(Range.init(0, 4), field.markedTextRange().?);
    try t.expectEqual(Range.caret(4), field.selectedTextRange(false).?.range);
    field.unmarkText();
    try t.expect(field.markedTextRange() == null);
    try t.expectEqualStrings("test", editor.text[0..editor.len]);
    try t.expectEqual(ime.TextInputStateChange.content_changed, native.textInputStateChanges()[1]);
    native.setInputHandler(owned);
    try handle.update(cx, Editor.blur);
    native.forceFrame();
    try t.expect(native.takeInputHandler() == null);
    try t.expectEqual(ime.TextInputStateChange.focus_lost, native.textInputStateChanges()[2]);
    try t.expectEqual(2, editor.releases);
    try application.check();
}

test "ApplicationSession shares providers and denies SVG work after text shutdown" {
    const asset = @import("../assets.zig");
    const loader = @import("../image_loader.zig");
    const Icons = struct {
        const icon = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"3\"><rect width=\"2\" height=\"3\" fill=\"red\"/></svg>";
        pub fn load(_: *const @This(), name: []const u8) !?asset.AssetBytes {
            if (std.mem.eql(u8, name, "red.svg")) return .fromBorrowed(icon);
            return null;
        }
        pub fn list(_: *const @This(), _: []const u8) !asset.AssetList {
            return .fromBorrowed(&.{});
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var saved: loader.Services = undefined;
    {
        var application = try gp.Application.initWithOptions(a, t.io, host.platform(), .{
            .asset_source = .init(&Icons{}),
            .accessibility_force_disabled = true,
            .clipboard_image_preferences = &.{asset.ImageFormat.PNG},
        });
        defer application.deinit();
        const cx = application.runtime.appContext();
        const handle = try cx.openWindow(.{}, Counter.make);
        try t.expect((try handle.erase().resolve(cx)).window.a11y.adapter == null);
        try t.expect(cx.fileSystem() != null);
        try t.expect(cx.httpClient() == null);
        try cx.setHttpClient(null);
        try cx.setImageDecoder(cx.imageDecoder());
        try t.expect(try cx.assetSource().load("missing") == null);
        var doc = (try cx.svgRenderer().resolve("red.svg", .embedded)).?;
        defer doc.deinit();
        var rendered = try cx.svgRenderer().renderParsed(&doc, 1.0);
        defer rendered.deinit();
        // GPUI rasterizes at twice the requested scale on both axes.
        try t.expectEqual(@as(f32, 2), rendered.scale_factor);
        try t.expectEqual(4 * 6 * 4, rendered.asBytes(0).?.len);
        try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, rendered.asBytes(0).?[0..4]);
        saved = cx.global(loader.Services).clone();
    }
    defer saved.deinit();
    try t.expectError(error.Cancelled, saved.renderSingleFrame(Icons.icon, 1));
}

test "ApplicationSession application menu and keyboard share active window, shortcuts, actions and chord timer" {
    const actions = @import("../action.zig");
    const keys = @import("../keystroke.zig");
    const menu = @import("../menu.zig");
    const Binding = @import("../keymap.zig").KeyBinding;
    const Command = actions.UnitAction("test::Command");
    const command = actions.Action.unit("test::Command");
    const other = actions.Action.unit("test::Chord");
    const Log = struct {
        count: usize = 0,
        pub fn call(self: *@This(), _: *const Command, _: *App) void {
            self.count += 1;
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var log = Log{};
    {
        var application = try gp.Application.init(a, t.io, host.platform());
        defer application.deinit();
        const cx = application.runtime.appContext();
        try cx.onAction(Command, &log);
        var once = try Binding.init(a, "ctrl-k", command, null);
        defer once.deinit(a);
        var twice = try Binding.init(a, "ctrl-k ctrl-s", other, null);
        defer twice.deinit(a);
        try cx.bindKeys(&.{ once, twice });
        try t.expect(cx.getMenus() == null);
        {
            var top = try menu.Menu.init(a, "Test");
            defer top.deinit(a);
            var item = try menu.MenuItem.initAction(a, "Execute", command);
            defer item.deinit(a);
            try top.setItems(a, &.{item});
            try cx.setMenus(&.{top});
            try cx.setMenus(cx.getMenus().?);
        }
        try t.expectEqualStrings("Test", cx.getMenus().?[0].name.asStr());
        host.simulateMenuAction(&command);
        try t.expectEqual(1, log.count);
        const handle = try cx.openWindow(.{}, Counter.make);
        var native = host.expectWindow(handle.id);
        defer native.deinit();
        try host.setActiveWindow(handle.id);
        try timer.scheduler().run();
        var state = (try host.menuCommandState(a, &command)).?;
        defer state.deinit(a);
        try t.expect(state.enabled and state.binding != null);
        host.simulateMenuAction(&command);
        try t.expectEqual(2, log.count);
        var stroke = try keys.Keystroke.parse(a, "ctrl-k");
        defer stroke.deinit(a);
        const event = @import("../interactive.zig").PlatformInput{ .key_down = .{ .keystroke = stroke } };
        const w = (try handle.erase().resolve(cx)).window;
        try t.expect(native.simulateInput(event));
        try t.expect(w.hasPendingKeystrokes());
        try timer.scheduler().advanceClock(.fromMilliseconds(999));
        try t.expectEqual(2, log.count);
        try timer.scheduler().advanceClock(.fromMilliseconds(1));
        try t.expectEqual(3, log.count);
        try t.expect(!w.hasPendingKeystrokes());
        try t.expect(native.simulateInput(event));
        host.simulateMenuOpen();
        try t.expect(!w.hasPendingKeystrokes());
        try timer.scheduler().advanceClock(.fromMilliseconds(1001));
        try t.expectEqual(3, log.count);
        try t.expect(native.simulateInput(event));
        try handle.close(cx);
        try timer.scheduler().advanceClock(.fromMilliseconds(1001));
        try t.expectEqual(3, log.count);
        try application.check();
    }
    try t.expect(try host.menuCommandState(a, &command) == null);
    host.simulateMenuAction(&command);
    try t.expectEqual(3, log.count);
}

test "ApplicationSession replacement menu hooks survive older application shutdown" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var old = try gp.Application.init(a, t.io, host.platform());
    var current = gp.Application.init(a, t.io, host.platform()) catch |err| {
        old.deinit();
        return err;
    };
    defer current.deinit();
    old.deinit();
    const action = @import("../action.zig").Action.unit("test::Ignored");
    var state = (try host.menuCommandState(a, &action)).?;
    defer state.deinit(a);
    try t.expect(!state.enabled);
}

test "ApplicationSession native services preserve ownership and settings through window creation" {
    const Clip = @import("../clipboard.zig").ClipboardItem;
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    t.refAllDecls(App);
    cx.setName("test-app");
    try t.expectEqualStrings("test-app", cx.getName().?);
    try t.expect(cx.isTest());
    try t.expect(cx.textSystem() == &application.runtime.text_system);
    try t.expectEqual(host.platformInfo(), cx.platformInfo());
    try t.expectEqualStrings("gpui.keyboard.example", cx.keyboardLayout().id);
    try t.expectEqual(@as(f32, 1), cx.textScaleFactor());
    cx.writeClipboard(.standard, try Clip.newString(a, "synthetic"));
    var value = cx.readClipboard(.standard).?;
    defer value.deinit();
    const plain = (try value.text(a)).?;
    defer a.free(plain);
    try t.expectEqualStrings("synthetic", plain);
    try t.expect((try cx.windowStack(a)) == null);
    cx.setQuitMode(.explicit);
    cx.setCursorHideMode(.never);
    cx.setTextRenderingMode(.grayscale);
    const handle = try cx.openWindow(.{}, Counter.make);
    const w = (try handle.erase().resolve(cx)).window;
    try t.expectEqual(.never, w.keyboard.cursor_hide_mode);
    try t.expectEqual(.grayscale, w.sprite_options.text_rendering_mode);
    cx.setCursorHideMode(.on_typing);
    cx.setTextRenderingMode(.subpixel);
    try t.expectEqual(.on_typing, w.keyboard.cursor_hide_mode);
    try t.expectEqual(.subpixel, w.sprite_options.text_rendering_mode);
    try t.expect(w.dirty);
    try handle.close(cx);
    try application.check();
}

test "ApplicationSession display deltas, event lifetimes, and release of replaced routes" {
    const pt = @import("../platform_types.zig");
    const Log = struct {
        count: usize = 0,
        fn display(event: pt.DisplayEvent, cx: *App) !void {
            const log = try cx.globalMut(@This());
            switch (log.count) {
                0 => {
                    try t.expectEqual(pt.DisplayId.init(72), event.added);
                    try t.expect(cx.knowsDisplay(event.added));
                },
                1 => {
                    try t.expect(event.changed.changes.refresh_interval);
                    try t.expect(!event.changed.changes.bounds);
                    try t.expectEqual(std.Io.Duration.fromMilliseconds(19), cx.displayRefreshInterval(event.changed.id).?);
                },
                2 => {
                    try t.expectEqual(pt.DisplayId.init(72), event.removed);
                    try t.expect(!cx.knowsDisplay(event.removed));
                },
                else => return error.ExtraDisplayEvent,
            }
            log.count += 1;
        }
        fn didReopen(cx: *App) !void {
            (try cx.globalMut(@This())).count += 1;
        }
        fn didChange(phase: pt.AppLifecyclePhase, cx: *App) !void {
            try t.expectEqual(.inactive, phase);
            try didReopen(cx);
        }
        fn didRespond(reply: pt.SystemNotificationResponse, cx: *App) !void {
            try t.expectEqualStrings("hello", reply.tag.asStr());
            try didReopen(cx);
        }
        pub fn call(self: *@This(), urls: []const []const u8) !void {
            try t.expectEqual(2, urls.len);
            try t.expectEqualStrings("gpui:test", urls[1]);
            self.count += 1;
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var log = Log{};
    var older = try gp.Application.init(a, t.io, host.platform());
    var old_route = try older.onOpenUrls(&log);
    defer old_route.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    const cx = application.runtime.appContext();
    try cx.setGlobal(Log{});
    var display = try cx.observeDisplays(Log.display);
    defer display.deinit();
    var urls = try application.onOpenUrls(&log);
    defer urls.deinit();
    var lifecycle_sub = try cx.onAppLifecycle(Log.didChange);
    defer lifecycle_sub.deinit();
    var reopen = try application.onReopen(Log.didReopen);
    defer reopen.deinit();
    var notification = try cx.onSystemNotificationResponse(Log.didRespond);
    defer notification.deinit();
    var memory = try cx.onMemoryWarning(Log.didReopen);
    older.deinit();
    try host.simulateDisplayAdded(.init(72), .fromMilliseconds(16));
    try host.simulateDisplayRefreshIntervalChange(.init(72), .fromMilliseconds(19));
    try host.simulateDisplayRefreshIntervalChange(.init(72), .fromMilliseconds(19));
    host.simulateDisplayRemoved(.init(72));
    host.simulateDisplayRemoved(.init(72));
    host.simulateOpenUrls(&.{ "file:///tmp/test", "gpui:test" });
    host.simulateReopen();
    host.simulateAppLifecycle(.inactive);
    host.simulateMemoryWarning();
    memory.deinit();
    host.simulateMemoryWarning();
    host.simulateSystemNotificationResponse(.{ .tag = .newStatic("hello") });
    try application.check();
    try t.expectEqual(7, cx.global(Log).count);
    try t.expectEqual(1, log.count);
    application.deinit();
    host.simulateReopen();
    host.simulateOpenUrls(&.{ "again", "gpui:test" });
    try t.expectEqual(1, log.count);
}

test "ApplicationSession restart consumes owned arguments after observers, then clears them" {
    const Before = struct {
        fn change(cx: *App) !void {
            try cx.setRestartPath("new-binary");
            cx.restart();
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    var respond = try host.expectRestart();
    defer respond.deinit();
    var observe = try cx.onAppRestart(Before.change);
    try cx.setRestartPath("old");
    var scratch = "original".*;
    try cx.setRestartArguments(&.{ "--config", &scratch });
    @memset(&scratch, 0);
    cx.restart();
    observe.deinit();
    try timer.scheduler().run();
    var actual = respond.poll(.noop).ready;
    defer actual.deinit();
    try t.expectEqualStrings("new-binary", actual.path.?.bytes);
    try t.expectEqualStrings("original", actual.arguments.items[1].bytes);
    var next = try host.expectRestart();
    defer next.deinit();
    cx.restart();
    try timer.scheduler().run();
    var clear = next.poll(.noop).ready;
    defer clear.deinit();
    try t.expect(clear.path == null and clear.arguments.items.len == 0);
    try host.check();
    try application.check();
}

test "ApplicationSession close handlers can open a replacement and native quit waits for futures once" {
    const Log = struct {
        window: gp.WindowHandle(Counter) = undefined,
        quits: usize = 0,
        fn close(cx: *App, id: @import("../platform_types.zig").WindowId) !void {
            const log = try cx.globalMut(@This());
            try t.expectEqual(log.window.id, id);
            try t.expect(!log.window.isOpen(cx));
            log.window = try cx.openWindow(.{}, Counter.make);
        }
        fn quit(cx: *App) !scheduler.Timer {
            const log = try cx.globalMut(@This());
            try t.expect(log.window.isOpen(cx));
            log.quits += 1;
            return cx.runtime.?.foreground.inner.timer(.fromMilliseconds(20));
        }
        fn waitBriefly(_: *App) scheduler.Yield {
            return .{ .remaining = 3 };
        }
        fn read(_: *const App) void {}
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.last_window_closed);
    const cx = application.runtime.appContext();
    const first = try cx.openWindow(.{}, Counter.make);
    try cx.setGlobal(Log{ .window = first });
    var closed = try cx.onWindowClosed(Log.close);
    defer closed.deinit();
    var quit = try cx.onAppQuit(Log.quit);
    defer quit.deinit();
    var second = try cx.onAppQuit(Log.waitBriefly);
    defer second.deinit();
    try first.close(cx);
    try timer.scheduler().run();
    try t.expect(!application.runtime.shutting_down);
    try t.expect(cx.global(Log).window.isOpen(cx));
    var handle = application.handle();
    defer handle.deinit();
    cx.quit();
    try timer.scheduler().run();
    try application.check();
    try t.expectEqual(1, cx.global(Log).quits);
    try t.expectEqual(0, application.runtime.windows.count());
    try handle.tryRead(Log.read);
    try t.expectError(error.Quitting, cx.openWindow(.{}, Counter.make));
    try application.shutdown();
    try t.expectEqual(1, cx.global(Log).quits);
}

test "ApplicationSession shutdown enforces a shared deadline and releases timed out work" {
    const Pending = struct {
        pub const Output = void;
        dropped: *usize,
        pub fn poll(_: *@This(), _: scheduler.Waker) scheduler.Poll(void) {
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.dropped.* += 1;
        }
        fn wait(cx: *App) !@This() {
            return .{ .dropped = try cx.globalMut(usize) };
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    try cx.setGlobal(@as(usize, 0));
    var first = try cx.onAppQuit(Pending.wait);
    defer first.deinit();
    var second = try cx.onAppQuit(Pending.wait);
    defer second.deinit();
    cx.startUpdate();
    try t.expectError(error.Borrowed, application.shutdown());
    cx.finishUpdate();
    // TestScheduler uses a deterministic poll budget. Parking with no
    // pending timers exhausts it without advancing its virtual clock.
    timer.scheduler().setTimeoutTicks(.{ .min = 32, .max = 32 });
    try t.expectError(error.ShutdownTimeout, application.shutdown());
    try t.expectEqual(2, cx.global(usize).*);
    try t.expectEqual(200, gp.SHUTDOWN_TIMEOUT.toMilliseconds());
}

test "ApplicationSession embedded host follows strong handles and supports launch-time displays" {
    const Probe = struct {
        fn launch(cx: *App) !void {
            try t.expect(cx.knowsDisplay(.init(88)));
        }
        fn read(_: *const App) void {}
        pub fn call(self: *@This(), cx: *App) !void {
            const fg = try self.handle.foregroundExecutor();
            defer fg.deinit();
            const bg = try self.handle.backgroundExecutor();
            defer bg.deinit();
            try t.expect(try self.handle.textSystem() == cx.textSystem());
            try t.expectError(error.Borrowed, self.handle.openWindow(.{}, Counter.make));
            self.handle.deinit();
            try t.expect(self.view.isOpen(cx));
        }
        handle: app.ApplicationHandle,
        view: gp.WindowHandle(Counter),
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    try host.connectDisplay(.init(88), null);
    var first = try application.runEmbedded(Probe.launch);
    var weak = first.toAsync();
    defer weak.deinit();
    var probe = Probe{ .handle = first.clone(), .view = try first.openWindow(.{}, Counter.make) };
    first.deinit();
    try probe.handle.tryUpdate(&probe);
    try t.expectError(error.Released, weak.tryRead(Probe.read));
    try t.expectError(error.Released, weak.openWindow(.{}, Counter.make));
}

test "ApplicationSession public window geometry follows insets, visual viewport, native state and input" {
    std.testing.refAllDecls(@import("../window/services.zig"));
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    const handle = try cx.openWindow(.{ .is_resizable = false, .window_bounds = .{ .windowed = .{ .size = .init(px(300), px(240)) } } }, Counter.make);
    var native = host.expectWindow(handle.id);
    defer native.deinit();
    const w = (try handle.erase().resolve(cx)).window;
    try t.expectEqual(handle.id, w.windowId().?);
    try t.expect(!w.isResizable() and w.isMinimizable());
    try t.expectEqualStrings("Counter", w.windowTitle());
    try t.expectEqual(px(300), w.bounds().size.width);
    try t.expect(!w.isMaximized() and !w.isFullscreen());
    w.setRemSize(px(18));
    try t.expectEqual(px(18), w.remSize());
    native.simulateAppearanceChange(.dark);
    try t.expectEqual(.dark, w.appearance());
    native.simulateVisibilityChange(.hidden);
    try t.expect(!w.isVisible());
    native.simulateVisibilityChange(.visible);
    try t.expect(w.isVisible());
    native.simulateInsetsChange(.{ .safe_area = .{ .top = px(12), .left = px(-2), .bottom = px(16) }, .ime = .{ .bottom = px(80) } });
    native.simulateVisualViewportChange(.init(.init(px(5), px(3)), .init(px(270), px(220))));
    const area = w.fullyVisibleBounds();
    try t.expectEqual(px(5), area.origin.x);
    try t.expectEqual(px(12), area.origin.y);
    try t.expectEqual(px(270), area.size.width);
    try t.expectEqual(px(148), area.size.height);
    native.simulateInsetsChange(.{ .ime = .{ .bottom = px(320), .left = px(401) } });
    try t.expectEqual(px(0), w.fullyVisibleBounds().size.width);
    try t.expectEqual(px(0), w.fullyVisibleBounds().size.height);
    w.capturePointer(.FIRST);
    try t.expectEqual(0, w.capturedHitbox().?.value);
    w.releasePointer();
    try t.expect(w.capturedHitbox() == null);
    w.setModifiers(.{ .shift = true });
    try t.expect(w.modifiers().shift);
    w.setTouchPredictionEnabled(false);
    try t.expect(!w.touchPredictionEnabled());
    w.setTouchPredictionEnabled(true);
    try t.expect(w.touchPredictionEnabled());
    try host.simulateDisplayAdded(.init(57), .fromMilliseconds(16));
    try native.simulateMoveToDisplay(.init(57));
    try t.expectEqual(57, w.display().?.id().toU64());
    try host.simulateDisplayRefreshIntervalChange(.init(57), .fromMilliseconds(8));
    try t.expectEqual(std.Io.Duration.fromMilliseconds(8), w.refreshInterval().?);
    try w.toggleFullscreen();
    try timer.scheduler().run();
    try t.expect(w.isFullscreen());
    try w.toggleFullscreen();
    try timer.scheduler().run();
    try t.expect(!w.isFullscreen());
    try application.check();
}

test "ApplicationSession keystroke interceptors precede dispatch and observers see the resolved action" {
    const actions = @import("../action.zig");
    const Binding = @import("../keymap.zig").KeyBinding;
    const Event = @import("../window_keyboard.zig").KeystrokeEvent;
    const Command = actions.UnitAction("example::Run");
    const Listener = struct {
        calls: usize = 0,
        observed: usize = 0,
        intercepted: usize = 0,
        pub fn call(self: *@This(), _: *const Command, _: *App) void {
            self.calls += 1;
        }
        fn observe(event: *const Event, w: *Window, cx: *App) !void {
            const self = try cx.globalMut(@This());
            try t.expect(w.app == cx and event.action != null);
            try t.expectEqualStrings("example::Run", event.action.?.definition.name);
            self.observed += 1;
        }
        fn intercept(event: *const Event, _: *Window, cx: *App) !void {
            const self = try cx.globalMut(@This());
            try t.expect(event.action == null);
            self.intercepted += 1;
            cx.stopPropagation();
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    try cx.setGlobal(Listener{});
    var listener = Listener{};
    try cx.onAction(Command, &listener);
    const action = actions.Action.unit("example::Run");
    var binding = try Binding.init(a, "ctrl-j", action, null);
    defer binding.deinit(a);
    try cx.bindKeys(&.{binding});
    const handle = try cx.openWindow(.{}, Counter.make);
    const w = (try handle.erase().resolve(cx)).window;
    try host.setActiveWindow(handle.id);
    try timer.scheduler().run();
    var stroke = try @import("../keystroke.zig").Keystroke.parse(a, "ctrl-j");
    defer stroke.deinit(a);
    var intercept = try cx.interceptKeystrokes(Listener.intercept);
    var observer = try cx.observeKeystrokes(Listener.observe);
    defer observer.deinit();
    try t.expect(try w.dispatchKeystroke(stroke));
    try t.expectEqual(1, cx.global(Listener).intercepted);
    try t.expectEqual(0, cx.global(Listener).observed);
    try t.expectEqual(0, listener.calls);
    intercept.deinit();
    try t.expect(try w.dispatchKeystroke(stroke));
    try t.expectEqual(1, cx.global(Listener).observed);
    try t.expectEqual(1, listener.calls);
    const bindings = try w.bindingsForAction(a, action);
    defer a.free(bindings);
    try t.expectEqual(1, bindings.len);
    try t.expect(bindings[0] == try w.highestPrecedenceBindingForAction(action));
    try application.check();
}

test "ApplicationSession window changes, subscription cancellation and replaceable close veto" {
    const types = @import("../platform.zig").types;
    const Listener = struct {
        visibility: usize = 0,
        appearance: usize = 0,
        insets: usize = 0,
        display: usize = 0,
        fn visible(value: types.WindowVisibility, w: *Window, cx: *App) !void {
            try t.expect(value == .hidden and !w.isVisible());
            (try cx.globalMut(@This())).visibility += 1;
        }
        fn changed(_: *Window, cx: *App) !void {
            (try cx.globalMut(@This())).appearance += 1;
        }
        fn safe(value: types.WindowInsets, _: *Window, cx: *App) !void {
            try t.expectEqual(px(9), value.ime.bottom);
            (try cx.globalMut(@This())).insets += 1;
        }
        fn moved(w: *Window, cx: *App) !void {
            try t.expectEqual(78, w.display().?.id().toU64());
            (try cx.globalMut(@This())).display += 1;
        }
        fn veto(w: *Window, _: *App) !bool {
            try w.onWindowShouldClose(accept);
            return error.SaveFailed;
        }
        fn accept(_: *Window, _: *App) bool {
            return true;
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    try cx.setGlobal(Listener{});
    const handle = try cx.openWindow(.{}, Counter.make);
    var native = host.expectWindow(handle.id);
    defer native.deinit();
    const w = (try handle.erase().resolve(cx)).window;
    var v = try w.observeWindowVisibility(Listener.visible);
    var appearance = try w.observeWindowAppearance(Listener.changed);
    defer appearance.deinit();
    var button = try w.observeButtonLayoutChanged(Listener.changed);
    defer button.deinit();
    var insets = try w.observeInsets(Listener.safe);
    defer insets.deinit();
    var display = try w.observeWindowDisplay(Listener.moved);
    defer display.deinit();
    native.simulateVisibilityChange(.hidden);
    native.simulateVisibilityChange(.hidden);
    v.deinit();
    native.simulateVisibilityChange(.visible);
    native.simulateAppearanceChange(.dark);
    native.simulateInsetsChange(.{ .ime = .{ .bottom = px(9) } });
    try host.simulateDisplayAdded(.init(78), .fromMilliseconds(16));
    try native.simulateMoveToDisplay(.init(78));
    try host.simulateDisplayRefreshIntervalChange(.init(78), .fromMilliseconds(8));
    try t.expectEqual(Listener{ .visibility = 1, .appearance = 1, .insets = 1, .display = 2 }, cx.global(Listener).*);
    try application.check();
    try w.onWindowShouldClose(Listener.veto);
    try t.expect(!native.simulateShouldClose());
    try t.expectError(error.SaveFailed, application.check());
    try t.expect(native.simulateShouldClose());
    try application.check();
}

test "ApplicationSession app propagation reaches window listeners and a direct simulated key can close its host" {
    const input = @import("../interactive.zig");
    const View = struct {
        fn make(_: *Window, cx: *App) !e.Entity(@This()) {
            return cx.create(@This(){});
        }
        fn down(_: *const input.MouseDownEvent, w: *Window, cx: *App) void {
            w.preventDefault();
            cx.stopPropagation();
        }
        fn key(_: *const @import("../window_keyboard.zig").KeystrokeEvent, w: *Window, cx: *App) void {
            cx.stopPropagation();
            w.removeWindow();
        }
        pub fn render(_: *@This(), _: *Window, cx: *app.Context(@This())) !d.Div(Window) {
            return (try d.div(Window, cx.app.allocator)).sizeFull().onMouseDown(.left, down);
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var platform = try sim.TestPlatform.init(a, fg);
    defer platform.deinit();
    var application = try gp.Application.init(a, t.io, platform.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    const handle = try cx.openWindow(.{}, View.make);
    try platform.setActiveWindow(handle.id);
    try timer.scheduler().run();
    const w = (try handle.erase().resolve(cx)).window;
    const result = try w.dispatchEvent(&.{ .mouse_down = .{ .position = .init(px(4), px(4)) } });
    try t.expect(!result.propagate and result.default_prevented);
    try t.expect(cx.active_propagation == null);
    var intercept = try cx.interceptKeystrokes(View.key);
    defer intercept.deinit();
    var stroke = try @import("../keystroke.zig").Keystroke.parse(a, "k");
    defer stroke.deinit(a);
    try t.expect(try w.dispatchKeystroke(stroke));
    try t.expect(!handle.erase().isOpen(cx) and cx.active_propagation == null);
    try application.check();
}

test "ApplicationSession native menus own temporary labels throughout the snapshot" {
    const menu = @import("../menu.zig");
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();

    const label = "Localized menu label with enough bytes to require runtime storage";
    var storage: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const scratch = fixed.allocator();
    {
        const name = try scratch.dupe(u8, label);
        var top = try menu.Menu.init(scratch, name);
        defer top.deinit(scratch);
        var command = try menu.MenuItem.initAction(scratch, name, @import("../action.zig").Action.noAction());
        defer command.deinit(scratch);
        var system = try menu.MenuItem.osSubmenu(scratch, name, .services);
        defer system.deinit(scratch);
        var child = menu.MenuItem{ .submenu = try .init(scratch, name) };
        defer child.deinit(scratch);
        try child.submenu.setItems(scratch, &.{ command, system });
        try top.setItems(scratch, &.{child});
        try cx.setMenus(&.{top});
    }

    const installed = &cx.getMenus().?[0];
    const sub = &installed.items[0].submenu;
    const labels = [_][]const u8{ installed.name.asStr(), sub.name.asStr(), sub.items[0].action.name.asStr(), sub.items[1].system_menu.name.asStr() };
    for (labels) |text| {
        const address = @intFromPtr(text.ptr);
        try t.expect(address < @intFromPtr(&storage) or address >= @intFromPtr(&storage) + storage.len);
    }
    fixed.reset();
    @memset(&storage, 0xcd);
    for (labels) |text| try t.expectEqualStrings(label, text);
    try cx.setMenus(cx.getMenus().?);
    try t.expectEqualStrings(label, cx.getMenus().?[0].items[0].submenu.items[1].system_menu.name.asStr());
}

test "ApplicationSession native menus decline a stale active window after close" {
    const actions = @import("../action.zig");
    const Command = actions.UnitAction("test::CloseMenu");
    const command = comptime actions.Action.unit("test::CloseMenu");
    const Log = struct {
        hits: usize = 0,
        pub fn call(self: *@This(), _: *const Command, _: *App) void {
            self.hits += 1;
        }
    };
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    var log = Log{};
    try cx.onAction(Command, &log);
    const handle = try cx.openWindow(.{}, Counter.make);
    var native = host.expectWindow(handle.id);
    defer native.deinit();
    try host.setActiveWindow(handle.id);
    try timer.scheduler().run();
    native.simulateClose();
    try t.expect(!handle.isOpen(cx));
    try timer.scheduler().run();

    // A native menu may run before the platform reports deactivation.
    try host.setActiveWindow(handle.id);
    var stale = try host.menuCommandState(a, &command);
    defer if (stale) |*state| state.deinit(a);
    host.simulateMenuAction(&command);
    try t.expectEqual(0, log.hits);
    try t.expect(stale == null);
    // General availability checks still include global action listeners.
    try t.expect(cx.isActionAvailable(command));

    try host.setActiveWindow(null);
    var global = (try host.menuCommandState(a, &command)).?;
    defer global.deinit(a);
    try t.expect(global.enabled);
    host.simulateMenuAction(&command);
    try t.expectEqual(1, log.hits);
    try timer.scheduler().run();

    // Also cover the interval before the leased host can be unregistered.
    const closing = try cx.openWindow(.{}, Counter.make);
    try host.setActiveWindow(closing.id);
    try timer.scheduler().run();
    try closing.update(cx, struct {
        fn remove(_: *Counter, window: *Window, context: *app.Context(Counter)) void {
            window.removeWindow();
            context.app.dispatchAction(command);
        }
    }.remove);
    try t.expect(!closing.isOpen(cx));
    try t.expectEqual(1, log.hits);
    try application.check();
}
