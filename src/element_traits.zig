//! Public element and component protocols. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/element.rs, crates/gpui/src/view.rs,
//! crates/gpui/src/util.rs and crates/gpui_macros/src/derive_into_element.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Element(W, E) exposes the low-level hooks with defaults. Use the existing
//! element.Drawable(W, E) to drive the phases, or intoAnyElement(W, value)
//! to transfer a tree to the renderer. IntoElement(W, T).Element is the
//! concrete result, which can be determined without rendering or boxing.
//!
//!     const Badge = struct {
//!         const Derived = traits.deriveIntoElement(Window, @This());
//!         pub const intoElement = Derived.intoElement;
//!         pub const intoAnyElement = Derived.intoAnyElement;
//!         caption: []const u8,
//!
//!         pub fn render(self: @This(), _: *Window, _: *App) []const u8 {
//!             return self.caption;
//!         }
//!     };
//!
//!     const composed = try traits.children(Window, parent, .{ badge, maybe_icon });
//!
//! ParentElement(W, P).child and .children borrow a mutable parent and
//! return its pointer for chaining. The free functions consume the parent
//! and return it by value. Both forms consume their input elements, even on
//! error. Passing a slice transfers its entries but leaves storage with the
//! caller. Pass an iterator by pointer to borrow its unvisited suffix.
//! See ParentElement for the contract of extend and iterator adapters.
//!
//! Handle ownership, arena lifetime, and allocator conventions are shared
//! with element.zig. Anonymous components render once, during layout. A
//! consuming render or conversion must release or transfer its own input
//! even on failure. Borrowed props must live until the frame ends.
const conversion = @import("element_traits/conversion.zig");
const parent = @import("element_traits/parent.zig");

pub const Element = @import("element_traits/element.zig").Element;
pub const IntoElement = conversion.IntoElement;
pub const intoElement = conversion.intoElement;
pub const intoAnyElement = conversion.intoAnyElement;
pub const RenderOnce = conversion.RenderOnce;
pub const deriveIntoElement = conversion.deriveIntoElement;
pub const ParentElement = parent.ParentElement;
pub const child = parent.child;
pub const children = parent.children;

test {
    _ = @import("element_traits/tests.zig");
}
