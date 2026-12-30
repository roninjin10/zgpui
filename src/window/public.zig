//! Public Window event and focus APIs. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs, window/{dispatch,focus,style}.rs, focus.rs
//! and app/drag.rs at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Functions take the actual Window as their first argument. The window
//! supplies its own App. Listeners accept functions, borrowed pointers or
//! owned values with a public call method. Registration moves owned captures
//! on success only. Values may provide deinit() or deinit(allocator).
//! Arguments received by a callback are borrowed for that invocation.
//!
//! Mouse and keyboard listeners belong to a paint record. Focus and entity
//! subscriptions persist across frames until canceled. Their activation
//! runs at the end of the App update. Release listeners activate immediately.
//! Unhandled callback errors surface through dispatchEvent or App.checkEffects.
//! Window.deferCallback corresponds to Rust Window::defer. The typed
//! pending-input method accepts a borrowed Entity(T) and resumes the timer
//! on release. Low-level EntityId calls rely on the keyboard release hook.
//! Event types are the concrete payloads of interactive.MouseEvent and
//! interactive.KeyEvent. Raw touch is recognized before mouse dispatch.
const Window = @import("../window.zig").Window;
const pointer = @import("../window_pointer.zig");
const CursorStyle = @import("../style.zig").CursorStyle;
const listeners = @import("public/listeners.zig");
const focus = @import("public/focus.zig");
const observers = @import("public/observers.zig");
const dispatch = @import("public/dispatch.zig");

pub const DispatchScope = dispatch.Scope;
pub const Update = dispatch.Update;
pub const requestMomentum = @import("public/host.zig").requestMomentum;

/// Compatibility spelling for direct motion without a platform cursor move.
pub const simulateMouseMove = @import("services.zig").dispatchMouseMove;
pub const onMouseEvent = listeners.onMouseEvent;
pub const onElementMouseEvent = listeners.onElementMouseEvent;
pub const onKeyEvent = listeners.onKeyEvent;
pub const onModifiersChanged = listeners.onModifiersChanged;
pub const onAction = listeners.onAction;
pub const onActionWhen = listeners.onActionWhen;
pub const setKeyContext = listeners.setKeyContext;
pub const onA11yAction = listeners.onA11yAction;
pub const debugA11yTreeJson = listeners.debugA11yTreeJson;
pub const dispatchActionOnNode = listeners.dispatchActionOnNode;
pub const dispatchActionIn = listeners.dispatchActionIn;

pub const focused = focus.focused;
pub const disableFocus = focus.disableFocus;
pub const focusLostRestoreTarget = focus.focusLostRestoreTarget;
pub const onFocusIn = focus.onFocusIn;
pub const onFocusOut = focus.onFocusOut;
pub const onFocusLost = focus.onFocusLost;
pub const onFocus = focus.onFocus;
pub const onBlur = focus.onBlur;
pub const hasFocusIn = focus.hasFocusIn;
pub const containsFocused = focus.containsFocused;
pub const withinFocused = focus.withinFocused;
pub const focusContains = focus.focusContains;
pub const focusableNodeId = focus.focusableNodeId;
pub const isFocusRendered = focus.isFocusRendered;
pub const withTabGroup = focus.withTabGroup;
pub const Focusable = focus.Focusable;
pub const DismissEvent = focus.DismissEvent;
pub const ManagedView = focus.ManagedView;

pub const observe = observers.observe;
pub const subscribe = observers.subscribe;
pub const observeRelease = observers.observeRelease;
pub const observeGlobal = observers.observeGlobal;
pub const deferCallback = observers.deferCallback;
pub const listenerFor = observers.listenerFor;
pub const handlerFor = observers.handlerFor;

/// A typed owner watches for release and automatically resumes the chord
/// timer. Use the same entity to resume the timeout explicitly.
pub fn setPendingInputTimeoutPausedFor(w: *Window, owner: anytype, paused: bool) !bool {
    const refs = owner.any_entity.ref_counts orelse return error.EntityReleased;
    if (refs != w.app.entities.ref_counts) return error.WrongContext;
    return w.keyboard.setPendingInputTimeoutPausedFor(owner, paused, w.app);
}

/// Debug builds publish this marker as an App global for the duration
/// of a debug_below subtree. An outer scope or a caller-installed marker
/// survives nested drawing, including error unwinding.
pub const DebugBelow = struct {
    owner: ?*const Window = null,

    pub fn isActive(w: *const Window) bool {
        return @import("builtin").mode == .debug and w.app.hasGlobal(DebugBelow);
    }

    pub fn enter(w: *Window) !void {
        if (!w.app.hasGlobal(DebugBelow)) try w.app.setGlobal(DebugBelow{ .owner = w });
        w.state.debug_depth += 1;
    }

    pub fn leave(w: *Window) void {
        w.state.debug_depth -= 1;
        if (w.state.debug_depth != 0) return;
        clear(w);
    }

    /// A custom element may fail between paintStyle and finishStyle.
    pub fn clear(w: *Window) void {
        const marker = w.app.tryGlobal(DebugBelow) orelse return;
        if (marker.owner != w) return;
        _ = w.app.removeGlobal(DebugBelow) catch |err| {
            w.app.recordEffectError(err);
        };
    }
};

/// Queue a tooltip during prepaint, before the overlay is measured. The
/// frame owns the tooltip on success, including when a later request wins.
pub fn setTooltip(w: *Window, tooltip: pointer.AnyTooltip) !pointer.TooltipId {
    if (w.phase != .prepaint) return error.NotPrepainting;
    return w.pointer.setTooltip(tooltip);
}

/// Test the selected tooltip using its ID and the last pointer position.
pub fn isTooltipHovered(w: *const Window, id: pointer.TooltipId) bool {
    return id.isHovered(&w.pointer);
}

/// Scrolling can reach hitboxes below a hover-only occluder.
pub fn shouldHandleScroll(w: *const Window, id: pointer.HitboxId) bool {
    return id.shouldHandleScroll(&w.pointer);
}

/// Move an owned drag into the application's shared drag state.
pub fn startLocalDrag(w: *Window, drag: pointer.AnyDrag) void {
    w.pointer.startLocalDrag(drag);
}

/// A drag suspended during platform handoff is no longer active locally.
pub fn hasActiveDrag(w: *Window) bool {
    return w.pointer.hasActiveDrag();
}

/// The returned payload is borrowed. Clone before running user code.
pub fn activeDragValue(w: *Window) ?pointer.DragValue {
    return w.pointer.activeDragValue();
}

/// An active drag overrides the cursor recorded during paint.
pub fn activeDragCursorStyle(w: *Window) ?CursorStyle {
    return w.pointer.dragState().activeDragCursorStyle();
}

/// Request a refresh if a drag is in progress.
pub fn setActiveDragCursorStyle(w: *Window, cursor: CursorStyle) bool {
    return w.pointer.setActiveDragCursorStyle(cursor);
}

/// Release the active payload and any restored platform session.
pub fn stopActiveDrag(w: *Window) bool {
    return w.pointer.stopActiveDrag();
}

test {
    _ = @import("public/tests.zig");
}
