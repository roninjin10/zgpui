//! Runtime interface to a native window. See platform.zig for ownership.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geo = @import("../geometry.zig");
const a11y = @import("../a11y.zig");
const input = @import("../input.zig");
const events = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const native = @import("../native_view.zig");
const p = @import("../platform.zig");
const t = @import("../platform_types.zig");
const binding = @import("binding.zig");

/// Native handles are borrowed from the open window, including any object
/// pointers. Their use is confined to the owning platform thread.
pub const NativeWindowHandle = union(enum) {
    app_kit: *anyopaque,
    ui_kit: *anyopaque,
    win32: struct { hwnd: *anyopaque, instance: ?*anyopaque = null },
    x11: struct { window: u64, visual_id: u64 = 0 },
    wayland: *anyopaque,
    android: *anyopaque,
    web: u32,
    other: *anyopaque,
};

pub const NativeDisplayHandle = union(enum) {
    app_kit,
    ui_kit,
    windows,
    x11: struct { display: *anyopaque, screen: i32 },
    wayland: *anyopaque,
    android,
    web,
    other: *anyopaque,
};

pub fn PlatformWindowFor(comptime Handler: type) type {
    return struct {
        const Self = @This();

        /// Keep the bridge at a stable address until NativeViews.deinit.
        /// Drawing the scene remains the window backend's responsibility.
        pub fn nativeViewBridge(self: Self) NativeViewBridge(Self) {
            return .{ .window = self.clone() };
        }

        pub const Methods = struct {
            windowHandle: ?fn () anyerror!NativeWindowHandle,
            displayHandle: ?fn () anyerror!NativeDisplayHandle,
            bounds: fn () p.Bounds,
            isMaximized: fn () bool,
            windowBounds: fn () t.WindowBounds,
            innerWindowBounds: ?fn () t.WindowBounds,
            contentSize: fn () p.Size,
            resize: fn (p.Size) anyerror!void,
            setBounds: ?fn (p.Bounds, ?t.DisplayId) anyerror!void,
            scaleFactor: fn () f32,
            appearance: fn () t.WindowAppearance,
            display: fn () ?p.PlatformDisplay,
            mousePosition: fn () p.Point,
            modifiers: fn () keys.Modifiers,
            capslock: fn () keys.Capslock,
            setInputHandler: fn (Handler) void,
            takeInputHandler: fn () ?Handler,
            prompt: fn (t.PromptLevel, []const u8, ?[]const u8, []const t.PromptButton) ?p.PromptTask,
            activate: fn () void,
            requestAttention: ?fn () void,
            isActive: fn () bool,
            visibility: fn () t.WindowVisibility,
            isHovered: fn () bool,
            backgroundAppearance: fn () t.WindowBackgroundAppearance,
            setBackgroundAppearance: fn (t.WindowBackgroundAppearance) void,
            getTitle: ?fn () []const u8,
            setTitle: fn ([]const u8) anyerror!void,
            setNativeTitlebarVisibility: ?fn (bool) void,
            titlebarDoubleClick: ?fn (bool, bool) void,
            minimize: fn () void,
            zoom: fn () anyerror!void,
            toggleFullscreen: fn () anyerror!void,
            isFullscreen: fn () bool,
            debugState: ?fn () std.json.Value,
            frameWaker: ?fn () anyerror!?p.FrameWaker,
            onRequestFrame: fn (p.FrameCallback) void,
            onInput: fn (p.InputCallback) void,
            onActiveStatusChange: fn (p.BoolCallback) void,
            onVisibilityChange: fn (p.VisibilityCallback) void,
            onHoverStatusChange: fn (p.BoolCallback) void,
            onResize: fn (p.ResizeCallback) void,
            onMoved: fn (p.VoidCallback) void,
            onDisplayChanged: fn (p.VoidCallback) void,
            onShouldClose: fn (p.PredicateCallback) void,
            onClose: fn (p.VoidCallback) void,
            onAppearanceChanged: fn (p.VoidCallback) void,
            draw: fn (*const p.Scene) t.DrawOutcome,
            scheduleFrame: ?fn () anyerror!void,
            spriteAtlas: fn () p.PlatformAtlas,
            isSubpixelRenderingSupported: fn () bool,
            gpuSpecs: fn () anyerror!?p.GpuSpecs,
            showWindowMenu: ?fn (p.Point) void,
            windowControls: ?fn () t.WindowControls,
            onHitTestWindowControl: ?fn (p.ControlCallback) void,
            startWindowMove: ?fn () void,
            startWindowResize: ?fn (t.ResizeEdge) void,
            canStartExternalDrag: ?fn () bool,
            startExternalDrag: ?fn (*const events.ExternalDragPayload) bool,
            updateImePosition: fn (p.Bounds) void,
            playSystemBell: ?fn () void,
            a11yInit: ?fn (p.A11yCallbacks) void,
            a11yTreeUpdate: ?fn (a11y.TreeUpdate) void,
            a11yUpdateWindowBounds: ?fn () void,
            attachNativeView: ?fn (p.NativeViewId, *anyopaque) ?native.Attachment,
            setFocusedNativeView: ?fn (?p.NativeViewId) void,
            onHitTestNativeView: ?fn (p.HitTestNativeViewCallback) void,
            onNativeViewFocused: ?fn (p.NativeViewCallback) void,
            onKeyDownBeforeNativeView: ?fn (p.NativeKeyCallback) void,
            canPreviewFiles: ?fn () bool,
            previewFile: ?fn ([]const u8, []const keys.KeybindingKeystroke) void,
            nativeWindowState: ?fn () ?[]const u8,
            restoreNativeWindowState: ?fn ([]const u8) void,
            windowDecorations: ?fn () t.Decorations,
            onButtonLayoutChanged: ?fn (p.VoidCallback) void,
            setClientInset: ?fn (geo.Pixels) void,
            setAppId: ?fn ([]const u8) void,
            setInputRegion: ?fn (?[]const p.Bounds) void,
            insets: ?fn () t.WindowInsets,
            onInsetsChanged: ?fn (p.InsetsCallback) void,
            showSoftKeyboard: ?fn () void,
            hideSoftKeyboard: ?fn () void,
            setTextInputConfiguration: ?fn (input.TextInputConfiguration) void,
            textInputStateChanged: ?fn (input.TextInputStateChange) void,
            setBackHandler: ?fn (p.VoidCallback) void,
            setBackEnabled: ?fn (bool) void,
            visualViewportBounds: ?fn () p.Bounds,
            onVisualViewportChanged: ?fn (p.VoidCallback) void,
            prepareFrame: ?fn () bool,
            setEdited: ?fn (bool) void,
            setDocumentPath: ?fn (?[]const u8) void,
            toggleSimpleFullscreen: ?fn () void,
            isSimpleFullscreen: ?fn () bool,
            setTrafficLightPosition: ?fn (p.Point) void,
            showCharacterPalette: ?fn () void,
            tabbedWindows: ?fn () ?[]const p.SystemWindowTab,
            tabBarVisible: ?fn () bool,
            onMoveTabToNewWindow: ?fn (p.VoidCallback) void,
            onMergeAllWindows: ?fn (p.VoidCallback) void,
            onSelectPreviousTab: ?fn (p.VoidCallback) void,
            onSelectNextTab: ?fn (p.VoidCallback) void,
            onToggleTabBar: ?fn (p.VoidCallback) void,
            mergeAllWindows: ?fn () void,
            moveTabToNewWindow: ?fn () void,
            toggleWindowTabOverview: ?fn () void,
            setTabbingIdentifier: ?fn (?[]const u8) void,
            getRawHandle: ?fn () ?*anyopaque,
            requestDecorations: ?fn (t.WindowDecorations) void,
            mapWindow: ?fn () anyerror!void,
            setExclusiveZone: ?fn (geo.Pixels) void,
            setExclusiveEdge: ?fn (t.layer_shell.Anchor) void,
            setClientCornerRadii: ?fn (geo.Corners(geo.Pixels)) void,
            renderToImage: ?fn (*const p.Scene) anyerror!p.BgraImage,
        };
        impl: binding.Binding(Methods),

        /// Borrow a native backend that outlives all uses of this handle.
        pub fn init(ptr: anytype) Self {
            return .{ .impl = .init(ptr) };
        }

        /// Move the backend on success. Its deinit runs after the final release.
        pub fn initOwned(a: Allocator, backend: anytype) !Self {
            return .{ .impl = try .initOwned(a, backend) };
        }
        pub fn clone(self: Self) Self {
            return .{ .impl = self.impl.clone() };
        }
        pub fn deinit(self: *Self) void {
            self.impl.deinit();
        }

        pub fn windowHandle(self: Self) anyerror!NativeWindowHandle {
            if (self.impl.has("windowHandle")) return self.impl.call("windowHandle", .{});
            return error.HandleUnavailable;
        }

        pub fn displayHandle(self: Self) anyerror!NativeDisplayHandle {
            if (self.impl.has("displayHandle")) return self.impl.call("displayHandle", .{});
            return error.HandleUnavailable;
        }

        pub fn bounds(self: Self) p.Bounds {
            return self.impl.call("bounds", .{});
        }

        pub fn isMaximized(self: Self) bool {
            return self.impl.call("isMaximized", .{});
        }

        pub fn windowBounds(self: Self) t.WindowBounds {
            return self.impl.call("windowBounds", .{});
        }

        pub fn innerWindowBounds(self: Self) t.WindowBounds {
            if (self.impl.has("innerWindowBounds")) return self.impl.call("innerWindowBounds", .{});
            return self.windowBounds();
        }

        pub fn contentSize(self: Self) p.Size {
            return self.impl.call("contentSize", .{});
        }

        pub fn resize(self: Self, size: p.Size) anyerror!void {
            return self.impl.call("resize", .{size});
        }

        /// Without native positioning support, resize just the content, preserving the frame insets.
        pub fn setBounds(self: Self, frame: p.Bounds, display_id: ?t.DisplayId) anyerror!void {
            if (self.impl.has("setBounds")) return self.impl.call("setBounds", .{ frame, display_id });
            if (self.isFullscreen()) return;
            const outer = self.bounds().size;
            const content = self.contentSize();
            return self.resize(.{
                .width = frame.size.width.sub(outer.width.sub(content.width)),
                .height = frame.size.height.sub(outer.height.sub(content.height)),
            });
        }

        pub fn scaleFactor(self: Self) f32 {
            return self.impl.call("scaleFactor", .{});
        }

        pub fn appearance(self: Self) t.WindowAppearance {
            return self.impl.call("appearance", .{});
        }

        pub fn display(self: Self) ?p.PlatformDisplay {
            return self.impl.call("display", .{});
        }

        pub fn mousePosition(self: Self) p.Point {
            return self.impl.call("mousePosition", .{});
        }

        pub fn modifiers(self: Self) keys.Modifiers {
            return self.impl.call("modifiers", .{});
        }

        pub fn capslock(self: Self) keys.Capslock {
            return self.impl.call("capslock", .{});
        }

        /// Transfer the handler, releasing the previous one.
        pub fn setInputHandler(self: Self, handler: Handler) void {
            return self.impl.call("setInputHandler", .{handler});
        }

        /// Transfer ownership of the last handler to the caller.
        pub fn takeInputHandler(self: Self) ?Handler {
            return self.impl.call("takeInputHandler", .{});
        }

        pub fn prompt(self: Self, level: t.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const t.PromptButton) ?p.PromptTask {
            return self.impl.call("prompt", .{ level, message, detail, answers });
        }

        pub fn activate(self: Self) void {
            return self.impl.call("activate", .{});
        }

        pub fn requestAttention(self: Self) void {
            if (self.impl.has("requestAttention")) return self.impl.call("requestAttention", .{});
        }

        pub fn isActive(self: Self) bool {
            return self.impl.call("isActive", .{});
        }

        pub fn visibility(self: Self) t.WindowVisibility {
            return self.impl.call("visibility", .{});
        }

        pub fn isHovered(self: Self) bool {
            return self.impl.call("isHovered", .{});
        }

        pub fn backgroundAppearance(self: Self) t.WindowBackgroundAppearance {
            return self.impl.call("backgroundAppearance", .{});
        }

        pub fn setBackgroundAppearance(self: Self, value: t.WindowBackgroundAppearance) void {
            return self.impl.call("setBackgroundAppearance", .{value});
        }

        pub fn getTitle(self: Self) []const u8 {
            if (self.impl.has("getTitle")) return self.impl.call("getTitle", .{});
            return "";
        }

        pub fn setTitle(self: Self, title: []const u8) anyerror!void {
            return self.impl.call("setTitle", .{title});
        }

        pub fn setNativeTitlebarVisibility(self: Self, visible: bool) void {
            if (self.impl.has("setNativeTitlebarVisibility")) return self.impl.call("setNativeTitlebarVisibility", .{visible});
        }

        pub fn titlebarDoubleClick(self: Self, resizable: bool, minimizable: bool) void {
            if (self.impl.has("titlebarDoubleClick")) return self.impl.call("titlebarDoubleClick", .{ resizable, minimizable });
        }

        pub fn minimize(self: Self) void {
            return self.impl.call("minimize", .{});
        }

        pub fn zoom(self: Self) anyerror!void {
            return self.impl.call("zoom", .{});
        }

        pub fn toggleFullscreen(self: Self) anyerror!void {
            return self.impl.call("toggleFullscreen", .{});
        }

        pub fn isFullscreen(self: Self) bool {
            return self.impl.call("isFullscreen", .{});
        }

        pub fn debugState(self: Self) std.json.Value {
            if (self.impl.has("debugState")) return self.impl.call("debugState", .{});
            return .null;
        }

        /// The caller releases the waker. It must be safe to invoke after closing.
        pub fn frameWaker(self: Self) anyerror!?p.FrameWaker {
            if (self.impl.has("frameWaker")) return self.impl.call("frameWaker", .{});
            return null;
        }

        pub fn onRequestFrame(self: Self, callback: p.FrameCallback) void {
            return self.impl.call("onRequestFrame", .{callback});
        }

        pub fn onInput(self: Self, callback: p.InputCallback) void {
            return self.impl.call("onInput", .{callback});
        }

        pub fn onActiveStatusChange(self: Self, callback: p.BoolCallback) void {
            return self.impl.call("onActiveStatusChange", .{callback});
        }

        pub fn onVisibilityChange(self: Self, callback: p.VisibilityCallback) void {
            return self.impl.call("onVisibilityChange", .{callback});
        }

        pub fn onHoverStatusChange(self: Self, callback: p.BoolCallback) void {
            return self.impl.call("onHoverStatusChange", .{callback});
        }

        pub fn onResize(self: Self, callback: p.ResizeCallback) void {
            return self.impl.call("onResize", .{callback});
        }

        pub fn onMoved(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onMoved", .{callback});
        }

        pub fn onDisplayChanged(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onDisplayChanged", .{callback});
        }

        pub fn onShouldClose(self: Self, callback: p.PredicateCallback) void {
            return self.impl.call("onShouldClose", .{callback});
        }

        /// Consume the callback once upon closing.
        pub fn onClose(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onClose", .{callback});
        }

        pub fn onAppearanceChanged(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onAppearanceChanged", .{callback});
        }

        pub fn draw(self: Self, scene: *const p.Scene) t.DrawOutcome {
            return self.impl.call("draw", .{scene});
        }

        pub fn scheduleFrame(self: Self) anyerror!void {
            if (self.impl.has("scheduleFrame")) return self.impl.call("scheduleFrame", .{});
        }

        pub fn spriteAtlas(self: Self) p.PlatformAtlas {
            return self.impl.call("spriteAtlas", .{});
        }

        pub fn isSubpixelRenderingSupported(self: Self) bool {
            return self.impl.call("isSubpixelRenderingSupported", .{});
        }

        pub fn gpuSpecs(self: Self) anyerror!?p.GpuSpecs {
            return self.impl.call("gpuSpecs", .{});
        }

        pub fn showWindowMenu(self: Self, position: p.Point) void {
            if (self.impl.has("showWindowMenu")) return self.impl.call("showWindowMenu", .{position});
        }

        pub fn windowControls(self: Self) t.WindowControls {
            if (self.impl.has("windowControls")) return self.impl.call("windowControls", .{});
            return .{};
        }

        pub fn onHitTestWindowControl(self: Self, callback: p.ControlCallback) void {
            if (self.impl.has("onHitTestWindowControl")) return self.impl.call("onHitTestWindowControl", .{callback});
            p.discard(callback);
        }

        pub fn startWindowMove(self: Self) void {
            if (self.impl.has("startWindowMove")) return self.impl.call("startWindowMove", .{});
        }

        pub fn startWindowResize(self: Self, edge: t.ResizeEdge) void {
            if (self.impl.has("startWindowResize")) return self.impl.call("startWindowResize", .{edge});
        }

        pub fn canStartExternalDrag(self: Self) bool {
            if (self.impl.has("canStartExternalDrag")) return self.impl.call("canStartExternalDrag", .{});
            return false;
        }

        pub fn startExternalDrag(self: Self, payload: *const events.ExternalDragPayload) bool {
            if (self.impl.has("startExternalDrag")) return self.impl.call("startExternalDrag", .{payload});
            return false;
        }

        pub fn updateImePosition(self: Self, rect: p.Bounds) void {
            return self.impl.call("updateImePosition", .{rect});
        }

        pub fn playSystemBell(self: Self) void {
            if (self.impl.has("playSystemBell")) return self.impl.call("playSystemBell", .{});
        }

        pub fn a11yInit(self: Self, callbacks: p.A11yCallbacks) void {
            if (self.impl.has("a11yInit")) return self.impl.call("a11yInit", .{callbacks});
            p.discard(callbacks);
        }

        /// Transfer the accessibility tree update, including its owned nodes.
        pub fn a11yTreeUpdate(self: Self, update: a11y.TreeUpdate) void {
            if (self.impl.has("a11yTreeUpdate")) return self.impl.call("a11yTreeUpdate", .{update});
            p.discard(update);
        }

        pub fn a11yUpdateWindowBounds(self: Self) void {
            if (self.impl.has("a11yUpdateWindowBounds")) return self.impl.call("a11yUpdateWindowBounds", .{});
        }

        /// The caller guarantees view validity through the lifetime of the attachment.
        pub fn attachNativeView(self: Self, id: p.NativeViewId, view: *anyopaque) ?native.Attachment {
            if (self.impl.has("attachNativeView")) return self.impl.call("attachNativeView", .{ id, view });
            return null;
        }

        pub fn setFocusedNativeView(self: Self, id: ?p.NativeViewId) void {
            if (self.impl.has("setFocusedNativeView")) return self.impl.call("setFocusedNativeView", .{id});
        }

        pub fn onHitTestNativeView(self: Self, callback: p.HitTestNativeViewCallback) void {
            if (self.impl.has("onHitTestNativeView")) return self.impl.call("onHitTestNativeView", .{callback});
            p.discard(callback);
        }

        pub fn onNativeViewFocused(self: Self, callback: p.NativeViewCallback) void {
            if (self.impl.has("onNativeViewFocused")) return self.impl.call("onNativeViewFocused", .{callback});
            p.discard(callback);
        }

        pub fn onKeyDownBeforeNativeView(self: Self, callback: p.NativeKeyCallback) void {
            if (self.impl.has("onKeyDownBeforeNativeView")) return self.impl.call("onKeyDownBeforeNativeView", .{callback});
            p.discard(callback);
        }

        pub fn canPreviewFiles(self: Self) bool {
            if (self.impl.has("canPreviewFiles")) return self.impl.call("canPreviewFiles", .{});
            return false;
        }

        pub fn previewFile(self: Self, path: []const u8, dismiss_keystrokes: []const keys.KeybindingKeystroke) void {
            if (self.impl.has("previewFile")) return self.impl.call("previewFile", .{ path, dismiss_keystrokes });
        }

        pub fn nativeWindowState(self: Self) ?[]const u8 {
            if (self.impl.has("nativeWindowState")) return self.impl.call("nativeWindowState", .{});
            return null;
        }

        pub fn restoreNativeWindowState(self: Self, state: []const u8) void {
            if (self.impl.has("restoreNativeWindowState")) return self.impl.call("restoreNativeWindowState", .{state});
        }

        pub fn windowDecorations(self: Self) t.Decorations {
            if (self.impl.has("windowDecorations")) return self.impl.call("windowDecorations", .{});
            return .server;
        }

        pub fn onButtonLayoutChanged(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onButtonLayoutChanged")) return self.impl.call("onButtonLayoutChanged", .{callback});
            p.discard(callback);
        }

        pub fn setClientInset(self: Self, inset: geo.Pixels) void {
            if (self.impl.has("setClientInset")) return self.impl.call("setClientInset", .{inset});
        }

        pub fn setAppId(self: Self, id: []const u8) void {
            if (self.impl.has("setAppId")) return self.impl.call("setAppId", .{id});
        }

        pub fn setInputRegion(self: Self, region: ?[]const p.Bounds) void {
            if (self.impl.has("setInputRegion")) return self.impl.call("setInputRegion", .{region});
        }

        pub fn insets(self: Self) t.WindowInsets {
            if (self.impl.has("insets")) return self.impl.call("insets", .{});
            return .{};
        }

        pub fn onInsetsChanged(self: Self, callback: p.InsetsCallback) void {
            if (self.impl.has("onInsetsChanged")) return self.impl.call("onInsetsChanged", .{callback});
            p.discard(callback);
        }

        pub fn showSoftKeyboard(self: Self) void {
            if (self.impl.has("showSoftKeyboard")) return self.impl.call("showSoftKeyboard", .{});
        }

        pub fn hideSoftKeyboard(self: Self) void {
            if (self.impl.has("hideSoftKeyboard")) return self.impl.call("hideSoftKeyboard", .{});
        }

        pub fn setTextInputConfiguration(self: Self, configuration: input.TextInputConfiguration) void {
            if (self.impl.has("setTextInputConfiguration")) return self.impl.call("setTextInputConfiguration", .{configuration});
        }

        pub fn textInputStateChanged(self: Self, change: input.TextInputStateChange) void {
            if (self.impl.has("textInputStateChanged")) return self.impl.call("textInputStateChanged", .{change});
        }

        pub fn setBackHandler(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("setBackHandler")) return self.impl.call("setBackHandler", .{callback});
            p.discard(callback);
        }

        pub fn setBackEnabled(self: Self, enabled: bool) void {
            if (self.impl.has("setBackEnabled")) return self.impl.call("setBackEnabled", .{enabled});
        }

        pub fn visualViewportBounds(self: Self) p.Bounds {
            if (self.impl.has("visualViewportBounds")) return self.impl.call("visualViewportBounds", .{});
            return .init(.{}, self.contentSize());
        }

        pub fn onVisualViewportChanged(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onVisualViewportChanged")) return self.impl.call("onVisualViewportChanged", .{callback});
            p.discard(callback);
        }

        pub fn prepareFrame(self: Self) bool {
            if (self.impl.has("prepareFrame")) return self.impl.call("prepareFrame", .{});
            return false;
        }

        pub fn setEdited(self: Self, edited: bool) void {
            if (self.impl.has("setEdited")) return self.impl.call("setEdited", .{edited});
        }

        pub fn setDocumentPath(self: Self, path: ?[]const u8) void {
            if (self.impl.has("setDocumentPath")) return self.impl.call("setDocumentPath", .{path});
        }

        pub fn toggleSimpleFullscreen(self: Self) void {
            if (self.impl.has("toggleSimpleFullscreen")) return self.impl.call("toggleSimpleFullscreen", .{});
        }

        pub fn isSimpleFullscreen(self: Self) bool {
            if (self.impl.has("isSimpleFullscreen")) return self.impl.call("isSimpleFullscreen", .{});
            return false;
        }

        pub fn setTrafficLightPosition(self: Self, position: p.Point) void {
            if (self.impl.has("setTrafficLightPosition")) return self.impl.call("setTrafficLightPosition", .{position});
        }

        pub fn showCharacterPalette(self: Self) void {
            if (self.impl.has("showCharacterPalette")) return self.impl.call("showCharacterPalette", .{});
        }

        pub fn tabbedWindows(self: Self) ?[]const p.SystemWindowTab {
            if (self.impl.has("tabbedWindows")) return self.impl.call("tabbedWindows", .{});
            return null;
        }

        pub fn tabBarVisible(self: Self) bool {
            if (self.impl.has("tabBarVisible")) return self.impl.call("tabBarVisible", .{});
            return false;
        }

        pub fn onMoveTabToNewWindow(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onMoveTabToNewWindow")) return self.impl.call("onMoveTabToNewWindow", .{callback});
            p.discard(callback);
        }

        pub fn onMergeAllWindows(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onMergeAllWindows")) return self.impl.call("onMergeAllWindows", .{callback});
            p.discard(callback);
        }

        pub fn onSelectPreviousTab(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onSelectPreviousTab")) return self.impl.call("onSelectPreviousTab", .{callback});
            p.discard(callback);
        }

        pub fn onSelectNextTab(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onSelectNextTab")) return self.impl.call("onSelectNextTab", .{callback});
            p.discard(callback);
        }

        pub fn onToggleTabBar(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onToggleTabBar")) return self.impl.call("onToggleTabBar", .{callback});
            p.discard(callback);
        }

        pub fn mergeAllWindows(self: Self) void {
            if (self.impl.has("mergeAllWindows")) return self.impl.call("mergeAllWindows", .{});
        }

        pub fn moveTabToNewWindow(self: Self) void {
            if (self.impl.has("moveTabToNewWindow")) return self.impl.call("moveTabToNewWindow", .{});
        }

        pub fn toggleWindowTabOverview(self: Self) void {
            if (self.impl.has("toggleWindowTabOverview")) return self.impl.call("toggleWindowTabOverview", .{});
        }

        pub fn setTabbingIdentifier(self: Self, identifier: ?[]const u8) void {
            if (self.impl.has("setTabbingIdentifier")) return self.impl.call("setTabbingIdentifier", .{identifier});
        }

        pub fn getRawHandle(self: Self) ?*anyopaque {
            if (self.impl.has("getRawHandle")) return self.impl.call("getRawHandle", .{});
            return null;
        }

        pub fn requestDecorations(self: Self, decorations: t.WindowDecorations) void {
            if (self.impl.has("requestDecorations")) return self.impl.call("requestDecorations", .{decorations});
        }

        pub fn mapWindow(self: Self) anyerror!void {
            if (self.impl.has("mapWindow")) return self.impl.call("mapWindow", .{});
            return error.MapWindowUnsupported;
        }

        pub fn setExclusiveZone(self: Self, zone: geo.Pixels) void {
            if (self.impl.has("setExclusiveZone")) return self.impl.call("setExclusiveZone", .{zone});
        }

        pub fn setExclusiveEdge(self: Self, edge: t.layer_shell.Anchor) void {
            if (self.impl.has("setExclusiveEdge")) return self.impl.call("setExclusiveEdge", .{edge});
        }

        pub fn setClientCornerRadii(self: Self, radii: geo.Corners(geo.Pixels)) void {
            if (self.impl.has("setClientCornerRadii")) return self.impl.call("setClientCornerRadii", .{radii});
        }

        pub fn renderToImage(self: Self, scene: *const p.Scene) anyerror!p.BgraImage {
            if (self.impl.has("renderToImage")) return self.impl.call("renderToImage", .{scene});
            return error.RenderToImageUnsupported;
        }
    };
}

/// Connect native_view.Backend's borrowed registration to three independent
/// PlatformWindow callbacks. Unregistration installs context-free fallbacks
/// synchronously, so a subsequent native event cannot access a dropped view.
pub fn NativeViewBridge(comptime Window: type) type {
    return struct {
        const Self = @This();
        window: Window,
        callbacks: ?native.Callbacks = null,

        pub fn backend(self: *Self) native.Backend {
            return .{
                .context = self,
                .attach_native_view = attach,
                .set_focused_native_view = focus,
                .set_callbacks = install,
            };
        }
        pub fn deinit(self: *Self) void {
            if (self.callbacks != null) install(self, null);
            self.window.deinit();
            self.* = undefined;
        }
        fn get(ctx: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn attach(ctx: ?*anyopaque, id: p.NativeViewId, view: *anyopaque) !native.Attachment {
            return get(ctx).window.attachNativeView(id, view) orelse error.UnsupportedPlatform;
        }
        fn focus(ctx: ?*anyopaque, id: ?p.NativeViewId) void {
            get(ctx).window.setFocusedNativeView(id);
        }
        fn install(ctx: ?*anyopaque, callbacks: ?native.Callbacks) void {
            const self = get(ctx);
            self.callbacks = callbacks;
            const context = if (callbacks != null) ctx else null;
            self.window.onHitTestNativeView(.{ .context = context, .call = hitTest });
            self.window.onNativeViewFocused(.{ .context = context, .call = focused });
            self.window.onKeyDownBeforeNativeView(.{ .context = context, .call = keyDown });
        }
        fn hitTest(ctx: ?*anyopaque, args: p.HitTestNativeViewCallback.Args) ?p.NativeViewId {
            if (ctx == null) return null;
            const cb = get(ctx).callbacks orelse return null;
            return cb.hit_test_native_view(cb.context, args[0]);
        }
        fn focused(ctx: ?*anyopaque, args: p.NativeViewCallback.Args) void {
            if (ctx == null) return;
            const cb = get(ctx).callbacks orelse return;
            cb.on_native_view_focused(cb.context, args[0]);
        }
        fn keyDown(ctx: ?*anyopaque, args: p.NativeKeyCallback.Args) bool {
            if (ctx == null) return false;
            const cb = get(ctx).callbacks orelse return false;
            return cb.key_down_before_native_view(cb.context, args[0]);
        }
    };
}
