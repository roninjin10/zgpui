//! NSWindow and NSPanel creation, lifetime and AppKit delegate methods.
//! Zig rewrite under Apache-2.0 of gpui_platform_macos/src/window.rs.
const std = @import("std");
const n = @import("native.zig");
const root = @import("../macos_window.zig");
const W = root.MacWindow;
const p = @import("../platform_types.zig");
const display = @import("../apple_display.zig");
const views = @import("native_views.zig");
const text = @import("text.zig");
const pointer = @import("pointer.zig");
const chrome = @import("chrome.zig");
const render = @import("render.zig");
const ax = @import("accessibility.zig");
const Id = n.Id;
const Sel = n.Sel;
const send = n.send;
const Allocator = std.mem.Allocator;
const dispatch = std.c.dispatch;

var registered = false;
var quick_look: ?root.QuickLook = null;

/// Build all IMP tables before publishing any class. IMPs use the declared
/// base, even if an accessibility client later subclasses our instance.
pub fn registerClasses(quick: ?root.QuickLook) !void {
    if (n.pthread_main_np() == 0) return error.NotMainThread;
    if (registered) {
        if (quick) |q| {
            // The service installs a group of methods atomically by discarding
            // the unregistered class on error. Published classes cannot roll back.
            const existing = quick_look orelse return error.QuickLookRequiresInitialRegistration;
            if (!std.meta.eql(q, existing)) return error.DifferentQuickLookProvider;
        }
        return;
    }
    const window = try n.allocate("NSWindow", "GPUIWindow");
    errdefer n.objc_disposeClassPair(window);
    const panel = try n.allocate("NSPanel", "GPUIPanel");
    errdefer n.objc_disposeClassPair(panel);
    const view = try n.allocate("NSView", "GPUIView");
    errdefer n.objc_disposeClassPair(view);
    const container = try n.allocate("NSView", "GPUINativeViewContainer");
    errdefer n.objc_disposeClassPair(container);
    const blur = try n.allocate("NSVisualEffectView", "GPUIBlurredView");
    errdefer n.objc_disposeClassPair(blur);
    const archiver = try n.allocate("NSObject", "GPUIWindowStateArchiverDelegate");
    errdefer n.objc_disposeClassPair(archiver);
    const unarchiver = try n.allocate("NSKeyedUnarchiver", "GPUIWindowStateKeyedUnarchiver");
    errdefer n.objc_disposeClassPair(unarchiver);
    const element = try n.allocate("NSAccessibilityElement", "GPUIAccessibilityElement");
    errdefer n.objc_disposeClassPair(element);
    for ([_]Id{ window, panel }) |c| {
        try n.addSlot(c);
        try n.add(c, "canBecomeMainWindow", &yes, n.b ++ "@:");
        try n.add(c, "canBecomeKeyWindow", &yes, n.b ++ "@:");
        try n.add(c, "windowShouldClose:", &shouldClose, n.b ++ "@:@");
        try n.add(c, "close", &closeWindow, "v@:");
        for ([_][:0]const u8{
            "windowDidResize:",
            "windowDidMove:",
            "windowDidChangeScreen:",
            "windowDidChangeOcclusionState:",
            "windowDidBecomeKey:",
            "windowDidResignKey:",
        }) |selector|
            try n.add(c, selector, &notify, "v@:@");
        try views.addWindowMethods(c);
        try pointer.addWindowMethods(c);
        try chrome.addWindowMethods(c);
    }
    try n.addSlot(view);
    try n.add(view, "viewDidChangeEffectiveAppearance", &appearance, "v@:");
    try pointer.addViewMethods(view);
    try text.addMethods(view);
    try render.addMethods(view);
    try views.addViewMethods(view);
    try views.addContainerMethods(container);
    try chrome.addBlurMethods(blur);
    try chrome.addArchiverMethods(archiver);
    try chrome.addUnarchiverMethods(unarchiver);
    try ax.addMethods(view, element);
    if (quick) |q| try q.install(view);
    for ([_]Id{ window, panel, view, container, blur, archiver, unarchiver, element }) |c| n.objc_registerClassPair(c);
    registered = true;
    quick_look = quick;
}
// NSWindowStyleMask. Keep the titled style even with hidden chrome so
// native resizing, tab groups and full-size content work together.
const titled = 1;
const closable = 1 << 1;
const miniaturizable = 1 << 2;
const resizable = 1 << 3;
const nonactivating_panel = 1 << 7;
const full_size_content = 1 << 15;
pub fn mask(params: *const p.WindowParams) usize {
    var result: usize = titled;
    if (params.titlebar) |title| {
        result |= closable;
        if (params.is_resizable) result |= resizable;
        if (params.is_minimizable) result |= miniaturizable;
        if (title.appears_transparent) result |= full_size_content;
    } else result |= full_size_content;
    if (params.kind == .pop_up or params.kind == .anchored_popup) result |= nonactivating_panel;
    return result;
}

pub fn open(a: Allocator, handle: root.WindowId, params: *const p.WindowParams, options: root.Options, renderer: root.Renderer) !*W {
    errdefer renderer.destroy(renderer.context);
    if (n.pthread_main_np() == 0) return error.NotMainThread;
    if (params.kind == .layer_shell) return error.UnsupportedWindowKind;
    const pool = n.pool.init();
    defer pool.deinit();
    try registerClasses(options.quick_look);
    const w = try a.create(W);
    errdefer a.destroy(w);
    const app = n.app();
    const tabs = if (params.tabbing_identifier) |*s| try n.ns(s.asStr()) else null;
    send(void, n.class("NSWindow"), "setAllowsAutomaticWindowTabbing:", .{n.boolean(tabs != null)});
    const style = mask(params);
    const monitor = (if (params.display_id) |id| display.MacDisplay.findById(id) else null) orelse display.MacDisplay.primary();
    const screen = (if (monitor) |m| n.screenFor(m.id()) else null) orelse n.get(n.class("NSScreen"), "mainScreen");
    const frame = n.frame(screen);
    const bounds = params.window_bounds.getBounds();
    const height = if (monitor) |m| m.bounds().size.height.value else @as(f32, @floatCast(frame.size.height));
    const rect = n.Rect{
        .origin = .{ .x = frame.origin.x + bounds.origin.x.value, .y = frame.origin.y + (height - bounds.origin.y.value) },
        .size = .from(bounds.size),
    };
    const content_rect = send(n.Rect, n.class("NSWindow"), "contentRectForFrameRect:styleMask:", .{ rect, style });
    const allocated = if (params.kind == .normal) n.alloc("GPUIWindow") else n.alloc("GPUIPanel");
    const obj = send(?Id, allocated, "initWithContentRect:styleMask:backing:defer:screen:", .{
        content_rect,
        style,
        @as(usize, 2),
        n.boolean(false),
        screen,
    }) orelse return error.WindowCreationFailed;
    send(void, obj, "setReleasedWhenClosed:", .{n.boolean(false)});
    errdefer {
        send(void, obj, "close", .{});
        n.release(obj);
    }
    send(void, obj, "registerForDraggedTypes:", .{n.arrayOf(n.NSFilenamesPboardType)});
    const content = n.get(obj, "contentView") orelse return error.ViewDetached;
    const view = send(?Id, n.alloc("GPUIView"), "initWithFrame:", .{send(n.Rect, content, "bounds", .{})}) orelse return error.ViewCreationFailed;
    errdefer n.release(view);
    w.* = .{
        .allocator = a,
        .io = options.io,
        .handle = handle,
        .window = obj,
        .view = view,
        .renderer = renderer,
        .cursor_visible = options.cursor_visible,
        .quick_look = quick_look,
        .app_owns_titlebar_drag = params.app_owns_titlebar_drag,
        .chrome = .{ .position = if (params.titlebar) |title| title.traffic_light_position else null, .transparent = if (params.titlebar) |title| title.appears_transparent else true },
    };
    w.loop = try .init(w, options.background_executor, options.profile);
    errdefer w.loop.deinit();
    n.slot(W, obj).* = w;
    n.slot(W, view).* = w;
    errdefer {
        send(void, obj, "setDelegate:", .{n.nil});
        n.slot(W, obj).* = null;
        n.slot(W, view).* = null;
        w.closed = true;
        @import("tasks.zig").cancel(w);
    }
    send(void, obj, "setDelegate:", .{obj});
    if (params.titlebar) |*titlebar| if (titlebar.title) |*title| try w.setTitle(title.asStr());
    send(void, obj, "setMovable:", .{n.boolean(params.is_movable)});
    if (params.window_min_size) |size| send(void, obj, "setContentMinSize:", .{n.Size.from(size)});
    if (w.chrome.transparent) {
        send(void, obj, "setTitlebarAppearsTransparent:", .{n.boolean(true)});
        send(void, obj, "setTitleVisibility:", .{@as(isize, 1)});
    }
    send(void, view, "setAutoresizingMask:", .{@as(usize, 18)});
    send(void, view, "setWantsBestResolutionOpenGLSurface:", .{n.boolean(true)});
    send(void, view, "setWantsLayer:", .{n.boolean(true)});
    send(void, view, "setLayerContentsRedrawPolicy:", .{@as(isize, 2)});
    send(void, view, "setLayerContentsPlacement:", .{@as(isize, 11)});
    send(void, content, "addSubview:", .{view});
    _ = send(n.Bool, obj, "makeFirstResponder:", .{view});
    // Enter/exit and movement, including inactive windows. InVisibleRect
    // lets AppKit track the area as the content resizes.
    const tracking = send(?Id, n.alloc("NSTrackingArea"), "initWithRect:options:owner:userInfo:", .{
        n.Rect{},
        @as(usize, 0x283),
        view,
        n.nil,
    }) orelse return error.TrackingAreaUnavailable;
    defer n.release(tracking);
    send(void, view, "addTrackingArea:", .{tracking});
    const maximized = params.window_bounds == .maximized;
    if (maximized) {
        send(void, obj, "setFrameTopLeftPoint:", .{rect.origin});
        send(void, obj, "zoom:", .{n.nil});
    }
    const main = n.get(app, "mainWindow");
    switch (params.kind) {
        .normal, .floating => {
            const floating = params.kind == .floating;
            send(void, obj, "setLevel:", .{@as(isize, if (floating) 3 else 0)});
            send(void, obj, "setAcceptsMouseMovedEvents:", .{n.boolean(floating)});
            send(void, obj, "setTabbingIdentifier:", .{tabs});
        },
        .pop_up, .anchored_popup => {
            send(void, obj, "setLevel:", .{@as(isize, 101)});
            send(void, obj, "setAnimationBehavior:", .{@as(isize, 4)});
            send(void, obj, "setCollectionBehavior:", .{@as(usize, 0x101)});
        },
        .dialog => if (main) |parent| {
            const sheet = n.get(parent, "attachedSheet") orelse parent;
            w.sheet_parent = n.retain(sheet);
            send(void, sheet, "beginSheet:completionHandler:", .{ obj, n.nil });
        },
        .layer_shell => unreachable,
    }
    if (tabs != null) if (main) |parent| chrome.addTab(parent, obj);
    if (params.show) send(void, obj, if (params.focus) "makeKeyAndOrderFront:" else "orderFront:", .{n.nil});
    if (!maximized) send(void, obj, "setFrameTopLeftPoint:", .{rect.origin});
    w.chrome.move(w);
    w.loop.updateSize(w, null);
    if (w.visibility() == .visible) w.loop.start(w) catch |err| w.report(err);
    return w;
}

fn managed(obj: ?Id) ?*W {
    if (!registered or !(n.is(obj, "GPUIWindow") or n.is(obj, "GPUIPanel"))) return null;
    return W.live(obj.?);
}
pub fn activeWindow() ?root.WindowId {
    if (!registered) return null;
    return (managed(n.get(n.app(), "keyWindow")) orelse return null).handle;
}
pub fn orderedWindows(a: Allocator) ![]root.WindowId {
    var result: std.ArrayList(root.WindowId) = .empty;
    errdefer result.deinit(a);
    if (registered) if (n.get(n.app(), "orderedWindows")) |list| {
        for (0..n.count(list)) |i| {
            const obj = n.item(list, i);
            if (n.is(obj, "GPUIWindow")) if (W.live(obj)) |w| try result.append(a, w.handle);
        }
    };
    return result.toOwnedSlice(a);
}
pub fn setActiveWindowCursorStyle(style: root.CursorStyle) void {
    if (!registered) return;
    const app = n.app();
    const w = managed(n.get(app, "keyWindow")) orelse managed(n.get(app, "mainWindow")) orelse return;
    if (w.cursor_style == style) return;
    w.cursor_style = style;
    send(void, w.window, "invalidateCursorRectsForView:", .{w.view});
}
fn yes(_: Id, _: Sel) callconv(.c) n.Bool {
    return n.boolean(true);
}
fn shouldClose(obj: Id, _: Sel, _: ?Id) callconv(.c) n.Bool {
    const w = W.acquire(obj) orelse return n.boolean(true);
    defer w.release();
    return n.boolean(w.emit("should_close", .{}) orelse true);
}
fn closeWindow(obj: Id, cmd: Sel) callconv(.c) void {
    const w = W.acquire(obj);
    defer if (w) |window| window.release();
    if (w) |window| window.markClosed();
    n.super(void, obj, n.windowBase(obj), cmd, .{});
}
/// NSWindow can still be traversing its responder chain when the last
/// application owner disappears. Only native references cross this hop.
pub fn deferClose(w: *W) void {
    dispatch.async_f(dispatch.get_main_queue(), n.retain(w.window), finishClose);
}
fn finishClose(ctx: ?Id) callconv(.c) void {
    const pool = n.pool.init();
    defer pool.deinit();
    const obj = ctx.?;
    defer n.release(obj);
    if (n.get(obj, "sheetParent")) |parent| send(void, parent, "endSheet:", .{obj});
    send(void, obj, "close", .{});
}
fn appearance(obj: Id, _: Sel) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    _ = w.emit("appearance_changed", .{});
    w.chrome.move(w);
}
fn notify(obj: Id, cmd: Sel, _: ?Id) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    if (cmd == n.sel("windowDidResize:")) {
        w.chrome.move(w);
    } else if (cmd == n.sel("windowDidMove:")) {
        _ = w.emit("moved", .{});
    } else if (cmd == n.sel("windowDidChangeScreen:")) {
        if (w.loop.ca == null) w.loop.start(w) catch |err| w.report(err);
        w.loop.updateSize(w, null);
        w.enqueue(.display);
    } else if (cmd == n.sel("windowDidChangeOcclusionState:")) {
        if (w.visibility() == .visible) {
            if (w.loop.ca) |*link| link.rebuild(.{ .receiver = w.view }) catch |err| w.report(err);
            w.chrome.move(w);
            w.loop.start(w) catch |err| w.report(err);
        } else w.loop.stop();
        if (w.last_visibility != null) w.enqueue(.visibility);
    } else {
        const signal = w.loop.signal(w);
        const active = w.isActive();
        w.cursor_visible.store(true, .monotonic);
        const became_key = cmd == n.sel("windowDidBecomeKey:");
        if (became_key and !active) return send(void, obj, "resignKeyWindow", .{});
        w.accessibility.focus(w, active and (w.views.entries.items.len == 0 or n.get(obj, "firstResponder") == w.view));
        if (became_key and active) {
            if (w.activated) w.loop.nativeFrame(w, signal) else w.activated = true;
        }
        w.enqueue(.{ .active = active });
    }
}
