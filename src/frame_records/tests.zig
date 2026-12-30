//! Tests for the Apache-2.0 Zig rewrite of GPUI window/frame_records.rs,
//! window/replay.rs and window.rs at 8033604e6b36.
const std = @import("std");
const testing = std.testing;
const a = testing.allocator;
const f = @import("../frame_records.zig");
const scene = @import("../scene.zig");
const g = @import("../geometry.zig");
const P = struct {
    pub const InputHandler = u32;
    pub const MouseListener = u32;
    pub const TooltipRequest = u32;
    pub const Element = u32;
};
const Records = f.FrameRecords(P);

test "frame records keep a layout key per record across duplicate runs and rollback" {
    var records = try Records.init(a);
    defer records.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    const prev = try records.beginFrame();
    for (0..3000) |_| try records.pushLayoutScope(.{ .value = 0 });
    const checkpoint = records.checkpoint();
    _ = try records.beginPrepaint();
    for ([_]u64{ 0, 0, 7, 7, 0 }) |hash| try records.pushLayoutScope(.{ .value = hash });
    records.endRecord();
    var rolled = try records.rollbackCheckpoint(checkpoint);
    defer rolled.deinit(a);
    try testing.expectEqualSlices(u64, &.{ 0, 7, 0 }, rolled.layout_scopes.items);
    try testing.expectEqualSlices(u64, &.{0}, records.current().layout_scopes.items);
    try records.finishFrame(prev, &freed);
}

test "frame records rollback preserves reused child, retry and abandoned retry" {
    var records = try Records.init(a);
    defer records.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    var prev = try records.beginFrame();
    const child = try records.beginPrepaint();
    records.endRecord();
    try records.beginPaint(child);
    records.endRecord();
    try records.finishFrame(prev, &freed);
    try testing.expect(records.isReusable(child));
    for ([_]bool{ true, false }) |retry| {
        prev = try records.beginFrame();
        const checkpoint = records.checkpoint();
        const mid = try records.beginPrepaint();
        _ = records.checkpoint();
        try records.reusePrepaint(child);
        records.commitCheckpoint();
        records.endRecord();
        var rolled = try records.rollbackCheckpoint(checkpoint);
        defer rolled.deinit(a);
        try testing.expect(records.get(mid) == null);
        try testing.expect(records.isReusable(child));
        if (retry) {
            try records.reusePrepaint(child);
            try records.reusePaint(child);
        }
        freed.clear();
        try records.finishFrame(prev, &freed);
        try testing.expectEqual(retry, records.isReusable(child));
        try testing.expectEqual(retry, records.get(child) != null);
    }
}

test "frame records sweep deep tree iteratively and cap pool" {
    var records = try Records.init(a);
    defer records.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    const prev = try records.beginFrame();
    var ids: [3000]f.FrameRecordId = undefined;
    for (&ids) |*id| id.* = try records.beginPrepaint();
    for (ids) |_| records.endRecord();
    try records.finishFrame(prev, &freed);
    try records.finishFrame(try records.beginFrame(), &freed);
    for (ids) |id| try testing.expect(records.get(id) == null);
    try testing.expectEqual(2048, records.record_pool.items.len);
}

const element = @import("../element.zig");
const entity = @import("../entity.zig");
const focus = @import("../focus.zig");
const key = @import("../key_dispatch.zig");
const atlas = @import("../atlas.zig");
const style = @import("../style.zig");
const App = @import("../app.zig").App;
const Index = @import("../line_layout.zig").LineLayoutIndex;
const Rect = g.Bounds(g.Pixels);
const TestFrame = f.Frame(P);
fn rect() Rect {
    return .init(.{}, .init(g.px(30), g.px(30)));
}
fn box(id: u64) Records.Hitbox {
    return .{ .id = .{ .value = id }, .bounds = rect(), .content_mask = .{ .bounds = rect() } };
}
fn quad(x: f32) scene.Quad {
    const r: g.Bounds(g.ScaledPixels) = .init(.init(.init(x), .init(0)), .init(.init(20), .init(20)));
    return .{ .bounds = r, .content_mask = .{ .bounds = r } };
}
fn image(id: usize) atlas.ImageTileKey {
    return .{ .frame = .{ .image_id = @fromBackingInt(id) } };
}
const Layouts = struct {
    index: Index = .{},
    reused: usize = 0,
    pub fn layoutIndex(self: *Layouts) Index {
        return self.index;
    }
    pub fn reuseLayouts(self: *Layouts, start: Index, end: Index) !void {
        self.reused += 1;
        self.index.lines_index += end.lines_index - start.lines_index;
    }
    pub fn truncateLayouts(self: *Layouts, index: Index) void {
        self.index = index;
    }
};
const Log = struct {
    items: [2048]u32 = undefined,
    len: usize = 0,
    stop_at: usize = 2048,
    fn push(c: *Log, value: u32) bool {
        c.items[c.len] = value;
        c.len += 1;
        return c.len < c.stop_at;
    }
    fn mouse(c: *Log, value: *u32, _: key.DispatchPhase) bool {
        return c.push(value.*);
    }
    fn hit(c: *Log, value: *const Records.Hitbox) bool {
        return c.push(@intCast(value.id.value));
    }
    fn cursor(c: *Log, value: *const f.CursorStyleRequest) bool {
        return c.push(@intCast(value.hitbox_id.?.value));
    }
    fn expect(c: *Log, expected: []const u32) !void {
        try testing.expectEqualSlices(u32, expected, c.items[0..c.len]);
        c.len = 0;
    }
};
fn pushPre(records: *Records, id: u32) !void {
    _ = try records.pushHitbox(box(id));
    try records.pushTooltipRequest(id);
    try records.pushDeferredDraw(@fromBackingInt(id));
}
fn pushPaint(records: *Records, id: u32) !void {
    try records.pushMouseListener(id);
    try records.pushInputHandler(id);
    try records.pushCursorStyle(.{ .hitbox_id = .{ .value = id }, .style = .crosshair });
    try records.pushWindowControlHitbox(.drag, .{ .value = id });
    try records.pushPaintedImage(image(id));
    try records.pushTabStop(.{ .group = id });
}

test "frame records dense and sparse lanes interleave, early stop and checkout" {
    var records = try Records.init(a);
    defer records.deinit();
    try pushPre(&records, 1);
    const child = try records.beginPrepaint();
    try pushPre(&records, 2);
    const grand = try records.beginPrepaint();
    try pushPre(&records, 3);
    records.endRecord();
    try pushPre(&records, 4);
    records.endRecord();
    try pushPre(&records, 5);
    try pushPaint(&records, 1);
    try records.beginPaint(child);
    try pushPaint(&records, 2);
    try records.beginPaint(grand);
    try pushPaint(&records, 3);
    records.endRecord();
    try pushPaint(&records, 4);
    records.endRecord();
    try pushPaint(&records, 5);
    const forward = [_]u32{ 1, 2, 3, 4, 5 };
    const reverse = [_]u32{ 5, 4, 3, 2, 1 };
    var log: Log = .{};
    records.hitboxesRev(&log, Log.hit);
    try log.expect(&reverse);
    records.cursorStylesRev(&log, Log.cursor);
    try log.expect(&reverse);
    var tips = try records.tooltipRequestsRev();
    defer tips.deinit();
    for (tips.requests.items) |tip| _ = log.push(tip.get().*);
    try log.expect(&reverse);
    var pending: std.ArrayList(f.DeferredDrawId) = .empty;
    defer pending.deinit(a);
    try records.deferredDrawsIn(records.root(), &pending);
    for (pending.items) |id| _ = log.push(@intCast(@backingInt(id)));
    try log.expect(&forward);
    var controls: std.ArrayList(f.WindowControlHitbox) = .empty;
    defer controls.deinit(a);
    try records.collectWindowControlHitboxes(&controls);
    for (controls.items) |v| _ = log.push(@intCast(v.hitbox_id.value));
    try log.expect(&forward);
    var tabs = focus.TabStopMap.init(a);
    defer tabs.deinit();
    try records.replayTabStops(&tabs);
    for (tabs.operations()) |op| _ = log.push(@intCast(op.group));
    try log.expect(&forward);
    var images: std.ArrayList(atlas.ImageTileKey) = .empty;
    defer images.deinit(a);
    try records.collectPaintedImages(&images);
    for (images.items) |v| _ = log.push(@intCast(@backingInt(v.imageId())));
    try log.expect(&.{ 1, 5, 2, 4, 3 });
    try testing.expect(records.containsPaintedImage(image(4)));
    try testing.expect(records.dispatchMouseListeners(records.root(), .capture, &log, Log.mouse));
    try log.expect(&forward);
    try testing.expect(records.dispatchMouseListeners(records.root(), .bubble, &log, Log.mouse));
    try log.expect(&reverse);
    log.stop_at = 3;
    try testing.expect(!records.dispatchMouseListeners(records.root(), .bubble, &log, Log.mouse));
    try log.expect(&.{ 5, 4, 3 });
    try testing.expectEqual(5, records.countMouseListeners());
    try testing.expectEqual(5, records.takeInputHandler().?);
    records.restoreInputHandler(6);
    try testing.expectEqual(6, records.takeInputHandler().?);
    try testing.expectEqual(4, records.takeInputHandler().?);
    try testing.expect(records.findHitbox(.{ .value = 3 }) != null);
}

test "frame records nested mounts freeze each shared child's visible paint prefix across replay" {
    var records = try Records.init(a);
    defer records.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    var direct = scene.Scene.init(a);
    defer direct.deinit();
    var replay = scene.Scene.init(a);
    defer replay.deinit();

    const prev = try records.beginFrame();
    const parent = try records.beginPrepaint();
    const shared = try records.beginPrepaint();
    records.endRecord();
    records.endRecord();

    try records.beginPaint(parent);
    // Root paints would flatten the child immediately after each mount.
    // Include an empty paint and an intervening reuse so neither can pick
    // up the operations appended on a later mount of the very same ID.
    try records.beginPaint(shared);
    records.endRecord();
    try records.flattenRecord(shared, &direct);
    try records.beginPaint(shared);
    try records.insertPrimitive(quad(1));
    records.endRecord();
    try records.flattenRecord(shared, &direct);
    try records.reusePaint(shared);
    try records.flattenRecord(shared, &direct);
    try records.beginPaint(shared);
    try records.insertPrimitive(quad(2));
    records.endRecord();
    try records.flattenRecord(shared, &direct);
    records.endRecord();
    try records.finishFrame(prev, &freed);

    try testing.expectEqual(4, direct.quads.items.len);
    for ([_]f32{ 1, 1, 1, 2 }, direct.quads.items) |x, q| try testing.expectEqual(x, q.bounds.origin.x.value);
    try records.flattenRecord(parent, &replay);
    try testing.expectEqualDeep(direct.quads.items, replay.quads.items);
    replay.clear();
    const old = try records.beginFrame();
    try records.reusePrepaint(parent);
    try records.reusePaint(parent);
    try records.flattenRecord(parent, &replay);
    try records.finishFrame(old, &freed);
    try testing.expectEqualDeep(direct.quads.items, replay.quads.items);
}

test "frame records real scene, focus, layers, cached child moves into new parent, then hides" {
    var app = try App.init(a, testing.io);
    defer app.deinit();
    var states = element.ElementStates.init(a);
    defer states.deinit();
    var frame = try TestFrame.init(a, .init(a, &app.keymap, &app.actions), &states);
    defer frame.deinit();
    const records = &frame.records;
    var layouts: Layouts = .{};
    var pre: f.LayoutRange = .{ .generation = 1, .end = .{ .lines_index = 3 } };
    var paint: f.LayoutRange = .{ .generation = 1, .start = .{ .lines_index = 3 }, .end = .{ .lines_index = 5 } };
    var registry = try focus.FocusRegistry.init(a, testing.io);
    defer registry.deinit();
    var handle = try registry.allocate();
    defer handle.deinit();
    handle.setTabStop(true);
    try frame.beginFrame();
    _ = try frame.pushDispatchNode();
    const child = try frame.beginPrepaint();
    const node = try frame.pushDispatchNode();
    try frame.dispatch_tree.setFocusId(handle.id);
    frame.focus = handle.id;
    _ = try records.pushHitbox(box(12));
    try records.pushLayoutScope(.{ .value = 42 });
    frame.popDispatchNode();
    try frame.endPrepaint();
    frame.popDispatchNode();
    try frame.preparePaint();
    try frame.insertPrimitive(quad(1));
    try frame.beginPaint(child);
    try frame.pushLayer();
    try frame.insertPrimitive(quad(2));
    try frame.insertPrimitive(scene.Quad{});
    try frame.popLayer();
    try records.pushTabStop(.{ .insert = handle });
    try records.pushCursorStyle(.{ .hitbox_id = .{ .value = 12 }, .style = .crosshair });
    try records.pushInputHandler(123);
    try frame.recordDebugBounds("button", rect());
    try frame.endPaint();
    try frame.insertPrimitive(quad(3));
    _ = try frame.finishFrame(true);
    try testing.expect(records.get(child).?.paint_operations.items[0] == .flat_layer);
    try testing.expectEqual(3, frame.scene.quads.items.len);
    try testing.expectEqual(0, records.current().paint_operations.items.len);
    var snapshot = try frame.oracleSnapshot();
    defer snapshot.deinit();
    try testing.expectEqual(1, snapshot.focus_index.?);
    try testing.expectEqual(0, snapshot.cursor_styles[0].hitbox.?);
    try testing.expectEqual(1, frame.tab_stops.tabStopCount());
    try frame.beginFrame();
    const root_node = try frame.pushDispatchNode();
    const parent = try frame.beginPrepaint();
    try frame.reusePrepaintRecord(child, handle.id);
    try frame.endPrepaint();
    frame.popDispatchNode();
    try frame.preparePaint();
    try frame.beginPaint(parent);
    try frame.pushLayer();
    try frame.insertPrimitive(quad(4));
    try frame.reusePaintRecord(child, &pre, &paint, &layouts);
    try frame.insertPrimitive(quad(6));
    try frame.popLayer();
    try frame.endPaint();
    _ = try frame.finishFrame(true);
    try testing.expect(records.get(parent).?.paint_operations.items[0] == .start_layer);
    try testing.expectEqual(root_node, frame.dispatch_tree.node(node).parent.?);
    try testing.expectEqual(handle.id, frame.focus.?);
    try testing.expectEqual(5, layouts.index.lines_index);
    try testing.expectEqual(2, layouts.reused);
    try testing.expectEqual(3, frame.scene.quads.items.len);
    try testing.expect(frame.debug_bounds.get("button").?.eql(rect()));
    var second = try frame.oracleSnapshot();
    defer second.deinit();
    try testing.expect(snapshot.eql(&second));
    const path = try frame.focusPath();
    defer a.free(path);
    try testing.expectEqualSlices(focus.FocusId, &.{handle.id}, path);
    try frame.beginFrame();
    _ = try frame.pushDispatchNode();
    try frame.reusePrepaintRecord(parent, handle.id);
    frame.popDispatchNode();
    try frame.preparePaint();
    _ = try frame.finishFrame(false);
    try testing.expect(!records.isReusable(parent) and !records.isReusable(child));
    try testing.expectEqual(0, records.get(child).?.paint_operations.items.len);
    try testing.expectEqual(1, records.get(child).?.hitboxes.items.len);
    try testing.expectEqualSlices(key.DispatchNodeId, &.{node}, frame.freed.cleared_paint_dispatch_nodes.items);
    try testing.expectEqual(null, records.takeInputHandler());
    try frame.beginFrame();
    try frame.preparePaint();
    _ = try frame.finishFrame(false);
    try testing.expect(records.get(child) == null);
    try testing.expectEqualSlices(u64, &.{42}, frame.freed.layout_scopes.items);
}

const TextMask = style.ContentMask(g.Pixels);
const Point = g.Point(g.Pixels);
const Id = entity.EntityId;
const Group = @import("../shared_string.zig").SharedString;
const GlobalId = element.GlobalElementId;
const W = struct {
    pub const LayoutId = u32;
    // This host only accepts definite constraints. Keep the standalone
    // frame suite independent of layout.zig's external Zafi build module.
    pub const AvailableSpace = union(enum) {
        definite: g.Pixels,
        min_content,
        max_content,
        pub const default: @This() = .min_content;
        pub fn fromSize(size: g.Size(g.Pixels)) g.Size(AvailableSpace) {
            return .init(.{ .definite = size.width }, .{ .definite = size.height });
        }
    };
    const Payload = struct {
        pub const TooltipRequest = u32;
        pub const MouseListener = u32;
        pub const InputHandler = u32;
        pub const Element = element.AnyElement(W);
    };
    element_states: element.ElementStates = .init(a),
    rendered_frame: f.Frame(Payload) = undefined,
    element_id_stack: element.ElementIdStack = .init(a),
    text_style_stack: std.ArrayList(style.TextStyleRefinement) = .empty,
    layouts: Layouts = .{},
    refreshing: bool = false,
    dirty: bool = false,
    accessible: bool = false,
    picking: bool = false,
    opacity: f32 = 1,
    renders: usize = 0,
    paints: usize = 0,
    requests: usize = 0,
    stack: usize = 0,
    offset: ?Point = null,
    reads: ?[2]Id = null,
    log: Log = .{},
    nested: bool = false,
    recursive: bool = false,
    a11y: struct {
        nodes: usize = 0,
        depth: usize = 0,
        pub fn isActive(_: *@This()) bool {
            return true;
        }
        pub fn beginTransaction(self: *@This()) usize {
            self.depth += 1;
            return self.nodes;
        }
        pub fn rollback(self: *@This(), point: usize) void {
            self.nodes = point;
        }
        pub fn endTransaction(self: *@This()) void {
            self.depth -= 1;
        }
    } = .{},
    provider: ?f.GroupState = null,
    hovered: u64 = 0,
    group_hit: ?scene.HitboxId = null,
    family: []const u8 = "Mono",

    fn init(self: *W, cx: *App) !void {
        self.* = .{};
        self.rendered_frame = try .init(a, .init(a, &cx.keymap, &cx.actions), &self.element_states);
    }
    fn deinit(self: *W) void {
        self.rendered_frame.deinit();
        self.element_states.deinit();
        self.element_id_stack.deinit();
        self.text_style_stack.deinit(a);
    }
    pub fn pushRenderedView(self: *W, _: Id) void {
        self.stack += 1;
    }
    pub fn popRenderedView(self: *W) void {
        self.stack -= 1;
    }
    pub fn isViewDirty(self: *W, _: Id) bool {
        return self.dirty;
    }
    pub fn contentMask(_: *W) TextMask {
        return .{ .bounds = rect() };
    }
    pub fn textStyle(self: *W) style.TextStyle {
        return .{ .font_family = self.family };
    }
    pub fn elementOpacity(self: *W) f32 {
        return self.opacity;
    }
    pub fn remSize(_: *W) g.Pixels {
        return g.px(16);
    }
    pub fn isA11yActive(self: *W) bool {
        return self.accessible;
    }
    pub fn isInspectorPicking(self: *W, _: *App) bool {
        return self.picking;
    }
    pub fn focusedId(_: *W) ?focus.FocusId {
        return null;
    }
    pub fn currentView(_: *W) Id {
        return .fromU64(111);
    }
    pub fn requestAnimationFrame(self: *W) void {
        self.requests += 1;
    }
    pub fn lookupGroup(self: *W, name: Group) ?f.GroupState {
        return if (name.eqlStr("group")) self.provider else null;
    }
    pub fn isHovered(self: *W, hit: scene.HitboxId) bool {
        return hit.value == self.hovered;
    }
    pub fn currentGroupHitbox(self: *W, _: Group) ?scene.HitboxId {
        return self.group_hit;
    }
    pub fn pushAbsoluteElementOffset(self: *W, p: Point) void {
        self.offset = p;
    }
    pub fn popAbsoluteElementOffset(self: *W) void {
        self.offset = null;
    }
    pub fn pushContentMask(self: *W, _: ?TextMask) void {
        self.stack += 1;
    }
    pub fn popContentMask(self: *W) void {
        self.stack -= 1;
    }
    pub fn pushRemSize(self: *W, _: g.Pixels) void {
        self.stack += 1;
    }
    pub fn popRemSize(self: *W) void {
        self.stack -= 1;
    }
    pub fn pushDispatchNode(self: *W, _: LayoutId) !key.DispatchNodeId {
        return self.rendered_frame.pushDispatchNode();
    }
    pub fn popDispatchNode(self: *W) void {
        self.rendered_frame.popDispatchNode();
    }
    pub fn setActiveDispatchNode(self: *W, id: key.DispatchNodeId) !void {
        try self.rendered_frame.setActiveDispatchNode(id);
    }
    pub fn computeLayout(_: *W, _: LayoutId, space: g.Size(AvailableSpace), _: *App) !void {
        try testing.expectEqual(g.px(30), space.width.definite);
    }
    pub fn layoutBounds(_: *W, _: LayoutId) Rect {
        return rect();
    }
    fn schedule(self: *W, cx: *App, value: u32, priority: usize) anyerror!void {
        var child = try element.intoAnyElement(W, Leaf{ .value = value });
        errdefer child.deinit();
        _ = try child.requestLayout(self, cx);
        _ = try self.rendered_frame.deferDraw(self, child, .{}, priority, null);
    }
    fn render(self: *W, _: *App) !Payload.Element {
        self.renders += 1;
        return element.intoAnyElement(W, Leaf{ .value = 1 });
    }

    fn draw(self: *W, cx: *App, global: *const GlobalId, paint_opacity: f32) !bool {
        var scope = element.ElementArenaScope.enter(&cx.event_arena);
        defer scope.deinit();
        const frame = &self.rendered_frame;
        const methods = f.WindowMethods(W);
        cx.entities.clearAccessed();
        try frame.beginFrame();
        _ = try frame.pushDispatchNode();
        var body: ?Payload.Element = null;
        defer if (body) |*b| b.deinit();
        try methods.prepaintView(self, self.currentView(), global, rect(), &body, cx, render);
        frame.popDispatchNode();
        try frame.prepaintDeferredDraws(0, self, cx);
        try frame.preparePaint();
        self.opacity = paint_opacity;
        try methods.paintView(self, self.currentView(), true, global, &body, cx);
        try frame.paintDeferredDraws(0, frame.active_deferred_draws.items.len, self, cx);
        _ = try frame.finishFrame(true);
        try testing.expectEqual(0, self.stack);
        try testing.expectEqual(null, self.offset);
        return body == null;
    }
};
const Leaf = struct {
    value: u32,
    pub const RequestLayoutState = void;
    pub const PrepaintState = void;
    pub fn id(_: *const Leaf) ?element.ElementId {
        return null;
    }
    pub fn sourceLocation(_: *const Leaf) ?std.lang.SourceLocation {
        return @src();
    }
    pub fn requestLayout(self: *Leaf, _: ?*const GlobalId, _: ?*const void, _: *W, _: *App) !element.Elements(W).LayoutRequest(void) {
        return .{ .layout_id = self.value, .state = {} };
    }
    pub fn prepaint(self: *Leaf, _: ?*const GlobalId, _: ?*const void, _: Rect, _: *void, w: *W, cx: *App) anyerror!void {
        if (w.reads) |ids| try cx.entities.extendAccessed(ids[0..1]);
        _ = w.log.push(self.value);
        _ = try w.rendered_frame.records.pushHitbox(box(self.value));
        w.layouts.index.lines_index += 1;
        if (w.recursive) try w.schedule(cx, self.value + 1, 1);
        if (w.nested and self.value == 1) {
            try w.schedule(cx, 3, 10);
            try w.schedule(cx, 2, 5);
        } else if (w.nested and self.value == 2) {
            try w.schedule(cx, 4, 4);
            try w.schedule(cx, 5, 10);
        }
    }
    pub fn paint(self: *Leaf, _: ?*const GlobalId, _: ?*const void, _: Rect, _: *void, _: *void, w: *W, cx: *App) !void {
        if (w.reads) |ids| try cx.entities.extendAccessed(ids[1..]);
        w.paints += 1;
        _ = w.log.push(self.value);
        w.layouts.index.lines_index += 1;
        try w.rendered_frame.insertPrimitive(quad(@floatFromInt(self.value)));
    }
};

test "frame records real AnyElement cache invalidation, dependencies in both passes and opacity corrections" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var slot1 = try cx.entities.reserve(u8);
    var slot2 = try cx.entities.reserve(u8);
    var one = try cx.entities.insert(&slot1, 1);
    defer one.deinit();
    var two = try cx.entities.insert(&slot2, 2);
    defer two.deinit();
    w.reads = .{ one.entityId(), two.entityId() };
    var path = try GlobalId.init(a, &.{.from("cache")});
    defer path.deinit();
    var family = [_]u8{ 'M', 'o', 'n', 'o' };
    w.family = &family;
    try testing.expect(!try w.draw(&cx, &path, 1));
    family[0] = 'X';
    w.family = "Mono";
    try testing.expect(try w.draw(&cx, &path, 0.5));
    try testing.expectEqual(1, w.requests);
    var reads = cx.entities.takeAccessed();
    defer reads.deinit(a);
    try testing.expect(reads.contains(one.entityId()) and reads.contains(two.entityId()));
    try testing.expectEqual(1, w.paints);
    try testing.expectEqual(1, w.rendered_frame.scene.len());
    try testing.expect(!try w.draw(&cx, &path, 0.5));
    try testing.expect(try w.draw(&cx, &path, 0.5));
    inline for (.{ "dirty", "refreshing", "accessible" }) |field| {
        @field(w, field) = true;
        try testing.expect(!try w.draw(&cx, &path, 0.5));
        @field(w, field) = false;
    }
    const nan: f32 = @bitCast(@as(u32, 0x7fc00021));
    w.opacity = nan;
    try testing.expect(!try w.draw(&cx, &path, nan));
    try testing.expect(try w.draw(&cx, &path, nan));
    try testing.expectEqual(1, w.requests);
    try testing.expectEqual(6, w.renders);
}

test "frame records nested deferred rounds are stable, globally sorted, replayed and reclaimed" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var path = try GlobalId.init(a, &.{.from("deferred")});
    defer path.deinit();
    w.nested = true;
    for (0..3) |pass| {
        try testing.expectEqual(pass != 0, try w.draw(&cx, &path, 1));
        const frame = &w.rendered_frame;
        try testing.expectEqual(4, frame.active_deferred_draws.items.len);
        try testing.expectEqual(4, frame.deferred_draws.count);
        if (pass == 0) try w.log.expect(&.{ 1, 2, 3, 4, 5, 1, 4, 2, 3, 5 }) else try w.log.expect(&.{});
        var hits: Log = .{};
        frame.records.hitboxesRev(&hits, Log.hit);
        try hits.expect(&.{ 5, 3, 2, 4, 1 });
        try testing.expectEqual(5, frame.scene.len());
    }
    w.dirty = true;
    w.nested = false;
    _ = try w.draw(&cx, &path, 1);
    try testing.expectEqual(0, w.rendered_frame.deferred_draws.count);
    try testing.expectEqual(1, w.rendered_frame.scene.len());
}

test "frame records native dedup changes occlusion, cursor priority, inspector identity" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    const frame = &w.rendered_frame;
    const r = &frame.records;
    try frame.beginFrame();
    var background = box(1);
    background.behavior = .block_mouse;
    _ = try r.pushHitbox(background);
    const child = try frame.beginPrepaint();
    try r.pushNativeViewHitbox(.forTest(7), try r.pushHitbox(box(2)));
    try frame.endPrepaint();
    try r.pushNativeViewHitbox(.forTest(7), try r.pushHitbox(box(3)));
    var scroll = box(4);
    scroll.behavior = .block_mouse_except_scroll;
    _ = try r.pushHitbox(scroll);
    var scratch: std.ArrayList(scene.HitboxId) = .empty;
    defer scratch.deinit(a);
    try frame.preparePaint();
    const initial = try frame.hitTest(.init(g.px(5), g.px(5)), &scratch);
    try testing.expectEqual(3, initial.ids.len);
    try testing.expectEqual(1, initial.hover_hitbox_count);
    try testing.expectEqual(2, initial.ids[2].value);
    const q = quad(0);
    try frame.insertPrimitive(scene.PaintNativeView{ .id = .forTest(7), .hitbox_id = box(3).id, .bounds = q.bounds, .content_mask = q.content_mask });
    try frame.beginPaint(child);
    try frame.insertPrimitive(scene.PaintNativeView{ .id = .forTest(7), .hitbox_id = box(2).id, .bounds = q.bounds, .content_mask = q.content_mask });
    try frame.endPaint();
    try r.pushCursorStyle(.{ .style = .arrow, .hitbox_id = null });
    try r.pushCursorStyle(.{ .style = .i_beam, .hitbox_id = box(4).id });
    try testing.expect(try frame.finishFrame(true));
    const changed = try frame.hitTest(.init(g.px(5), g.px(5)), &scratch);
    try testing.expectEqual(2, changed.ids.len);
    try testing.expectEqual(3, changed.ids[1].value);
    try testing.expectEqual(style.CursorStyle.arrow, frame.cursorStyle(changed, null).?);
    const inspector = &frame.inspector;
    var path: element.InspectorElementPath = .{ .global_id = try .init(a, &.{.from("child")}), .source_location = @src() };
    defer path.global_id.deinit();
    var id = try inspector.build(a, &path);
    defer id.deinit();
    var duplicate = try inspector.build(a, &path);
    defer duplicate.deinit();
    try testing.expectEqual(1, duplicate.instance_id);
    try inspector.insert(a, box(3).id, &id, true);
    try inspector.insert(a, box(3).id, &duplicate, true);
    var picked = inspector.hovered(changed.ids, 99).?;
    defer picked.id.deinit();
    try testing.expectEqual(1, picked.id.instance_id);
    inspector.clear();
    try testing.expect(picked.id.path.global_id.eql(path.global_id));
}

test "frame records outer groups rebind only external ancestors, invalidate absent and changed hover" {
    var records = try Records.init(a);
    defer records.deinit();
    var w: W = .{};
    const name = Group.newStatic("group");
    const parent = try records.beginPrepaint();
    const child = try records.beginPrepaint();
    records.endRecord();
    records.endRecord();
    try records.beginPaint(parent);
    try records.beginPaint(child);
    var cell = try records.bindOuterGroup(name, box(7).id, 0, true, false);
    defer cell.deinit();
    var same = try records.bindOuterGroup(name, box(9).id, 0, true, false);
    defer same.deinit();
    try testing.expectEqual(cell.get(), same.get());
    var internal = try records.bindOuterGroup(.newStatic("local"), box(6).id, 1, true, false);
    defer internal.deinit();
    records.endRecord();
    records.endRecord();
    try testing.expect(!records.outerGroupsMatch(parent, &w));
    w.provider = .{ .depth = 0, .contains_mouse = true };
    try testing.expect(records.outerGroupsMatch(parent, &w));
    w.provider.?.depth = 1;
    try testing.expect(!records.outerGroupsMatch(parent, &w));
    w.provider.?.depth = 0;
    w.group_hit = box(11).id;
    w.hovered = 11;
    try testing.expect(records.rebindOuterGroups(parent, &w));
    try testing.expectEqual(11, cell.get().value);
    try testing.expectEqual(6, internal.get().value);
    try testing.expect(!records.outerGroupsMatch(parent, &w));
    const missing = try records.beginPrepaint();
    try records.recordMissingOuterGroup(name);
    try records.recordMissingOuterGroup(name);
    records.endRecord();
    try testing.expect(!records.outerGroupsMatch(missing, &w));
    w.provider = null;
    try testing.expect(records.outerGroupsMatch(missing, &w));
}

fn increment(state: *?usize, _: *W) usize {
    state.* = (state.* orelse 0) + 1;
    return state.*.?;
}

test "frame records rollback restores state owners, focus and layouts, retains descendants on reuse" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    const frame = &w.rendered_frame;
    const M = element.WindowMethods(W);
    var path = try GlobalId.init(a, &.{.from("existing")});
    defer path.deinit();
    try frame.beginFrame();
    const parent = try frame.beginPrepaint();
    const child = try frame.beginPrepaint();
    _ = try M.withElementStateMut(&w, usize, &path, increment);
    try frame.endPrepaint();
    try frame.endPrepaint();
    try frame.preparePaint();
    try frame.beginPaint(parent);
    try frame.beginPaint(child);
    try frame.endPaint();
    try frame.endPaint();
    _ = try frame.finishFrame(true);
    try frame.beginFrame();
    const Retry = struct {
        parent_id: f.FrameRecordId,
        path: *const GlobalId,
        pub fn call(self: *@This(), window: *W) !void {
            const fr = &window.rendered_frame;
            _ = try fr.beginPrepaint();
            try fr.records.pushLayoutScope(.{ .value = 80 });
            _ = try fr.pushDispatchNode();
            window.a11y.nodes += 1;
            try fr.dispatch_tree.setFocusId(@fromBackingInt(3));
            fr.focus = @fromBackingInt(3);
            _ = try M.withElementStateMut(window, usize, self.path, increment);
            _ = try M.withElementStateMut(window, usize, &.{}, increment);
            try fr.reusePrepaintRecord(self.parent_id, null);
            window.layouts.index.lines_index += 2;
            fr.popDispatchNode();
            try fr.endPrepaint();
            return error.Retry;
        }
    };
    var retry = Retry{ .path = &path, .parent_id = parent };
    try testing.expectError(error.Retry, f.WindowMethods(W).transact(&w, &retry));
    try testing.expectEqual(0, w.a11y.nodes);
    try testing.expectEqual(0, w.a11y.depth);
    try testing.expectEqual(1, w.element_states.count());
    try testing.expectEqual(0, w.layouts.index.lines_index);
    try testing.expectEqual(null, frame.focus);
    try testing.expectEqual(0, frame.dispatch_tree.pendingUpdatesLen());
    try testing.expectEqualSlices(u64, &.{80}, frame.records.current().layout_scopes.items);
    try frame.reusePrepaintRecord(parent, null);
    try frame.preparePaint();
    var pre: f.LayoutRange = .{};
    var paint: f.LayoutRange = .{};
    try frame.reusePaintRecord(parent, &pre, &paint, &w.layouts);
    _ = try frame.finishFrame(true);
    try testing.expectEqual(1, w.element_states.count());
    try frame.beginFrame();
    try testing.expectEqual(3, try M.withElementStateMut(&w, usize, &path, increment));
    try frame.preparePaint();
    _ = try frame.finishFrame(true);
    try testing.expectEqual(1, w.element_states.count());
    try frame.beginFrame();
    try frame.preparePaint();
    _ = try frame.finishFrame(true);
    try testing.expectEqual(0, w.element_states.count());
}

test "frame records owning listener checkout, stale handlers, tooltip snapshots and retained scene buffers" {
    const Drop = struct {
        calls: *usize,
        pub fn deinit(self: *@This()) void {
            self.calls.* += 1;
        }
    };
    const Owned = struct {
        pub const InputHandler = Drop;
        pub const MouseListener = Drop;
        pub const TooltipRequest = Drop;
    };
    var count: usize = 0;
    var r = try f.FrameRecords(Owned).init(a);
    defer r.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    const root = r.root();
    try r.pushTooltipRequest(.{ .calls = &count });
    try r.pushInputHandler(.{ .calls = &count });
    try r.pushMouseListener(.{ .calls = &count });
    var tips = try r.tooltipRequestsRev();
    const listeners = r.takeMouseListeners(root).?;
    const handler = r.takeInputHandler().?;
    try r.finishFrame(try r.beginFrame(), &freed);
    try testing.expectEqual(0, count);
    _ = try r.beginPrepaint();
    r.endRecord();
    r.restoreInputHandler(handler);
    r.restoreMouseListeners(root, listeners.listeners);
    try testing.expectEqual(2, count);
    tips.deinit();
    try testing.expectEqual(3, count);
    var slot: f.CheckoutSlot(Drop) = .{};
    slot.set(a, .{ .calls = &count });
    slot.restore(a, .{ .calls = &count });
    slot.set(a, .{ .calls = &count });
    slot.deinit(a);
    try testing.expectEqual(6, count);
    if (scene.PaintSurface.has_image_buffer) {
        const Ref = struct {
            refs: usize = 1,
            fn retain(s: *@This()) void {
                s.refs += 1;
            }
            fn release(s: *@This()) void {
                s.refs -= 1;
            }
        };
        var ref: Ref = .{};
        const q = quad(0);
        var surface = scene.PaintSurface{ .bounds = q.bounds, .content_mask = q.content_mask, .image_buffer = .init(&ref, Ref.retain, Ref.release) };
        var target = scene.Scene.init(a);
        defer target.deinit();
        try r.insertPrimitive(surface);
        surface.deinit();
        try r.flattenRecord(r.root(), &target);
        try testing.expectEqual(2, ref.refs);
        try r.finishFrame(try r.beginFrame(), &freed);
        try testing.expectEqual(1, ref.refs);
        target.clear();
        try testing.expectEqual(0, ref.refs);
    }
}

fn exerciseAllocations(alloc: std.mem.Allocator) !void {
    var records = try Records.init(alloc);
    defer records.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(alloc);
    const prev = try records.beginFrame();
    const child = try records.beginPrepaint();
    try pushPre(&records, 1);
    try pushPre(&records, 2);
    try records.pushNativeViewHitbox(.forTest(1), 0);
    try records.pushLayoutScope(.{ .value = 5 });
    try records.current().dispatch_nodes.append(alloc, @fromBackingInt(4));
    records.endRecord();
    try records.prepareNativeViewHitboxes();
    try records.beginPaint(child);
    try records.pushLayer();
    try records.insertPrimitive(quad(0));
    try records.popLayer();
    try pushPaint(&records, 1);
    try pushPaint(&records, 2);
    try pushPaint(&records, 3);
    try records.pushDebugBounds("selector", rect());
    var bounds: f.DebugBoundsMap = .{};
    defer bounds.deinit(alloc);
    var text = try Group.init(alloc, "a group with a name long enough to be heap allocated");
    defer text.deinit();
    var h = try records.bindOuterGroup(text, box(2).id, 0, true, true);
    defer h.deinit();
    try records.recordMissingOuterGroup(.newStatic("absent"));
    records.endRecord();
    try records.collectDebugBounds(&bounds);
    var scene_out = scene.Scene.init(alloc);
    defer scene_out.deinit();
    try records.flattenRecord(child, &scene_out);
    try scene_out.finish();
    var snap = try records.tooltipRequestsRev();
    defer snap.deinit();
    try records.finishFrame(prev, &freed);
    const old = try records.beginFrame();
    const cp = records.checkpoint();
    _ = try records.beginStandalonePrepaint();
    try records.reusePrepaint(child);
    try pushPre(&records, 4);
    try records.pushLayoutScope(.{ .value = 99 });
    records.endRecord();
    var rolled = records.rollbackCheckpoint(cp) catch |err| {
        try testing.expectEqual(1, records.tx_depth);
        try testing.expect(records.get(child) != null);
        return err;
    };
    defer rolled.deinit(alloc);
    try testing.expect(records.isReusable(child));
    try freed.layout_scopes.append(alloc, 1);
    records.finishFrame(old, &freed) catch |err| {
        try testing.expect(records.get(old) != null and records.get(child) != null);
        try testing.expectEqualSlices(u64, &.{1}, freed.layout_scopes.items);
        try testing.expectEqual(0, freed.dispatch_nodes.items.len);
        try testing.expectEqual(0, freed.deferred_draws.items.len);
        return err;
    };
    try testing.expectEqualSlices(u64, &.{ 1, 5 }, freed.layout_scopes.items);
    try testing.expect(bounds.get("selector").?.eql(rect()));
    try testing.expectEqual(2, snap.requests.items[0].get().*);
    const text_style = style.TextStyle{
        .font_family = "custom",
        .font_fallbacks = .fromFonts(&.{ "first", "second" }),
        .text_overflow = .{ .truncate_middle = "..." },
    };
    var cache = try f.ViewRecording.init(alloc, child, .init(rect(), .{ .bounds = rect() }, text_style, g.px(12), 1));
    defer cache.deinit();
    try testing.expect(cache.cache_key.text_style.eql(text_style));
}

test "frame records every allocation failure releases payloads, preserves sweep and rollback" {
    try testing.checkAllAllocationFailures(a, exerciseAllocations, .{});
}

test "frame records randomized cache forest agrees with flat hit, cursor, listener and scene oracle" {
    const Cache = struct { id: f.FrameRecordId, value: u32 };
    var cached: [16]?Cache = @splat(null);
    var generator = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const rng = generator.random();
    var records = try Records.init(a);
    defer records.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    var output = scene.Scene.init(a);
    defer output.deinit();
    var direct = scene.Scene.init(a);
    defer direct.deinit();
    var order: [cached.len]usize = undefined;
    for (&order, 0..) |*item, i| item.* = i;
    for (0..100) |round| {
        const previous = try records.beginFrame();
        var expected_pre: Log = .{};
        var expected_paint: Log = .{};
        var visit: Log = .{};
        freed.clear();
        output.clear();
        direct.clear();
        rng.shuffle(usize, &order);
        var reused: [cached.len]bool = @splat(false);
        var parents: [cached.len]f.FrameRecordId = undefined;
        for (order) |i| {
            parents[i] = try records.beginPrepaint();
            const first: u32 = @intCast(i + 1);
            if (rng.boolean()) {
                try pushPre(&records, first);
                _ = expected_pre.push(first);
            }
            if (rng.uintLessThan(u8, 5) == 0) {
                cached[i] = null;
            } else {
                if (cached[i] != null and rng.boolean()) {
                    reused[i] = true;
                    try records.reusePrepaint(cached[i].?.id);
                } else {
                    const value: u32 = @intCast(round * 16 + i + 17);
                    cached[i] = .{ .id = try records.beginPrepaint(), .value = value };
                    try pushPre(&records, value);
                    records.endRecord();
                }
                _ = expected_pre.push(cached[i].?.value);
            }
            records.endRecord();
        }
        rng.shuffle(usize, &order);
        for (order) |i| {
            try records.beginPaint(parents[i]);
            if (cached[i]) |entry| {
                if (reused[i]) {
                    try records.reusePaint(entry.id);
                } else {
                    try records.beginPaint(entry.id);
                    try pushPaint(&records, entry.value);
                    try records.insertPrimitive(quad(@floatFromInt(entry.value)));
                    records.endRecord();
                }
                try direct.insertPrimitive(quad(@floatFromInt(entry.value)));
                _ = expected_paint.push(entry.value);
            }
            const last: u32 = @intCast(i + 1);
            try pushPaint(&records, last);
            try records.insertPrimitive(quad(@floatFromInt(last)));
            try direct.insertPrimitive(quad(@floatFromInt(last)));
            _ = expected_paint.push(last);
            records.endRecord();
            try records.flattenRecord(parents[i], &output);
        }
        try records.finishFrame(previous, &freed);
        try output.finish();
        try direct.finish();
        try testing.expectEqualDeep(direct.quads.items, output.quads.items);
        const pre = expected_pre.items[0..expected_pre.len];
        const paint = expected_paint.items[0..expected_paint.len];
        std.mem.reverse(u32, pre);
        records.hitboxesRev(&visit, Log.hit);
        try visit.expect(pre);
        try testing.expect(records.dispatchMouseListeners(records.root(), .capture, &visit, Log.mouse));
        try visit.expect(paint);
        std.mem.reverse(u32, paint);
        records.cursorStylesRev(&visit, Log.cursor);
        try visit.expect(paint);
        try testing.expect(records.dispatchMouseListeners(records.root(), .bubble, &visit, Log.mouse));
        try visit.expect(paint);
    }
}

test "glyph journal matches generic insertion for clipping, sprite modes and layer summaries" {
    const bridge = @import("../window_sprites/records.zig");
    var actual = try Records.init(a);
    defer actual.deinit();
    var expected = try Records.init(a);
    defer expected.deinit();
    const journal = bridge.FrameRecords.init(&actual);
    try testing.expect(journal.record_glyph != null);
    var rng = std.Random.DefaultPrng.init(0xe1a7146);
    const random = rng.random();
    for (0..32) |_| {
        try actual.pushLayer();
        try expected.pushLayer();
        for (0..64) |index| {
            const subpixel = random.boolean();
            const glyph = bridge.Glyph{
                .bounds = quad(random.float(f32) * 80 - 40).bounds,
                .content_mask = quad(0).content_mask,
                .color = .{ .a = random.float(f32) },
                .tile = .{
                    .texture_id = .{ .kind = if (subpixel) .subpixel else .monochrome, .index = 1 },
                    .tile_id = .deserialize(@intCast(index)),
                    .bounds = .{},
                },
                .subpixel = subpixel,
            };
            try journal.paintGlyph(&glyph);
            if (subpixel) {
                try expected.insertPrimitive(scene.SubpixelSprite{ .tile = glyph.tile, .bounds = glyph.bounds, .color = glyph.color, .content_mask = glyph.content_mask });
            } else {
                try expected.insertPrimitive(scene.MonochromeSprite{ .tile = glyph.tile, .bounds = glyph.bounds, .color = glyph.color, .content_mask = glyph.content_mask });
            }
        }
        try actual.popLayer();
        try expected.popLayer();
    }
    const operations = actual.current().paint_operations.items;
    try testing.expectEqual(expected.current().paint_operations.items.len, operations.len);
    for (expected.current().paint_operations.items, operations) |want, got| switch (want) {
        .flat_layer => |layer| try testing.expectEqualDeep(layer, got.flat_layer),
        .primitive => |value| switch (value) {
            .subpixel_sprite => |sprite| try testing.expectEqualDeep(sprite, got.primitive.subpixel_sprite),
            .monochrome_sprite => |sprite| try testing.expectEqualDeep(sprite, got.primitive.monochrome_sprite),
            else => unreachable,
        },
        .end_layer => try testing.expect(got == .end_layer),
        else => unreachable,
    };
}

test "frame records release pooled paths and animations independently of the replayed scene" {
    var builder = try @import("../path.zig").PathBuilder.fromSvg(a, "M0 0H10V10H0Z");
    defer builder.deinit();
    var shape = try builder.build();
    defer shape.deinit();
    const mask = scene.ContentMask(g.Pixels){ .bounds = .init(.{}, .init(g.px(12), g.px(12))) };
    var path = try scene.PaintedPath.init(a, shape, 1, mask, .from(@import("../color.zig").blue()));
    defer path.deinit();
    var r = try Records.init(a);
    defer r.deinit();
    var freed: f.FreedRecords = .{};
    defer freed.deinit(a);
    const q = quad(0);
    const tile: atlas.AtlasTile = .{ .texture_id = .{ .kind = .monochrome, .index = 1 }, .tile_id = .deserialize(3), .bounds = .{} };
    const sprite = scene.MonochromeSprite{ .tile = tile, .bounds = q.bounds, .content_mask = q.content_mask };
    const timed = @import("../transformation.zig").TimedTransformation.init(std.Io.Duration.fromSeconds(2));
    var output = scene.Scene.init(a);
    defer output.deinit();
    for (0..24) |i| {
        try testing.expectEqual(0, r.current().paint_operations.items.len);
        try r.pushLayer();
        for (0..32) |_| try r.insertPrimitive(sprite);
        if (i % 3 == 1) try r.insertPrimitive(path);
        if (i % 3 == 2) try r.insertAnimatedSprite(sprite, .init(timed, .{}, 1));
        try r.popLayer();
        const paths: usize = @intFromBool(i % 3 == 1);
        const animations: usize = @intFromBool(i % 3 == 2);
        try testing.expectEqual(1 + paths, path.shared.refs);
        try r.flattenRecord(r.root(), &output);
        try output.finish();
        try testing.expectEqual(1 + 2 * paths, path.shared.refs);
        freed.clear();
        try r.finishFrame(try r.beginFrame(), &freed);
        try testing.expectEqual(1 + paths, path.shared.refs);
        try testing.expectEqual(paths, output.paths.items.len);
        try testing.expectEqual(animations, output.animations.items.len);
        try testing.expectEqual(32 + animations, output.monochrome_sprites.items.len);
        output.clear();
        try testing.expectEqual(1, path.shared.refs);
    }
}

test "frame records animated sprite invalidates flat layer and receives a new scene animation on replay" {
    var r = try Records.init(a);
    defer r.deinit();
    const id = try r.beginPrepaint();
    r.endRecord();
    try r.beginPaint(id);
    try r.pushLayer();
    const q = quad(0);
    const tile: atlas.AtlasTile = .{ .texture_id = .{ .kind = .monochrome, .index = 1 }, .tile_id = .deserialize(3), .bounds = .{} };
    const sprite = scene.MonochromeSprite{ .tile = tile, .bounds = q.bounds, .content_mask = q.content_mask };
    const timed = @import("../transformation.zig").TimedTransformation.init(std.Io.Duration.fromSeconds(2)).withMaxFps(20);
    try r.insertAnimatedSprite(sprite, .init(timed, .{}, 1));
    try r.popLayer();
    r.endRecord();
    try testing.expect(r.get(id).?.paint_operations.items[0] == .start_layer);
    var output = scene.Scene.init(a);
    defer output.deinit();
    for (0..2) |_| try r.flattenRecord(id, &output);
    try output.finish();
    try testing.expectEqual(2, output.animations.items.len);
    try testing.expectEqual(1, output.monochrome_sprites.items[1].animation.value);
    try testing.expectEqual(50_000_000, output.animationFrameInterval().?.nanoseconds);
}

fn recordedSprite(i: u32) scene.MonochromeSprite {
    const q = quad(@floatFromInt(i % 19));
    return .{
        .bounds = q.bounds,
        .content_mask = q.content_mask,
        .tile = .{
            .texture_id = .{ .kind = .monochrome, .index = i % 3 },
            .tile_id = .deserialize(i),
            .bounds = .{},
        },
    };
}

fn recordedAnimation() scene.SpriteAnimation {
    const timed = @import("../transformation.zig").TimedTransformation.init(std.Io.Duration.fromSeconds(3)).withMaxFps(25);
    return .init(timed, .{}, 2);
}

test "frame records compact journal and standalone clones survive record teardown" {
    var r = try Records.init(a);
    defer r.deinit();
    const id = try r.beginPrepaint();
    r.endRecord();
    try r.beginPaint(id);
    try r.pushLayer();
    for (0..193) |i| try r.insertPrimitive(recordedSprite(@intCast(i)));
    try r.popLayer();
    try r.pushLayer();
    try r.insertAnimatedSprite(recordedSprite(913), recordedAnimation());
    try r.popLayer();
    r.endRecord();

    const ops = r.get(id).?.paint_operations.items;
    const Public = @TypeOf(ops[0].clone());
    try testing.expect(@sizeOf(@TypeOf(ops[0])) < @sizeOf(Public));
    const snapshot = try a.alloc(Public, ops.len);
    for (ops, snapshot) |*op, *out| out.* = op.clone();
    defer {
        for (snapshot) |*op| op.deinit();
        a.free(snapshot);
    }
    var actual = scene.Scene.init(a);
    defer actual.deinit();
    try r.flattenRecord(id, &actual);
    r.restartFrame();
    try actual.finish();
    var expected = scene.Scene.init(a);
    defer expected.deinit();
    try expected.replayOperations(snapshot, {}, struct {
        fn noChild(_: void, _: *scene.Scene, _: anytype) void {
            unreachable;
        }
    }.noChild);
    try expected.finish();
    try testing.expectEqual(194, actual.monochrome_sprites.items.len);
    try testing.expectEqual(1, actual.animations.items.len);
    try testing.expectEqualSlices(scene.MonochromeSprite, expected.monochrome_sprites.items, actual.monochrome_sprites.items);
    try testing.expectEqualDeep(expected.animations.items, actual.animations.items);
}

test "frame records animation and journal growth failures both leave the open layer flat" {
    for (0..2) |fail_after| {
        var failure = testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
        var r = try Records.init(failure.allocator());
        defer r.deinit();
        try r.pushLayer();
        const ops = &r.current().paint_operations;
        try ops.ensureUnusedCapacity(r.allocator, 3);
        while (ops.items.len < ops.capacity) try r.insertPrimitive(recordedSprite(@intCast(ops.items.len)));
        const len = ops.items.len;
        failure.fail_index = failure.alloc_index + fail_after;
        try testing.expectError(error.OutOfMemory, r.insertAnimatedSprite(ops.items[1].primitive.monochrome_sprite, recordedAnimation()));
        try testing.expectEqual(len, ops.items.len);
        failure.fail_index = std.math.maxInt(usize);
        try r.popLayer();
        try testing.expectEqual(len - 1, ops.items[0].flat_layer.len);
        try r.pushLayer();
        try r.insertAnimatedSprite(ops.items[1].primitive.monochrome_sprite, recordedAnimation());
        try r.popLayer();
        try testing.expect(ops.items[len + 1] == .start_layer);
        try testing.expectEqualDeep(recordedSprite(1), ops.items[len + 2].animated_sprite.sprite);
    }
}

test "frame records repeated nested links see only their recorded prefix and flat replay validates each body" {
    var r = try Records.init(a);
    defer r.deinit();
    const parent = try r.beginPrepaint();
    const child = try r.beginPrepaint();
    r.endRecord();
    r.endRecord();
    try r.beginPaint(parent);
    try r.pushLayer();
    try r.beginPaint(child);
    try r.pushLayer();
    for (0..23) |i| try r.insertPrimitive(recordedSprite(@intCast(i)));
    try r.popLayer();
    r.endRecord();
    try r.beginPaint(child);
    try r.insertAnimatedSprite(recordedSprite(41), recordedAnimation());
    r.endRecord();
    try r.popLayer();
    r.endRecord();
    try testing.expect(r.get(parent).?.paint_operations.items[0] == .start_layer);

    var output = scene.Scene.init(a);
    defer output.deinit();
    try r.flattenRecord(parent, &output);
    try output.finish();
    try testing.expectEqual(47, output.monochrome_sprites.items.len);
    try testing.expectEqual(1, output.animations.items.len);
    output.clear();
    const ops = r.get(child).?.paint_operations.items;
    ops[7] = .start_layer;
    try testing.expectError(error.InvalidFlatLayer, r.flattenRecord(child, &output));
    try testing.expectEqual(6, output.monochrome_sprites.items.len);
    try testing.expectEqual(0, output.animations.items.len);
}

test "frame records failed dispatch publication retains the previous root for retry" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var states = element.ElementStates.init(a);
    defer states.deinit();
    var failures = testing.FailingAllocator.init(a, .{});
    var frame = try TestFrame.init(a, .init(failures.allocator(), &cx.keymap, &cx.actions), &states);
    defer frame.deinit();
    try frame.beginFrame();
    const old = frame.records.root();
    const old_node = try frame.pushDispatchNode();
    try frame.dispatch_tree.setViewId(.fromU64(50));
    frame.popDispatchNode();
    try frame.preparePaint();
    _ = try frame.finishFrame(true);
    try frame.beginFrame();
    const node = try frame.pushDispatchNode();
    var registry = try focus.FocusRegistry.init(a, testing.io);
    defer registry.deinit();
    var handle = try registry.allocate();
    defer handle.deinit();
    try frame.setFocusHandle(handle, handle.id);
    frame.popDispatchNode();
    try frame.preparePaint();
    failures.fail_index = failures.alloc_index;
    try testing.expectError(error.OutOfMemory, frame.finishFrame(true));
    try testing.expect(frame.records.get(old) != null);
    try testing.expectEqual(old_node, frame.dispatch_tree.rootNodeId().?);
    try testing.expect(frame.wasViewRendered(.fromU64(50)));
    try testing.expectEqual(0, frame.freed.dispatch_nodes.items.len);
    failures.fail_index = std.math.maxInt(usize);
    _ = try frame.finishFrame(true);
    try testing.expectEqual(node, frame.dispatch_tree.rootNodeId().?);
    try testing.expect(frame.records.get(old) == null);
    try testing.expect(!frame.wasViewRendered(.fromU64(50)));
    try testing.expectEqual(node, frame.dispatch_tree.focusableNodeId(handle.id).?);
    try testing.expect(frame.animationFrameInterval() == null);
}

test "frame records dirty paths include every shared mount, then drain at publication" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    const frame = &w.rendered_frame;
    try frame.beginFrame();
    _ = try frame.pushDispatchNode();
    for ([_]u64{ 1, 2, 3 }) |parent| {
        _ = try frame.pushDispatchNode();
        try frame.dispatch_tree.setViewId(.fromU64(parent));
        if (parent != 3) {
            _ = try frame.pushDispatchNode();
            try frame.dispatch_tree.setViewId(.fromU64(9));
            frame.popDispatchNode();
        }
        frame.popDispatchNode();
    }
    frame.popDispatchNode();
    try frame.preparePaint();
    _ = try frame.finishFrame(true);
    try frame.markViewDirty(.fromU64(9));
    try testing.expectEqual(3, frame.dirty_views.count());
    for ([_]u64{ 1, 2, 9 }) |id| try testing.expect(frame.dirty_views.contains(.fromU64(id)));
    try frame.beginFrame();
    try frame.preparePaint();
    _ = try frame.finishFrame(true);
    try testing.expectEqual(0, frame.dirty_views.count());
    const Clock = struct {
        ticks: i96 = 0,
        pub fn now(self: *@This()) std.Io.Timestamp {
            self.ticks += 1;
            return .{ .nanoseconds = self.ticks };
        }
    };
    var clock: Clock = .{};
    var dirty: f.FrameDirtyAccumulator = .{};
    _ = dirty.record(&clock);
    _ = dirty.record(&clock);
    const last = dirty.take();
    try testing.expectEqual(1, clock.ticks);
    try testing.expectEqual(2, last.invalidations);
    try testing.expectEqual(0, dirty.invalidations);
    try testing.expectEqual(2, dirty.record(&clock).nanoseconds);
}

test "frame records invalidated layout spans, opacity bits and inherited text are independent" {
    var layouts: Layouts = .{};
    var span: f.LayoutRange = .{ .generation = 1, .start = .{ .lines_index = 1 }, .end = .{ .lines_index = 3 } };
    try span.reuse(3, &layouts);
    try testing.expectEqual(0, layouts.reused);
    try span.reuse(2, &layouts);
    try span.reuse(3, &layouts);
    try testing.expectEqual(2, layouts.reused);
    try testing.expectEqual(2, span.start.lines_index);
    try testing.expectEqual(4, span.end.lines_index);
    const base = f.ViewCacheKey.init(rect(), .{ .bounds = rect() }, .{}, g.px(12), 0);
    var changed = base;
    changed.opacity_bits = @bitCast(@as(f32, -0.0));
    try testing.expect(!changed.eql(&base));
    changed = base;
    changed.rem_size = g.px(13);
    try testing.expect(!changed.eql(&base));
    changed = base;
    changed.content_mask.bounds.origin.x = g.px(1);
    try testing.expect(!changed.eql(&base));
    changed = base;
    changed.bounds.size.height = g.px(15);
    try testing.expect(!changed.eql(&base));
    changed = base;
    changed.text_style.font_family = "different";
    try testing.expect(!changed.eql(&base));
}

test "frame records deferred depth ceiling and restart after an abandoned prepaint" {
    var cx = try App.init(a, testing.io);
    defer cx.deinit();
    var w: W = undefined;
    try w.init(&cx);
    defer w.deinit();
    var scope = element.ElementArenaScope.enter(&cx.event_arena);
    defer scope.deinit();
    const frame = &w.rendered_frame;
    try frame.beginFrame();
    const M = element.WindowMethods(W);
    try testing.expectEqual(1, try M.withElementStateMut(&w, usize, &.{}, increment));
    try frame.preparePaint();
    _ = try frame.finishFrame(true);

    try frame.beginFrame();
    _ = try frame.pushDispatchNode();
    w.recursive = true;
    try w.schedule(&cx, 1, 1);
    frame.popDispatchNode();
    try testing.expectError(error.DeferredDepthExceeded, frame.prepaintDeferredDraws(0, &w, &cx));
    try testing.expectEqual(10, w.log.len);
    try testing.expectEqual(11, frame.active_deferred_draws.items.len);
    const old_id = frame.active_deferred_draws.items[0];
    const old = frame.deferred_draws.get(old_id).?.record.?;
    try frame.restartFrame();
    try testing.expect(frame.deferred_draws.get(old_id) == null);
    try testing.expect(frame.records.get(old) == null);
    try testing.expectEqual(1, frame.records.records.count);
    try testing.expectEqual(0, frame.deferred_draws.count);
    try testing.expectEqual(2, try M.withElementStateMut(&w, usize, &.{}, increment));
    w.recursive = false;
    _ = try frame.pushDispatchNode();
    try w.schedule(&cx, 2, 1);
    frame.popDispatchNode();
    try frame.prepaintDeferredDraws(0, &w, &cx);
    try frame.preparePaint();
    try frame.paintDeferredDraws(0, 1, &w, &cx);
    _ = try frame.finishFrame(true);
    try testing.expectEqual(1, frame.scene.len());
    try testing.expectEqual(1, frame.deferred_draws.count);
    try testing.expect(frame.records.get(old) == null);
}
