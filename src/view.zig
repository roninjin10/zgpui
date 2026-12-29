//! Views, render callbacks and cached element boundaries. Zig rewrite under
//! Apache-2.0 of zed-industries/gpui crates/gpui/src/view.rs and the Render
//! contracts in crates/gpui/src/element.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Bind once with const V = Views(Window). Expose pub const viewElement =
//! V.viewElement on Window so element.Elements(Window) routes Entity(T) and
//! renderable components here. V.AnyView.from(try handle.clone()) erases a
//! strong entity. V.cached(try handle.clone(), style) and any.cached(style)
//! defer rendering until prepaint and require a definite layout size.
//!
//! A Render method receives (*T, *Window, *app.Context(T)). A RenderOnce
//! method takes (T, *Window, *app.App) and consumes T even on failure.
//! Either may produce any IntoElement, directly or in an error union.
//! A custom view supplies entityId() returning EntityId or ?EntityId.
//! Its ID scopes element state under the parent path. Siblings sharing an
//! entity need distinct parent namespaces. Anonymous components use their
//! type name in all three passes.
//!
//! Handles and elements have one owner. Pass by value to transfer, clone
//! to share, and deinit unused values. Borrowed props and style slices
//! must survive the draw. Use withSource(@src()) for a caller location.
//!
//! Window integration, in addition to the contract in element.zig
//!
//!     const Methods = view.WindowMethods(@This());
//!     pub const viewElement = Methods.viewElement;
//!     pub const pushRenderedView = Methods.pushRenderedView;
//!     pub const popRenderedView = Methods.popRenderedView;
//!     pub const withRenderedView = Methods.withRenderedView;
//!     pub const currentView = Methods.currentView;
//!     pub const markViewDirty = Methods.markViewDirty;
//!     pub const wasViewRendered = Methods.wasViewRendered;
//!     const Replay = frame_records.WindowMethods(@This());
//!     pub const prepaintView = Replay.prepaintView;
//!     pub const paintView = Replay.paintView;
//!     pub const transact = Replay.transact;
//!
//! See view/test_window.zig for a working host. The render callback and
//! global ID passed to prepaintView are borrowed only for that invocation.
//! The hook writes the owned child into *?AnyElement or leaves it null for
//! a replay hit. paintView borrows this slot. Neither hook retains elements
//! across frames. Optional hooks include isInspectorPicking(cx), paired
//! beginViewProfile()/endViewProfile(start, name, phase), recordA11yViewType
//! and resolveViewRender(function) for a host-provided patch table.
const core = @import("view/core.zig");
const elem = @import("element.zig");

pub const Views = core.Views;
pub const EmptyView = core.EmptyView;
pub const WindowMethods = @import("view/window.zig").WindowMethods;
pub const WithView = @import("view/with_view.zig").WithView;
pub const withView = @import("view/with_view.zig").withView;

/// Render an entity's mutable state under its typed context.
pub fn Render(comptime W: type, comptime T: type) type {
    return elem.Elements(W).Render(T);
}

/// Render a consuming component under the app context.
pub fn RenderOnce(comptime W: type, comptime T: type) type {
    return elem.Elements(W).RenderOnce(T);
}

/// Structural adapter for Entity(T), AnyView, RenderOnce or a custom view.
pub fn View(comptime W: type, comptime T: type) type {
    return Views(W).View(T);
}

/// The concrete drawable wrapper for a view of type T.
pub fn ViewElement(comptime W: type, comptime T: type) type {
    return Views(W).ViewElement(T);
}

/// Type-erased owning view for W.
pub fn AnyView(comptime W: type) type {
    return Views(W).AnyView;
}

/// Type-erased weak view for W.
pub fn AnyWeakView(comptime W: type) type {
    return Views(W).AnyWeakView;
}

test {
    _ = @import("view/tests.zig");
}

/// Include the cross-module replay tests in the aggregate test root with
/// test { _ = view.FrameTests(frame_records); }. The generic binding keeps
/// view.zig independently buildable while sharing all concrete GPUI types.
pub const FrameTests = @import("view/frame_tests.zig").FrameTests;
