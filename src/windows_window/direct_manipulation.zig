//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/window/
//! direct_manipulation.rs, zed-industries/gpui 8033604e. The two COM interfaces
//! share identity and an owning reference. Only paint dispatches GPUI events.
const std = @import("std");
const w = @import("win32.zig");
const keyboard = @import("keyboard.zig");
const e = @import("../interactive.zig");
const p = @import("../platform.zig");
const k = @import("../keystroke.zig");
const px = @import("../geometry.zig").px;
const Allocator = std.mem.Allocator;
const H = w.Handle;
const cc = w.cc;
const Guid = w.Guid;
const guid = Guid.parse;
const manager_class = guid("{54e211b6-3650-4f75-8334-fa359598e1c5}");
const manager_id = guid("{fbf5d3b4-70c7-4163-9322-5a6f660d6fbc}");
const update_id = guid("{b0ae62fd-be34-46e7-9caa-d361facbb9cc}");
const viewport_id = guid("{28b85a3d-60a0-48bd-9ba1-5ce8d9ea3a6d}");
const events_id = guid("{952121da-d69f-45f9-b0f9-f23944321a6d}");
const interaction_id = guid("{e43f45b8-42b4-403e-b1f2-273b8f510830}");
const method = w.method;
const Kind = enum { none, scroll, pinch };
const Queue = std.ArrayList(e.PlatformInput);
const Sample = struct { position: p.Point = .{}, modifiers: k.Modifiers = .{} };
fn near(a: f32, b: f32) bool {
    return @abs(a - b) < 0.00001 * @max(@abs(a), @abs(b), 0.00001);
}
const Gesture = struct {
    kind: Kind = .none,
    scale: f32 = 1,
    x: f32 = 0,
    y: f32 = 0,
    fn end(self: *Gesture, queue: *Queue, s: Sample) void {
        switch (self.kind) {
            .none => {},
            .scroll => queue.appendAssumeCapacity(.{ .scroll = .{ .position = s.position, .delta = .{ .pixels = .{} }, .modifiers = s.modifiers, .touch_phase = .ended } }),
            .pinch => queue.appendAssumeCapacity(.{ .pinch = .{ .position = s.position, .modifiers = s.modifiers, .phase = .ended } }),
        }
        self.kind = .none;
    }
    fn content(self: *Gesture, a: Allocator, queue: *Queue, s: Sample, scale: f32, x: f32, y: f32) !void {
        if (scale <= 0 or !std.math.isFinite(scale) or !std.math.isFinite(x) or !std.math.isFinite(y)) return;
        if (near(scale, self.scale) and near(x, self.x) and near(y, self.y)) return;
        // Reserve a whole transition before mutating the sequence.
        try queue.ensureUnusedCapacity(a, 3);
        const started = self.kind == .none;
        if (!near(scale, 1)) {
            if (self.kind != .pinch) {
                self.end(queue, s);
                self.kind = .pinch;
                queue.appendAssumeCapacity(.{ .pinch = .{ .position = s.position, .modifiers = s.modifiers, .phase = .started } });
            }
        } else if (started) self.kind = .scroll;
        switch (self.kind) {
            .none => unreachable,
            .scroll => queue.appendAssumeCapacity(.{ .scroll = .{ .position = s.position, .delta = .{ .pixels = .init(px(x - self.x), px(y - self.y)) }, .modifiers = s.modifiers, .touch_phase = if (started) .started else .moved } }),
            .pinch => queue.appendAssumeCapacity(.{ .pinch = .{ .position = s.position, .modifiers = s.modifiers, .phase = .moved, .delta = scale / self.scale - 1 } }),
        }
        self.scale = scale;
        self.x = x;
        self.y = y;
    }
    fn status(self: *Gesture, a: Allocator, queue: *Queue, s: Sample, current: u32, previous: u32) !bool {
        if (current == previous) return false;
        if ((current == 3 and previous == 4) or current == 5) {
            try queue.ensureUnusedCapacity(a, 1);
            self.end(queue, s);
        }
        if (current != 5) return false;
        const reset = self.scale != 1 or self.x != 0 or self.y != 0;
        self.* = .{};
        return reset;
    }
};
const Interface = extern struct {
    table: *const anyopaque,
    parent: *Handler,
    fn query(self: *Interface, id: *const Guid, out: *?H) callconv(cc) i32 {
        out.* = if (w.is(id, w.unknown) or w.is(id, events_id)) &self.parent.events else if (w.is(id, interaction_id)) &self.parent.interactions else null;
        if (out.* == null) return w.no_interface;
        _ = add(self);
        return 0;
    }
    fn add(self: *Interface) callconv(cc) u32 {
        return self.parent.refs.fetchAdd(1, .monotonic) + 1;
    }
    fn drop(self: *Interface) callconv(cc) u32 {
        const parent = self.parent;
        const n = parent.refs.fetchSub(1, .acq_rel) - 1;
        if (n == 0) {
            parent.pending.deinit(parent.allocator);
            parent.allocator.destroy(parent);
        }
        return n;
    }
    fn statusChanged(self: *Interface, viewport: ?H, current: u32, previous: u32) callconv(cc) i32 {
        const parent = self.parent;
        if (parent.hwnd == null or current == previous) return 0;
        parent.repaint();
        const reset = parent.gesture.status(parent.allocator, &parent.pending, parent.sample(), current, previous) catch return w.out_of_memory;
        if (reset) if (viewport) |v| {
            _ = method(fn (H, f32, f32, f32, f32, i32) callconv(cc) i32, v, 13)(v, 0, 0, 1000, 1000, 0);
        };
        return 0;
    }
    fn viewportUpdated(_: *Interface, _: ?H) callconv(cc) i32 {
        return 0;
    }
    fn contentUpdated(self: *Interface, _: ?H, content: ?H) callconv(cc) i32 {
        const parent = self.parent;
        if (parent.hwnd == null) return 0;
        const obj = content orelse return w.pointer_error;
        var m: [6]f32 = undefined;
        const hr = method(fn (H, *[6]f32, u32) callconv(cc) i32, obj, 9)(obj, &m, 6);
        if (hr < 0) return hr;
        parent.gesture.content(parent.allocator, &parent.pending, parent.sample(), m[0], m[4] / parent.dpi_scale, m[5] / parent.dpi_scale) catch return w.out_of_memory;
        return 0;
    }
    fn interaction(self: *Interface, _: ?H, kind: u32) callconv(cc) i32 {
        self.parent.interacting = switch (kind) {
            0 => true,
            100 => false,
            else => return 0,
        };
        self.parent.repaint();
        return 0;
    }
    const main_table = [_]*const anyopaque{ &query, &add, &drop, &statusChanged, &viewportUpdated, &contentUpdated };
    const interaction_table = [_]*const anyopaque{ &query, &add, &drop, &interaction };
};
const Handler = struct {
    allocator: Allocator,
    events: Interface,
    interactions: Interface,
    refs: std.atomic.Value(u32) = .init(1),
    hwnd: ?H,
    dpi_scale: f32,
    interacting: bool = false,
    gesture: Gesture = .{},
    pending: Queue = .empty,
    fn sample(self: *Handler) Sample {
        return .{ .position = w.Point.cursor(self.hwnd.?).logical(self.dpi_scale), .modifiers = keyboard.currentModifiers() };
    }
    fn repaint(self: *Handler) void {
        if (self.hwnd) |h| _ = w.InvalidateRect(h, null, 0);
    }
};
pub const DirectManipulation = struct {
    manager: H,
    updates: H,
    viewport: H,
    handler: *Handler,
    cookie: u32,
    const IntMethod = fn (H, u32) callconv(cc) i32;
    const Empty = fn (H) callconv(cc) i32;
    const HandleMethod = fn (H, ?H) callconv(cc) i32;
    pub fn init(a: Allocator, hwnd: H, scale: f32) !DirectManipulation {
        const m = try w.com(manager_class, manager_id);
        errdefer w.release(m);
        var out: ?H = null;
        try w.check(method(fn (H, *const Guid, *?H) callconv(cc) i32, m, 7)(m, &update_id, &out));
        const u = out orelse return error.MissingUpdateManager;
        errdefer w.release(u);
        out = null;
        try w.check(method(fn (H, ?H, H, *const Guid, *?H) callconv(cc) i32, m, 8)(m, null, hwnd, &viewport_id, &out));
        const v = out orelse return error.MissingViewport;
        errdefer {
            _ = method(Empty, v, 30)(v);
            w.release(v);
        }
        try w.check(method(IntMethod, v, 22)(v, 0x337));
        try w.check(method(IntMethod, v, 19)(v, 0x12));
        const rect: w.Rect = .{ .right = 1000, .bottom = 1000 };
        try w.check(method(fn (H, *const w.Rect) callconv(cc) i32, v, 12)(v, &rect));
        try w.check(method(HandleMethod, m, 3)(m, hwnd));
        errdefer _ = method(HandleMethod, m, 4)(m, hwnd);
        try w.check(method(Empty, v, 3)(v));
        const handler = try a.create(Handler);
        handler.* = .{ .allocator = a, .hwnd = hwnd, .dpi_scale = scale, .events = .{ .table = &Interface.main_table, .parent = handler }, .interactions = .{ .table = &Interface.interaction_table, .parent = handler } };
        errdefer {
            handler.hwnd = null;
            _ = Interface.drop(&handler.events);
        }
        var cookie: u32 = 0;
        try w.check(method(fn (H, H, *Interface, *u32) callconv(cc) i32, v, 25)(v, hwnd, &handler.events, &cookie));
        errdefer _ = method(IntMethod, v, 26)(v, cookie);
        try w.check(method(HandleMethod, u, 5)(u, null));
        return .{ .manager = m, .updates = u, .viewport = v, .handler = handler, .cookie = cookie };
    }
    pub fn deinit(self: *DirectManipulation) void {
        const v = self.viewport;
        const hwnd = self.handler.hwnd;
        self.handler.hwnd = null;
        _ = method(IntMethod, v, 26)(v, self.cookie);
        _ = method(Empty, v, 29)(v);
        _ = method(Empty, v, 30)(v);
        _ = method(HandleMethod, self.manager, 4)(self.manager, hwnd);
        w.release(v);
        w.release(self.updates);
        w.release(self.manager);
        _ = Interface.drop(&self.handler.events);
        self.* = undefined;
    }
    pub fn setScaleFactor(self: *DirectManipulation, s: f32) void {
        self.handler.dpi_scale = s;
    }
    pub fn pointerHitTest(self: *DirectManipulation, wp: usize) void {
        const id: u32 = @intCast(wp & 65535);
        var kind: u32 = 0;
        if (w.GetPointerType(id, &kind) != 0 and kind == 5) _ = method(IntMethod, self.viewport, 5)(self.viewport, id);
    }
    pub fn update(self: *DirectManipulation) !void {
        try w.check(method(HandleMethod, self.updates, 5)(self.updates, null));
    }
    pub fn needsUpdates(self: *DirectManipulation) bool {
        var status: u32 = 0;
        return self.handler.interacting or (method(fn (H, *u32) callconv(cc) i32, self.viewport, 8)(self.viewport, &status) >= 0 and (status == 3 or status == 4));
    }
    pub fn drain(self: *DirectManipulation) Queue {
        const queued = self.handler.pending;
        self.handler.pending = .empty;
        return queued;
    }
};
test "pan can turn into pinch, inertia interrupts and transform reset cannot loop" {
    const a = std.testing.allocator;
    var queue: Queue = .empty;
    defer queue.deinit(a);
    var state: Gesture = .{};
    try state.content(a, &queue, .{}, 1, 10, 20);
    try state.content(a, &queue, .{}, 1, 10, 20);
    try state.content(a, &queue, .{}, 1, 15, 18);
    try state.content(a, &queue, .{}, 2, 25, 30);
    try state.content(a, &queue, .{}, 1, 0, 0);
    try std.testing.expectEqual(6, queue.items.len);
    try std.testing.expectEqual(e.TouchPhase.started, queue.items[0].scroll.touch_phase);
    try std.testing.expectEqual(-2, queue.items[1].scroll.delta.pixels.y.value);
    try std.testing.expectEqual(e.TouchPhase.ended, queue.items[2].scroll.touch_phase);
    try std.testing.expectEqual(e.TouchPhase.started, queue.items[3].pinch.phase);
    try std.testing.expectEqual(1, queue.items[4].pinch.delta);
    try std.testing.expectEqual(-0.5, queue.items[5].pinch.delta);
    try std.testing.expect(!try state.status(a, &queue, .{}, 3, 4));
    try std.testing.expectEqual(e.TouchPhase.ended, queue.items[6].pinch.phase);
    try state.content(a, &queue, .{}, 1, 1, 2);
    try std.testing.expect(try state.status(a, &queue, .{}, 5, 3));
    try std.testing.expect(!try state.status(a, &queue, .{}, 5, 3));
}

test "allocation failure preserves the last gesture transform" {
    var queue: Queue = .empty;
    var state: Gesture = .{};
    try std.testing.expectError(error.OutOfMemory, state.content(std.testing.failing_allocator, &queue, .{}, 2, 0, 2));
    try std.testing.expectEqual(Gesture{}, state);
    try std.testing.expectEqual(0, queue.items.len);
}
test "randomized transforms keep gesture phases balanced" {
    var rng = std.Random.DefaultPrng.init(0xd13ec7);
    const random = rng.random();
    var queue: Queue = .empty;
    defer queue.deinit(std.testing.allocator);
    var state: Gesture = .{};
    for (0..1500) |_| {
        if (random.uintLessThan(u8, 7) == 0) {
            _ = try state.status(std.testing.allocator, &queue, .{}, 5, 3);
        } else {
            const scale: f32 = if (random.boolean()) 1 else 0.25 + random.float(f32) * 3;
            try state.content(std.testing.allocator, &queue, .{}, scale, random.float(f32) * 100, random.float(f32) * 100);
        }
    }
    _ = try state.status(std.testing.allocator, &queue, .{}, 5, 3);
    var kind: Kind = .none;
    for (queue.items) |event| {
        const next: Kind = if (event == .pinch) .pinch else .scroll;
        const phase = if (event == .pinch) event.pinch.phase else event.scroll.touch_phase;
        if (phase == .started) {
            try std.testing.expectEqual(Kind.none, kind);
            kind = next;
        } else {
            try std.testing.expectEqual(next, kind);
            if (phase == .ended) kind = .none;
        }
    }
    try std.testing.expectEqual(Kind.none, kind);
}
