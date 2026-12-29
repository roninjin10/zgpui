//! Render stack and invalidation. Zig rewrite under Apache-2.0 of the view
//! helpers in crates/gpui/src/window.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const entity = @import("../entity.zig");
const common = @import("../element/common.zig");
const core = @import("core.zig");
const EntityId = entity.EntityId;

/// Alias the desired methods on W. Store rendered_entity_stack as
/// std.ArrayList(EntityId), initialize it with .empty and deinit with
/// the element_id_stack allocator. The current view must be available
/// during layout, before there is a dispatch node.
///
/// The frame owns the published paths and dirty set. Process notifications
/// against that tree before drawing. Frame.finishFrame clears the dirty set.
/// Use frame_records.WindowMethods(W) for prepaintView, paintView and
/// transact. Transactions restore the frame and accessibility state. A
/// retry must pass a new drawable because render consumes the original.
pub fn WindowMethods(comptime W: type) type {
    return struct {
        pub const viewElement = core.Views(W).viewElement;

        pub fn pushRenderedView(window: *W, id: EntityId) !void {
            try window.rendered_entity_stack.append(window.element_id_stack.allocator, id);
        }

        pub fn popRenderedView(window: *W) void {
            _ = window.rendered_entity_stack.pop() orelse @panic("unbalanced rendered view stack");
        }

        pub fn currentView(window: *const W) EntityId {
            return window.rendered_entity_stack.getLastOrNull() orelse @panic("no currently rendering view");
        }

        /// The callback is borrowed synchronously, even on an error path.
        pub fn withRenderedView(window: *W, id: EntityId, callback: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(callback, .{window}))) {
            try pushRenderedView(window, id);
            defer popRenderedView(window);
            return entity.invoke(callback, .{window});
        }

        pub fn setViewId(window: *W, id: EntityId) !void {
            try window.rendered_frame.dispatch_tree.setViewId(id);
        }

        pub fn wasViewRendered(window: *const W, id: EntityId) bool {
            return window.rendered_frame.wasViewRendered(id);
        }

        /// Include every occurrence and every ancestor, so a cached parent
        /// cannot hide the notification of one of its children.
        pub fn markViewDirty(window: *W, id: EntityId) !void {
            try window.rendered_frame.markViewDirty(id);
        }
    };
}
