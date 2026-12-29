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
