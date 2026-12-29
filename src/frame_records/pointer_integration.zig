//! Integration test for the Apache-2.0 Zig rewrite of window/frame_records.rs
//! (zed-industries/gpui 8033604e6b36) against WindowPointer's callback storage.
//! Run with --dep frames --dep pointer -Mroot=src/frame_records/pointer_integration.zig
//! -Mframes=src/frame_records.zig -Mpointer=<pointer-checkout>/src/window_pointer.zig.
const std = @import("std");
const pointer = @import("pointer");
const frames = @import("frames");
const t = std.testing;
const a = t.allocator;
const Frame = frames.Frame(frames.PointerPayloads(pointer, u32, void));
const Tree = @FieldType(Frame, "dispatch_tree");
const States = std.meta.Child(@FieldType(Frame, "element_states"));
const Index = @FieldType(frames.LayoutRange, "start");
const Layouts = struct {
    pub fn layoutIndex(_: *@This()) Index {
        return .{};
    }
    pub fn reuseLayouts(_: *@This(), _: Index, _: Index) !void {}
    pub fn truncateLayouts(_: *@This(), _: Index) void {}
};

test "pointer integration replays both passes and restores platform registrations on rollback" {
    const Listener = struct {
        const args = @typeInfo(std.meta.Child(@FieldType(pointer.MouseListener, "call"))).@"fn".param_types;
        phases: usize = 0,
        drops: usize = 0,
        fn call(raw: ?*anyopaque, _: args[1].?, phase: args[2].?, _: ?pointer.Hitbox, _: *pointer.WindowPointer) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.phases = 10 * self.phases + @as(usize, if (phase == .capture) 1 else 2);
        }
        fn release(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.drops += 1;
        }
        fn now(_: ?*anyopaque) u64 {
            return 0;
        }
    };
    var listener: Listener = .{};
    var keymap = std.meta.Child(@FieldType(Tree, "keymap")).init(a);
    defer keymap.deinit();
    var actions = try std.meta.Child(@FieldType(Tree, "action_registry")).init(a);
    defer actions.deinit();
    var states = States.init(a);
    defer states.deinit();
    var window = pointer.WindowPointer.init(a, .{}, .{ .now_ns = Listener.now });
    defer window.deinit();
    const live = &window.frame;
    var frame = try Frame.init(a, .init(a, &keymap, &actions), &states);
    defer frame.deinit();
    frame.bindPointer(live);
    var layouts: Layouts = .{};
    var pre: frames.LayoutRange = .{};
    var paint: frames.LayoutRange = .{};
    try frame.beginFrame();
    const child = try frame.beginPrepaint();
    try live.hitboxes.append(a, .{ .id = .{ .value = 42 }, .bounds = .{}, .content_mask = .{} });
    try frame.endPrepaint();
    try frame.preparePaint();
    try frame.beginPaint(child);
    try live.pushListener(a, null, .{ .context = &listener, .call = Listener.call, .release = Listener.release });
    try live.cursors.append(a, .{ .hitbox_id = .{ .value = 42 }, .style = .crosshair });
    try frame.endPaint();
    _ = try frame.finishFrame(true);
    live.clear();
    try t.expectEqual(0, listener.drops);
    try frame.beginFrame();
    const cp = try frame.checkpoint(&layouts);
    try frame.reusePrepaintRecord(child, null);
    try t.expectEqual(1, live.hitboxes.items.len);
    try frame.rollbackCheckpoint(cp, &layouts);
    try t.expectEqual(0, live.hitboxes.items.len);
    _ = try frame.checkpoint(&layouts);
    try frame.reusePrepaintRecord(child, null);
    frame.commitCheckpoint();
    try t.expectEqual(42, live.hitboxes.items[0].id.value);
    try t.expectEqual(0, live.cursors.items.len);
    try frame.preparePaint();
    try frame.reusePaintRecord(child, &pre, &paint, &layouts);
    try t.expectEqual(1, live.mark().listeners);
    try t.expectEqual(.crosshair, live.cursors.items[0].style);
    _ = try frame.finishFrame(true);
    try window.dispatchMouseMove(.{});
    try t.expectEqual(12, listener.phases);
    live.clear();
    try frame.beginFrame();
    try frame.preparePaint();
    _ = try frame.finishFrame(true);
    try t.expectEqual(1, listener.drops);
}
