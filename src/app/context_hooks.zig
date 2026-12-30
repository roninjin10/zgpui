//! Typed application and window observations from GPUI app/context.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("../app.zig");
const App = app.App;
const e = @import("../entity.zig");
const Window = @import("../window.zig").Window;
const focus = @import("../focus.zig");
const keyboard = @import("../window_keyboard.zig");
const dispatch = @import("../key_dispatch.zig");
const actions = @import("../action.zig");
const common = @import("../element/common.zig");
const capture = @import("../window_context/callback.zig").capture;
const sub = @import("../subscription.zig");
const Subscription = sub.Subscription;
const Visibility = @import("../platform_types.zig").WindowVisibility;

const Event = union(enum) { activation, bounds, visibility: Visibility, appearance, display, button };
const Kind = std.meta.Tag(Event);
const Observer = struct {
    raw: *anyopaque,
    call: *const fn (*anyopaque, Event) bool,
    release: *const fn (?*anyopaque) void,

    pub fn deinit(self: *Observer) void {
        self.release(self.raw);
    }
    fn visit(event: Event, self: *Observer) bool {
        return self.call(self.raw, event);
    }
};

pub const WindowObservers = struct {
    const Set = sub.SubscriberSet(Kind, Observer);
    set: ?Set = null,

    pub fn deinit(self: *WindowObservers) void {
        if (self.set) |*set| set.deinit();
    }
    pub fn send(self: *WindowObservers, event: Event) void {
        const set = self.set orelse return;
        set.retain(std.meta.activeTag(event), event, Observer.visit) catch unreachable;
    }
};

/// Capture only a weak entity. User callbacks receive a temporary lease
/// pinned across their complete invocation, including error unwinding.
fn Binding(comptime T: type, comptime F: type) type {
    return struct {
        const Self = @This();
        a: Allocator,
        owner: e.WeakEntity(T),
        callback: F,

        fn deliver(self: *Self, w: *Window, args: anytype) bool {
            const cx = w.app;
            var owner = (self.owner.upgrade() catch |err| {
                cx.recordEffectError(err);
                return true;
            }) orelse return false;
            defer owner.deinit();
            cx.startUpdate();
            defer cx.finishUpdate();
            var lease = cx.entities.tryLease(&owner) catch |err| {
                cx.recordEffectError(err);
                return true;
            };
            defer cx.entities.endLease(&lease);
            var context = app.Context(T){ .app = cx, .handle = &owner };
            common.unwrap(self.callback.runOwned(.{lease.getMut()} ++ args ++ .{ w, &context })) catch |err| cx.recordEffectError(err);
            return true;
        }

        pub fn deinit(self: *Self) void {
            self.callback.deinit(self.a);
            self.owner.deinit();
        }
    };
}

fn bind(context: anytype, f: anytype) Binding(@TypeOf(context.handle.*).Value, @TypeOf(capture(f))) {
    return .{ .a = context.app.allocator, .owner = context.weakEntity(), .callback = capture(f) };
}

fn Pinned(comptime B: type) type {
    return struct {
        const Self = @This();
        binding: B,
        window: *Window,
        id: ?focus.FocusId = null,

        fn get(raw: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(raw.?));
        }
        fn abort(self: *Self) void {
            self.binding.owner.deinit();
            self.binding.a.destroy(self);
        }
        fn release(raw: ?*anyopaque) void {
            const self = get(raw);
            self.binding.callback.deinit(self.binding.a);
            self.abort();
        }
    };
}

fn pin(context: anytype, w: *Window, f: anytype) !*Pinned(@TypeOf(bind(context, f))) {
    if (w.app != context.app) return error.WrongContext;
    const state = try context.app.allocator.create(Pinned(@TypeOf(bind(context, f))));
    state.* = .{ .binding = bind(context, f), .window = w };
    return state;
}

fn windowObserver(comptime kind: Kind) type {
    return struct {
        pub fn install(context: anytype, w: *Window, f: anytype) !Subscription {
            const host = w.host orelse return error.NoPlatformWindow;
            const state = try pin(context, w, f);
            errdefer state.abort();
            const P = @TypeOf(state.*);
            const observers = &host.entity_observers;
            if (observers.set == null) observers.set = try WindowObservers.Set.init(w.allocator);
            return observers.set.?.insert(kind, .{ .raw = state, .release = P.release, .call = struct {
                fn visit(raw: *anyopaque, event: Event) bool {
                    const self = P.get(raw);
                    const args = if (kind == .visibility) .{event.visibility} else .{};
                    return self.binding.deliver(self.window, args);
                }
            }.visit });
        }
    };
}
pub const observeWindowBounds = windowObserver(.bounds).install;
pub const observeWindowActivation = windowObserver(.activation).install;
pub const observeWindowVisibility = windowObserver(.visibility).install;
pub const observeWindowAppearance = windowObserver(.appearance).install;
pub const observeWindowDisplay = windowObserver(.display).install;
pub const observeButtonLayoutChanged = windowObserver(.button).install;

const FocusKind = enum { gain, enter, blur, leave };
fn focusObserver(comptime kind: FocusKind) type {
    return struct {
        pub fn install(context: anytype, handle: *const focus.FocusHandle, w: *Window, f: anytype) !Subscription {
            if (handle.state != context.app.focus_registry.state) return error.ForeignFocusHandle;
            const state = try pin(context, w, f);
            errdefer state.abort();
            state.id = handle.id;
            const P = @TypeOf(state.*);
            try context.app.pending.ensureUnusedCapacity(w.allocator, 1);
            const pending = try w.focus_state.newFocusListener(.{
                .context = state,
                .release = P.release,
                .callback = .{ .any = struct {
                    fn run(raw: ?*anyopaque, event: focus.WindowFocusEvent, wf: *focus.WindowFocus) bool {
                        const self = P.get(raw);
                        const id = self.id.?;
                        if (kind == .leave) {
                            var out = event.focusOut(id, wf.registry) orelse return self.binding.owner.isUpgradable();
                            defer out.deinit();
                            return self.binding.deliver(self.window, .{@as(*const focus.FocusOutEvent, &out)});
                        }
                        const matches = switch (kind) {
                            .gain => event.gainedFocus(id),
                            .enter => event.isFocusIn(id),
                            .blur => event.lostFocus(id),
                            .leave => unreachable,
                        };
                        if (!matches) return self.binding.owner.isUpgradable();
                        return self.binding.deliver(self.window, .{});
                    }
                }.run },
            });
            context.app.pending.pushBackAssumeCapacity(.{ .activate = pending.activation });
            return pending.subscription;
        }
    };
}
pub const onFocus = focusObserver(.gain).install;
pub const onFocusIn = focusObserver(.enter).install;
pub const onBlur = focusObserver(.blur).install;
pub const onFocusOut = focusObserver(.leave).install;

pub fn onFocusLost(context: anytype, w: *Window, f: anytype) !Subscription {
    const state = try pin(context, w, f);
    errdefer state.abort();
    const P = @TypeOf(state.*);
    try context.app.pending.ensureUnusedCapacity(w.allocator, 1);
    const pending = try w.focus_state.newFocusLostListener(.{ .context = state, .release = P.release, .call = struct {
        fn run(raw: ?*anyopaque, _: *focus.WindowFocus) bool {
            const self = P.get(raw);
            return self.binding.deliver(self.window, .{});
        }
    }.run });
    context.app.pending.pushBackAssumeCapacity(.{ .activate = pending.activation });
    return pending.subscription;
}

pub fn observePendingInput(context: anytype, w: *Window, f: anytype) !Subscription {
    const state = try pin(context, w, f);
    errdefer state.abort();
    const P = @TypeOf(state.*);
    return w.observePendingInput(.{ .context = state, .release = P.release, .call = struct {
        fn run(raw: ?*anyopaque, _: *keyboard.WindowKeyboard) bool {
            const self = P.get(raw);
            return self.binding.deliver(self.window, .{});
        }
    }.run });
}

pub fn observeKeystrokes(context: anytype, f: anytype) !Subscription {
    var binding = bind(context, f);
    errdefer binding.owner.deinit();
    const ObserverState = struct {
        handler: @TypeOf(binding),
        pub fn call(self: *@This(), event: *const keyboard.KeystrokeEvent, window: *Window, _: *App) void {
            _ = self.handler.deliver(window, .{event});
        }
        pub fn subscriberAlive(self: *const @This()) bool {
            return self.handler.owner.isUpgradable();
        }
        pub fn deinit(self: *@This()) void {
            self.handler.deinit();
        }
    };
    return context.app.observeKeystrokes(ObserverState{ .handler = binding });
}

/// Install while painting, on the active dispatch node. Borrow the action
/// during delivery. The dispatch tree owns the listener until frame release.
pub fn onAction(context: anytype, definition: *const actions.Definition, w: *Window, f: anytype) !void {
    const tree = &w.rendered_frame.dispatch_tree;
    if (tree.activeNodeId() == null) return error.NoActiveNode;
    const state = try pin(context, w, f);
    errdefer state.abort();
    const P = @TypeOf(state.*);
    try tree.onAction(definition, .{ .context = state, .release = P.release, .call = struct {
        fn run(raw: ?*anyopaque, action: actions.Action, phase: dispatch.DispatchPhase, propagation: *dispatch.Propagation) void {
            const self = P.get(raw);
            const cx = self.window.app;
            const previous = cx.active_propagation;
            cx.active_propagation = &propagation.active;
            defer cx.active_propagation = previous;
            _ = self.binding.deliver(self.window, .{ &action, phase });
        }
    }.run });
}

fn lifecycle(comptime quit: bool) type {
    return struct {
        pub fn install(context: anytype, f: anytype) !Subscription {
            const T = @TypeOf(context.handle.*).Value;
            var binding = bind(context, f);
            errdefer binding.owner.deinit();
            const Route = struct {
                handler: @TypeOf(binding),
                pub fn call(self: *@This(), cx: *App) !void {
                    var owner = (try self.handler.owner.upgrade()) orelse return;
                    defer owner.deinit();
                    var lease = try cx.entities.tryLease(&owner);
                    defer cx.entities.endLease(&lease);
                    var typed = app.Context(T){ .app = cx, .handle = &owner };
                    const result = try common.unwrap(self.handler.callback.runOwned(.{ lease.getMut(), &typed }));
                    if (quit and @TypeOf(result) != void) try @import("../application/events.zig").addShutdownFuture(cx, result);
                }
                pub fn deinit(self: *@This()) void {
                    self.handler.deinit();
                }
            };
            const listener = Route{ .handler = binding };
            return if (quit) context.app.onAppQuit(listener) else context.app.onAppRestart(listener);
        }
    };
}
pub const onAppQuit = lifecycle(true).install;
pub const onAppRestart = lifecycle(false).install;

/// App-level release observers bind to the original window, while an
/// entity's own observeReleaseIn also leases the observing entity.
pub fn observeReleaseIn(cx: *App, handle: anytype, w: *const Window, f: anytype) !Subscription {
    if (cx != w.app) return error.WrongContext;
    const T = @TypeOf(handle.*).Value;
    const Adapter = struct {
        id: @import("../platform_types.zig").WindowId,
        callback: @TypeOf(capture(f)),
        pub fn call(self: *@This(), entity: *T, current: *App) anyerror!void {
            const host = (current.runtime orelse return).lookup(self.id) orelse return;
            if (host.busy) return;
            host.busy = true;
            defer host.leave();
            const scope = @import("../window_context/routes.zig").CreationScope.init(current, self.id);
            defer scope.deinit();
            try common.unwrap(self.callback.runOwned(.{ entity, host.window, current }));
        }
        pub fn deinit(self: *@This(), allocator: Allocator) void {
            self.callback.deinit(allocator);
        }
    };
    return cx.observeRelease(handle, Adapter{ .id = (w.host orelse return error.NoPlatformWindow).id, .callback = capture(f) });
}
