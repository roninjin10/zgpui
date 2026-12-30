//! Test window simulation. Event injection and scheduled frame delivery run
//! synchronously. Programmatic geometry and activation changes report later
//! on the originating platform's foreground executor.
const std = @import("std");
const Allocator = std.mem.Allocator;
const String = []const u8;
const sim = @import("../test_platform.zig");
const p = @import("../platform.zig");
const t = p.types;
const keys = @import("../keystroke.zig");
const ime = @import("../input.zig");
const input = @import("../interactive.zig");
const scheduler = @import("../scheduler.zig");
const atlas = @import("../atlas.zig");
const Attachment = @import("../native_view.zig").Attachment;
const drop = @import("../platform/binding.zig").drop;
const Entry = input.FileDragPaths.Entry;
const Stroke = keys.KeybindingKeystroke;

pub const Preview = struct {
    path: String,
    dismiss_keystrokes: []Stroke,
    fn init(a: Allocator, path: String, strokes: []const Stroke) !Preview {
        const file = try a.dupe(u8, path);
        errdefer a.free(file);
        const owned = try a.alloc(Stroke, strokes.len);
        errdefer a.free(owned);
        var count: usize = 0;
        errdefer for (owned[0..count]) |*stroke| stroke.deinit(a);
        for (owned, strokes) |*target, source| {
            target.* = try source.clone(a);
            count += 1;
        }
        return .{ .path = file, .dismiss_keystrokes = owned };
    }
    fn deinit(self: *Preview, a: Allocator) void {
        a.free(self.path);
        for (self.dismiss_keystrokes) |*stroke| stroke.deinit(a);
        a.free(self.dismiss_keystrokes);
    }
};

const Callbacks = struct {
    frame: p.Slot(p.FrameCallback) = .{},
    input: p.Slot(p.InputCallback) = .{},
    active: p.Slot(p.BoolCallback) = .{},
    visibility: p.Slot(p.VisibilityCallback) = .{},
    hover: p.Slot(p.BoolCallback) = .{},
    resize: p.Slot(p.ResizeCallback) = .{},
    moved: p.Slot(p.VoidCallback) = .{},
    display: p.Slot(p.VoidCallback) = .{},
    should_close: p.Slot(p.PredicateCallback) = .{},
    close: p.Slot(p.VoidCallback) = .{},
    appearance: p.Slot(p.VoidCallback) = .{},
    viewport: p.Slot(p.VoidCallback) = .{},
    insets: p.Slot(p.InsetsCallback) = .{},
    control: p.Slot(p.ControlCallback) = .{},
    hit: p.Slot(p.HitTestNativeViewCallback) = .{},
    focus: p.Slot(p.NativeViewCallback) = .{},
    key: p.Slot(p.NativeKeyCallback) = .{},
    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
};

pub fn TestWindowFor(comptime Handler: type) type {
    return struct {
        const Self = @This();
        const Platform = sim.TestPlatformFor(Handler);
        state: *State,
        registered: bool = false,

        /// TestWindow clones share state. Only the original handle inside
        /// the owning PlatformWindow is responsible for unregistering its ID.
        pub const State = struct {
            allocator: Allocator,
            refs: usize = 1,
            weak: usize = 1,
            owner: *Platform.State,
            id: t.WindowId,
            screen: p.PlatformDisplay,
            frame: p.Bounds,
            maximized: bool,
            fullscreen: bool,
            active: bool = false,
            hovered: bool = false,
            visible: t.WindowVisibility = .visible,
            viewport: ?p.Bounds = null,
            scale: f32 = 2,
            appearance: t.WindowAppearance = .light,
            decorations: t.Decorations = .server,
            insets: t.WindowInsets = .{},
            title: ?String,
            edited: bool = false,
            document: ?String = null,
            preview: ?Preview = null,
            callbacks: Callbacks = .{},
            a11y: ?p.A11yCallbacks = null,
            renderer: ?p.PlatformHeadlessRenderer,
            fallback: ?atlas.HeadlessAtlas,
            next_draw: ?t.DrawOutcome = null,
            draws: usize = 0,
            scheduled: bool = false,
            wakes: usize = 0,
            handler: ?Handler = null,
            configurations: std.ArrayList(ime.TextInputConfiguration) = .empty,
            changes: std.ArrayList(ime.TextInputStateChange) = .empty,
            keyboard_requests: usize = 0,
            keyboard_dismissals: usize = 0,
            attached: usize = 0,
            focused: ?p.NativeViewId = null,
            position: p.Point = .{},
            modifiers: keys.Modifiers = .{},
            capslock: keys.Capslock = .{},
            minimizes: usize = 0,
            moves: usize = 0,
            menu: ?p.Point = null,
            external: std.ArrayList(Entry) = .empty,
            drag_result: bool = false,
            failure: ?anyerror = null,
            render_error: ?anyerror = null,

            pub fn upgrade(self: *State) ?Self {
                if (self.refs == 0) return null;
                self.refs += 1;
                return .{ .state = self };
            }
            fn retainWeak(self: *State) *State {
                self.weak += 1;
                return self;
            }
            fn releaseWeak(self: *State) void {
                self.weak -= 1;
                if (self.weak == 0) self.allocator.destroy(self);
            }
            fn release(self: *State) void {
                self.refs -= 1;
                if (self.refs != 0) return;
                const a = self.allocator;
                self.owner.releaseWeak();
                self.screen.deinit();
                self.callbacks.deinit();
                if (self.a11y) |*cb| cb.deinit();
                if (self.title) |text| a.free(text);
                if (self.document) |text| a.free(text);
                if (self.preview) |*item| item.deinit(a);
                if (self.renderer) |*value| value.deinit();
                if (self.fallback) |*value| value.deinit();
                if (self.handler) |*value| drop(a, value);
                self.configurations.deinit(a);
                self.changes.deinit(a);
                for (self.external.items) |entry| a.free(entry.path);
                self.external.deinit(a);
                self.releaseWeak();
            }
            fn record(self: *State, err: anyerror) void {
                if (self.failure == null) self.failure = err;
                if (self.owner.upgrade()) |value| {
                    var platform = value;
                    defer platform.deinit();
                    platform.recordError(err);
                }
            }
            fn wake(raw: ?*anyopaque, _: p.FrameWaker.Args) !void {
                const self: *State = @ptrCast(@alignCast(raw.?));
                self.scheduled = true;
                self.wakes += 1;
            }
            fn dropWake(raw: ?*anyopaque) void {
                const self: *State = @ptrCast(@alignCast(raw.?));
                self.releaseWeak();
            }
            fn detach(raw: *anyopaque) void {
                const self: *State = @ptrCast(@alignCast(raw));
                self.attached -= 1;
                self.releaseWeak();
            }
        };

        pub fn init(platform: Platform, handle: t.WindowId, params: t.WindowParams, screen: p.PlatformDisplay, renderer: ?p.PlatformHeadlessRenderer) !Self {
            const a = platform.state.allocator;
            const state = try a.create(State);
            errdefer a.destroy(state);
            const name = if (params.titlebar) |bar| if (bar.title) |label| try a.dupe(u8, label.asStr()) else null else null;
            errdefer if (name) |text| a.free(text);
            const fallback = if (renderer == null) try atlas.HeadlessAtlas.init(a) else null;
            state.* = .{ .allocator = a, .owner = platform.state.retainWeak(), .id = handle, .screen = screen, .appearance = platform.windowAppearance(), .frame = params.window_bounds.getBounds(), .maximized = params.window_bounds == .maximized, .fullscreen = params.window_bounds == .fullscreen, .title = name, .renderer = renderer, .fallback = fallback };
            return .{ .state = state, .registered = true };
        }
        pub fn clone(self: Self) Self {
            return self.state.upgrade().?;
        }
        pub fn deinit(self: *Self) void {
            if (self.registered) {
                if (self.state.owner.upgrade()) |owner| {
                    var platform = owner;
                    defer platform.deinit();
                    platform.removeWindow(self.state.id, self.state);
                }
            }
            self.state.release();
            self.* = undefined;
        }
        /// Bind a concrete GPUI Window at a stable address. A binding owns
        /// the input and resize registrations. Release it before destroying
        /// the concrete window or installing replacement registrations.
        pub fn bindWindow(self: Self, target: anytype) !*Binding(@TypeOf(target.*)) {
            const Bound = Binding(@TypeOf(target.*));
            const value = try self.state.allocator.create(Bound);
            errdefer self.state.allocator.destroy(value);
            try target.resize(self.contentSize(), self.scaleFactor());
            value.* = .{ .handle = self.clone(), .target = target };
            self.onInput(.init(value, Bound.dispatch));
            self.onResize(.init(value, Bound.resizeWindow));
            return value;
        }

        pub fn Binding(comptime W: type) type {
            return struct {
                const Bound = @This();
                handle: Self,
                target: *W,

                pub fn deinit(self: *Bound) void {
                    const a = self.handle.state.allocator;
                    const callbacks = &self.handle.state.callbacks;
                    inline for (.{ "input", "resize" }) |name| {
                        const slot = &@field(callbacks, name);
                        if (slot.value == null or slot.value.?.context == @as(*anyopaque, self)) slot.deinit();
                    }
                    self.handle.deinit();
                    a.destroy(self);
                }
                fn dispatch(self: *Bound, event: *const input.PlatformInput) p.DispatchEventResult {
                    var owner = self.handle.clone();
                    defer owner.deinit();
                    return self.target.dispatchEvent(event) catch |err| {
                        owner.state.record(err);
                        return .{};
                    };
                }
                fn resizeWindow(self: *Bound, size: p.Size, scale: f32) void {
                    self.target.resize(size, scale) catch |err| self.handle.state.record(err);
                }

                /// Paint with GPUI's layout engine, then submit the resulting
                /// scene to the simulated window's renderer, if configured.
                pub fn draw(self: *Bound, root: anytype) !t.DrawOutcome {
                    var owner = self.handle.clone();
                    defer owner.deinit();
                    return owner.draw(try self.target.draw(root));
                }
            };
        }

        pub fn check(self: Self) !void {
            if (self.state.failure) |err| return err;
        }
        pub fn id(self: Self) t.WindowId {
            return self.state.id;
        }
        pub fn bounds(self: Self) p.Bounds {
            return self.state.frame;
        }
        pub fn windowBounds(self: Self) t.WindowBounds {
            return if (self.isFullscreen()) .{ .fullscreen = self.bounds() } else if (self.isMaximized()) .{ .maximized = self.bounds() } else .{ .windowed = self.bounds() };
        }
        pub fn contentSize(self: Self) p.Size {
            return self.bounds().size;
        }
        pub fn isFullscreen(self: Self) bool {
            return self.state.fullscreen;
        }
        pub fn isMaximized(self: Self) bool {
            return self.state.maximized and !self.isFullscreen();
        }
        pub fn isActive(self: Self) bool {
            return self.state.active;
        }
        pub fn isHovered(self: Self) bool {
            return self.state.hovered;
        }
        pub fn visibility(self: Self) t.WindowVisibility {
            return self.state.visible;
        }
        pub fn scaleFactor(self: Self) f32 {
            return self.state.scale;
        }
        pub fn insets(self: Self) t.WindowInsets {
            return self.state.insets;
        }
        pub fn visualViewportBounds(self: Self) p.Bounds {
            return self.state.viewport orelse .init(.{}, self.contentSize());
        }
        pub fn display(self: Self) ?p.PlatformDisplay {
            return self.state.screen;
        }
        pub fn appearance(self: Self) t.WindowAppearance {
            return self.state.appearance;
        }
        pub fn windowDecorations(self: Self) t.Decorations {
            return self.state.decorations;
        }
        pub fn backgroundAppearance(_: Self) t.WindowBackgroundAppearance {
            return .@"opaque";
        }
        pub fn setBackgroundAppearance(_: Self, _: t.WindowBackgroundAppearance) void {}
        pub fn isSubpixelRenderingSupported(_: Self) bool {
            return false;
        }
        pub fn gpuSpecs(_: Self) ?p.GpuSpecs {
            return null;
        }
        pub fn mapWindow(_: Self) !void {}
        pub fn mousePosition(self: Self) p.Point {
            return self.state.position;
        }
        pub fn modifiers(self: Self) keys.Modifiers {
            return self.state.modifiers;
        }
        pub fn capslock(self: Self) keys.Capslock {
            return self.state.capslock;
        }
        pub fn title(self: Self) ?String {
            return self.state.title;
        }
        pub fn getTitle(self: Self) String {
            return self.title() orelse "";
        }
        pub fn setTitle(self: Self, name: String) !void {
            const value = try self.state.allocator.dupe(u8, name);
            if (self.state.title) |old| self.state.allocator.free(old);
            self.state.title = value;
        }
        pub fn setEdited(self: Self, value: bool) void {
            self.state.edited = value;
        }
        pub fn isEdited(self: Self) bool {
            return self.state.edited;
        }
        pub fn documentPath(self: Self) ?String {
            return self.state.document;
        }
        pub fn setDocumentPath(self: Self, path: ?String) void {
            const a = self.state.allocator;
            const value = if (path) |text| a.dupe(u8, text) catch |err| {
                self.state.record(err);
                return;
            } else null;
            if (self.state.document) |old| a.free(old);
            self.state.document = value;
        }
        pub fn canPreviewFiles(_: Self) bool {
            return true;
        }
        pub fn previewedFile(self: Self) ?Preview {
            return self.state.preview;
        }
        pub fn previewFile(self: Self, path: String, strokes: []const Stroke) void {
            const a = self.state.allocator;
            const next = Preview.init(a, path, strokes) catch |err| {
                self.state.record(err);
                return;
            };
            if (self.state.preview) |*item| item.deinit(a);
            self.state.preview = next;
        }

        pub fn onRequestFrame(self: Self, cb: p.FrameCallback) void {
            self.state.callbacks.frame.replace(cb);
        }
        pub fn onInput(self: Self, cb: p.InputCallback) void {
            self.state.callbacks.input.replace(cb);
        }
        pub fn onActiveStatusChange(self: Self, cb: p.BoolCallback) void {
            self.state.callbacks.active.replace(cb);
        }
        pub fn onVisibilityChange(self: Self, cb: p.VisibilityCallback) void {
            self.state.callbacks.visibility.replace(cb);
        }
        pub fn onHoverStatusChange(self: Self, cb: p.BoolCallback) void {
            self.state.callbacks.hover.replace(cb);
        }
        pub fn onResize(self: Self, cb: p.ResizeCallback) void {
            self.state.callbacks.resize.replace(cb);
        }
        pub fn onMoved(self: Self, cb: p.VoidCallback) void {
            self.state.callbacks.moved.replace(cb);
        }
        pub fn onDisplayChanged(self: Self, cb: p.VoidCallback) void {
            self.state.callbacks.display.replace(cb);
        }
        pub fn onShouldClose(self: Self, cb: p.PredicateCallback) void {
            self.state.callbacks.should_close.replace(cb);
        }
        pub fn onClose(self: Self, cb: p.VoidCallback) void {
            self.state.callbacks.close.replace(cb);
        }
        pub fn onAppearanceChanged(self: Self, cb: p.VoidCallback) void {
            self.state.callbacks.appearance.replace(cb);
        }
        pub fn onVisualViewportChanged(self: Self, cb: p.VoidCallback) void {
            self.state.callbacks.viewport.replace(cb);
        }
        pub fn onInsetsChanged(self: Self, cb: p.InsetsCallback) void {
            self.state.callbacks.insets.replace(cb);
        }
        pub fn onHitTestWindowControl(self: Self, cb: p.ControlCallback) void {
            self.state.callbacks.control.replace(cb);
        }
        pub fn onHitTestNativeView(self: Self, cb: p.HitTestNativeViewCallback) void {
            self.state.callbacks.hit.replace(cb);
        }
        pub fn onNativeViewFocused(self: Self, cb: p.NativeViewCallback) void {
            self.state.callbacks.focus.replace(cb);
        }
        pub fn onKeyDownBeforeNativeView(self: Self, cb: p.NativeKeyCallback) void {
            self.state.callbacks.key.replace(cb);
        }

        const Change = struct {
            pub const Output = void;
            weak: *State,
            bounds: ?p.Bounds = null,
            resize_to: ?p.Size = null,
            display_id: ?t.DisplayId = null,
            size: bool = false,

            hold: bool = false,
            pub fn poll(self: *Change, _: scheduler.Waker) scheduler.Poll(void) {
                var target = self.weak.upgrade() orelse return .{ .ready = {} };
                defer target.deinit();
                if (self.resize_to) |size| {
                    target.changeBounds(.init(target.bounds().origin, size), null);
                } else if (self.bounds) |frame| {
                    if (target.isFullscreen() or target.isMaximized()) return .{ .ready = {} };
                    if (self.display_id) |screen_id| {
                        var owner = target.state.owner.upgrade() orelse return .{ .ready = {} };
                        defer owner.deinit();
                        target.changeBounds(frame, owner.findDisplay(screen_id) orelse return .{ .ready = {} });
                    } else target.changeBounds(frame, null);
                }
                if (self.size) {
                    target.simulateResize(target.contentSize());
                }
                return .{ .ready = {} };
            }
            pub fn deinit(self: *Change) void {
                if (self.hold) self.weak.release() else self.weak.releaseWeak();
            }
        };
        fn report(self: Self, change: Change) !void {
            var owner = self.state.owner.upgrade() orelse return;
            defer owner.deinit();
            if (change.hold) self.state.refs += 1 else self.state.weak += 1;
            var update = change;
            errdefer update.deinit();
            var task = try owner.state.foreground.spawn(update);
            task.detach();
        }
        fn changeBounds(self: Self, frame: p.Bounds, selected: ?p.PlatformDisplay) void {
            const prev = self.bounds();
            const screen_changed = if (selected) |screen| self.state.screen.id() != screen.id() else false;
            const size_changed = !frame.size.eql(prev.size);
            const moved = !frame.origin.eql(prev.origin);
            self.state.frame = frame;
            if (selected) |screen| {
                const next = screen.clone();
                self.state.screen.deinit();
                self.state.screen = next;
            }
            const cb = &self.state.callbacks;
            if (screen_changed) _ = cb.display.invoke(.{});
            if (size_changed) {
                _ = cb.resize.invoke(.{ frame.size, self.scaleFactor() });
            } else if (moved) _ = cb.moved.invoke(.{});
        }
        pub fn resize(self: Self, size: p.Size) !void {
            try self.report(.{ .weak = self.state, .resize_to = size });
        }
        pub fn setBounds(self: Self, frame: p.Bounds, display_id: ?t.DisplayId) !void {
            try self.report(.{ .weak = self.state, .bounds = frame, .display_id = display_id });
        }
        pub fn zoom(self: Self) !void {
            if (self.isFullscreen()) return;
            try self.report(.{ .weak = self.state, .size = true, .hold = true });
            self.state.maximized = !self.state.maximized;
        }
        pub fn toggleFullscreen(self: Self) !void {
            try self.report(.{ .weak = self.state, .size = true, .hold = true });
            self.state.fullscreen = !self.state.fullscreen;
        }
        pub fn activate(self: Self) void {
            var owner = self.state.owner.upgrade() orelse return;
            defer owner.deinit();
            var current = owner.window(self.id()) orelse return;
            defer current.deinit();
            owner.setActiveWindow(self.id()) catch |err| self.state.record(err);
        }
        pub fn prompt(self: Self, _: t.PromptLevel, msg: String, detail: ?String, answers: []const t.PromptButton) ?p.PromptTask {
            var owner = self.state.owner.upgrade() orelse return null;
            defer owner.deinit();
            return owner.prompt(msg, detail, answers) catch |err| {
                self.state.record(err);
                return null;
            };
        }

        pub fn simulateResize(self: Self, size: p.Size) void {
            self.state.frame.size = size;
            _ = self.state.callbacks.resize.invoke(.{ size, self.scaleFactor() });
        }
        pub fn simulateScaleFactorChange(self: Self, scale: f32) void {
            self.state.scale = scale;
            self.simulateResize(self.contentSize());
        }
        pub fn simulateActiveStatusChange(self: Self, active: bool) void {
            self.state.active = active;
            _ = self.state.callbacks.active.invoke(.{active});
        }
        pub fn simulateVisibilityChange(self: Self, value: t.WindowVisibility) void {
            self.state.visible = value;
            _ = self.state.callbacks.visibility.invoke(.{value});
        }
        pub fn simulateMoveToDisplay(self: Self, display_id: t.DisplayId) !void {
            const next = try p.PlatformDisplay.initOwned(self.state.allocator, sim.TestDisplay.withId(display_id));
            self.state.screen.deinit();
            self.state.screen = next;
            _ = self.state.callbacks.display.invoke(.{});
        }
        pub fn simulateVisualViewportChange(self: Self, rect: p.Bounds) void {
            self.state.viewport = rect;
            _ = self.state.callbacks.viewport.invoke(.{});
        }
        pub fn simulateInsetsChange(self: Self, value: t.WindowInsets) void {
            self.state.insets = value;
            _ = self.state.callbacks.insets.invoke(.{value});
        }
        pub fn simulateDecorationsChange(self: Self, value: t.Decorations) void {
            self.state.decorations = value;
            _ = self.state.callbacks.appearance.invoke(.{});
        }
        pub fn simulateAppearanceChange(self: Self, value: t.WindowAppearance) void {
            if (self.state.appearance == value) return;
            self.state.appearance = value;
            _ = self.state.callbacks.appearance.invoke(.{});
        }
        pub fn simulateShouldClose(self: Self) bool {
            return self.state.callbacks.should_close.invoke(.{}) orelse false;
        }
        pub fn simulateClose(self: Self) void {
            _ = self.state.callbacks.close.invokeOnce(.{});
        }
        pub fn minimize(self: Self) void {
            self.state.minimizes += 1;
        }
        pub fn minimizeCount(self: Self) usize {
            return self.state.minimizes;
        }
        pub fn startWindowMove(self: Self) void {
            self.state.moves += 1;
        }
        pub fn windowMoveCount(self: Self) usize {
            return self.state.moves;
        }
        pub fn showWindowMenu(self: Self, point: p.Point) void {
            self.state.menu = point;
        }
        pub fn windowMenuPosition(self: Self) ?p.Point {
            return self.state.menu;
        }
        pub fn simulateWindowControlHitTest(self: Self, point: p.Point) ?p.WindowControlArea {
            return self.state.callbacks.control.invoke(.{point}) orelse null;
        }

        pub fn scheduleFrame(self: Self) void {
            self.state.scheduled = true;
        }
        pub fn frameScheduled(self: Self) bool {
            return self.state.scheduled;
        }
        pub fn frameWakeCount(self: Self) usize {
            return self.state.wakes;
        }
        pub fn frameWaker(self: Self) ?p.FrameWaker {
            return .{ .context = self.state.retainWeak(), .call = State.wake, .release = State.dropWake };
        }
        pub fn simulateFrameRequest(self: Self, options: t.RequestFrameOptions) bool {
            const slot = &self.state.callbacks.frame;
            if (slot.value == null) return false;
            self.state.scheduled = false;
            return slot.invoke(.{options}) != null;
        }
        pub fn forceFrame(self: Self) void {
            _ = self.simulateFrameRequest(.{ .force_render = true, .require_presentation = true });
        }
        pub fn simulateScheduledFrame(self: Self) bool {
            return self.frameScheduled() and self.simulateFrameRequest(.{ .bypass_inactive_throttling = true });
        }
        pub fn setNextDrawOutcome(self: Self, outcome: t.DrawOutcome) void {
            self.state.next_draw = outcome;
        }
        pub fn drawCount(self: Self) usize {
            return self.state.draws;
        }
        pub fn draw(self: Self, scene: *const p.Scene) t.DrawOutcome {
            self.state.draws += 1;
            const next = self.state.next_draw;
            self.state.next_draw = null;
            if (next) |value| if (value != .presented) return value;
            self.scheduleFrame();
            if (self.state.renderer) |renderer| {
                renderer.renderScene(scene, self.contentSize().toDevicePixels(self.scaleFactor())) catch |err| {
                    self.state.render_error = err;
                    std.log.warn("test renderer skipped frame ({s})", .{@errorName(err)});
                };
            }
            return .presented;
        }
        pub fn spriteAtlas(self: Self) p.PlatformAtlas {
            if (self.state.renderer) |renderer| return renderer.spriteAtlas();
            return self.state.fallback.?.platform();
        }
        pub fn renderToImage(self: Self, scene: *const p.Scene) !p.BgraImage {
            const renderer = self.state.renderer orelse return error.NoHeadlessRenderer;
            return renderer.renderSceneToImage(scene, self.contentSize().toDevicePixels(self.scaleFactor()));
        }
        pub fn takeGpuStats(self: Self) !t.GpuStats {
            const renderer = self.state.renderer orelse return error.GpuStatsUnsupported;
            return renderer.takeGpuStats();
        }

        pub fn setInputHandler(self: Self, value: Handler) void {
            var old = self.state.handler;
            self.state.handler = value;
            if (old) |*item| drop(self.state.allocator, item);
        }
        pub fn takeInputHandler(self: Self) ?Handler {
            defer self.state.handler = null;
            return self.state.handler;
        }
        pub fn setTextInputConfiguration(self: Self, config: ime.TextInputConfiguration) void {
            self.state.configurations.append(self.state.allocator, config) catch |err| self.state.record(err);
        }
        pub fn textInputStateChanged(self: Self, change: ime.TextInputStateChange) void {
            self.state.changes.append(self.state.allocator, change) catch |err| self.state.record(err);
        }
        pub fn textInputConfigurations(self: Self) []const ime.TextInputConfiguration {
            return self.state.configurations.items;
        }
        pub fn textInputStateChanges(self: Self) []const ime.TextInputStateChange {
            return self.state.changes.items;
        }
        pub fn updateImePosition(_: Self, _: p.Bounds) void {}
        pub fn showSoftKeyboard(self: Self) void {
            self.state.keyboard_requests += 1;
        }
        pub fn hideSoftKeyboard(self: Self) void {
            self.state.keyboard_dismissals += 1;
        }
        pub fn virtualKeyboardRequests(self: Self) usize {
            return self.state.keyboard_requests;
        }
        pub fn virtualKeyboardDismissals(self: Self) usize {
            return self.state.keyboard_dismissals;
        }

        fn setHovered(self: Self, value: bool) void {
            if (value == self.state.hovered) return;
            self.state.hovered = value;
            _ = self.state.callbacks.hover.invoke(.{value});
        }
        pub fn simulateMouseEnter(self: Self, position: p.Point) void {
            self.state.position = position;
            self.setHovered(true);
        }
        pub fn simulateInput(self: Self, event: input.PlatformInput) bool {
            var held = self.clone();
            defer held.deinit();
            switch (event) {
                .mouse_move => {
                    self.setHovered(true);
                    if (self.state.owner.upgrade()) |value| {
                        var owner = value;
                        defer owner.deinit();
                        owner.restoreCursorVisibility();
                    }
                },
                .mouse_exited => self.setHovered(false),
                else => {},
            }
            switch (event) {
                inline .mouse_down, .mouse_up, .mouse_pressure, .mouse_move, .mouse_exited, .scroll, .pinch => |e| {
                    self.state.position = e.position;
                    self.state.modifiers = e.modifiers;
                },
                .file_drop => |e| switch (e) {
                    inline .entered, .pending, .submit => |info| self.state.position = info.position,
                    .exited, .ended => {},
                },
                .modifiers_changed => |e| {
                    self.state.modifiers = e.modifiers;
                    self.state.capslock = e.capslock;
                },
                .key_down, .key_up, .long_press, .touch_drag, .back_gesture, .touch => {},
            }
            const result = self.state.callbacks.input.invoke(.{&event}) orelse return false;
            return !result.propagate;
        }

        pub fn a11yInit(self: Self, cb: p.A11yCallbacks) void {
            var old = self.state.a11y;
            self.state.a11y = cb;
            if (old) |*item| item.deinit();
        }
        pub fn simulateAccessibilityActivation(self: Self) void {
            var held = self.clone();
            defer held.deinit();
            const cb = self.state.a11y orelse return;
            self.state.a11y = null;
            if (cb.activation(cb.context)) |update| p.discard(update);
            if (self.state.a11y == null) self.state.a11y = cb else p.discard(cb);
        }
        pub fn attachNativeView(self: Self, _: p.NativeViewId, _: *anyopaque) ?Attachment {
            self.state.attached += 1;
            return .{ .context = self.state.retainWeak(), .release = State.detach };
        }
        pub fn attachedNativeViewCount(self: Self) usize {
            return self.state.attached;
        }
        pub fn focusedNativeView(self: Self) ?p.NativeViewId {
            return self.state.focused;
        }
        pub fn setFocusedNativeView(self: Self, value: ?p.NativeViewId) void {
            self.state.focused = value;
        }
        pub fn hitTestNativeView(self: Self, position: p.Point) ?p.NativeViewId {
            return self.state.callbacks.hit.invoke(.{position}) orelse null;
        }
        pub fn simulateKeyDownBeforeNativeView(self: Self, event: input.KeyDownEvent) bool {
            return self.state.callbacks.key.invoke(.{event}) orelse false;
        }
        pub fn simulateNativeViewFocused(self: Self, view: p.NativeViewId) void {
            self.state.focused = view;
            _ = self.state.callbacks.focus.invoke(.{view});
        }

        pub fn canStartExternalDrag(_: Self) bool {
            return true;
        }
        pub fn setStartExternalDragResult(self: Self, value: bool) void {
            self.state.drag_result = value;
        }
        pub fn externalDragFiles(self: Self) []const Entry {
            return self.state.external.items;
        }
        pub fn startExternalDrag(self: Self, payload: *const input.ExternalDragPayload) bool {
            const a = self.state.allocator;
            self.state.external.ensureUnusedCapacity(a, payload.files.entries().len) catch |err| {
                self.state.record(err);
                return false;
            };
            // Transfer the cloned paths into the flattened history.
            const owned = payload.files.clone(a) catch |err| {
                self.state.record(err);
                return false;
            };
            self.state.external.appendSliceAssumeCapacity(owned.entries());
            a.free(owned.items);
            return self.state.drag_result;
        }
    };
}
