//! UIWindow, UIViewController and CAMetalLayer integration. Apache-2.0 Zig
//! rewrite of crates/gpui_platform_ios/src/ios/window.rs at 8033604e6b36.
//! All UIKit objects, callbacks and renderer entry points are main-thread
//! confined. GPU completion handlers own their resources independently.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const e = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const input = @import("../input.zig");
const metal = @import("../metal.zig");
const executor = @import("../executor.zig");
const px = @import("../geometry.zig").px;
const deviceSize = @import("../atlas.zig").deviceSize;
const app = @import("application.zig");
const screens = @import("display.zig");
const events = @import("events.zig");
const text = @import("text_input.zig");
const n = @import("native.zig");
const send = n.send;
const Id = n.Id;
const Sel = n.Sel;
const testing = std.testing;
extern const UIKeyboardFrameEndUserInfoKey: Id;
extern const UIKeyboardWillChangeFrameNotification: Id;
extern const UIKeyboardWillHideNotification: Id;

/// Foreground color of the time, signal and battery indicators.
pub const StatusBarContentStyle = enum {
    light,
    dark,
    pub const default: StatusBarContentStyle = .dark;
};
var status_style = std.atomic.Value(u8).init(0);

/// Set light or dark foreground content on every GPUI status bar. Invoke on main.
pub fn setStatusBarStyle(style: StatusBarContentStyle) void {
    status_style.store(@intFromBool(style == .light), .monotonic);
    app.refreshStatusBar();
}

const Controller = n.Class(?*IosWindow, "GPUIViewController", "UIViewController");
const View = n.Class(?*IosWindow, "GPUIMetalView", "UIView");

fn installController(cls: Id) !void {
    try n.method(cls, "preferredStatusBarStyle", &preferredStatusBarStyle, "q@:");
    try n.method(cls, "viewDidLayoutSubviews", &didLayout, "v@:");
    try n.method(cls, "gpuiKeyboardFrame:", &keyboardFrame, "v@:@");
    try n.method(cls, "gpuiKeyboardHide:", &keyboardHide, "v@:@");
}
fn installView(cls: Id) !void {
    try n.protocol(cls, "UIGestureRecognizerDelegate");
    try n.method(n.meta(cls), "layerClass", &layerClass, "#@:");
    try n.method(cls, "traitCollectionDidChange:", &traitsChanged, "v@:@");
    inline for (.{ "Began", "Moved", "Ended", "Cancelled" }) |phase|
        try n.method(cls, "touches" ++ phase ++ ":withEvent:", &touches, "v@:@@");
    try n.method(cls, "handleScroll:", &scroll, "v@:@");
    try n.method(cls, "handleBackGesture:", &back, "v@:@");
    try n.method(cls, "gestureRecognizerShouldBegin:", &gestureShouldBegin, "B@:@");
}
fn preferredStatusBarStyle(_: Id, _: Sel) callconv(.c) isize {
    return if (status_style.load(.monotonic) == 1) 1 else 3;
}
fn didLayout(obj: Id, cmd: Sel) callconv(.c) void {
    n.super(void, obj, "UIViewController", cmd, .{});
    const window = Controller.state(obj).* orelse return;
    var guard = window.hold();
    defer guard.deinit();
    window.layout();
}
// NSNumber and values containing a point or range are NSValues too.
// Calling CGRectValue on the wrong payload can raise an Objective-C
// exception. Only pass a finite rectangle into UIKit's coordinate spaces.
fn keyboardRect(value: Id) ?n.Rect {
    if (!n.isKind(value, n.class("NSValue"))) return null;
    const encoding = send(?[*:0]const u8, value, "objCType", .{}) orelse return null;
    if (!std.mem.eql(u8, std.mem.span(encoding), n.Rect.encoding)) return null;
    const rect = send(n.Rect, value, "CGRectValue", .{});
    return if (validFrame(rect)) rect else null;
}
fn validFrame(rect: n.Rect) bool {
    return rect.size.width >= 0 and rect.size.height >= 0 and
        std.math.isFinite(rect.origin.x) and std.math.isFinite(rect.origin.y) and
        std.math.isFinite(rect.origin.x + rect.size.width) and std.math.isFinite(rect.origin.y + rect.size.height);
}
fn keyboardFrame(obj: Id, _: Sel, notification: Id) callconv(.c) void {
    const window = Controller.state(obj).* orelse return;
    var guard = window.hold();
    defer guard.deinit();
    const info = n.get(notification, "userInfo") orelse return;
    const value = send(?Id, info, "objectForKey:", .{UIKeyboardFrameEndUserInfoKey}) orelse return;
    const screen_rect = keyboardRect(value) orelse return;
    const window_rect = send(n.Rect, window.native, "convertRect:fromWindow:", .{ screen_rect, n.nil });
    const rect = send(n.Rect, window.view, "convertRect:fromView:", .{ window_rect, window.native });
    const frame = send(n.Rect, window.view, "bounds", .{});
    window.keyboardHeight(events.coveredBottomEdge(frame.logical(), rect.logical()));
}
fn keyboardHide(obj: Id, _: Sel, _: Id) callconv(.c) void {
    const window = Controller.state(obj).* orelse return;
    var guard = window.hold();
    defer guard.deinit();
    window.keyboardHeight(0);
}
fn layerClass(_: Id, _: Sel) callconv(.c) Id {
    return n.class("CAMetalLayer");
}
fn traitsChanged(obj: Id, cmd: Sel, previous: ?Id) callconv(.c) void {
    n.super(void, obj, "UIView", cmd, .{previous});
    const window = View.state(obj).* orelse return;
    var guard = window.hold();
    defer guard.deinit();
    const traits = n.get(obj, "traitCollection") orelse return;
    if (send(bool, traits, "hasDifferentColorAppearanceComparedToTraitCollection:", .{previous}))
        _ = window.callbacks.appearance.invoke(.{});
}
fn touches(obj: Id, _: Sel, contacts: Id, _: ?Id) callconv(.c) void {
    // Closing on the first contact can remove the last owner of the view.
    // Keep its cleared back-reference readable for the rest of this batch.
    _ = n.retain(obj);
    defer n.release(obj);
    const iter = n.get(contacts, "objectEnumerator") orelse return;
    while (n.get(iter, "nextObject")) |touch| {
        const window = View.state(obj).* orelse return;
        var guard = window.hold();
        defer guard.deinit();
        const event = events.touch(touch, obj, window.foreground.inner.now());
        window.pointer.position = event.position;
        if (window.keyboard.dismiss(event)) window.hideSoftKeyboard();
        _ = window.pointer.dispatch(&window.callbacks, .{ .touch = event });
    }
}
fn scroll(obj: Id, _: Sel, recognizer: Id) callconv(.c) void {
    const window = View.state(obj).* orelse return;
    var guard = window.hold();
    defer guard.deinit();
    const event = events.scroll(recognizer, obj) orelse return;
    window.pointer.position = event.position;
    window.pointer.modifiers = event.modifiers;
    _ = window.pointer.dispatch(&window.callbacks, .{ .scroll = event });
}
fn gestureShouldBegin(obj: Id, _: Sel, recognizer: Id) callconv(.c) bool {
    const window = View.state(obj).* orelse return false;
    if (recognizer != window.back_recognizer) return true;
    var guard = window.hold();
    defer guard.deinit();
    return window.pointer.beginBack(&window.callbacks, events.location(recognizer, obj));
}
fn back(obj: Id, _: Sel, recognizer: Id) callconv(.c) void {
    const window = View.state(obj).* orelse return;
    var guard = window.hold();
    defer guard.deinit();
    const start = window.pointer.back_start orelse return;
    const event = events.back(recognizer, obj, start) orelse return;
    window.pointer.stepBack(&window.callbacks, event);
}

pub fn appearanceFor(obj: ?Id) t.WindowAppearance {
    const traits = n.get(obj, "traitCollection") orelse return .light;
    return if (send(isize, traits, "userInterfaceStyle", .{}) == 2) .dark else .light;
}

const Callbacks = struct {
    frame: p.Slot(p.FrameCallback) = .{},
    input: p.Slot(p.InputCallback) = .{},
    active: p.Slot(p.BoolCallback) = .{},
    visibility: p.Slot(p.VisibilityCallback) = .{},
    hover: p.Slot(p.BoolCallback) = .{},
    resize: p.Slot(p.ResizeCallback) = .{},
    display: p.Slot(p.VoidCallback) = .{},
    moved: p.Slot(p.VoidCallback) = .{},
    should_close: p.Slot(p.PredicateCallback) = .{},
    close: p.Slot(p.VoidCallback) = .{},
    appearance: p.Slot(p.VoidCallback) = .{},
    insets: p.Slot(p.InsetsCallback) = .{},

    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |field| @field(self, field).deinit();
    }
};

const Presentation = struct {
    force_render: bool = true,
    visibility: t.WindowVisibility = .visible,

    fn request(self: *Presentation, callbacks: *Callbacks) void {
        if (callbacks.frame.value == null) return;
        const force = self.force_render;
        self.force_render = false;
        _ = callbacks.frame.invoke(.{.{ .force_render = force }});
    }
    fn setVisibility(self: *Presentation, callbacks: *Callbacks, value: t.WindowVisibility) void {
        if (value == self.visibility) return;
        self.visibility = value;
        _ = callbacks.visibility.invoke(.{value});
    }
    fn active(callbacks: *Callbacks, value: bool) void {
        _ = callbacks.hover.invoke(.{value});
        _ = callbacks.active.invoke(.{value});
    }
};

const Pointer = struct {
    position: p.Point = .{},
    modifiers: keys.Modifiers = .{},
    back_start: ?p.Point = null,

    fn dispatch(_: *Pointer, callbacks: *Callbacks, event: e.PlatformInput) bool {
        const result = callbacks.input.invoke(.{&event}) orelse return false;
        return result.default_prevented;
    }
    fn beginBack(self: *Pointer, callbacks: *Callbacks, start: p.Point) bool {
        const claimed = self.dispatch(callbacks, .{ .back_gesture = .{ .start_position = start } });
        self.back_start = if (claimed) start else null;
        return claimed;
    }
    fn stepBack(self: *Pointer, callbacks: *Callbacks, event: e.BackGestureEvent) void {
        if (event.phase == .committed or event.phase == .cancelled) self.back_start = null;
        _ = self.dispatch(callbacks, .{ .back_gesture = event });
    }
};

fn configureGestures(view: Id) !Id {
    const pan = try n.create(n.class("UIPanGestureRecognizer"), "initWithTarget:action:", .{ view, n.sel("handleScroll:") });
    defer n.release(pan);
    send(void, pan, "setAllowedScrollTypesMask:", .{@as(isize, 3)});
    const empty = n.get(n.class("NSArray"), "array") orelse return error.NativeAllocationFailed;
    send(void, pan, "setAllowedTouchTypes:", .{empty});
    send(void, pan, "setCancelsTouchesInView:", .{false});
    send(void, view, "addGestureRecognizer:", .{pan});

    const edge = try n.create(n.class("UIScreenEdgePanGestureRecognizer"), "initWithTarget:action:", .{ view, n.sel("handleBackGesture:") });
    const rtl = send(isize, view, "effectiveUserInterfaceLayoutDirection", .{}) == 1;
    send(void, edge, "setEdges:", .{@as(usize, if (rtl) 8 else 2)});
    send(void, edge, "setDelegate:", .{view});
    send(void, view, "addGestureRecognizer:", .{edge});
    return edge;
}

fn configureCorners(view: Id) void {
    if (!n.responds(view, "effectiveRadiusForCorner:")) return;
    const concentric = n.get(n.lookup("UICornerRadius"), "containerConcentricRadius") orelse return;
    const cls = n.lookup("UICornerConfiguration") orelse return;
    const config = send(?Id, cls, "configurationWithRadius:", .{concentric}) orelse return;
    send(void, view, "setCornerConfiguration:", .{config});
}
fn radius(view: Id, corner: usize) @import("../geometry.zig").Pixels {
    return px(@floatCast(send(f64, view, "effectiveRadiusForCorner:", .{corner})));
}
fn pixels(value: f64) i32 {
    return @intFromFloat(@min(@max(0, value), std.math.maxInt(i32)));
}
fn sizeChanged(old: p.Size, scale: f32, size: p.Size, new_scale: f32) bool {
    return !old.eql(size) or @abs(scale - new_scale) >= 0.01;
}

/// A fullscreen or split-screen UIKit window owned by a PlatformWindow.
/// Native references and registry entries borrow this pinned allocation.
pub const IosWindow = struct {
    allocator: std.mem.Allocator,
    application: ?*app.Application,
    foreground: executor.ForegroundExecutor,
    weak: p.PlatformWindow = undefined,
    handle: t.WindowId,
    native: Id,
    controller: Id,
    view: Id,
    text_view: Id,
    back_recognizer: Id,
    screen: p.PlatformDisplay,
    last_display_id: t.DisplayId,
    frame: p.Bounds,
    scale: f32,
    renderer: metal.MetalRenderer,
    callbacks: Callbacks = .{},
    presentation: Presentation = .{},
    pointer: Pointer = .{},
    keyboard: events.Keyboard = .{},

    /// The platform binding pins the window before enabling any native callback.
    pub fn init(application: *app.Application, foreground: executor.ForegroundExecutor, context: metal.Context, handle: t.WindowId) !p.PlatformWindow {
        if (!n.onMain()) return error.NotMainThread;
        const pool = n.Pool.init();
        defer pool.deinit();
        const a = application.allocator;
        var backend = try create(application, foreground, context, handle);
        var owned = p.PlatformWindow.initOwned(a, backend) catch |err| {
            backend.deinit();
            return err;
        };
        errdefer owned.deinit();
        const self: *IosWindow = @ptrCast(@alignCast(owned.impl.context));
        self.weak = owned;
        try application.windows.register(a, self);
        Controller.state(self.controller).* = self;
        View.state(self.view).* = self;
        n.observe(self.controller, "gpuiKeyboardFrame:", UIKeyboardWillChangeFrameNotification);
        n.observe(self.controller, "gpuiKeyboardHide:", UIKeyboardWillHideNotification);
        self.activate();
        return owned;
    }

    fn create(application: *app.Application, foreground: executor.ForegroundExecutor, context: metal.Context, handle: t.WindowId) !IosWindow {
        try Controller.register(installController);
        try View.register(installView);
        try text.register();
        const screen = (if (application.scene) |scene| n.get(scene, "screen") else screens.main()) orelse return error.NoDisplay;
        const rect = send(n.Rect, screen, "bounds", .{});
        const scale = send(f64, screen, "scale", .{});
        const native = if (application.scene) |scene|
            try n.create(n.class("UIWindow"), "initWithWindowScene:", .{scene})
        else
            try n.create(n.class("UIWindow"), "initWithFrame:", .{rect});
        errdefer n.release(native);
        if (application.scene != null) send(void, native, "setFrame:", .{rect});

        const view = try n.create(View.cls, "initWithFrame:", .{n.Rect{ .size = rect.size }});
        errdefer n.release(view);
        const layer = n.get(view, "layer") orelse return error.MissingMetalLayer;
        if (!n.isKind(layer, n.class("CAMetalLayer"))) return error.MissingMetalLayer;
        send(void, layer, "setContentsScale:", .{scale});
        var renderer = try metal.MetalRenderer.fromLayer(context, layer, false);
        errdefer renderer.deinit();
        renderer.updateDrawableSize(deviceSize(pixels(rect.size.width * scale), pixels(rect.size.height * scale)));
        send(void, view, "setAutoresizingMask:", .{@as(usize, (1 << 1) | (1 << 4))});
        send(void, view, "setUserInteractionEnabled:", .{true});
        send(void, view, "setMultipleTouchEnabled:", .{true});
        configureCorners(view);
        const edge = try configureGestures(view);
        errdefer n.release(edge);
        const controller = try Controller.new(null);
        errdefer n.release(controller);
        send(void, controller, "setView:", .{view});
        send(void, native, "setRootViewController:", .{controller});
        const responder = try text.init(application.allocator);
        errdefer n.release(responder);
        send(void, view, "addSubview:", .{responder});
        const screen_handle = try screens.IosDisplay.init(application.allocator, n.get(native, "screen") orelse screen);
        return .{
            .allocator = application.allocator,
            .application = application,
            .foreground = foreground.clone(),
            .handle = handle,
            .native = native,
            .controller = controller,
            .view = view,
            .text_view = responder,
            .back_recognizer = edge,
            .screen = screen_handle,
            .last_display_id = screen_handle.id(),
            .frame = .{ .size = rect.logical().size },
            .scale = @floatCast(scale),
            .renderer = renderer,
        };
    }

    pub fn deinit(self: *IosWindow) void {
        const pool = n.Pool.init();
        defer pool.deinit();
        if (self.application) |application| application.windows.unregister(self);
        Controller.state(self.controller).* = null;
        View.state(self.view).* = null;
        // The UIViewController superclass may own unrelated registrations.
        for ([_]Id{ UIKeyboardWillChangeFrameNotification, UIKeyboardWillHideNotification }) |name|
            send(void, n.center(), "removeObserver:name:object:", .{ self.controller, name, n.nil });
        text.detach(self.text_view);
        send(void, self.native, "setHidden:", .{true});
        self.callbacks.deinit();
        self.renderer.deinit();
        self.screen.deinit();
        n.release(self.text_view);
        n.release(self.back_recognizer);
        n.release(self.view);
        n.release(self.controller);
        n.release(self.native);
        self.foreground.deinit();
    }

    /// Hold a strong reference until the current native callback has returned.
    pub fn hold(self: *IosWindow) p.PlatformWindow {
        return self.weak.clone();
    }
    pub fn attachToScene(self: *IosWindow, scene: Id) void {
        send(void, self.native, "setWindowScene:", .{scene});
        self.activate();
        self.layout();
    }
    pub fn refreshStatusBar(self: *IosWindow) void {
        send(void, self.controller, "setNeedsStatusBarAppearanceUpdate", .{});
    }
    pub fn requestFrame(self: *IosWindow) void {
        self.presentation.request(&self.callbacks);
    }
    pub fn notifyVisibility(self: *IosWindow, value: t.WindowVisibility) void {
        self.presentation.setVisibility(&self.callbacks, value);
    }
    pub fn notifyActive(self: *IosWindow, active: bool) void {
        Presentation.active(&self.callbacks, active);
    }
    fn keyboardHeight(self: *IosWindow, value: f32) void {
        if (self.keyboard.setHeight(value)) self.notifyInsets();
    }
    fn notifyInsets(self: *IosWindow) void {
        if (self.callbacks.insets.value != null) _ = self.callbacks.insets.invoke(.{self.insets()});
    }
    fn layout(self: *IosWindow) void {
        const rect = send(n.Rect, self.view, "bounds", .{});
        const screen_obj = n.get(self.native, "screen") orelse return;
        const scale = screens.scale(screen_obj);
        const id = screens.screenId(screen_obj);
        if (self.last_display_id != id) {
            self.last_display_id = id;
            _ = self.callbacks.display.invoke(.{});
        }
        const size = rect.logical().size;
        self.notifyInsets();
        if (!sizeChanged(self.frame.size, self.scale, size, scale)) return;
        self.frame = .{ .size = size };
        self.scale = scale;
        send(void, self.renderer.layerPtr().?, "setContentsScale:", .{@as(f64, scale)});
        self.renderer.updateDrawableSize(deviceSize(pixels(size.width.value * scale), pixels(size.height.value * scale)));
        _ = self.callbacks.resize.invoke(.{ size, scale });
    }

    pub fn windowHandle(self: *IosWindow) !p.NativeWindowHandle {
        return .{ .ui_kit = self.view };
    }
    pub fn displayHandle(_: *IosWindow) !p.NativeDisplayHandle {
        return .ui_kit;
    }
    pub fn bounds(self: *IosWindow) p.Bounds {
        return self.frame;
    }
    pub fn windowBounds(self: *IosWindow) t.WindowBounds {
        return .{ .fullscreen = self.frame };
    }
    pub fn contentSize(self: *IosWindow) p.Size {
        return self.frame.size;
    }
    pub fn scaleFactor(self: *IosWindow) f32 {
        return self.scale;
    }
    pub fn appearance(self: *IosWindow) t.WindowAppearance {
        return appearanceFor(self.view);
    }
    pub fn display(self: *IosWindow) ?p.PlatformDisplay {
        // A scene can move before viewDidLayoutSubviews. Query its current
        // display without consuming the pending display-change notification.
        const current = n.get(self.native, "screen") orelse return null;
        if (self.screen.id() != screens.screenId(current)) {
            const fresh = screens.IosDisplay.init(self.allocator, current) catch |err| {
                n.report(err);
                return null;
            };
            self.screen.deinit();
            self.screen = fresh;
        }
        return self.screen;
    }
    pub fn mousePosition(self: *IosWindow) p.Point {
        return self.pointer.position;
    }
    pub fn modifiers(self: *IosWindow) keys.Modifiers {
        return self.pointer.modifiers;
    }
    pub fn capslock(_: *IosWindow) keys.Capslock {
        return .{};
    }
    pub fn activate(self: *IosWindow) void {
        send(void, self.native, "makeKeyAndVisible", .{});
    }
    pub fn isActive(self: *IosWindow) bool {
        return send(bool, self.native, "isKeyWindow", .{});
    }
    pub const isHovered = isActive;
    pub fn visibility(self: *IosWindow) t.WindowVisibility {
        return self.presentation.visibility;
    }
    pub fn insets(self: *IosWindow) t.WindowInsets {
        const safe = send(n.Insets, self.view, "safeAreaInsets", .{});
        var result = t.WindowInsets{
            .safe_area = .{
                .top = px(@floatCast(safe.top)),
                .bottom = px(@floatCast(safe.bottom)),
                .left = px(@floatCast(safe.left)),
                .right = px(@floatCast(safe.right)),
            },
            .ime = .{ .bottom = px(self.keyboard.height) },
        };
        if (n.responds(self.view, "effectiveRadiusForCorner:")) result.corner_radii = .{
            .top_left = radius(self.view, 1),
            .top_right = radius(self.view, 2),
            .bottom_left = radius(self.view, 4),
            .bottom_right = radius(self.view, 8),
        };
        return result;
    }
    pub fn setInputHandler(self: *IosWindow, value: p.AnyInputHandler) void {
        text.setHandler(self.text_view, value);
    }
    pub fn takeInputHandler(self: *IosWindow) ?p.AnyInputHandler {
        return text.takeHandler(self.text_view);
    }
    pub fn showSoftKeyboard(self: *IosWindow) void {
        text.keyboardVisible(self.text_view, true);
    }
    pub fn hideSoftKeyboard(self: *IosWindow) void {
        text.keyboardVisible(self.text_view, false);
    }
    pub fn textInputStateChanged(self: *IosWindow, change: input.TextInputStateChange) void {
        text.changed(self.text_view, change);
    }
    pub fn setTextInputConfiguration(self: *IosWindow, configuration: input.TextInputConfiguration) void {
        text.configure(self.text_view, configuration);
    }
    // UIKit asks UITextInput for candidate geometry. It also owns the window
    // size, chrome, fullscreen state and presentation of system UI.
    pub fn updateImePosition(_: *IosWindow, _: p.Bounds) void {}
    pub fn isMaximized(_: *IosWindow) bool {
        return true;
    }
    pub const isFullscreen = isMaximized;
    pub fn resize(_: *IosWindow, _: p.Size) !void {}
    pub fn minimize(_: *IosWindow) void {}
    pub fn zoom(_: *IosWindow) !void {}
    pub fn toggleFullscreen(_: *IosWindow) !void {}
    pub fn setTitle(_: *IosWindow, _: []const u8) !void {}
    pub fn backgroundAppearance(_: *IosWindow) t.WindowBackgroundAppearance {
        return .@"opaque";
    }
    pub fn setBackgroundAppearance(_: *IosWindow, _: t.WindowBackgroundAppearance) void {}
    pub fn prompt(_: *IosWindow, _: t.PromptLevel, _: []const u8, _: ?[]const u8, _: []const t.PromptButton) ?p.PromptTask {
        return null;
    }

    pub fn onRequestFrame(self: *IosWindow, cb: p.FrameCallback) void {
        self.callbacks.frame.replace(cb);
    }
    pub fn onInput(self: *IosWindow, cb: p.InputCallback) void {
        self.callbacks.input.replace(cb);
    }
    pub fn onActiveStatusChange(self: *IosWindow, cb: p.BoolCallback) void {
        self.callbacks.active.replace(cb);
    }
    pub fn onVisibilityChange(self: *IosWindow, cb: p.VisibilityCallback) void {
        self.callbacks.visibility.replace(cb);
    }
    pub fn onHoverStatusChange(self: *IosWindow, cb: p.BoolCallback) void {
        self.callbacks.hover.replace(cb);
    }
    pub fn onResize(self: *IosWindow, cb: p.ResizeCallback) void {
        self.callbacks.resize.replace(cb);
    }
    pub fn onDisplayChanged(self: *IosWindow, cb: p.VoidCallback) void {
        self.callbacks.display.replace(cb);
    }
    pub fn onMoved(self: *IosWindow, cb: p.VoidCallback) void {
        self.callbacks.moved.replace(cb);
    }
    pub fn onShouldClose(self: *IosWindow, cb: p.PredicateCallback) void {
        self.callbacks.should_close.replace(cb);
    }
    pub fn onClose(self: *IosWindow, cb: p.VoidCallback) void {
        self.callbacks.close.replace(cb);
    }
    pub fn onAppearanceChanged(self: *IosWindow, cb: p.VoidCallback) void {
        self.callbacks.appearance.replace(cb);
    }
    pub fn onInsetsChanged(self: *IosWindow, cb: p.InsetsCallback) void {
        self.callbacks.insets.replace(cb);
    }

    pub fn draw(self: *IosWindow, scene: *const p.Scene) t.DrawOutcome {
        self.renderer.draw(scene) catch |err| {
            self.presentation.force_render = true;
            if (err == error.DeviceLost) {
                self.renderer.recoverDevice() catch |failure| n.report(failure);
            } else if (err != error.DrawableUnavailable) n.report(err);
            return .deferred;
        };
        return .presented;
    }
    pub fn renderToImage(self: *IosWindow, scene: *const p.Scene) !p.BgraImage {
        const image = try self.renderer.renderToImage(scene);
        return .{ .allocator = image.allocator, .dimensions = image.extent, .data = image.bytes };
    }
    pub fn spriteAtlas(self: *IosWindow) p.PlatformAtlas {
        return self.renderer.spriteAtlas().platform();
    }
    pub fn isSubpixelRenderingSupported(_: *IosWindow) bool {
        return false;
    }
    pub fn gpuSpecs(self: *IosWindow) !?p.GpuSpecs {
        const specs = try self.renderer.gpuSpecs(self.allocator);
        return .{
            .allocator = specs.allocator,
            .is_software_emulated = specs.is_software_emulated,
            .device_name = specs.device_name,
            .driver_name = specs.driver_name,
            .driver_info = specs.driver_info,
        };
    }
};

test "ios.window activation follows hover, visibility deduplicates and first delivered frame forces" {
    const Recorder = struct {
        events: [8]u8 = undefined,
        used: usize = 0,
        fn push(self: *@This(), byte: u8) void {
            self.events[self.used] = byte;
            self.used += 1;
        }
        fn frame(self: *@This(), options: t.RequestFrameOptions) void {
            self.push(if (options.force_render) 'F' else 'f');
        }
        fn visibility(self: *@This(), value: t.WindowVisibility) void {
            self.push(if (value == .hidden) 'h' else 'v');
        }
        fn hover(self: *@This(), value: bool) void {
            self.push(if (value) 'O' else 'o');
        }
        fn active(self: *@This(), value: bool) void {
            self.push(if (value) 'A' else 'a');
        }
    };
    var record = Recorder{};
    var callbacks = Callbacks{};
    defer callbacks.deinit();
    var presentation = Presentation{};
    presentation.request(&callbacks);
    callbacks.frame.replace(.init(&record, Recorder.frame));
    callbacks.visibility.replace(.init(&record, Recorder.visibility));
    callbacks.hover.replace(.init(&record, Recorder.hover));
    callbacks.active.replace(.init(&record, Recorder.active));
    presentation.request(&callbacks);
    presentation.request(&callbacks);
    Presentation.active(&callbacks, true);
    Presentation.active(&callbacks, false);
    presentation.setVisibility(&callbacks, .hidden);
    presentation.setVisibility(&callbacks, .hidden);
    presentation.setVisibility(&callbacks, .visible);
    try testing.expectEqualStrings("FfOAoahv", record.events[0..record.used]);
}

test "ios.window back gesture requires default prevention and clears before completion callback" {
    const Listener = struct {
        pointer: *Pointer,
        claim: bool = false,
        cleared: bool = false,
        fn event(self: *@This(), value: *const e.PlatformInput) p.DispatchEventResult {
            if (value.back_gesture.phase == .committed) self.cleared = self.pointer.back_start == null;
            return .{ .propagate = false, .default_prevented = self.claim };
        }
    };
    var pointer = Pointer{};
    var listener = Listener{ .pointer = &pointer };
    var callbacks = Callbacks{};
    defer callbacks.deinit();
    const start = p.Point.init(px(2), px(44));
    try testing.expect(!pointer.beginBack(&callbacks, start));
    callbacks.input.replace(.init(&listener, Listener.event));
    try testing.expect(!pointer.beginBack(&callbacks, start));
    listener.claim = true;
    try testing.expect(pointer.beginBack(&callbacks, start));
    pointer.stepBack(&callbacks, .{ .phase = .progressed, .start_position = start, .progress = 0.5 });
    try testing.expectEqualDeep(start, pointer.back_start.?);
    pointer.stepBack(&callbacks, .{ .phase = .committed, .start_position = start, .progress = 0.8 });
    try testing.expect(listener.cleared);
}

test "ios.window keyboard frames allow off-screen and hidden keyboards, rejecting invalid geometry" {
    try testing.expect(validFrame(.{}));
    try testing.expect(validFrame(.{ .origin = .{ .x = -8, .y = 640 }, .size = .{ .width = 390, .height = 300 } }));
    try testing.expect(!validFrame(.{ .size = .{ .height = -8 } }));
    try testing.expect(!validFrame(.{ .origin = .{ .y = std.math.nan(f64) } }));
    try testing.expect(!validFrame(.{ .size = .{ .width = std.math.inf(f64) } }));
}

test "ios.window size and scale changes use logical points and truncate physical pixels" {
    const size = p.Size.init(px(390.5), px(844));
    try testing.expect(!sizeChanged(size, 2, size, 2.009));
    try testing.expect(sizeChanged(size, 2, size, 2.015));
    try testing.expect(sizeChanged(size, 2, .{}, 2));
    try testing.expectEqual(1171, pixels(size.width.value * 3));
}
