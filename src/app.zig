//! Main-thread entity and effect runtime, rewritten from GPUI's app.rs,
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
const application = @import("application.zig");
const invalidations = @import("app/invalidations.zig");
pub const WindowInvalidator = invalidations.WindowInvalidator;
const Arena = @import("arena.zig").Arena;
const Action = @import("action.zig").Action;
const cell_types = @import("app/cell.zig");
pub const AsyncApp = cell_types.AsyncApp;
pub const ApplicationHandle = cell_types.ApplicationHandle;
pub const AppAccessError = cell_types.AppAccessError;
pub const BorrowConflict = cell_types.BorrowConflict;
const dispatch = @import("key_dispatch.zig");
const GlobalActions = @import("app/actions.zig").Listeners;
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
                        try unwrap(invoke(f, .{ lease.getMut(), null, &cx }));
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
    allocator: Allocator,
    io: std.Io,
    cell: ?*cell_types.Cell = null,
    entities: e.EntityMap,
    focus_registry: focus.FocusRegistry,
    runtime: ?*application.Runtime = null,
    cursor_hide_mode: @import("window_keyboard.zig").CursorHideMode = .default,
    window_dependencies: invalidations.Dependencies = .{},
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
            .global_observers = try TypeListeners.init(a),
        };
    }

    /// Handles share one generational registry across all app windows.
    pub fn focusHandle(self: *App) !focus.FocusHandle {
        return self.focus_registry.allocate();
    }

    pub fn deinit(self: *App) void {
        std.debug.assert(self.depth == 0);
        const a = self.allocator;
        var guard = self.entities.refCountsDropHandle();
        defer guard.deinit();
        while (self.pending.popFront()) |item| {
            var effect = item;
            effect.deinit();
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
        self.clearGlobals();
        self.globals.deinit(a);
        self.keymap.deinit();
        self.global_actions.deinit(a);
        self.actions.deinit();
        self.entities.deinit();
        self.focus_registry.deinit();
        self.window_dependencies.deinit(a);
        self.image_windows.deinit(a);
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
    pub fn setHttpClient(self: *App, client: ?@import("http_client.zig").HttpClient) !void {
        const services = try self.globalMut(@import("image_loader.zig").Services);
        const replacement = if (client) |provider| provider.clone() else null;
        if (services.http_client) |*previous| previous.deinit();
        services.http_client = replacement;
    }
    pub fn setImageDecoder(self: *App, decoder: @import("assets.zig").ImageDecoder) !void {
        const services = try self.globalMut(@import("image_loader.zig").Services);
        const replacement = decoder.clone();
        services.decoder.deinit();
        services.decoder = replacement;
    }

    /// A borrowed native backend for platform-specific capabilities.
    pub fn platform(self: *const App) @import("platform.zig").Platform {
        return (self.runtime orelse @panic("a hosted application is required")).platform;
    }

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

    pub fn refreshWindows(self: *App) void {
        const runtime = self.runtime orelse return;
        for (runtime.windows.values()) |host| if (!host.closing) host.window.refresh();
    }

    pub fn activate(self: *App, ignoring_other_apps: bool) void {
        if (self.runtime) |runtime| runtime.platform.activate(ignoring_other_apps);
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
        defer self.depth -= 1;
        if (self.depth == 1) self.flushEffects() catch |err| self.recordEffectError(err);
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
            var batch = try self.entities.takeDropped();
            defer batch.deinit();
            if (batch.items.len == 0) break;
            for (batch.items) |*item| {
                var observers = self.observers.remove(item.id);
                observers.deinit();
                var listeners = self.event_listeners.remove(item.id);
                listeners.deinit();
                var releases = self.release_listeners.remove(item.id);
                defer releases.deinit();
                const delivery = Delivery{ .app = self, .signal = .{ .release = &item.entity } };
                while (releases.next()) |callback| {
                    var cb = callback;
                    defer cb.deinit();
                    _ = delivery.visit(&cb);
                }
                item.entity.deinit(self.allocator);
            }
        }
    }

    fn flushEffects(self: *App) anyerror!void {
        self.event_arena.beginScope();
        {
            defer self.event_arena.endScope();
            while (true) {
                // Never clear the arena on allocation failure here. A later
                // retry still owns any queued payloads.
                try self.releaseDropped();
                var item = self.pending.popFront() orelse break;
                defer item.deinit();
                switch (item) {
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
        try self.global_actions.register(self.allocator, T, callback);
    }

    pub fn hasGlobalActionListener(self: *const App, command: Action) bool {
        return self.global_actions.has(command.definition);
    }

    pub fn isActionAvailable(self: *const App, command: Action) bool {
        if (self.runtime) |rt| if (rt.active()) |host| return host.window.keyboard.isActionAvailable(command);
        return self.hasGlobalActionListener(command);
    }

    pub fn propagate(self: *App) void {
        self.global_actions.propagation.propagate();
    }
    pub fn stopPropagation(self: *App) void {
        self.global_actions.propagation.stop();
    }
    pub fn isPropagating(self: *const App) bool {
        return self.global_actions.propagation.active;
    }

    /// Without a window, a handler must explicitly stop propagation.
    pub fn dispatchAction(self: *App, command: Action) void {
        self.startUpdate();
        defer self.finishUpdate();
        if (self.runtime) |rt| if (rt.active()) |host| {
            host.window.keyboard.dispatchAction(command) catch |err| self.recordEffectError(err);
            return;
        };
        self.propagate();
        self.global_actions.run(self, command, false);
    }

    /// A window starts each matching bubble handler with propagation stopped.
    pub fn globalActionListener(self: *App) dispatch.ActionListener {
        return .{ .context = self, .call = GlobalActions.windowPhase };
    }

    pub fn buildAction(self: *const App, name: []const u8, params: ?[]const u8) !Action {
        return self.actions.buildAction(name, params);
    }

    pub fn bindKeys(self: *App, bindings: []const @import("keymap.zig").KeyBinding) !void {
        try self.keymap.addBindings(bindings);
    }

    pub fn clearKeyBindings(self: *App) void {
        self.keymap.clear();
    }

    pub fn reserveEntity(self: *App, comptime T: type) !e.Reservation(T) {
        return self.entities.reserve(T);
    }

    /// Build with access to the entity's final identity. The constructor
    /// owns any resources it has acquired until it returns successfully.
    pub fn insertEntity(self: *App, slot: anytype, build: anytype) !Entity(@TypeOf(slot.*).Value) {
        const T = @TypeOf(slot.*).Value;
        const target = if (slot.handle) |*h| h else return error.SlotConsumed;
        try self.validate(target);
        self.startUpdate();
        defer self.finishUpdate();
        var copy = try slot.clone();
        defer copy.deinit();
        var cx = Context(T){ .app = self, .handle = target };
        var value: T = try unwrap(invoke(build, .{&cx}));
        errdefer drop(self.allocator, &value);
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const result = try self.entities.insert(slot, value);
        self.pending.pushBackAssumeCapacity(.{ .created = copy.intoAny() });
        return result;
    }

    pub fn new(self: *App, comptime T: type, build: anytype) !Entity(T) {
        var slot = try self.reserveEntity(T);
        defer slot.deinit();
        return self.insertEntity(&slot, build);
    }

    /// Takes ownership on success. Use new for context-dependent initialization.
    pub fn create(self: *App, value: anytype) !Entity(@TypeOf(value)) {
        const T = @TypeOf(value);
        self.startUpdate();
        defer self.finishUpdate();
        var slot = try self.reserveEntity(T);
        defer slot.deinit();
        var copy = try slot.clone();
        defer copy.deinit();
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const result = try self.entities.insert(&slot, value);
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
        if (entry.found_existing) entry.value_ptr.deinit(self.allocator);
        entry.value_ptr.* = box;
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
        var values = self.globals.valueIterator();
        while (values.next()) |value| {
            if (value.ptr == null) @panic("cannot clear globals during a global update");
            value.deinit(self.allocator);
        }
        self.globals.clearRetainingCapacity();
    }
};

pub fn Context(comptime T: type) type {
    return struct {
        const Self = @This();
        app: *App,
        handle: *const Entity(T),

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
