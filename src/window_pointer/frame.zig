//! Prepaint and paint records for window.rs and window/frame_records.rs.
//! Record a range after a subtree, then replay each pass at its original
//! traversal point. Cursors, hitboxes and listeners preserve insertion order.
//! Snapshots retain callback captures across redraw and nested dispatch.
const std = @import("std");
const p = @import("../window_pointer.zig");
const style = @import("../style.zig");
const g = @import("../geometry.zig");
const scene = @import("../scene.zig");
const input = @import("../interactive.zig");
const Allocator = std.mem.Allocator;
const WindowPointer = p.WindowPointer;
const Phase = @import("../key_dispatch.zig").DispatchPhase;
const Point = g.Point(g.Pixels);
const Rect = g.Bounds(g.Pixels);
const Size = g.Size(g.Pixels);
const HitboxId = scene.HitboxId;

pub const HitboxBehavior = enum {
    normal,
    block_mouse,
    block_mouse_except_scroll,
    pub const default: HitboxBehavior = .normal;
};
pub const WindowControlArea = enum { drag, close, max, min };
pub const WindowControlHitbox = struct { area: WindowControlArea, hitbox_id: HitboxId };
pub const CursorStyleRequest = struct { hitbox_id: ?HitboxId, style: style.CursorStyle };

pub const Hitbox = struct {
    id: HitboxId,
    bounds: Rect,
    content_mask: style.ContentMask(g.Pixels),
    behavior: HitboxBehavior = .normal,
    /// Keep the association on the immutable record for cached replay.
    native_id: ?scene.NativeViewId = null,

    pub inline fn contains(self: Hitbox, position: Point) bool {
        // Reject points strictly left or above either rectangle before forming
        // the intersection. NaNs fail '<' and still fall through identically.
        const x = position.x.value;
        const y = position.y.value;
        if (x < self.bounds.origin.x.value or y < self.bounds.origin.y.value or
            x < self.content_mask.bounds.origin.x.value or y < self.content_mask.bounds.origin.y.value)
            return false;
        return self.bounds.intersect(self.content_mask.bounds).contains(position);
    }

    pub fn isHovered(self: Hitbox, window: anytype) bool {
        return self.id.isHovered(window);
    }

    pub fn isHoveredAt(self: Hitbox, position: Point, window: anytype) bool {
        if (comptime @hasDecl(@TypeOf(window.*), "isHoveredAt"))
            return window.isHoveredAt(self.id, position);
        return hoveredAt(window.hitboxes.items, self.id, position);
    }

    pub fn shouldHandleScroll(self: Hitbox, window: anytype) bool {
        return self.id.shouldHandleScroll(window);
    }
};

fn hoveredAt(boxes: []const Hitbox, id: HitboxId, position: Point) bool {
    var i = boxes.len;
    while (i != 0) {
        i -= 1;
        const hit = boxes[i];
        if (!hit.contains(position)) continue;
        if (hit.id.eql(id)) return true;
        if (hit.behavior != .normal) return false;
    }
    return false;
}

/// IDs are ordered from front to back. Hover stops at the first occluder
/// while scroll continues through block_mouse_except_scroll.
pub const HitTest = struct {
    /// This slice is borrowed until the next update, clear or deinit. A
    /// renderer can also supply its own scratch slice with empty storage.
    ids: []const HitboxId = &.{},
    storage: std.ArrayList(HitboxId) = .empty,
    hover_hitbox_count: usize = 0,

    pub fn deinit(self: *HitTest, a: Allocator) void {
        self.storage.deinit(a);
        self.* = .{};
    }

    pub fn clear(self: *HitTest) void {
        self.ids = &.{};
        self.storage.clearRetainingCapacity();
        self.hover_hitbox_count = 0;
    }

    pub fn hovered(self: *const HitTest) []const HitboxId {
        return self.ids[0..self.hover_hitbox_count];
    }

    pub fn contains(self: *const HitTest, id: HitboxId) bool {
        for (self.ids) |hit| if (hit.eql(id)) return true;
        return false;
    }

    pub fn isHoveredIgnoringLastInput(self: *const HitTest, id: HitboxId, captured: ?HitboxId) bool {
        if (captured) |hit| if (hit.eql(id)) return true;
        for (self.hovered()) |hit| if (hit.eql(id)) return true;
        return false;
    }

    pub fn isHovered(self: *const HitTest, id: HitboxId, captured: ?HitboxId, last_input_was_keyboard: bool) bool {
        if (captured) |hit| if (hit.eql(id)) return true;
        return !last_input_was_keyboard and self.isHoveredIgnoringLastInput(id, null);
    }

    pub fn shouldHandleScroll(self: *const HitTest, id: HitboxId) bool {
        return self.contains(id);
    }

    pub fn nativeView(self: *const HitTest, placements: []const scene.PaintNativeView) ?scene.NativeViewId {
        if (self.hover_hitbox_count > self.ids.len) return null;
        for (placements) |primitive| {
            if (self.isHoveredIgnoringLastInput(primitive.hitbox_id, null)) return primitive.id;
        }
        return null;
    }

    pub fn eql(self: *const HitTest, other: *const HitTest) bool {
        if (self.hover_hitbox_count != other.hover_hitbox_count or self.ids.len != other.ids.len) return false;
        for (self.ids, other.ids) |left, right| if (!left.eql(right)) return false;
        return true;
    }

    pub fn update(self: *HitTest, a: Allocator, boxes: []const Hitbox, position: ?Point) !void {
        self.clear();
        const point = position orelse return;
        errdefer self.clear();
        var cut = false;
        var i = boxes.len;
        while (i > 0) {
            i -= 1;
            const hit = boxes[i];
            if (!hit.contains(point)) continue;
            try self.storage.append(a, hit.id);
            if (!cut) self.hover_hitbox_count = self.storage.items.len;
            switch (hit.behavior) {
                .normal => {},
                .block_mouse => break,
                .block_mouse_except_scroll => cut = true,
            }
        }
        // Publish only the final allocation. clear and the error path expose
        // an empty slice while storage may move during growth.
        self.ids = self.storage.items;
    }
};

pub const TooltipId = enum(usize) {
    _,
    pub const default: TooltipId = @fromBackingInt(0);

    pub fn isHovered(self: TooltipId, window: anytype) bool {
        if (comptime @hasDecl(@TypeOf(window.*), "isTooltipHovered")) return window.isTooltipHovered(self);
        const tip = window.tooltip_bounds orelse return false;
        return tip.id == self and tip.bounds.contains(window.mousePosition());
    }
};

pub const TooltipBounds = struct { id: TooltipId, bounds: Rect };

/// The context owns the view. The host lays it out at its minimum size and
/// renders it at the supplied absolute coordinates. Each method is optional
/// except for visibility, which can update state even for unpainted views.
pub const AnyTooltip = struct {
    context: ?*anyopaque = null,
    mouse_position: Point,
    size: Size = .{},
    layout: ?*const fn (?*anyopaque, *WindowPointer) Size = null,
    check_visible_and_update: *const fn (?*anyopaque, Rect, *WindowPointer) bool,
    prepaint: ?*const fn (?*anyopaque, Rect, *WindowPointer) void = null,
    paint: ?*const fn (?*anyopaque, Rect, *WindowPointer) void = null,
    release: ?*const fn (?*anyopaque) void = null,

    pub fn place(position: Point, size: Size, viewport: Size) Rect {
        return .init(.init(
            origin(position.x, size.width, viewport.width),
            origin(position.y, size.height, viewport.height),
        ), size);
    }

    fn origin(mouse: g.Pixels, length: g.Pixels, limit: g.Pixels) g.Pixels {
        const after = mouse.value + 1;
        if (after + length.value <= limit.value) return g.px(after);
        const before = mouse.value - length.value - 1;
        if (before >= 0) return g.px(before);
        return g.px(@max(0, limit.value - length.value));
    }
};

pub const TooltipRequest = struct {
    id: TooltipId,
    tooltip: AnyTooltip,
    fn drop(self: @This()) void {
        if (self.tooltip.release) |release| release(self.tooltip.context);
    }
};

/// Window callbacks receive a null hitbox. An element callback receives a
/// copy of the hitbox from its own paint. Callbacks can stop propagation,
/// prevent defaults, capture pointers and request redraw through the window.
pub const MouseListener = struct {
    context: ?*anyopaque = null,
    reconcile: ?*const fn (?*anyopaque, ?Hitbox, *WindowPointer) bool = null,
    call: *const fn (?*anyopaque, input.MouseEvent, Phase, ?Hitbox, *WindowPointer) void,
    release: ?*const fn (?*anyopaque) void = null,
};

const Registration = struct {
    listener: MouseListener,
    hitbox: ?Hitbox,

    fn drop(self: @This()) void {
        if (self.listener.release) |release| release(self.listener.context);
    }
};

/// Lists and individual callbacks have independent lifetimes. Retaining a
/// dispatch snapshot is constant time. Only edits during a callback need
/// to copy the list, and replay shares callback captures across frames.
/// Entries are bump-allocated from 64-slot refcounted slabs so steady-state
/// frames avoid per-listener heap allocations while running value.drop()
/// deterministically when an individual entry's last reference drops.
fn Callbacks(comptime T: type) type {
    return struct {
        const Self = @This();
        const block_capacity = 64;
        const Block = struct {
            allocator: Allocator,
            /// Counts live entries in this slab plus 1 while attached as a List's current write slab.
            refs: usize = 1,
            used: u32 = 0,
            entries: [block_capacity]Entry = undefined,

            fn releaseBlock(self: *Block) void {
                self.refs -= 1;
                if (self.refs == 0) self.allocator.destroy(self);
            }
        };
        const Entry = struct {
            block: *Block,
            refs: usize = 1,
            running: bool = false,
            value: T,
            pub fn retain(self: *Entry) *Entry {
                self.refs += 1;
                return self;
            }
            pub fn release(self: *Entry) void {
                self.refs -= 1;
                if (self.refs == 0) {
                    const block = self.block;
                    self.value.drop();
                    block.releaseBlock();
                }
            }
        };
        const List = struct {
            refs: usize = 1,
            allocator: Allocator,
            current_block: ?*Block = null,
            items: std.ArrayList(*Entry) = .empty,
        };
        data: ?*List = null,

        pub fn items(self: Self) []const *Entry {
            return if (self.data) |list| list.items.items else &.{};
        }

        pub fn snapshot(self: Self) Self {
            if (self.data) |list| list.refs += 1;
            return self;
        }

        pub fn deinit(self: *Self) void {
            const list = self.data orelse return;
            self.data = null;
            list.refs -= 1;
            if (list.refs != 0) return;
            if (list.current_block) |block| {
                list.current_block = null;
                block.releaseBlock();
            }
            for (list.items.items) |entry| entry.release();
            list.items.deinit(list.allocator);
            list.allocator.destroy(list);
        }

        fn clear(self: *Self) void {
            const list = self.data orelse return;
            if (list.refs != 1) return self.deinit();
            for (list.items.items) |entry| entry.release();
            list.items.clearRetainingCapacity();
            if (list.current_block) |block| {
                if (block.refs == 1) {
                    block.used = 0;
                } else {
                    list.current_block = null;
                    block.releaseBlock();
                }
            }
        }

        fn reserve(self: *Self, a: Allocator, n: usize) !void {
            if (n == 0) return;
            if (self.data) |list| {
                if (list.refs == 1) return list.items.ensureUnusedCapacity(list.allocator, n);
            }
            const list = try a.create(List);
            errdefer a.destroy(list);
            list.* = .{ .allocator = a };
            try list.items.ensureTotalCapacity(a, self.items().len + n);
            for (self.items()) |entry| list.items.appendAssumeCapacity(entry.retain());
            self.deinit();
            self.data = list;
        }

        fn push(self: *Self, a: Allocator, value: T) !void {
            try self.reserve(a, 1);
            const list = self.data.?;
            const block = if (list.current_block) |b| blk: {
                if (b.used < block_capacity) break :blk b;
                const fresh = try a.create(Block);
                fresh.* = .{ .allocator = a };
                b.releaseBlock();
                list.current_block = fresh;
                break :blk fresh;
            } else blk: {
                const fresh = try a.create(Block);
                fresh.* = .{ .allocator = a };
                list.current_block = fresh;
                break :blk fresh;
            };
            const entry = &block.entries[block.used];
            block.used += 1;
            block.refs += 1;
            entry.* = .{ .block = block, .value = value };
            list.items.appendAssumeCapacity(entry);
        }

        fn appendReserved(self: *Self, source: Self, start: usize) void {
            for (source.items()[start..]) |entry| self.data.?.items.appendAssumeCapacity(entry.retain());
        }
    };
}

pub const Tooltips = Callbacks(TooltipRequest);
const Listeners = Callbacks(Registration);

/// Use mark before visiting a subtree. Save recordSince after visiting it.
/// Replay prepaint and paint separately to preserve interleaving with parent
/// listeners. A saved record is window-local and owns its arrays and callbacks.
pub const PointerRecord = struct {
    hitboxes: std.ArrayList(Hitbox) = .empty,
    controls: std.ArrayList(WindowControlHitbox) = .empty,
    cursors: std.ArrayList(CursorStyleRequest) = .empty,
    listeners: Listeners = .{},
    tooltips: Tooltips = .{},

    pub const Mark = struct {
        hitboxes: usize = 0,
        controls: usize = 0,
        cursors: usize = 0,
        listeners: usize = 0,
        tooltips: usize = 0,
    };

    pub fn mark(self: *const PointerRecord) Mark {
        return .{
            .hitboxes = self.hitboxes.items.len,
            .controls = self.controls.items.len,
            .cursors = self.cursors.items.len,
            .listeners = self.listeners.items().len,
            .tooltips = self.tooltips.items().len,
        };
    }

    pub fn deinit(self: *PointerRecord, a: Allocator) void {
        self.hitboxes.deinit(a);
        self.controls.deinit(a);
        self.cursors.deinit(a);
        self.listeners.deinit();
        self.tooltips.deinit();
        self.* = .{};
    }

    pub fn clear(self: *PointerRecord) void {
        self.hitboxes.clearRetainingCapacity();
        self.controls.clearRetainingCapacity();
        self.cursors.clearRetainingCapacity();
        self.listeners.clear();
        self.tooltips.clear();
    }

    pub fn recordSince(self: *const PointerRecord, a: Allocator, start: Mark) !PointerRecord {
        var result: PointerRecord = .{};
        errdefer result.deinit(a);
        try result.replayPrepaint(a, self, start);
        try result.replayPaint(a, self, start);
        return result;
    }

    pub fn replayPrepaint(self: *PointerRecord, a: Allocator, source: *const PointerRecord, start: Mark) !void {
        std.debug.assert(self != source);
        const boxes = source.hitboxes.items[start.hitboxes..];
        try self.hitboxes.ensureUnusedCapacity(a, boxes.len);
        try self.tooltips.reserve(a, source.tooltips.items().len - start.tooltips);
        for (boxes) |box| {
            var copy = box;
            if (copy.native_id != null) copy.behavior = .normal;
            self.hitboxes.appendAssumeCapacity(copy);
        }
        self.tooltips.appendReserved(source.tooltips, start.tooltips);
    }

    pub fn replayPaint(self: *PointerRecord, a: Allocator, source: *const PointerRecord, start: Mark) !void {
        std.debug.assert(self != source);
        const styles = source.cursors.items[start.cursors..];
        const controls = source.controls.items[start.controls..];
        try self.cursors.ensureUnusedCapacity(a, styles.len);
        try self.controls.ensureUnusedCapacity(a, controls.len);
        try self.listeners.reserve(a, source.listeners.items().len - start.listeners);
        self.cursors.appendSliceAssumeCapacity(styles);
        self.controls.appendSliceAssumeCapacity(controls);
        self.listeners.appendReserved(source.listeners, start.listeners);
    }

    pub fn pushTooltip(self: *PointerRecord, a: Allocator, request: TooltipRequest) !void {
        return self.tooltips.push(a, request);
    }

    pub fn pushListener(self: *PointerRecord, a: Allocator, hitbox: ?Hitbox, listener: MouseListener) !void {
        return self.listeners.push(a, .{ .hitbox = hitbox, .listener = listener });
    }

    // Style reconciliation is independent of event propagation. Replayed
    // listeners use the same hitboxes as the retained frame.
    pub fn reconcileHover(self: *const PointerRecord, pointer: *WindowPointer) void {
        var snapshot = self.listeners.snapshot();
        defer snapshot.deinit();
        var settled = true;
        for (snapshot.items()) |entry| {
            const listener = entry.value.listener;
            const reconcile = listener.reconcile orelse continue;
            if (!reconcile(listener.context, entry.value.hitbox, pointer)) settled = false;
        }
        if (settled) pointer.hover_round +%= 1;
    }

    pub fn dispatch(self: *const PointerRecord, event: input.MouseEvent, phase: Phase, window: *WindowPointer) void {
        var snapshot = self.listeners.snapshot();
        defer snapshot.deinit();
        const entries = snapshot.items();
        for (0..entries.len) |i| {
            const entry = entries[if (phase == .capture) i else entries.len - 1 - i];
            if (entry.running) continue;
            const listener = entry.value.listener;
            entry.running = true;
            defer entry.running = false;
            listener.call(listener.context, event, phase, entry.value.hitbox, window);
            if (!window.isPropagating()) return;
        }
    }

    pub fn findHitbox(self: *const PointerRecord, id: HitboxId) ?Hitbox {
        var i = self.hitboxes.items.len;
        while (i != 0) {
            i -= 1;
            const hit = self.hitboxes.items[i];
            if (id.eql(hit.id)) return hit;
        }
        return null;
    }

    pub fn isHoveredAt(self: *const PointerRecord, id: HitboxId, position: Point) bool {
        return hoveredAt(self.hitboxes.items, id, position);
    }

    /// Mark a hitbox that was inserted during this prepaint.
    pub fn markNativeView(self: *PointerRecord, id: scene.NativeViewId, hitbox: HitboxId) !void {
        var i = self.hitboxes.items.len;
        while (i != 0) {
            i -= 1;
            if (self.hitboxes.items[i].id.eql(hitbox)) {
                self.hitboxes.items[i].native_id = id;
                return;
            }
        }
        return error.InvalidHitbox;
    }

    pub fn prepareNativeViewHitboxes(self: *PointerRecord, a: Allocator) !void {
        var count: u32 = 0;
        for (self.hitboxes.items) |hit| if (hit.native_id != null) {
            count += 1;
        };
        if (count == 0) return;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(a);
        try seen.ensureTotalCapacity(a, count);
        for (self.hitboxes.items) |*hit| {
            const id = hit.native_id orelse continue;
            const first = !seen.getOrPutAssumeCapacity(id.value).found_existing;
            hit.behavior = if (first) .block_mouse else .normal;
        }
    }

    pub fn reconcileNativeViewHitboxes(self: *PointerRecord, kept: []const HitboxId) bool {
        return self.reconcileNative(kept);
    }

    /// Use the surviving placements directly without allocating a second ID list.
    pub fn reconcileNativeViewPaints(self: *PointerRecord, kept: []const scene.PaintNativeView) bool {
        return self.reconcileNative(kept);
    }

    fn reconcileNative(self: *PointerRecord, kept: anytype) bool {
        var changed = false;
        for (self.hitboxes.items) |*hit| {
            if (hit.native_id == null) continue;
            const behavior: HitboxBehavior = for (kept) |item| {
                const id = if (@TypeOf(item) == HitboxId) item else item.hitbox_id;
                if (hit.id.eql(id)) break .block_mouse;
            } else .normal;
            changed = changed or hit.behavior != behavior;
            hit.behavior = behavior;
        }
        return changed;
    }
};

const testing = std.testing;

test "callbacks slab allocator reuses unshared write slab, spans multiple slabs and isolates retained slices" {
    const Counter = struct {
        drops: usize = 0,
        fn call(_: ?*anyopaque, _: input.MouseEvent, _: Phase, _: ?Hitbox, _: *WindowPointer) void {}
        fn release(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.drops += 1;
        }
        fn listener(self: *@This()) MouseListener {
            return .{ .context = self, .call = call, .release = release };
        }
    };
    const a = testing.allocator;
    var counter = Counter{};
    var frame: PointerRecord = .{};
    defer frame.deinit(a);

    // Steady-state clear with no external retainers reuses the same slab.
    for (0..10) |_| try frame.pushListener(a, null, counter.listener());
    const first_block = frame.listeners.data.?.current_block.?;
    frame.clear();
    try testing.expectEqual(10, counter.drops);
    try testing.expectEqual(first_block, frame.listeners.data.?.current_block.?);
    try testing.expectEqual(0, first_block.used);

    // Multi-slab growth (> 2 slabs) with cross-slab recordSince and replay.
    for (0..50) |_| try frame.pushListener(a, null, counter.listener());
    const mark = frame.mark();
    for (0..80) |_| try frame.pushListener(a, null, counter.listener());
    var saved = try frame.recordSince(a, mark);
    defer saved.deinit(a);
    for (0..10) |_| try frame.pushListener(a, null, counter.listener());
    const shared_block = frame.listeners.data.?.current_block.?;
    frame.clear();
    // 50 before mark + 10 after saved slice drop immediately; 80 retained survive.
    try testing.expectEqual(70, counter.drops);
    // The write slab had retained entries from saved, so clear must detach it.
    try testing.expect(frame.listeners.data.?.current_block == null);
    try testing.expect(shared_block.refs >= 1);

    // Pushing into the cleared frame allocates a new slab and does not disturb saved.
    var replayed: PointerRecord = .{};
    defer replayed.deinit(a);
    try replayed.replayPaint(a, &saved, .{});
    try testing.expectEqual(80, replayed.listeners.items().len);
    for (0..20) |_| try frame.pushListener(a, null, counter.listener());
    frame.clear();
    try testing.expectEqual(90, counter.drops);

    saved.clear();
    try testing.expectEqual(90, counter.drops);
    replayed.clear();
    try testing.expectEqual(170, counter.drops);

    // OOM rollback across multi-slab allocation and replay.
    const Oom = struct {
        fn run(allocator: Allocator) !void {
            var drops_local = Counter{};
            var src: PointerRecord = .{};
            defer src.deinit(allocator);
            for (0..70) |_| try src.pushListener(allocator, null, drops_local.listener());
            var copy = try src.recordSince(allocator, .{ .listeners = 60 });
            defer copy.deinit(allocator);
            var dst: PointerRecord = .{};
            defer dst.deinit(allocator);
            try dst.replayPaint(allocator, &copy, .{});
        }
    };
    try testing.checkAllAllocationFailures(a, Oom.run, .{});
}

test "hitbox contains fast reject matches exact bounds intersection across edges and NaNs" {
    const nan = std.math.nan(f32);
    const rects = [_]Rect{
        .init(.init(g.px(10), g.px(20)), .init(g.px(30), g.px(40))),
        .init(.init(g.px(0), g.px(0)), .init(g.px(25), g.px(35))),
        .init(.init(g.px(50), g.px(50)), .init(g.px(10), g.px(10))),
        .init(.init(g.px(10), g.px(20)), .init(g.px(0), g.px(40))),
        .init(.init(g.px(-10), g.px(-5)), .init(g.px(25), g.px(30))),
    };
    const coords = [_]f32{ -15, -10, 0, 9.5, 10, 15, 25, 40, 50, 60, nan };
    for (rects) |bounds| {
        for (rects) |mask| {
            const box: Hitbox = .{
                .id = .{ .value = 1 },
                .bounds = bounds,
                .content_mask = .{ .bounds = mask },
            };
            for (coords) |x| {
                for (coords) |y| {
                    const pt: Point = .init(g.px(x), g.px(y));
                    try testing.expectEqual(bounds.intersect(mask).contains(pt), box.contains(pt));
                }
            }
        }
    }
}
