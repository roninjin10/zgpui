//! Pinned window host and platform callbacks ported from app.rs and
//! window.rs of GPUI at 8033604e6b36, Apache-2.0.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const gp = @import("../application.zig");
const Window = @import("../window.zig").Window;
const profiler = @import("../profiler.zig");
const profile = @import("../window/profiler.zig");
const sprites = @import("../window_sprites.zig");
const Input = @import("../interactive.zig").PlatformInput;
const commands = @import("commands.zig");
const ime = @import("text_input.zig");
const tabs = @import("tabs.zig");
const ax = @import("../a11y.zig");

/// A backend can keep an event slot alive after a window closes. No slot
/// owns the window. All ordinary callbacks are UI-thread callbacks.
const Link = struct {
    a: Allocator,
    refs: usize = 1,
    owner: ?*Host,

    fn release(ctx: ?*anyopaque) void {
        const self: *Link = @ptrCast(@alignCast(ctx.?));
        self.refs -= 1;
        if (self.refs == 0) self.a.destroy(self);
    }

    fn bind(self: *Link, comptime C: type, comptime method: anytype, comptime fallback: C.Result) C {
        self.refs += 1;
        return .{
            .context = self,
            .release = release,
            .call = struct {
                fn run(ctx: ?*anyopaque, args: C.Args) C.Result {
                    const link: *Link = @ptrCast(@alignCast(ctx.?));
                    const host = link.owner orelse return fallback;
                    if (host.closing) return fallback;
                    // AppKit can synchronously ask for a hit or focus change
                    // while moving the native controls during presentation.
                    if (comptime C == p.HitTestNativeViewCallback or C == p.NativeViewCallback or C == p.NativeKeyCallback) {
                        if (host.busy or host.rendering) return fallback;
                    }
                    var app_guard = host.rt.owner.clone();
                    defer app_guard.deinit();
                    const cx = host.window.app;
                    cx.startUpdate();
                    defer cx.finishUpdate();
                    const scope = @import("../window_context/routes.zig").CreationScope.init(cx, host.id);
                    defer scope.deinit();
                    const was_busy = host.busy;
                    host.busy = true;
                    defer if (!was_busy) host.leave();
                    return @call(.auto, method, .{host} ++ args);
                }
            }.run,
        };
    }
};

/// Accessibility adapters can enqueue work off the UI thread. Keep only
/// the thread-safe event queue and platform wake callback in this capture.
const Accessibility = struct {
    a: Allocator,
    callbacks: ax.A11yCallbacks,
    waker: ?p.FrameWaker,

    fn get(ctx: *anyopaque) *Accessibility {
        return @ptrCast(@alignCast(ctx));
    }
    fn wake(ctx: ?*anyopaque) void {
        if (get(ctx.?).waker) |waker| waker.invoke(.{}) catch |err| {
            if (err != error.WindowClosed) std.log.err("failed to wake window for accessibility ({t})", .{err});
        };
    }
    fn activate(ctx: *anyopaque) ?ax.TreeUpdate {
        return get(ctx).callbacks.activation() catch null;
    }
    fn request(ctx: *anyopaque, action: ax.ActionRequest) void {
        get(ctx).callbacks.action(action) catch |err| {
            if (err != error.WindowClosed) std.log.err("accessibility action failed ({t})", .{err});
        };
    }
    fn deactivate(ctx: *anyopaque) void {
        get(ctx).callbacks.deactivation() catch |err| {
            if (err != error.WindowClosed) std.log.err("accessibility deactivation failed ({t})", .{err});
        };
    }
    fn release(ctx: *anyopaque) void {
        const self = get(ctx);
        self.callbacks.deinit();
        if (self.waker) |*waker| waker.deinit();
        self.a.destroy(self);
    }
    fn attach(host: *Host) !void {
        const a = host.window.allocator;
        const self = try a.create(Accessibility);
        errdefer a.destroy(self);
        var callbacks = host.window.a11y.callbacks(.{ .context = self, .call = wake }) orelse {
            a.destroy(self);
            return;
        };
        errdefer callbacks.deinit();
        self.* = .{ .a = a, .callbacks = callbacks, .waker = try host.native.frameWaker() };
        host.native.a11yInit(.{ .context = self, .queue = &self.callbacks, .activation = activate, .deactivation = deactivate, .action = request, .destroy = release });
    }
};

pub const Host = struct {
    rt: *gp.Runtime,
    id: t.WindowId,
    options: t.WindowOptions,
    window: *Window,
    root: ?Window.Views.AnyView = null,
    native: p.PlatformWindow,
    input_backend: ime.Backend,
    editor: ime.Bridge,
    observers: @import("../window/observers.zig").Observers = .{},
    entity_observers: @import("../app/context_hooks.zig").WindowObservers = .{},
    last_display: ?t.DisplayId = null,
    last_visibility: t.WindowVisibility = .visible,
    last_appearance: t.WindowAppearance = .light,
    key_timer: ?commands.TimeoutTask = null,
    press_timer: ?commands.TimeoutTask = null,
    drawn_generation: u64 = 0,
    keyboard_scheduled: bool = false,
    link: *Link,
    waker: ?p.FrameWaker,
    pacer: sprites.FramePacer = .{},
    busy: bool = true,
    check_focus_on_leave: bool = false,
    closing: bool = false,
    rendering: bool = false,
    servicing_frame: bool = false,
    scheduled: bool = false,
    pending_resize: ?struct { size: p.Size, scale: f32 } = null,

    pub fn create(rt: *gp.Runtime, id: t.WindowId, options: t.WindowOptions, params: t.WindowParams) !*Host {
        const cx = rt.appContext();
        const a = cx.allocator;
        const self = try a.create(Host);
        errdefer a.destroy(self);
        var native = try rt.platform.openWindow(id, params);
        errdefer native.deinit();
        try tabs.opened(cx, id, native);
        errdefer tabs.closed(cx, id);
        native.setBackgroundAppearance(options.window_background);
        if (options.window_decorations) |decorations| native.requestDecorations(decorations);
        const w = try Window.create(cx, &rt.text_system, .{
            .viewport = native.contentSize(),
            .text_rendering_mode = cx.textRenderingMode(),
            .accessibility = .{ .force_disabled = rt.accessibility_force_disabled },
            .scale_factor = native.scaleFactor(),
            .measurement_cache = options.measurement_cache,
            .sprite_atlas = native.spriteAtlas(),
            .subpixel_supported = native.isSubpixelRenderingSupported(),
            .background_appearance = options.window_background,
        });
        errdefer w.destroy();
        const link = try a.create(Link);
        errdefer a.destroy(link);
        link.* = .{ .a = a, .owner = self };
        const waker = try native.frameWaker();
        self.* = .{
            .rt = rt,
            .id = id,
            .options = options.clone(),
            .native = native,
            .input_backend = .{ .native = native },
            .editor = .init(w, cx, &self.input_backend),
            .waker = waker,
            .window = w,
            .link = link,
        };
        w.host = self;
        self.last_display = w.displayId();
        self.last_visibility = native.visibility();
        self.last_appearance = native.appearance();
        if (profiler.enabled) {
            w.window_profiler.window_id = @backingInt(id);
            w.recordVisibility(self.last_visibility) catch |err| cx.recordEffectError(err);
        }
        commands.connect(w);
        @import("../window/public/host.zig").connect(w);
        w.keyboard.cursor_hide_mode = cx.cursorHideMode();
        self.editor.connect(&w.keyboard);
        w.pointer.boundsChanged(w.viewportSize(), native.mousePosition());
        w.pointer.setHovered(native.isHovered());
        self.active(native.isActive());
        return self;
    }

    pub fn attach(self: *Host) !void {
        const native = self.native;
        const link = self.link;
        try Accessibility.attach(self);
        try tabs.attach(self.window.app, self.id, native);
        native.onRequestFrame(link.bind(p.FrameCallback, requested, {}));
        native.onInput(link.bind(p.InputCallback, input, .{}));
        native.onResize(link.bind(p.ResizeCallback, resized, {}));
        native.onActiveStatusChange(link.bind(p.BoolCallback, active, {}));
        native.onHoverStatusChange(link.bind(p.BoolCallback, hover, {}));
        native.onVisibilityChange(link.bind(p.VisibilityCallback, visibility, {}));
        native.onMoved(link.bind(p.VoidCallback, moved, {}));
        native.onDisplayChanged(link.bind(p.VoidCallback, moved, {}));
        native.onAppearanceChanged(link.bind(p.VoidCallback, appearance, {}));
        native.onInsetsChanged(link.bind(p.InsetsCallback, insets, {}));
        native.onButtonLayoutChanged(link.bind(p.VoidCallback, buttonLayout, {}));
        native.onVisualViewportChanged(link.bind(p.VoidCallback, refresh, {}));
        native.onHitTestWindowControl(link.bind(p.ControlCallback, control, null));
        native.onHitTestNativeView(link.bind(p.HitTestNativeViewCallback, nativeHit, null));
        native.onNativeViewFocused(link.bind(p.NativeViewCallback, nativeFocused, {}));
        native.onKeyDownBeforeNativeView(link.bind(p.NativeKeyCallback, beforeNativeKey, false));
        native.onClose(link.bind(p.VoidCallback, close, {}));
    }

    pub fn destroy(self: *Host) void {
        const a = self.window.allocator;
        self.link.owner = null;
        tabs.closed(self.window.app, self.id);
        Link.release(self.link);
        if (self.waker) |*waker| waker.deinit();
        if (self.key_timer) |*task| task.deinit();
        if (self.press_timer) |*task| task.deinit();
        self.entity_observers.deinit();
        self.observers.deinit();
        self.window.host = null;
        self.window.destroy();
        if (self.root) |*root| root.deinit();
        self.native.deinit();
        self.options.deinit();
        a.destroy(self);
    }

    pub fn handle(self: *const Host) gp.AnyWindowHandle {
        return .{ .id = self.id, .root_type = self.root.?.entityType() };
    }
    pub fn close(self: *Host) void {
        self.closing = true;
        if (!self.busy) self.rt.unregister(self);
    }
    pub fn leave(self: *Host) void {
        // A nested effect flush must not re-enter a leased window. Keep
        // this lease during blur so a synchronous close defers destruction.
        const check_focus = self.check_focus_on_leave;
        const cx = self.window.app;
        self.check_focus_on_leave = false;
        if (check_focus) cx.startUpdate();
        defer if (check_focus) cx.finishUpdate();
        if (check_focus and !self.closing and !self.rt.shutting_down) {
            if (self.window.focusedId()) |id| {
                if (cx.focus_registry.isRetired(id)) self.window.blur();
            }
        }
        self.busy = false;
        if (self.closing) self.rt.unregister(self);
    }

    fn input(self: *Host, event: *const Input) p.DispatchEventResult {
        return self.window.dispatchEvent(event) catch |err| {
            self.window.app.recordEffectError(err);
            return .{};
        };
    }
    fn nativeHit(self: *Host, point: p.Point) ?p.NativeViewId {
        return self.window.hitTestNativeView(point);
    }
    fn nativeFocused(self: *Host, id: p.NativeViewId) void {
        self.window.focusNativeView(id);
    }
    fn beforeNativeKey(self: *Host, event: @import("../interactive.zig").KeyDownEvent) bool {
        return self.window.dispatchKeyDownBeforeNativeView(event) catch |err| {
            self.window.app.recordEffectError(err);
            return false;
        };
    }
    fn active(self: *Host, value: bool) void {
        self.window.pointer.active = value;
        if (self.root != null) tabs.activated(self.window.app, self.native, value);
        defer if (self.root != null) tabs.activityChanged(self.window.app, self.id);
        self.window.keyboard.setActive(value, self.native.modifiers(), self.native.capslock());
        if (self.root != null) {
            self.entity_observers.send(.activation);
            if (!self.closing) self.resized(self.native.contentSize(), self.native.scaleFactor());
        }
    }
    fn refresh(self: *Host) void {
        self.window.refresh();
    }
    fn hover(self: *Host, value: bool) void {
        self.window.pointer.setHovered(value);
        self.window.pointer.resetCursorStyle();
    }
    pub fn installCloseVeto(self: *Host) void {
        self.native.onShouldClose(self.link.bind(p.PredicateCallback, shouldClose, true));
    }
    fn shouldClose(self: *Host) bool {
        return self.observers.close.invoke(.{self.window}) orelse true;
    }
    fn insets(self: *Host, value: t.WindowInsets) void {
        self.refresh();
        self.observers.send(self.window, .{ .insets = value });
    }
    fn buttonLayout(self: *Host) void {
        self.refresh();
        self.observers.send(self.window, .button_layout);
        if (!self.closing) self.entity_observers.send(.button);
    }
    fn appearance(self: *Host) void {
        self.last_appearance = self.native.appearance();
        self.refresh();
        self.observers.send(self.window, .appearance);
        if (!self.closing) self.entity_observers.send(.appearance);
    }
    pub fn displayChanged(self: *Host) void {
        const already_busy = self.busy;
        self.busy = true;
        defer if (!already_busy) self.leave();
        self.refresh();
        self.observers.send(self.window, .display);
        if (!self.closing) self.entity_observers.send(.display);
    }
    fn moved(self: *Host) void {
        self.native.a11yUpdateWindowBounds();
        self.resized(self.native.contentSize(), self.native.scaleFactor());
        const current = self.window.displayId();
        if (self.last_display != current) {
            self.last_display = current;
            self.displayChanged();
        } else self.refresh();
    }
    fn visibility(self: *Host, value: t.WindowVisibility) void {
        if (self.last_visibility == value) return;
        self.last_visibility = value;
        if (profiler.enabled) self.window.recordVisibility(value) catch |err| self.window.app.recordEffectError(err);
        self.observers.send(self.window, .{ .visibility = value });
        if (!self.closing) self.entity_observers.send(.{ .visibility = value });
        if (value.isVisible()) {
            self.refresh();
            self.scheduleFrame();
        }
    }
    /// Re-read both native values in the same order as a resize event.
    /// The caller holds a window update lease across observer callbacks.
    pub fn boundsChanged(self: *Host) void {
        self.resized(self.native.contentSize(), self.native.scaleFactor());
    }
    fn resized(self: *Host, size: p.Size, scale: f32) void {
        if (self.window.phase != .idle) {
            self.pending_resize = .{ .size = size, .scale = scale };
            self.refresh();
            return;
        }
        // An idle update supersedes a queued notification from inside a
        // previous draw. Even an unchanged size may reflect a new origin.
        self.pending_resize = null;
        const unchanged = self.window.scaleFactor() == scale and std.meta.eql(self.window.viewportSize(), size);
        self.window.resize(size, scale) catch |err| {
            self.window.app.recordEffectError(err);
            return;
        };
        self.window.pointer.boundsChanged(size, self.native.mousePosition());
        if (unchanged) self.window.refresh();
        self.native.a11yUpdateWindowBounds();
        self.entity_observers.send(.bounds);
    }
    fn control(self: *Host, position: p.Point) ?p.WindowControlArea {
        return self.window.pointer.hitTestWindowControl(position) catch |err| {
            self.window.app.recordEffectError(err);
            return null;
        };
    }
    fn axRefresh(raw: *anyopaque, _: *anyopaque) void {
        const w: *Window = @ptrCast(@alignCast(raw));
        w.refresh();
    }
    fn axEvent(raw: *anyopaque, event: Input, _: *anyopaque) void {
        const w: *Window = @ptrCast(@alignCast(raw));
        _ = w.dispatchEvent(&event) catch |err| w.app.recordEffectError(err);
    }
    fn requested(self: *Host, request: t.RequestFrameOptions) void {
        if (!profiler.enabled) return self.processRequest(request);
        var turn = profiler.journal.foregroundTurn();
        defer turn.deinit();
        const w = self.window;
        const nested = self.drawInProgress();
        profile.signal(w, request, nested);
        if (nested) return self.processRequest(request);
        var measurement: profile.Request = .{ .signal_at = request.signal_at };
        const previous = w.profile_request;
        w.profile_request = &measurement;
        defer w.profile_request = previous;
        const options = measurement.forHost(self, request);
        self.processRequest(options);
        if (!self.closing) measurement.complete(self, options);
    }

    fn processRequest(self: *Host, request: t.RequestFrameOptions) void {
        self.scheduled = false;
        if (self.drawInProgress()) {
            self.pacer.deferred_force_render = self.pacer.deferred_force_render or request.force_render;
            self.pacer.needs_present = self.pacer.needs_present or request.require_presentation;
            self.wakePlatform();
            return;
        }
        const serving = self.servicing_frame;
        self.servicing_frame = true;
        defer self.servicing_frame = serving;
        const w = self.window;
        _ = w.a11y.drainCallbacks(.{
            .window = w,
            .app = w.app,
            .window_focus = &w.focus_state,
            .dispatch_event = axEvent,
            .refresh = axRefresh,
        });
        if (self.pending_resize) |size| {
            self.pending_resize = null;
            self.resized(size.size, size.scale);
        }
        if (self.closing) return;
        _ = self.pacer.onRequestFrame(&w.sprite_painter, request, self) catch |err| w.app.recordEffectError(err);
    }

    /// A completed scene outside frame dispatch still needs presentation.
    pub fn sceneReady(self: *Host) void {
        self.pacer.needs_present = true;
        if (!self.servicing_frame) self.wakePlatform();
    }

    pub fn scheduleFrame(self: *Host) void {
        if (self.scheduled or self.closing) return;
        self.scheduled = true;
        self.native.scheduleFrame() catch |err| {
            self.scheduled = false;
            self.window.app.recordEffectError(err);
        };
    }
    pub fn wakePlatform(self: *Host) void {
        // A next-frame callback can close the window. The pacer may still
        // ask for a wake while unwinding that last frame.
        if (self.closing) return;
        if (self.waker) |wake| {
            wake.invoke(.{}) catch |err| self.window.app.recordEffectError(err);
        } else self.scheduleFrame();
    }
    pub fn drawInProgress(self: *const Host) bool {
        return self.rendering or self.window.phase != .idle;
    }
    pub fn now(self: *const Host) std.Io.Timestamp {
        return self.rt.foreground.inner.now();
    }
    pub fn syncedAnimationEpoch(self: *const Host) std.Io.Timestamp {
        return self.rt.epoch;
    }
    pub fn windowOptions(self: *const Host) *const t.WindowOptions {
        return &self.options;
    }
    pub fn isDirty(self: *const Host) bool {
        return self.window.dirty;
    }
    pub fn hasNextFrameCallbacks(self: *const Host) bool {
        return self.window.next_frame.items.len > 0;
    }
    pub fn frameDemand(self: *const Host, at: std.Io.Timestamp) sprites.FrameDemand {
        return .{
            .dirty = self.isDirty(),
            .active = self.window.isWindowActive(),
            .high_rate_input = self.window.pointer.input_rate.isHighRate(at),
            .has_next_frame_callbacks = self.hasNextFrameCallbacks(),
            .thermal_state = self.rt.platform.thermalState(),
            .power_mode = self.window.app.powerMode(),
        };
    }
    pub fn runNextFrameCallbacks(self: *Host) !void {
        // Momentum is registered as one of these callbacks. Ticking it
        // separately here would also consume its successor in this frame.
        if (!self.closing) try self.window.runHostedCallbacks();
    }
    pub fn draw(self: *Host, force: bool) !void {
        if (self.closing) return;
        self.rendering = true;
        defer self.rendering = false;
        const w = self.window;
        self.input_backend.beginFrame(w);
        if (self.native.prepareFrame()) w.refreshing = true;
        w.sprite_options.subpixel_supported = self.native.isSubpixelRenderingSupported();
        if (force) w.refreshing = true;
        _ = try w.draw(try self.root.?.clone());
        self.input_backend.publish(&self.editor);
        if (w.tree_update) |update| {
            w.tree_update = null;
            self.native.a11yTreeUpdate(update);
        }
        self.drawn_generation = w.generation;
    }
    pub fn present(self: *Host) !t.DrawOutcome {
        if (self.closing) return .presented;
        const w = self.window;
        if (!profiler.enabled) return self.native.draw(w.scene());
        var turn = profiler.journal.foregroundTurn();
        defer turn.deinit();
        const started = w.window_profiler.now();
        const outcome = self.native.draw(w.scene());
        if (w.profile_request) |request| request.outcome = outcome;
        w.recordPresentation(started, outcome) catch |err| w.app.recordEffectError(err);
        return outcome;
    }
};
