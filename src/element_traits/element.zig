//! Low-level Element hooks. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/element.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const elements = @import("../element.zig");
const common = @import("../element/common.zig");
const App = @import("../app.zig").App;
const g = @import("../geometry.zig");
const Bounds = g.Bounds(g.Pixels);
const GlobalId = ?*const elements.GlobalElementId;

/// A consumer may bind the default method on its own type. Dispatching
/// that alias as an override would call the same function recursively.
pub fn overrides(comptime E: type, comptime name: []const u8, comptime default: anytype) bool {
    if (!std.meta.hasFn(E, name)) return false;
    const method = @field(E, name);
    return @TypeOf(method) != @TypeOf(default) or method != default;
}

/// The unboxed operations of an element, including the blanket behavior
/// for an erased handle. The caller owns both returned states. These calls
/// borrow the supplied IDs, bounds and states. Drawable manages all those
/// lifetimes, dispatch, accessibility traversal and phase ordering for a
/// normal draw. Direct callers can forward hooks from a composite element.
pub fn Element(comptime W: type, comptime T: type) type {
    const UI = elements.Elements(W);
    const E = UI.Element(T);
    const Inspector = ?*const UI.InspectorElementId;
    const Accessibility = if (@hasDecl(W, "A11y")) W.A11y else @import("../a11y.zig");
    const erased = E == UI.AnyElement;
    for (.{ "requestLayout", "prepaint", "paint" }) |name| {
        if (!std.meta.hasFn(E, name)) @compileError(@typeName(E) ++ "." ++ name ++ " must be a function");
    }
    return struct {
        const Self = @This();
        pub const RequestLayoutState = E.RequestLayoutState;
        pub const PrepaintState = E.PrepaintState;

        /// Interactive builders use id(value) to *set* an identity.
        pub fn id(value: *const E) ?elements.ElementId {
            if (comptime std.meta.hasFn(E, "elementId")) return value.elementId();
            if (comptime std.meta.hasFn(E, "id")) return value.id();
            return null;
        }

        /// Construction site used to disambiguate inspector entries.
        pub fn sourceLocation(value: *const E) ?std.lang.SourceLocation {
            if (comptime std.meta.hasFn(E, "sourceLocation")) return value.sourceLocation();
            return null;
        }

        /// Request a layout node and the typed state for both later passes.
        pub fn requestLayout(value: *E, global: GlobalId, inspector: Inspector, window: *W, cx: *App) anyerror!UI.LayoutRequest(RequestLayoutState) {
            if (erased) return .{ .layout_id = try value.requestLayout(window, cx), .state = {} };
            return value.requestLayout(global, inspector, window, cx);
        }

        /// Forward the same layout state and return the state for paint.
        pub fn prepaint(value: *E, global: GlobalId, inspector: Inspector, bounds: Bounds, layout: *RequestLayoutState, window: *W, cx: *App) anyerror!PrepaintState {
            if (erased) {
                var focus = try value.prepaint(window, cx);
                if (focus) |*handle| handle.deinit();
                return {};
            }
            return value.prepaint(global, inspector, bounds, layout, window, cx);
        }

        /// Painting borrows both states, including when a hook fails.
        pub fn paint(value: *E, global: GlobalId, inspector: Inspector, bounds: Bounds, layout: *RequestLayoutState, prepared: *PrepaintState, window: *W, cx: *App) anyerror!void {
            if (erased) return value.paint(window, cx);
            return value.paint(global, inspector, bounds, layout, prepared, window, cx);
        }

        /// An accessibility node requires a role and an identity.
        pub fn a11yRole(value: *const E) ?Accessibility.Role {
            if (comptime std.meta.hasFn(E, "a11yRole")) return value.a11yRole();
            return null;
        }

        /// Write optional properties onto an already initialized node.
        pub fn writeA11yInfo(value: *const E, node: *Accessibility.Node) anyerror!void {
            if (comptime std.meta.hasFn(E, "writeA11yInfo")) try common.unwrap(value.writeA11yInfo(node));
        }

        /// Interactive elements reserve a11ySyntheticChildren for a builder.
        pub fn a11ySyntheticChildren(value: *E, prepared: *PrepaintState, builder: *Accessibility.A11ySubtreeBuilder) anyerror!void {
            if (comptime std.meta.hasFn(E, "writeA11ySyntheticChildren")) {
                try common.unwrap(value.writeA11ySyntheticChildren(prepared, builder));
            } else if (comptime std.meta.hasFn(E, "a11ySyntheticChildren")) {
                try common.unwrap(value.a11ySyntheticChildren(prepared, builder));
            }
        }

        /// Honor a custom erasure. Re-erasing AnyElement is a move.
        pub fn intoAny(value: E) anyerror!UI.AnyElement {
            if (comptime overrides(E, "intoAny", Self.intoAny)) return value.intoAny();
            return UI.intoAny(value);
        }
    };
}
