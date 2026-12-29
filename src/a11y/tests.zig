//! Inline integration and fault-injection tests for the Zig rewrite of
//! crates/gpui/src/window/a11y.rs and element.rs under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = @import("../a11y.zig");
const geo = @import("../geometry.zig");
const input = @import("../interactive.zig");
const focus = @import("../focus.zig");
const debug_enabled = @import("tree.zig").debug_enabled;
const px = geo.px;
const gpa = t.allocator;
const A11y = a.A11y;
const Node = a.Node;
const Id = a.NodeId;
const fid: a.FocusId = @fromBackingInt(0x100000001);
const replacement: a.FocusId = @fromBackingInt(0x100000002);

fn box(x: f32, y: f32, w: f32, h: f32) a.Bounds {
    return geo.bounds(geo.point(px(x), px(y)), geo.size(px(w), px(h)));
}

fn activate(state: *A11y) !void {
    var callbacks = state.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try state.startFrame(.{}, 1);
}

test "a11y device edges handle f32 drift, signed half ties and fractional root extents" {
    try t.expectEqual(a.Rect{ .x0 = 20, .y0 = 40, .x1 = 220, .y1 = 140 }, a.a11yDeviceRect(box(10, 20, 100, 50), 2));
    const scale: f32 = 2.625;
    const x: f32 = @bitCast(@as(u32, @bitCast(@as(f32, 1038) / scale)) - 1);
    try t.expect(x * scale < 1038);
    try t.expectEqual(1038, a.a11yDeviceRect(box(x, 0, 10, 10), scale).x0);
    try t.expectEqual(a.Rect{ .x0 = -2, .y0 = 0, .x1 = 3, .y1 = 2 }, a.a11yDeviceRect(box(-2.5, 0.5, 6, 2), 1));
    try t.expectEqual(5.25, a.Rect.viewport(geo.size(px(2), px(4)), scale).x1);
}

test "a11y enabled, activated and cached are independent, both frame boundaries are sampled" {
    var disabled = try A11y.init(gpa, t.io, .{ .force_disabled = true });
    defer disabled.deinit();
    try disabled.startFrame(.{}, 1);
    try t.expect(!disabled.isEnabled() and !disabled.isActive() and disabled.callbacks(null) == null);
    try t.expect(try disabled.finishFrame(.{}) == null);
    try t.expect(try disabled.debugTreeJson(gpa) == null);
    var s = try A11y.init(gpa, t.io, .{ .window_title = "Initial" });
    defer s.deinit();
    try t.expect(s.isEnabled() and !s.isActive() and s.canReplayView());
    var cb = s.callbacks(null).?;
    defer cb.deinit();
    try s.startFrame(.{}, 1);
    var initial = try cb.activation();
    defer initial.deinit();
    try t.expectEqual(1, initial.nodes.len);
    try t.expectEqual(a.TreeId.root, initial.tree_id);
    try t.expectEqualStrings("Initial", initial.get(0).?.label.?);
    try t.expectEqual(null, initial.get(0).?.bounds);
    try t.expect(!s.isActive());
    try t.expect(try s.finishFrame(.{}) == null);
    try t.expect(s.lastA11yTreeUpdate() == null);
    const size = geo.size(px(30.25), px(80));
    try s.startFrame(size, 2);
    try t.expect(!s.canReplayView());
    try cb.deactivation();
    try t.expect(s.isActive());
    try s.setWindowTitle("New title");
    try t.expect(try s.finishFrame(.{ .scale_factor = 2, .viewport_size = size }) == null);
    try t.expect(!s.isActive());
    var previous = s.lastA11yTreeUpdate().?.clone();
    defer previous.deinit();
    try t.expectEqualStrings("Initial", previous.get(0).?.label.?);
    try t.expectEqual(60.5, previous.get(0).?.bounds.?.x1);
    try s.startFrame(.{}, 1);
    try t.expect(try s.finishFrame(.{}) == null);
    try t.expectEqual(1, s.capture.frame_number);
    var second = try cb.activation();
    defer second.deinit();
    try t.expectEqualStrings("Initial", second.get(0).?.label.?);
    for (0..2) |_| {
        try s.startFrame(size, 2);
        try t.expect(!s.canReplayView());
        const scope = try s.beginElement(11, .init(.button), box(2, 0, 10, 5), 2, .{});
        try s.endElement(scope);
        var update = (try s.finishFrame(.{})).?;
        defer update.deinit();
        try t.expectEqualStrings("New title", update.get(0).?.label.?);
        try t.expectEqual(2, update.nodes.len);
        try t.expectEqual(24, update.get(11).?.bounds.?.x1);
        try t.expectEqual(1, previous.nodes.len);
    }
    try t.expectEqual(3, s.capture.frame_number);
}

test "a11y focus is strict, can be deep, and cannot escape its subtree" {
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    try activate(&s);
    try s.trackFocus(null, fid, fid, false);
    try t.expect(!s.noteFocusWithoutNode(fid, "missing"));
    try s.trackFocus(44, replacement, replacement, false);
    try t.expectEqual(replacement, s.last_focus_without_node);
    try t.expect(s.nodes.focus == null);
    try t.expect(try s.pushNode(1, .init(.list), .{}));
    try s.trackFocus(1, fid, fid, false);
    try t.expect(s.last_focus_without_node == null);
    try t.expect(!s.nodes.focusIsAncestorOfCurrent());
    try t.expect(try s.pushNode(2, .init(.group), .{}));
    try t.expect(try s.pushNode(3, .init(.list_item), .{}));
    try t.expect(s.nodes.focusIsAncestorOfCurrent());
    try s.trackFocus(3, null, fid, true);
    try s.setActiveDescendant(3);
    try s.nodes.pop();
    try s.nodes.pop();
    try s.nodes.pop();
    try t.expect(try s.pushNode(4, .init(.list), .{}));
    try t.expect(try s.pushNode(5, .init(.list_item), .{}));
    try t.expect(!s.nodes.focusIsAncestorOfCurrent());
    try s.setActiveDescendant(5);
    try s.nodes.pop();
    try s.nodes.pop();
    var update = try s.endFrame(.{});
    defer update.deinit();
    try t.expectEqual(3, update.focus);
    try t.expectEqual(1, s.capture.last_gpui_focus);
    try t.expectEqual(3, s.capture.last_active_descendant);
    try s.beginFrame(.{});
    try t.expect(try s.pushNode(5, .init(.list_item), .{}));
    try s.setActiveDescendant(5);
    try s.nodes.pop();
    var unfocused = try s.endFrame(.{});
    defer unfocused.deinit();
    try t.expectEqual(0, unfocused.focus);
    try t.expectEqual(0, s.focus_ids.count());
}

test "a11y guards, duplicate bounds and defensive repair" {
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    try t.expectError(error.NoFrame, s.nodes.push(1, .init(.image)));
    try s.beginFrame(.{});
    try t.expectError(error.PopRoot, s.nodes.pop());
    const bounds = box(1, 2, 3, 4);
    try t.expect(try s.pushNode(1, .init(.list), bounds));
    if (debug_enabled) {
        try t.expectError(error.UnbalancedTree, s.endFrame(.{}));
        try t.expectError(error.NotFocusable, s.setFocus(1));
    }
    try s.setFocusable(1, fid);
    try s.setFocus(1);
    if (debug_enabled) {
        try t.expectError(error.MultipleFocus, s.setFocus(1));
        try t.expectError(error.FocusedNodeIsActiveDescendant, s.setActiveDescendant(1));
    } else {
        try s.setActiveDescendant(1);
        try t.expect(s.nodes.active_descendant == null);
        try s.setFocus(1);
    }
    for ([_]Id{ 2, 3 }) |id| {
        try t.expect(try s.pushNode(id, .init(.list_item), .{}));
        if (debug_enabled and id == 3) {
            try t.expectError(error.MultipleActiveDescendants, s.setActiveDescendant(id));
        } else try s.setActiveDescendant(id);
        try s.nodes.pop();
    }
    try s.nodes.pop();
    const checkpoint = s.beginTransaction();
    if (debug_enabled) {
        try t.expectError(error.DuplicateNodeId, s.pushNode(1, .init(.label), .{}));
        try t.expectError(error.DuplicateNodeId, s.nodes.pushLeaf(0, .init(.label)));
    } else {
        try t.expect(!try s.pushNode(1, .init(.label), .{}));
        try t.expect(!try s.nodes.pushLeaf(0, .init(.label)));
    }
    s.rollback(checkpoint);
    s.endTransaction();
    try t.expectEqual(bounds, s.node_bounds.get(1).?);
    var update = try s.endFrame(.{});
    defer update.deinit();
    try t.expectEqual(@as(Id, if (debug_enabled) 2 else 3), update.focus);
    try s.beginFrame(.{});
    try t.expect(try s.nodes.push(9, .{ .role = .list, .children = &.{ 1234, 7, 99 } }));
    try s.nodes.pop();
    try t.expect(try s.nodes.pushLeaf(7, .init(.label)));
    try s.nodes.setFocus(42);
    try s.nodes.setActiveDescendant(45);
    if (debug_enabled) {
        try t.expectError(error.MissingActiveDescendant, s.endFrame(.{}));
        s.nodes.active_descendant = null;
    }
    var repaired = try s.endFrame(.{});
    defer repaired.deinit();
    try t.expectEqual(0, repaired.focus);
    try t.expectEqualSlices(Id, &.{7}, repaired.get(9).?.children);
}

test "a11y nested rollback restores open parent, IDs, committed registrations and focus" {
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    try s.beginFrame(.{});
    var probe: Probe = .{};
    try s.setFocusable(50, fid);
    try s.addActionListener(0, .click, probe.listener());
    try t.expect(try s.pushNode(1, .init(.list), .{}));
    try s.setFocusable(1, fid);
    try s.setFocus(1);
    try t.expect(try s.nodes.pushLeaf(2, .init(.label)));
    const outer = s.beginTransaction();
    try s.setFocusable(50, replacement);
    const inner = s.beginTransaction();
    try s.setFocusable(50, fid);
    try s.setFocusable(50, @fromBackingInt(55));
    try t.expect(try s.pushNode(3, .init(.list_item), box(1, 2, 3, 4)));
    try s.setActiveDescendant(3);
    try t.expect(try s.nodes.pushLeaf(4, .init(.label)));
    try s.nodes.pop();
    s.rollback(inner);
    s.endTransaction();
    try t.expectEqual(replacement, s.focus_ids.get(50));
    try t.expect(!s.nodes.hasNode(3) and !s.nodes.hasNode(4));
    try t.expect(s.nodes.active_descendant == null);
    _ = s.beginTransaction();
    try t.expect(try s.pushNode(3, .init(.list_item), .{}));
    try s.setFocusable(3, replacement);
    try s.setActiveDescendant(3);
    try s.addActionListener(0, .focus, probe.listener());
    try s.addActionListener(3, .click, probe.listener());
    try s.nodes.pop();
    s.endTransaction();
    try t.expectEqual(2, s.action_listeners.get(0).?.items.len);
    s.rollback(outer);
    s.endTransaction();
    try t.expectEqual(2, probe.drops);
    try t.expectEqual(1, s.action_listeners.get(0).?.items.len);
    try t.expect(!s.action_listeners.contains(3));
    try t.expectEqual(fid, s.focus_ids.get(50));
    try t.expect(!s.focus_ids.contains(3) and !s.node_bounds.contains(3));
    try t.expect(try s.pushNode(3, .init(.list_item), .{}));
    try s.setActiveDescendant(3);
    try s.nodes.pop();
    const retry = s.beginTransaction();
    try t.expect(try s.pushNode(4, .init(.group), .{}));
    s.rollback(retry);
    s.endTransaction();
    try s.nodes.pop();
    var update = try s.endFrame(.{});
    defer update.deinit();
    try t.expectEqual(3, update.focus);
    try t.expectEqualSlices(Id, &.{ 2, 3 }, update.get(1).?.children);
    try s.beginFrame(.{});
    try t.expectEqual(3, probe.drops);
}

const Probe = struct {
    drops: usize = 0,
    calls: usize = 0,
    wakes: usize = 0,
    refreshes: usize = 0,
    clicks: usize = 0,
    down: ?input.MouseDownEvent = null,
    up: ?input.MouseUpEvent = null,
    value: [32]u8 = undefined,
    len: usize = 0,
    number: f64 = 0,

    fn cast(ptr: ?*anyopaque) *Probe {
        return @ptrCast(@alignCast(ptr.?));
    }

    fn call(ptr: ?*anyopaque, data: ?*const a.ActionData, window: *anyopaque, app: *anyopaque) void {
        const self = cast(ptr);
        std.debug.assert(window == app and self == cast(window));
        self.calls += 1;
        if (data) |v| switch (v.*) {
            .value => |s| {
                @memcpy(self.value[0..s.len], s);
                self.len = s.len;
            },
            .numeric_value => |x| self.number = x,
            else => {},
        };
    }

    fn release(ptr: ?*anyopaque) void {
        cast(ptr).drops += 1;
    }

    fn listener(self: *Probe) a.A11yActionListener {
        return .{ .context = self, .call = call, .release = release };
    }

    fn wake(ptr: ?*anyopaque) void {
        cast(ptr).wakes += 1;
    }

    fn refresh(ptr: *anyopaque, _: *anyopaque) void {
        cast(ptr).refreshes += 1;
    }

    fn dispatch(ptr: *anyopaque, event: input.PlatformInput, _: *anyopaque) void {
        const self = cast(ptr);
        switch (event) {
            .mouse_down => |down| self.down = down,
            .mouse_up => |up| {
                std.debug.assert(self.down != null);
                self.up = up;
                self.clicks += 1;
            },
            else => unreachable,
        }
    }

    fn context(self: *Probe) a.DispatchContext {
        return .{ .window = self, .app = self, .dispatch_event = dispatch, .refresh = refresh };
    }
};

test "a11y actions invoke every matching handler and fall back to logical click, live focus and blur" {
    var probe: Probe = .{};
    var registry = try focus.FocusRegistry.init(gpa, t.io);
    defer registry.deinit();
    var window = try focus.WindowFocus.init(gpa, &registry, .{});
    defer window.deinit();
    var cx = probe.context();
    cx.window_focus = &window;
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    try activate(&s);
    var handle = try registry.allocate();
    const scope = try s.beginElement(99, .init(.button), box(5, 8, 20, 40), 3, .{});
    try s.setFocusable(99, handle.id);
    try s.endElement(scope);
    try s.addActionListener(99, .set_value, probe.listener());
    try s.addActionListener(99, .increment, probe.listener());
    try s.addActionListener(99, .set_value, probe.listener());
    try t.expect(s.handleA11yAction(.{ .target_node = 99, .action = .set_value, .data = .{ .numeric_value = 123.5 } }, cx));
    try t.expectEqual(2, probe.calls);
    try t.expectEqual(123.5, probe.number);
    const click: a.ActionRequest = .{ .target_node = 99, .action = .click };
    try t.expect(s.handleA11yAction(click, cx));
    try t.expectEqual(geo.point(px(15), px(28)), probe.down.?.position);
    try t.expectEqual(probe.down.?.position, probe.up.?.position);
    try t.expect(probe.down.?.button == .left and !probe.down.?.first_mouse);
    try t.expectEqual(1, probe.up.?.click_count);
    try s.addActionListener(99, .click, probe.listener());
    try t.expect(s.handleA11yAction(click, cx));
    try t.expectEqual(3, probe.calls);
    try t.expectEqual(1, probe.clicks);
    try t.expect(s.handleA11yAction(.{ .target_node = 99, .action = .focus }, cx));
    try t.expectEqual(handle.id, window.current);
    try t.expect(s.handleA11yAction(.{ .target_node = 0, .action = .blur }, cx));
    try t.expect(window.current == null);
    handle.deinit();
    try t.expect(!s.handleA11yAction(.{ .target_node = 99, .action = .focus }, cx));
    try t.expect(!s.handleA11yAction(.{ .target_node = 102, .action = .click }, cx));
    try t.expect(!s.handleA11yAction(.{ .target_node = 99, .action = .expand }, cx));
    try s.beginFrame(.{});
    try t.expectEqual(4, probe.drops);
    try t.expect(!s.handleA11yAction(click, cx));
}

test "a11y callback queue copies payloads, wakes, refreshes and safely outlives window" {
    var probe: Probe = .{};
    var cb: a.A11yCallbacks = undefined;
    var initial: a.TreeUpdate = undefined;
    {
        var s = try A11y.init(gpa, t.io, .{ .window_title = "Owner" });
        defer s.deinit();
        cb = s.callbacks(.{ .context = &probe, .call = Probe.wake }).?;
        var other = cb.clone();
        defer other.deinit();
        initial = try other.activation();
        try s.startFrame(.{}, 1);
        try s.addActionListener(1, .set_value, probe.listener());
        var value = "payload".*;
        try cb.action(.{ .target_node = 1, .action = .set_value, .data = .{ .value = &value } });
        value[0] = 'Z';
        try cb.deactivation();
        try t.expectEqual(3, probe.wakes);
        try t.expectEqual(3, s.drainCallbacks(probe.context()));
        try t.expectEqual(0, s.drainCallbacks(probe.context()));
        try t.expectEqualStrings("payload", probe.value[0..probe.len]);
        try t.expectEqual(2, probe.refreshes);
        try cb.action(.{ .target_node = 1, .action = .set_value, .data = .{ .value = "undelivered" } });
    }
    defer initial.deinit();
    defer cb.deinit();
    try t.expectEqual(1, probe.drops);
    try t.expectEqualStrings("Owner", initial.get(0).?.label.?);
    try t.expectError(error.WindowClosed, cb.activation());
    try t.expectError(error.WindowClosed, cb.deactivation());
    try t.expectError(error.WindowClosed, cb.action(.{ .target_node = 0, .action = .blur }));
}

const ExampleElement = struct {
    role: ?a.Role = .list_box,
    writes: usize = 0,
    synthetic_calls: usize = 0,
    fail: bool = false,

    pub fn a11yRole(self: *@This()) ?a.Role {
        return self.role;
    }

    pub fn writeA11yInfo(self: *@This(), node: *Node) !void {
        self.writes += 1;
        try t.expectEqual(6, node.bounds.?.x0);
        a.writeInteractiveInfo(node, .{
            .label = "Select \"country\"",
            .keyshortcuts = "Ctrl+J",
            .author_id = "country",
            .selected = false,
            .disabled = true,
            .expanded = true,
            .toggled = .mixed,
            .orientation = .horizontal,
            .position_in_set = 1,
            .row_count = 9,
            .numeric_value = std.math.nan(f64),
        }, true, false, true, &.{});
        node.addAction(.show_context_menu);
    }

    pub fn a11ySyntheticChildren(self: *@This(), state: *usize, builder: *a.A11ySubtreeBuilder) !void {
        self.synthetic_calls += 1;
        try t.expectEqual(1, state.*);
        state.* += 1;
        const child = builder.syntheticNodeId("text");
        try t.expect(try builder.pushChild(child, Node.text("Québec")));
        builder.parentNode().description = "Choose one";
        if (self.fail) return error.Retry;
    }
};

const Prepaint = struct {
    state: *A11y,
    probe: *Probe,

    pub fn prepaint(self: @This(), _: anytype, count: *usize) !void {
        count.* += 1;
        if (self.state.nodes.currentId() != 60) return;
        try self.state.trackFocus(60, fid, fid, false);
        const item = try self.state.beginElement(61, .init(.list_box_option), .{}, 1, .{});
        try self.state.setActiveDescendant(61);
        try self.state.addActionListener(61, .click, self.probe.listener());
        try self.state.endElement(item);
    }
};

test "a11y drawable prepaint order, failed retry, transparent wrappers, debug JSON and synthetic provenance" {
    var probe: Probe = .{};
    var s = try A11y.init(gpa, t.io, .{ .window_title = "Choices" });
    defer s.deinit();
    const ctx: Prepaint = .{ .state = &s, .probe = &probe };
    var count: usize = 0;
    const bounds = box(3, 6, 10, 20);
    var element: ExampleElement = .{};
    try s.prepaintElement(&element, 60, bounds, 2, .{}, &count, ctx);
    try t.expectEqual(1, count);
    try t.expectEqual(0, element.writes);
    try activate(&s);
    try s.prepaintElement(&element, null, bounds, 2, .{}, &count, ctx);
    var no_hooks: struct {} = .{};
    try s.prepaintElement(&no_hooks, 50, bounds, 2, .{}, &count, ctx);
    element.role = null;
    try s.prepaintElement(&element, 51, bounds, 2, .{}, &count, ctx);
    try t.expectEqual(4, count);
    try t.expectEqual(0, element.writes);
    try t.expectEqual(0, element.synthetic_calls);
    try t.expectEqual(null, a.divRole(.generic_container));
    element.role = a.divRole(.list_box);
    element.fail = true;
    count = 0;
    try t.expectError(error.Retry, s.prepaintElement(&element, 60, bounds, 2, .{}, &count, ctx));
    try t.expectEqual(1, probe.drops);
    try t.expectEqual(0, s.transaction_depth);
    try t.expectEqual(0, s.node_bounds.count());
    try t.expect(!s.nodes.hasNode(60) and !s.nodes.hasNode(61));
    try t.expect(s.nodes.focus == null and s.nodes.active_descendant == null);
    const view = a.EntityId.fromU64(22);
    try s.recordViewType(view, "ExampleView");
    var name = "combo".*;
    const creator = s.nodeCreator(view, &name, "test.zig:42:9");
    element.fail = false;
    count = 0;
    try s.prepaintElement(&element, 60, bounds, 2, creator, &count, ctx);
    name[0] = 'x';
    try t.expectEqual(2, count);
    try t.expectEqual(2, element.writes);
    var update = (try s.finishFrame(.{ .scale_factor = 2, .tab_stop_count = 3, .viewport_size = bounds.size })).?;
    try t.expectEqual(61, update.focus);
    const parent = update.get(60).?;
    try t.expectEqualStrings("Choose one", parent.description.?);
    try t.expectEqualStrings("country", parent.author_id.?);
    try t.expect(parent.disabled);
    try t.expectEqualSlices(Id, &.{ 61, a.syntheticNodeId(60, "text") }, parent.children);
    try t.expect(!s.node_bounds.contains(parent.children[1]));
    update.deinit();
    const bytes = (try s.debugTreeJson(gpa)).?;
    defer gpa.free(bytes);
    const again = (try s.debugTreeJson(gpa)).?;
    defer gpa.free(again);
    try t.expectEqualStrings(bytes, again);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expectEqualStrings("d", obj.get("root").?.string);
    try t.expectEqualStrings("c", obj.get("gpui_focus").?.string);
    try t.expectEqualStrings("a", obj.get("active_descendant_focus").?.string);
    const frame = obj.get("frame").?.object;
    try t.expectEqualStrings("Choices", frame.get("window_title").?.string);
    try t.expectEqual(1, frame.get("frame_number").?.integer);
    try t.expectEqual(4, frame.get("node_count").?.integer);
    try t.expectEqual(3, frame.get("tab_stop_count").?.integer);
    try t.expectEqual(29, frame.get("rendered_at").?.string.len);
    const nodes = obj.get("nodes").?.object;
    const combo = nodes.get("c").?.object;
    try t.expectEqualStrings("60", combo.get("accesskit_id").?.string);
    try t.expectEqualStrings("b", combo.get("children").?.array.items[1].string);
    try t.expect(!combo.contains("synthetic"));
    const aria = combo.get("aria").?.object;
    try t.expectEqualStrings("ListBox", aria.get("role").?.string);
    const supported = aria.get("on_action").?.array.items;
    try t.expectEqualStrings("Click", supported[0].string);
    try t.expectEqualStrings("Focus", supported[1].string);
    try t.expectEqualStrings("ShowContextMenu", supported[2].string);
    try t.expectEqualStrings("Select \"country\"", aria.get("label").?.string);
    try t.expectEqualStrings("Mixed", aria.get("toggled").?.string);
    try t.expectEqualStrings("Horizontal", aria.get("orientation").?.string);
    try t.expectEqual(0, aria.get("position_in_set").?.integer);
    try t.expect(aria.get("numeric_value").? == .null);
    try t.expect(!aria.get("selected").?.bool);
    try t.expect(!aria.contains("author_id") and !aria.contains("disabled"));
    const synthetic = nodes.get("b").?.object;
    try t.expectEqualStrings("Québec", synthetic.get("aria").?.object.get("value").?.string);
    try t.expect(!synthetic.contains("children"));
    if (debug_enabled) {
        try t.expectEqualStrings("combo", combo.get("element_id").?.string);
        try t.expectEqualStrings("combo", synthetic.get("element_id").?.string);
        try t.expectEqualStrings("ExampleView", synthetic.get("view").?.string);
        try t.expectEqualStrings("test.zig:42:9", synthetic.get("source_location").?.string);
        try t.expect(synthetic.get("synthetic").?.bool);
    } else try t.expect(!synthetic.contains("synthetic") and !combo.contains("element_id"));
}

test "a11y text runs preserve selectable clusters, word indices, line breaks, geometry and selections" {
    const value = "a\u{301} 🐈\r\n";
    var lengths = [_]u8{ 3, 1, 4, 2 };
    var widths = [_]f32{ 8, 2, 11, 0 };
    const run: a.TextRun = .{
        .character_lengths = &lengths,
        .word_starts = &.{ 0, 2 },
        .character_positions = &.{ 0, 8, 10, 21 },
        .character_widths = &widths,
        .text_direction = .left_to_right,
        .previous_on_line = 88,
    };
    try t.expectEqual(4, run.byteOffset(2));
    try t.expectEqual(value.len, run.byteOffset(4));
    try t.expectEqual(3, run.characterIndex(8));
    try t.expect(run.characterIndex(5) == null);
    try t.expect(run.byteOffset(5) == null);
    try t.expectError(error.InvalidTextRun, Node.textRun(value, .{ .character_lengths = &.{ 3, 1, 4, 1, 1 } }));
    try t.expectError(error.InvalidTextRun, Node.textRun("É", .{ .character_lengths = &.{ 1, 1 } }));
    try t.expectError(error.InvalidTextRun, Node.textRun("xy", .{ .character_lengths = &.{1} }));
    try t.expectError(error.InvalidTextRun, Node.textRun("xy", .{ .character_lengths = &.{ 1, 1 }, .word_starts = &.{ 1, 0 } }));
    try t.expectError(error.InvalidTextRun, Node.textRun("x", .{ .character_lengths = &.{1}, .character_widths = &.{} }));
    _ = try Node.textRun("", .{ .character_lengths = &.{} });
    var builder = a.A11yNodeBuilder.init(gpa);
    defer builder.deinit();
    try builder.beginFrame(null, .{});
    const selection: a.TextSelection = .{ .anchor = .{ .node = 89, .character_index = 2 }, .focus = .{ .node = 89, .character_index = 3 } };
    try t.expect(try builder.push(12, .{ .role = .multiline_text_input, .text_selection = selection }));
    try t.expect(try builder.pushLeaf(88, try Node.textRun("Hi", .{ .character_lengths = &.{ 1, 1 }, .next_on_line = 89 })));
    try t.expect(try builder.pushLeaf(89, try Node.textRun(value, run)));
    lengths[0] = 0;
    widths[1] = 100;
    try builder.pop();
    var frame = try builder.finalize();
    defer frame.deinit();
    try t.expectEqual(selection, frame.get(12).?.text_selection.?);
    const retained = frame.get(89).?.text_run.?;
    try retained.validate(frame.get(89).?.value.?);
    try t.expectEqual(3, retained.character_lengths[0]);
    try t.expectEqual(2, retained.character_widths.?[1]);
    try t.expectEqual(88, retained.previous_on_line);
    try t.expect(frame.get(89).?.eql(frame.get(89).?));
}

test "a11y randomized frames match independent membership, update and focus model" {
    const n = 48;
    var prng = std.Random.DefaultPrng.init(0xa11f8033604e6b36);
    const random = prng.random();
    var before: [n]u8 = @splat(0);
    var previous: ?a.TreeUpdate = null;
    defer if (previous) |*update| update.deinit();
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    for (0..120) |frame_no| {
        try s.beginFrame(.{});
        var after = before;
        var membership_changed = false;
        var expected_count: usize = 1;
        var expected_focus: Id = 0;
        for (&after, 1..) |*value, id| {
            if (random.boolean()) value.* = random.intRangeAtMost(u8, 0, 3);
            if ((value.* == 0) != (before[id - 1] == 0)) membership_changed = true;
            if (value.* == 0) continue;
            const checkpoint = s.beginTransaction();
            const node: Node = .{ .role = .label, .value = switch (value.*) {
                1 => "A",
                2 => "B",
                else => "C",
            } };
            try t.expect(try s.pushNode(id, node, .{}));
            try s.nodes.pop();
            if (random.boolean()) {
                s.rollback(checkpoint);
                try t.expect(!s.nodes.hasNode(id));
                try t.expect(try s.pushNode(id, node, .{}));
                try s.nodes.pop();
            }
            s.endTransaction();
            expected_count += 1;
            if (expected_focus == 0 and random.intRangeAtMost(u8, 0, 9) == 0) {
                expected_focus = id;
                try s.setFocusable(id, fid);
                try s.setFocus(id);
            }
        }
        var update = try s.endFrame(.{});
        errdefer update.deinit();
        try t.expectEqual(expected_count, update.nodes.len);
        try t.expectEqual(expected_focus, update.focus);
        var delta = try update.diff(gpa, previous);
        defer delta.deinit();
        try t.expectEqual(previous == null or previous.?.focus != expected_focus, delta.focus_changed);
        try t.expectEqual(frame_no == 0, std.mem.findScalar(Id, delta.added.items, 0) != null);
        try t.expectEqual(frame_no > 0 and membership_changed, std.mem.findScalar(Id, delta.changed.items, 0) != null);
        for (before, after, 1..) |old, new, id| {
            try t.expectEqual(old == 0 and new != 0, std.mem.findScalar(Id, delta.added.items, id) != null);
            try t.expectEqual(old != 0 and new == 0, std.mem.findScalar(Id, delta.removed.items, id) != null);
            try t.expectEqual(old != 0 and new != 0 and old != new, std.mem.findScalar(Id, delta.changed.items, id) != null);
        }
        if (previous) |*old| old.deinit();
        previous = update;
        before = after;
    }
}

fn failurePaths(allocator: std.mem.Allocator) !void {
    var probe: Probe = .{};
    var s = try A11y.init(allocator, t.io, .{ .window_title = "Before" });
    defer s.deinit();
    var cb = s.callbacks(null).?;
    defer cb.deinit();
    var initial = try cb.activation();
    defer initial.deinit();
    try cb.action(.{ .target_node = 7, .action = .set_value, .data = .{ .value = "owned string" } });
    try s.setWindowTitle("After");
    try s.startFrame(.{}, 1);
    const view = a.EntityId.fromU64(14);
    try s.recordViewType(view, "Editor");
    var list: a.ListenerList = .empty;
    defer a.deinitListeners(&list, allocator);
    try list.append(allocator, .{ .action = .set_value, .listener = probe.listener() });
    try list.append(allocator, .{ .action = .click, .listener = probe.listener() });
    try s.paintListeners(null, &list);
    try t.expectEqual(2, list.items.len);
    {
        const checkpoint = s.beginTransaction();
        defer s.endTransaction();
        errdefer {
            s.rollback(checkpoint);
            std.debug.assert(s.nodes.currentId() == 0);
            std.debug.assert(!s.nodes.hasNode(7));
            std.debug.assert(!s.node_bounds.contains(7));
            std.debug.assert(s.focus_ids.count() == 0);
            std.debug.assert(s.action_listeners.count() == 0);
            std.debug.assert(list.items.len + probe.drops == 2);
        }
        var node = Node.init(.text_input);
        a.writeInteractiveInfo(&node, .{ .placeholder = "Type", .position_in_set = 0 }, false, true, false, list.items);
        try t.expect(node.position_in_set == null and node.supportsAction(.click) and node.supportsAction(.set_value));
        const builder = (try s.beginElement(7, node, .{}, 1, s.nodeCreator(view, "input", "src.zig:1:2"))).?;
        try s.setFocusable(7, fid);
        try s.setFocus(7);
        try s.paintListeners(7, &list);
        try t.expectEqual(0, list.items.len);
        for (0..12) |i| {
            const run = try Node.textRun("é", .{ .character_lengths = &.{2}, .word_starts = &.{0}, .character_positions = &.{0}, .character_widths = &.{3} });
            try t.expect(try builder.pushChild(builder.syntheticNodeId(i), run));
        }
        builder.parentNode().value = "a change to the parent node";
        try s.endElement(builder);
    }
    var result = (try s.finishFrame(.{})).?;
    defer result.deinit();
    _ = s.drainCallbacks(probe.context());
    try t.expectEqualStrings("owned string", probe.value[0..probe.len]);
    var diff = try result.diff(allocator, initial);
    defer diff.deinit();
    const json = (try s.debugTreeJson(allocator)).?;
    defer allocator.free(json);
    try t.expect(json.len > 0);
    try s.beginFrame(.{});
    try t.expectEqual(2, probe.drops);
    var empty = try s.endFrame(.{});
    defer empty.deinit();
    var removed = try empty.diff(allocator, result);
    defer removed.deinit();
    try t.expectEqual(13, removed.removed.items.len);
}

test "a11y every allocation failure unwinds a complete adapter, transaction, synthetic tree, debug and diff lifecycle" {
    try t.checkAllAllocationFailures(gpa, failurePaths, .{});
}

test "a11y invalid node and invalid title never publish partial state" {
    var s = try A11y.init(gpa, t.io, .{ .window_title = "Kept" });
    defer s.deinit();
    try t.expectError(error.InvalidUtf8, s.setWindowTitle("\xff"));
    try s.beginFrame(.{});
    try t.expectError(error.InvalidUtf8, s.pushNode(7, .{ .role = .button, .label = "\xf8" }, .{}));
    try t.expectError(error.InvalidTextRun, s.pushNode(7, .init(.text_run), .{}));
    try t.expect(!s.nodes.hasNode(7) and !s.node_bounds.contains(7));
    try t.expect(try s.pushNode(7, Node.text("valid"), .{}));
    s.nodes.currentNodeMut().?.label = "\xff";
    try t.expectError(error.InvalidUtf8, s.nodes.pop());
    s.nodes.currentNodeMut().?.label = "repaired";
    try s.nodes.pop();
    var result = try s.endFrame(.{});
    defer result.deinit();
    try t.expectEqualStrings("Kept", result.get(0).?.label.?);
    try t.expectEqualStrings("repaired", result.get(7).?.label.?);
    try t.expectEqualSlices(Id, &.{7}, result.get(0).?.children);
}

test "a11y recursive action detaches listeners, tolerates map growth and frame replacement" {
    const Reentrant = struct {
        state: *A11y,
        probe: *Probe,
        invocations: usize = 0,
        err: ?anyerror = null,

        fn call(ptr: ?*anyopaque, _: ?*const a.ActionData, _: *anyopaque, _: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.run() catch |err| {
                self.err = err;
            };
        }

        fn run(self: *@This()) !void {
            self.invocations += 1;
            const s = self.state;
            if (self.invocations == 1) {
                try t.expect(s.handleA11yAction(.{ .target_node = 7, .action = .click }, self.probe.context()));
                const mark = s.beginTransaction();
                defer s.endTransaction();
                try s.addActionListener(7, .click, self.probe.listener());
                s.rollback(mark);
                for (10..60) |id| try s.addActionListener(id, .click, self.probe.listener());
                try s.addActionListener(7, .click, self.probe.listener());
            } else {
                try s.beginFrame(.{});
                try s.addActionListener(7, .increment, self.probe.listener());
            }
        }
    };
    var probe: Probe = .{};
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    var recursive: Reentrant = .{ .state = &s, .probe = &probe };
    try s.beginFrame(.{});
    try t.expect(try s.pushNode(7, .init(.button), box(0, 0, 9, 7)));
    try s.nodes.pop();
    try s.addActionListener(7, .click, .{ .context = &recursive, .call = Reentrant.call });
    const request: a.ActionRequest = .{ .target_node = 7, .action = .click };
    const outer = s.beginTransaction();
    try t.expect(s.handleA11yAction(request, probe.context()));
    if (recursive.err) |err| return err;
    try t.expectEqual(1, recursive.invocations);
    try t.expectEqual(1, probe.clicks);
    try t.expectEqual(2, probe.drops);
    s.rollback(outer);
    s.endTransaction();
    try t.expectEqual(52, probe.drops);
    try t.expectEqual(1, s.action_listeners.count());
    try t.expect(s.handleA11yAction(request, probe.context()));
    if (recursive.err) |err| return err;
    try t.expectEqual(2, recursive.invocations);
    try t.expectEqual(52, probe.drops);
    try t.expect(!s.handleA11yAction(request, probe.context()));
    try t.expect(s.handleA11yAction(.{ .target_node = 7, .action = .increment }, probe.context()));
    try t.expectEqual(1, probe.calls);
}

test "a11y concurrent producers deliver every owned request exactly once" {
    const Sender = struct {
        fn run(handle: a.A11yCallbacks, failed: *std.atomic.Value(bool)) void {
            var cb = handle;
            defer cb.deinit();
            for (0..100) |_| {
                cb.action(.{ .target_node = 1, .action = .set_value, .data = .{ .value = "queued" } }) catch {
                    failed.store(true, .release);
                    return;
                };
            }
        }
    };
    var probe: Probe = .{};
    var s = try A11y.init(gpa, t.io, .{});
    defer s.deinit();
    try s.beginFrame(.{});
    try s.addActionListener(1, .set_value, probe.listener());
    var failed: std.atomic.Value(bool) = .init(false);
    {
        var threads: [2]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads) |*thread| {
            var cb = s.callbacks(null).?;
            errdefer cb.deinit();
            thread.* = try .spawn(.{}, Sender.run, .{ cb, &failed });
            started += 1;
        }
        _ = s.drainCallbacks(probe.context());
    }
    _ = s.drainCallbacks(probe.context());
    try t.expect(!failed.load(.acquire));
    try t.expectEqual(200, probe.calls);
    try t.expectEqualStrings("queued", probe.value[0..probe.len]);
}

test "a11y postorder membership, provenance and retained tree lifetime across builder reuse" {
    var old: a.TreeUpdate = undefined;
    {
        var builder = a.A11yNodeBuilder.init(gpa);
        defer builder.deinit();
        try builder.beginFrame("One", .{});
        try t.expect(try builder.push(1, .init(.list)));
        try builder.recordNodeInfo(1, .{ .creator = .{ .element_id = "container" } });
        const subtree = a.A11ySubtreeBuilder.init(1, &builder).withCreator(.{ .view = "Creator" });
        try t.expect(try subtree.pushChild(7, Node.text("retained")));
        try builder.recordNodeInfo(7, .{ .synthetic = true, .creator = .{ .view = "Latest" } });
        if (debug_enabled) {
            try t.expectError(error.DuplicateNodeId, subtree.pushChild(7, Node.text("duplicate")));
            try t.expectError(error.UnknownNode, builder.recordNodeInfo(88, .{}));
            try builder.pop();
        } // Optimized builds recover from a missing pop.
        old = try builder.finalize();
        try t.expect(builder.hasNode(1) and builder.hasNode(7));
        try t.expectError(error.NoFrame, builder.pushLeaf(12, .init(.label)));
        try builder.beginFrame("Two", .{});
        try t.expect(!builder.hasNode(1) and !builder.hasNode(7));
        try t.expect(try builder.pushLeaf(7, Node.text("reused")));
        var next = try builder.finalize();
        defer next.deinit();
        try t.expectEqualStrings("reused", next.get(7).?.value.?);
    }
    defer old.deinit();
    try t.expectEqualStrings("retained", old.get(7).?.value.?);
    try t.expectEqualSlices(Id, &.{7}, old.get(1).?.children);
    if (debug_enabled) {
        try t.expectEqualStrings("Latest", old.nodes[0].info.?.creator.view.?);
        try t.expectEqualStrings("container", old.nodes[1].info.?.creator.element_id.?);
    }
}

test "a11y stable path vectors, typed key boundaries and text call sites" {
    // 64-bit rustc-hash 2.1.4 reference byte vectors with ElementId's tag
    // and str terminator folded in before the final rotation.
    const short = a.PathHash.empty.extend(.{ .name = "uwu" });
    try t.expectEqual(18403304170930400808, short.accesskitNodeId());
    try t.expectEqual(12360314064093273548, short.extend(.{ .integer = 42 }).value);
    try t.expectEqual(13032756267696824044, a.PathHash.empty.extend(.{ .integer = 0 }).value);
    try t.expectEqual(15204943827182298622, a.PathHash.empty.extend(.{ .name = "These are some bytes for testing rustc_hash." }).value);
    const site = a.ElementId.textLocation("src/a.zig", 27, 4).integer;
    try t.expectEqual(std.hash.Fnv1a_64.hash("src/a.zig/27:4"), site);
    try t.expect(site != a.ElementId.textLocation("src/a.zig", 27, 5).integer);
    try t.expect(a.syntheticNodeId(3, .{ "ab", "c" }) != a.syntheticNodeId(3, .{ "a", "bc" }));
    try t.expect(a.syntheticNodeId(3, @as(u32, 1)) != a.syntheticNodeId(3, @as(u64, 1)));
    const bytes: []const u8 = "text";
    try t.expectEqual(a.syntheticNodeId(3, "text"), a.syntheticNodeId(3, bytes));
    const group = a.ElementId{ .integer = 1 };
    const variants = [_]a.ElementId{
        .{ .view = a.EntityId.fromU64(8) }, .{ .integer = 8 },                                                 .{ .name = "8" },
        .{ .uuid = @splat(8) },             .{ .focus_handle = fid },                                          .{ .named_integer = .{ .name = "item", .integer = 8 } },
        .{ .path = "item/8" },              .{ .code_location = .{ .file = "item", .line = 8, .column = 1 } }, .{ .named_child = .{ .parent = &group, .name = "8" } },
        .{ .opaque_id = @splat(8) },
    };
    var hashes: [variants.len]Id = undefined;
    for (variants, 0..) |id, i| {
        hashes[i] = a.PathHash.empty.extend(id).value;
        try t.expect(hashes[i] != 0 and std.mem.findScalar(Id, hashes[0..i], hashes[i]) == null);
    }
}
