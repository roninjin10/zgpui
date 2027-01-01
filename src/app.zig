//! Main-thread entity and effect runtime, a Zig rewrite of crates/gpui/src/app.rs,
//! app/context.rs and global.rs under Apache-2.0.
//!
//! App is a single owner. Use update for a transaction containing multiple
//! operations. Nested updates share the outer FIFO. Handles passed into a
//! callback are borrowed. Clone a handle before storing it. Subscription
//! callbacks are owned on successful registration, pointers are borrowed.
//! A fallible callback can report a failure without aborting delivery to
//! unrelated listeners. Call checkEffects after a transaction to retrieve it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const e = @import("entity.zig");
const sub = @import("subscription.zig");
const focus = @import("focus.zig");
const p = @import("platform.zig");
const t = p.types;
const clip = @import("clipboard.zig");
const keys = @import("keystroke.zig");
const pointer = @import("window_pointer.zig");
const CursorStyle = @import("style.zig").CursorStyle;
const executor = @import("executor.zig");
const lifecycle = @import("application/events.zig");
const routes = @import("window_context/routes.zig");
const wc = @import("window_context.zig");
const hooks = @import("app/context_hooks.zig");
const application = @import("application.zig");
const profiler = @import("profiler.zig");
const invalidations = @import("app/invalidations.zig");
pub const WindowInvalidator = invalidations.WindowInvalidator;
const Arena = @import("arena.zig").Arena;
const Action = @import("action.zig").Action;
const cell_types = @import("app/cell.zig");
pub const AsyncApp = cell_types.AsyncApp;
pub const ApplicationHandle = cell_types.ApplicationHandle;
pub const AppAccessError = cell_types.AppAccessError;
pub const SystemWindowTab = @import("application/tabs.zig").SystemWindowTab;
pub const SystemWindowTabController = @import("application/tabs.zig").SystemWindowTabController;
pub const BorrowConflict = cell_types.BorrowConflict;
const dispatch = @import("key_dispatch.zig");
const GlobalActions = @import("app/actions.zig").Listeners;
const registry_api = @import("action_registry.zig");
const ActionRegistry = @import("action.zig").ActionRegistry;
const Keymap = @import("keymap.zig").Keymap;
const EntityId = e.EntityId;
const Entity = e.Entity;
const TypeId = e.TypeId;
const Token = *const u8;
const Subscription = sub.Subscription;
const invoke = e.invoke;

fn Result(comptime R: type) type {
    const E = e.AccessError;
    return switch (@typeInfo(R)) {
        .error_union => |info| (E || info.error_set)!info.payload,
        else => E!R,
    };
}

fn unwrap(result: anytype) switch (@typeInfo(@TypeOf(result))) {
    .error_union => @TypeOf(result),
    else => error{}!@TypeOf(result),
} {
    return result;
}

fn drop(allocator: Allocator, value: anytype) void {
    const T = @TypeOf(value.*);
    if (comptime std.meta.hasFn(T, "deinit")) {
        if (comptime @typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
            value.deinit(allocator)
        else
            value.deinit();
    }
}

const Kind = enum { observe, subscribe, global, created, release, deferred };
const Event = struct { emitter: EntityId, token: Token, data: *const anyopaque };
const Signal = union(Kind) {
    observe,
    subscribe: Event,
    global,
    created: *const e.AnyEntity,
    release: *e.EntityValue,
    deferred,
};
const Effect = union(enum) {
    refresh,
    notify: EntityId,
    emit: Event,
    global: Token,
    activate: sub.Activation,
    created: e.AnyEntity,
    deferred: Listener,

    fn deinit(self: *Effect) void {
        switch (self.*) {
            .created => |*v| v.deinit(),
            .deferred => |*v| v.deinit(),
            .activate => |*v| v.deinit(),
            else => {},
        }
    }
};

const Delivery = struct {
    app: *App,
    signal: Signal,

    fn visit(self: Delivery, listener: *Listener) bool {
        return listener.call(listener.ptr, self.app, self.signal) catch |err| {
            self.app.recordEffectError(err);
            return true;
        };
    }
};

const Listener = struct {
    ptr: *anyopaque,
    allocator: Allocator,
    call: *const fn (*anyopaque, *App, Signal) anyerror!bool,
    destroy: *const fn (Allocator, *anyopaque, bool) void,

    pub fn deinit(self: *Listener) void {
        self.destroy(self.allocator, self.ptr, true);
    }

    // Failed registration leaves user-supplied state with the caller.
    fn cancel(self: Listener) void {
        self.destroy(self.allocator, self.ptr, false);
    }

    fn forEntity(a: Allocator, comptime kind: Kind, comptime Owner: type, owner: *const Entity(Owner), comptime T: type, target: ?*const Entity(T), comptime E: type, comptime self_only: bool, callback: anytype) !Listener {
        const F = @TypeOf(callback);
        const function = @typeInfo(F) == .@"fn";
        const has_target = (kind == .observe or kind == .subscribe) and !self_only;
        const State = struct {
            weak: e.WeakEntity(Owner),
            target: if (has_target) e.WeakEntity(T) else void,
            handler: if (function) void else F,

            fn destroy(allocator: Allocator, ptr: *anyopaque, owned: bool) void {
                const state: *@This() = @ptrCast(@alignCast(ptr));
                state.weak.deinit();
                if (has_target) state.target.deinit();
                if (owned and !function) drop(allocator, &state.handler);
                allocator.destroy(state);
            }

            fn run(ptr: *anyopaque, app: *App, signal: Signal) anyerror!bool {
                const state: *@This() = @ptrCast(@alignCast(ptr));
                if (kind == .subscribe and signal.subscribe.token != TypeId.of(E).token) return true;
                var handle = (try state.weak.upgrade()) orelse return false;
                defer handle.deinit();
                var observed = if (has_target) (try state.target.upgrade()) orelse return false else {};
                defer if (has_target) observed.deinit();
                const f = if (function) callback else if (@typeInfo(F) == .pointer) state.handler else &state.handler;
                var lease = try app.entities.tryLease(&handle);
                defer app.entities.endLease(&lease);
                var cx = Context(Owner){ .app = app, .handle = &handle };
                const args = .{lease.getMut()} ++ (if (has_target) .{&observed} else .{});
                switch (kind) {
                    .subscribe => {
                        const event: *const E = @ptrCast(@alignCast(signal.subscribe.data));
                        try unwrap(invoke(f, args ++ .{ event, &cx }));
                    },
                    .observe, .global, .deferred => try unwrap(invoke(f, args ++ .{&cx})),
                    .release => try unwrap(invoke(f, args ++ .{ signal.release.downcast(T).?, &cx })),
                    .created => unreachable,
                }
                return true;
            }
        };
        const state = try a.create(State);
        state.* = .{
            .weak = owner.downgrade(),
            .target = if (has_target) target.?.downgrade() else {},
            .handler = if (function) {} else callback,
        };
        return .{ .ptr = state, .allocator = a, .call = State.run, .destroy = State.destroy };
    }

    fn bind(allocator: Allocator, comptime kind: Kind, comptime T: type, comptime E: type, target: ?*const Entity(T), callback: anytype) !Listener {
        const F = @TypeOf(callback);
        const function = @typeInfo(F) == .@"fn";
        const State = struct {
            weak: if (kind == .observe or kind == .subscribe) e.WeakEntity(T) else void,
            handler: if (function) void else F,

            fn destroy(a: Allocator, ptr: *anyopaque, owned: bool) void {
                const state: *@This() = @ptrCast(@alignCast(ptr));
                if (kind == .observe or kind == .subscribe) state.weak.deinit();
                if (owned and !function) drop(a, &state.handler);
                a.destroy(state);
            }

            fn run(ptr: *anyopaque, app: *App, signal: Signal) anyerror!bool {
                const state: *@This() = @ptrCast(@alignCast(ptr));
                const f = if (function) callback else if (@typeInfo(F) == .pointer) state.handler else &state.handler;
                switch (kind) {
                    .observe, .subscribe => {
                        if (kind == .subscribe and signal.subscribe.token != TypeId.of(E).token) return true;
                        var handle = (try state.weak.upgrade()) orelse return false;
                        defer handle.deinit();
                        if (kind == .observe) {
                            try unwrap(invoke(f, .{ &handle, app }));
                        } else {
                            const event: *const E = @ptrCast(@alignCast(signal.subscribe.data));
                            try unwrap(invoke(f, .{ &handle, event, app }));
                        }
                    },
                    .global, .deferred => try unwrap(invoke(f, .{app})),
                    .release => try unwrap(invoke(f, .{ signal.release.downcast(T).?, app })),
                    .created => {
                        const handle = Entity(T){ .any_entity = signal.created.* };
                        var lease = try app.entities.tryLease(&handle);
                        defer app.entities.endLease(&lease);
                        var cx = Context(T){ .app = app, .handle = &handle };
                        const owner = routes.creation(app, handle.entityId());
                        const host = if (owner != null and !owner.?.busy) owner else null;
                        if (host) |h| h.busy = true;
                        defer if (host) |h| h.leave();
                        const previous = app.window_routes.inserting;
                        defer app.window_routes.inserting = previous;
                        app.window_routes.inserting = if (host) |h| h.id else null;
                        const window: ?*@import("window.zig").Window = if (host) |h| h.window else null;
                        try unwrap(invoke(f, .{ lease.getMut(), window, &cx }));
                    },
                }
                return true;
            }
        };
        const state = try allocator.create(State);
        state.* = .{
            .weak = if (kind == .observe or kind == .subscribe) target.?.downgrade() else {},
            .handler = if (function) {} else callback,
        };
        return .{ .allocator = allocator, .ptr = state, .call = State.run, .destroy = State.destroy };
    }
};

const EntityListeners = sub.SubscriberSet(EntityId, Listener);
const TypeListeners = sub.SubscriberSet(Token, Listener);

pub const App = struct {
    const reload = @import("hot_reload.zig");
    const prompts = @import("window/prompt.zig");
    pub const setPromptBuilder = prompts.setPromptBuilder;
    pub const resetPromptBuilder = prompts.resetPromptBuilder;
    pub const setInspectorRenderer = @import("inspector.zig").setInspectorRenderer;
    pub const registerInspectorElement = @import("inspector.zig").registerInspectorElement;

    allocator: Allocator,
    io: std.Io,
    hot_reload: reload.State = if (reload.enabled) .{} else {},
    /// Points at the innermost synchronous input or command dispatch.
    active_propagation: ?*bool = null,
    profile_action: ?struct { window: *@import("window.zig").Window, command: Action } = null,
    foreground_journal: if (profiler.enabled) profiler.journal.ForegroundJournal else void,
    hang_monitor: if (profiler.enabled) profiler.hang.HangMonitor else void = if (profiler.enabled) .{} else {},
    hang_flush_requested: bool = false,
    cell: ?*cell_types.Cell = null,
    entities: e.EntityMap,
    focus_registry: focus.FocusRegistry,
    drag: pointer.DragState = .{},
    prompt_builder: ?prompts.PromptBuilder = .default,
    runtime: ?*application.Runtime = null,
    text_rendering: @import("font.zig").TextRenderingMode = .platform_default,
    app_name: ?[]const u8 = null,
    cursor_hide_mode: @import("window_keyboard.zig").CursorHideMode = .default,
    window_dependencies: invalidations.Dependencies = .{},
    window_routes: routes.Routes = .{},

    image_windows: @import("image_cache.zig").Windows = .{},
    actions: ActionRegistry,
    global_actions: GlobalActions = .{},
    keymap: Keymap,
    event_arena: Arena,
    observers: EntityListeners,
    event_listeners: EntityListeners,
    release_listeners: EntityListeners,
    new_observers: TypeListeners,
    global_observers: TypeListeners,
    globals: std.AutoHashMapUnmanaged(Token, e.EntityValue) = .empty,
    pending: std.Deque(Effect) = .empty,
    notifications: std.AutoHashMapUnmanaged(EntityId, void) = .empty,
    global_notifications: std.AutoHashMapUnmanaged(Token, void) = .empty,
    depth: usize = 0,
    effect_error: ?anyerror = null,

    pub fn init(allocator: Allocator, io: std.Io) !App {
        return initWithOptions(allocator, io, .{});
    }

    pub fn initWithOptions(a: Allocator, io: std.Io, options: e.Options) !App {
        var registry = try focus.FocusRegistry.init(a, io);
        errdefer registry.deinit();
        var entities = try e.EntityMap.initWithOptions(a, io, options);
        errdefer entities.deinit();
        var actions = try ActionRegistry.init(a);
        errdefer actions.deinit();
        var events = try Arena.init(a, 1024 * 1024);
        errdefer events.deinit();
        var observers = try EntityListeners.init(a);
        errdefer observers.deinit();
        var listeners = try EntityListeners.init(a);
        errdefer listeners.deinit();
        var releases = try EntityListeners.init(a);
        errdefer releases.deinit();
        var news = try TypeListeners.init(a);
        errdefer news.deinit();
        var journal = if (profiler.enabled) try profiler.journal.installForegroundJournal(a, profiler.systemClock(io)) else {};
        errdefer if (profiler.enabled) journal.deinit();
        return .{
            .allocator = a,
            .io = io,
            .entities = entities,
            .focus_registry = registry,
            .actions = actions,
            .keymap = Keymap.init(a),
            .event_arena = events,
            .observers = observers,
            .event_listeners = listeners,
            .release_listeners = releases,
            .new_observers = news,
            .foreground_journal = journal,
            .global_observers = try TypeListeners.init(a),
        };
    }

    /// Retains the foreground stream. Release the returned clone with deinit.
    /// The first App's allocator and clock must outlive all thread-local
    /// users sharing this journal, including monitors and retained handles.
    pub fn foregroundJournal(self: *const App) profiler.journal.ForegroundJournal {
        return self.foreground_journal.clone();
    }

    /// Start one native monitor. The callback context and the thread-safe
    /// allocator must live through the final flush and join in App.deinit.
    pub fn startHangMonitor(self: *App, config: profiler.hang.HangMonitorConfig, context: anytype, comptime on_poll: fn (@TypeOf(context), profiler.hang.HangMonitorPoll) void) !void {
        if (!profiler.enabled) return error.Unsupported;
        try self.hang_monitor.start(self.allocator, self.io, self.foreground_journal, config, context, on_poll);
    }

    /// Handles share one generational registry across all app windows.
    pub fn focusHandle(self: *App) !focus.FocusHandle {
        return self.focus_registry.allocate();
    }

    pub fn focusHandleForId(self: *const App, id: focus.FocusId) ?focus.FocusHandle {
        return self.focus_registry.get(id);
    }
    pub fn weakFocusHandle(self: *const App, id: focus.FocusId) focus.WeakFocusHandle {
        return self.focus_registry.weak(id);
    }
    pub fn refCountsDropHandle(self: *const App) e.RefCountsDropHandle {
        return self.entities.refCountsDropHandle();
    }
    pub fn leakDetectorSnapshot(self: *const App) !e.LeakDetectorSnapshot {
        return self.entities.leakDetectorSnapshot();
    }
    pub fn assertNoNewLeaks(self: *const App, snapshot: *const e.LeakDetectorSnapshot) void {
        self.entities.assertNoNewLeaks(snapshot);
    }

    pub fn deinit(self: *App) void {
        std.debug.assert(self.depth == 0);
        if (profiler.enabled) {
            // Requests already queued are completed before the monitor exits.
            if (!self.hang_flush_requested) {
                if (self.hang_monitor.requestFlush() catch null) |receipt| {
                    var pending = receipt;
                    pending.deinit();
                }
            }
            self.hang_monitor.deinit();
        }
        const a = self.allocator;
        var guard = self.entities.refCountsDropHandle();
        defer guard.deinit();
        // Drain user-owned globals while notification storage is still valid.
        // Do not dispatch queued observers during final teardown.
        while (true) {
            while (self.pending.popFront()) |item| {
                var effect = item;
                effect.deinit();
            }
            if (self.globals.count() == 0) break;
            self.clearGlobals();
        }
        self.pending.deinit(a);
        self.event_arena.deinit();
        self.notifications.deinit(a);
        self.global_notifications.deinit(a);
        self.observers.deinit();
        self.event_listeners.deinit();
        self.release_listeners.deinit();
        self.new_observers.deinit();
        self.global_observers.deinit();
        self.drag.deinit();
        self.resetPromptBuilder();
        self.globals.deinit(a);
        self.keymap.deinit();
        self.global_actions.deinit(a);
        self.actions.deinit();
        self.entities.deinit();
        self.focus_registry.deinit();
        self.window_dependencies.deinit(a);
        self.window_routes.deinit(a);
        self.image_windows.deinit(a);
        if (reload.enabled) self.hot_reload.deinit();
        if (profiler.enabled) self.foreground_journal.deinit();
        self.* = undefined;
    }

    pub fn recordEffectError(self: *App, err: anyerror) void {
        if (self.effect_error == null) self.effect_error = err;
    }

    /// Returns and clears the first deferred failure since the last check.
    pub fn checkEffects(self: *App) anyerror!void {
        const err = self.effect_error orelse return;
        self.effect_error = null;
        return err;
    }

    /// Available inside ApplicationHandle callbacks. A stack-allocated App
    /// has no stable address and cannot be retained by asynchronous code.
    pub fn toAsync(self: *const App) AsyncApp {
        return (self.cell orelse @panic("use ApplicationHandle for asynchronous access")).toAsync();
    }

    /// Borrow the currently installed providers. Clone before retaining.
    pub fn fetchAsset(self: *App, comptime A: type, source: *const A.Source) anyerror!?A.Output {
        return @import("asset_cache.zig").fetchAsset(A, source, self);
    }
    pub fn hasAsset(self: *const App, comptime A: type, source: *const A.Source) bool {
        return @import("asset_cache.zig").hasAsset(A, source, self);
    }
    pub fn removeAsset(self: *App, comptime A: type, source: *const A.Source) !void {
        try @import("asset_cache.zig").removeAsset(A, source, self);
    }
    pub fn dropImage(self: *App, image: *const @import("assets.zig").RenderImage, current_window: ?*@import("window.zig").Window) void {
        @import("image_cache.zig").dropImage(image, current_window, self);
    }

    pub fn assetSource(self: *const App) @import("assets.zig").AssetSource {
        return self.global(@import("image_loader.zig").Services).asset_source;
    }
    pub fn imageDecoder(self: *const App) @import("assets.zig").ImageDecoder {
        return self.global(@import("image_loader.zig").Services).decoder;
    }
    pub fn fileSystem(self: *const App) ?@import("file_system.zig").FileSystem {
        return self.global(@import("image_loader.zig").Services).file_system;
    }
    pub fn httpClient(self: *const App) ?@import("http_client.zig").HttpClient {
        return self.global(@import("image_loader.zig").Services).http_client;
    }
    pub fn svgRenderer(self: *const App) *const @import("svg_renderer.zig").SvgRenderer {
        return &self.global(@import("svg.zig").SvgServices).renderer;
    }
    pub fn initColors(self: *App) !void {
        try self.setGlobal(@import("colors.zig").GlobalColors{});
    }
    pub fn defaultColors(self: *const App) *const @import("colors.zig").Colors {
        return @import("colors.zig").defaultColors(self);
    }

    /// Replace both consumers together. Submitted jobs retain their own copies.
    pub fn setFileSystem(self: *App, provider: ?@import("file_system.zig").FileSystem) !void {
        const images = try self.globalMut(@import("image_loader.zig").Services);
        const svg = try self.globalMut(@import("svg.zig").SvgServices);
        var image_files = images.file_system;
        var svg_files = svg.file_system;
        images.file_system = if (provider) |files| files.clone() else null;
        svg.file_system = if (provider) |files| files.clone() else null;
        if (image_files) |*files| files.deinit();
        if (svg_files) |*files| files.deinit();
    }

    /// Install only after all allocations succeed. Release the old providers
    /// after publishing every replacement, in case an owner runs user code.
    pub fn setAssetSource(self: *App, source: @import("assets.zig").AssetSource) !void {
        const images = try self.globalMut(@import("image_loader.zig").Services);
        const svg = try self.globalMut(@import("svg.zig").SvgServices);
        var copy = svg.*;
        copy.renderer.asset_source = source;
        const adapter = try copy.imageRenderer();
        var old_adapter = images.svg_renderer;
        var old_svg = svg.renderer.asset_source;
        var old_images = images.asset_source;
        svg.renderer.asset_source = source.clone();
        images.asset_source = source.clone();
        images.svg_renderer = adapter;
        if (old_adapter) |*previous| previous.deinit();
        old_svg.deinit();
        old_images.deinit();
    }
    pub fn setHttpClient(self: *App, client: ?@import("http_client.zig").HttpClient) !void {
        const services = try self.globalMut(@import("image_loader.zig").Services);
        const replacement = if (client) |provider| provider.clone() else null;
        var old = services.http_client;
        services.http_client = replacement;
        if (old) |*previous| previous.deinit();
    }
    pub fn setImageDecoder(self: *App, decoder: @import("assets.zig").ImageDecoder) !void {
        const services = try self.globalMut(@import("image_loader.zig").Services);
        const replacement = decoder.clone();
        var old = services.decoder;
        services.decoder = replacement;
        old.deinit();
    }

    /// A borrowed native backend for platform-specific capabilities.
    pub fn platform(self: *const App) @import("platform.zig").Platform {
        return (self.runtime orelse @panic("a hosted application is required")).platform;
    }

    /// The application retains its foreground session. The background executor returned here belongs to the caller.
    pub fn backgroundExecutor(self: *const App) executor.BackgroundExecutor {
        return self.platform().backgroundExecutor();
    }

    /// Windowing requests may complete asynchronously. A queried environment borrows its platform.
    pub fn platformInfo(self: *const App) t.PlatformInfo {
        return self.platform().platformInfo();
    }
    pub fn compositorName(self: *const App) []const u8 {
        return self.platform().compositorName();
    }
    pub const debugState = @import("app/diagnostics.zig").debugState;

    pub fn graphicalEnvironment(self: *const App) ?t.GraphicalEnvironment {
        return self.platform().graphicalEnvironment();
    }
    pub fn requestWindowing(self: *const App, request: t.WindowingRequest) p.ResultTask {
        if (self.runtime) |rt| if (rt.opening != null or rt.windows.count() != 0) return .ready(error.WindowsOpen);
        return self.platform().requestWindowing(request);
    }
    pub fn setActivationPolicy(self: *const App, policy: t.ActivationPolicy) void {
        return self.platform().setActivationPolicy(policy);
    }
    pub fn hide(self: *const App) void {
        return self.platform().hide();
    }
    pub fn hideOtherApps(self: *const App) void {
        return self.platform().hideOtherApps();
    }
    pub fn unhideOtherApps(self: *const App) void {
        return self.platform().unhideOtherApps();
    }

    /// Display handles and the display slice are borrowed. Clone before saving one across display changes.
    pub fn displays(self: *const App) []const p.PlatformDisplay {
        return self.platform().displays();
    }
    pub fn primaryDisplay(self: *const App) ?p.PlatformDisplay {
        return self.platform().primaryDisplay();
    }

    /// Window appearance and text defaults follow the native application settings.
    pub fn windowAppearance(self: *const App) t.WindowAppearance {
        return self.platform().windowAppearance();
    }
    pub fn setWindowAppearance(self: *const App, appearance: ?t.WindowAppearance) void {
        return self.platform().setWindowAppearance(appearance);
    }
    pub fn buttonLayout(self: *const App) ?t.WindowButtonLayout {
        return self.platform().buttonLayout();
    }
    pub fn textScaleFactor(self: *const App) f32 {
        return self.platform().textScaleFactor();
    }
    pub fn keyboardLayout(self: *const App) keys.PlatformKeyboardLayout {
        return self.platform().keyboardLayout();
    }
    pub fn keyboardMapper(self: *const App) keys.PlatformKeyboardMapper {
        return self.platform().keyboardMapper();
    }
    pub fn isCursorVisible(self: *const App) bool {
        return self.platform().isCursorVisible();
    }
    pub fn shouldAutoHideScrollbars(self: *const App) bool {
        return self.platform().shouldAutoHideScrollbars();
    }

    /// Own the activity guard or task until the requested activity ends.
    pub fn thermalState(self: *const App) t.ThermalState {
        return self.platform().thermalState();
    }
    pub fn powerMode(self: *const App) t.PowerMode {
        const rt = self.runtime orelse @panic("a hosted application is required");
        // A backend can report power state without supporting callbacks.
        return if (rt.events.observesPower()) rt.power_mode else rt.platform.powerMode();
    }
    pub fn preventAppNap(self: *const App, reason: []const u8) t.ActivityGuard {
        return self.platform().preventAppNap(reason);
    }
    pub fn preventIdleSleep(self: *const App, reason: []const u8) p.ActivityTask {
        return self.platform().preventIdleSleep(reason);
    }

    /// Reads return owned data. A write consumes the clipboard item.
    pub fn readClipboard(self: *const App, kind: clip.ClipboardKind) ?clip.ClipboardItem {
        return self.platform().readClipboard(kind);
    }
    pub fn readClipboardAsync(self: *const App, kind: clip.ClipboardKind) p.ClipboardTask {
        return self.platform().readClipboardAsync(kind);
    }
    pub fn writeClipboard(self: *const App, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
        return self.platform().writeClipboard(kind, item);
    }

    // Compatibility methods select the same target-specific clipboard kinds
    // as the deprecated app.rs entry points.
    pub fn readFromClipboard(self: *const App) ?clip.ClipboardItem {
        return self.readClipboard(.standard);
    }
    pub fn readFromClipboardAsync(self: *const App) p.ClipboardTask {
        return self.readClipboardAsync(.standard);
    }
    pub fn writeToClipboard(self: *const App, item: clip.ClipboardItem) void {
        self.writeClipboard(.standard, item);
    }
    pub const readFromPrimary = if (@hasField(clip.ClipboardKind, "primary")) Compat.readPrimary else {};
    pub const writeToPrimary = if (@hasField(clip.ClipboardKind, "primary")) Compat.writePrimary else {};
    pub const readFromFindPasteboard = if (@hasField(clip.ClipboardKind, "find")) Compat.readFind else {};
    pub const writeToFindPasteboard = if (@hasField(clip.ClipboardKind, "find")) Compat.writeFind else {};
    const Compat = struct {
        fn readPrimary(self: *const App) ?clip.ClipboardItem {
            return self.readClipboard(.primary);
        }
        fn writePrimary(self: *const App, item: clip.ClipboardItem) void {
            self.writeClipboard(.primary, item);
        }
        fn readFind(self: *const App) ?clip.ClipboardItem {
            return self.readClipboard(.find);
        }
        fn writeFind(self: *const App, item: clip.ClipboardItem) void {
            self.writeClipboard(.find, item);
        }
    };

    /// Arguments are borrowed for submission. Results belong to the caller.
    pub fn writeCredentials(self: *const App, key: []const u8, username: []const u8, password: []const u8) p.ResultTask {
        return self.platform().writeCredentials(key, username, password);
    }
    pub fn writeCredentialsIfNotExists(self: *const App, key: []const u8, username: []const u8, password: []const u8) p.AtomicWriteTask {
        return self.platform().writeCredentialsIfNotExists(key, username, password);
    }
    pub fn readCredentials(self: *const App, key: []const u8) p.CredentialsTask {
        return self.platform().readCredentials(key);
    }
    pub fn deleteCredentials(self: *const App, key: []const u8) p.ResultTask {
        return self.platform().deleteCredentials(key);
    }

    /// Open and reveal operations go through the application's platform.
    pub fn openUrl(self: *const App, url: []const u8) void {
        return self.platform().openUrl(url);
    }
    pub fn registerUrlScheme(self: *const App, url: []const u8) p.ResultTask {
        return self.platform().registerUrlScheme(url);
    }
    pub fn appPath(self: *const App) anyerror!p.Path {
        return self.platform().appPath();
    }
    pub fn pathForAuxiliaryExecutable(self: *const App, name: []const u8) anyerror!p.Path {
        return self.platform().pathForAuxiliaryExecutable(name);
    }
    pub fn promptForPaths(self: *const App, options: t.PathPromptOptions) p.PathsTask {
        return self.platform().promptForPaths(options);
    }
    pub fn promptForNewPath(self: *const App, directory: []const u8, suggested_name: ?[]const u8) p.NewPathTask {
        return self.platform().promptForNewPath(directory, suggested_name);
    }
    pub fn canSelectMixedFilesAndDirs(self: *const App) bool {
        return self.platform().canSelectMixedFilesAndDirs();
    }
    pub fn revealPath(self: *const App, path: []const u8) void {
        return self.platform().revealPath(path);
    }
    pub fn openWithSystem(self: *const App, path: []const u8) void {
        return self.platform().openWithSystem(path);
    }
    pub fn addRecentDocument(self: *const App, path: []const u8) void {
        return self.platform().addRecentDocument(path);
    }

    /// The platform borrows menu items and takes ownership of jump list entries.
    pub fn performDockMenuAction(self: *const App, action: usize) void {
        return self.platform().performDockMenuAction(action);
    }
    pub fn updateJumpList(self: *const App, menus: []const t.MenuItem, entries: p.JumpList) p.JumpListTask {
        return self.platform().updateJumpList(menus, entries);
    }

    /// Set an application identity before submitting native notifications.
    pub fn setAppIdentity(self: *const App, identifier: []const u8, name: []const u8) void {
        return self.platform().setAppIdentity(identifier, name);
    }
    pub fn showSystemNotification(self: *const App, notification: t.SystemNotification) void {
        return self.platform().showSystemNotification(notification);
    }
    pub fn dismissSystemNotification(self: *const App, tag: []const u8) executor.Task(void) {
        return self.platform().dismissSystemNotification(tag);
    }

    /// The current subscription owns the callback. A later registration
    /// replaces it. Reports borrow the graphemes until the callback returns.
    pub const onMissingGlyphs = @import("application/glyphs.zig").listen;

    /// Borrowed from the application's pinned runtime.
    pub fn foregroundExecutor(self: *const App) executor.ForegroundExecutor {
        return self.runtime.?.foreground;
    }

    pub fn textSystem(self: *const App) *@import("text_system.zig").TextSystem {
        return &self.runtime.?.text_system;
    }

    /// Move an existing future or a closure receiving *AsyncApp. The
    /// foreground task owns the supplied value on successful submission.
    pub const spawn = @import("app/tasks.zig").spawn;
    pub const spawnWithPriority = @import("app/tasks.zig").spawnWithPriority;

    pub fn isTest(self: *const App) bool {
        const rt = self.runtime orelse return false;
        const background = rt.foreground.backgroundExecutor();
        defer background.deinit();
        return background.isTest();
    }

    pub fn setQuitMode(self: *App, mode: application.QuitMode) void {
        self.runtime.?.quit_mode = mode;
    }
    pub fn disableAccessibility(self: *App) void {
        self.runtime.?.accessibility_force_disabled = true;
    }

    /// Name storage must remain valid for the application's lifetime.
    pub fn setName(self: *App, comptime value: []const u8) void {
        self.app_name = value;
    }
    pub fn getName(self: *const App) ?[]const u8 {
        return self.app_name;
    }

    pub fn findDisplay(self: *const App, id: t.DisplayId) ?p.PlatformDisplay {
        for (self.displays()) |screen| if (screen.id() == id) return screen;
        return null;
    }
    pub fn activeDisplay(self: *const App) ?p.PlatformDisplay {
        const rt = self.runtime orelse return null;
        const id = rt.platform.activeWindow() orelse return null;
        var opening = rt.opening;
        while (opening) |entry| : (opening = entry.previous) {
            if (entry.id == id) return self.findDisplay(entry.display_id orelse return null);
        }
        const host = rt.lookup(id) orelse return null;
        return self.findDisplay(host.window.displayId() orelse return null);
    }

    /// Return the native front-to-back order, omitting closed or foreign
    /// windows. Null means that the compositor cannot report the order.
    pub fn windowStack(self: *const App, a: Allocator) !?[]application.AnyWindowHandle {
        const rt = self.runtime orelse return null;
        const ids = rt.platform.windowStack() orelse return null;
        var handles: std.ArrayList(application.AnyWindowHandle) = .empty;
        errdefer handles.deinit(a);
        try handles.ensureTotalCapacity(a, ids.len);
        for (ids) |id| if (rt.lookup(id)) |host| handles.appendAssumeCapacity(host.handle());
        return try handles.toOwnedSlice(a);
    }

    pub fn hasActiveDrag(self: *const App) bool {
        return self.drag.hasActiveDrag();
    }
    pub fn activeDragCursorStyle(self: *const App) ?CursorStyle {
        return self.drag.activeDragCursorStyle();
    }
    /// Borrowed until the active drag changes. Clone for longer use.
    pub fn activeDragValue(self: *const App) ?pointer.DragValue {
        return self.drag.activeDragValue();
    }
    pub fn startLocalDrag(self: *App, drag: pointer.AnyDrag) void {
        self.drag.startLocalDrag(drag);
    }
    pub fn stopActiveDrag(self: *App, window: *@import("window.zig").Window) bool {
        if (window.app != self) return false;
        return self.drag.stopActiveDrag(&window.pointer);
    }
    pub fn setActiveDragCursorStyle(self: *App, style: CursorStyle, window: *@import("window.zig").Window) bool {
        if (window.app != self) return false;
        return self.drag.setActiveDragCursorStyle(style, &window.pointer);
    }

    pub fn cursorHideMode(self: *const App) @import("window_keyboard.zig").CursorHideMode {
        return self.cursor_hide_mode;
    }
    pub fn setCursorHideMode(self: *App, policy: @import("window_keyboard.zig").CursorHideMode) void {
        self.cursor_hide_mode = policy;
        const rt = self.runtime orelse return;
        for (rt.windows.values()) |host| host.window.keyboard.cursor_hide_mode = policy;
    }
    pub fn textRenderingMode(self: *const App) @import("font.zig").TextRenderingMode {
        return self.text_rendering;
    }
    pub fn setTextRenderingMode(self: *App, mode: @import("font.zig").TextRenderingMode) void {
        if (self.text_rendering == mode) return;
        self.text_rendering = mode;
        const rt = self.runtime orelse return;
        for (rt.windows.values()) |host| {
            host.window.sprite_options.text_rendering_mode = mode;
            host.window.refresh();
        }
    }

    pub const observeReleaseIn = hooks.observeReleaseIn;
    pub const withWindow = wc.withWindow;
    pub const ensureWindow = wc.ensureWindow;

    pub const openWindowTask = @import("app/tasks.zig").openWindowTask;

    /// Immediate variant for borrowed root builders.
    pub fn openWindow(self: *App, options: @import("platform_types.zig").WindowOptions, builder: anytype) anyerror!application.WindowHandle(application.RootType(@TypeOf(builder))) {
        const runtime = self.runtime orelse return error.NoApplication;
        return runtime.open(options, builder);
    }

    pub fn windows(self: *const App, allocator: Allocator) ![]application.AnyWindowHandle {
        const runtime = self.runtime orelse return allocator.alloc(application.AnyWindowHandle, 0);
        var count: usize = 0;
        for (runtime.windows.values()) |host| {
            if (!host.closing) count += 1;
        }
        const result = try allocator.alloc(application.AnyWindowHandle, count);
        var i: usize = 0;
        for (runtime.windows.values()) |host| {
            if (host.closing) continue;
            result[i] = host.handle();
            i += 1;
        }
        return result;
    }

    pub fn activeWindow(self: *const App) ?application.AnyWindowHandle {
        const runtime = self.runtime orelse return null;
        return (runtime.active() orelse return null).handle();
    }

    pub fn clearPendingKeystrokes(self: *App) void {
        const rt = self.runtime orelse return;
        self.startUpdate();
        defer self.finishUpdate();
        for (rt.windows.values()) |host| if (!host.closing) host.window.keyboard.clearPendingKeystrokes();
    }

    /// Copies the menu tree. The supplied menus remain owned by the caller.
    pub fn setMenus(self: *App, menus: []const @import("menu.zig").Menu) !void {
        const rt = self.runtime orelse return error.NoApplication;
        try rt.menus.set(self, menus);
    }

    /// Borrowed until setMenus or application shutdown.
    pub fn getMenus(self: *const App) ?[]const @import("menu.zig").Menu {
        const rt = self.runtime orelse return null;
        return rt.menus.items;
    }

    pub fn setDockMenu(self: *App, items: []const @import("menu.zig").MenuItem) void {
        if (self.runtime) |rt| rt.platform.setDockMenu(items, &self.keymap);
    }

    /// Preserve FIFO ordering with entity, global and deferred callbacks.
    /// Direct callers outside a hosted update still get a complete transaction.
    pub fn refreshWindows(self: *App) void {
        if (self.runtime == null) return;
        self.startUpdate();
        defer self.finishUpdate();
        self.pending.pushBack(self.allocator, .refresh) catch |err| self.recordEffectError(err);
    }

    fn applyRefresh(self: *App) void {
        const rt = self.runtime orelse return;
        var cursor: usize = 0;
        while (cursor < rt.windows.count()) {
            const host = rt.windows.values()[cursor];
            cursor += 1;
            if (host.closing) continue;
            const id = host.id;
            const busy = host.busy;
            host.busy = true;
            host.window.invalidateForRefresh();
            if (!busy) host.leave();
            // Native scheduling can close windows or grow the registry.
            cursor = if (rt.windows.getIndex(id)) |i| i + 1 else 0;
        }
    }

    /// A window under a mutable update is unavailable for a view lookup.
    pub fn isReadWithoutView(self: *const App, id: EntityId) bool {
        const readers = self.window_dependencies.entries.get(id) orelse return false;
        const rt = self.runtime orelse return readers.items.len != 0;
        var found: usize = 0;
        for (rt.windows.values()) |host| {
            if (!host.window.invalidator.tracked.contains(id)) continue;
            if (host.busy or !host.window.wasViewRendered(id)) return true;
            found += 1;
        }
        return found != readers.items.len;
    }

    pub fn activate(self: *App, ignoring_other_apps: bool) void {
        if (self.runtime) |runtime| runtime.platform.activate(ignoring_other_apps);
    }

    pub const restart = lifecycle.restart;
    pub const setRestartPath = lifecycle.setRestartPath;
    pub const setRestartArguments = lifecycle.setRestartArguments;

    pub fn knowsDisplay(self: *const App, id: t.DisplayId) bool {
        const rt = self.runtime orelse return false;
        for (rt.events.displays) |item| if (item.id == id) return true;
        return false;
    }
    pub fn displayRefreshInterval(self: *const App, id: t.DisplayId) ?std.Io.Duration {
        const rt = self.runtime orelse return null;
        for (rt.events.displays) |item| if (item.id == id) return item.refresh_interval;
        return null;
    }

    /// Observe the resolved binding and context of a keystroke. The event
    /// and window are borrowed for the callback.
    pub fn observeKeystrokes(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .observe_key, callback);
    }
    /// Called before key matching. stopPropagation prevents action dispatch.
    pub fn interceptKeystrokes(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .intercept_key, callback);
    }

    pub fn onKeyboardLayoutChange(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .keyboard, callback);
    }
    pub fn onTextScaleFactorChange(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .text_scale, callback);
    }
    pub fn onThermalStateChange(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .thermal, callback);
    }
    pub fn onPowerModeChange(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .power, callback);
    }
    pub fn onSystemSleep(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .sleep, callback);
    }
    pub fn onSystemWake(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .wake, callback);
    }
    pub fn onAppLifecycle(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .lifecycle, callback);
    }
    pub fn onMemoryWarning(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .memory, callback);
    }
    pub fn observeDisplays(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .display, callback);
    }
    pub fn onSystemNotificationResponse(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .notification, callback);
    }
    pub fn onWindowClosed(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .closed, callback);
    }
    pub fn onAppRestart(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .restart, callback);
    }
    /// Return void, a Task(void), or a future whose Output is void.
    pub fn onAppQuit(self: *App, callback: anytype) !Subscription {
        return lifecycle.listen(self, .quit, callback);
    }

    /// Run the application's shutdown observers and bounded cleanup once.
    /// Call between updates. A running update or leased window must finish
    /// before its resources can be torn down.
    pub fn shutdown(self: *App) !void {
        const rt = self.runtime orelse return error.NoApplication;
        if (!rt.events.shutdown(rt)) return error.Borrowed;
        try self.checkEffects();
    }
    pub fn quit(self: *App) void {
        if (self.runtime) |runtime| runtime.platform.quit();
    }

    pub fn reduceMotion(self: *const App) bool {
        return @import("animation.zig").reduceMotion(self);
    }

    pub fn setReduceMotion(self: *App, enabled: bool) !void {
        if (self.reduceMotion() == enabled) return;
        try @import("animation.zig").setReduceMotion(self, enabled);
        self.refreshWindows();
    }

    pub fn startUpdate(self: *App) void {
        self.depth += 1;
    }

    pub fn finishUpdate(self: *App) void {
        std.debug.assert(self.depth != 0);
        if (self.depth == 1) self.flushEffects() catch |err| self.recordEffectError(err);
        self.depth -= 1;
        if (self.cell) |cell| cell.drainDrops();
    }

    pub fn update(self: *App, callback: anytype) @TypeOf(invoke(callback, .{self})) {
        self.startUpdate();
        defer self.finishUpdate();
        return invoke(callback, .{self});
    }

    /// Flush pending effects outside an update. During an update the outer
    /// boundary remains responsible for dispatch, even on callback failure.
    pub fn flush(self: *App) anyerror!void {
        self.startUpdate();
        self.finishUpdate();
        try self.checkEffects();
    }

    fn releaseDropped(self: *App) !void {
        while (true) {
            var storage: [32]e.ReleasedSlot = undefined;
            const batch = try self.entities.takeReleasedInto(&storage);
            if (batch.len == 0) break;
            for (batch) |*item| {
                self.window_dependencies.release(self.allocator, item.id);
                // A release callback can allocate a new entity in this slot.
                // Clear the association before delivery and check generation.
                const index = @as(u32, @truncate(item.id.asU64())) -% 1;
                if (index < self.window_routes.table.items.len) {
                    const slot = &self.window_routes.table.items[index];
                    if (slot.*) |route| if (route.entity.eql(item.id)) {
                        slot.* = null;
                    };
                }
                var observers = self.observers.remove(item.id);
                observers.deinit();
                var listeners = self.event_listeners.remove(item.id);
                listeners.deinit();
                var releases = self.release_listeners.remove(item.id);
                defer releases.deinit();
                // A fallible constructor may have registered detached
                // callbacks before a reservation was abandoned. Drop their
                // captures without invoking a callback on an absent value.
                const value = if (item.entity) |*stored| stored else continue;
                const delivery = Delivery{ .app = self, .signal = .{ .release = value } };
                while (releases.next()) |callback| {
                    var cb = callback;
                    defer cb.deinit();
                    _ = delivery.visit(&cb);
                }
                value.deinit(self.allocator);
            }
        }
    }

    /// GPUI app.rs release_dropped_focus_handles. A slot generation
    /// replaces the temporary list of dropped IDs and survives reuse
    /// during synchronous blur callbacks. Never keep a map iterator or
    /// slice across an update. Hosts can close, open or refocus windows.
    fn blurRetiredFocusHandles(self: *App) bool {
        const runtime = self.runtime orelse return false;
        var cursor: usize = 0;
        var blurred = false;
        while (!runtime.shutting_down and cursor < runtime.windows.count()) {
            const host = runtime.windows.values()[cursor];
            cursor += 1;
            if (host.closing) continue;
            const focused = host.window.focusedId() orelse continue;
            if (!self.focus_registry.isRetired(focused)) continue;
            if (host.busy) {
                host.check_focus_on_leave = true;
                continue;
            }

            const handle = host.handle();
            handle.update(self, struct {
                fn blur(_: anytype, window: anytype, _: *App) void {
                    window.blur();
                }
            }.blur) catch |err| self.recordEffectError(err);
            blurred = true;
            // orderedRemove may also have shifted earlier windows. Resume
            // after this ID, or rescan if the callback destroyed its host.
            // Already blurred windows have no current ID to process again.
            cursor = if (runtime.windows.getIndex(handle.id)) |i| i + 1 else 0;
        }
        return blurred;
    }

    fn flushEffects(self: *App) anyerror!void {
        self.event_arena.beginScope();
        {
            defer self.event_arena.endScope();
            while (true) {
                // Never clear the arena on allocation failure here. A later
                // retry still owns any queued payloads.
                if (self.entities.hasReleased()) try self.releaseDropped();
                const blurred = self.focus_registry.retireDropped() and self.blurRetiredFocusHandles();
                // A blur can drop another handle or entity even if no
                // observer queued an effect. Finish that work as well.
                var item = self.pending.popFront() orelse if (blurred) continue else break;
                defer item.deinit();
                switch (item) {
                    .refresh => self.applyRefresh(),
                    .notify => |id| {
                        std.debug.assert(self.notifications.remove(id));
                        try self.observers.retain(id, Delivery{ .app = self, .signal = .observe }, Delivery.visit);
                    },
                    .emit => |event| try self.event_listeners.retain(event.emitter, Delivery{ .app = self, .signal = .{ .subscribe = event } }, Delivery.visit),
                    .global => |token| {
                        std.debug.assert(self.global_notifications.remove(token));
                        try self.global_observers.retain(token, Delivery{ .app = self, .signal = .global }, Delivery.visit);
                    },
                    .created => |*handle| try self.new_observers.retain(handle.entityType().token, Delivery{ .app = self, .signal = .{ .created = handle } }, Delivery.visit),
                    .deferred => |*cb| _ = (Delivery{ .app = self, .signal = .deferred }).visit(cb),
                    .activate => |*activation| activation.activate(),
                }
            }
        }
        try self.event_arena.clearChecked();
    }

    /// Installs a global bubble handler. Handlers run newest first.
    pub fn onAction(self: *App, comptime T: type, callback: anytype) !void {
        if (!profiler.enabled) return self.global_actions.register(self.allocator, T, callback);
        const F = @TypeOf(callback);
        const Handler = struct {
            inner: if (@typeInfo(F) == .@"fn") *const F else F,
            pub fn call(handler: *@This(), value: *const T, cx: *App) anyerror!void {
                const current = cx.profile_action;
                const started = if (current) |entry| entry.window.beginActionProfile(entry.command) else false;
                defer if (started) current.?.window.endActionProfile();
                const f = if (@typeInfo(@TypeOf(handler.inner)) == .pointer) handler.inner else &handler.inner;
                return invoke(f, .{ value, cx });
            }
            pub fn deinit(handler: *@This(), a: Allocator) void {
                drop(a, &handler.inner);
            }
        };
        try self.global_actions.register(self.allocator, T, Handler{ .inner = callback });
    }

    pub fn hasGlobalActionListener(self: *const App, command: Action) bool {
        return self.global_actions.has(command.definition);
    }

    pub fn isActionAvailable(self: *const App, command: Action) bool {
        if (self.runtime) |rt| if (rt.active()) |host| if (!host.busy) return host.window.keyboard.isActionAvailable(command);
        return self.hasGlobalActionListener(command);
    }

    pub fn propagate(self: *App) void {
        if (self.active_propagation) |active| active.* = true else self.global_actions.propagation.propagate();
    }
    pub fn stopPropagation(self: *App) void {
        if (self.active_propagation) |active| active.* = false else self.global_actions.propagation.stop();
    }
    pub fn isPropagating(self: *const App) bool {
        if (self.active_propagation) |active| return active.*;
        return self.global_actions.propagation.active;
    }

    /// Without a window, a handler must explicitly stop propagation.
    pub fn dispatchAction(self: *App, command: Action) void {
        self.startUpdate();
        defer self.finishUpdate();
        if (self.runtime) |rt| if (rt.platform.activeWindow()) |id| {
            // A closing or unregistered native target must not reroute a
            // window command to a global handler during deactivation.
            const host = rt.lookup(id) orelse return;
            // App actions target the active window through a fresh window
            // update. A handler already in that window uses Window.dispatchAction.
            if (host.busy) return;
            host.busy = true;
            defer host.leave();
            host.window.keyboard.dispatchAction(command) catch |err| self.recordEffectError(err);
            return;
        };
        const previous_dispatch = self.active_propagation;
        defer self.active_propagation = previous_dispatch;
        var propagating = true;
        self.active_propagation = &propagating;
        const previous = self.profile_action;
        self.profile_action = null;
        defer self.profile_action = previous;
        self.global_actions.run(self, command, false);
    }

    /// A window starts each matching bubble handler with propagation stopped.
    pub fn globalActionListener(self: *App) dispatch.ActionListener {
        return .{ .context = self, .call = GlobalActions.windowPhase };
    }

    /// Keep timing scoped to the window dispatching this command. Nested
    /// command handlers may target another window or dispatch without one.
    pub fn windowActionListener(self: *App, window: *@import("window.zig").Window) dispatch.ActionListener {
        if (!profiler.enabled) return self.globalActionListener();
        const Adapter = struct {
            fn run(raw: ?*anyopaque, command: Action, phase: dispatch.DispatchPhase, propagation: *dispatch.Propagation) void {
                const w: *@import("window.zig").Window = @ptrCast(@alignCast(raw.?));
                const cx = w.app;
                const previous = cx.profile_action;
                cx.profile_action = .{ .window = w, .command = command };
                defer cx.profile_action = previous;
                GlobalActions.windowPhase(cx, command, phase, propagation);
            }
        };
        return .{ .context = window, .call = Adapter.run };
    }

    pub fn buildAction(self: *const App, name: []const u8, params: ?[]const u8) !Action {
        return self.actions.buildAction(name, params);
    }

    pub fn bindKeys(self: *App, bindings: []const @import("keymap.zig").KeyBinding) !void {
        // Reserve before mutating so an OOM cannot commit half the change.
        if (self.runtime != null) try self.pending.ensureUnusedCapacity(self.allocator, 1);
        try self.keymap.addBindings(bindings);
        self.refreshWindows();
    }

    pub fn setKeySequencePrecedence(self: *App, policy: @import("keymap.zig").KeySequencePrecedence) void {
        self.keymap.setKeySequencePrecedence(policy);
        self.refreshWindows();
    }

    pub fn clearKeyBindings(self: *App) void {
        if (self.runtime != null) self.pending.ensureUnusedCapacity(self.allocator, 1) catch |err| return self.recordEffectError(err);
        self.keymap.clear();
        self.refreshWindows();
    }

    /// Borrowed until app teardown. Mutate with bindKeys/clearKeyBindings
    /// when an application-wide refresh is needed.
    pub fn keyBindings(self: *const App) *const Keymap {
        return &self.keymap;
    }
    pub fn allActionNames(self: *const App) []const []const u8 {
        return self.actions.allActionNames();
    }
    /// Caller owns the pointer slice. Entries borrow the current keymap.
    pub fn allBindingsForInput(self: *const App, a: Allocator, input: []const keys.Keystroke) ![]*const @import("keymap.zig").KeyBinding {
        return self.keymap.allBindingsForInput(a, input);
    }
    pub fn actionSchemas(self: *const App, a: Allocator) !registry_api.ActionSchemas {
        return registry_api.inspect(self).actionSchemas(a);
    }
    /// Unknown names return NotFound. Free non-null results with App.allocator.
    pub fn actionSchemaByName(self: *const App, name: []const u8) !?[]u8 {
        return self.actions.actionSchemaByName(name);
    }
    pub fn deprecatedActionsToPreferredActions(self: *const App) registry_api.Metadata {
        return registry_api.inspect(self).deprecatedAliases();
    }
    pub fn actionDeprecationMessages(self: *const App) registry_api.Metadata {
        return registry_api.inspect(self).deprecationMessages();
    }
    pub fn actionDocumentation(self: *const App) registry_api.Metadata {
        return registry_api.inspect(self).documentation();
    }

    pub fn reserveEntity(self: *App, comptime T: type) !e.Reservation(T) {
        return self.entities.reserve(T);
    }

    /// Build with access to the entity's final identity. The constructor
    /// owns any resources it has acquired until it returns successfully.
    pub fn insertEntity(self: *App, slot: anytype, build: anytype) !Entity(@TypeOf(slot.*).Value) {
        const target = if (slot.handle) |*h| h else return error.SlotConsumed;
        try self.validate(target);
        return self.insertReserved(slot, build, null);
    }

    inline fn insertReserved(self: *App, slot: anytype, build: anytype, notification: ?Entity(@TypeOf(slot.*).Value)) !Entity(@TypeOf(slot.*).Value) {
        const T = @TypeOf(slot.*).Value;
        self.startUpdate();
        defer self.finishUpdate();
        var copy = notification orelse try slot.clone();
        errdefer copy.deinit();
        var cx = Context(T){ .app = self, .handle = &slot.handle.? };
        var value: T = try unwrap(invoke(build, .{&cx}));
        errdefer drop(self.allocator, &value);
        return self.finishInsertion(slot, value, &copy);
    }

    pub fn new(self: *App, comptime T: type, build: anytype) !Entity(T) {
        var notification: ?Entity(T) = null;
        var slot = try self.entities.reserveForCreation(T, &notification);
        errdefer slot.deinit();
        return self.insertReserved(&slot, build, notification);
    }

    /// Takes ownership on success. Use new for context-dependent initialization.
    pub fn create(self: *App, value: anytype) !Entity(@TypeOf(value)) {
        const T = @TypeOf(value);
        self.startUpdate();
        defer self.finishUpdate();
        var notification: ?Entity(T) = null;
        var slot = try self.entities.reserveForCreation(T, &notification);
        errdefer slot.deinit();
        var copy = notification orelse try slot.clone();
        errdefer copy.deinit();
        return self.finishInsertion(&slot, value, &copy);
    }

    /// Commit both owners together after all fallible preparation. The
    /// constructor can enqueue effects, so check space only after it returns.
    inline fn finishInsertion(self: *App, slot: anytype, value: @TypeOf(slot.*).Value, copy: *Entity(@TypeOf(slot.*).Value)) !Entity(@TypeOf(slot.*).Value) {
        if (self.pending.len == self.pending.buffer.len)
            try self.pending.ensureUnusedCapacity(self.allocator, 1);
        try routes.prepareInsertion(self);
        const result = try self.entities.insert(slot, value);
        routes.inserted(self, result.entityId());
        self.pending.pushBackAssumeCapacity(.{ .created = copy.intoAny() });
        return result;
    }

    fn validate(self: *const App, handle: anytype) !void {
        const refs = handle.any_entity.ref_counts orelse return error.EntityReleased;
        if (refs != self.entities.ref_counts) return error.WrongContext;
    }

    pub fn readEntity(self: *const App, handle: anytype, callback: anytype) Result(@TypeOf(invoke(callback, .{ handle.read(self), self }))) {
        return invoke(callback, .{ try self.entities.tryRead(handle), self });
    }

    pub fn updateEntity(self: *App, handle: anytype, callback: anytype) Result(@TypeOf(invoke(callback, .{
        @as(*@TypeOf(handle.*).Value, undefined), @as(*Context(@TypeOf(handle.*).Value), undefined),
    }))) {
        self.startUpdate();
        defer self.finishUpdate();
        var lease = try self.entities.tryLease(handle);
        defer self.entities.endLease(&lease);
        var cx = Context(@TypeOf(handle.*).Value){ .app = self, .handle = handle };
        return invoke(callback, .{ lease.getMut(), &cx });
    }

    fn schedule(self: *App, set: anytype, key: anytype, effect: Effect) !void {
        if (set.contains(key)) return;
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        try set.put(self.allocator, key, {});
        self.pending.pushBackAssumeCapacity(effect);
    }

    pub fn tryNotify(self: *App, id: EntityId) !void {
        if (self.window_dependencies.shouldNotify(id))
            try self.schedule(&self.notifications, id, .{ .notify = id });
        self.window_dependencies.notify(id);
    }

    pub fn notify(self: *App, id: EntityId) void {
        self.tryNotify(id) catch |err| self.recordEffectError(err);
    }

    /// Moves the event into the current arena on success. Even if a nested
    /// update emits another event, the original is valid until dispatch ends.
    pub fn emit(self: *App, id: EntityId, event: anytype) !void {
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        var box = try self.event_arena.alloc(event);
        defer box.deinit();
        self.pending.pushBackAssumeCapacity(.{ .emit = .{
            .emitter = id,
            .token = TypeId.of(@TypeOf(event)).token,
            .data = box.get(),
        } });
    }

    pub fn deferCallback(self: *App, callback: anytype) !void {
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const listener = try Listener.bind(self.allocator, .deferred, void, void, null, callback);
        self.pending.pushBackAssumeCapacity(.{ .deferred = listener });
    }

    fn register(self: *App, set: anytype, key: anytype, listener: Listener, delayed: bool) !Subscription {
        errdefer listener.cancel();
        if (!delayed) return set.insert(key, listener);
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const item = try set.insertPending(key, listener);
        self.pending.pushBackAssumeCapacity(.{ .activate = item.activation });
        return item.subscription;
    }

    pub fn observe(self: *App, handle: anytype, callback: anytype) !Subscription {
        try self.validate(handle);
        return self.register(&self.observers, handle.entityId(), try Listener.bind(self.allocator, .observe, @TypeOf(handle.*).Value, void, handle, callback), true);
    }

    pub fn subscribe(self: *App, handle: anytype, comptime E: type, callback: anytype) !Subscription {
        try self.validate(handle);
        return self.register(&self.event_listeners, handle.entityId(), try Listener.bind(self.allocator, .subscribe, @TypeOf(handle.*).Value, E, handle, callback), true);
    }

    pub fn observeRelease(self: *App, handle: anytype, callback: anytype) !Subscription {
        try self.validate(handle);
        return self.register(&self.release_listeners, handle.entityId(), try Listener.bind(self.allocator, .release, @TypeOf(handle.*).Value, void, null, callback), false);
    }

    pub fn observeNew(self: *App, comptime T: type, callback: anytype) !Subscription {
        return self.register(&self.new_observers, TypeId.of(T).token, try Listener.bind(self.allocator, .created, T, void, null, callback), false);
    }

    pub fn observeGlobal(self: *App, comptime T: type, callback: anytype) !Subscription {
        return self.register(&self.global_observers, TypeId.of(T).token, try Listener.bind(self.allocator, .global, void, void, null, callback), true);
    }

    fn notifyGlobal(self: *App, token: Token) !void {
        try self.schedule(&self.global_notifications, token, .{ .global = token });
    }

    pub fn hasGlobal(self: *const App, comptime T: type) bool {
        return self.tryGlobal(T) != null;
    }

    pub fn tryGlobal(self: *const App, comptime T: type) ?*const T {
        const value = self.globals.getPtr(TypeId.of(T).token) orelse return null;
        return value.downcastConst(T);
    }

    pub fn global(self: *const App, comptime T: type) *const T {
        return self.tryGlobal(T) orelse @panic("missing global " ++ @typeName(T));
    }

    pub fn globalMut(self: *App, comptime T: type) !*T {
        const token = TypeId.of(T).token;
        const value = self.globals.getPtr(token) orelse return error.MissingGlobal;
        const ptr = value.downcast(T) orelse return error.AlreadyLeased;
        try self.notifyGlobal(token);
        return ptr;
    }

    pub fn defaultGlobal(self: *App, comptime T: type) !*T {
        if (!self.globals.contains(TypeId.of(T).token)) try self.setGlobal(T{});
        return self.globalMut(T);
    }

    /// Takes ownership on success, releasing the previous value immediately.
    pub fn setGlobal(self: *App, value: anytype) !void {
        const T = @TypeOf(value);
        const token = TypeId.of(T).token;
        if (self.globals.get(token)) |old| {
            if (old.ptr == null) return error.AlreadyLeased;
        }
        try self.globals.ensureUnusedCapacity(self.allocator, 1);
        const box = try e.EntityValue.init(self.allocator, T, value);
        errdefer self.allocator.destroy(box.downcastConst(T).?);
        try self.notifyGlobal(token);
        const entry = self.globals.getOrPutAssumeCapacity(token);
        // User destructors can read the new global or grow the table.
        var previous: ?e.EntityValue = if (entry.found_existing) entry.value_ptr.* else null;
        entry.value_ptr.* = box;
        if (previous) |*old| old.deinit(self.allocator);
    }

    /// Returns ownership to the caller.
    pub fn removeGlobal(self: *App, comptime T: type) !T {
        const token = TypeId.of(T).token;
        const value = self.globals.getPtr(token) orelse return error.MissingGlobal;
        const ptr = value.downcast(T) orelse return error.AlreadyLeased;
        try self.notifyGlobal(token);
        std.debug.assert(self.globals.remove(token));
        defer self.allocator.destroy(ptr);
        return ptr.*;
    }

    pub fn updateGlobal(self: *App, comptime T: type, callback: anytype) anyerror!@typeInfo(Result(@TypeOf(invoke(callback, .{ @as(*T, undefined), self })))).error_union.payload {
        self.startUpdate();
        defer self.finishUpdate();
        const token = TypeId.of(T).token;
        const entry = self.globals.getPtr(token) orelse return error.MissingGlobal;
        const ptr = entry.downcast(T) orelse return error.AlreadyLeased;
        entry.ptr = null;
        defer {
            // Callbacks may have grown the table.
            self.globals.getPtr(token).?.ptr = ptr;
            self.notifyGlobal(token) catch |err| self.recordEffectError(err);
        }
        return invoke(callback, .{ ptr, self });
    }

    pub fn clearGlobals(self: *App) void {
        var active = self.globals.valueIterator();
        while (active.next()) |value| if (value.ptr == null) @panic("cannot clear globals during a global update");
        // A destructor may install a replacement. Never hold an iterator into
        // the live table over arbitrary application code.
        var retired = self.globals;
        self.globals = .empty;
        defer retired.deinit(self.allocator);
        var values = retired.valueIterator();
        while (values.next()) |value| value.deinit(self.allocator);
    }
};

pub fn Context(comptime T: type) type {
    return struct {
        const Self = @This();
        app: *App,
        handle: *const Entity(T),

        pub const observeWindowBounds = hooks.observeWindowBounds;
        pub const observeWindowActivation = hooks.observeWindowActivation;
        pub const observeWindowVisibility = hooks.observeWindowVisibility;
        pub const observeWindowAppearance = hooks.observeWindowAppearance;
        pub const observeWindowDisplay = hooks.observeWindowDisplay;
        pub const observeButtonLayoutChanged = hooks.observeButtonLayoutChanged;
        pub const observeKeystrokes = hooks.observeKeystrokes;
        pub const observePendingInput = hooks.observePendingInput;
        pub const onFocus = hooks.onFocus;
        pub const onFocusIn = hooks.onFocusIn;
        pub const onBlur = hooks.onBlur;
        pub const onFocusLost = hooks.onFocusLost;
        pub const onFocusOut = hooks.onFocusOut;
        pub const onAction = hooks.onAction;
        pub const onAppQuit = hooks.onAppQuit;
        pub const onAppRestart = hooks.onAppRestart;
        pub const spawn = @import("app/tasks.zig").spawnEntity;
        pub const onDrop = @import("app/tasks.zig").onEntityDrop;
        pub const onNextFrame = wc.onNextFrameIn;
        pub const onNextFrameIn = wc.onNextFrameIn;
        pub const deferIn = wc.deferIn;
        pub const observeIn = wc.observeIn;
        pub const subscribeIn = wc.subscribeIn;
        pub const observeGlobalIn = wc.observeGlobalIn;
        pub const onReleaseIn = wc.onReleaseIn;
        pub const observeReleaseIn = wc.observeReleaseIn;
        pub const listener = wc.listener;
        pub const processor = wc.processor;
        /// Focus another entity in this context’s app. The window validates
        /// the registry, and reading a currently leased view fails cleanly.
        pub fn focusView(self: *const Self, view: anytype, window: *@import("window.zig").Window) !void {
            try wc.focusView(window, self.app, view);
        }
        pub const focusSelf = wc.focusSelf;
        pub const spawnIn = wc.spawnIn;
        pub const spawnInWithPriority = wc.spawnInWithPriority;

        pub fn borrowMut(self: *Self) *App {
            return self.app;
        }
        pub fn entityId(self: *const Self) EntityId {
            return self.handle.entityId();
        }
        pub fn entity(self: *const Self) !Entity(T) {
            return self.handle.clone();
        }
        pub fn weakEntity(self: *const Self) e.WeakEntity(T) {
            return self.handle.downgrade();
        }
        pub fn notify(self: *Self) void {
            self.app.notify(self.entityId());
        }
        pub fn emit(self: *Self, event: anytype) !void {
            try self.app.emit(self.entityId(), event);
        }

        pub fn observe(self: *Self, other: anytype, callback: anytype) !Subscription {
            try self.app.validate(other);
            const cb = try Listener.forEntity(self.app.allocator, .observe, T, self.handle, @TypeOf(other.*).Value, other, void, false, callback);
            return self.app.register(&self.app.observers, other.entityId(), cb, true);
        }

        pub fn observeSelf(self: *Self, callback: anytype) !Subscription {
            const cb = try Listener.forEntity(self.app.allocator, .observe, T, self.handle, T, null, void, true, callback);
            return self.app.register(&self.app.observers, self.entityId(), cb, true);
        }

        pub fn subscribe(self: *Self, other: anytype, comptime E: type, callback: anytype) !Subscription {
            try self.app.validate(other);
            const cb = try Listener.forEntity(self.app.allocator, .subscribe, T, self.handle, @TypeOf(other.*).Value, other, E, false, callback);
            return self.app.register(&self.app.event_listeners, other.entityId(), cb, true);
        }

        pub fn subscribeSelf(self: *Self, comptime E: type, callback: anytype) !Subscription {
            const cb = try Listener.forEntity(self.app.allocator, .subscribe, T, self.handle, T, null, E, true, callback);
            return self.app.register(&self.app.event_listeners, self.entityId(), cb, true);
        }

        pub fn onRelease(self: *const Self, callback: anytype) !Subscription {
            return self.app.observeRelease(self.handle, callback);
        }

        pub fn observeRelease(self: *Self, other: anytype, callback: anytype) !Subscription {
            try self.app.validate(other);
            const cb = try Listener.forEntity(self.app.allocator, .release, T, self.handle, @TypeOf(other.*).Value, null, void, false, callback);
            return self.app.register(&self.app.release_listeners, other.entityId(), cb, false);
        }

        pub fn observeGlobal(self: *Self, comptime G: type, callback: anytype) !Subscription {
            const cb = try Listener.forEntity(self.app.allocator, .global, T, self.handle, void, null, void, true, callback);
            return self.app.register(&self.app.global_observers, TypeId.of(G).token, cb, true);
        }

        pub fn deferCallback(self: *Self, callback: anytype) !void {
            try self.app.pending.ensureUnusedCapacity(self.app.allocator, 1);
            const cb = try Listener.forEntity(self.app.allocator, .deferred, T, self.handle, void, null, void, true, callback);
            self.app.pending.pushBackAssumeCapacity(.{ .deferred = cb });
        }

        pub fn readEntity(self: *const Self, handle: anytype, callback: anytype) @TypeOf(self.app.readEntity(handle, callback)) {
            return self.app.readEntity(handle, callback);
        }
        pub fn updateEntity(self: *Self, handle: anytype, callback: anytype) @TypeOf(self.app.updateEntity(handle, callback)) {
            return self.app.updateEntity(handle, callback);
        }
    };
}

test {
    _ = cell_types;
    _ = @import("app/tests.zig");
    _ = @import("app/focus_tests.zig");
    _ = @import("app/parity_tests.zig");
    _ = @import("app/hooks_tests.zig");
    _ = @import("app/invalidations_tests.zig");
}

test "application focus handles share identity and survive registry teardown" {
    var app = try App.init(std.testing.allocator, std.testing.io);
    var first = app.focusHandle() catch |err| {
        app.deinit();
        return err;
    };
    defer first.deinit();
    var duplicate = app.focus_registry.get(first.id).?;
    defer duplicate.deinit();
    try std.testing.expect(first.eql(duplicate));
    app.deinit();
    try std.testing.expect(first.eql(duplicate));
}
