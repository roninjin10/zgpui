//! Cached view passes. Zig rewrite under Apache-2.0 of crates/gpui/src/window/replay.rs
//! and window.rs at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const element = @import("../element.zig");
const entity = @import("../entity.zig");
const App = @import("../app.zig").App;
const common = @import("../element/common.zig");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const Rect = g.Bounds(g.Pixels);
const Index = @import("../line_layout.zig").LineLayoutIndex;
const Mask = style.ContentMask(g.Pixels);

pub const LayoutRange = struct {
    generation: u64 = 0,
    start: Index = .{},
    end: Index = .{},

    /// Only the immediately preceding text cache is addressable. Relocate
    /// the range on each successful reuse, including an empty range.
    pub fn reuse(self: *LayoutRange, generation: u64, layouts: anytype) !void {
        if (self.generation == 0 or self.generation != generation -| 1) return;
        const start = layouts.layoutIndex();
        try layouts.reuseLayouts(self.start, self.end);
        self.* = .{ .generation = generation, .start = start, .end = layouts.layoutIndex() };
    }
};

/// Copy the slices borrowed by a text style into the recording's arena.
pub fn copyStyle(a: Allocator, value: anytype) !@TypeOf(value) {
    var result = value;
    if (@TypeOf(value) == style.TextStyle) {
        result.font_family = try a.dupe(u8, value.font_family);
        result.font_features = try value.font_features.clone(a);
    } else {
        if (value.font_family) |family| result.font_family = try a.dupe(u8, family);
        if (value.font_features) |features| result.font_features = try features.clone(a);
    }
    if (value.font_fallbacks) |fallbacks| result.font_fallbacks = try fallbacks.clone(a);
    if (value.text_overflow) |overflow| result.text_overflow = switch (overflow) {
        inline else => |bytes, tag| @unionInit(style.TextOverflow, @tagName(tag), try a.dupe(u8, bytes)),
    };
    return result;
}

/// A transient key borrows its text. ViewRecording.init takes a deep copy.
pub const ViewCacheKey = struct {
    bounds: Rect,
    content_mask: Mask,
    text_style: style.TextStyle,
    rem_size: g.Pixels,
    opacity_bits: u32,

    pub fn init(bounds: Rect, mask: Mask, text: style.TextStyle, rem: g.Pixels, opacity: f32) ViewCacheKey {
        return .{ .bounds = bounds, .content_mask = mask, .text_style = text, .rem_size = rem, .opacity_bits = @bitCast(opacity) };
    }
    pub fn eql(self: *const ViewCacheKey, other: *const ViewCacheKey) bool {
        return self.opacity_bits == other.opacity_bits and self.rem_size.eql(other.rem_size) and
            self.bounds.eql(other.bounds) and self.content_mask.bounds.eql(other.content_mask.bounds) and
            self.text_style.eql(other.text_style);
    }
};

/// EntityMap owns the access stack. Its pop is fallible and intentionally
/// leaves the child open on OOM. Drop only this scope on an aborted pass.
pub const AccessScope = struct {
    map: *entity.EntityMap,
    open: bool = true,

    pub fn begin(map: *entity.EntityMap) !AccessScope {
        try map.pushAccessScope();
        return .{ .map = map };
    }
    pub fn deinit(self: *AccessScope) void {
        if (self.open) {
            var abandoned = self.map.accessed_entities.scopes.pop().?;
            abandoned.deinit(self.map.allocator);
        }
    }
    pub fn finish(self: *AccessScope) !entity.EntitySet {
        const result = try self.map.popAccessScope();
        self.open = false;
        return result;
    }
};

pub fn mergeAccesses(a: Allocator, dst: *entity.EntitySet, from: *const entity.EntitySet) !void {
    try dst.ensureUnusedCapacity(a, from.count());
    var it = from.keyIterator();
    while (it.next()) |id| dst.putAssumeCapacity(id.*, {});
}

pub const ViewRecording = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    record: element.FrameRecordId,
    prepaint_layouts: LayoutRange = .{},
    paint_layouts: LayoutRange = .{},
    cache_key: ViewCacheKey,
    accessed_entities: entity.EntitySet = .empty,

    pub fn init(a: Allocator, id: element.FrameRecordId, key: ViewCacheKey) !ViewRecording {
        var result: ViewRecording = .{ .allocator = a, .arena = .init(a), .record = id, .cache_key = key };
        errdefer result.deinit();
        result.cache_key.text_style = try copyStyle(result.arena.allocator(), key.text_style);
        return result;
    }
    pub fn deinit(self: *ViewRecording) void {
        self.accessed_entities.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }
};

/// W owns rendered_frame, element_states and a line layout cache named
/// layouts. Supply pushRenderedView(id), popRenderedView(), contentMask(),
/// textStyle(), remSize(), elementOpacity(), focusedId(), optionally isViewDirty(id),
/// isA11yActive(), isInspectorPicking(cx), refreshing, requestAnimationFrame()
/// and the group hooks documented on FrameRecords.outerGroupsMatch and
/// rebindOuterGroups. render(window, cx) produces an owned P.Element.
/// prepaintView updates *?Element in place. A cache hit leaves it null.
/// The caller owns any non-null element through paint and destroys it.
pub fn WindowMethods(comptime W: type) type {
    return struct {
        const E = @FieldType(W, "rendered_frame").Element;
        const State = element.WindowMethods(W);

        /// Call a retryable prepaint operation with the window. A failed
        /// operation unwinds accessibility, dispatch, states and text together.
        pub fn transact(w: *W, callback: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(callback, .{w}))) {
            const frame = &w.rendered_frame;
            const point = try frame.checkpoint(&w.layouts);
            const supports_a11y = @hasField(W, "a11y");
            const active = supports_a11y and w.a11y.isActive();
            const a11y = if (supports_a11y) (if (active) w.a11y.beginTransaction() else null) else null;
            defer if (supports_a11y and active) w.a11y.endTransaction();
            const result = common.unwrap(entity.invoke(callback, .{w})) catch |err| {
                if (supports_a11y and active) w.a11y.rollback(a11y.?);
                try frame.rollbackCheckpoint(point, &w.layouts);
                return err;
            };
            frame.commitCheckpoint();
            return result;
        }

        pub fn prepaintView(window: *W, id: entity.EntityId, global_id: ?*const element.GlobalElementId, bounds: Rect, body: *?E, cx: *App, render: anytype) anyerror!void {
            try window.rendered_frame.dispatch_tree.setViewId(id);
            try common.unwrap(window.pushRenderedView(id));
            defer window.popRenderedView();
            if (body.*) |*value| {
                var handle = try value.prepaint(window, cx);
                common.drop(cx.allocator, &handle);
                return;
            }
            const R = @TypeOf(render);
            const is_fn = @typeInfo(R) == .@"fn";
            const Prepaint = struct {
                id: entity.EntityId,
                bounds: Rect,
                body: *?E,
                cx: *App,
                render_fn: if (is_fn) void else R,

                pub fn call(c: *@This(), slot: *?ViewRecording, w: *W) anyerror!void {
                    const frame = &w.rendered_frame;
                    const key = ViewCacheKey.init(c.bounds, w.contentMask(), w.textStyle(), w.remSize(), w.elementOpacity());
                    if (slot.*) |*old| {
                        if (frame.records.isReusable(old.record) and old.cache_key.eql(&key) and
                            frame.records.outerGroupsMatch(old.record, w) and !frame.dirty_views.contains(c.id) and
                            !(std.meta.hasFn(W, "isViewDirty") and w.isViewDirty(c.id)) and
                            !w.refreshing and !w.isA11yActive())
                        {
                            try frame.reusePrepaintRecord(old.record, w.focusedId());
                            try c.cx.entities.extendAccessed(&old.accessed_entities);
                            return;
                        }
                    }
                    const start = w.layouts.layoutIndex();
                    const record = try frame.beginPrepaint();
                    var entered = true;
                    defer if (entered) frame.leaveRecord();
                    var next = try ViewRecording.init(c.cx.allocator, record, key);
                    errdefer next.deinit();
                    var access = try AccessScope.begin(&c.cx.entities);
                    defer access.deinit();
                    var value: E = try common.unwrap(entity.invoke(if (is_fn) render else c.render_fn, .{ w, c.cx }));
                    errdefer common.drop(c.cx.allocator, &value);
                    _ = try value.layoutAsRoot(W.AvailableSpace.fromSize(c.bounds.size), w, c.cx);
                    var handle = try value.prepaintAt(c.bounds.origin, w, c.cx);
                    common.drop(c.cx.allocator, &handle);
                    next.accessed_entities = try access.finish();
                    entered = false;
                    try frame.endPrepaint();
                    next.prepaint_layouts = .{ .generation = frame.records.generation(), .start = start, .end = w.layouts.layoutIndex() };
                    if (slot.*) |*old| old.deinit();
                    slot.* = next;
                    c.body.* = value;
                }
            };
            var pass = Prepaint{ .id = id, .bounds = bounds, .body = body, .cx = cx, .render_fn = if (is_fn) {} else render };
            try State.withElementStateMut(window, ViewRecording, global_id orelse return error.MissingGlobalId, &pass);
        }

        pub fn paintView(window: *W, id: entity.EntityId, cached: bool, global_id: ?*const element.GlobalElementId, body: *?E, cx: *App) anyerror!void {
            try common.unwrap(window.pushRenderedView(id));
            defer window.popRenderedView();
            if (window.isInspectorPicking(cx) or !cached) {
                if (body.*) |*value| return value.paint(window, cx);
                return error.MissingElement;
            }
            const Paint = struct {
                body: *?E,
                cx: *App,
                pub fn call(c: *@This(), slot: *?ViewRecording, w: *W) anyerror!void {
                    const frame = &w.rendered_frame;
                    const recording = &(slot.* orelse return error.MissingRecording);
                    const opacity: u32 = @bitCast(w.elementOpacity());
                    if (c.body.*) |*value| {
                        const start = w.layouts.layoutIndex();
                        try frame.beginPaint(recording.record);
                        var entered = true;
                        defer if (entered) frame.leaveRecord();
                        var access = try AccessScope.begin(&c.cx.entities);
                        defer access.deinit();
                        try value.paint(w, c.cx);
                        var ids = try access.finish();
                        defer ids.deinit(c.cx.allocator);
                        try mergeAccesses(recording.allocator, &recording.accessed_entities, &ids);
                        entered = false;
                        try frame.endPaint();
                        recording.paint_layouts = .{ .generation = frame.records.generation(), .start = start, .end = w.layouts.layoutIndex() };
                        recording.cache_key.opacity_bits = opacity;
                    } else {
                        try frame.reusePaintRecord(recording.record, &recording.prepaint_layouts, &recording.paint_layouts, &w.layouts);
                        const changed = frame.records.rebindOuterGroups(recording.record, w);
                        if (changed or recording.cache_key.opacity_bits != opacity) w.requestAnimationFrame();
                    }
                }
            };
            var pass = Paint{ .body = body, .cx = cx };
            try State.withElementStateMut(window, ViewRecording, global_id orelse return error.MissingGlobalId, &pass);
        }
    };
}
