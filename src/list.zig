//! Virtualized variable-height rows. A view keeps a ListState across draws.
//! Changes to offscreen row heights must be reported with remeasureItems,
//! splice or reset. UniformList is cheaper for equal-height rows.
//! Port of crates/gpui/src/elements/list.rs (Apache-2.0).

const state = @import("list/state.zig");
const impl = @import("list/element.zig");

pub const List = impl.List;
pub const ListPrepaintState = impl.ListPrepaintState;
pub const ListState = state.ListState;
pub const ListOffset = state.ListOffset;
pub const ListAlignment = state.ListAlignment;
pub const ListSizingBehavior = state.ListSizingBehavior;
pub const ListHorizontalSizingBehavior = state.ListHorizontalSizingBehavior;
pub const ListMeasuringBehavior = state.ListMeasuringBehavior;
pub const ListScrollEvent = state.ListScrollEvent;
pub const FollowMode = state.FollowMode;
pub const RowRange = state.RowRange;

/// Keeps a clone of the state. The renderer takes (index, window, app) and
/// returns an element, optionally fallible. Renderer values transfer on
/// entry, while pointers borrow their targets.
pub fn list(comptime W: type, rows: ListState(W), render_item: anytype) !List(W) {
    return List(W).init(rows, render_item);
}

test {
    _ = @import("list/tests.zig");
    _ = @import("uniform_list.zig");
}
