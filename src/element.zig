//! GPUI element protocol, identity and frame storage. Port of element.rs
//! and portions of window.rs at 8033604e6b36262fd4548998ff5d0091d824ff37
//! from zed-industries/gpui (Apache-2.0).
//!
//! Bind the protocol to a window with const UI = Elements(Window). A
//! component can implement render(self, window, cx) and return an element.
//! A low-level element declares RequestLayoutState and PrepaintState and
//! implements requestLayout, prepaint and paint. UI.Empty shows the precise
//! signatures. Each hook accepts either a plain or fallible return value.
//!
//!     var scope = ElementArenaScope.enter(arena);
//!     defer scope.deinit();
//!     var root = try UI.intoAnyElement(UI.Empty{});
//!     defer root.deinit();
//!     var focus = try root.prepaintAsRoot(origin, available, window, cx);
//!     defer if (focus) |*handle| handle.deinit();
//!     try root.paint(window, cx);
//!
//! Erased handles are move-only. The frame arena owns the elements, while
//! each handle owns a checked reference. Keep borrowed data alive through
//! the frame. Elements taking a deinit allocator use the draw allocator,
//! while layout and prepaint states use the App allocator. A value created
//! with a different allocator should store that allocator and use deinit().
//!
//! Window requires LayoutId, AvailableSpace, element_id_stack, layoutBounds,
//! computeLayout, requestLayout, pushDispatchNode, popDispatchNode and
//! setActiveDispatchNode. Root positioning uses pushAbsoluteElementOffset
//! and popAbsoluteElementOffset. A window may opt into focus discovery with
//! hasFocus and focusedHandle, the inspector with inspectorEnabled and
//! buildInspectorElementId, and accessibility with the A11y module alias,
//! an a11y field and scaleFactor(). WindowMethods adds typed state helpers.
const id = @import("element/id.zig");
const storage = @import("element/arena.zig");
const state = @import("element/state.zig");
const protocol = @import("element/protocol.zig");
const draw = @import("element/draw.zig");

pub const ElementId = id.ElementId;
pub const GlobalElementId = id.GlobalElementId;
pub const PathHash = id.PathHash;
pub const ElementIdStack = id.ElementIdStack;

pub const ElementArena = storage.ElementArena;
pub const ElementArenaScope = storage.ElementArenaScope;
pub const ElementBox = storage.ElementBox;
pub const elementArena = storage.elementArena;
pub const withElementArena = storage.withElementArena;
pub const deinitThreadElementArena = storage.deinitThreadElementArena;
pub const drawInProgress = storage.drawInProgress;

pub const ElementStates = state.ElementStates;
pub const FrameRecordId = state.FrameRecordId;
pub const WindowMethods = state.WindowMethods;

pub const Elements = protocol.Elements;
pub const FluentBuilder = protocol.FluentBuilder;
pub const Phase = draw.Phase;
pub const InspectorElementPath = draw.InspectorElementPath;

/// A shorthand for callers operating on several concrete Window types.
pub fn AnyElement(comptime Window: type) type {
    return Elements(Window).AnyElement;
}

pub fn intoAnyElement(comptime Window: type, value: anytype) anyerror!AnyElement(Window) {
    return Elements(Window).intoAnyElement(value);
}

pub fn Drawable(comptime Window: type, comptime T: type) type {
    return Elements(Window).Drawable(T);
}

pub fn Empty(comptime Window: type) type {
    return Elements(Window).Empty;
}

test {
    _ = id;
    _ = storage;
    _ = state;
    _ = protocol;
    _ = @import("element/tests.zig");
}
