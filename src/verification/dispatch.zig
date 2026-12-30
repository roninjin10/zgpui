//! Compare dispatch retirement and reentrant listener cleanup with
//! eight independent root slots and a plain stack of reusable indices.
const std = @import("std");
const d = @import("../key_dispatch.zig");
const KeyEvent = @import("../interactive.zig").KeyEvent;
const Registry = @import("../action.zig").ActionRegistry;
const Keymap = @import("../keymap.zig").Keymap;
const Id = d.DispatchNodeId;
pub const trace_limit = 128;
const count = 8;
const Op = enum(u3) { add, clear, retire, allocate, recursive, replace, recycle, deliver };

const Hook = struct {
    tree: *d.DispatchTree,
    id: Id,
    pending: ?Op = null,
    drops: usize = 0,
    calls: usize = 0,
    failure: ?anyerror = null,

    fn add(self: *Hook) !void {
        try self.tree.onKeyEvent(.{ .context = self, .call = call, .release = release });
    }

    fn call(ptr: ?*anyopaque, _: KeyEvent, _: d.DispatchPhase, _: *d.Propagation) void {
        const self: *Hook = @ptrCast(@alignCast(ptr.?));
        self.calls += 1;
    }

    fn release(ptr: ?*anyopaque) void {
        const self: *Hook = @ptrCast(@alignCast(ptr.?));
        self.drops += 1;
        const op = self.pending orelse return;
        self.pending = null;
        self.reenter(op) catch |err| {
            self.failure = err;
        };
    }

    fn reenter(self: *Hook, op: Op) !void {
        switch (op) {
            .recursive => self.tree.freeNodes(&.{self.id}),
            .replace => try self.add(),
            .recycle => {
                if (try self.tree.pushNode() != self.id) return error.WrongRecycledSlot;
                try self.add();
            },
            else => unreachable,
        }
    }
};

const Slot = struct {
    live: bool = true,
    generation: usize = 0,
    registrations: usize = 0,
    drops: usize = 0,
    calls: usize = 0,
};

const Model = struct {
    slots: [count]Slot = @splat(.{}),
    free: [count]usize = undefined,
    len: usize = 0,

    fn check(self: *const Model, tree: *const d.DispatchTree, hooks: *const [count]Hook) !void {
        if (tree.nodes.items.len != count) return error.UnexpectedDispatchGrowth;
        var cursor = tree.free_head;
        var i = self.len;
        while (i != 0) {
            i -= 1;
            const id = cursor orelse return error.MissingFreeSlot;
            if (id.index() != self.free[i]) return error.WrongFreeOrder;
            cursor = tree.nodes.items[id.index()].next_free;
        }
        if (cursor != null) return error.ExtraFreeSlot;
        for (&self.slots, hooks, tree.nodes.items) |slot, hook, *item| {
            if (hook.failure) |err| return err;
            if (slot.live == item.free or slot.generation != item.generation) return error.WrongGeneration;
            if (slot.live and item.next_free != null) return error.LiveFreeLink;
            if (slot.registrations != item.key_listeners.len()) return error.WrongRegistrationCount;
            if (hook.pending != null or hook.drops != slot.drops) return error.WrongDropCount;
            if (hook.calls != slot.calls) return error.WrongDeliveryCount;
        }
    }
};

pub const Snapshot = struct {
    free_code: usize,
    generation: [2]usize,
};

pub fn replay(input: []const u8) !void {
    _ = try run(input);
}

pub fn run(input: []const u8) !Snapshot {
    if (input.len > trace_limit) return error.TraceTooLong;
    errdefer std.debug.print("replay with zig build verify-run -- dispatch-replay {x}\n", .{input});
    var storage: [64 * 1024]u8 = undefined;
    var buffer = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = buffer.allocator();
    var registry = try Registry.init(allocator);
    defer registry.deinit();
    var map = Keymap.init(allocator);
    defer map.deinit();
    var tree = d.DispatchTree.init(allocator, &map, &registry);
    defer tree.deinit();
    var hooks: [count]Hook = undefined;
    var model: Model = .{};
    for (&hooks, 0..) |*hook, i| {
        const id = try tree.pushNode();
        if (id.index() != i) return error.WrongInitialSlot;
        hook.* = .{ .tree = &tree, .id = id };
        tree.popNode();
    }
    for (input) |byte| {
        tree.deactivate();
        const op: Op = @fromBackingInt(@as(u3, @truncate(byte)));
        const i = (byte >> 3) % count;
        const slot = &model.slots[i];
        const hook = &hooks[i];
        const id = hook.id;
        if (op == .allocate) {
            if (model.len != 0) {
                model.len -= 1;
                const index = model.free[model.len];
                if ((try tree.pushNode()).index() != index) return error.WrongRecycledSlot;
                model.slots[index].live = true;
                model.slots[index].generation += 1;
            }
        } else if (!slot.live) {
            tree.freeNodes(&.{id});
        } else {
            try tree.setActiveNode(id);
            switch (op) {
                .allocate => unreachable,
                .add => {
                    try hook.add();
                    slot.registrations += 1;
                },
                .deliver => {
                    _ = try tree.dispatchKeyEvent(id, .{ .modifiers_changed = &.{} });
                    slot.calls += 2 * slot.registrations;
                },
                .clear, .retire, .recursive, .replace, .recycle => {
                    if (op == .recursive or op == .replace or op == .recycle) {
                        try hook.add();
                        slot.registrations += 1;
                        hook.pending = op;
                    }
                    slot.drops += slot.registrations;
                    slot.registrations = 0;
                    if (op == .clear or op == .replace) {
                        tree.clearPaintState(&.{id});
                    } else {
                        tree.freeNodes(&.{id});
                        if (op == .recycle) {
                            slot.generation += 1;
                        } else {
                            slot.live = false;
                            model.free[model.len] = i;
                            model.len += 1;
                        }
                    }
                    if (op == .replace or op == .recycle) slot.registrations = 1;
                },
            }
        }
        try model.check(&tree, &hooks);
    }
    // The Lean comparison exercises slots 0 and 1. Encode the actual
    // list in head-first order and take generations from the live tree.
    // The preceding model check has already ruled out cycles.
    var code: usize = 0;
    var place: usize = 1;
    var cursor = tree.free_head;
    while (cursor) |id| {
        code += (id.index() + 1) * place;
        place *= count + 1;
        cursor = tree.nodes.items[id.index()].next_free;
    }
    const snapshot = Snapshot{
        .free_code = code,
        .generation = .{ tree.nodes.items[0].generation, tree.nodes.items[1].generation },
    };
    for (&hooks, &model.slots) |*hook, slot| {
        tree.freeNodes(&.{hook.id});
        if (hook.drops != slot.drops + slot.registrations) return error.UnreleasedListener;
    }
    return snapshot;
}

fn fuzzDispatch(_: void, smith: *std.testing.Smith) !void {
    var bytes: [trace_limit]u8 = undefined;
    const len = smith.slice(&bytes);
    try replay(bytes[0..len]);
}

test "dispatch replay compares recursive release, replacements and generation reuse" {
    try replay("\x00\x00\x07\x05\x07\x06\x07\x04\x0a\x03\x03\x01");
    for ([_]u8{ 0, 1, 2, 3, 4, 5, 6, 7 }) |op| try replay(&@as([trace_limit]u8, @splat(op)));
    try replay("");
    try std.testing.expectError(error.TraceTooLong, replay(&@as([trace_limit + 1]u8, @splat(0))));
}

test "verification dispatch fuzz with nested release and recycled listener slots" {
    try std.testing.fuzz({}, fuzzDispatch, .{ .corpus = &.{
        "\xff\xff\xff\xff\x00\x07\x04\x03\x00\x01",
        "\xff\xff\xff\xff\x05\x06\x07\x02\x03\x06",
        "\xff\xff\xff\xff\x00\x08\x10\x02\x0c\x03\x03\x15\x17",
    } });
}
