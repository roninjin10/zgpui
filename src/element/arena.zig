//! Single-threaded frame storage. End draw scopes in reverse order, even
//! when layout or painting fails. Different Apps may nest their draws.
const std = @import("std");
const Allocator = std.mem.Allocator;
const invoke = @import("../entity.zig").invoke;
const common = @import("common.zig");
const ArenaBox = @import("../arena.zig").ArenaBox;
pub const ElementArena = @import("../arena.zig").Arena;

threadlocal var current: ?*ElementArena = null;
threadlocal var fallback: ?ElementArena = null;

pub fn drawInProgress() bool {
    return current != null;
}

pub fn activeAllocator() ?Allocator {
    return if (current) |arena| arena.allocator else null;
}

pub fn elementArena() !*ElementArena {
    if (current) |arena| return arena;
    if (fallback == null) fallback = try .init(std.heap.page_allocator, 1024 * 1024);
    return &fallback.?;
}

/// Zig has no thread-local destructors. Call before exiting any thread which
/// boxed elements outside a draw. Existing erased boxes become invalid.
pub fn deinitThreadElementArena() void {
    if (fallback) |*arena| {
        if (arena.scope_depth != 0) @panic("thread element arena is in use");
        arena.deinit();
        fallback = null;
    }
}

pub fn withElementArena(callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{@as(*ElementArena, undefined)}))) {
    return invoke(callback, .{try elementArena()});
}

pub const ElementArenaScope = struct {
    entered: *ElementArena,
    previous: ?*ElementArena,
    depth: usize,

    pub fn enter(arena: *ElementArena) ElementArenaScope {
        arena.beginScope();
        const previous = current;
        current = arena;
        return .{ .entered = arena, .previous = previous, .depth = arena.scope_depth };
    }

    pub fn deinit(self: *ElementArenaScope) void {
        if (current != self.entered or self.entered.scope_depth != self.depth)
            @panic("unbalanced GPUI draw scopes");
        current = self.previous;
        self.entered.endScope();
        self.entered.clear();
        self.* = undefined;
    }
};

// Keep the allocation metadata with the original heap payload. A
// projection only needs the owner and a pointer to the selected field.
// A draw can reserve the same two words for its arena validity and data.
const HeapOwner = struct {
    allocator: Allocator,
    destroy: *const fn (*HeapOwner) void,
};

fn HeapValue(comptime T: type) type {
    return struct {
        owner: HeapOwner,
        value: T,

        fn destroy(owner: *HeapOwner) void {
            const self: *@This() = @alignCast(@fieldParentPtr("owner", owner));
            const a = owner.allocator;
            common.drop(a, &self.value);
            a.destroy(self);
        }
    };
}

/// Move-only storage for out-of-line element data. The arena owns values
/// created in a draw that fit in one chunk. Otherwise the box owns the value.
pub fn ElementBox(comptime T: type) type {
    return union(enum) {
        const Self = @This();
        arena: ArenaBox(T),
        heap: struct {
            owner: *HeapOwner,
            ptr: *T,
        },

        /// Takes ownership on success. heap_allocator is only used on fallback.
        pub fn init(heap_allocator: Allocator, value: T) !Self {
            return initWith(heap_allocator, value, struct {
                fn take(v: T) T {
                    return v;
                }
            }.take);
        }

        /// initialize(context) runs exactly once after reservation. An arena
        /// initializer must not recursively allocate in the same arena.
        pub fn initWith(heap_allocator: Allocator, context: anytype, comptime initialize: anytype) !Self {
            if (current) |arena| {
                if (arena.fitsInChunk(T)) return .{ .arena = try arena.allocWith(T, context, initialize) };
            }
            const storage = try heap_allocator.create(HeapValue(T));
            errdefer heap_allocator.destroy(storage);
            storage.owner = .{ .allocator = heap_allocator, .destroy = HeapValue(T).destroy };
            storage.value = try common.unwrap(initialize(context));
            return .{ .heap = .{ .owner = &storage.owner, .ptr = &storage.value } };
        }

        /// Initialize directly into the arena or heap destination slot.
        pub fn initInPlace(heap_allocator: Allocator, context: anytype, comptime initialize: anytype) !Self {
            if (current) |arena| {
                if (arena.fitsInChunk(T)) return .{ .arena = try arena.allocInPlace(T, context, initialize) };
            }
            const storage = try heap_allocator.create(HeapValue(T));
            errdefer heap_allocator.destroy(storage);
            storage.owner = .{ .allocator = heap_allocator, .destroy = HeapValue(T).destroy };
            const result = initialize(&storage.value, context);
            if (@typeInfo(@TypeOf(result)) == .error_union) try result;
            return .{ .heap = .{ .owner = &storage.owner, .ptr = &storage.value } };
        }

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .arena => |*box| box.deinit(),
                .heap => |box| box.owner.destroy(box.owner),
            }
            self.* = undefined;
        }

        /// Consumes the box while preserving the destructor of the original
        /// allocation. project must return a pointer into the same value.
        pub fn map(self: *Self, comptime U: type, project: *const fn (*T) *U) ElementBox(U) {
            const result: ElementBox(U) = switch (self.*) {
                .arena => |*box| .{ .arena = box.map(U, project) },
                .heap => |box| .{ .heap = .{
                    .owner = box.owner,
                    .ptr = project(box.ptr),
                } },
            };
            self.* = undefined;
            return result;
        }

        pub fn isValid(self: *const Self) bool {
            return switch (self.*) {
                .arena => |*box| box.isValid(),
                .heap => true,
            };
        }

        pub fn tryGet(self: *const Self) !*const T {
            return switch (self.*) {
                .arena => |*box| try box.tryGet(),
                .heap => |box| box.ptr,
            };
        }

        pub fn tryGetMut(self: *Self) !*T {
            return switch (self.*) {
                .arena => |*box| try box.tryGetMut(),
                .heap => |box| box.ptr,
            };
        }

        pub fn get(self: *const Self) *const T {
            return self.tryGet() catch @panic("expired GPUI element box");
        }

        pub fn getMut(self: *Self) *T {
            return self.tryGetMut() catch @panic("expired GPUI element box");
        }
    };
}

test "element arena scopes restore nested apps, invalidate escapes, preserve heap fallbacks" {
    const t = std.testing;
    const Resource = struct {
        count: *usize,
        pub fn deinit(self: *@This()) void {
            self.count.* += 1;
        }
    };
    var count: usize = 0;
    var heap = try ElementBox(Resource).init(t.allocator, .{ .count = &count });
    try t.expect(heap == .heap);
    heap.deinit();
    var a = try ElementArena.init(t.allocator, 128);
    defer a.deinit();
    var b = try ElementArena.init(t.allocator, 64);
    defer b.deinit();
    try t.expect(!drawInProgress());
    var first = ElementArenaScope.enter(&a);
    var item = try ElementBox(Resource).init(t.allocator, .{ .count = &count });
    defer item.deinit();
    try t.expect(item == .arena);
    {
        var same = ElementArenaScope.enter(&a);
        defer same.deinit();
        var nested = ElementArenaScope.enter(&b);
        defer nested.deinit();
        try t.expect(try elementArena() == &b);
        var large = try ElementBox([80]u8).init(t.allocator, @splat(0));
        defer large.deinit();
        try t.expect(large == .heap);
        large.getMut()[0] = 4;
        try t.expectEqual(4, large.get()[0]);
    }
    try t.expect(try elementArena() == &a and drawInProgress());
    try t.expectEqual(1, item.get().count.*);
    first.deinit();
    try t.expectEqual(2, count);
    try t.expectError(error.InvalidArenaBox, item.tryGetMut());
    try t.expect(!drawInProgress());
    defer deinitThreadElementArena();
    const helper = struct {
        fn size(arena: *ElementArena) usize {
            return arena.capacity();
        }
    };
    try t.expectEqual(1024 * 1024, try withElementArena(helper.size));
}

test "element projected boxes keep the original allocation and destructor on both storage paths" {
    const t = std.testing;
    const Value = struct {
        label: []const u8 = "original",
        drops: *usize,
        data: u32 = 42,
        fn project(self: *@This()) *u32 {
            return &self.data;
        }
        fn fail(_: void) !@This() {
            return error.InitializeFailed;
        }
        pub fn deinit(self: *@This()) void {
            std.debug.assert(self.data == 43);
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var arena = try ElementArena.init(t.allocator, 128);
    defer arena.deinit();
    for ([_]bool{ false, true }) |drawing| {
        var scope = if (drawing) ElementArenaScope.enter(&arena) else null;
        defer if (scope) |*s| s.deinit();
        try t.expectError(error.InitializeFailed, ElementBox(Value).initWith(t.allocator, {}, Value.fail));
        var boxed = try ElementBox(Value).init(t.allocator, .{ .drops = &drops });
        var projected = boxed.map(u32, Value.project);
        defer projected.deinit();
        projected.getMut().* += 1;
        try t.expectEqual(43, projected.get().*);
        try t.expectEqual(drawing, projected == .arena);
    }
    try t.expectEqual(2, drops);
}

test "heap element views preserve alignment and ownership through repeated projection" {
    const t = std.testing;
    const Object = struct {
        bytes: [64]u8 align(64),
        drops: *usize,

        fn toBytes(self: *@This()) *[64]u8 {
            return &self.bytes;
        }

        fn erase(data: *[64]u8) *anyopaque {
            return &data[25];
        }

        pub fn deinit(self: *@This(), _: Allocator) void {
            std.debug.assert(self.bytes[25] == 3);
            self.drops.* += 1;
        }

        fn exercise(allocator: Allocator) !void {
            var count: usize = 0;
            var owned = try ElementBox(@This()).init(allocator, .{ .bytes = @splat(0), .drops = &count });
            try t.expectEqual(0, @intFromPtr(owned.get()) % 64);
            var bytes = owned.map([64]u8, toBytes);
            var erased = bytes.map(anyopaque, erase);
            const byte: *u8 = @ptrCast(erased.getMut());
            byte.* = 3;
            erased.deinit();
            try t.expectEqual(1, count);
            var empty = try ElementBox(void).init(allocator, {});
            empty.deinit();
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Object.exercise, .{});
}

test "initInPlace constructs arena and heap boxes directly and rolls back initializer errors" {
    const t = std.testing;
    const Item = struct {
        id: u64,
        padding: [40]u8 = undefined,
        drops: *usize,

        fn initOk(dst: *@This(), ctx: anytype) void {
            dst.id = ctx.id;
            dst.drops = ctx.drops;
        }
        fn initFail(_: *@This(), _: void) error{InitFailed}!void {
            return error.InitFailed;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += @intCast(self.id);
        }

        fn exerciseOom(allocator: Allocator) !void {
            var drops: usize = 0;
            var heap = try ElementBox(@This()).initInPlace(allocator, .{ .id = 3, .drops = &drops }, initOk);
            try t.expect(heap == .heap);
            heap.deinit();
            try t.expectEqual(3, drops);
        }
    };
    var drops: usize = 0;
    var small = try ElementArena.init(t.allocator, 32);
    defer small.deinit();
    var large = try ElementArena.init(t.allocator, 256);
    defer large.deinit();

    // Outside draw scope: heap path + error rollback.
    try t.expectError(error.InitFailed, ElementBox(Item).initInPlace(t.allocator, {}, Item.initFail));
    {
        var heap = try ElementBox(Item).initInPlace(t.allocator, .{ .id = 11, .drops = &drops }, Item.initOk);
        try t.expect(heap == .heap);
        try t.expectEqual(11, heap.get().id);
        heap.deinit();
    }
    try t.expectEqual(11, drops);

    // Inside arena scope that fits Item: arena path + error rollback.
    {
        var scope = ElementArenaScope.enter(&large);
        defer scope.deinit();
        try t.expectError(error.InitFailed, ElementBox(Item).initInPlace(t.allocator, {}, Item.initFail));
        var in_arena = try ElementBox(Item).initInPlace(t.allocator, .{ .id = 17, .drops = &drops }, Item.initOk);
        defer in_arena.deinit();
        try t.expect(in_arena == .arena);
        try t.expectEqual(17, in_arena.get().id);
    }
    try t.expectEqual(28, drops);

    // Inside arena scope too small for Item: falls back to heap cleanly.
    {
        var scope = ElementArenaScope.enter(&small);
        defer scope.deinit();
        var fallback_box = try ElementBox(Item).initInPlace(t.allocator, .{ .id = 5, .drops = &drops }, Item.initOk);
        try t.expect(fallback_box == .heap);
        fallback_box.deinit();
    }
    try t.expectEqual(33, drops);
    try t.checkAllAllocationFailures(t.allocator, Item.exerciseOom, .{});
}
