//! Window rendering and input. Zig rewrite of crates/gpui/src/window.rs
//! at zed-industries/gpui 8033604e6b36, Apache-2.0.
//!
//! Window.create pins all UI-thread components for their callback lifetime.
//! The app and text system must stay at stable addresses until destroy.
//! Use draw to consume a root element or render to build it in the frame arena.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const g = @import("geometry.zig");
const P = g.Pixels;
const Bounds = g.Bounds(P);
const Point = g.Point(P);
const Size = g.Size(P);
const c = @import("color.zig");
const s = @import("style.zig");
const f = @import("font.zig");
const text = @import("text_system.zig");
const atlas = @import("atlas.zig");
const image_caches = @import("image_cache.zig");
const sprites = @import("window_sprites.zig");
const views = @import("view.zig");
const SharedString = @import("shared_string.zig").SharedString;
const tf = @import("transformation.zig");
const App = @import("app.zig").App;
const entity = @import("entity.zig");
const EntityId = entity.EntityId;
const layout = @import("layout.zig");
const elements = @import("element.zig");
const dispatch = @import("key_dispatch.zig");
const keys = @import("keystroke.zig");
const focus_types = @import("focus.zig");
const FocusHandle = focus_types.FocusHandle;
const FocusId = focus_types.FocusId;
const Keyboard = @import("window_keyboard.zig").WindowKeyboard;
const input = @import("window_pointer.zig");
const accessibility = @import("a11y.zig");
const frames = @import("frame_records.zig");
const Scene = @import("scene.zig").Scene;
const ui = @import("window/state.zig");
const common = @import("element/common.zig");
const div = @import("div.zig");
const hosted_views = @import("window/native_view.zig");
const inspection = @import("inspector.zig");
const overlay = @import("debug_overlay.zig");
const profiler = @import("profiler.zig");
const profile = @import("window/profiler.zig");
pub const DebugFrameOverlayMode = overlay.DebugFrameOverlayMode;

const public = @import("window/public.zig");
pub const Focusable = public.Focusable;
pub const ManagedView = public.ManagedView;
pub const DismissEvent = public.DismissEvent;
pub const DebugBelow = public.DebugBelow;

pub const prompts = @import("window/prompt.zig");
pub const paint = @import("window/paint.zig");
pub const PaintQuad = paint.PaintQuad;
pub const Painter = paint.Painter;
pub const quad = paint.quad;
pub const fill = paint.fill;
pub const outline = paint.outline;

pub const WindowConfig = struct {
    viewport: Size,
    scale_factor: f32 = 1,
    rem_size: P = g.px(16),
    measurement_cache: layout.MeasurementCache = .gpui,
    text_style: s.TextStyle = .{},
    /// Borrowed for the window lifetime. Omit for CPU-only layout and tests.
    sprite_atlas: ?atlas.PlatformAtlas = null,
    subpixel_supported: bool = false,
    background_appearance: @import("platform_types.zig").WindowBackgroundAppearance = .@"opaque",
    text_rendering_mode: f.TextRenderingMode = .platform_default,
    accessibility: accessibility.Options = .{},
    pointer_hooks: ?input.WindowPointer.Hooks = null,
    keyboard_hooks: ?Keyboard.Hooks = null,
    root_view: EntityId = .fromU64(1),
};

pub const MeasureContext = struct { window: *Window, app: *App };

/// An in-process surface uses the same frame, layout, dispatch and painting
/// paths as a platform window. Reading the returned scene borrows the window.
pub const Window = struct {
    pub const simulateMouseMove = public.simulateMouseMove;
    pub const onMouseEvent = public.onMouseEvent;
    pub const onElementMouseEvent = public.onElementMouseEvent;
    pub const onKeyEvent = public.onKeyEvent;
    pub const onModifiersChanged = public.onModifiersChanged;
    pub const onAction = public.onAction;
    pub const onActionWhen = public.onActionWhen;
    pub const setKeyContext = public.setKeyContext;
    pub const onA11yAction = public.onA11yAction;
    pub const debugA11yTreeJson = public.debugA11yTreeJson;
    pub const dispatchActionOnNode = public.dispatchActionOnNode;
    pub const dispatchActionIn = public.dispatchActionIn;
    pub const focused = public.focused;
    pub const disableFocus = public.disableFocus;
    pub const focusLostRestoreTarget = public.focusLostRestoreTarget;
    pub const onFocusIn = public.onFocusIn;
    pub const onFocusOut = public.onFocusOut;
    pub const onFocusLost = public.onFocusLost;
    pub const onFocus = public.onFocus;
    pub const onBlur = public.onBlur;
    pub const hasFocusIn = public.hasFocusIn;
    pub const containsFocused = public.containsFocused;
    pub const withinFocused = public.withinFocused;
    pub const focusContains = public.focusContains;
    pub const focusableNodeId = public.focusableNodeId;
    pub const isFocusRendered = public.isFocusRendered;
    pub const withTabGroup = public.withTabGroup;
    pub const observe = public.observe;
    pub const subscribe = public.subscribe;
    pub const observeRelease = public.observeRelease;
    pub const observeGlobal = public.observeGlobal;
    pub const deferCallback = public.deferCallback;
    pub const listenerFor = public.listenerFor;
    pub const handlerFor = public.handlerFor;
    pub const setPendingInputTimeoutPausedFor = public.setPendingInputTimeoutPausedFor;
    pub const setTooltip = public.setTooltip;
    pub const isTooltipHovered = public.isTooltipHovered;
    pub const shouldHandleScroll = public.shouldHandleScroll;
    pub const startLocalDrag = public.startLocalDrag;
    pub const hasActiveDrag = public.hasActiveDrag;
    pub const activeDragValue = public.activeDragValue;
    pub const activeDragCursorStyle = public.activeDragCursorStyle;
    pub const setActiveDragCursorStyle = public.setActiveDragCursorStyle;
    pub const stopActiveDrag = public.stopActiveDrag;

    pub const prompt = prompts.prompt;
    pub const promptLabels = prompts.promptLabels;
    pub const hasActivePrompt = prompts.hasActivePrompt;
    pub const cancelPrompt = prompts.cancelPrompt;
    const observers = @import("window/observers.zig");
    pub const observeWindowVisibility = observers.observeWindowVisibility;
    pub const observeWindowAppearance = observers.observeWindowAppearance;
    pub const observeButtonLayoutChanged = observers.observeButtonLayoutChanged;
    pub const observeWindowDisplay = observers.observeWindowDisplay;
    pub const observeInsets = observers.observeInsets;
    pub const onWindowShouldClose = observers.onWindowShouldClose;
    const services = @import("window/services.zig");
    pub const windowId = services.windowId;
    pub const toAsync = services.toAsync;
    pub const recordDebugBounds = @import("test_context/rendering.zig").recordDebugBounds;
    pub const windowContext = @import("window_context.zig").toAsync;
    const lifecycle = @import("window/public/lifecycle.zig");
    pub const nativeWindowHandle = lifecycle.nativeWindowHandle;
    pub const nativeDisplayHandle = lifecycle.nativeDisplayHandle;
    pub const spawn = lifecycle.spawn;
    pub const spawnWithPriority = lifecycle.spawnWithPriority;
    pub const presentIfNeeded = lifecycle.presentIfNeeded;
    pub const paintedQuads = lifecycle.paintedQuads;
    pub const paintedUnderlines = lifecycle.paintedUnderlines;
    pub const lastA11yTreeUpdate = lifecycle.lastA11yTreeUpdate;
    pub const debugBounds = lifecycle.debugBounds;
    pub const drawElementForTest = lifecycle.drawElementForTest;
    pub const focusView = @import("window_context.zig").focusView;
    pub const replaceRoot = @import("window_context.zig").replaceRoot;
    pub const bounds = services.bounds;
    pub const windowBounds = services.windowBounds;
    pub const innerWindowBounds = services.innerWindowBounds;
    pub const setBounds = services.setBounds;
    pub const setScaleFactor = services.setScaleFactor;
    pub const setRemSize = services.setRemSize;
    pub const displayId = services.displayId;
    pub const display = services.display;
    pub const visualViewportBounds = services.visualViewportBounds;
    pub const insets = services.insets;
    pub const fullyVisibleBounds = services.fullyVisibleBounds;
    pub const isVisible = services.isVisible;
    pub const isWindowHovered = services.isWindowHovered;
    pub const isA11yEnabled = services.isA11yEnabled;
    pub const isResizable = services.isResizable;
    pub const isMinimizable = services.isMinimizable;
    pub const startWindowResize = services.startWindowResize;
    pub const titlebarDoubleClick = services.titlebarDoubleClick;
    pub const setBackgroundAppearance = services.setBackgroundAppearance;
    pub const gpuSpecs = services.gpuSpecs;
    pub const previewFile = services.previewFile;
    pub const renderToImage = services.renderToImage;
    pub const captureScreenshot = services.captureScreenshot;
    pub const invalidateCharacterCoordinates = services.invalidateCharacterCoordinates;
    pub const modifiers = services.modifiers;
    pub const capslock = services.capslock;
    pub const setModifiers = services.setModifiers;
    pub const defaultPrevented = services.defaultPrevented;
    pub const zoomWindow = services.zoomWindow;
    pub const toggleFullscreen = services.toggleFullscreen;
    pub const requestAttention = services.requestAttention;
    pub const setNativeTitlebarVisibility = services.setNativeTitlebarVisibility;
    pub const minimizeWindow = services.minimizeWindow;
    pub const showWindowMenu = services.showWindowMenu;
    pub const startWindowMove = services.startWindowMove;
    pub const playSystemBell = services.playSystemBell;
    pub const restoreNativeWindowState = services.restoreNativeWindowState;
    pub const setAppId = services.setAppId;
    pub const setInputRegion = services.setInputRegion;
    pub const requestVirtualKeyboard = services.requestVirtualKeyboard;
    pub const dismissVirtualKeyboard = services.dismissVirtualKeyboard;
    pub const setWindowEdited = services.setWindowEdited;
    pub const setDocumentPath = services.setDocumentPath;
    pub const toggleSimpleFullscreen = services.toggleSimpleFullscreen;
    pub const setTrafficLightPosition = services.setTrafficLightPosition;
    pub const showCharacterPalette = services.showCharacterPalette;
    pub const mergeAllWindows = services.mergeAllWindows;
    pub const moveTabToNewWindow = services.moveTabToNewWindow;
    pub const toggleWindowTabOverview = services.toggleWindowTabOverview;
    pub const setTabbingIdentifier = services.setTabbingIdentifier;
    pub const requestDecorations = services.requestDecorations;
    pub const setExclusiveZone = services.setExclusiveZone;
    pub const setExclusiveEdge = services.setExclusiveEdge;
    pub const setClientCornerRadii = services.setClientCornerRadii;
    pub const windowTitle = services.windowTitle;
    pub const isMaximized = services.isMaximized;
    pub const isFullscreen = services.isFullscreen;
    pub const isSimpleFullscreen = services.isSimpleFullscreen;
    pub const appearance = services.appearance;
    pub const visibility = services.visibility;
    pub const nativeWindowState = services.nativeWindowState;
    pub const windowDecorations = services.windowDecorations;
    pub const windowControls = services.windowControls;
    pub const canPreviewFiles = services.canPreviewFiles;
    pub const tabbedWindows = services.tabbedWindows;
    pub const tabBarVisible = services.tabBarVisible;
    pub const dispatchAction = services.dispatchAction;
    pub const dispatchKeystroke = services.dispatchKeystroke;
    pub const contextStack = services.contextStack;
    pub const isActionAvailable = services.isActionAvailable;
    pub const isActionAvailableIn = services.isActionAvailableIn;
    pub const availableActions = services.availableActions;
    pub const bindingsForAction = services.bindingsForAction;
    pub const highestPrecedenceBindingForAction = services.highestPrecedenceBindingForAction;
    pub const bindingsForActionInContext = services.bindingsForActionInContext;
    pub const highestPrecedenceBindingForActionInContext = services.highestPrecedenceBindingForActionInContext;
    pub const bindingsForActionIn = services.bindingsForActionIn;
    pub const highestPrecedenceBindingForActionIn = services.highestPrecedenceBindingForActionIn;
    pub const possibleBindingsForInput = services.possibleBindingsForInput;
    pub const keystrokeTextFor = services.keystrokeTextFor;
    pub const pendingInput = services.pendingInput;
    pub const pendingInputKeystrokes = services.pendingInputKeystrokes;
    pub const setPendingInputTimeoutPaused = services.setPendingInputTimeoutPaused;
    pub const observePendingInput = services.observePendingInput;
    pub const capturePointer = services.capturePointer;
    pub const releasePointer = services.releasePointer;
    pub const capturedHitbox = services.capturedHitbox;
    pub const captureLongPress = services.captureLongPress;
    pub const hasLongPressCapture = services.hasLongPressCapture;
    pub const preventDefault = services.preventDefault;
    pub const insertWindowControlHitbox = services.insertWindowControlHitbox;
    pub const setCursorStyle = services.setCursorStyle;
    pub const setWindowCursorStyle = services.setWindowCursorStyle;
    pub const dispatchMouseMove = services.dispatchMouseMove;
    pub const touchPredictionEnabled = services.touchPredictionEnabled;
    pub const setTouchPredictionEnabled = services.setTouchPredictionEnabled;
    pub const freeContextStack = Keyboard.freeContextStack;
    pub const renderedScene = scene;
    const scopes = @import("window/public/scopes.zig");
    pub const withRemSize = scopes.withRemSize;
    pub const withTextStyle = scopes.withTextStyle;
    pub const withContentMask = scopes.withContentMask;
    pub const withElementOffset = scopes.withElementOffset;
    pub const withAbsoluteElementOffset = scopes.withAbsoluteElementOffset;
    pub const paintLayer = scopes.paintLayer;
    pub const useAsset = scopes.useAsset;
    pub const getAsset = scopes.getAsset;
    pub const dropImage = scopes.dropImage;
    pub const hasImageAtlasEntry = scopes.hasImageAtlasEntry;
    pub const hasImageFrameAtlasEntry = scopes.hasImageFrameAtlasEntry;
    pub const withImageCache = image_caches.withImageCache;
    pub const ImageCache = image_caches.AnyImageCache;
    pub const pushImageCache = image_caches.pushImageCache;
    pub const popImageCache = image_caches.popImageCache;
    pub const resolveImageCache = image_caches.resolveImageCache;
    pub const LayoutId = layout.LayoutId;
    pub const AvailableSpace = layout.AvailableSpace;
    pub const A11y = accessibility;
    pub const E = elements.Elements(Window);
    pub const AnyElement = E.AnyElement;
    pub const InputHandler = @import("input.zig").InputHandler(Window, App, @import("clipboard.zig").ClipboardItem);
    pub const PlatformInputHandler = @import("application/text_input.zig").Handler;
    pub const Payloads = frames.PointerPayloads(input, @import("platform.zig").AnyInputHandler, AnyElement);
    pub const Frame = frames.Frame(Payloads);
    pub const DrawPhase = enum { idle, callbacks, layout, prepaint, paint, publishing };
    pub const Hitbox = input.Hitbox;
    pub const HitboxBehavior = input.HitboxBehavior;
    pub const installNativeViewAdapter = hosted_views.installNativeViewAdapter;
    pub const attachNativeView = hosted_views.attachNativeView;
    pub const hitTestNativeView = hosted_views.hitTestNativeView;
    pub const focusNativeView = hosted_views.focusNativeView;
    pub const dispatchKeyDownBeforeNativeView = hosted_views.dispatchKeyDownBeforeNativeView;

    allocator: Allocator,
    app: *App,
    host: ?*@import("application/host.zig").Host = null,
    host_delivered_callbacks: bool = false,
    active_prompt: ?prompts.RenderablePromptHandle = null,
    client_inset: ?P = null,
    state: ui.State,
    root_view: EntityId,
    element_id_stack: elements.ElementIdStack,
    element_states: elements.ElementStates,
    arena: elements.ElementArena,
    engine: layout.LayoutEngine(MeasureContext),
    layout_offset: ?struct { scale: f32, raw: Point, snapped: Point } = null,
    layouts: text.WindowTextSystem,
    a11y: A11y.A11y,
    tree_update: ?A11y.TreeUpdate = null,
    rendered_frame: Frame,
    previous_scene: Scene,
    native_views: ?*@import("native_view.zig").NativeViews = null,
    focus_state: focus_types.WindowFocus,
    keyboard: Keyboard,
    pointer: input.WindowPointer,
    interactions: div.InteractionContext(Window),
    text_style_stack: std.ArrayList(s.TextStyleRefinement) = .empty,
    layout_stack: std.ArrayList(LayoutId) = .empty,
    tab_groups: std.ArrayList(bool) = .empty,
    next_frame: std.ArrayList(Callback) = .empty,
    owned_atlas: ?atlas.HeadlessAtlas,
    sprite_painter: sprites.SpritePainter,
    sprite_options: sprites.FrameOptions,
    inspector: inspection.WindowInspector = .{},
    profile_request: if (profiler.enabled) ?*profile.Request else void = if (profiler.enabled) null else {},
    window_profiler: if (profiler.enabled) profiler.WindowProfiler else void,
    debug_frame_overlay: if (profiler.enabled) overlay.DebugFrameOverlay else void = if (profiler.enabled) .{} else {},
    frame_dirty: if (profiler.enabled) profile.Dirty else void = if (profiler.enabled) .{} else {},
    invalidator: @import("app.zig").WindowInvalidator,
    reload_revision: if (@import("hot_reload.zig").enabled) u64 else void = if (@import("hot_reload.zig").enabled) 0 else {},
    refreshing: bool = true,
    refresh_pending: bool = false,
    // Notifications issued while drawing refer to the frame being published.
    // Resolve their ancestor paths against it only on the following draw.
    invalidated_during_draw: entity.EntitySet = .empty,
    dirty: bool = true,
    autoscroll: ?Bounds = null,
    transaction_depth: usize = 0,
    invalid_frame: bool = false,
    dispatching: bool = false,
    phase: DrawPhase = .idle,
    draw_error: ?anyerror = null,
    generation: u64 = 0,
    update_count: u64 = 0,

    const Callback = struct {
        ptr: *anyopaque,
        invoke: *const fn (*anyopaque, *Window, *App) anyerror!void,
        drop: *const fn (*anyopaque, Allocator) void,
        fn deinit(self: Callback, a: Allocator) void {
            self.drop(self.ptr, a);
        }
    };

    pub fn create(cx: *App, system: *text.TextSystem, config: WindowConfig) !*Window {
        const self = try allocate(cx, system, config);
        errdefer self.destroy();
        try image_caches.registerWindow(self, &self.sprite_painter.image_atlas_cache, self.sprite_painter.sprite_atlas);
        return self;
    }

    fn allocate(cx: *App, system: *text.TextSystem, config: WindowConfig) !*Window {
        try validateSize(config.viewport, config.scale_factor);
        if (!std.math.isFinite(config.rem_size.value) or config.rem_size.value <= 0) return error.InvalidRemSize;
        const a = cx.allocator;
        const self = try a.create(Window);
        errdefer a.destroy(self);
        var arena = try elements.ElementArena.init(a, 64 * 1024);
        errdefer arena.deinit();
        var a11y = try A11y.A11y.init(a, cx.io, config.accessibility);
        errdefer a11y.deinit();
        var focus_state = try focus_types.WindowFocus.init(a, &cx.focus_registry, .{ .context = self, .refresh = handleRefresh });
        errdefer focus_state.deinit();
        var frame = try Frame.init(a, .init(a, &cx.keymap, &cx.actions), &self.element_states);
        errdefer frame.deinit();
        var headless: ?atlas.HeadlessAtlas = if (config.sprite_atlas == null) try atlas.HeadlessAtlas.init(a) else null;
        errdefer if (headless) |*owned| owned.deinit();
        var timer = if (profiler.enabled) try profile.init(cx) else {};
        errdefer if (profiler.enabled) timer.deinit();
        const keyboard = try Keyboard.init(a, &self.rendered_frame.dispatch_tree, &self.focus_state, config.keyboard_hooks orelse .{
            .context = self,
            .os = operatingSystem(),
            .now_ns = now,
            .refresh = handleRefresh,
        });
        self.* = .{
            .allocator = a,
            .app = cx,
            .root_view = config.root_view,
            .invalidator = .{ .context = self, .invalidate = invalidateView, .not_drawing = notDrawing },
            .state = .{ .allocator = a, .scale = config.scale_factor, .viewport = config.viewport, .base_text = config.text_style, .root_rem = config.rem_size },
            .element_id_stack = .init(a),
            .element_states = .init(a),
            .arena = arena,
            .engine = .initWithMeasurementCache(a, config.measurement_cache),
            .layouts = .init(a, system),
            .a11y = a11y,
            .rendered_frame = frame,
            .previous_scene = .init(a),
            .owned_atlas = headless,
            .sprite_painter = undefined,
            .sprite_options = .{ .scale_factor = config.scale_factor, .full_refresh = true, .subpixel_supported = config.subpixel_supported, .background_appearance = config.background_appearance, .text_rendering_mode = config.text_rendering_mode },
            .focus_state = focus_state,
            .keyboard = keyboard,
            .window_profiler = timer,
            .pointer = .init(a, config.viewport, config.pointer_hooks orelse .{
                .context = self,
                .now_ns = now,
                .refresh = handleRefresh,
                .request_next_frame = public.requestMomentum,
            }),
            .interactions = .init(a),
        };
        self.sprite_painter = .init(a, &self.rendered_frame.scene, &self.layouts, config.sprite_atlas orelse self.owned_atlas.?.platform(), config.scale_factor, self.contentMask());
        self.sprite_painter.records = .init(&self.rendered_frame.records);
        self.rendered_frame.dispatch_tree.global_action = cx.windowActionListener(self);
        self.keyboard.connectFocus();
        self.pointer.keyboard = &self.keyboard;
        if (self.pointer.hooks.drag_state == null) self.pointer.hooks.drag_state = &cx.drag;
        if (inspection.enabled) Inspect.connectPointer(self);
        self.rendered_frame.bindPointer(&self.pointer.frame);
        return self;
    }

    pub fn destroy(self: *Window) void {
        std.debug.assert(self.phase == .idle);
        const a = self.allocator;
        if (self.active_prompt) |active| {
            self.active_prompt = null;
            var owned = active;
            owned.deinit();
        }
        self.app.window_dependencies.detach(a, &self.invalidator);
        self.invalidated_during_draw.deinit(a);
        image_caches.unregisterWindow(self);
        for (self.next_frame.items) |job| job.deinit(a);
        self.next_frame.deinit(a);
        self.sprite_painter.deinit();
        if (self.owned_atlas) |*owned| owned.deinit();
        self.layout_stack.deinit(a);
        self.text_style_stack.deinit(a);
        self.tab_groups.deinit(a);
        if (self.tree_update) |*update| update.deinit();
        self.inspector.deinit();
        if (self.native_views) |registry| registry.deinit();
        self.keyboard.deinit();
        self.pointer.deinit();
        self.interactions.deinit();
        self.focus_state.deinit();
        self.rendered_frame.deinit();
        self.previous_scene.deinit();
        self.element_states.deinit();
        self.element_id_stack.deinit();
        self.arena.deinit();
        self.engine.deinit();
        self.layouts.deinit();
        self.a11y.deinit();
        self.state.deinit();
        if (profiler.enabled) self.window_profiler.deinit();
        a.destroy(self);
    }

    fn operatingSystem() keys.OperatingSystem {
        return switch (builtin.os.tag) {
            .macos => .mac,
            .ios => .ios,
            .linux => .linux,
            .windows => .windows,
            .freebsd => .freebsd,
            .illumos => .illumos,
            else => .unknown,
        };
    }

    fn fromContext(ctx: ?*anyopaque) *Window {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn now(ctx: ?*anyopaque) u64 {
        const cx = fromContext(ctx).app;
        const time = if (@import("animation/runtime.zig").Runtime.get(cx)) |runtime| runtime.now() else std.Io.Timestamp.now(cx.io, .awake);
        return @intCast(@max(0, time.nanoseconds));
    }
    fn handleRefresh(ctx: ?*anyopaque) void {
        fromContext(ctx).refresh();
    }
    fn validateSize(size: Size, scale: f32) !void {
        if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidScaleFactor;
        for ([_]P{ size.width, size.height }) |length|
            if (length.value < 0 or !std.math.isFinite(length.value * scale)) return error.InvalidViewport;
    }
    /// Ask the platform to resize only the content, preserving the origin.
    /// The window manager owns the resulting geometry. The normal resize
    /// callback publishes it when available. Offscreen windows apply it now.
    pub fn requestResize(self: *Window, size: Size) !void {
        const host = self.host orelse return self.resize(size, self.scaleFactor());
        if (host.closing) return error.WindowClosed;
        try validateSize(size, self.scaleFactor());
        var lease = public.Update.init(self);
        defer lease.deinit();
        try host.native.resize(size);
    }

    /// Reconcile the platform size, scale and pointer, notifying observers
    /// through the same path as a native bounds notification.
    pub fn boundsChanged(self: *Window) !void {
        const host = self.host orelse return error.NoPlatformWindow;
        if (host.closing) return error.WindowClosed;
        var lease = public.Update.init(self);
        defer lease.deinit();
        host.boundsChanged();
    }

    /// Apply an already-known viewport and scale to local rendering state.
    /// Use requestResize to initiate a platform resize.
    pub fn resize(self: *Window, size: Size, scale: f32) !void {
        if (self.phase != .idle) return error.FrameInProgress;
        try validateSize(size, scale);
        if (self.scaleFactor() == scale and std.meta.eql(self.viewportSize(), size)) return;
        self.state.viewport = size;
        self.state.scale = scale;
        self.pointer.viewport_size = size;
        self.pointer.content_mask = self.contentMask();
        self.engine.clearIfScaleFactorChanged(scale);
        self.refresh();
    }
    pub fn clientInset(self: *const Window) ?P {
        return self.client_inset;
    }
    pub fn setClientInset(self: *Window, inset: P) void {
        self.client_inset = inset;
        if (self.host) |host| host.native.setClientInset(inset);
        self.refresh();
    }
    /// Clone the current root while holding this window, including in an
    /// event or update callback. A missing root yields null, a different
    /// root type yields TypeMismatch. The caller owns the returned entity.
    pub fn root(self: *const Window, comptime T: type) !?entity.Entity(T) {
        const host = self.host orelse return null;
        const view = if (host.root) |*value| value else return null;
        var copy = try view.clone();
        errdefer copy.deinit();
        return try copy.downcast(T);
    }

    pub fn windowHandle(self: *const Window) ?@import("application.zig").AnyWindowHandle {
        const host = self.host orelse return null;
        if (host.root == null) return null;
        return host.handle();
    }
    pub fn removeWindow(self: *Window) void {
        if (self.host) |host| host.close();
    }
    pub fn activateWindow(self: *Window) void {
        if (self.host) |host| host.native.activate();
    }
    pub fn setWindowTitle(self: *Window, title: []const u8) !void {
        const host = self.host orelse return error.NoPlatformWindow;
        try host.native.setTitle(title);
        try @import("application/tabs.zig").titleChanged(self.app, host.id, title);
        try self.a11y.setWindowTitle(title);
    }
    pub fn isWindowActive(self: *const Window) bool {
        return self.pointer.active;
    }
    pub fn resolveViewRender(self: *const Window, function: anytype) @TypeOf(function) {
        return @import("hot_reload.zig").resolve(self.app, function);
    }

    fn notDrawing(ctx: *anyopaque) bool {
        const phase = fromContext(ctx).phase;
        return phase == .idle or phase == .callbacks;
    }
    pub fn refresh(self: *Window) void {
        if (!notDrawing(self)) return;
        self.invalidateForRefresh();
    }
    /// Full refresh effects and a focus change at publication bypass the
    /// normal suppression of refresh calls during a draw.
    pub fn invalidateForRefresh(self: *Window) void {
        self.refreshing = true;
        if (self.phase != .idle) self.refresh_pending = true;
        self.markDirty();
    }
    fn markDirty(self: *Window) void {
        const newly_dirty = !self.dirty;
        self.dirty = true;
        self.update_count +%= 1;
        if (profiler.enabled) self.frame_dirty.invalidate(self, newly_dirty);
        if (newly_dirty) if (self.host) |host| host.wakePlatform();
    }
    fn requestCallbackFrame(self: *Window) void {
        // Offscreen windows use dirty to drive their explicit callback pump.
        const host = self.host orelse return self.markDirty();
        host.scheduleFrame();
        host.wakePlatform();
    }
    pub fn requestAnimationFrame(self: *Window) void {
        // A bare offscreen root has no entity to notify. Within a view,
        // queue the notification until the dispatch tree has been published
        // so even a first-frame request invalidates every cached ancestor.
        if (self.host == null and self.state.views.items.len == 0) return self.markDirty();
        const Notify = struct {
            view: ?EntityId,
            pub fn call(job: *@This(), window: *Window, cx: *App) !void {
                if (job.view) |id| try cx.tryNotify(id) else window.refresh();
            }
        };
        self.onNextFrame(Notify{ .view = self.state.views.getLastOrNull() }) catch |err| {
            self.app.recordEffectError(err);
            self.invalidateForRefresh();
        };
    }
    fn invalidateView(ctx: *anyopaque, id: EntityId) void {
        const self = fromContext(ctx);
        if (!notDrawing(ctx)) {
            self.update_count +%= 1;
            self.invalidated_during_draw.put(self.allocator, id, {}) catch {
                // Conservatively rebuild all caches on the next independent
                // draw. Never schedule a new frame just for this callback.
                self.refresh_pending = true;
            };
            return;
        }
        if (!self.wasViewRendered(id)) return self.refresh();
        self.markViewDirty(id) catch self.refresh();
    }
    fn applyDrawInvalidations(self: *Window) void {
        defer self.invalidated_during_draw.clearRetainingCapacity();
        var items = self.invalidated_during_draw.keyIterator();
        while (items.next()) |id| {
            self.invalidateCachedView(id.*) catch {
                self.refreshing = true;
                return;
            };
        }
    }
    pub fn invalidateCachedView(self: *Window, id: EntityId) !void {
        // Bare root elements have no view dispatch node. Their asynchronous
        // assets still depend on the window's root identity.
        if (self.root_view.eql(id)) try self.rendered_frame.dirty_views.put(self.allocator, id, {});
        try self.rendered_frame.markViewDirty(id);
    }
    pub fn markViewDirty(self: *Window, id: EntityId) !void {
        try self.invalidateCachedView(id);
        self.markDirty();
    }
    pub fn isViewDirty(self: *const Window, id: EntityId) bool {
        return self.rendered_frame.dirty_views.contains(id);
    }
    pub fn isA11yActive(self: *const Window) bool {
        return self.a11y.isActive();
    }
    /// The window takes ownership on success. Functions and pointers are
    /// borrowed. Scheduling from a callback targets the following frame.
    pub fn onNextFrame(self: *Window, callback: anytype) !void {
        const Raw = @TypeOf(callback);
        const C = if (@typeInfo(Raw) == .@"fn") *const Raw else Raw;
        const Owned = struct {
            fn cast(ptr: *anyopaque) *C {
                return @ptrCast(@alignCast(ptr));
            }
            fn invoke(ptr: *anyopaque, window: *Window, cx: *App) anyerror!void {
                const job = cast(ptr);
                const target = if (@typeInfo(C) == .pointer) job.* else job;
                try common.unwrap(entity.invoke(target, .{ window, cx }));
            }
            fn drop(ptr: *anyopaque, a: Allocator) void {
                const job = cast(ptr);
                common.drop(a, job);
                a.destroy(job);
            }
        };
        try self.next_frame.ensureUnusedCapacity(self.allocator, 1);
        const ptr = try self.allocator.create(C);
        ptr.* = callback;
        self.next_frame.appendAssumeCapacity(.{ .ptr = @ptrCast(ptr), .invoke = Owned.invoke, .drop = Owned.drop });
        self.requestCallbackFrame();
    }

    /// Drain a snapshot without drawing or presenting. New callbacks stay
    /// queued for the next batch. Keep the host alive through every drop.
    pub fn runNextFrameCallbacks(self: *Window) !usize {
        if (self.phase != .idle) return error.FrameInProgress;
        var lease = public.Update.init(self);
        defer lease.deinit();
        const count = self.next_frame.items.len;
        try self.runCallbacks();
        return count;
    }

    pub fn runHostedCallbacks(self: *Window) !void {
        if (self.phase != .idle) return error.FrameInProgress;
        if (profiler.enabled) {
            if (self.profile_request) |request| request.callbacks = true;
        }
        try self.runCallbacks();
        self.host_delivered_callbacks = true;
    }

    fn runCallbacks(self: *Window) !void {
        if (self.next_frame.items.len == 0) return;
        var jobs = self.next_frame;
        self.next_frame = .empty;
        defer {
            for (jobs.items) |job| job.deinit(self.allocator);
            jobs.deinit(self.allocator);
        }
        var failure: ?anyerror = null;
        for (jobs.items) |job| {
            job.invoke(job.ptr, self, self.app) catch |err| {
                if (failure == null) failure = err;
            };
        }
        if (failure) |err| return err;
    }

    pub const Views = views.Views(Window);
    pub const viewElement = Views.viewElement;
    pub const wasViewRendered = views.WindowMethods(Window).wasViewRendered;
    const Replay = frames.WindowMethods(Window);
    pub const prepaintView = Replay.prepaintView;
    pub const paintView = Replay.paintView;
    pub const transact = Replay.transact;

    pub fn withRenderedView(self: *Window, id: EntityId, callback: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(callback, .{self}))) {
        try self.pushRenderedView(id);
        defer self.popRenderedView();
        return entity.invoke(callback, .{self});
    }

    const Overlay = overlay.WindowMethods(Window);
    pub const debugFrameOverlayMode = Overlay.debugFrameOverlayMode;
    pub const setDebugFrameOverlayMode = Overlay.setDebugFrameOverlayMode;
    pub const cycleDebugFrameOverlayMode = Overlay.cycleDebugFrameOverlayMode;
    pub const resetDebugFrameOverlayStats = Overlay.resetDebugFrameOverlayStats;
    pub const refreshInterval = profile.refreshInterval;
    pub const recordPresentation = profile.recordPresentation;
    pub const recordVisibility = profile.recordVisibility;
    pub const inputLatencySnapshot = profile.inputLatencySnapshot;
    pub const frameDurationSnapshot = profile.frameDurationSnapshot;
    pub const beginViewProfile = profile.beginViewProfile;
    pub const endViewProfile = profile.endViewProfile;
    pub const beginActionProfile = profile.beginActionProfile;
    pub const endActionProfile = profile.endActionProfile;

    pub const InspectorElementId = frames.InspectorElementId;
    const Inspect = inspection.WindowMethods(Window);
    pub const toggleInspector = Inspect.toggleInspector;
    pub const inspectorEnabled = Inspect.inspectorEnabled;
    pub const isInspectorPicking = Inspect.isInspectorPicking;
    pub const withInspectorState = Inspect.withInspectorState;
    pub const buildInspectorElementId = Inspect.buildInspectorElementId;
    pub const divInspectorState = Inspect.divInspectorState;
    pub const insertInspectorHitbox = Inspect.insertInspectorHitbox;

    pub fn recordDepth(self: *Window) usize {
        return self.rendered_frame.records.depth();
    }
    pub fn lookupGroup(self: *Window, name: SharedString) ?frames.GroupState {
        const group = self.interactions.currentGroup(name.asStr(), true) orelse return null;
        return .{ .depth = @intCast(group.depth), .contains_mouse = group.contains_mouse };
    }
    pub fn currentGroupHitbox(self: *Window, name: SharedString) ?input.HitboxId {
        const group = self.interactions.currentGroup(name.asStr(), false) orelse return null;
        return group.hitbox.idValue();
    }
    pub fn recordMissingOuterGroup(self: *Window, name: []const u8) !void {
        if (self.recordDepth() == 0) return;
        var key = try SharedString.init(self.allocator, name);
        defer key.deinit();
        try self.rendered_frame.records.recordMissingOuterGroup(key);
    }
    /// Borrow the cached binding. It remains alive until the recording is released.
    pub fn bindOuterGroup(self: *Window, group: div.Group) !div.GroupHitbox {
        var key = try SharedString.init(self.allocator, group.name);
        defer key.deinit();
        const hit = group.hitbox.idValue();
        return .{ .link = try self.rendered_frame.records.borrowOuterGroup(key, hit, group.depth, group.contains_mouse, self.isHovered(hit)) };
    }

    const ElementMethods = elements.WindowMethods(Window);
    pub const withId = ElementMethods.withId;
    pub const withElementNamespace = ElementMethods.withElementNamespace;
    pub const withGlobalId = ElementMethods.withGlobalId;
    pub const withElementStateMut = ElementMethods.withElementStateMut;
    pub const withElementState = ElementMethods.withElementState;
    pub const withOptionalStateMut = ElementMethods.withOptionalStateMut;
    pub const withOptionalElementState = ElementMethods.withOptionalElementState;
    pub const useKeyedState = ElementMethods.useKeyedState;
    pub const useState = ElementMethods.useState;
    const State = ui.Methods(Window);
    pub const scaleFactor = State.scaleFactor;
    pub const viewportSize = State.viewportSize;
    pub const remSize = State.remSize;
    pub const pushRemSize = State.pushRemSize;
    pub const popRemSize = State.popRemSize;
    pub const pixelSnap = State.pixelSnap;
    pub const pixelSnapF64 = State.pixelSnapF64;
    pub const pixelSnapPoint = State.pixelSnapPoint;
    pub const pixelSnapBounds = State.pixelSnapBounds;
    pub const textStyle = State.textStyle;
    pub const lineHeight = State.lineHeight;
    pub const pushTextStyle = State.pushTextStyle;
    pub const popTextStyle = State.popTextStyle;
    pub const elementOffset = State.elementOffset;
    pub const pushAbsoluteElementOffset = State.pushAbsoluteElementOffset;
    pub const pushElementOffset = State.pushElementOffset;
    pub const popElementOffset = State.popElementOffset;
    pub const elementOpacity = State.elementOpacity;
    pub const pushElementOpacity = State.pushElementOpacity;
    pub const popElementOpacity = State.popElementOpacity;
    pub const contentMask = State.contentMask;
    pub const pushContentMask = State.pushContentMask;
    pub const popContentMask = State.popContentMask;
    pub const currentView = State.currentView;
    pub const pushRenderedView = State.pushRenderedView;
    pub const popRenderedView = State.popRenderedView;
    pub const paintStyle = State.paintStyle;
    pub const finishStyle = State.finishStyle;
    pub const popAbsoluteElementOffset = State.popElementOffset;

    pub fn textSystem(self: *Window) *text.WindowTextSystem {
        return &self.layouts;
    }
    pub fn requestLayout(self: *Window, style: s.Style, children: []const LayoutId, cx: *App) !LayoutId {
        return self.requestLayoutRef(&style, children, cx);
    }
    /// Borrow the resolved style during this request only. This also lets
    /// callers avoid copying paint fields that layout never reads.
    pub fn requestLayoutRef(self: *Window, style: *const s.Style, children: []const LayoutId, _: *App) !LayoutId {
        const scope = self.element_id_stack.hash();
        try self.rendered_frame.records.pushLayoutScope(scope);
        return self.engine.requestStyledLayout(scope.value, style, self.remSize(), self.scaleFactor(), children);
    }
    /// Record a container with only layout fields, after its children.
    pub fn requestProjectedLayout(self: *Window, style: *const layout.LayoutStyle, children: []const LayoutId) !LayoutId {
        const scope = self.element_id_stack.hash();
        try self.rendered_frame.records.pushLayoutScope(scope);
        return self.engine.requestLayout(scope.value, style.*, self.remSize(), self.scaleFactor(), children);
    }
    /// Snapshot a refinement before invoking child callbacks. Keeping the
    /// common defaults implicit avoids resolving the same lengths again on
    /// every cache hit. Both forms register one scope after their children.
    pub const LayoutProjection = union(enum) {
        compact: layout.LayoutStyle.DefaultBox,
        full: layout.LayoutStyle,

        pub inline fn init(base: *const s.StyleRefinement) LayoutProjection {
            if (layout.LayoutStyle.projectDefaultBox(base)) |fields| return .{ .compact = fields };
            return .{ .full = layout.LayoutStyle.fromRefinement(base) };
        }

        pub inline fn request(self: *const LayoutProjection, window: *Window, children: []const LayoutId) !LayoutId {
            switch (self.*) {
                .full => |*style| return window.requestProjectedLayout(style, children),
                .compact => |*fields| {
                    const scope = window.element_id_stack.hash();
                    try window.rendered_frame.records.pushLayoutScope(scope);
                    return window.engine.requestDefaultBoxLayout(scope.value, fields, window.remSize(), window.scaleFactor(), children);
                },
            }
        }
    };
    /// Request a measured leaf whose layout style is always the default.
    pub fn requestDefaultKeyedMeasure(self: *Window, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
        const scope = self.element_id_stack.hash();
        try self.rendered_frame.records.pushLayoutScope(scope);
        return self.engine.requestDefaultKeyedMeasure(scope.value, self.remSize(), self.scaleFactor(), key, reuse, measure);
    }
    pub fn requestKeyedMeasure(self: *Window, style: s.Style, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
        const scope = self.element_id_stack.hash();
        try self.rendered_frame.records.pushLayoutScope(scope);
        return self.engine.requestStyledKeyedMeasure(scope.value, &style, self.remSize(), self.scaleFactor(), key, reuse, measure);
    }
    /// As requestMeasuredLayout, but reuse a measurement while all of its
    /// dependencies outside the constraints compare equal through key.
    pub fn requestKeyedMeasuredLayout(self: *Window, style: s.Style, key: anytype, measure: anytype) !LayoutId {
        const scope = self.element_id_stack.hash();
        try self.rendered_frame.records.pushLayoutScope(scope);
        return self.engine.requestStyledKeyedMeasuredLayout(scope.value, &style, self.remSize(), self.scaleFactor(), key, measure);
    }
    pub fn requestMeasuredLayout(self: *Window, style: s.Style, measure: anytype) !LayoutId {
        const scope = self.element_id_stack.hash();
        try self.rendered_frame.records.pushLayoutScope(scope);
        return self.engine.requestStyledMeasuredLayout(scope.value, &style, self.remSize(), self.scaleFactor(), measure);
    }
    pub fn computeLayout(self: *Window, id: LayoutId, available: layout.Constraints, cx: *App) !void {
        try self.engine.computeLayout(id, available, self.scaleFactor(), .{ .window = self, .app = cx });
    }
    pub fn layoutBounds(self: *Window, id: LayoutId) !Bounds {
        const scale = self.scaleFactor();
        const b = try self.engine.layoutBounds(id, scale);
        const offset = self.elementOffset();
        if (offset.x.value == 0 and offset.y.value == 0) return b.add(offset);
        // A scrolling container shares a translation across its subtree.
        // Keep it separate from the engine's window-relative coordinates.
        if (self.layout_offset) |cached| {
            if (cached.scale == scale and
                @as(u32, @bitCast(cached.raw.x.value)) == @as(u32, @bitCast(offset.x.value)) and
                @as(u32, @bitCast(cached.raw.y.value)) == @as(u32, @bitCast(offset.y.value)))
                return b.add(cached.snapped);
        }
        const snapped = self.pixelSnapPoint(offset);
        self.layout_offset = .{ .scale = scale, .raw = offset, .snapped = snapped };
        return b.add(snapped);
    }
    pub fn elementPadding(self: *Window) g.Edges(P) {
        const id = self.layout_stack.getLastOrNull() orelse return .{};
        return self.engine.snappedPadding(id, self.scaleFactor()) catch |err| {
            self.report(err);
            return .{};
        };
    }
    fn report(self: *Window, err: anyerror) void {
        if (self.draw_error == null) self.draw_error = err;
    }
    pub fn pushDispatchNode(self: *Window, id: LayoutId) !dispatch.DispatchNodeId {
        try self.layout_stack.ensureUnusedCapacity(self.allocator, 1);
        const node = try self.rendered_frame.pushDispatchNode();
        self.layout_stack.appendAssumeCapacity(id);
        return node;
    }
    pub fn popDispatchNode(self: *Window) void {
        self.rendered_frame.popDispatchNode();
        _ = self.layout_stack.pop().?;
    }
    pub fn setActiveDispatchNode(self: *Window, id: dispatch.DispatchNodeId) !void {
        try self.rendered_frame.setActiveDispatchNode(id);
    }

    pub fn setViewId(self: *Window, id: EntityId) !void {
        try self.rendered_frame.dispatch_tree.setViewId(id);
    }
    pub fn focusHandle(self: *Window, cx: *App) !FocusHandle {
        if (cx != self.app) return error.WrongContext;
        return cx.focusHandle();
    }
    pub fn setFocusHandle(self: *Window, handle: *const FocusHandle, cx: *App) !void {
        if (cx != self.app) return error.WrongContext;
        if (self.phase != .prepaint) return error.NotPrepainting;
        if (handle.state != self.app.focus_registry.state) return error.ForeignFocusHandle;
        if (self.rendered_frame.dispatch_tree.activeNodeId() == null) return error.NoDispatchNode;
        try self.rendered_frame.setFocusHandle(handle.*, self.focusedId());
    }
    pub fn focus(self: *Window, handle: *const FocusHandle, cx: *App) !void {
        if (cx != self.app) return error.WrongContext;
        if (handle.state != self.app.focus_registry.state) return error.ForeignFocusHandle;
        // A direct focus call outside an app update can also transfer
        // composition to a native view. Flush the effect only after all
        // focus hooks have run and the target has become current.
        const outer = self.native_views != null and cx.depth == 0;
        if (outer) cx.startUpdate();
        defer if (outer) cx.finishUpdate();
        self.focus_state.focus(handle.*);
    }
    pub fn isFocused(self: *const Window, id: FocusId) bool {
        return id.isFocused(&self.focus_state);
    }
    pub fn hasPendingKeystrokes(self: *const Window) bool {
        return self.keyboard.hasPendingKeystrokes();
    }
    /// Transfer the handler during paint. Unfocused registrations release
    /// their captured state immediately.
    pub fn handleInput(self: *Window, handle: *const FocusHandle, handler: InputHandler) !void {
        if (handle.state != self.app.focus_registry.state) {
            var unused = handler;
            unused.deinit();
            return error.ForeignFocusHandle;
        }
        try @import("application/text_input.zig").register(self, handle, handler);
    }
    pub fn notifyTextInputChanged(self: *Window, handle: *const FocusHandle) void {
        if (handle.state != self.app.focus_registry.state) return;
        if (self.host) |host| host.editor.notifyTextInputChanged(handle.id);
    }
    pub fn notifyTextSelectionChanged(self: *Window, handle: *const FocusHandle) void {
        if (handle.state != self.app.focus_registry.state) return;
        if (self.host) |host| host.editor.notifyTextSelectionChanged(handle.id);
    }
    pub fn updateImePosition(self: *Window) void {
        if (self.host) |host| host.editor.updateImePosition();
    }
    pub fn focusedId(self: *const Window) ?FocusId {
        return self.focus_state.current;
    }
    pub fn hasFocus(self: *const Window) bool {
        return self.rendered_frame.focus != null;
    }
    pub fn focusedHandle(self: *const Window) ?FocusHandle {
        return self.app.focus_registry.get(self.rendered_frame.focus orelse return null);
    }
    pub fn focusGeneration(self: *const Window) focus_types.FocusGeneration {
        return self.focus_state.focusGeneration();
    }
    pub fn focusNext(self: *Window) void {
        self.focus_state.focusNext(&self.rendered_frame.tab_stops);
    }
    pub fn focusPrev(self: *Window) void {
        self.focus_state.focusPrev(&self.rendered_frame.tab_stops);
    }
    pub fn blur(self: *Window) void {
        self.focus_state.blur();
    }
    pub fn pushElementTabGroup(self: *Window, index: ?isize, handle: ?*const FocusHandle) !void {
        try self.tab_groups.ensureUnusedCapacity(self.allocator, 1);
        const records = &self.rendered_frame.records;
        if (index) |group| try records.pushTabStop(.{ .group = group });
        if (handle) |h| try records.pushTabStop(.{ .insert = h.* });
        self.tab_groups.appendAssumeCapacity(index != null);
    }
    pub fn popElementTabGroup(self: *Window) void {
        if (self.tab_groups.pop().?) self.rendered_frame.records.pushTabStop(.group_end) catch |err| self.report(err);
    }
    pub fn mousePosition(self: *const Window) Point {
        return self.pointer.mousePosition();
    }
    pub fn isHovered(self: *const Window, id: input.HitboxId) bool {
        return id.isHovered(&self.pointer);
    }
    pub fn isHoveredAt(self: *const Window, id: input.HitboxId, position: Point) bool {
        return self.pointer.isHoveredAt(id, position);
    }
    pub fn lastInputWasKeyboard(self: *const Window) bool {
        return self.pointer.lastInputWasKeyboard();
    }
    pub fn lastInputWasTouch(self: *const Window) bool {
        return self.pointer.lastInputWasTouch();
    }
    pub fn insertHitbox(self: *Window, rect: Bounds, behavior: HitboxBehavior) !Hitbox {
        return self.pointer.insertHitbox(rect, behavior);
    }
    pub fn dispatchEvent(self: *Window, event: *const @import("interactive.zig").PlatformInput) !@import("window_keyboard.zig").DispatchEventResult {
        return self.dispatchInput(event, false);
    }

    /// Simulated text delivery runs under the same host lease as its key
    /// event. A listener can close the window before the IME handoff.
    pub fn dispatchInput(self: *Window, event: *const @import("interactive.zig").PlatformInput, simulate_text: bool) !@import("window_keyboard.zig").DispatchEventResult {
        if (self.invalid_frame or self.phase != .idle) return error.FrameUnavailable;
        const active_host = self.host;
        if (active_host) |host| if (host.closing) return error.WindowClosed;
        var scope = public.DispatchScope.init(self);
        defer scope.deinit();
        if (profiler.enabled) try self.window_profiler.beginInput(event.kindName());
        const before = self.update_count;
        defer {
            const invalidated = self.update_count != before;
            if (invalidated) {
                const at = if (self.host) |host| host.now() else self.pointer.instant();
                self.pointer.input_rate.recordInput(at);
            }
            if (profiler.enabled) self.window_profiler.endInput(invalidated);
        }
        var result = try self.pointer.dispatchEvent(event);
        try self.interactions.checkCallbacks();
        if (simulate_text and result.propagate and event.* == .key_down and (active_host == null or !active_host.?.closing)) {
            result.propagate = !try self.keyboard.forwardText(event.key_down.keystroke);
        }
        return result;
    }

    pub fn spritePainter(self: *Window) *sprites.SpritePainter {
        std.debug.assert(self.phase == .paint);
        self.sprite_painter.content_mask = self.contentMask();
        self.sprite_painter.opacity = self.elementOpacity();
        return &self.sprite_painter;
    }
    pub fn deviceLost(self: *Window) void {
        self.sprite_painter.handleDeviceLost();
        self.refresh();
    }
    pub fn advanceSceneAnimations(self: *Window, time: std.Io.Timestamp, synced_epoch: std.Io.Timestamp) void {
        self.sprite_painter.advanceSceneAnimations(time, synced_epoch);
    }

    pub fn painter(self: *Window) paint.PaintTarget(Frame) {
        std.debug.assert(self.phase == .paint);
        return .{ .scene = &self.rendered_frame, .content_mask = self.contentMask(), .scale_factor = self.scaleFactor(), .opacity = self.elementOpacity() };
    }
    pub fn glyphPaintState(self: *Window) sprites.GlyphPaintState {
        return self.spritePainter().glyphPaintState();
    }
    pub fn prepareGlyphRun(self: *Window, state: *sprites.GlyphPaintState, font_id: f.FontId, font_size: P, color: c.Hsla) !sprites.PreparedGlyphRun {
        return self.spritePainter().prepareGlyphRun(state, font_id, font_size, color);
    }
    pub fn paintGlyph(self: *Window, origin: Point, font_id: f.FontId, glyph_id: f.GlyphId, font_size: P, color: c.Hsla) !void {
        return self.spritePainter().paintGlyph(origin, font_id, glyph_id, font_size, color);
    }
    pub fn paintGlyphWithState(self: *Window, run: *const sprites.PreparedGlyphRun, origin: Point, glyph_id: f.GlyphId) !void {
        return self.spritePainter().paintGlyphWithState(run, origin, glyph_id);
    }
    pub fn paintEmoji(self: *Window, origin: Point, font_id: f.FontId, glyph_id: f.GlyphId, font_size: P) !void {
        return self.spritePainter().paintEmoji(origin, font_id, glyph_id, font_size);
    }
    pub fn paintEmojiWithState(self: *Window, state: *const sprites.GlyphPaintState, origin: Point, font_id: f.FontId, glyph_id: f.GlyphId, font_size: P) !void {
        return self.spritePainter().paintEmojiWithState(state, origin, font_id, glyph_id, font_size);
    }
    pub fn paintSvg(self: *Window, rect: Bounds, path: []const u8, data: ?[]const u8, transformation: tf.TransformationMatrix, color: c.Hsla, renderer: anytype) !void {
        return self.spritePainter().paintSvg(rect, path, data, transformation, color, renderer);
    }
    pub fn paintAnimatedSvg(self: *Window, rect: Bounds, path: []const u8, content: sprites.SvgContent, transformation: tf.TransformationMatrix, motion: ?@import("scene.zig").SpriteAnimation, color: c.Hsla, renderer: anytype) !void {
        return self.spritePainter().paintAnimatedSvg(rect, path, content, transformation, motion, color, renderer);
    }
    pub fn paintTimedSvg(self: *Window, rect: Bounds, path: []const u8, content: sprites.SvgContent, timed: tf.TimedTransformation, reduce_motion: bool, color: c.Hsla, renderer: anytype) !void {
        return self.spritePainter().paintTimedSvg(rect, path, content, timed, reduce_motion, color, renderer);
    }
    pub fn paintImage(self: *Window, rect: Bounds, image_bounds: Bounds, corner_radii: g.Corners(P), data: *const @import("assets.zig").RenderImage, frame_index: usize, grayscale: bool) !void {
        return self.spritePainter().paintImage(rect, image_bounds, corner_radii, data, frame_index, grayscale);
    }
    pub fn paintImageSource(self: *Window, rect: Bounds, image_bounds: Bounds, corner_radii: g.Corners(P), source: atlas.ImageSource, frame_index: usize, grayscale: bool) !void {
        return self.spritePainter().paintImageSource(rect, image_bounds, corner_radii, source, frame_index, grayscale);
    }
    pub fn paintSurface(self: *Window, rect: Bounds, image_buffer: @import("scene.zig").ImageBuffer) !void {
        return self.spritePainter().paintSurface(rect, image_buffer);
    }
    pub fn paintQuad(self: *Window, q: PaintQuad) !void {
        try self.painter().paintQuad(q);
    }
    pub fn paintPath(self: *Window, path: @import("path.zig").Path, color: anytype) !void {
        try self.painter().paintPath(path, color);
    }
    pub fn paintDropShadows(self: *Window, rect: Bounds, radii: g.Corners(P), shadows: []const s.BoxShadow) !void {
        try self.painter().paintDropShadows(rect, radii, shadows);
    }
    pub fn paintInsetShadows(self: *Window, rect: Bounds, radii: g.Corners(P), shadows: []const s.BoxShadow) !void {
        try self.painter().paintInsetShadows(rect, radii, shadows);
    }
    pub fn underlineBounds(self: *Window, origin: Point, width: P, line: f.UnderlineStyle) g.Bounds(g.ScaledPixels) {
        return self.painter().underlineBounds(origin, width, line);
    }
    pub fn paintUnderline(self: *Window, origin: Point, width: P, line: f.UnderlineStyle) !void {
        try self.painter().paintUnderline(origin, width, line);
    }
    pub fn paintUnderlineWithExclusions(self: *Window, origin: Point, width: P, line: f.UnderlineStyle, exclusions: []const paint.Exclusion) !void {
        try self.painter().paintUnderlineWithExclusions(origin, width, line, exclusions);
    }
    pub fn paintStrikethrough(self: *Window, origin: Point, width: P, line: f.StrikethroughStyle) !void {
        try self.painter().paintStrikethrough(origin, width, line);
    }
    pub fn beginTextLayer(self: *Window) !void {
        try self.rendered_frame.pushLayer();
    }
    pub fn endTextLayer(self: *Window) void {
        self.rendered_frame.popLayer() catch |err| self.report(err);
    }
    pub fn paintTextBackground(self: *Window, rect: Bounds, color: c.Hsla) !void {
        try self.paintQuad(fill(rect, color));
    }

    pub const PrepaintIndex = struct {
        frame: Frame.Checkpoint,
        accessibility: ?A11y.A11yCheckpoint,
        autoscroll: ?Bounds,
        depth: usize,
    };
    pub fn prepaintIndex(self: *Window) !PrepaintIndex {
        if (self.phase != .prepaint) return error.NotPrepainting;
        const checkpoint = try self.rendered_frame.checkpoint(&self.layouts);
        self.transaction_depth += 1;
        return .{ .frame = checkpoint, .accessibility = if (self.a11y.isActive()) self.a11y.beginTransaction() else null, .autoscroll = self.autoscroll, .depth = self.transaction_depth };
    }
    pub fn truncatePrepaint(self: *Window, index: PrepaintIndex) !void {
        if (index.depth != self.transaction_depth or index.depth == 0) return error.InvalidCheckpoint;
        defer self.transaction_depth -= 1;
        if (index.accessibility) |point| {
            self.a11y.rollback(point);
            self.a11y.endTransaction();
        }
        self.autoscroll = index.autoscroll;
        self.rendered_frame.rollbackCheckpoint(index.frame, &self.layouts) catch |err| {
            self.report(err);
            return err;
        };
    }
    pub fn commitPrepaint(self: *Window, index: PrepaintIndex) void {
        std.debug.assert(index.depth == self.transaction_depth and index.depth != 0);
        self.rendered_frame.commitCheckpoint();
        if (index.accessibility != null) self.a11y.endTransaction();
        self.transaction_depth -= 1;
    }
    pub fn requestAutoscroll(self: *Window, rect: Bounds) void {
        self.autoscroll = rect;
    }
    pub fn takeAutoscroll(self: *Window) ?Bounds {
        defer self.autoscroll = null;
        return self.autoscroll;
    }
    pub fn deferDraw(self: *Window, body: AnyElement, offset: Point, priority: usize) !void {
        _ = try self.rendered_frame.deferDraw(self, body, offset, priority, self.contentMask());
    }

    /// The scene stays readable after a failed render. A retry rebuilds the
    /// dispatch, layout and recording caches before accepting new events.
    pub fn scene(self: *const Window) *const Scene {
        return if (self.phase != .idle and self.rendered_frame.previous != null) &self.previous_scene else &self.rendered_frame.scene;
    }

    fn discardFailedFrame(self: *Window) void {
        self.dirty = true;
        self.invalid_frame = true;
        self.refreshing = true;
        if (self.element_states.phase == .drawing)
            self.element_states.abortFrame() catch unreachable;
        std.mem.swap(Scene, &self.previous_scene, &self.rendered_frame.scene);
        while (self.transaction_depth != 0) : (self.transaction_depth -= 1) {
            if (self.a11y.isActive()) self.a11y.endTransaction();
        }
        self.layout_stack.clearRetainingCapacity();
        self.tab_groups.clearRetainingCapacity();
        self.text_style_stack.clearRetainingCapacity();
        if (builtin.mode == .debug and self.state.debug_depth != 0) DebugBelow.clear(self);
        self.state.clear();
        self.element_id_stack.clear();
        self.engine.clearLayoutCache();
        self.pointer.beginFrame();
        self.autoscroll = null;
        self.layouts.finishFrame();
    }

    fn recoverFrame(self: *Window) !void {
        var next = try Frame.init(self.allocator, .init(self.allocator, &self.app.keymap, &self.app.actions), &self.element_states);
        std.mem.swap(Scene, &next.scene, &self.rendered_frame.scene);
        self.rendered_frame.deinit();
        self.rendered_frame = next;
        self.rendered_frame.dispatch_tree.global_action = self.app.windowActionListener(self);
        self.rendered_frame.bindPointer(&self.pointer.frame);
        self.invalid_frame = false;
    }

    pub fn draw(self: *Window, root_element: anytype) anyerror!*const Scene {
        const T = @TypeOf(root_element);
        const Root = struct {
            value: ?T,
            fn take(self_: *@This(), _: *Window, _: *App) T {
                defer self_.value = null;
                return self_.value.?;
            }
        };
        var owned = Root{ .value = root_element };
        const allocator = self.allocator;
        defer if (owned.value) |*v| common.drop(allocator, v);
        return self.renderImpl(&owned, Root.take);
    }

    /// Builder.call(*Window, *App) runs inside the element arena. It may
    /// return a concrete element, a component or an erased element.
    pub fn render(self: *Window, builder: anytype) anyerror!*const Scene {
        const B = @TypeOf(builder);
        const Adapter = struct {
            fn build(ptr: B, w: *Window, cx: *App) anyerror!AnyElement {
                const value = try common.unwrap(entity.invoke(ptr, .{ w, cx }));
                return E.intoAnyElement(value);
            }
        };
        return self.renderImpl(builder, Adapter.build);
    }

    fn renderImpl(self: *Window, ctx: anytype, comptime make: anytype) anyerror!*const Scene {
        if (self.phase != .idle) return error.FrameInProgress;
        var lease = public.Update.init(self);
        const result = self.renderLeased(ctx, make);
        const open = lease.finish();
        const rendered = try result;
        if (!open) return error.WindowClosed;
        return rendered;
    }

    fn renderLeased(self: *Window, ctx: anytype, comptime make: anytype) anyerror!*const Scene {
        const cx = self.app;
        if (self.invalid_frame) try self.recoverFrame();
        const live = @import("hot_reload.zig").enabled;
        if (live) {
            // Offscreen windows also need to discard cached view bodies.
            if (self.reload_revision != cx.hot_reload.revision) {
                self.refreshing = true;
                self.reload_revision = cx.hot_reload.revision;
            }
            cx.hot_reload.rendering += 1;
        }
        defer if (live) {
            cx.hot_reload.rendering -= 1;
        };
        var timing = if (profiler.enabled) try profile.Draw.begin(self) else {};
        errdefer if (profiler.enabled) timing.abort(self);
        self.phase = .callbacks;
        defer self.phase = .idle;
        self.dirty = false;
        errdefer self.dirty = true;
        self.draw_error = null;
        self.refresh_pending = false;
        if (self.host_delivered_callbacks or self.host != null) {
            // Hosted callbacks are dispatched by the frame request, never
            // as a side effect of opening a window or drawing manually.
            self.host_delivered_callbacks = false;
            if (self.host == null and self.next_frame.items.len > 0) self.markDirty();
        } else try self.runCallbacks();
        try self.interactions.pollTooltips(self, cx, .{ .nanoseconds = self.pointer.hooks.now_ns(self.pointer.hooks.context) });
        if (self.interactions.nextTooltipDeadline() != null) self.markDirty();
        self.applyDrawInvalidations();
        self.phase = .layout;
        const frame = &self.rendered_frame;
        const previous_focus = try frame.focusPath();
        defer self.allocator.free(previous_focus);
        const was_active = frame.window_active;
        var scope = elements.ElementArenaScope.enter(&self.arena);
        defer scope.deinit();
        try frame.beginFrame();
        std.mem.swap(Scene, &self.previous_scene, &frame.scene);
        var published = false;
        errdefer if (!published) self.discardFailedFrame();
        self.pointer.beginFrame();
        self.autoscroll = null;
        try self.a11y.startFrame(self.viewportSize(), self.scaleFactor());
        var access = try @import("frame_records/replay.zig").AccessScope.begin(&cx.entities);
        defer access.deinit();
        const root_size = if (inspection.enabled) self.inspector.rootSize(self) else self.viewportSize();
        if (profiler.enabled) timing.layout = self.window_profiler.now();
        var root_element = try E.intoAnyElement(try common.unwrap(make(ctx, self, cx)));
        defer root_element.deinit();
        const root_id = try root_element.requestLayout(self, cx);
        if (profiler.enabled) timing.prepaint = self.window_profiler.now();
        try self.engine.stretchAutoSizeToFill(root_id, root_size, self.scaleFactor());
        _ = try root_element.layoutAsRoot(AvailableSpace.fromSize(root_size), self, cx);
        self.phase = .prepaint;
        if (try root_element.prepaint(self, cx)) |handle| {
            var owned = handle;
            owned.deinit();
        }
        var panel: ?AnyElement = if (inspection.enabled) try self.inspector.prepaintInspector(self, cx) else null;
        defer if (panel) |*item| item.deinit();
        try frame.prepaintDeferredDraws(0, self, cx);
        const overlay_start = frame.active_deferred_draws.items.len;
        var prompt_overlay = try prompts.prepaint(self, cx);
        defer if (prompt_overlay) |*element| element.deinit();
        if (prompt_overlay == null) self.pointer.prepaintOverlay();
        try frame.prepaintDeferredDraws(overlay_start, self, cx);
        try self.pointer.finishPrepaint();
        try frame.preparePaint();
        self.sprite_options.scale_factor = self.scaleFactor();
        self.sprite_options.full_refresh = self.refreshing;
        self.sprite_painter.beginFrame(self.sprite_options);
        if (profiler.enabled) timing.paint = self.window_profiler.now();
        self.phase = .paint;
        try root_element.paint(self, cx);
        if (inspection.enabled) try self.inspector.paintInspector(&panel, self, cx);
        try frame.paintDeferredDraws(0, overlay_start, self, cx);
        if (prompt_overlay) |*element| try element.paint(self, cx) else self.pointer.paintOverlay();
        try frame.paintDeferredDraws(overlay_start, frame.active_deferred_draws.items.len, self, cx);
        if (inspection.enabled) try self.inspector.paintInspectorHitbox(self, cx);
        if (profiler.enabled) timing.finishPhases(self);
        try self.interactions.checkCallbacks();
        if (self.draw_error) |err| return err;
        if (!self.state.balanced() or self.text_style_stack.items.len != 0 or self.tab_groups.items.len != 0 or
            self.layout_stack.items.len != 0 or self.transaction_depth != 0 or self.element_id_stack.ids.items.len != 0)
            return error.UnbalancedFrame;
        var deps = try access.finish();
        defer deps.deinit(self.allocator);
        self.phase = .publishing;
        var update = try self.a11y.finishFrame(.{});
        errdefer if (update) |*tree| tree.deinit();
        if (profiler.enabled) try Overlay.paintDebugFrameOverlay(self);
        _ = try frame.finishFrame(self.pointer.active);
        try image_caches.finishFrame(self);
        try self.pointer.finishFrame();
        const routes = @import("window_context/routes.zig");
        try routes.prepareFrame(self);
        try cx.window_dependencies.replace(self.allocator, &self.invalidator, &deps);
        try routes.recordFrame(self);
        self.engine.clearDropping(frame.freed.layout_scopes.items);
        self.layouts.finishFrame();
        if (self.tree_update) |*old| old.deinit();
        self.tree_update = update;
        update = null;
        self.generation +%= 1;
        published = true;
        self.previous_scene.clear();
        const current = try frame.focusPath();
        defer self.allocator.free(current);
        const before = try self.focus_state.dispatchFocusEvents(previous_focus, was_active, current, frame.window_active);
        self.refreshing = self.refresh_pending;
        if (self.focusedId() != before) self.invalidateForRefresh();
        if (self.host) |host| host.sceneReady();
        if (profiler.enabled) try timing.end(self);
        return &frame.scene;
    }
};

test {
    _ = paint;
    _ = public;
    _ = @import("window/public/scopes.zig");
    _ = @import("window/public/lifecycle.zig");
    _ = prompts;
    _ = inspection;
    _ = overlay;
    _ = @import("window/tests.zig");
    if (profiler.enabled) _ = @import("window/profile_tests.zig");
}

test "window layout caches translations separately across nested scroll offsets and scale changes" {
    const t = std.testing;
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = text.NoopTextSystem.init();
    var system = try text.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const window = try Window.create(&app, &system, .{ .viewport = g.size(g.px(200), g.px(120)), .scale_factor = 1.25 });
    defer window.destroy();
    for ([_]f32{ 1.25, 1.25, 1, 2, 1.25 }) |scale| {
        try window.resize(window.viewportSize(), scale);
        const id = try window.engine.requestLayout(1, .{
            .size = .init(.from(g.px(34.5)), .from(g.px(7.75))),
        }, window.remSize(), scale, &.{});
        try window.computeLayout(id, layout.AvailableSpace.maxSize(), &app);
        const natural = try window.engine.layoutBounds(id, scale);
        try t.expectEqual(natural, try window.layoutBounds(id));
        for ([_]Point{
            .init(g.px(-0.0), g.px(-10.5)),
            .init(g.px(4.8), g.px(-10.5)),
            .init(g.px(4.8), g.px(17.25)),
            .init(g.px(-0.0), g.px(-10.5)),
        }) |offset| {
            try window.pushAbsoluteElementOffset(offset);
            defer window.popAbsoluteElementOffset();
            const expected = natural.add(window.pixelSnapPoint(offset));
            try t.expectEqual(expected, try window.layoutBounds(id));
            try t.expectEqual(expected, try window.layoutBounds(id));
            {
                try window.pushElementOffset(.init(g.px(-1.5), g.px(1.25)));
                defer window.popElementOffset();
                const nested = natural.add(window.pixelSnapPoint(window.elementOffset()));
                try t.expectEqual(nested, try window.layoutBounds(id));
            }
            try t.expectEqual(expected, try window.layoutBounds(id));
        }
        try t.expectEqual(natural, try window.layoutBounds(id));
        window.engine.clear();
    }
}
