//! Inspector identity and structural frame snapshots. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/window.rs and inspector.rs (8033604e6b36).
const std = @import("std");
const element = @import("../element.zig");
const dispatch = @import("../key_dispatch.zig");
const scene = @import("../scene.zig");
const focus = @import("../focus.zig");
const atlas = @import("../atlas.zig");
const style = @import("../style.zig");
const t = @import("types.zig");
const Allocator = std.mem.Allocator;
const Path = element.InspectorElementPath;
const HitboxId = scene.HitboxId;

pub const InspectorElementId = struct {
    path: Path,
    instance_id: usize,
    pub fn clone(self: InspectorElementId) InspectorElementId {
        var result = self;
        result.path.global_id = self.path.global_id.clone();
        return result;
    }
    pub fn deinit(self: *InspectorElementId) void {
        self.path.global_id.deinit();
    }
};

const PathContext = struct {
    pub fn hash(_: PathContext, key: Path) u64 {
        const loc = key.source_location;
        var h = std.hash.Wyhash.init(key.global_id.hash());
        h.update(loc.file);
        std.hash.autoHash(&h, loc.line);
        std.hash.autoHash(&h, loc.column);
        return h.final();
    }
    pub fn eql(_: PathContext, x: Path, y: Path) bool {
        const l = x.source_location;
        const r = y.source_location;
        return l.line == r.line and l.column == r.column and std.mem.eql(u8, l.file, r.file) and x.global_id.eql(y.global_id);
    }
};

pub const Inspector = struct {
    next_instance_ids: std.HashMapUnmanaged(Path, usize, PathContext, std.hash_map.default_max_load_percentage) = .empty,
    hitboxes: std.AutoHashMapUnmanaged(HitboxId, InspectorElementId) = .empty,

    pub fn clear(self: *Inspector) void {
        var keys = self.next_instance_ids.keyIterator();
        while (keys.next()) |path| path.global_id.deinit();
        self.next_instance_ids.clearRetainingCapacity();
        var vals = self.hitboxes.valueIterator();
        while (vals.next()) |item| item.deinit();
        self.hitboxes.clearRetainingCapacity();
    }
    pub fn deinit(self: *Inspector, a: Allocator) void {
        self.clear();
        self.next_instance_ids.deinit(a);
        self.hitboxes.deinit(a);
        self.* = .{};
    }
    pub fn build(self: *Inspector, a: Allocator, path: *const Path) !InspectorElementId {
        const entry = try self.next_instance_ids.getOrPut(a, path.*);
        if (!entry.found_existing) {
            entry.key_ptr.global_id = path.global_id.clone();
            entry.value_ptr.* = 0;
        }
        const id = InspectorElementId{ .path = path.*, .instance_id = entry.value_ptr.* };
        entry.value_ptr.* += 1;
        return id.clone();
    }
    pub fn insert(self: *Inspector, a: Allocator, hitbox: HitboxId, id: ?*const InspectorElementId, picking: bool) !void {
        if (!picking or id == null) return;
        const entry = try self.hitboxes.getOrPut(a, hitbox);
        const copy = id.?.clone();
        if (entry.found_existing) entry.value_ptr.deinit();
        entry.value_ptr.* = copy;
    }
    pub const Pick = struct { hitbox: HitboxId, id: InspectorElementId };
    pub fn hovered(self: *const Inspector, ids: []const HitboxId, pick_depth: ?f32) ?Pick {
        const depth = pick_depth orelse return null;
        const max = ids.len -| 1;
        const skip: usize = if (!(depth > 0)) 0 else if (depth >= @as(f32, @floatFromInt(max))) max else @intFromFloat(depth);
        for (ids[skip..]) |hit| {
            if (self.hitboxes.get(hit)) |id| return .{ .hitbox = hit, .id = id.clone() };
        }
        return null;
    }
};

/// Normalized indices permit comparison across unrelated windows and slot
/// generations. All backing allocations belong to the dispatch snapshot.
pub const FrameOracleSnapshot = struct {
    const Cursor = struct { hitbox: ?usize, style: style.CursorStyle };
    tree: dispatch.FrameSnapshot,
    tabs: []const focus.TabStopSnapshot,
    focus_index: ?usize,
    cursor_styles: []const Cursor,
    tooltips: []const bool,
    input_handlers: []const bool,
    images: []const atlas.RenderImageParams,
    mouse_listeners: usize,

    pub fn deinit(self: *@This()) void {
        self.tree.deinit();
    }
    pub fn eql(self: *const @This(), other: *const @This()) bool {
        if (!self.tree.eql(&other.tree) or self.focus_index != other.focus_index or self.mouse_listeners != other.mouse_listeners) return false;
        inline for (.{ "tabs", "cursor_styles", "tooltips", "input_handlers", "images" }) |name| {
            const l = @field(self, name);
            const r = @field(other, name);
            if (l.len != r.len) return false;
            for (l, r) |x, y| if (!std.meta.eql(x, y)) return false;
        }
        return true;
    }
    pub fn capture(frame: anytype) !FrameOracleSnapshot {
        const a = frame.allocator;
        var nodes: std.ArrayList(dispatch.DispatchNodeId) = .empty;
        defer nodes.deinit(a);
        try frame.records.liveDispatchNodes(&nodes);
        var tree = try frame.dispatch_tree.snapshotLiveNodes(a, nodes.items);
        errdefer tree.deinit();
        const arena = tree.arena.allocator();
        const Context = struct {
            tree: *const dispatch.FrameSnapshot,
            live: *const dispatch.DispatchTree,
            fn lookup(c: @This(), id: focus.FocusId) ?usize {
                return c.tree.indices.get(c.live.focusableNodeId(id) orelse return null);
            }
        };
        const context = Context{ .tree = &tree, .live = &frame.dispatch_tree };
        const tabs = try frame.tab_stops.snapshot(arena, context, Context.lookup);
        const index = if (frame.focus) |id| context.lookup(id) orelse return error.MissingFocus else null;
        var boxes: std.ArrayList(@TypeOf(frame.records).Hitbox) = .empty;
        defer boxes.deinit(a);
        try frame.records.hitboxes(&boxes);
        var indices: std.AutoHashMapUnmanaged(HitboxId, usize) = .empty;
        for (boxes.items, 0..) |box, i| try indices.put(arena, box.id, i);
        var requests: std.ArrayList(t.CursorStyleRequest) = .empty;
        defer requests.deinit(a);
        try frame.records.cursorStylesInOrder(&requests);
        const cursors = try arena.alloc(Cursor, requests.items.len);
        for (cursors, requests.items) |*dest, request| dest.* = .{
            .style = request.style,
            .hitbox = if (request.hitbox_id) |hit| indices.get(hit) orelse return error.MissingHitbox else null,
        };
        var presence: std.ArrayList(bool) = .empty;
        defer presence.deinit(a);
        try frame.records.presenceInOrder(.tooltip_requests, &presence);
        const tips = try arena.dupe(bool, presence.items);
        try frame.records.presenceInOrder(.input_handlers, &presence);
        const inputs = try arena.dupe(bool, presence.items);
        const images = try arena.alloc(atlas.RenderImageParams, frame.painted_images.items.len);
        for (images, frame.painted_images.items) |*out, key| out.* = key.frameId();
        return .{ .tree = tree, .tabs = tabs, .focus_index = index, .cursor_styles = cursors, .tooltips = tips, .input_handlers = inputs, .images = images, .mouse_listeners = frame.records.countMouseListeners() };
    }
};
