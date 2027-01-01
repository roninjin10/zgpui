//! Bridge MacWindow ownership, native responder events and modal prompts to
//! PlatformWindowFor. Zig rewrite under Apache-2.0 of window integration in
//! crates/gpui_platform_macos/src/platform.rs and window.rs.
const std = @import("std");
const t = @import("../platform_types.zig");
const keys = @import("../keystroke.zig");
const input = @import("../interactive.zig");
const views = @import("../native_view.zig");
const display_api = @import("../apple_display.zig");
const executor = @import("../executor.zig");
const Reply = @import("completion.zig").Reply;
const Id = *anyopaque;
const Allocator = std.mem.Allocator;

pub fn debugJson(arena: *std.heap.ArenaAllocator, data: anytype) std.json.Value {
    _ = arena.reset(.retain_capacity);
    const a = arena.allocator();
    const bytes = std.json.Stringify.valueAlloc(a, data, .{}) catch return .null;
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch .null;
}

fn Hooks(comptime p: type) type {
    return struct {
        request_frame: p.Slot(p.FrameCallback) = .{},
        input: p.Slot(p.InputCallback) = .{},
        active_status_change: p.Slot(p.BoolCallback) = .{},
        visibility_change: p.Slot(p.VisibilityCallback) = .{},
        hover_status_change: p.Slot(p.BoolCallback) = .{},
        resize: p.Slot(p.ResizeCallback) = .{},
        moved: p.Slot(p.VoidCallback) = .{},
        display_changed: p.Slot(p.VoidCallback) = .{},
        should_close: p.Slot(p.PredicateCallback) = .{},
        close: p.Slot(p.VoidCallback) = .{},
        appearance_changed: p.Slot(p.VoidCallback) = .{},
        move_tab_to_new_window: p.Slot(p.VoidCallback) = .{},
        merge_all_windows: p.Slot(p.VoidCallback) = .{},
        select_next_tab: p.Slot(p.VoidCallback) = .{},
        select_previous_tab: p.Slot(p.VoidCallback) = .{},
        toggle_tab_bar: p.Slot(p.VoidCallback) = .{},
        hit_test_native_view: p.Slot(p.HitTestNativeViewCallback) = .{},
        native_view_focused: p.Slot(p.NativeViewCallback) = .{},
        key_down_before_native_view: p.Slot(p.NativeKeyCallback) = .{},
        fn deinit(self: *@This()) void {
            inline for (@typeInfo(@This()).@"struct".field_names) |field| @field(self, field).deinit();
        }
    };
}

/// initOwned pins this value before the first callback registration. The
/// native owner unregisters its IMPs and closes the window before we free
/// callback captures. Slot handles replacement or destruction during dispatch.
pub fn Adapter(comptime p: type, comptime w: type) type {
    return struct {
        const Self = @This();
        const Window = p.PlatformWindow;
        const Editor = @import("../window.zig").Window.PlatformInputHandler;
        const Accessibility = @import("../apple_accessibility.zig").Adapter;
        portable_input: ?p.AnyInputHandler = null,
        accessibility: ?Accessibility = null,
        callbacks_owner: ?p.A11yCallbacks = null,
        a: Allocator,
        native: *w.MacWindow,
        foreground: executor.ForegroundExecutor,
        hooks: Hooks(p) = .{},
        screen: display_api.MacDisplay = undefined,
        title: []const u8 = &.{},
        saved: ?[]u8 = null,
        tabs: []p.SystemWindowTab = &.{},
        arena: std.heap.ArenaAllocator,

        pub fn wrap(native: *w.MacWindow, fg: executor.ForegroundExecutor) !Window {
            const a = native.allocator;
            const owned = fg.clone();
            errdefer owned.deinit();
            return Window.initOwned(a, Self{ .a = a, .native = native, .foreground = owned, .arena = .init(a) });
        }
        pub fn deinit(self: *Self) void {
            const backend = self.native.nativeViewBackend();
            backend.set_callbacks.?(backend.context, null);
            self.detachAccessibility();
            if (self.portable_input) |*handler| handler.deinit();
            self.native.deinit();
            self.hooks.deinit();
            self.foreground.deinit();
            self.a.free(self.title);
            if (self.saved) |bytes| self.a.free(bytes);
            self.clearTabs();
            self.arena.deinit();
        }
        fn cast(ctx: ?Id) *Self {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn install(self: *Self, comptime field: []const u8, comptime bridge: anytype, cb: anytype) void {
            var callbacks = self.native.callbacks;
            callbacks.context = self;
            @field(callbacks, field) = bridge;
            self.native.setCallbacks(callbacks);
            @field(self.hooks, field).replace(cb);
        }

        fn installViews(self: *Self) void {
            const backend = self.native.nativeViewBackend();
            backend.set_callbacks.?(backend.context, .{
                .context = self,
                .hit_test_native_view = hitTestNativeViewEvent,
                .on_native_view_focused = nativeViewFocusedEvent,
                .key_down_before_native_view = keyDownBeforeNativeViewEvent,
            });
        }
        pub fn onRequestFrame(self: *Self, cb: p.FrameCallback) void {
            self.install("request_frame", requestFrameEvent, cb);
        }
        fn requestFrameEvent(ctx: ?Id, arg: t.RequestFrameOptions) void {
            _ = cast(ctx).hooks.request_frame.invoke(.{arg});
        }
        pub fn onInput(self: *Self, cb: p.InputCallback) void {
            self.install("input", inputEvent, cb);
        }
        fn inputEvent(ctx: ?Id, arg: input.PlatformInput) p.DispatchEventResult {
            return cast(ctx).hooks.input.invoke(.{&arg}) orelse .{};
        }
        pub fn onActiveStatusChange(self: *Self, cb: p.BoolCallback) void {
            self.install("active_status_change", activeStatusChangeEvent, cb);
        }
        fn activeStatusChangeEvent(ctx: ?Id, arg: bool) void {
            const self = cast(ctx);
            self.updateAccessibilityFocus(arg);
            _ = self.hooks.active_status_change.invoke(.{arg});
        }
        pub fn onVisibilityChange(self: *Self, cb: p.VisibilityCallback) void {
            self.install("visibility_change", visibilityChangeEvent, cb);
        }
        fn visibilityChangeEvent(ctx: ?Id, arg: t.WindowVisibility) void {
            _ = cast(ctx).hooks.visibility_change.invoke(.{arg});
        }
        pub fn onHoverStatusChange(self: *Self, cb: p.BoolCallback) void {
            self.install("hover_status_change", hoverStatusChangeEvent, cb);
        }
        fn hoverStatusChangeEvent(ctx: ?Id, arg: bool) void {
            _ = cast(ctx).hooks.hover_status_change.invoke(.{arg});
        }
        pub fn onResize(self: *Self, cb: p.ResizeCallback) void {
            self.install("resize", resizeEvent, cb);
        }
        fn resizeEvent(ctx: ?Id, size: p.Size, scale: f32) void {
            _ = cast(ctx).hooks.resize.invoke(.{ size, scale });
        }
        pub fn onMoved(self: *Self, cb: p.VoidCallback) void {
            self.install("moved", movedEvent, cb);
        }
        fn movedEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.moved.invoke(.{});
        }
        pub fn onDisplayChanged(self: *Self, cb: p.VoidCallback) void {
            self.install("display_changed", displayChangedEvent, cb);
        }
        fn displayChangedEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.display_changed.invoke(.{});
        }
        pub fn onShouldClose(self: *Self, cb: p.PredicateCallback) void {
            self.install("should_close", shouldCloseEvent, cb);
        }
        fn shouldCloseEvent(ctx: ?Id) bool {
            return cast(ctx).hooks.should_close.invoke(.{}) orelse true;
        }
        pub fn onClose(self: *Self, cb: p.VoidCallback) void {
            self.install("close", closeEvent, cb);
        }
        fn closeEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.close.invokeOnce(.{});
        }
        pub fn onAppearanceChanged(self: *Self, cb: p.VoidCallback) void {
            self.install("appearance_changed", appearanceChangedEvent, cb);
        }
        fn appearanceChangedEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.appearance_changed.invoke(.{});
        }
        pub fn onMoveTabToNewWindow(self: *Self, cb: p.VoidCallback) void {
            self.install("move_tab_to_new_window", moveTabToNewWindowEvent, cb);
        }
        fn moveTabToNewWindowEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.move_tab_to_new_window.invoke(.{});
        }
        pub fn onMergeAllWindows(self: *Self, cb: p.VoidCallback) void {
            self.install("merge_all_windows", mergeAllWindowsEvent, cb);
        }
        fn mergeAllWindowsEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.merge_all_windows.invoke(.{});
        }
        pub fn onSelectNextTab(self: *Self, cb: p.VoidCallback) void {
            self.install("select_next_tab", selectNextTabEvent, cb);
        }
        fn selectNextTabEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.select_next_tab.invoke(.{});
        }
        pub fn onSelectPreviousTab(self: *Self, cb: p.VoidCallback) void {
            self.install("select_previous_tab", selectPreviousTabEvent, cb);
        }
        fn selectPreviousTabEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.select_previous_tab.invoke(.{});
        }
        pub fn onToggleTabBar(self: *Self, cb: p.VoidCallback) void {
            self.install("toggle_tab_bar", toggleTabBarEvent, cb);
        }
        fn toggleTabBarEvent(ctx: ?Id) void {
            _ = cast(ctx).hooks.toggle_tab_bar.invoke(.{});
        }
        pub fn onHitTestNativeView(self: *Self, cb: p.HitTestNativeViewCallback) void {
            self.installViews();
            self.hooks.hit_test_native_view.replace(cb);
        }
        fn hitTestNativeViewEvent(ctx: Id, arg: p.Point) ?p.NativeViewId {
            return cast(ctx).hooks.hit_test_native_view.invoke(.{arg}) orelse null;
        }
        pub fn onNativeViewFocused(self: *Self, cb: p.NativeViewCallback) void {
            self.installViews();
            self.hooks.native_view_focused.replace(cb);
        }
        fn nativeViewFocusedEvent(ctx: Id, arg: p.NativeViewId) void {
            const self = cast(ctx);
            self.updateAccessibilityFocus(false);
            _ = self.hooks.native_view_focused.invoke(.{arg});
        }
        pub fn onKeyDownBeforeNativeView(self: *Self, cb: p.NativeKeyCallback) void {
            self.installViews();
            self.hooks.key_down_before_native_view.replace(cb);
        }
        fn keyDownBeforeNativeViewEvent(ctx: Id, arg: input.KeyDownEvent) bool {
            return cast(ctx).hooks.key_down_before_native_view.invoke(.{arg}) orelse false;
        }
        pub fn bounds(self: *Self) p.Bounds {
            return self.native.bounds();
        }
        pub fn isMaximized(self: *Self) bool {
            return self.native.isMaximized();
        }
        pub fn windowBounds(self: *Self) t.WindowBounds {
            return self.native.windowBounds();
        }
        pub fn contentSize(self: *Self) p.Size {
            return self.native.contentSize();
        }
        pub fn scaleFactor(self: *Self) f32 {
            return self.native.scaleFactor();
        }
        pub fn appearance(self: *Self) t.WindowAppearance {
            return self.native.appearance();
        }
        pub fn mousePosition(self: *Self) p.Point {
            return self.native.mousePosition();
        }
        pub fn modifiers(self: *Self) keys.Modifiers {
            return self.native.modifiers();
        }
        pub fn capslock(self: *Self) keys.Capslock {
            return self.native.capslock();
        }
        pub fn activate(self: *Self) void {
            return self.native.activate();
        }
        pub fn requestAttention(self: *Self) void {
            return self.native.requestAttention();
        }
        pub fn isActive(self: *Self) bool {
            return self.native.isActive();
        }
        pub fn visibility(self: *Self) t.WindowVisibility {
            return self.native.visibility();
        }
        pub fn isHovered(self: *Self) bool {
            return self.native.isHovered();
        }
        pub fn backgroundAppearance(self: *Self) t.WindowBackgroundAppearance {
            return self.native.backgroundAppearance();
        }
        pub fn minimize(self: *Self) void {
            return self.native.minimize();
        }
        pub fn zoom(self: *Self) !void {
            return self.native.zoom();
        }
        pub fn toggleFullscreen(self: *Self) !void {
            return self.native.toggleFullscreen();
        }
        pub fn isFullscreen(self: *Self) bool {
            return self.native.isFullscreen();
        }
        pub fn scheduleFrame(self: *Self) void {
            return self.native.scheduleFrame();
        }
        pub fn spriteAtlas(self: *Self) p.PlatformAtlas {
            return self.native.spriteAtlas();
        }
        pub fn isSubpixelRenderingSupported(self: *Self) bool {
            return self.native.isSubpixelRenderingSupported();
        }
        pub fn startWindowMove(self: *Self) void {
            return self.native.startWindowMove();
        }
        pub fn canStartExternalDrag(self: *Self) bool {
            return self.native.canStartExternalDrag();
        }
        pub fn playSystemBell(self: *Self) void {
            return self.native.playSystemBell();
        }
        fn detachAccessibility(self: *Self) void {
            if (self.accessibility) |*adapter| adapter.deinit();
            self.accessibility = null;
            if (self.callbacks_owner) |*owned| owned.deinit();
            self.callbacks_owner = null;
        }
        fn updateAccessibilityFocus(self: *Self, focus: bool) void {
            const adapter = self.accessibility orelse return;
            var events = (adapter.updateViewFocusState(focus) catch |err| return self.native.report(err)) orelse return;
            events.raise();
        }
        pub fn a11yInit(self: *Self, callbacks: p.A11yCallbacks) void {
            self.detachAccessibility();
            if (callbacks.queue) |queue| {
                self.callbacks_owner = callbacks;
                self.accessibility = Accessibility.init(self.a, self.native.view, queue.*, .system) catch |err| {
                    self.native.report(err);
                    self.native.a11yInit(queue.*);
                    return;
                };
                self.updateAccessibilityFocus(self.native.isActive());
            } else self.native.accessibility.initExternal(callbacks);
        }
        pub fn a11yTreeUpdate(self: *Self, value: @import("../a11y.zig").TreeUpdate) void {
            var update = value;
            defer update.deinit();
            if (self.accessibility) |adapter| {
                var events = (adapter.updateIfActive(update) catch |err| return self.native.report(err)) orelse return;
                events.raise();
            } else self.native.a11yTreeUpdate(update) catch |err| self.native.report(err);
        }
        pub fn a11yUpdateWindowBounds(self: *Self) void {
            if (self.accessibility) |adapter| return adapter.refreshGeometry();
            return self.native.a11yUpdateWindowBounds();
        }
        pub fn canPreviewFiles(self: *Self) bool {
            return self.native.canPreviewFiles();
        }
        pub fn toggleSimpleFullscreen(self: *Self) void {
            return self.native.toggleSimpleFullscreen();
        }
        pub fn isSimpleFullscreen(self: *Self) bool {
            return self.native.isSimpleFullscreen();
        }
        pub fn showCharacterPalette(self: *Self) void {
            return self.native.showCharacterPalette();
        }
        pub fn tabBarVisible(self: *Self) bool {
            return self.native.tabBarVisible();
        }
        pub fn mergeAllWindows(self: *Self) void {
            return self.native.mergeAllWindows();
        }
        pub fn moveTabToNewWindow(self: *Self) void {
            return self.native.moveTabToNewWindow();
        }
        pub fn toggleWindowTabOverview(self: *Self) void {
            return self.native.toggleWindowTabOverview();
        }
        pub fn windowHandle(self: *Self) !p.NativeWindowHandle {
            return .{ .app_kit = self.native.windowHandle() };
        }
        pub fn displayHandle(_: *Self) !p.NativeDisplayHandle {
            return .app_kit;
        }
        pub fn getRawHandle(self: *Self) ?Id {
            return self.native.nativeWindow();
        }
        pub fn resize(self: *Self, size: p.Size) !void {
            self.native.resize(size);
        }
        pub fn setBounds(self: *Self, value: p.Bounds, id: ?t.DisplayId) !void {
            self.native.setBounds(value, id);
        }
        pub fn display(self: *Self) ?p.PlatformDisplay {
            self.screen = self.native.display() orelse return null;
            return .init(&self.screen);
        }
        pub fn setTextInputConfiguration(_: *Self, _: @import("../input.zig").TextInputConfiguration) void {}
        pub fn setInputHandler(self: *Self, handler: p.AnyInputHandler) void {
            if (self.portable_input) |*old| old.deinit();
            self.portable_input = null;
            if (handler.get(Editor)) |ptr| {
                self.native.setInputHandler(.fromBox(handler.allocator, ptr));
            } else {
                if (self.native.takeInputHandler()) |prev| {
                    var old = prev;
                    old.deinit();
                }
                self.portable_input = handler;
            }
        }
        pub fn takeInputHandler(self: *Self) ?p.AnyInputHandler {
            if (self.portable_input) |handler| {
                self.portable_input = null;
                return handler;
            }
            var input_handler = self.native.takeInputHandler() orelse return null;
            const allocator = input_handler.allocator;
            const box = input_handler.releaseBox(Editor) orelse {
                self.native.restoreHandler(&input_handler);
                return null;
            };
            return .fromBox(allocator, box);
        }
        pub fn updateImePosition(self: *Self, rect: p.Bounds) void {
            self.native.updateImePosition(rect);
        }
        pub fn prompt(self: *Self, level: t.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const t.PromptButton) ?p.PromptTask {
            var pair = Reply(usize).init(self.a, self.native.io, self.foreground) catch |err| {
                self.native.report(err);
                return null;
            };
            self.native.prompt(level, message, detail, answers, .{
                .context = pair.sender,
                .call = answer,
                .destroy = dropAnswer,
            }) catch |err| {
                pair.task.deinit();
                pair.sender.release();
                self.native.report(err);
                return null;
            };
            return pair.task;
        }
        fn answer(ctx: ?Id, index: ?usize) void {
            const sender: *Reply(usize) = @ptrCast(@alignCast(ctx.?));
            if (index) |value| sender.complete(value);
        }
        fn dropAnswer(ctx: ?Id) void {
            const sender: *Reply(usize) = @ptrCast(@alignCast(ctx.?));
            sender.release();
        }
        pub fn setBackgroundAppearance(self: *Self, value: t.WindowBackgroundAppearance) void {
            self.native.setBackgroundAppearance(value) catch |err| self.native.report(err);
        }
        pub fn getTitle(self: *Self) []const u8 {
            const title = self.native.getTitle(self.a) catch |err| {
                self.native.report(err);
                return self.title;
            };
            self.a.free(self.title);
            self.title = title;
            return self.title;
        }
        pub fn setTitle(self: *Self, title: []const u8) !void {
            try self.native.setTitle(title);
        }
        pub fn setNativeTitlebarVisibility(self: *Self, value: bool) void {
            self.native.setNativeTitlebarVisibility(value);
        }
        pub fn titlebarDoubleClick(self: *Self, resizable: bool, minimizable: bool) void {
            self.native.titlebarDoubleClick(resizable, minimizable);
        }
        pub fn debugState(self: *Self) std.json.Value {
            return debugJson(&self.arena, self.native.debugState());
        }
        pub fn frameWaker(self: *Self) !?p.FrameWaker {
            var wake = self.native.frameWaker() orelse return null;
            errdefer wake.deinit();
            return try p.FrameWaker.initOwned(self.a, wake, struct {
                fn run(value: *w.FrameWaker) !void {
                    value.wake();
                }
            }.run);
        }
        pub fn draw(self: *Self, scene: *const p.Scene) t.DrawOutcome {
            return self.native.draw(scene) catch |err| {
                self.native.report(err);
                return .deferred;
            };
        }
        pub fn gpuSpecs(self: *Self) !?p.GpuSpecs {
            const specs = try self.native.gpuSpecs(self.a);
            return .{ .allocator = specs.allocator, .driver_name = specs.driver_name, .device_name = specs.device_name, .driver_info = specs.driver_info, .is_software_emulated = specs.is_software_emulated };
        }
        pub fn renderToImage(self: *Self, scene: *const p.Scene) !p.BgraImage {
            var image = try self.native.renderToImage(scene);
            errdefer image.deinit();
            const size = image.size();
            return try p.BgraImage.fromBgra(image.allocator, @intCast(size.width.value), @intCast(size.height.value), image.bytes);
        }
        pub fn startExternalDrag(self: *Self, payload: *const input.ExternalDragPayload) bool {
            return self.native.startExternalDrag(payload.*);
        }
        pub fn attachNativeView(self: *Self, id: p.NativeViewId, view: Id) ?views.Attachment {
            return self.native.attachNativeView(id, view) catch |err| {
                self.native.report(err);
                return null;
            };
        }
        pub fn setFocusedNativeView(self: *Self, id: ?p.NativeViewId) void {
            self.native.setFocusedNativeView(id);
            self.updateAccessibilityFocus(id == null and self.native.isActive());
        }
        pub fn previewFile(self: *Self, path: []const u8, dismiss: []const keys.KeybindingKeystroke) void {
            self.native.previewFile(path, dismiss) catch |err| self.native.report(err);
        }
        pub fn nativeWindowState(self: *Self) ?[]const u8 {
            const next = self.native.nativeWindowState(self.a) catch |err| {
                self.native.report(err);
                return null;
            };
            if (self.saved) |bytes| self.a.free(bytes);
            self.saved = next;
            return self.saved;
        }
        pub fn restoreNativeWindowState(self: *Self, state: []const u8) void {
            self.native.restoreNativeWindowState(state) catch |err| self.native.report(err);
        }
        pub fn setEdited(self: *Self, value: bool) void {
            self.native.setEdited(value);
        }
        pub fn setDocumentPath(self: *Self, path: ?[]const u8) void {
            self.native.setDocumentPath(path) catch |err| self.native.report(err);
        }
        pub fn setTrafficLightPosition(self: *Self, pos: p.Point) void {
            self.native.setTrafficLightPosition(pos);
        }
        pub fn setTabbingIdentifier(self: *Self, value: ?[]const u8) void {
            self.native.setTabbingIdentifier(value) catch |err| self.native.report(err);
        }
        fn clearTabs(self: *Self) void {
            for (self.tabs) |*tab| tab.deinit();
            self.a.free(self.tabs);
            self.tabs = &.{};
        }
        pub fn tabbedWindows(self: *Self) ?[]const p.SystemWindowTab {
            const tabs = (self.native.tabbedWindows(self.a) catch |err| {
                self.native.report(err);
                return null;
            }) orelse return null;
            defer w.SystemWindowTab.free(self.a, tabs);
            const result = self.a.alloc(p.SystemWindowTab, tabs.len) catch |err| {
                self.native.report(err);
                return null;
            };
            for (result, tabs) |*dest, tab| dest.* = .{
                .id = tab.handle,
                .handle = tab.handle,
                .title = tab.title.clone(),
                .last_active_at = .now(self.native.io, .awake),
            };
            self.clearTabs();
            self.tabs = result;
            return self.tabs;
        }
    };
}

/// Exercise both callback bridges with synthetic native state. No NSWindow,
/// NSView, display link or renderer is created or accessed.
pub fn IntegrationTests(comptime p: type, comptime w: type) type {
    return struct {
        const testing = std.testing;
        const Probe = struct {
            inputs: usize = 0,
            focused: ?p.NativeViewId = null,
            position: ?p.Point = null,
            keys: usize = 0,
            closes: usize = 0,
            fn event(self: *@This(), value: *const input.PlatformInput) p.DispatchEventResult {
                if (value.* == .modifiers_changed) self.inputs += 1;
                return .{ .propagate = false, .default_prevented = true };
            }
            fn focus(self: *@This(), id: p.NativeViewId) void {
                self.focused = id;
            }
            fn hit(self: *@This(), point: p.Point) ?p.NativeViewId {
                self.position = point;
                return if (point.x.value < 40) self.focused else null;
            }
            fn beforeKey(self: *@This(), key: input.KeyDownEvent) bool {
                self.keys += 1;
                return key.keystroke.modifiers.platform and std.mem.eql(u8, key.keystroke.key, "k");
            }
            fn close(self: *@This()) void {
                self.closes += 1;
            }
            fn shouldClose(_: *@This()) bool {
                return false;
            }
        };

        test "portable window routes native input, modifier deduplication, focus and one-shot close" {
            var cursor: w.CursorVisible = .init(true);
            var raw = w.MacWindow{
                .allocator = testing.allocator,
                .io = testing.io,
                .handle = @fromBackingInt(4),
                .cursor_visible = &cursor,
                .window = undefined,
                .view = undefined,
                .renderer = undefined,
            };
            var adapter = Adapter(p, w){
                .native = &raw,
                .a = testing.allocator,
                .foreground = undefined,
                .arena = .init(testing.allocator),
            };
            defer adapter.hooks.deinit();
            defer adapter.arena.deinit();
            var handle = p.PlatformWindow.init(&adapter);
            defer handle.deinit();
            var probe: Probe = .{};
            handle.onInput(.init(&probe, Probe.event));
            handle.onNativeViewFocused(.init(&probe, Probe.focus));
            handle.onHitTestNativeView(.init(&probe, Probe.hit));
            handle.onKeyDownBeforeNativeView(.init(&probe, Probe.beforeKey));
            handle.onClose(.init(&probe, Probe.close));
            handle.onShouldClose(.init(&probe, Probe.shouldClose));
            const event: input.PlatformInput = .{ .modifiers_changed = .{ .modifiers = .command() } };
            const result = raw.dispatch(event);
            try testing.expect(!result.propagate and result.default_prevented);
            _ = raw.dispatch(event);
            try testing.expectEqual(1, probe.inputs);
            const hooks = raw.views.callbacks.?;
            hooks.on_native_view_focused(hooks.context, .{ .value = 123 });
            try testing.expectEqual(123, probe.focused.?.value);
            const pos = p.Point.init(.init(20), .init(60));
            try testing.expectEqual(probe.focused, hooks.hit_test_native_view(hooks.context, pos));
            try testing.expectEqual(pos, probe.position.?);
            try testing.expectEqual(null, hooks.hit_test_native_view(hooks.context, .init(.init(50), .init(60))));
            try testing.expect(!hooks.key_down_before_native_view(hooks.context, .{ .keystroke = .{ .key = "k" } }));
            try testing.expect(hooks.key_down_before_native_view(hooks.context, .{ .keystroke = .{ .key = "k", .modifiers = .command() } }));
            try testing.expectEqual(2, probe.keys);
            try testing.expect(!raw.emit("should_close", .{}).?);
            raw.callbacks.close.?(raw.callbacks.context);
            raw.callbacks.close.?(raw.callbacks.context);
            try testing.expectEqual(1, probe.closes);
        }
    };
}
