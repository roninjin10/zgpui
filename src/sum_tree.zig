//! Persistent, summarized B+ trees, cursors and ordered collections.
//! Zig rewrite under Apache-2.0 of zed-industries/gpui crates/sum_tree/src
//! (8033604e6b36262fd4548998ff5d0091d824ff37).
//!
//! Use SumTree(T) when T declares Summary and summary(self: *const T, cx).
//! SumTreeWith(T, Ops) takes the same declarations on a separate namespace.
//! Summary.zero(cx) and summary.addSummary(&other, cx) define an associative,
//! ordered fold. Declare Summary.Context for a non-void context. Contextless
//! implementations may omit the final argument. Dimensions implement the
//! same two operations over Summary. A seek target supplies cmp(&position, cx)
//! returning std.math.Order, or uses ordinary ordering. Keyed trees additionally
//! declare Key (an ordered dimension) and key(self: *const T).
//!
//! Inputs are borrowed. Plain values are copied. For owned resources provide
//! cloneItem(self: *const T, allocator) Allocator.Error!T and
//! deinitItem(self: *T, allocator) void on the item or Ops. Summaries and
//! dimensions are copyable values. Set pub const summary_borrows_item = true
//! if a summary points into its item, so moves refresh those pointers. This
//! defaults to true for items with cloneItem and false for plain values.
//! Keep any storage borrowed by summaries alive. Each tree handle owns
//! one root reference. Use clone for a snapshot and deinit each handle once.
//! Cursors, iterators and lookup results borrow their tree until mutation or
//! deinit. Keep a snapshot to traverse while editing a different handle.
//! Independent snapshots may cross threads with thread-safe items/allocators.

const impl = @import("sum_tree/tree.zig");
const traits = @import("sum_tree/traits.zig");
const maps = @import("sum_tree/tree_map.zig");
pub const TREE_BASE = impl.TREE_BASE;
pub const Bias = traits.Bias;
pub const NoSummary = traits.NoSummary;
pub const Dimensions = traits.Dimensions;
pub const fromSummary = traits.fromSummary;
pub const withAddedSummary = traits.withAddedSummary;
pub const SumTreeWith = impl.SumTreeWith;
pub const TreeMap = maps.TreeMap;
pub const TreeSet = maps.TreeSet;
pub const MapSeekTarget = maps.MapSeekTarget;
pub const property_test = @import("sum_tree/property_test.zig");

/// The item type provides its own summary and optional key operations.
pub fn SumTree(comptime T: type) type {
    return SumTreeWith(T, T);
}

pub fn Node(comptime T: type) type {
    return SumTree(T).Node;
}

pub fn Edit(comptime T: type) type {
    return SumTree(T).Edit;
}

pub fn Cursor(comptime T: type, comptime D: type) type {
    return SumTree(T).Cursor(D);
}

pub fn Iter(comptime T: type) type {
    return SumTree(T).Iter;
}

pub fn FilterCursor(comptime T: type, comptime D: type, comptime F: type) type {
    return SumTree(T).FilterCursor(D, F);
}

test {
    _ = @import("sum_tree/tests.zig");
    _ = maps;
    _ = property_test;
}
