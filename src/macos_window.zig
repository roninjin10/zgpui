//! Native AppKit windows. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_macos/src/window.rs and window/native_views.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Link with -lc -lobjc -framework AppKit -framework Foundation
//! -framework CoreFoundation -framework CoreGraphics -framework Carbon
//! -framework ColorSync -framework QuartzCore -framework CoreVideo
//! -framework Metal -framework UniformTypeIdentifiers.
//!
//! Call from the main thread in the host application's autorelease pool.
//! MacWindow.open takes ownership of the Renderer, including on error.
//! MacWindow.openMetal creates that adapter from metal.zig. Pass
//! QuickLook.from(macos_services.QuickLook) before the first view is built.
//! Use one stable cursor flag across windows. The allocator and Io must
//! outlive pending main-queue work, display jobs and GPU completions.
//!
//! Callback arguments, native handles, the atlas and window params are
//! borrowed. Use retainSpriteAtlas for a strong atlas reference.
//! Use PlatformInput.clone to queue an event. Uninstall portable
//! NativeViews before deinit. Individual attachments and frame wakers may
//! outlive their window. Deinit once, including after an AppKit close.
const std = @import("std");
const g = @import("geometry.zig");
const p = @import("platform_types.zig");
const events = @import("macos_events.zig");
const display_api = @import("apple_display.zig");
const interactive = @import("interactive.zig");
const keys = @import("keystroke.zig");
const api = @import("native_view.zig");
const a11y = @import("a11y.zig");
const n = @import("macos_window/native.zig");
const cocoa = @import("macos_window/window.zig");
const render = @import("macos_window/render.zig");
const views = @import("macos_window/native_views.zig");
const chrome_api = @import("macos_window/chrome.zig");
const text_api = @import("macos_window/text.zig");
const pointer = @import("macos_window/pointer.zig");
const tasks = @import("macos_window/tasks.zig");
const ax = @import("macos_window/accessibility.zig");
const Allocator = std.mem.Allocator;
const send = n.send;
const Scene = @import("scene.zig").Scene;
const Id = n.Id;
const SharedString = @import("shared_string.zig").SharedString;

pub const Object = Id;
pub const NSPoint = n.Point;
pub const NSRect = n.Rect;
pub const Point = g.Point(g.Pixels);
pub const Bounds = g.Bounds(g.Pixels);
pub const Size = g.Size(g.Pixels);
pub const WindowId = p.WindowId;
pub const CursorStyle = pointer.CursorStyle;
pub const CursorVisible = std.atomic.Value(bool);
pub const InputHandler = text_api.InputHandler;
pub const Renderer = render.Renderer;
pub const RetainedAtlas = render.RetainedAtlas;
pub const GpuSpecs = render.Specs;
pub const BgraImage = render.Image;
pub const FrameWaker = render.Waker;
pub const QuickLook = tasks.QuickLook;
pub const PromptCallback = tasks.PromptCallback;
pub const UserTabbingPreference = chrome_api.Preference;
pub const DispatchEventResult = @import("window_keyboard.zig").DispatchEventResult;
pub const convertMousePosition = n.mousePoint;
pub const nativeCursor = pointer.nativeCursor;
pub const isMacosVersionAtLeast = n.atLeast;
pub const displayIdForScreen = n.screenId;
pub const boundsFromNSRect = n.toBounds;
pub const nsRectFromBounds = n.toRect;
pub const registerClasses = cocoa.registerClasses;

pub const Options = struct {
    io: std.Io,
    background_executor: render.Executor,
    cursor_visible: *CursorVisible,
    quick_look: ?QuickLook = null,
    profile: bool = false,
};
pub const SystemWindowTab = struct {
    handle: WindowId,
    title: SharedString,
    pub fn deinit(self: *SystemWindowTab) void {
        self.title.deinit();
    }
    pub fn free(a: Allocator, tabs: []SystemWindowTab) void {
        for (tabs) |*tab| tab.deinit();
        a.free(tabs);
    }
};
const Notify = *const fn (?Id) void;
/// Each callback may replace itself. Recursive delivery to the same slot
/// is suppressed. All context pointers are borrowed until replacement.
pub const Callbacks = struct {
    context: ?Id = null,
    request_frame: ?*const fn (?Id, p.RequestFrameOptions) void = null,
    input: ?*const fn (?Id, interactive.PlatformInput) DispatchEventResult = null,
    active_status_change: ?*const fn (?Id, bool) void = null,
    visibility_change: ?*const fn (?Id, p.WindowVisibility) void = null,
    hover_status_change: ?*const fn (?Id, bool) void = null,
    resize: ?*const fn (?Id, Size, f32) void = null,
    display_changed: ?Notify = null,
    moved: ?Notify = null,
    should_close: ?*const fn (?Id) bool = null,
    close: ?Notify = null,
    appearance_changed: ?Notify = null,
    move_tab_to_new_window: ?Notify = null,
    merge_all_windows: ?Notify = null,
    select_next_tab: ?Notify = null,
    select_previous_tab: ?Notify = null,
    toggle_tab_bar: ?Notify = null,
    on_error: ?*const fn (?Id, anyerror) void = null,
};
const fields = @typeInfo(Callbacks).@"struct".field_names;
fn index(comptime name: []const u8) usize {
    inline for (fields, 0..) |field, i| if (comptime std.mem.eql(u8, field, name)) return i;
    @compileError("unknown window callback");
}
fn Result(comptime name: []const u8) type {
    const Pointer = @typeInfo(@FieldType(Callbacks, name)).optional.child;
    return @typeInfo(@typeInfo(Pointer).pointer.child).@"fn".return_type.?;
}

pub const DebugState = struct {
    window_number: isize,
    occlusion_state_visible: bool,
    is_visible: bool,
    is_key_window: bool,
    is_main_window: bool,
    is_miniaturized: bool,
    is_on_active_space: bool,
    screen_display_id: ?u32,
    frame: [4]f64,
    backing_scale_factor: f64,
    frame_source: union(enum) { ca: display_api.DisplayLinkDebugState, cv: display_api.WindowFrameDebugState },
    renderer: struct { presents_with_transaction: bool, layer: struct { drawable_size: [2]f64, contents_scale: f64 } },
    request_frame_callback_installed: bool,
    last_reported_visibility: ?p.WindowVisibility,
    activated_at_least_once: bool,
    cursor: struct { cached_style: CursorStyle, cached_visible: bool },

    /// Preserve GPUI's debugger schema while keeping the in-process snapshot
    /// strongly typed and independent of the lifetime of native objects.
    pub fn jsonStringify(self: DebugState, writer: *std.json.Stringify) std.json.Stringify.Error!void {
        try writer.beginObject();
        inline for (@typeInfo(DebugState).@"struct".field_names) |name| {
            try writer.objectField(name);
            if (comptime std.mem.eql(u8, name, "frame_source")) {
                switch (self.frame_source) {
                    .ca => |link| try writer.write(.{
                        .kind = "CADisplayLink",
                        .attached = link.attached,
                        .active = link.active,
                        .paused = link.paused,
                        .woken = link.woken,
                    }),
                    .cv => |link| if (link.attached) try writer.write(link) else try writer.write(.{
                        .kind = link.kind,
                        .attached = false,
                    }),
                }
            } else if (comptime std.mem.eql(u8, name, "last_reported_visibility")) {
                const visibility: ?[]const u8 = if (self.last_reported_visibility) |value|
                    (if (value == .visible) "Visible" else "Hidden")
                else
                    null;
                try writer.write(visibility);
            } else try writer.write(@field(self, name));
        }
        try writer.endObject();
    }
};

/// Main-thread owner. Native IMPs pin the state across reentrant callbacks.
/// The native ivars and scheduled tasks never own Zig state.
pub const MacWindow = struct {
    allocator: Allocator,
    io: std.Io,
    handle: WindowId,
    window: Id,
    view: Id,
    renderer: Renderer,
    cursor_visible: *CursorVisible,
    quick_look: ?QuickLook = null,
    sheet_parent: ?Id = null,
    cursor_style: CursorStyle = .arrow,
    refs: usize = 1,
    disposed: bool = false,
    closed: bool = false,
    hovered: bool = false,
    first_mouse: bool = false,
    activated: bool = false,
    app_owns_titlebar_drag: bool = false,
    last_visibility: ?p.WindowVisibility = null,
    last_modifiers: ?interactive.ModifiersChangedEvent = null,
    background: p.WindowBackgroundAppearance = .@"opaque",
    callbacks: Callbacks = .{},
    busy: [fields.len]bool = @splat(false),
    loop: render.Loop = .{},
    chrome: chrome_api.Chrome = .{},
    views: views.Views = .{},
    text: text_api.State = .{},
    drag: pointer.Drag = .{},
    accessibility: ax.Adapter = .{},

    pub const open = cocoa.open;
    pub const init = open;
    pub const getUserTabbingPreference = chrome_api.tabbingPreference;
    pub const activeWindow = cocoa.activeWindow;
    pub const orderedWindows = cocoa.orderedWindows;

    /// Consume no ownership of the renderer context or the input params.
    /// The caller owns the returned window and must deinit it on the main thread.
    pub fn openMetal(comptime metal: type, a: Allocator, handle: WindowId, params: *const p.WindowParams, options: Options, context: metal.Context) !*MacWindow {
        if (n.pthread_main_np() == 0) return error.NotMainThread;
        return open(a, handle, params, options, try Renderer.init(metal, a, context, params.use_display_p3));
    }
    pub fn deinit(self: *MacWindow) void {
        if (self.disposed) return;
        self.disposed = true;
        const already_closed = self.closed;
        self.markClosed();
        self.callbacks = .{};
        self.views.callbacks = null;
        send(void, self.window, "setDelegate:", .{n.nil});
        n.slot(MacWindow, self.window).* = null;
        n.slot(MacWindow, self.view).* = null;
        if (!already_closed or self.sheet_parent != null) cocoa.deferClose(self);
        self.release();
    }
    pub fn markClosed(self: *MacWindow) void {
        if (self.closed) return;
        self.retain();
        defer self.release();
        self.closed = true;
        tasks.cancel(self);
        self.loop.stop();
        self.chrome.endSimple();
        if (self.quick_look) |ql| ql.close(self.view);
        const cb = self.callbacks.close;
        self.callbacks.close = null;
        if (cb) |close_fn| close_fn(self.callbacks.context);
    }
    pub fn retain(self: *MacWindow) void {
        self.refs += 1;
    }
    pub fn release(self: *MacWindow) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.loop.deinit();
        self.accessibility.deinit();
        self.views.deinit(self);
        self.text.deinit(self.allocator);
        self.drag.replaceDown(null);
        self.renderer.deinit();
        if (self.sheet_parent) |parent| n.release(parent);
        n.release(self.view);
        n.release(self.window);
        self.allocator.destroy(self);
    }
    /// Borrow state from a GPUIWindow, GPUIPanel or GPUIView on the main thread.
    pub fn live(obj: Id) ?*MacWindow {
        const w = n.slot(MacWindow, obj).* orelse return null;
        return if (w.closed) null else w;
    }
    /// Pin live state for a native call. Balance each success with release.
    pub fn acquire(obj: Id) ?*MacWindow {
        const w = live(obj) orelse return null;
        w.retain();
        return w;
    }
    pub fn setCallbacks(self: *MacWindow, cb: Callbacks) void {
        self.callbacks = cb;
        self.last_visibility = if (cb.visibility_change != null) self.visibility() else null;
    }
    pub fn ready(self: *const MacWindow, comptime name: []const u8) bool {
        return !self.closed and !self.busy[index(name)] and @field(self.callbacks, name) != null;
    }
    pub fn emit(self: *MacWindow, comptime name: []const u8, args: anytype) ?Result(name) {
        if (!self.ready(name)) return null;
        self.retain();
        defer self.release();
        const slot = index(name);
        self.busy[slot] = true;
        defer self.busy[slot] = false;
        return @call(.auto, @field(self.callbacks, name).?, .{self.callbacks.context} ++ args);
    }
    pub fn report(self: *MacWindow, err: anyerror) void {
        if (self.emit("on_error", .{err}) == null and !self.closed) std.log.warn("AppKit window operation failed ({s})", .{@errorName(err)});
    }
    pub fn enqueue(self: *MacWindow, op: tasks.Operation) void {
        self.later(op, .zero);
    }
    pub fn later(self: *MacWindow, op: tasks.Operation, delay: std.Io.Duration) void {
        if (self.closed) return;
        tasks.schedule(self, op, delay) catch |err| self.report(err);
    }
    pub fn convert(self: *MacWindow, event: Id) ?interactive.PlatformInput {
        return events.platformInputFromNative(self.allocator, event, self.contentSize().height) catch |err| {
            self.report(err);
            return null;
        };
    }
    pub fn dispatch(self: *MacWindow, event: interactive.PlatformInput) DispatchEventResult {
        if (event == .modifiers_changed) {
            if (self.last_modifiers) |previous| {
                if (std.meta.eql(previous, event.modifiers_changed)) return .{};
            }
            self.last_modifiers = event.modifiers_changed;
        }
        return self.emit("input", .{event}) orelse .{};
    }
    pub fn pass(self: *MacWindow, event: interactive.PlatformInput) bool {
        return !self.dispatch(event).propagate;
    }
    pub fn passConverted(self: *MacWindow, native: Id) void {
        self.retain();
        defer self.release();
        var event = self.convert(native) orelse return;
        defer event.deinit(self.allocator);
        _ = self.pass(event);
    }
    /// Moves the handler into the window and disposes any previous one.
    pub fn setInputHandler(self: *MacWindow, handler: InputHandler) void {
        var previous = self.takeInputHandler();
        self.text.handler = handler;
        if (previous) |*old| old.deinit();
    }
    /// Moves the current handler back to the caller, if installed.
    pub fn takeInputHandler(self: *MacWindow) ?InputHandler {
        const handler = self.text.handler;
        self.text.handler = null;
        return handler;
    }
    pub fn restoreHandler(self: *MacWindow, handler: *InputHandler) void {
        if (self.text.handler != null or self.closed) handler.deinit() else self.text.handler = handler.*;
    }
    pub fn updateImePosition(self: *MacWindow, _: Bounds) void {
        self.enqueue(.ime);
    }
    pub fn windowHandle(self: *const MacWindow) Id {
        return self.view;
    }
    pub fn nativeWindow(self: *const MacWindow) Id {
        return self.window;
    }
    pub fn displayHandle(_: *const MacWindow) enum { appkit } {
        return .appkit;
    }
    pub fn styleMask(self: *const MacWindow) usize {
        return send(usize, self.window, "styleMask", .{});
    }
    pub fn bounds(self: *const MacWindow) Bounds {
        const screen = n.get(self.window, "screen") orelse return .{ .size = p.DEFAULT_WINDOW_SIZE };
        return n.toBounds(n.frame(self.window), n.frame(screen));
    }
    pub fn windowBounds(self: *const MacWindow) p.WindowBounds {
        if (self.isFullscreen()) return .{ .fullscreen = self.chrome.restore_bounds };
        return .{ .windowed = if (self.chrome.simple) |state| state.bounds else self.bounds() };
    }
    pub fn contentSize(self: *const MacWindow) Size {
        return n.frame(n.get(self.window, "contentView")).size.pixels();
    }
    pub fn isMaximized(self: *const MacWindow) bool {
        return n.yes(self.window, "isZoomed");
    }
    pub fn isFullscreen(self: *const MacWindow) bool {
        return self.styleMask() & (1 << 14) != 0;
    }
    pub fn isSimpleFullscreen(self: *const MacWindow) bool {
        return self.chrome.simple != null;
    }
    pub fn isActive(self: *const MacWindow) bool {
        return n.yes(self.window, "isKeyWindow");
    }
    pub fn isHovered(self: *const MacWindow) bool {
        return self.hovered;
    }
    pub fn visibility(self: *const MacWindow) p.WindowVisibility {
        return if (send(usize, self.window, "occlusionState", .{}) & 2 != 0) .visible else .hidden;
    }
    pub fn scaleFactor(self: *const MacWindow) f32 {
        const screen = n.get(self.window, "screen") orelse return 2;
        const scale: f32 = @floatCast(send(f64, screen, "backingScaleFactor", .{}));
        return if (scale == 0) 2 else scale;
    }
    pub fn display(self: *const MacWindow) ?display_api.MacDisplay {
        return .{ .display_id = n.screenId(n.get(self.window, "screen")) orelse return null };
    }
    pub fn appearance(self: *const MacWindow) p.WindowAppearance {
        return display_api.windowAppearanceFromNative(n.get(self.window, "effectiveAppearance"));
    }
    pub fn mousePosition(self: *const MacWindow) Point {
        return n.mousePoint(send(n.Point, self.window, "mouseLocationOutsideOfEventStream", .{}), self.contentSize().height);
    }
    pub fn modifiers(_: *const MacWindow) keys.Modifiers {
        return events.ModifierFlags.read(n.class("NSEvent")).modifiers();
    }
    pub fn capslock(_: *const MacWindow) keys.Capslock {
        return .{ .on = events.ModifierFlags.read(n.class("NSEvent")).caps_lock };
    }
    pub fn resize(self: *MacWindow, size: Size) void {
        self.enqueue(.{ .resize = size });
    }
    pub fn setBounds(self: *MacWindow, value: Bounds, id: ?p.DisplayId) void {
        self.enqueue(.{ .bounds = .{ .rect = value, .display = id } });
    }
    pub fn activate(self: *MacWindow) void {
        self.enqueue(.activate);
    }
    pub fn requestAttention(self: *MacWindow) void {
        if (!self.isActive()) self.enqueue(.attention);
    }
    pub fn showCharacterPalette(self: *MacWindow) void {
        self.enqueue(.palette);
    }
    pub fn minimize(self: *MacWindow) void {
        send(void, self.window, "miniaturize:", .{n.nil});
    }
    pub fn zoom(self: *MacWindow) void {
        self.enqueue(.zoom);
    }
    pub fn toggleFullscreen(self: *MacWindow) void {
        self.enqueue(.fullscreen);
    }
    pub fn toggleSimpleFullscreen(self: *MacWindow) void {
        self.enqueue(.simple);
    }
    pub fn close(self: *MacWindow) void {
        if (!self.closed) send(void, self.window, "close", .{});
    }
    pub fn mergeAllWindows(self: *MacWindow) void {
        self.enqueue(.merge);
    }
    pub fn moveTabToNewWindow(self: *MacWindow) void {
        self.enqueue(.detach_tab);
    }
    pub fn toggleWindowTabOverview(self: *MacWindow) void {
        send(void, self.window, "toggleTabOverview:", .{n.nil});
    }
    pub fn setTabbingIdentifier(self: *MacWindow, value: ?[]const u8) !void {
        self.retain();
        defer self.release();
        const identifier = if (value) |v| try n.ns(v) else null;
        send(void, n.class("NSWindow"), "setAllowsAutomaticWindowTabbing:", .{n.boolean(identifier != null)});
        send(void, self.window, "setTabbingIdentifier:", .{identifier});
    }
    pub fn tabBarVisible(self: *const MacWindow) bool {
        return n.yes(n.get(self.window, "tabGroup"), "isTabBarVisible");
    }
    pub fn tabbedWindows(self: *const MacWindow, a: Allocator) !?[]SystemWindowTab {
        const list = n.get(self.window, "tabbedWindows") orelse return null;
        var result: std.ArrayList(SystemWindowTab) = .empty;
        errdefer {
            for (result.items) |*tab| tab.deinit();
            result.deinit(a);
        }
        try result.ensureTotalCapacity(a, n.count(list));
        for (0..n.count(list)) |i| {
            const obj = n.item(list, i);
            if (!n.is(obj, "GPUIWindow")) continue;
            const w = live(obj) orelse continue;
            result.appendAssumeCapacity(.{ .handle = w.handle, .title = try .init(a, n.bytes(n.get(obj, "title"))) });
        }
        return try result.toOwnedSlice(a);
    }
    pub const nativeWindowState = chrome_api.save;
    pub const restoreNativeWindowState = chrome_api.restoreState;
    pub fn setNativeTitlebarVisibility(self: *MacWindow, value: bool) void {
        self.retain();
        defer self.release();
        self.chrome.visibility(self, value);
    }
    pub fn setTrafficLightPosition(self: *MacWindow, value: Point) void {
        self.retain();
        defer self.release();
        self.chrome.position = value;
        self.chrome.move(self);
    }
    pub fn setTitle(self: *MacWindow, title: []const u8) !void {
        self.retain();
        defer self.release();
        const value = try n.ns(title);
        send(void, n.app(), "changeWindowsItem:title:filename:", .{ self.window, value, n.boolean(false) });
        send(void, self.window, "setTitle:", .{value});
        self.chrome.move(self);
    }
    pub fn getTitle(self: *const MacWindow, a: Allocator) ![]u8 {
        return a.dupe(u8, n.bytes(n.get(self.window, "title")));
    }
    /// AppKit derives the application ID from the process bundle.
    pub fn setAppId(_: *MacWindow, _: []const u8) void {}
    pub fn setEdited(self: *MacWindow, edited: bool) void {
        self.retain();
        defer self.release();
        send(void, self.window, "setDocumentEdited:", .{n.boolean(edited)});
        self.chrome.move(self);
    }
    pub fn setDocumentPath(self: *MacWindow, path: ?[]const u8) !void {
        self.retain();
        defer self.release();
        send(void, self.window, "setRepresentedFilename:", .{try n.displayPath(self.allocator, path orelse "")});
        self.chrome.move(self);
    }
    pub fn setBackgroundAppearance(self: *MacWindow, value: p.WindowBackgroundAppearance) !void {
        self.retain();
        defer self.release();
        try self.chrome.setBackground(self, value);
    }
    pub fn backgroundAppearance(self: *const MacWindow) p.WindowBackgroundAppearance {
        return self.background;
    }
    pub fn isSubpixelRenderingSupported(_: *const MacWindow) bool {
        return false;
    }
    pub fn titlebarDoubleClick(self: *MacWindow, resizable: bool, minimizable: bool) void {
        if (!self.isSimpleFullscreen()) self.enqueue(.{ .double_click = .{ .resizable = resizable, .minimizable = minimizable } });
    }
    pub fn startWindowMove(self: *MacWindow) void {
        if (self.isSimpleFullscreen()) return;
        if (n.get(n.app(), "currentEvent")) |event| send(void, self.window, "performWindowDragWithEvent:", .{event});
    }
    pub fn canStartExternalDrag(_: *const MacWindow) bool {
        return true;
    }
    pub fn startExternalDrag(self: *MacWindow, payload: interactive.ExternalDragPayload) bool {
        self.retain();
        defer self.release();
        return self.drag.start(self, payload) catch |err| {
            self.report(err);
            return false;
        };
    }
    pub fn canPreviewFiles(self: *const MacWindow) bool {
        return self.quick_look != null;
    }
    pub const previewFile = tasks.previewFile;
    pub const prompt = tasks.prompt;
    pub fn playSystemBell(_: *const MacWindow) void {
        n.NSBeep();
    }
    pub fn draw(self: *MacWindow, scene: *const Scene) !p.DrawOutcome {
        self.retain();
        defer self.release();
        return self.loop.draw(self, scene);
    }
    pub fn scheduleFrame(self: *MacWindow) void {
        if (!self.closed) if (self.loop.ca) |*link| link.wake();
    }
    pub fn frameWaker(self: *MacWindow) ?FrameWaker {
        if (self.closed or self.loop.ca == null) return null;
        return .{ .view = n.retain(self.view) };
    }
    /// Borrow for the lifetime of the window.
    pub fn spriteAtlas(self: *MacWindow) @import("atlas.zig").PlatformAtlas {
        return self.renderer.sprite_atlas(self.renderer.context);
    }
    /// Extend a Metal atlas beyond window teardown. Custom renderers can
    /// omit retain_atlas if their atlas cannot be independently owned.
    pub fn retainSpriteAtlas(self: *MacWindow) ?RetainedAtlas {
        return (self.renderer.retain_atlas orelse return null)(self.renderer.context);
    }
    pub fn gpuSpecs(self: *MacWindow, a: Allocator) !GpuSpecs {
        return self.renderer.specs(self.renderer.context, a);
    }
    pub fn renderToImage(self: *MacWindow, scene: *const Scene) !BgraImage {
        return self.renderer.image(self.renderer.context, scene);
    }
    /// Install on native_view.NativeViews. draw commits layout after acquiring
    /// a drawable so deferred frames leave the previous native views in place.
    pub fn nativeViewBackend(self: *MacWindow) api.Backend {
        return views.backend(self, false);
    }
    /// For standalone hosts that present a native view list without draw.
    pub fn standaloneNativeViewBackend(self: *MacWindow) api.Backend {
        return views.backend(self, true);
    }
    pub fn attachNativeView(self: *MacWindow, id: api.NativeViewId, view: Id) !api.Attachment {
        self.retain();
        defer self.release();
        return self.views.attach(self, id, view);
    }
    pub fn setFocusedNativeView(self: *MacWindow, id: ?api.NativeViewId) void {
        self.retain();
        defer self.release();
        self.views.setFocused(self, id);
    }
    pub fn a11yInit(self: *MacWindow, callbacks: a11y.A11yCallbacks) void {
        self.retain();
        defer self.release();
        self.accessibility.init(callbacks);
        self.accessibility.focused = self.isActive() and (self.views.entries.items.len == 0 or n.get(self.window, "firstResponder") == self.view);
    }
    pub fn a11yTreeUpdate(self: *MacWindow, tree: a11y.TreeUpdate) !void {
        self.retain();
        defer self.release();
        try self.accessibility.update(self, tree);
    }
    /// AX frames are converted to current screen coordinates on every query.
    pub fn a11yUpdateWindowBounds(self: *MacWindow) void {
        self.accessibility.boundsChanged(self);
    }
    pub fn debugState(self: *const MacWindow) DebugState {
        const obj = self.window;
        const frame = n.frame(obj);
        const size = if (n.responds(self.renderer.layer, "drawableSize"))
            send(n.Size, self.renderer.layer, "drawableSize", .{})
        else
            n.Size{};
        return .{
            .window_number = send(isize, obj, "windowNumber", .{}),
            .occlusion_state_visible = self.visibility() == .visible,
            .is_visible = n.yes(obj, "isVisible"),
            .is_key_window = self.isActive(),
            .is_main_window = n.yes(obj, "isMainWindow"),
            .is_miniaturized = n.yes(obj, "isMiniaturized"),
            .is_on_active_space = n.yes(obj, "isOnActiveSpace"),
            .screen_display_id = n.screenId(n.get(obj, "screen")),
            .frame = .{ frame.origin.x, frame.origin.y, frame.size.width, frame.size.height },
            .backing_scale_factor = send(f64, obj, "backingScaleFactor", .{}),
            .frame_source = if (self.loop.ca) |*link|
                .{ .ca = link.debugState() }
            else
                .{ .cv = if (self.loop.cv) |*source| source.debugState() else .{ .attached = false, .display_id = null } },
            .renderer = .{
                .presents_with_transaction = self.loop.transaction,
                .layer = .{
                    .drawable_size = .{ size.width, size.height },
                    .contents_scale = send(f64, self.renderer.layer, "contentsScale", .{}),
                },
            },
            .request_frame_callback_installed = self.callbacks.request_frame != null,
            .last_reported_visibility = self.last_visibility,
            .activated_at_least_once = self.activated,
            .cursor = .{ .cached_style = self.cursor_style, .cached_visible = self.cursor_visible.load(.monotonic) },
        };
    }
};

pub const setActiveWindowCursorStyle = cocoa.setActiveWindowCursorStyle;

test {
    std.testing.refAllDecls(MacWindow);
    std.testing.refAllDecls(@This());
    _ = @import("macos_window/tests.zig");
    _ = @import("macos_window/tasks.zig");
}
