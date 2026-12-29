//! Behavioral contract tests. These use the production scheduler, headless
//! atlas, clipboard owners, and platform interface thunks.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const geo = @import("../geometry.zig");
const keys = @import("../keystroke.zig");
const executor = @import("../executor.zig");
const clip = @import("../clipboard.zig");
const Keymap = @import("../keymap.zig").Keymap;
const CursorStyle = @import("../style.zig").CursorStyle;
const scheduler = @import("../scheduler.zig");
const atlas = @import("../atlas.zig");
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const eqlStr = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const Allocator = std.mem.Allocator;
const px = geo.px;

fn rect(x: f32, y: f32, w: f32, h: f32) p.Bounds {
    return .init(.init(px(x), px(y)), .init(px(w), px(h)));
}

fn params() t.WindowParams {
    const options: t.WindowOptions = .{
        .window_bounds = .{ .windowed = rect(10, 12, 640, 400) },
        .titlebar = .{ .title = .newStatic("Headless") },
    };
    return options.toParams(null, t.DisplaySet{});
}

const Observer = struct {
    frames: usize = 0,
    moved: usize = 0,
    resized: usize = 0,
    size: p.Size = .{},
    drops: usize = 0,
    window: ?*p.PlatformWindow = null,
    next_error: ?anyerror = null,

    fn frame(self: *Observer, request: t.RequestFrameOptions) void {
        std.debug.assert(std.meta.eql(request, t.RequestFrameOptions{ .signal_source = .local_schedule }));
        self.frames += 1;
        if (self.window) |window| {
            window.onRequestFrame(.init(self, replacement));
            window.scheduleFrame() catch |err| {
                self.next_error = err;
            };
        }
    }

    fn replacement(self: *Observer, _: t.RequestFrameOptions) void {
        self.frames += 10;
    }

    fn resize(self: *Observer, size: p.Size, scale: f32) void {
        std.debug.assert(scale == 1);
        self.resized += 1;
        self.size = size;
    }
    fn move(self: *Observer) void {
        self.moved += 1;
    }
};

const Capture = struct {
    counter: *Observer,
    pub fn deinit(self: *Capture) void {
        self.counter.drops += 1;
    }
    fn call(self: *Capture) void {
        self.counter.move();
    }
    fn close(self: *Capture, _: t.RequestFrameOptions) void {
        self.counter.window.?.deinit();
        self.counter.window = null;
        // Closing invalidates the slot but must keep this capture alive
        // until the callback returns.
        self.counter.frames += 1;
        std.debug.assert(self.counter.drops == 0);
    }
};

test "platform.contract headless lease, erased input transfer and unsupported callbacks" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    defer windows.deinit();
    try expect(windows.isEmpty());
    var options = params();
    defer options.deinit();
    var window = try windows.open(options, .dark);
    var other = try windows.open(options, .light);
    try expect(!windows.isEmpty());
    try eqlStr("Headless", window.getTitle());
    try window.setTitle("New title");
    try window.setTitle(window.getTitle()[4..]);
    try eqlStr("title", window.getTitle());
    try eqlStr("Headless", other.getTitle());
    try expect(window.appearance() == .dark and other.appearance() == .light);
    try expect(!window.isActive() and !window.isHovered() and window.visibility() == .hidden);
    try eq(t.WindowBackgroundAppearance.@"opaque", window.backgroundAppearance());
    var bridge = window.nativeViewBridge();
    const view_hooks = bridge.backend();
    try std.testing.expectError(error.UnsupportedPlatform, view_hooks.attach_native_view.?(view_hooks.context, .FIRST, &window));
    bridge.deinit();
    try expect(window.display() == null and try window.gpuSpecs() == null);
    try expect(!window.isSubpixelRenderingSupported());
    try expect(!window.spriteAtlas().takeGlyphsInvalidated());
    try std.testing.expectError(error.HandleUnavailable, window.windowHandle());
    try std.testing.expectError(error.HandleUnavailable, window.displayHandle());
    try expect(window.bounds().eql(options.window_bounds.getBounds()));
    try expect(window.innerWindowBounds().eql(window.windowBounds()));
    try expect(window.visualViewportBounds().eql(.init(.{}, window.contentSize())));
    try expect(window.windowDecorations() == .server and window.windowControls().fullscreen);
    try expect(!window.prepareFrame() and !window.canStartExternalDrag());
    var scene = p.Scene.init(a);
    defer scene.deinit();
    try eq(t.DrawOutcome.presented, window.draw(&scene));
    try std.testing.expectError(error.RenderToImageUnsupported, window.renderToImage(&scene));

    var observer: Observer = .{};
    const capture = Capture{ .counter = &observer };
    window.onClose(try .initOwned(a, capture, Capture.call));
    window.setBackHandler(try .initOwned(a, capture, Capture.call));
    try eq(2, observer.drops);
    try eq(0, observer.moved);
    window.setInputHandler(try .init(a, capture));
    window.setInputHandler(try .init(a, capture));
    try eq(3, observer.drops);
    var input = window.takeInputHandler().?;
    try expect(input.get(Capture).?.counter == &observer and input.get(Observer) == null);
    try expect(window.takeInputHandler() == null);
    input.deinit();
    try eq(4, observer.drops);
    window.setInputHandler(try .init(a, capture));
    var retained = window.clone();
    window.deinit();
    other.deinit();
    try expect(!windows.isEmpty());
    try eq(4, observer.drops);
    retained.deinit();
    try eq(5, observer.drops);
    try expect(windows.isEmpty());
}

test "platform.contract headless frame coalescing, reentrant replacement, pacing and close" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    defer windows.deinit();
    var options = params();
    defer options.deinit();
    var window = try windows.open(options, .dark);
    var observer: Observer = .{ .window = &window };
    var wake = (try window.frameWaker()).?;
    defer wake.deinit();
    window.onRequestFrame(.init(&observer, Observer.frame));
    try wake.invoke(.{});
    try window.scheduleFrame();
    try eq(0, observer.frames);
    try ts.run();
    try eq(1, observer.frames);
    try expect(observer.next_error == null);
    try wake.invoke(.{});
    try ts.advanceClock(.fromMicroseconds(16_666));
    try eq(1, observer.frames);
    try ts.advanceClock(.fromMicroseconds(1));
    try eq(11, observer.frames);
    try ts.advanceClock(.fromMilliseconds(100));
    try wake.invoke(.{});
    try ts.run();
    try eq(21, observer.frames);
    try wake.invoke(.{});
    try ts.run();
    window.deinit();
    try expect(windows.isEmpty());
    try wake.invoke(.{});
    try ts.advanceClock(.fromSeconds(1));
    try eq(21, observer.frames);
}

test "platform.contract destroy from callback releases registration after invocation" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    defer windows.deinit();
    var options = params();
    defer options.deinit();
    var window = try windows.open(options, .dark);
    var observer: Observer = .{ .window = &window };
    window.onRequestFrame(try .initOwned(a, Capture{ .counter = &observer }, Capture.close));
    try window.scheduleFrame();
    try ts.run();
    try expect(windows.isEmpty() and observer.window == null);
    try eq(1, observer.frames);
    try eq(1, observer.drops);
}

test "platform.contract async geometry reports current size and mode precedence" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    var options = params();
    defer options.deinit();
    var window = try windows.open(options, .dark);
    windows.deinit();
    defer window.deinit();
    var observer: Observer = .{};
    window.onMoved(.init(&observer, Observer.move));
    window.onResize(.init(&observer, Observer.resize));
    try window.setBounds(rect(0, 0, 640, 400), null);
    try window.setBounds(rect(0, 0, 640, 400), null);
    try window.setBounds(rect(2, 3, 620, 430), .init(42));
    try window.resize(.init(px(800), px(600)));
    try expect(window.bounds().eql(rect(2, 3, 800, 600)));
    try eq(0, observer.resized);
    try eq(0, observer.moved);
    try ts.run();
    try eq(1, observer.moved);
    try eq(2, observer.resized);
    try expect(observer.size.eql(window.contentSize()));
    try window.zoom();
    try expect(window.isMaximized());
    try window.zoom();
    try expect(!window.isMaximized());
    try window.zoom();
    try window.toggleFullscreen();
    try window.zoom();
    try window.setBounds(.{}, null);
    try expect(window.isFullscreen() and !window.isMaximized());
    try expect(window.bounds().eql(rect(2, 3, 800, 600)));
    try window.toggleFullscreen();
    try expect(window.windowBounds() == .windowed);
    try ts.run();
    try eq(8, observer.resized);
}

const Monitor = struct {
    serial: u8 = 0,
    releases: ?*usize = null,

    pub fn id(self: Monitor) t.DisplayId {
        return .init(self.serial);
    }
    pub fn uuid(self: Monitor) error{MissingUuid}![16]u8 {
        if (self.serial == 0) return error.MissingUuid;
        return @splat(self.serial);
    }
    pub fn bounds(_: Monitor) p.Bounds {
        return rect(-2000, 50, 2000, 600);
    }
    pub fn refreshInterval(_: Monitor) ?std.Io.Duration {
        return t.refreshIntervalFromHz(120);
    }
    pub fn deinit(self: *Monitor) void {
        if (self.releases) |r| r.* += 1;
    }
};

test "platform.contract display native adapter, UUID failure, clipping and clone lifetime" {
    const missing: Monitor = .{};
    var borrowed = p.PlatformDisplay.init(&missing);
    defer borrowed.deinit();
    try std.testing.expectError(error.MissingUuid, borrowed.uuid());
    try expect(borrowed.snapshot().uuid == null);
    var releases: usize = 0;
    var first = try p.PlatformDisplay.initOwned(a, Monitor{ .serial = 7, .releases = &releases });
    var display = first.clone();
    first.deinit();
    try eq(0, releases);
    const snapshot = display.snapshot();
    try eq(t.DisplayId.init(7), snapshot.id);
    try eq(@as([16]u8, @splat(7)), snapshot.uuid.?);
    try eq(t.refreshIntervalFromHz(120), snapshot.refresh_interval);
    try expect(snapshot.visibleBounds().eql(snapshot.bounds));
    try expect(snapshot.defaultBounds().eql(rect(-1768, 50, 1536, 600)));
    display.deinit();
    try eq(1, releases);
}

test "platform.contract headless renderer forwards scene, dimensions, atlas and errors" {
    const Renderer = struct {
        storage: atlas.HeadlessAtlas,
        last_scene: ?*const p.Scene = null,
        pub fn renderScene(self: *@This(), scene: *const p.Scene, size: p.DeviceSize) !void {
            if (!size.eql(atlas.deviceSize(1, 1))) return error.BadSize;
            self.last_scene = scene;
        }
        pub fn renderSceneToImage(self: *@This(), scene: *const p.Scene, size: p.DeviceSize) !p.BgraImage {
            try self.renderScene(scene, size);
            const bytes = try a.dupe(u8, &.{ 4, 3, 2, 255 });
            errdefer a.free(bytes);
            return .fromBgra(a, 1, 1, bytes);
        }
        pub fn spriteAtlas(self: *@This()) p.PlatformAtlas {
            return self.storage.platform();
        }
    };
    var native = Renderer{ .storage = try .init(a) };
    defer native.storage.deinit();
    var renderer = p.PlatformHeadlessRenderer.init(&native);
    defer renderer.deinit();
    var scene = p.Scene.init(a);
    defer scene.deinit();
    try std.testing.expectError(error.BadSize, renderer.renderScene(&scene, .{}));
    const size = atlas.deviceSize(1, 1);
    try renderer.renderScene(&scene, size);
    try expect(native.last_scene == &scene);
    try expect(!renderer.spriteAtlas().takeGlyphsInvalidated());
    var image = try renderer.renderSceneToImage(&scene, size);
    defer image.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 255 }, image.data);
    try std.testing.expectError(error.GpuStatsUnsupported, renderer.takeGpuStats());
}

const Native = struct {
    windows: *p.HeadlessWindows,
    screens: []const p.PlatformDisplay,
    text: @import("../text_system.zig").NoopTextSystem = .{},
    cursor: CursorStyle = .arrow,
    cursor_visible: bool = true,
    installed: usize = 0,
    latest: ?t.WindowId = null,
    open: p.Slot(p.VoidCallback) = .{},
    validate: p.Slot(p.ValidateMenuCallback) = .{},
    dispatch: p.Slot(p.MenuActionCallback) = .{},

    pub fn deinit(self: *Native) void {
        self.open.deinit();
        self.validate.deinit();
        self.dispatch.deinit();
    }
    pub fn platformInfo(_: *Native) t.PlatformInfo {
        return .{ .os = .mac, .target = .native };
    }
    pub fn foregroundExecutor(self: *Native) executor.ForegroundExecutor {
        return self.windows.foreground.clone();
    }
    pub fn textSystem(self: *Native) p.PlatformTextSystem {
        return .init(&self.text);
    }
    pub fn run(_: *Native, callback: p.VoidCallback) void {
        p.discard(callback);
    }
    pub fn quit(_: *Native) void {}
    pub fn quitsAfterLastWindowByDefault(_: *Native) bool {
        return true;
    }
    pub fn restart(_: *Native, _: ?[]const u8, _: []const []const u8) void {}
    pub fn activate(_: *Native, _: bool) void {}
    pub fn displays(self: *Native) []const p.PlatformDisplay {
        return self.screens;
    }
    pub fn primaryDisplay(self: *Native) ?p.PlatformDisplay {
        return if (self.screens.len == 0) null else self.screens[0];
    }
    pub fn onDisplaysChanged(_: *Native, callback: p.VoidCallback) void {
        p.discard(callback);
    }
    pub fn activeWindow(self: *Native) ?t.WindowId {
        return self.latest;
    }
    pub fn openWindow(self: *Native, handle: t.WindowId, options: t.WindowParams) !p.PlatformWindow {
        const window = try self.windows.open(options, self.windowAppearance());
        self.latest = handle;
        return window;
    }
    pub fn windowAppearance(_: *Native) t.WindowAppearance {
        return .vibrant_dark;
    }
    pub fn openUrl(_: *Native, _: []const u8) void {}
    pub fn onOpenUrls(_: *Native, callback: p.OpenUrlsCallback) void {
        p.discard(callback);
    }
    pub fn registerUrlScheme(_: *Native, _: []const u8) p.ResultTask {
        return .ready(error.Unsupported);
    }
    pub fn promptForPaths(_: *Native, _: t.PathPromptOptions) p.PathsTask {
        return .ready(.{ .failure = error.Unsupported });
    }
    pub fn promptForNewPath(_: *Native, _: []const u8, _: ?[]const u8) p.NewPathTask {
        return .ready(.{ .failure = error.Unsupported });
    }
    pub fn revealPath(_: *Native, _: []const u8) void {}
    pub fn openWithSystem(_: *Native, _: []const u8) void {}
    pub fn onQuit(_: *Native, callback: p.PredicateCallback) void {
        p.discard(callback);
    }
    pub fn onReopen(_: *Native, callback: p.VoidCallback) void {
        p.discard(callback);
    }
    pub fn installMenus(self: *Native, _: []const t.Menu, _: *const Keymap) void {
        self.installed += 1;
    }
    pub fn onWillOpenAppMenu(self: *Native, callback: p.VoidCallback) void {
        self.open.replace(callback);
    }
    pub fn onValidateAppMenuCommand(self: *Native, callback: p.ValidateMenuCallback) void {
        self.validate.replace(callback);
    }
    pub fn onAppMenuAction(self: *Native, callback: p.MenuActionCallback) void {
        self.dispatch.replace(callback);
    }
    pub fn preventAppNap(_: *Native, _: []const u8) t.ActivityGuard {
        return .{};
    }
    pub fn preventIdleSleep(_: *Native, _: []const u8) p.ActivityTask {
        return .ready(.{ .success = .{} });
    }
    pub fn appPath(_: *Native) !p.Path {
        return .init(a, "app");
    }
    pub fn pathForAuxiliaryExecutable(_: *Native, name: []const u8) !p.Path {
        return .init(a, name);
    }
    pub fn setCursorStyle(self: *Native, style: CursorStyle) void {
        self.cursor = style;
    }
    pub fn hideCursorUntilMouseMoves(self: *Native) void {
        self.cursor_visible = false;
    }
    pub fn isCursorVisible(self: *Native) bool {
        return self.cursor_visible;
    }
    pub fn shouldAutoHideScrollbars(_: *Native) bool {
        return true;
    }
    pub fn readClipboard(_: *Native, _: clip.ClipboardKind) ?clip.ClipboardItem {
        return null;
    }
    pub fn writeClipboard(_: *Native, _: clip.ClipboardKind, item: clip.ClipboardItem) void {
        p.discard(item);
    }
    pub fn writeCredentials(_: *Native, _: []const u8, _: []const u8, _: []const u8) p.ResultTask {
        return .ready(error.Unsupported);
    }
    pub fn readCredentials(_: *Native, _: []const u8) p.CredentialsTask {
        return .ready(.{ .failure = error.Unsupported });
    }
    pub fn deleteCredentials(_: *Native, _: []const u8) p.ResultTask {
        return .ready(error.Unsupported);
    }
    pub fn keyboardLayout(self: *Native) keys.PlatformKeyboardLayout {
        return .{ .id = "test", .name = "Test", .mapper = .{ .context = self } };
    }
    pub fn onKeyboardLayoutChange(_: *Native, callback: p.VoidCallback) void {
        p.discard(callback);
    }
};

test "platform.contract desktop defaults, display contexts and real openWindow" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    defer windows.deinit();
    const monitor: Monitor = .{ .serial = 7 };
    var native = Native{ .windows = &windows, .screens = &.{.init(&monitor)} };
    defer native.deinit();
    var platform = p.Platform.init(&native);
    defer platform.deinit();
    const bg = platform.backgroundExecutor();
    defer bg.deinit();
    try expect(bg.isTest());
    try expect(platform.platformInfo().isMac());
    try platform.textSystem().addFonts(&.{});
    try eq(1, platform.textScaleFactor());
    try expect(platform.windowStack() == null and platform.buttonLayout() == null);
    try eq(t.ThermalState.nominal, platform.thermalState());
    try eq(t.PowerMode.unknown, platform.powerMode());
    try expect(platform.keyboardMapper().context == @as(*const anyopaque, &native));
    try expect(platform.getMenus() == null and platform.gestures() == null);
    try expect(platform.debugState() == .null);
    var map = Keymap.init(a);
    defer map.deinit();
    platform.setMenus(&.{}, &map);
    try eq(1, native.installed);
    var request = platform.requestWindowing(.headless);
    try std.testing.expectError(error.WindowingChangeUnsupported, request.poll(.noop).ready);
    var atomic = platform.writeCredentialsIfNotExists("", "", "");
    try std.testing.expectError(error.AtomicCredentialWriteUnsupported, atomic.poll(.noop).ready);
    var dismiss = platform.dismissSystemNotification("notice");
    try expect(dismiss.poll(.noop) == .ready);
    const rows = try a.alloc(p.Paths, 1);
    rows[0] = .{ .allocator = a, .items = &.{} };
    var jump = platform.updateJumpList(&.{}, .{ .allocator = a, .items = rows });
    var empty = jump.poll(.noop).ready;
    defer empty.deinit();
    try eq(0, empty.items.len);
    const options: t.WindowOptions = .{ .display_id = .init(45) };
    var resolved = options.toParams(null, platform.displayContext());
    defer resolved.deinit();
    try eq(t.DisplayId.init(7), resolved.display_id.?);
    try eq(t.DisplayId.init(7), platform.displayContext().findDisplay(.init(7)).?.id);
    const id: t.WindowId = @fromBackingInt(123);
    var window = try platform.openWindow(id, resolved);
    defer window.deinit();
    try expect(window.appearance() == .vibrant_dark);
    try eq(id, platform.activeWindow().?);
    try expect(window.bounds().eql(resolved.window_bounds.getBounds()));
}

test "platform.contract visual backend forwards windows and isolates execution and clipboard" {
    const Listener = struct {
        attempts: usize = 0,
        fn quit(self: *@This()) bool {
            self.attempts += 1;
            return self.attempts > 1;
        }
    };
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    const native_fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer native_fg.deinit();
    var windows = try p.HeadlessWindows.init(a, native_fg);
    defer windows.deinit();
    var native = Native{ .windows = &windows, .screens = &.{} };
    defer native.deinit();
    var visual = try p.VisualTestPlatform.init(a, .init(&native), fg);
    defer visual.deinit();
    var platform = visual.platform();
    defer platform.deinit();
    const used = platform.foregroundExecutor();
    defer used.deinit();
    try eq(fg.asRef().sessionId(), used.asRef().sessionId());
    try expect(used.asRef().sessionId() != native_fg.asRef().sessionId());

    var observer: Observer = .{};
    platform.run(try .initOwned(a, Capture{ .counter = &observer }, Capture.call));
    try eq(1, observer.moved);
    try eq(1, observer.drops);
    platform.onSystemWake(try .initOwned(a, Capture{ .counter = &observer }, Capture.call));
    try eq(2, observer.drops);
    var listener: Listener = .{};
    platform.onQuit(.init(&listener, Listener.quit));
    platform.quit();
    try eq(0, listener.attempts);
    try ts.run();
    try eq(1, listener.attempts);
    try visual.requestQuit();
    try visual.requestQuit();
    try ts.run();
    try eq(2, listener.attempts);
    try expect(visual.quit_error == null);

    var fixture = params();
    defer fixture.deinit();
    var window = try platform.openWindow(@fromBackingInt(92), fixture);
    defer window.deinit();
    try expect(!windows.isEmpty() and @backingInt(platform.activeWindow().?) == 92);
    platform.setCursorStyle(.crosshair);
    platform.hideCursorUntilMouseMoves();
    try expect(native.cursor == .crosshair and !platform.isCursorVisible());
    try expect(platform.shouldAutoHideScrollbars());
    var path = try platform.pathForAuxiliaryExecutable("helper");
    defer path.deinit();
    try eqlStr("helper", path.bytes);
    var prompt = platform.promptForPaths(.{ .files = true, .directories = true, .multiple = true });
    var result = prompt.poll(.noop).ready;
    try expect(try result.take() == null);
    try expect(platform.canSelectMixedFilesAndDirs());
    var activity = platform.preventIdleSleep("testing");
    var verdict = activity.poll(.noop).ready;
    try std.testing.expectError(error.IdleSleepPreventionUnsupported, verdict.take());

    var input = try clip.ClipboardItem.newString(a, "private visual clipboard");
    defer input.deinit();
    clip.writeClipboard(platform, .standard, &input);
    try expect(input.entries().len == 0);
    try expect(native.readClipboard(.standard) == null);
    var task = clip.readClipboardAsync(p.ClipboardTask, platform, .standard);
    var output = task.poll(.noop).ready;
    defer output.deinit();
    platform.writeClipboard(.standard, try .newString(a, "overwritten"));
    const text = (try output.success.?.text(a)).?;
    defer a.free(text);
    try eqlStr("private visual clipboard", text);
    for (std.meta.tags(clip.ClipboardKind)) |kind| {
        if (kind != .standard) try expect(platform.readClipboard(kind) == null);
    }
    var abandoned = platform.readClipboardAsync(.standard);
    abandoned.deinit();
}

const Action = @import("../action.zig").Action;
const command = Action.unit("platform::Command");
const MenuHost = struct {
    map: Keymap,
    opened: bool = false,
    dispatched: bool = false,
    live: bool = true,
    releases: usize = 0,

    pub fn upgrade(self: *MenuHost) ?*MenuHost {
        return if (self.live) self else null;
    }
    pub fn release(self: *MenuHost) void {
        self.releases += 1;
    }
    pub fn clearPendingKeystrokes(self: *MenuHost) void {
        self.opened = true;
    }
    pub fn dispatchAction(self: *MenuHost, action: Action) void {
        self.dispatched = action.eql(command);
    }
    pub fn tryRead(self: *MenuHost) ?*MenuHost {
        return self;
    }
    pub fn activeWindow(_: *MenuHost) ?t.WindowId {
        return null;
    }
    pub fn findWindow(_: *MenuHost, _: t.WindowId) ?*MenuHost {
        return null;
    }
    pub fn hasGlobalActionListener(_: *MenuHost, action: Action) bool {
        return action.eql(command);
    }
    pub fn tryKeymap(self: *MenuHost) ?*const Keymap {
        return &self.map;
    }
    pub fn contextStack(_: *MenuHost) []const @import("../keymap.zig").KeyContext {
        return &.{};
    }
    pub fn isActionAvailable(_: *MenuHost, _: Action) bool {
        return false;
    }
};

test "platform.contract weak app menu handlers share one owner and tolerate release" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    defer windows.deinit();
    var host: MenuHost = .{ .map = Keymap.init(a) };
    defer host.map.deinit();
    var native = Native{ .windows = &windows, .screens = &.{} };
    defer native.deinit();
    var platform = p.Platform.init(&native);
    defer platform.deinit();
    try platform.initAppMenus(a, &host);
    try platform.initAppMenus(a, &host);
    try expect(native.open.invoke(.{}) != null);
    try expect(host.opened);
    var validated = (try native.validate.invoke(.{ a, &command }).?).?;
    defer validated.deinit(a);
    try expect(validated.enabled and validated.binding == null);
    try expect(native.dispatch.invoke(.{&command}) != null);
    try expect(host.dispatched);
    try eq(4, host.releases);
    host.live = false;
    host.opened = false;
    _ = native.open.invoke(.{});
    try expect(!host.opened and try native.validate.invoke(.{ a, &command }).? == null);
    try eq(4, host.releases);
}

fn allocationCases(allocator: Allocator, foreground: executor.ForegroundExecutor) !void {
    var windows = try p.HeadlessWindows.init(allocator, foreground);
    defer windows.deinit();
    var fixture = params();
    defer fixture.deinit();
    var observer: Observer = .{};
    var window = try windows.open(fixture, .light);
    defer window.deinit();
    try window.setTitle("replacement");
    window.setInputHandler(try .init(allocator, Capture{ .counter = &observer }));
    window.onMoved(try .initOwned(allocator, Capture{ .counter = &observer }, Capture.call));
    var wake = (try window.frameWaker()).?;
    defer wake.deinit();
    var visual_native: Native = .{ .windows = &windows, .screens = &.{} };
    defer visual_native.deinit();
    var platform = try p.VisualTestPlatform.init(allocator, .init(&visual_native), foreground);
    defer platform.deinit();
    var host = MenuHost{ .map = Keymap.init(allocator) };
    defer host.map.deinit();
    try platform.platform().initAppMenus(allocator, &host);
    var path = p.NewPathTask.ready(.{ .success = try .init(allocator, "temporary") });
    path.deinit();
    var directory = p.PathsTask.ready(.{ .success = try .init(allocator, &.{ "first", "second" }) });
    directory.deinit();
    var rows = p.JumpListTask.ready(try .init(allocator, &.{ &.{"one"}, &.{ "two", "three" } }));
    rows.deinit();
    var result = p.CredentialsTask.ready(.{ .success = try .init(allocator, "fixture", "sample") });
    result.deinit();
}

test "platform.contract headless window and callback construction unwind at every allocation" {
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    try std.testing.checkAllAllocationFailures(a, allocationCases, .{fg});
}

test "platform.contract concrete input handler transfers through paint and configuration" {
    const ime = @import("../input.zig");
    const keyboard = @import("../window_keyboard.zig");
    const Field = struct {
        pub const App = struct {};
        pub const ClipboardItem = clip.ClipboardItem;
        pub const Window = struct {
            focus: ?u8,
            pub fn isFocused(self: *@This(), id: u8) bool {
                return self.focus == id;
            }
        };
        releases: *usize,
        pub fn deinit(self: *@This()) void {
            self.releases.* += 1;
        }
        pub fn acceptsTextInput(_: *@This(), _: *Window, _: *App) bool {
            return true;
        }
        pub fn textInputConfiguration(_: *@This(), _: *Window, _: *App) ime.TextInputConfiguration {
            return .{ .autocorrect = true, .input_action = .send };
        }
    };
    const Handler = ime.PlatformInputHandler(Field, struct {}, u8);
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindowsFor(Handler).init(a, fg);
    defer windows.deinit();
    var fixture = params();
    defer fixture.deinit();
    var backend = try windows.open(fixture, .light);
    defer backend.deinit();
    var window = Field.Window{ .focus = 3 };
    var app = Field.App{};
    var releases: usize = 0;
    var text = keyboard.WindowTextInput(Handler, p.PlatformWindowFor(Handler)).init(&window, &app, &backend);
    try expect(text.handleInput(4, .init(.{}, .{ .releases = &releases })) == null);
    try eq(1, releases);
    text.finishFrame(text.handleInput(3, .init(.{}, .{ .releases = &releases })));
    try eq(3, text.state.focused_text_input.?);
    try expect(text.state.last_text_input_configuration.?.autocorrect);
    text.notifyTextInputChanged(3);
    text.notifyTextSelectionChanged(3);
    var painted = text.beginFrame().?;
    try eq(3, painted.focusId().?);
    try expect(text.beginFrame() == null);
    painted.deinit();
    text.finishFrame(null);
    try expect(text.state.focused_text_input == null);
    try eq(2, releases);
}

test "platform.contract native view bridge uninstalls all borrowed callbacks synchronously" {
    const native = @import("../native_view.zig");
    const Down = @import("../interactive.zig").KeyDownEvent;
    const CaptureWindow = struct {
        focus: ?p.NativeViewId = null,
        hits: p.Slot(p.HitTestNativeViewCallback) = .{},
        focused: p.Slot(p.NativeViewCallback) = .{},
        keys_down: p.Slot(p.NativeKeyCallback) = .{},
        changes: usize = 0,
        pub fn deinit(self: *@This()) void {
            self.hits.deinit();
            self.focused.deinit();
            self.keys_down.deinit();
        }
        pub fn attachNativeView(_: *@This(), _: p.NativeViewId, _: *anyopaque) ?native.Attachment {
            return null;
        }
        pub fn setFocusedNativeView(self: *@This(), id: ?p.NativeViewId) void {
            self.focus = id;
        }
        pub fn onHitTestNativeView(self: *@This(), callback: p.HitTestNativeViewCallback) void {
            self.hits.replace(callback);
        }
        pub fn onNativeViewFocused(self: *@This(), callback: p.NativeViewCallback) void {
            self.focused.replace(callback);
        }
        pub fn onKeyDownBeforeNativeView(self: *@This(), callback: p.NativeKeyCallback) void {
            self.keys_down.replace(callback);
        }

        fn hit(_: *anyopaque, _: p.Point) ?p.NativeViewId {
            return .FIRST;
        }
        fn changed(ctx: *anyopaque, _: p.NativeViewId) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.changes += 1;
        }
        fn before(_: *anyopaque, key: Down) bool {
            return key.is_held;
        }
    };
    var source = CaptureWindow{};
    var bridge = @import("window.zig").NativeViewBridge(*CaptureWindow){ .window = &source };
    const backend = bridge.backend();
    const key = Down{ .keystroke = .{ .key = "tab" }, .is_held = true };
    backend.set_callbacks.?(backend.context, .{
        .context = &source,
        .hit_test_native_view = CaptureWindow.hit,
        .on_native_view_focused = CaptureWindow.changed,
        .key_down_before_native_view = CaptureWindow.before,
    });
    try std.testing.expectError(error.UnsupportedPlatform, backend.attach_native_view.?(backend.context, .FIRST, &source));
    backend.set_focused_native_view.?(backend.context, .FIRST);
    try expect(source.focus != null);
    try eq(p.NativeViewId.FIRST, source.hits.invoke(.{.{}}).?.?);
    _ = source.focused.invoke(.{.FIRST});
    try expect(source.keys_down.invoke(.{key}).?);
    try eq(1, source.changes);
    backend.set_callbacks.?(backend.context, null);
    _ = source.focused.invoke(.{.FIRST});
    try eq(1, source.changes);
    try expect(source.hits.invoke(.{.{}}).? == null and !source.keys_down.invoke(.{key}).?);
    bridge.deinit();
}

test "platform.contract separate owner pins borrowed backend until the last clone" {
    const Provider = struct {
        drops: *usize,
        backend: Native,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
            self.backend.deinit();
            a.destroy(self);
        }
    };
    var runtime = try scheduler.TestRuntime.init(a, std.testing.io, .{});
    defer runtime.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var windows = try p.HeadlessWindows.init(a, fg);
    defer windows.deinit();
    var drops: usize = 0;
    const provider = try a.create(Provider);
    provider.* = .{ .drops = &drops, .backend = .{ .windows = &windows, .screens = &.{} } };
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, p.Platform.initPinnedOwner(failing.allocator(), &provider.backend, provider));
    try eq(0, drops);
    var platform = try p.Platform.initPinnedOwner(a, &provider.backend, provider);
    var clone = platform.clone();
    platform.deinit();
    try eq(0, drops);
    try expect(clone.platformInfo().isMac());
    clone.setCursorStyle(.arrow);
    clone.deinit();
    try eq(1, drops);
}
