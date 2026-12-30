//! Zig rewrite under Apache-2.0 of crates/gpui/src/window/focus.rs,
//! focus.rs, window.rs and app/context.rs at zed-industries/gpui 8033604e6b36.
const std = @import("std");
const Window = @import("../../window.zig").Window;
const app = @import("../../app.zig");
const App = app.App;
const entity = @import("../../entity.zig");
const focus = @import("../../focus.zig");
const FocusHandle = focus.FocusHandle;
const FocusId = focus.FocusId;
const Subscription = @import("../../subscription.zig").Subscription;
const capture = @import("../../window_context/callback.zig").capture;
const common = @import("../../element/common.zig");

/// Structural protocol for a view or its Entity. The returned handle is
/// owned. Reading an entity validates its app, generation and lease.
pub fn Focusable(comptime T: type) type {
    const is_entity = @hasDecl(T, "Value") and T == entity.Entity(T.Value);
    const V = if (is_entity) T.Value else T;
    if (!std.meta.hasFn(V, "focusHandle")) @compileError(@typeName(V) ++ " must implement focusHandle(*const App)");
    return struct {
        pub fn focusHandle(value: *const T, cx: *const App) anyerror!FocusHandle {
            const view = if (is_entity) try cx.entities.tryRead(value) else value;
            return view.focusHandle(cx);
        }
    };
}

/// A managed view emits this event to ask its owner to remove it.
pub const DismissEvent = struct {};

/// Zig Context(T) can emit any typed event. Expose the render and focus
/// protocols together with a typed dismissal operation.
pub fn ManagedView(comptime T: type) type {
    const F = Focusable(T);
    const R = Window.E.Render(T);
    _ = R.Output;
    return struct {
        pub const focusHandle = F.focusHandle;
        pub const render = R.render;
        pub const renderAny = R.renderAny;
        pub fn dismiss(cx: *app.Context(T)) !void {
            try cx.emit(DismissEvent{});
        }
    };
}

/// The current live focus may differ from the last painted focus. Caller
/// owns the returned handle. A dropped ID cannot be resurrected.
pub fn focused(w: *const Window) ?FocusHandle {
    return w.focus_state.focused();
}

/// Return the closest surviving ancestor only during a focus-lost callback.
pub fn focusLostRestoreTarget(w: *const Window) ?FocusHandle {
    return w.focus_state.focusLostRestoreTarget(&w.rendered_frame.dispatch_tree);
}

/// Blur, clear pending input and disable subsequent focus changes.
pub fn disableFocus(w: *Window) void {
    w.focus_state.disableFocus();
}

/// Test current focus without consulting the frame being built.
pub fn hasFocusIn(w: *const Window, ids: []const FocusId) bool {
    return w.focus_state.hasFocusIn(ids);
}

/// Resolve the last published occurrence. This also lets FocusHandle use
/// the window directly for isRendered and dispatchAction.
pub fn focusableNodeId(w: *const Window, id: FocusId) ?@import("../../key_dispatch.zig").DispatchNodeId {
    return w.rendered_frame.dispatch_tree.focusableNodeId(id);
}

/// Check containment in the published tree, including identity.
pub fn focusContains(w: *const Window, ancestor: FocusId, child: FocusId) bool {
    return w.rendered_frame.dispatch_tree.focusContains(ancestor, child);
}

/// Whether this handle is mounted in the window's most recent frame.
pub fn isFocusRendered(w: *const Window, handle: *const FocusHandle) bool {
    return handle.state == w.app.focus_registry.state and focusableNodeId(w, handle.id) != null;
}

/// Include the focused node itself as well as its ancestors.
pub fn containsFocused(w: *const Window, handle: *const FocusHandle) bool {
    return handle.state == w.app.focus_registry.state and handle.containsFocused(&w.focus_state, &w.rendered_frame.dispatch_tree);
}

/// Include the focused node itself as well as its descendants.
pub fn withinFocused(w: *const Window, handle: *const FocusHandle) bool {
    return handle.state == w.app.focus_registry.state and handle.withinFocused(&w.focus_state, &w.rendered_frame.dispatch_tree);
}

/// Keep tab events balanced even when the body fails. Group termination
/// failures are reported by Window.draw through popElementTabGroup.
pub fn withTabGroup(w: *Window, index: ?isize, body: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(body, .{w}))) {
    if (index == null) return entity.invoke(body, .{w});
    if (w.phase != .paint) return error.NotPainting;
    try w.pushElementTabGroup(index, null);
    defer w.popElementTabGroup();
    return entity.invoke(body, .{w});
}

const Kind = enum { gained, blurred, enter, leave, lost };

fn listen(w: *Window, comptime kind: Kind, handle: ?*const FocusHandle, f: anytype) !Subscription {
    if (handle) |h| if (h.state != w.app.focus_registry.state) return error.ForeignFocusHandle;
    const State = struct {
        // A retained subscription can outlive the window. Only dispatch
        // dereferences w, never cancellation or final capture destruction.
        w: *Window,
        allocator: std.mem.Allocator,
        id: if (kind == .lost) void else FocusId,
        callback: @TypeOf(capture(f)),

        fn get(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }
        fn release(raw: ?*anyopaque) void {
            const self = get(raw);
            self.callback.deinit(self.allocator);
            self.allocator.destroy(self);
        }
        fn run(self: *@This(), args: anytype) void {
            const cx = self.w.app;
            common.unwrap(self.callback.runOwned(args ++ .{ self.w, cx })) catch |err| cx.recordEffectError(err);
        }
        fn lost(raw: ?*anyopaque, _: *focus.WindowFocus) bool {
            get(raw).run(.{});
            return true;
        }
        fn changed(raw: ?*anyopaque, event: focus.WindowFocusEvent, state: *focus.WindowFocus) bool {
            const self = get(raw);
            switch (kind) {
                .gained => if (event.gainedFocus(self.id)) self.run(.{}),
                .blurred => if (event.lostFocus(self.id)) self.run(.{}),
                .enter => if (event.isFocusIn(self.id)) self.run(.{}),
                .leave => if (event.focusOut(self.id, state.registry)) |out| {
                    var borrowed = out;
                    defer borrowed.deinit();
                    self.run(.{&borrowed});
                },
                .lost => unreachable,
            }
            return true;
        }
    };
    // Reserve the same activation effect used by App.observe before
    // transferring the callback, so failed insertion cannot consume it.
    const cx = w.app;
    try cx.pending.ensureUnusedCapacity(cx.allocator, 1);
    const state = try w.allocator.create(State);
    errdefer w.allocator.destroy(state);
    state.* = .{
        .w = w,
        .allocator = w.allocator,
        .id = if (kind == .lost) {} else handle.?.id,
        .callback = capture(f),
    };
    const pending = if (kind == .lost)
        try w.focus_state.newFocusLostListener(.{ .context = state, .call = State.lost, .release = State.release })
    else
        try w.focus_state.newFocusListener(.{ .context = state, .callback = .{ .any = State.changed }, .release = State.release });
    cx.pending.pushBackAssumeCapacity(.{ .activate = pending.activation });
    return pending.subscription;
}

/// Notify when focus enters this subtree, excluding moves within it.
pub fn onFocusIn(w: *Window, handle: *const FocusHandle, f: anytype) !Subscription {
    return listen(w, .enter, handle, f);
}

/// Notify when focus leaves this subtree. The first argument is a borrowed
/// *const FocusOutEvent. Clone its weak blurred handle to retain it.
pub fn onFocusOut(w: *Window, handle: *const FocusHandle, f: anytype) !Subscription {
    return listen(w, .leave, handle, f);
}

/// Notify when the rendered focus path disappears, before subtree events.
pub fn onFocusLost(w: *Window, f: anytype) !Subscription {
    return listen(w, .lost, null, f);
}

/// Notify only when this handle becomes the focused leaf.
pub fn onFocus(w: *Window, handle: *const FocusHandle, f: anytype) !Subscription {
    return listen(w, .gained, handle, f);
}

/// Notify only when this handle ceases to be the focused leaf.
pub fn onBlur(w: *Window, handle: *const FocusHandle, f: anytype) !Subscription {
    return listen(w, .blurred, handle, f);
}
