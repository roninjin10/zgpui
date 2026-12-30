//! Deferred pass storage and priority rounds. Zig rewrite under Apache-2.0
//! of crates/gpui/src/window.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const t = @import("types.zig");
const replay = @import("replay.zig");
const element = @import("../element.zig");
const common = @import("../element/common.zig");
const entity = @import("../entity.zig");
const style = @import("../style.zig");
const g = @import("../geometry.zig");
const App = @import("../app.zig").App;
const Node = @import("../key_dispatch.zig").DispatchNodeId;
const Allocator = std.mem.Allocator;
const Mask = style.ContentMask(g.Pixels);
const Id = t.DeferredDrawId;

/// The element and its arena handle last only through the first paint.
/// The path, text styles, layouts and accessed entities survive cached reuse.
pub fn DeferredDraw(comptime P: type) type {
    return struct {
        const Self = @This();
        arena: std.heap.ArenaAllocator,
        current_view: entity.EntityId,
        parent_node: Node,
        priority: usize,
        element_id_stack: element.GlobalElementId,
        text_style_stack: []const style.TextStyleRefinement,
        content_mask: ?Mask,
        rem_size: g.Pixels,
        absolute_offset: g.Point(g.Pixels),
        body: ?P.Element,
        record: ?element.FrameRecordId = null,
        prepaint_layouts: replay.LayoutRange = .{},
        paint_layouts: replay.LayoutRange = .{},
        accessed_entities: entity.EntitySet = .empty,

        pub fn init(a: Allocator, window: anytype, node: Node, body: P.Element, offset: g.Point(g.Pixels), priority: usize, mask: ?Mask) !Self {
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            // The built-in window has already folded inherited fields
            // into the innermost layer. A custom host may keep raw patches.
            const stack = window.text_style_stack.items;
            const source = if (@TypeOf(window) == *@import("../window.zig").Window)
                stack[stack.len -| 1..]
            else
                stack;
            const styles = try arena.allocator().alloc(style.TextStyleRefinement, source.len);
            for (styles, source) |*dest, src| dest.* = try replay.copyStyle(arena.allocator(), src);
            return .{
                .arena = arena,
                .current_view = window.currentView(),
                .parent_node = node,
                .priority = priority,
                .element_id_stack = try window.element_id_stack.globalId(),
                .text_style_stack = styles,
                .content_mask = mask,
                .rem_size = window.remSize(),
                .absolute_offset = offset,
                .body = body,
            };
        }

        pub fn deinit(self: *Self, a: Allocator) void {
            common.drop(a, &self.body);
            self.accessed_entities.deinit(a);
            self.element_id_stack.deinit();
            self.arena.deinit();
        }
    };
}

/// W supplies element_id_stack and text_style_stack, the rendered view
/// hooks used by replay.zig, and paired push/pop methods for RemSize,
/// AbsoluteElementOffset and ContentMask. A null mask adds no clipping.
pub fn Methods(comptime F: type) type {
    return struct {
        pub fn deferDraw(frame: *F, w: anytype, body: F.Element, offset: g.Point(g.Pixels), priority: usize, mask: ?Mask) !Id {
            const node = frame.dispatch_tree.activeNodeId() orelse return error.NoActiveNode;
            const a = frame.allocator;
            try frame.active_deferred_draws.ensureUnusedCapacity(a, 1);
            try frame.deferred_draws.reserve(a);
            const draw = try F.Draw.init(a, w, node, body, offset, priority, mask);
            const id = frame.deferred_draws.insertReserved(draw);
            errdefer {
                var discarded = frame.deferred_draws.remove(id).?;
                discarded.body = null;
                discarded.deinit(a);
            }
            try frame.records.pushDeferredDraw(id);
            frame.active_deferred_draws.appendAssumeCapacity(id);
            return id;
        }

        fn before(frame: *const F, lhs: Id, rhs: Id) bool {
            return frame.deferred_draws.get(lhs).?.priority < frame.deferred_draws.get(rhs).?.priority;
        }

        /// Work on a detached element. A nested deferred draw may relocate
        /// both the slot array and active IDs during either callback.
        fn run(frame: *F, id: Id, w: anytype, cx: *App, comptime prepaint: bool) anyerror!void {
            const slot = frame.deferred_draws.getMut(id) orelse return error.StaleDeferredDraw;
            const draw = slot.*;
            if (draw.body == null) {
                const record = draw.record orelse return error.MissingRecording;
                if (prepaint) {
                    try cx.entities.extendAccessed(&draw.accessed_entities);
                    try frame.reuseStandalone(record, draw.parent_node, w.focusedId());
                } else {
                    try frame.reusePaintRecord(record, &slot.prepaint_layouts, &slot.paint_layouts, &w.layouts);
                }
                return;
            }
            var body = draw.body.?;
            // Discovery order can differ from final priority order. Record
            // into an isolated pointer buffer until attachment to the root.
            var saved: F.Pointer = undefined;
            if (prepaint and F.Pointer != void) {
                if (frame.pointer) |p| {
                    saved = p.*;
                    p.* = .{};
                }
            }
            defer if (prepaint and F.Pointer != void) {
                if (frame.pointer) |p| {
                    p.deinit(frame.allocator);
                    p.* = saved;
                }
            };
            slot.body = null;
            var put_back = true;
            defer {
                if (put_back) {
                    frame.deferred_draws.getMut(id).?.body = body;
                } else common.drop(frame.allocator, &body);
            }
            defer w.element_id_stack.clear();
            for (draw.element_id_stack.ids) |key| try w.element_id_stack.push(key);
            const previous_styles = w.text_style_stack.items.len;
            defer w.text_style_stack.items.len = previous_styles;
            if (prepaint) {
                if (@TypeOf(w) == *@import("../window.zig").Window) {
                    for (draw.text_style_stack) |*patch| try w.pushTextStyle(patch);
                } else try w.text_style_stack.appendSlice(frame.allocator, draw.text_style_stack);
            }
            try frame.dispatch_tree.setActiveNode(draw.parent_node);
            const start = w.layouts.layoutIndex();
            const record = if (prepaint) try frame.beginStandalonePrepaint() else draw.record orelse return error.MissingRecording;
            if (!prepaint) try frame.beginPaint(record);
            var entered = true;
            defer if (entered) frame.leaveRecord();
            var access = try replay.AccessScope.begin(&cx.entities);
            defer access.deinit();
            {
                try common.unwrap(w.pushRenderedView(draw.current_view));
                defer w.popRenderedView();
                try common.unwrap(w.pushRemSize(draw.rem_size));
                defer w.popRemSize();
                if (prepaint) try common.unwrap(w.pushAbsoluteElementOffset(draw.absolute_offset));
                defer if (prepaint) w.popAbsoluteElementOffset();
                try common.unwrap(w.pushContentMask(draw.content_mask));
                defer w.popContentMask();
                if (prepaint) {
                    var focus = try body.prepaint(w, cx);
                    common.drop(cx.allocator, &focus);
                } else try body.paint(w, cx);
            }
            var accessed = try access.finish();
            defer accessed.deinit(cx.allocator);
            entered = false;
            if (prepaint) try frame.endPrepaint() else try frame.endPaint();
            const dest = frame.deferred_draws.getMut(id).?;
            try replay.mergeAccesses(frame.allocator, &dest.accessed_entities, &accessed);
            const range: replay.LayoutRange = .{ .generation = frame.records.generation(), .start = start, .end = w.layouts.layoutIndex() };
            if (prepaint) {
                dest.record = record;
                dest.prepaint_layouts = range;
            } else {
                dest.paint_layouts = range;
                put_back = false;
            }
        }

        pub fn prepaintDeferredDraws(frame: *F, start: usize, w: anytype, cx: *App) anyerror!void {
            if (!frame.records.isAtRoot() or w.element_id_stack.ids.items.len != 0) return error.UnbalancedFrame;
            const ids = &frame.active_deferred_draws;
            if (start > ids.items.len) return error.InvalidRange;
            var from = start;
            var depth: usize = 0;
            while (from < ids.items.len) : (depth += 1) {
                if (depth >= 10) return error.DeferredDepthExceeded;
                const end = ids.items.len;
                std.mem.sort(Id, ids.items[from..end], frame, before);
                for (from..end) |i| try run(frame, ids.items[i], w, cx, true);
                from = end;
            }
            std.mem.sort(Id, ids.items[start..], frame, before);
            try frame.records.current().prepaint_children.ensureUnusedCapacity(frame.allocator, ids.items.len - start);
            for (ids.items[start..]) |id| {
                const record = frame.deferred_draws.get(id).?.record orelse return error.MissingRecording;
                try frame.replayPointer(record, true);
                try frame.records.attachPrepaintChild(record);
            }
        }
        pub fn paintDeferredDraws(frame: *F, start: usize, end: usize, w: anytype, cx: *App) anyerror!void {
            if (!frame.records.isAtRoot() or w.element_id_stack.ids.items.len != 0) return error.UnbalancedFrame;
            if (start > end or end > frame.active_deferred_draws.items.len) return error.InvalidRange;
            for (start..end) |i| try run(frame, frame.active_deferred_draws.items[i], w, cx, false);
        }
    };
}
