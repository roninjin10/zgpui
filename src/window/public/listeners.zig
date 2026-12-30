//! Zig rewrite under Apache-2.0 of crates/gpui/src/window.rs and
//! window/dispatch.rs at zed-industries/gpui 8033604e6b36.
const std = @import("std");
const Window = @import("../../window.zig").Window;
const event = @import("../../interactive.zig");
const actions = @import("../../action.zig");
const dispatch = @import("../../key_dispatch.zig");
const pointer = @import("../../window_pointer.zig");
const focus = @import("../../focus.zig");
const ax = @import("../../a11y.zig");
const Phase = dispatch.DispatchPhase;
const Propagation = dispatch.Propagation;
const capture = @import("../../window_context/callback.zig").capture;
const common = @import("../../element/common.zig");
const Scope = @import("dispatch.zig").Scope;

fn requireNode(w: *const Window) !void {
    if (w.phase != .paint) return error.NotPainting;
    if (w.rendered_frame.dispatch_tree.activeNodeId() == null) return error.NoDispatchNode;
}

/// The dispatch tree owns the propagation flag for keyboard and action
/// calls. Mouse dispatch, including a gesture delivered by a timer, owns
/// the pointer flag. Preserve the caller's slot across nested dispatch.
fn Callback(comptime C: type) type {
    return struct {
        w: *Window,
        allocator: std.mem.Allocator,
        callback: C,

        fn get(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }
        fn release(raw: ?*anyopaque) void {
            const self = get(raw);
            // A retained pointer record may be destroyed after its window.
            const a = self.allocator;
            self.callback.deinit(a);
            a.destroy(self);
        }
        fn invoke(self: *@This(), active: *bool, args: anytype) void {
            const w = self.w;
            const cx = w.app;
            const saved = cx.active_propagation;
            cx.active_propagation = active;
            defer cx.active_propagation = saved;
            common.unwrap(self.callback.runOwned(args ++ .{ w, cx })) catch |err| {
                if (w.dispatching) w.interactions.report(err) else cx.recordEffectError(err);
            };
        }
    };
}

fn bind(w: *Window, f: anytype) !*Callback(@TypeOf(capture(f))) {
    const self = try w.allocator.create(Callback(@TypeOf(capture(f))));
    self.* = .{ .w = w, .allocator = w.allocator, .callback = capture(f) };
    return self;
}

/// Pointer-valued union fields identify exactly the events accepted by
/// each family, including gesture events that use mouse propagation.
fn select(comptime E: type, family: anytype) ?*const E {
    const Family = @TypeOf(family);
    inline for (@typeInfo(Family).@"union".field_names) |name| {
        if (@FieldType(Family, name) == *const E) {
            if (std.meta.activeTag(family) != @field(std.meta.Tag(Family), name)) return null;
            return @field(family, name);
        }
    }
    @compileError(@typeName(E) ++ " is not a member of " ++ @typeName(Family));
}

/// Receive (*const E, DispatchPhase, *Window, *App) anywhere in the
/// window. Touch contacts enter here as recognized mouse/gesture events.
pub fn onMouseEvent(w: *Window, comptime E: type, f: anytype) !void {
    try mouse(w, E, false, null, f);
}

/// Like onMouseEvent, with a borrowed *const Hitbox after the phase.
/// The listener chooses its own hit-test policy, including outside clicks.
pub fn onElementMouseEvent(w: *Window, hitbox: pointer.Hitbox, comptime E: type, f: anytype) !void {
    try mouse(w, E, true, hitbox, f);
}

fn mouse(w: *Window, comptime E: type, comptime element: bool, hitbox: ?pointer.Hitbox, f: anytype) !void {
    if (w.phase != .paint) return error.NotPainting;
    const state = try bind(w, f);
    errdefer w.allocator.destroy(state);
    const Box = @TypeOf(state.*);
    const Adapter = struct {
        fn call(raw: ?*anyopaque, input: event.MouseEvent, phase: Phase, box: ?pointer.Hitbox, p: *pointer.WindowPointer) void {
            const value = select(E, input) orelse return;
            const args = if (element) .{ value, phase, &box.? } else .{ value, phase };
            Box.get(raw).invoke(&p.propagating, args);
        }
    };
    const listener = pointer.MouseListener{ .context = state, .call = Adapter.call, .release = Box.release };
    if (element) try w.pointer.onElementMouseEvent(hitbox.?, listener) else try w.pointer.onMouseEvent(listener);
}

/// Receive (*const E, DispatchPhase, *Window, *App) on the focused path.
pub fn onKeyEvent(w: *Window, comptime E: type, f: anytype) !void {
    try requireNode(w);
    const state = try bind(w, f);
    errdefer w.allocator.destroy(state);
    const Box = @TypeOf(state.*);
    const Adapter = struct {
        fn call(raw: ?*anyopaque, input: event.KeyEvent, phase: Phase, propagation: *Propagation) void {
            const value = select(E, input) orelse return;
            Box.get(raw).invoke(&propagation.active, .{ value, phase });
        }
    };
    try w.rendered_frame.dispatch_tree.onKeyEvent(.{ .context = state, .call = Adapter.call, .release = Box.release });
}

/// Runs once, from target toward root, after the raw key listeners.
pub fn onModifiersChanged(w: *Window, f: anytype) !void {
    try requireNode(w);
    const state = try bind(w, f);
    errdefer w.allocator.destroy(state);
    const Box = @TypeOf(state.*);
    const Adapter = struct {
        fn call(raw: ?*anyopaque, value: *const event.ModifiersChangedEvent, _: Phase, propagation: *Propagation) void {
            Box.get(raw).invoke(&propagation.active, .{value});
        }
    };
    try w.rendered_frame.dispatch_tree.onModifiersChanged(.{ .context = state, .call = Adapter.call, .release = Box.release });
}

/// Borrow a context. The current dispatch node retains its own copy.
pub fn setKeyContext(w: *Window, context: @import("../../keymap.zig").KeyContext) !void {
    try requireNode(w);
    try w.rendered_frame.dispatch_tree.setKeyContext(context);
}

/// Pass an action type for a typed *const T callback, or a runtime
/// *const Definition for *const Action. Both also receive phase, window and
/// app. Bubble handlers consume the action unless they call App.propagate.
pub fn onAction(w: *Window, action_type: anytype, f: anytype) !void {
    try onActionWhen(w, true, action_type, f);
}

/// A false condition consumes the capture without installing a listener.
pub fn onActionWhen(w: *Window, condition: bool, action_type: anytype, f: anytype) !void {
    if (w.phase != .paint) return error.NotPainting;
    if (!condition) {
        var unused = capture(f);
        unused.deinit(w.allocator);
        return;
    }
    try requireNode(w);
    const typed = @TypeOf(action_type) == type;
    const definition: *const actions.Definition = if (typed) actions.definitionFor(action_type) else action_type;
    const state = try bind(w, f);
    errdefer w.allocator.destroy(state);
    const Box = @TypeOf(state.*);
    const Adapter = struct {
        fn call(raw: ?*anyopaque, command: actions.Action, phase: Phase, propagation: *Propagation) void {
            const self = Box.get(raw);
            const payload = if (typed) command.cast(action_type).? else &command;
            const started = self.w.beginActionProfile(command);
            defer if (started) self.w.endActionProfile();
            self.invoke(&propagation.active, .{ payload, phase });
        }
    };
    try w.rendered_frame.dispatch_tree.onAction(definition, .{ .context = state, .call = Adapter.call, .release = Box.release });
}

/// Dispatch synchronously. The keyboard owns global capture/bubble, path
/// snapshots and cursor policy. A nested action cannot close the host
/// until all its listeners and their destructors have returned.
pub fn dispatchActionOnNode(w: *Window, node: ?dispatch.DispatchNodeId, action: actions.Action) !void {
    // Focus callbacks run after publication and can target the new path.
    if (w.invalid_frame or (w.phase != .idle and (w.phase != .publishing or w.rendered_frame.previous != null)))
        return error.FrameUnavailable;
    if (w.host) |h| if (h.closing) return error.WindowClosed;
    var scope = Scope.init(w);
    defer scope.deinit();
    _ = try w.keyboard.dispatchActionOnNode(node, action);
    try w.interactions.checkCallbacks();
}

/// Target the node rendering this handle, independently of current focus.
/// An unmounted handle has no route, including no global fallback.
pub fn dispatchActionIn(w: *Window, handle: *const focus.FocusHandle, action: actions.Action) !void {
    if (handle.state != w.app.focus_registry.state) return error.ForeignFocusHandle;
    const node = w.rendered_frame.dispatch_tree.focusableNodeId(handle.id) orelse return;
    try dispatchActionOnNode(w, node, action);
}

/// An accessibility listener receives (?*const ActionData, *Window, *App).
pub fn onA11yAction(w: *Window, node: ax.NodeId, action: ax.Action, f: anytype) !void {
    const state = try bind(w, f);
    errdefer w.allocator.destroy(state);
    const Box = @TypeOf(state.*);
    const Adapter = struct {
        fn call(raw: ?*anyopaque, data: ?*const ax.ActionData, _: *anyopaque, _: *anyopaque) void {
            const self = Box.get(raw);
            const cx = self.w.app;
            common.unwrap(self.callback.runOwned(.{ data, self.w, cx })) catch |err| cx.recordEffectError(err);
        }
    };
    try w.a11y.addActionListener(node, action, .{ .context = state, .call = Adapter.call, .release = Box.release });
}

/// Return allocator-owned JSON when accessibility capture is enabled.
pub fn debugA11yTreeJson(w: *const Window, allocator: std.mem.Allocator) !?[]u8 {
    return w.a11y.debugTreeJson(allocator);
}
