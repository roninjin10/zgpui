//! IntoElement, RenderOnce and the IntoElement derive. Zig rewrite under
//! Apache-2.0 of zed-industries/gpui crates/gpui/src/{element,view,util}.rs
//! and crates/gpui_macros/src/derive_into_element.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const elements = @import("../element.zig");
const hooks = @import("element.zig");
const App = @import("../app.zig").App;
const Source = std.lang.SourceLocation;

/// Match the renderer's text, concrete element, custom conversion, entity
/// and component resolution. An optional *root* has to produce one element,
/// so erase its payload or use a hidden Empty. In child lists the parent
/// skips absent entries altogether. Fluent operations apply before conversion.
pub fn IntoElement(comptime W: type, comptime T: type) type {
    const UI = elements.Elements(W);
    const Fluent = elements.FluentBuilder(T);
    return struct {
        const Self = @This();
        pub const Element = switch (@typeInfo(T)) {
            .optional, .null => UI.AnyElement,
            // Blanket identity takes precedence, including when a concrete
            // element re-exports this namespace's intoElement method.
            else => if (std.meta.hasFn(T, "requestLayout") and @hasDecl(T, "RequestLayoutState"))
                UI.Element(T)
            else
                UI.Element(UI.IntoElement(T)),
        };

        pub const map = Fluent.map;
        pub const when = Fluent.when;
        pub const whenElse = Fluent.whenElse;
        pub const whenSome = Fluent.whenSome;
        pub const whenNone = Fluent.whenNone;

        /// Transfer the input, keeping the concrete type where possible.
        pub fn intoElement(value: T) anyerror!Element {
            if (T == Element) return value;
            switch (@typeInfo(T)) {
                .null => return UI.intoAny(UI.Empty{}),
                .optional => return if (value) |some| IntoElement(W, @TypeOf(some)).intoAnyElement(some) else UI.intoAny(UI.Empty{}),
                else => return UI.intoElement(value),
            }
        }

        /// Default implementation for a converter. A concrete element may
        /// provide its own intoAny, for instance to forward an owned handle.
        pub fn intoAnyElement(value: T) anyerror!UI.AnyElement {
            if (comptime hooks.overrides(T, "intoAnyElement", Self.intoAnyElement)) return value.intoAnyElement();
            // Avoid carrying a concrete element through an identity
            // conversion's error union before writing it into the arena.
            if (T == Element) return hooks.Element(W, Element).intoAny(value);
            return hooks.Element(W, Element).intoAny(try Self.intoElement(value));
        }
    };
}

/// Convert once without rendering. Useful when the caller wants to inspect
/// or further configure the result before erasing it.
pub fn intoElement(comptime W: type, value: anytype) anyerror!IntoElement(W, @TypeOf(value)).Element {
    return IntoElement(W, @TypeOf(value)).intoElement(value);
}

/// Dispatch custom erasure before the default IntoElement implementation.
pub fn intoAnyElement(comptime W: type, value: anytype) anyerror!elements.AnyElement(W) {
    return IntoElement(W, @TypeOf(value)).intoAnyElement(value);
}

/// The receiver must be consumed, unlike the mutable receiver of Render.
/// A generic window or app parameter is resolved against the actual host.
pub fn RenderOnce(comptime W: type, comptime T: type) type {
    if (!std.meta.hasFn(T, "render")) @compileError(@typeName(T) ++ " must declare pub fn render(self, window, cx)");
    const params = @typeInfo(@TypeOf(T.render)).@"fn".param_types;
    if (params.len != 3 or (params[0] != null and params[0] != T))
        @compileError(@typeName(T) ++ ".render must take (self by value, *Window, *App)");
    const Render = elements.Elements(W).RenderOnce(T);
    return struct {
        pub const Output = Render.Output;
        pub const Element = IntoElement(W, Output).Element;

        /// The component owns its resources during render, even on error.
        pub fn render(value: T, window: *W, cx: *App) anyerror!Output {
            return Render.render(value, window, cx);
        }

        /// Render now and transfer the result to an owned erased handle.
        pub fn renderAny(value: T, window: *W, cx: *App) anyerror!elements.AnyElement(W) {
            return intoAnyElement(W, try render(value, window, cx));
        }
    };
}

/// Derive the consuming methods for a concrete instantiation of a component.
/// Export the methods on T or use them directly on this namespace. ViewElement
/// owns the unrendered value until layout, preserving view scopes and profiling.
/// Minimal window hosts without a view adapter use the renderer's Component.
/// Use the At variants with @src() for the exact lexical construction site.
pub fn deriveIntoElement(comptime W: type, comptime T: type) type {
    const UI = elements.Elements(W);
    const has_views = std.meta.hasFn(W, "viewElement");
    const Component = if (has_views) @import("../view.zig").ViewElement(W, T) else UI.Component(T);
    _ = RenderOnce(W, T).Element;
    return struct {
        const Self = @This();
        pub const Element = Component;

        /// Defer the consuming render until the layout pass.
        pub fn intoElement(value: T) Element {
            return Component.init(value);
        }

        /// Capture an inspector location without touching the component.
        pub fn intoElementAt(value: T, source: Source) Element {
            const result = Self.intoElement(value);
            if (comptime std.meta.hasFn(Component, "withSource")) return result.withSource(source);
            return result;
        }

        /// Erase the view directly, avoiding a second conversion of T.
        pub noinline fn intoAnyElement(value: T) anyerror!UI.AnyElement {
            return UI.intoAny(Self.intoElement(value));
        }

        /// Erase the view with a location supplied by the composing caller.
        pub noinline fn intoAnyElementAt(value: T, source: Source) anyerror!UI.AnyElement {
            return UI.intoAny(intoElementAt(value, source));
        }
    };
}
