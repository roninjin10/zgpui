const std = @import("std");
const sim = @import("../test_platform.zig");
const p = @import("../platform.zig");
const t = p.types;
const g = @import("../geometry.zig");
const scheduler = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const testlib = std.testing;
const a = testlib.allocator;
const eq = testlib.expectEqual;
const expect = testlib.expect;
const textEq = testlib.expectEqualStrings;
const px = g.px;
const String = []const u8;

fn params() t.WindowParams {
    const options = t.WindowOptions{ .titlebar = .{ .title = .newStatic("fixture") }, .window_bounds = .{ .windowed = .{ .size = .init(px(600), px(480)) } } };
    return options.toParams(null, t.DisplaySet{});
}

test "simulation.contract open, activate and unregister with surviving lookup" {
    var runtime = try scheduler.TestRuntime.init(a, testlib.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var platform = host.platform();
    defer platform.deinit();
    var initial = params();
    defer initial.deinit();
    const id: t.WindowId = @fromBackingInt(4);
    var owner = try platform.openWindow(id, initial);
    var handle = host.expectWindow(id);
    defer handle.deinit();
    try textEq("fixture", handle.title().?);
    owner.activate();
    try eq(id, platform.activeWindow().?);
    try expect(!handle.isActive());
    try ts.run();
    try expect(handle.isActive());
    owner.deinit();
    try expect(host.window(id) == null and platform.activeWindow() == null);
    try textEq("fixture", handle.title().?);
    try host.check();
}

test "simulation.contract concrete Window paint, mouse dispatch and resize" {
    const App = @import("../app.zig").App;
    const Window = @import("../window.zig").Window;
    const Text = @import("../text_system.zig").TextSystem;
    const div = @import("../div.zig");
    var runtime = try scheduler.TestRuntime.init(a, testlib.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var platform = try host.ownedPlatform();
    defer platform.deinit();
    var initial = params();
    defer initial.deinit();
    const id: t.WindowId = @fromBackingInt(19);
    var owner = try platform.openWindow(id, initial);
    defer owner.deinit();
    var handle = host.expectWindow(id);
    defer handle.deinit();
    var app = try App.init(a, testlib.io);
    defer app.deinit();
    var text = try Text.init(a, testlib.io, platform.textSystem());
    defer text.deinit();
    const window = try Window.create(&app, &text, .{ .viewport = owner.contentSize(), .sprite_atlas = owner.spriteAtlas() });
    defer window.destroy();
    const binding = try handle.bindWindow(window);
    defer binding.deinit();
    const root = (try div.div(Window, a)).w(px(32)).h(px(16)).bg(@import("../color.zig").red());
    try eq(t.DrawOutcome.presented, try binding.draw(root));
    try eq(1, window.generation);
    try eq(1, handle.drawCount());
    try eq(2, window.scaleFactor());
    const pos = p.Point.init(px(12), px(8));
    _ = handle.simulateInput(.{ .mouse_move = .{ .position = pos } });
    try eq(pos, window.mousePosition());
    try owner.resize(.init(px(430), px(210)));
    try ts.run();
    try eq(owner.contentSize(), window.viewportSize());
    handle.simulateScaleFactorChange(1.25);
    try eq(1.25, window.scaleFactor());
    try host.check();
}

const Harness = struct {
    runtime: scheduler.TestRuntime,
    host: sim.TestPlatform,

    fn init() !Harness {
        var runtime = try scheduler.TestRuntime.init(a, testlib.io, .{ .seed = 7, .randomize_order = false });
        errdefer runtime.deinit();
        const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
        defer fg.deinit();
        return .{ .runtime = runtime, .host = try .init(a, fg) };
    }
    fn deinit(self: *Harness) void {
        self.host.deinit();
        self.runtime.deinit();
    }
    fn open(self: *Harness, id: u64) !p.PlatformWindow {
        var initial = params();
        defer initial.deinit();
        return self.host.openWindow(@fromBackingInt(id), initial);
    }
    fn handle(self: *Harness, id: u64) sim.TestWindow {
        return self.host.expectWindow(@fromBackingInt(id));
    }
};

const Log = struct {
    data: [64]u8 = undefined,
    used: usize = 0,
    fn add(self: *Log, b: u8) void {
        self.data[self.used] = b;
        self.used += 1;
    }
    fn check(self: *Log, s: String) !void {
        try textEq(s, self.data[0..self.used]);
        self.used = 0;
    }
    fn changed(self: *Log) void {
        self.add('D');
    }
    fn moved(self: *Log) void {
        self.add('M');
    }
    fn resized(self: *Log, _: p.Size, _: f32) void {
        self.add('R');
    }
    fn active(self: *Log, value: bool) void {
        self.add(if (value) 'A' else 'a');
    }
    fn frame(self: *Log, opts: t.RequestFrameOptions) void {
        self.add(if (opts.force_render and opts.require_presentation) 'F' else if (opts.bypass_inactive_throttling) 'B' else 'S');
    }
    fn hit(_: *Log, _: p.Point) ?p.WindowControlArea {
        return .close;
    }
    fn native(_: *Log, _: p.Point) ?p.NativeViewId {
        return .FIRST;
    }
    fn before(_: *Log, event: @import("../interactive.zig").KeyDownEvent) bool {
        return event.is_held;
    }
    fn focused(self: *Log, _: p.NativeViewId) void {
        self.add('N');
    }
    fn close(self: *Log) bool {
        self.add('C');
        return true;
    }
    fn hover(self: *Log, value: bool) void {
        self.add(if (value) 'H' else 'h');
    }
    fn input(self: *Log, _: *const @import("../interactive.zig").PlatformInput) p.DispatchEventResult {
        self.add('I');
        return .{ .propagate = false };
    }
};

test "simulation.contract frame snapshots are ordered and reentrant and skip closed windows" {
    var h = try Harness.init();
    defer h.deinit();
    var last = try h.open(9);
    var middle = try h.open(5);
    defer middle.deinit();
    var first = try h.open(1);
    defer first.deinit();
    var one = h.handle(1);
    defer one.deinit();
    var five = h.handle(5);
    defer five.deinit();
    const list = try h.host.windows(a);
    defer a.free(list);
    for (list, [_]u64{ 1, 5, 9 }) |*item, expected| {
        try eq(expected, @backingInt(item.id()));
        item.deinit();
    }
    var log = Log{};
    try first.scheduleFrame();
    try expect(!one.simulateScheduledFrame() and one.frameScheduled());
    first.onRequestFrame(.init(&log, Log.frame));
    middle.onRequestFrame(.init(&log, Log.frame));
    var wake = (try last.frameWaker()).?;
    defer wake.deinit();
    try wake.invoke(.{});
    const Step = struct {
        last: *p.PlatformWindow,
        middle: *p.PlatformWindow,
        calls: usize = 0,
        fn keepGoing() bool {
            return true;
        }
        fn stop() bool {
            return false;
        }
        pub fn call(self: *@This(), handle: sim.TestWindow) bool {
            self.calls += 1;
            std.debug.assert(@backingInt(handle.id()) == 1);
            self.last.deinit();
            self.middle.scheduleFrame() catch unreachable;
            return handle.simulateScheduledFrame();
        }
    };
    var step = Step{ .last = &last, .middle = &middle };
    try expect(try h.host.dispatchPendingFrames(Step.keepGoing, &step));
    try eq(1, step.calls);
    try expect(five.frameScheduled() and !one.frameScheduled());
    try expect(!try h.host.dispatchPendingFrames(Step.stop, sim.TestWindow.simulateScheduledFrame));
    try expect(try h.host.dispatchPendingFrames(Step.keepGoing, sim.TestWindow.simulateScheduledFrame));
    try expect(!try h.host.dispatchPendingFrames(Step.keepGoing, sim.TestWindow.simulateScheduledFrame));
    try wake.invoke(.{});
    one.forceFrame();
    _ = one.simulateFrameRequest(.{});
    try log.check("BBFS");
    var scene = p.Scene.init(a);
    defer scene.deinit();
    one.setNextDrawOutcome(.deferred);
    try eq(t.DrawOutcome.deferred, first.draw(&scene));
    try expect(!one.frameScheduled());
    try eq(t.DrawOutcome.presented, first.draw(&scene));
    try expect(one.frameScheduled());
    try eq(2, one.drawCount());
    try testlib.expectError(error.NoHeadlessRenderer, first.renderToImage(&scene));
    try testlib.expectError(error.GpuStatsUnsupported, one.takeGpuStats());
    try testlib.expectError(error.DuplicateWindowId, h.open(1));
}

test "simulation.contract display identity, geometry callbacks and restoration from fullscreen" {
    var h = try Harness.init();
    defer h.deinit();
    const ts = h.runtime.scheduler();
    var platform = h.host.platform();
    defer platform.deinit();
    var log = Log{};
    platform.onDisplaysChanged(.init(&log, Log.changed));
    try eq(1, platform.displays().len);
    const primary = platform.primaryDisplay().?;
    try eq(std.Io.Duration.fromNanoseconds(16_666_666), primary.refreshInterval().?);
    const uuid = try primary.uuid();
    try textEq("gpuidisp", uuid[0..8]);
    try eq(1, std.mem.readInt(u64, uuid[8..], .big));
    var owner = try h.open(1);
    defer owner.deinit();
    var handle = h.handle(1);
    defer handle.deinit();
    try h.host.simulateDisplayAdded(.init(9), .fromMilliseconds(8));
    try h.host.simulateDisplayRefreshIntervalChange(.init(1), null);
    try expect(platform.primaryDisplay().?.refreshInterval() == null);
    try expect(owner.display().?.refreshInterval() != null);
    h.host.simulateDisplayRemoved(.init(1));
    try h.host.simulateDisplayAdded(.init(1), null);
    try eq(uuid, try h.host.findDisplay(.init(1)).?.uuid());
    try log.check("DDDD");
    owner.onDisplayChanged(.init(&log, Log.changed));
    owner.onResize(.init(&log, Log.resized));
    owner.onMoved(.init(&log, Log.moved));
    owner.onActiveStatusChange(.init(&log, Log.active));
    const frame = p.Bounds.init(.init(px(22), px(19)), .init(px(310), px(210)));
    try owner.setBounds(frame, .init(90));
    try expect(!owner.bounds().eql(frame));
    try owner.setBounds(frame, .init(9));
    try expect(!owner.bounds().eql(frame));
    try log.check("");
    try ts.run();
    try expect(owner.bounds().eql(frame));
    try log.check("DR");
    try owner.setBounds(.init(.{}, frame.size), null);
    try ts.run();
    try log.check("M");
    owner.activate();
    owner.activate();
    try ts.run();
    try h.host.setActiveWindow(null);
    try ts.run();
    try log.check("Aa");
    try owner.zoom();
    try expect(owner.isMaximized());
    try owner.setBounds(.{}, null);
    try ts.run();
    try expect(owner.contentSize().eql(frame.size));
    try owner.toggleFullscreen();
    try owner.zoom();
    try expect(owner.isFullscreen() and !owner.isMaximized());
    try owner.toggleFullscreen();
    try expect(owner.isMaximized());
    try ts.run();
    try log.check("RRR");
    try handle.simulateMoveToDisplay(.init(42));
    try eq(t.DisplayId.init(42), owner.display().?.id());
    handle.simulateScaleFactorChange(3);
    try log.check("DR");
    handle.simulateVisualViewportChange(frame);
    try eq(frame, owner.visualViewportBounds());
    handle.simulateVisibilityChange(.hidden);
    try eq(t.WindowVisibility.hidden, owner.visibility());
    h.host.setWindowAppearance(.light);
    h.host.simulateSystemAppearanceChange(.dark);
    try eq(t.WindowAppearance.light, owner.appearance());
    h.host.setWindowAppearance(null);
    try eq(t.WindowAppearance.dark, owner.appearance());
    h.host.simulateSystemAppearanceChange(.light);
    handle.simulateAppearanceChange(.dark);
    try eq(t.WindowAppearance.dark, owner.appearance());
    handle.simulateDecorationsChange(.{ .client = .{ .tiling = .tiled() } });
    try expect(owner.windowDecorations().client.tiling.isTiled());
    handle.simulateInsetsChange(.{});
}

test "simulation.contract tracked input, cursor, native views, keyboard and drag" {
    var h = try Harness.init();
    defer h.deinit();
    var owner = try h.open(2);
    defer owner.deinit();
    var handle = h.handle(2);
    defer handle.deinit();
    var log = Log{};
    owner.onHoverStatusChange(.init(&log, Log.hover));
    owner.onInput(.init(&log, Log.input));
    h.host.hideCursorUntilMouseMoves();
    const pos = p.Point.init(px(14), px(7));
    try expect(handle.simulateInput(.{ .mouse_move = .{ .position = pos, .modifiers = .controlKey() } }));
    try expect(h.host.isCursorVisible() and owner.isHovered());
    try eq(pos, owner.mousePosition());
    try expect(owner.modifiers().control);
    try expect(handle.simulateInput(.{ .mouse_move = .{ .position = pos } }));
    _ = handle.simulateInput(.{ .modifiers_changed = .{ .capslock = .{ .on = true }, .modifiers = .controlKey() } });
    const other = p.Point.init(px(22), px(4));
    _ = handle.simulateInput(.{ .file_drop = .{ .pending = .{ .position = other } } });
    try eq(other, owner.mousePosition());
    try expect(owner.capslock().on and owner.modifiers().control);
    _ = handle.simulateInput(.{ .mouse_exited = .{} });
    try log.check("HIIIIhI");
    handle.simulateMouseEnter(pos);
    owner.onHitTestWindowControl(.init(&log, Log.hit));
    try eq(p.WindowControlArea.close, handle.simulateWindowControlHitTest(pos).?);
    owner.onHitTestNativeView(.init(&log, Log.native));
    owner.onNativeViewFocused(.init(&log, Log.focused));
    owner.onKeyDownBeforeNativeView(.init(&log, Log.before));
    var attachment = owner.attachNativeView(.FIRST, &log).?;
    try eq(1, handle.attachedNativeViewCount());
    try eq(p.NativeViewId.FIRST, handle.hitTestNativeView(pos).?);
    handle.simulateNativeViewFocused(.FIRST);
    try eq(p.NativeViewId.FIRST, handle.focusedNativeView().?);
    try expect(handle.simulateKeyDownBeforeNativeView(.{ .keystroke = .{ .key = "tab" }, .is_held = true }));
    owner.setFocusedNativeView(null);
    attachment.deinit();
    try eq(0, handle.attachedNativeViewCount());
    owner.showSoftKeyboard();
    owner.hideSoftKeyboard();
    owner.setTextInputConfiguration(.{ .input_action = .send });
    owner.textInputStateChanged(.selection_changed);
    try eq(1, handle.virtualKeyboardRequests());
    try eq(1, handle.virtualKeyboardDismissals());
    try expect(handle.textInputStateChanges()[0] == .selection_changed);
    try expect(handle.textInputConfigurations()[0].input_action == .send);
    owner.minimize();
    owner.startWindowMove();
    owner.showWindowMenu(pos);
    try eq(1, handle.minimizeCount());
    try eq(1, handle.windowMoveCount());
    try eq(pos, handle.windowMenuPosition().?);
    owner.setEdited(true);
    owner.setDocumentPath("example.zig");
    owner.previewFile("file", &.{.{ .inner = .{ .key = "x" }, .display_key = "X", .display_modifiers = .{} }});
    try textEq("example.zig", handle.documentPath().?);
    try expect(handle.isEdited() and owner.canPreviewFiles());
    try textEq("X", handle.previewedFile().?.dismiss_keystrokes[0].display_key);
    const payload = @import("../interactive.zig").ExternalDragPayload{ .files = .{ .items = &.{.{ .path = "/tmp/demo", .is_directory = false }} } };
    try expect(owner.canStartExternalDrag() and !owner.startExternalDrag(&payload));
    handle.setStartExternalDragResult(true);
    try expect(owner.startExternalDrag(&payload));
    try eq(2, handle.externalDragFiles().len);
    try textEq("/tmp/demo", handle.externalDragFiles()[1].path);
    owner.onShouldClose(.init(&log, Log.close));
    owner.onClose(.init(&log, Log.changed));
    try expect(handle.simulateShouldClose());
    handle.simulateClose();
    handle.simulateClose();
    try log.check("HNCD");
    try h.host.check();
}

test "simulation.contract prompt queues copy inputs, validate selections and wake parked tasks" {
    var h = try Harness.init();
    defer h.deinit();
    const ts = h.runtime.scheduler();
    var platform = h.host.platform();
    defer platform.deinit();
    var owner = try h.open(3);
    defer owner.deinit();
    const answers = [_]t.PromptButton{ .initCancel(.newStatic("Cancel")), .initOk(.newStatic("Submit")) };
    var first = owner.prompt(.info, "First", null, &answers).?;
    defer first.deinit();
    var second = owner.prompt(.warning, "Second", "Additional detail", &answers).?;
    defer second.deinit();
    try ts.run();
    try expect(!first.isReady());
    try textEq("First", h.host.pendingPrompt().?.message);
    try textEq("", h.host.pendingPrompt().?.detail);
    try h.host.simulatePromptAnswer("Submit");
    try textEq("Additional detail", h.host.pendingPrompt().?.detail);
    try h.host.simulatePromptAnswer("Cancel");
    try expect(!h.host.hasPendingPrompt());
    try ts.run();
    try eq(1, first.poll(.noop).ready);
    try eq(0, second.poll(.noop).ready);
    try testlib.expectError(error.NoPendingPrompt, h.host.simulatePromptAnswer("missing"));

    const Select = struct {
        fn multiple(options: *const t.PathPromptOptions) ?[]const String {
            std.debug.assert(std.mem.eql(u8, options.starting_directory.?, "testdir"));
            return &.{ "chosen", "other" };
        }
        fn cancelled(_: String) ?String {
            return null;
        }
        fn directory(path: String) ?String {
            return path;
        }
    };
    const options = t.PathPromptOptions{ .files = true, .directories = true, .multiple = true, .starting_directory = "testdir" };
    var paths = platform.promptForPaths(options);
    defer paths.deinit();
    try expect(h.host.didPromptForPaths());
    try h.host.simulatePathPromptResponse(Select.multiple);
    try expect(!h.host.didPromptForPaths());
    try ts.run();
    var result = paths.poll(.noop).ready;
    var selected = (try result.take()).?;
    defer selected.deinit();
    try eq(2, selected.items.len);
    try textEq("other", selected.items[1].bytes);
    var single = options;
    single.multiple = false;
    var invalid = platform.promptForPaths(single);
    defer invalid.deinit();
    try testlib.expectError(error.MultipleSelectionDisallowed, h.host.simulatePathPromptResponse(Select.multiple));
    try ts.run();
    try expect(invalid.poll(.noop) == .cancelled);
    var next = platform.promptForNewPath("project", "unused");
    defer next.deinit();
    var cancelled = platform.promptForNewPath("other", null);
    defer cancelled.deinit();
    try expect(h.host.didPromptForNewPath());
    try h.host.simulateNewPathSelection(Select.directory);
    try h.host.simulateNewPathSelection(Select.cancelled);
    try ts.run();
    var path_answer = next.poll(.noop).ready;
    var path = (try path_answer.take()).?;
    defer path.deinit();
    try textEq("project", path.bytes);
    var empty = cancelled.poll(.noop).ready;
    try expect(try empty.take() == null);
    var ignored = platform.promptForNewPath("abandoned", null);
    ignored.deinit();
    try ts.run();
    try h.host.simulateNewPathSelection(Select.directory);

    var restart = try h.host.expectRestart();
    defer restart.deinit();
    platform.restart("binary", &.{ "--arg", "value" });
    try ts.run();
    var launch = restart.poll(.noop).ready;
    defer launch.deinit();
    try textEq("binary", launch.path.?.bytes);
    try textEq("value", launch.arguments.items[1].bytes);
    try h.host.check();
}

test "simulation.contract platform release cancels unfulfilled prompts and weak window operations" {
    var runtime = try scheduler.TestRuntime.init(a, testlib.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    var initial = params();
    defer initial.deinit();
    var owner = try host.openWindow(@fromBackingInt(1), initial);
    defer owner.deinit();
    var waiting = owner.prompt(.info, "Dismiss me", null, &.{}).?;
    defer waiting.deinit();
    try ts.run();
    host.deinit();
    try ts.run();
    try expect(waiting.poll(.noop) == .cancelled);
    try expect(owner.prompt(.info, "no platform", null, &.{}) == null);
    try owner.resize(.init(px(40), px(55)));
    owner.activate();
    try expect(!owner.isActive());
}

test "simulation.contract virtual sleep guards, quit vetoes and service isolation" {
    const Observer = struct {
        attempts: usize = 0,
        fn quit(self: *@This()) bool {
            self.attempts += 1;
            return self.attempts == 2;
        }
    };
    var h = try Harness.init();
    defer h.deinit();
    const ts = h.runtime.scheduler();
    var platform = h.host.platform();
    defer platform.deinit();
    h.host.setPlatformInfo(.{ .os = .mac, .target = .native });
    try expect(!platform.quitsAfterLastWindowByDefault());
    h.host.setPlatformInfo(.{ .os = .linux, .target = .native });
    try expect(platform.quitsAfterLastWindowByDefault());
    var observer = Observer{};
    platform.onQuit(.init(&observer, Observer.quit));
    for (0..3) |_| platform.quit();
    try eq(0, observer.attempts);
    try ts.run();
    try eq(2, observer.attempts);
    var now = platform.preventIdleSleep("operation");
    var immediate = now.poll(.noop).ready;
    try eq(1, h.host.activeIdleSleepPreventions());
    h.host.setIdleSleepPreventionDelay(.fromMilliseconds(20));
    var delayed = platform.preventIdleSleep("waiting");
    defer delayed.deinit();
    h.host.setIdleSleepPreventionFails(true);
    var failure = platform.preventIdleSleep("expected error");
    defer failure.deinit();
    try ts.advanceClock(.fromMilliseconds(19));
    try expect(!delayed.isReady() and !failure.isReady());
    try ts.advanceClock(.fromMilliseconds(1));
    try eq(2, h.host.activeIdleSleepPreventions());
    var answer = delayed.poll(.noop).ready;
    var guard = try answer.take();
    var failed = failure.poll(.noop).ready;
    try testlib.expectError(error.IdleSleepPreventionFailed, failed.take());
    immediate.deinit();
    try eq(1, h.host.activeIdleSleepPreventions());
    guard.deinit();
    try eq(0, h.host.activeIdleSleepPreventions());
    platform.openUrl("app://example");
    platform.revealPath("here");
    platform.openWithSystem("open");
    try textEq("app://example", h.host.openedUrl().?);
    try textEq("here", h.host.revealedPath().?);
    try textEq("open", h.host.openedPath().?);
    try testlib.expectError(error.AppPathUnavailable, platform.appPath());
    platform.writeClipboard(.standard, try .newString(a, "internal"));
    var clipboard = platform.readClipboard(.standard).?;
    defer clipboard.deinit();
    const text = (try clipboard.text(a)).?;
    defer a.free(text);
    try textEq("internal", text);
    var saved = platform.writeCredentials("fixture", "name", "dummy");
    try saved.poll(.noop).ready;
    var lookup = platform.readCredentials("fixture");
    var cleared = platform.deleteCredentials("fixture");
    try cleared.poll(.noop).ready;
    var previous = lookup.poll(.noop).ready;
    defer previous.deinit();
    try textEq("name", previous.success.?.username);
    var missing = platform.readCredentials("fixture");
    try expect(missing.poll(.noop).ready.success == null);
    try h.host.check();
}

test "simulation.contract system notifications require identity, replace by tag and keep history" {
    var h = try Harness.init();
    defer h.deinit();
    var platform = h.host.platform();
    defer platform.deinit();
    var first = try t.SystemNotification.init(a, "build", "Build", "Starting", &.{});
    defer first.deinit(a);
    var last = try t.SystemNotification.init(a, "build", "Build", "Finished", &.{});
    defer last.deinit(a);
    platform.showSystemNotification(first);
    try expect(h.host.appIdentity() == null and h.host.shownSystemNotifications().len == 0);
    platform.setAppIdentity("test.id", "Test");
    try expect(h.host.appIdentity().?.identifier.eqlStr("test.id"));
    platform.showSystemNotification(first);
    platform.showSystemNotification(last);
    try eq(2, h.host.shownSystemNotifications().len);
    try eq(1, h.host.deliveredSystemNotifications().len);
    try expect(h.host.deliveredSystemNotifications()[0].body.eqlStr("Finished"));
    const Handler = struct {
        activated: bool = false,
        fn response(self: *@This(), reply: t.SystemNotificationResponse) void {
            self.activated = reply.tag.eqlStr("build");
        }
    };
    var handler = Handler{};
    platform.onSystemNotificationResponse(.init(&handler, Handler.response));
    h.host.simulateSystemNotificationResponse(.{ .tag = .newStatic("build") });
    try expect(handler.activated);
    var dismiss = platform.dismissSystemNotification("build");
    dismiss.deinit();
    try expect(h.host.dismissedSystemNotifications()[0].eqlStr("build"));
    try eq(0, h.host.deliveredSystemNotifications().len);
    try h.host.check();
}

test "simulation.contract per-window renderer receives scaled output and release" {
    const atlas = @import("../atlas.zig");
    const Factory = struct {
        const Owner = @This();
        opened: usize = 0,
        closed: usize = 0,
        submitted: usize = 0,
        requests: usize = 0,
        size: p.DeviceSize = .{},
        disposed: bool = false,
        const Renderer = struct {
            owner: *Owner,
            storage: atlas.HeadlessAtlas,
            pub fn deinit(self: *@This()) void {
                self.owner.closed += 1;
                self.storage.deinit();
            }
            pub fn spriteAtlas(self: *@This()) p.PlatformAtlas {
                return self.storage.platform();
            }
            pub fn renderScene(self: *@This(), _: *const p.Scene, size: p.DeviceSize) !void {
                self.owner.submitted += 1;
                self.owner.size = size;
            }
            pub fn renderSceneToImage(self: *@This(), _: *const p.Scene, size: p.DeviceSize) !p.BgraImage {
                self.owner.requests += 1;
                self.owner.size = size;
                const bytes = try a.dupe(u8, &.{ 1, 2, 3, 255 });
                errdefer a.free(bytes);
                return .fromBgra(a, 1, 1, bytes);
            }
            pub fn takeGpuStats(_: *@This()) !t.GpuStats {
                return .{};
            }
        };
        fn create(raw: *anyopaque) !?p.PlatformHeadlessRenderer {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var storage = try atlas.HeadlessAtlas.init(a);
            errdefer storage.deinit();
            const adapter = try p.PlatformHeadlessRenderer.initOwned(a, Renderer{ .owner = self, .storage = storage });
            self.opened += 1;
            return adapter;
        }
        fn destroy(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.disposed = true;
        }
    };
    var runtime = try scheduler.TestRuntime.init(a, testlib.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var factory = Factory{};
    var host = try sim.TestPlatform.withResources(a, fg, null, .{ .context = &factory, .create = Factory.create, .destroy = Factory.destroy });
    var initial = params();
    defer initial.deinit();
    var scene = p.Scene.init(a);
    defer scene.deinit();
    for (1..3) |index| {
        const id: t.WindowId = @fromBackingInt(index);
        var owner = try host.openWindow(id, initial);
        defer owner.deinit();
        var handle = host.expectWindow(id);
        defer handle.deinit();
        handle.setNextDrawOutcome(.deferred);
        try eq(t.DrawOutcome.deferred, owner.draw(&scene));
        try eq(t.DrawOutcome.presented, owner.draw(&scene));
        try eq(atlas.deviceSize(1200, 960), factory.size);
        handle.simulateScaleFactorChange(1.5);
        const image = try owner.renderToImage(&scene);
        p.discard(image);
        try eq(atlas.deviceSize(900, 720), factory.size);
        try expect(!owner.spriteAtlas().takeGlyphsInvalidated());
        var stats = try handle.takeGpuStats();
        stats.deinit(a);
    }
    host.deinit();
    try eq(2, factory.opened);
    try eq(2, factory.closed);
    try eq(2, factory.requests);
    try eq(2, factory.submitted);
    try expect(factory.disposed);
}

fn allocationCases(allocator: std.mem.Allocator, fg: executor.ForegroundExecutor, ts: *scheduler.TestScheduler) !void {
    defer ts.run() catch unreachable;
    var host = try sim.TestPlatform.init(allocator, fg);
    defer host.deinit();
    var platform = try host.ownedPlatform();
    defer platform.deinit();
    var initial = params();
    defer initial.deinit();
    var owner = try platform.openWindow(@fromBackingInt(1), initial);
    defer owner.deinit();
    var handle = host.expectWindow(@fromBackingInt(1));
    defer handle.deinit();
    try owner.setTitle("changed");
    owner.setDocumentPath("fixture.zig");
    try host.check();
    owner.previewFile("fixture", &.{.{ .inner = .{ .key = "k" }, .display_modifiers = .{}, .display_key = "K" }});
    try host.check();
    try host.simulateDisplayAdded(.init(8), null);
    try host.simulateDisplayRefreshIntervalChange(.init(8), .fromMilliseconds(10));
    try handle.simulateMoveToDisplay(.init(8));
    var launch = try host.expectRestart();
    defer launch.deinit();
    platform.restart("binary", &.{ "one", "two" });
    try host.check();
    var prompt = try host.prompt("message", "subtitle", &.{.initOk(.newStatic("Continue"))});
    defer prompt.deinit();
    try host.simulatePromptAnswer("Continue");
    var item = try t.SystemNotification.init(allocator, "tag", "Title", "Body", &.{.{ .id = .newStatic("action"), .label = .newStatic("Click") }});
    defer item.deinit(allocator);
    platform.setAppIdentity("org.example.test", "Example");
    try host.check();
    platform.showSystemNotification(item);
    try host.check();
    var dismissal = platform.dismissSystemNotification("tag");
    defer dismissal.deinit();
    try host.check();
    var write = platform.writeCredentials("test", "fixture", "non-secret");
    try write.poll(.noop).ready;
    var read = platform.readCredentials("test");
    var outcome = read.poll(.noop).ready;
    defer outcome.deinit();
    if (outcome == .failure) return outcome.failure;
    try ts.run();
}

test "simulation.contract construction and async responses unwind at every allocation" {
    var runtime = try scheduler.TestRuntime.init(a, testlib.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    try testlib.checkAllAllocationFailures(a, allocationCases, .{ fg, ts });
}

test "simulation.contract overrides cover new windows and inset callbacks replace themselves" {
    var h = try Harness.init();
    defer h.deinit();
    h.host.simulateSystemAppearanceChange(.dark);
    var first = try h.open(1);
    defer first.deinit();
    try eq(t.WindowAppearance.dark, first.appearance());
    h.host.setWindowAppearance(.light);
    var second = try h.open(2);
    defer second.deinit();
    try eq(t.WindowAppearance.light, first.appearance());
    try eq(t.WindowAppearance.light, second.appearance());
    h.host.setWindowAppearance(null);
    try eq(t.WindowAppearance.dark, first.appearance());
    try eq(t.WindowAppearance.dark, second.appearance());
    const Replace = struct {
        window: *p.PlatformWindow,
        calls: usize = 0,
        fn initial(self: *@This(), _: t.WindowInsets) void {
            self.calls += 1;
            self.window.onInsetsChanged(.init(self, replacement));
        }
        fn replacement(self: *@This(), _: t.WindowInsets) void {
            self.calls += 10;
        }
    };
    var listener = Replace{ .window = &first };
    first.onInsetsChanged(.init(&listener, Replace.initial));
    var handle = h.handle(1);
    defer handle.deinit();
    handle.simulateInsetsChange(.{});
    handle.simulateInsetsChange(.{});
    try eq(11, listener.calls);
}
