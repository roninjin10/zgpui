//! Zig rewrite of crates/gpui/src/arena.rs from zed-industries/gpui
//! (8033604e6b36262fd4548998ff5d0091d824ff37), under Apache-2.0.
//!
//! Single-threaded storage for a draw or event flush. The arena owns values,
//! while each ArenaBox owns a reference to the frame's validity flag. Call
//! deinit on both, in either order. Only borrow raw pointers within the frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.gpui_arena);
const testing = std.testing;

const Validity = struct {
    allocator: Allocator,
    refs: usize = 1,
    valid: bool = true,

    fn release(self: *Validity) void {
        self.refs -= 1;
        if (self.refs == 0) self.allocator.destroy(self);
    }
};

/// A move-only, checked view. Even a box that outlives the arena can be
/// inspected for validity and released safely. Do not bit-copy an owning box.
pub fn ArenaBox(comptime T: type) type {
    return struct {
        const Self = @This();

        ptr: *T,
        validity: ?*Validity,

        /// Releases the view. Only the arena destroys the underlying value.
        pub fn deinit(self: *Self) void {
            const flag = self.validity orelse return;
            self.validity = null;
            flag.release();
        }

        pub fn isValid(self: *const Self) bool {
            const flag = self.validity orelse return false;
            return flag.valid;
        }

        pub fn tryGet(self: *const Self) error{InvalidArenaBox}!*const T {
            if (!self.isValid()) return error.InvalidArenaBox;
            return self.ptr;
        }

        pub fn tryGetMut(self: *Self) error{InvalidArenaBox}!*T {
            if (!self.isValid()) return error.InvalidArenaBox;
            return self.ptr;
        }

        /// Panics on use after clear, deinit, or a consuming map.
        pub fn get(self: *const Self) *const T {
            return self.tryGet() catch @panic("attempted to dereference an ArenaRef after its Arena was cleared");
        }

        pub fn getMut(self: *Self) *T {
            return self.tryGetMut() catch @panic("attempted to dereference an ArenaRef after its Arena was cleared");
        }

        /// Projects the view onto a subobject or erased pointer. The projection
        /// must stay live for the same frame. The original destructor is retained.
        pub fn map(self: *Self, comptime U: type, project: *const fn (*T) *U) ArenaBox(U) {
            const ptr = project(self.getMut());
            const validity = self.validity;
            self.validity = null;
            return .{ .ptr = ptr, .validity = validity };
        }
    };
}

const Chunk = struct {
    bytes: []u8,
    offset: usize = 0,

    /// Calculate padding modulo alignment. Check both spans against remaining
    /// capacity before forming any pointer beyond the current position.
    fn position(self: Chunk, comptime T: type) ?usize {
        const address = @intFromPtr(self.bytes.ptr) + self.offset;
        const padding = (0 -% address) & (@alignOf(T) - 1);
        const available = self.bytes.len - self.offset;
        if (padding > available or @sizeOf(T) > available - padding) return null;
        return self.offset + padding;
    }
};

const Element = struct {
    ptr: *anyopaque,
    drop: *const fn (*anyopaque, Allocator) anyerror!void,

    fn init(comptime T: type, ptr: *T) Element {
        const Drop = struct {
            fn run(raw: *anyopaque, allocator: Allocator) anyerror!void {
                const value: *T = @ptrCast(@alignCast(raw));
                const result = if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
                    value.deinit(allocator)
                else
                    value.deinit();
                if (@typeInfo(@TypeOf(result)) == .error_union) try result;
            }
        };
        return .{ .ptr = ptr, .drop = Drop.run };
    }
};

/// Fixed-size, reusable chunks. Scope operations must be balanced. As in
/// GPUI, the outermost caller explicitly clears after ending its scope.
pub const Arena = struct {
    allocator: Allocator,
    chunk_size: usize,
    chunks: std.ArrayList(Chunk) = .empty,
    elements: std.ArrayList(Element) = .empty,
    current: usize = 0,
    scope_depth: usize = 0,
    validity: ?*Validity = null,
    phase: enum { idle, initializing, clearing, destroying, destroyed } = .idle,

    pub const AllocError = Allocator.Error || error{ ChunkTooSmall, ArenaBusy };

    pub fn init(allocator: Allocator, chunk_size: usize) !Arena {
        if (chunk_size == 0 or chunk_size > std.math.maxInt(isize)) return error.InvalidChunkSize;
        var arena: Arena = .{ .allocator = allocator, .chunk_size = chunk_size };
        try arena.addChunk();
        return arena;
    }

    /// Force destruction even during a scope. Destroy boxes independently.
    pub fn deinit(self: *Arena) void {
        self.deinitChecked() catch |err| std.debug.panic("arena deinit failed: {t}", .{err});
    }

    /// Releases all memory even when an element's deinit returns an error.
    /// A destructor can request teardown during clear. The outer call frees
    /// storage after the last destructor, so later elements stay accessible.
    pub fn deinitChecked(self: *Arena) anyerror!void {
        switch (self.phase) {
            .destroyed, .destroying => return,
            .initializing => return error.ArenaBusy,
            .clearing => self.phase = .destroying,
            .idle => {
                self.phase = .destroying;
                try self.forceClear();
            },
        }
    }

    fn releaseStorage(self: *Arena) void {
        if (self.validity) |flag| flag.release();
        self.validity = null;
        for (self.chunks.items) |chunk| self.allocator.free(chunk.bytes);
        self.chunks.deinit(self.allocator);
        self.elements.deinit(self.allocator);
        self.phase = .destroyed;
    }

    pub fn capacity(self: *const Arena) usize {
        return self.chunks.items.len * self.chunk_size;
    }

    /// Conservative because the allocator only guarantees byte alignment.
    pub fn fitsInChunk(self: *const Arena, comptime T: type) bool {
        return @sizeOf(T) <= self.chunk_size and @alignOf(T) - 1 <= self.chunk_size - @sizeOf(T);
    }

    pub fn beginScope(self: *Arena) void {
        if (self.phase != .idle) @panic("cannot begin a scope while the arena is unavailable");
        self.scope_depth = std.math.add(usize, self.scope_depth, 1) catch @panic("arena scope depth overflow");
    }

    pub fn tryEndScope(self: *Arena) error{UnbalancedScope}!void {
        if (self.scope_depth == 0) return error.UnbalancedScope;
        self.scope_depth -= 1;
    }

    pub fn endScope(self: *Arena) void {
        self.tryEndScope() catch @panic("Arena.endScope called without a matching beginScope");
    }

    /// Nested draws and recursive clear calls leave the current frame intact.
    pub fn clear(self: *Arena) void {
        self.clearChecked() catch |err| std.debug.panic("arena clear failed: {t}", .{err});
    }

    /// Like clear, but returns the first fallible destructor error after all
    /// destructors have run. The arena is ready for reuse even on error.
    pub fn clearChecked(self: *Arena) anyerror!void {
        if (self.scope_depth != 0) {
            log.debug("deferring arena clear with {d} enclosing scopes", .{self.scope_depth});
            return;
        }
        if (self.phase == .clearing or self.phase == .destroying) return;
        if (self.phase != .idle) return error.ArenaBusy;
        self.phase = .clearing;
        try self.forceClear();
    }

    fn forceClear(self: *Arena) anyerror!void {
        defer {
            if (self.phase == .destroying) self.releaseStorage() else self.phase = .idle;
        }
        if (self.validity) |flag| {
            // Reuse a flag only when there are no boxes from this frame.
            if (flag.refs != 1) {
                flag.valid = false;
                self.validity = null;
                flag.release();
            }
        }
        for (self.chunks.items[0 .. self.current + 1]) |*chunk| chunk.offset = 0;
        self.current = 0;

        // No allocations can overwrite the reset storage during destruction.
        const elements = self.elements.items;
        defer self.elements.clearRetainingCapacity();
        var first_error: ?anyerror = null;
        for (elements) |element| {
            element.drop(element.ptr, self.allocator) catch |err| {
                if (first_error == null) first_error = err;
            };
        }
        if (first_error) |err| return err;
    }

    fn addChunk(self: *Arena) Allocator.Error!void {
        const bytes = try self.allocator.alloc(u8, self.chunk_size);
        errdefer self.allocator.free(bytes);
        try self.chunks.append(self.allocator, .{ .bytes = bytes });
        if (self.chunks.items.len > 1)
            log.debug("increased element arena capacity to {d} KiB", .{self.capacity() / 1024});
    }

    /// Transfers ownership only on success. A value's public deinit() or
    /// deinit(allocator) runs at clear, in allocation order.
    pub fn alloc(self: *Arena, value: anytype) AllocError!ArenaBox(@TypeOf(value)) {
        const T = @TypeOf(value);
        return self.allocWith(T, value, struct {
            fn move(item: T) T {
                return item;
            }
        }.move);
    }

    /// Calls initialize(context) once after reserving space. It may return T
    /// or an error union containing T. A failed initializer consumes no space.
    /// Like GPUI's element initializer, it must not reenter the same arena.
    pub fn allocWith(self: *Arena, comptime T: type, context: anytype, comptime initialize: anytype) !ArenaBox(T) {
        const Result = @TypeOf(initialize(context));
        const fallible = Result != T and @typeInfo(Result) == .error_union;
        const SlotReturn = if (fallible) blk: {
            const Err = @typeInfo(Result).error_union.error_set;
            break :blk Err!void;
        } else void;
        return self.allocInPlace(T, context, struct {
            fn initSlot(ptr: *T, ctx: @TypeOf(context)) SlotReturn {
                ptr.* = if (fallible) try initialize(ctx) else initialize(ctx);
            }
        }.initSlot);
    }

    /// Reserve space in the arena and call initialize(ptr, context) in place,
    /// avoiding copying large element values through a stack temporary.
    pub fn allocInPlace(self: *Arena, comptime T: type, context: anytype, comptime initialize: anytype) !ArenaBox(T) {
        if (self.phase != .idle) return error.ArenaBusy;
        if (@sizeOf(T) > self.chunk_size) return error.ChunkTooSmall;
        self.phase = .initializing;
        defer self.phase = .idle;
        if (self.validity == null) {
            const flag = try self.allocator.create(Validity);
            flag.* = .{ .allocator = self.allocator };
            self.validity = flag;
        }
        const flag = self.validity.?;
        if (std.meta.hasFn(T, "deinit")) try self.elements.ensureUnusedCapacity(self.allocator, 1);

        var index = self.current;
        const pos = self.chunks.items[index].position(T) orelse spill: {
            index += 1;
            if (index == self.chunks.items.len) try self.addChunk();
            break :spill self.chunks.items[index].position(T) orelse return error.ChunkTooSmall;
        };
        const chunk = &self.chunks.items[index];
        const ptr: *T = @ptrCast(@alignCast(chunk.bytes.ptr + pos));
        const result = initialize(ptr, context);
        if (@typeInfo(@TypeOf(result)) == .error_union) try result;
        chunk.offset = pos + @sizeOf(T);
        self.current = index;
        if (std.meta.hasFn(T, "deinit")) self.elements.appendAssumeCapacity(Element.init(T, ptr));
        flag.refs = std.math.add(usize, flag.refs, 1) catch @panic("arena reference count overflow");
        return .{ .ptr = ptr, .validity = flag };
    }
};

const Counter = struct {
    drops: *usize,

    pub fn deinit(self: *Counter) void {
        self.drops.* += 1;
    }
};

test "mixed sizes, alignment, reset, and destructor ownership" {
    var arena = try Arena.init(testing.allocator, 256);
    defer arena.deinit();
    var drops: usize = 0;
    for (0..2) |frame| {
        inline for (.{ u8, u16, u32, u64, u64 }, 1..) |T, i| {
            const expected: T = @intCast(i + 4 * frame);
            var box = try arena.alloc(expected);
            defer box.deinit();
            try testing.expectEqual(expected, box.get().*);
            try testing.expectEqual(0, @intFromPtr(box.get()) % @alignOf(T));
        }
        var counter = try arena.alloc(Counter{ .drops = &drops });
        counter.deinit();
        try testing.expectEqual(frame, drops);
        arena.clear();
        try testing.expectEqual(frame + 1, drops);
    }
}

test "grow at chunk boundaries and reuse every chunk" {
    var arena = try Arena.init(testing.allocator, 8);
    defer arena.deinit();
    for (0..3) |i| {
        var a = try arena.alloc(@as([8]u8, @splat(1)));
        defer a.deinit();
        var b = try arena.alloc(@as([8]u8, @splat(2)));
        defer b.deinit();
        if (i == 0) try testing.expectEqual(16, arena.capacity());
        var c = try arena.alloc(@as([4]u8, @splat(3)));
        defer c.deinit();
        var d = try arena.alloc(@as([4]u8, @splat(4)));
        defer d.deinit();
        try testing.expectEqual(24, arena.capacity());
        try testing.expectEqual(1, a.get()[7]);
        try testing.expectEqual(2, b.get()[7]);
        try testing.expectEqual(3, c.get()[3]);
        try testing.expectEqual(4, d.get()[3]);
        arena.clear();
    }
}

test "invalid sizes, conservative fits, zero-sized values and over-aligned spills" {
    try testing.expectError(error.InvalidChunkSize, Arena.init(testing.allocator, 0));
    try testing.expectError(error.InvalidChunkSize, Arena.init(testing.allocator, std.math.maxInt(usize)));
    const Aligned = struct { x: u8 align(64) };
    var arena = try Arena.init(testing.allocator, 127);
    defer arena.deinit();
    try testing.expect(arena.fitsInChunk(Aligned));
    try testing.expect(!arena.fitsInChunk([2]Aligned));
    try testing.expectError(error.ChunkTooSmall, arena.alloc(@as([128]u8, @splat(0))));
    var bytes = try arena.alloc(@as([127]u8, @splat(7)));
    defer bytes.deinit();
    var empty = try arena.alloc(@as(void, {}));
    defer empty.deinit();
    try testing.expect(empty.isValid());
    try testing.expectEqual(127, arena.capacity());
    var aligned = try arena.alloc(Aligned{ .x = 9 });
    defer aligned.deinit();
    try testing.expectEqual(254, arena.capacity());
    try testing.expectEqual(0, @intFromPtr(aligned.get()) % 64);
    try testing.expectEqual(9, aligned.get().x);
    try testing.expectEqual(7, bytes.get()[126]);
}

test "map consumes a view and keeps the concrete destructor and validity" {
    const Pair = struct {
        x: u32,
        drops: *usize,
        fn field(self: *@This()) *u32 {
            return &self.x;
        }
        pub fn deinit(self: *@This(), _: Allocator) void {
            self.drops.* += self.x;
        }
    };
    var drops: usize = 0;
    var arena = try Arena.init(testing.allocator, 64);
    defer arena.deinit();
    var pair = try arena.alloc(Pair{ .x = 1, .drops = &drops });
    defer pair.deinit();
    var field = pair.map(u32, Pair.field);
    defer field.deinit();
    try testing.expect(!pair.isValid());
    field.getMut().* = 5;
    var erased = field.map(anyopaque, struct {
        fn erase(x: *u32) *anyopaque {
            return x;
        }
    }.erase);
    defer erased.deinit();
    try testing.expect(erased.isValid());
    arena.clear();
    try testing.expectEqual(5, drops);
    try testing.expectError(error.InvalidArenaBox, erased.tryGet());
}

test "clear is immediate outside scopes and boxes cannot revive after reuse or arena deinit" {
    var arena = try Arena.init(testing.allocator, 16);
    defer arena.deinit();
    var old = try arena.alloc(@as(u64, 1));
    defer old.deinit();
    const address = @intFromPtr(old.get());
    arena.clear();
    try testing.expectError(error.InvalidArenaBox, old.tryGet());
    var fresh = try arena.alloc(@as(u64, 2));
    defer fresh.deinit();
    try testing.expectEqual(address, @intFromPtr(fresh.get()));
    try testing.expectError(error.InvalidArenaBox, old.tryGetMut());
    try testing.expectEqual(2, fresh.get().*);
    arena.beginScope();
    arena.deinit();
    try testing.expectError(error.InvalidArenaBox, fresh.tryGet());
}

test "nested draw clear is deferred until the outer caller clears" {
    var arena = try Arena.init(testing.allocator, 16);
    defer arena.deinit();
    var drops: usize = 0;
    arena.beginScope();
    var outer = try arena.alloc(@as(u64, 42));
    defer outer.deinit();
    var first = try arena.alloc(Counter{ .drops = &drops });
    defer first.deinit();
    arena.beginScope();
    var inner = try arena.alloc(@as(u64, 7));
    defer inner.deinit();
    var second = try arena.alloc(Counter{ .drops = &drops });
    defer second.deinit();
    arena.endScope();
    arena.clear();
    try testing.expectEqual(42, outer.get().*);
    try testing.expectEqual(7, inner.get().*);
    try testing.expectEqual(0, drops);
    arena.endScope();
    try testing.expect(outer.isValid());
    try testing.expectError(error.UnbalancedScope, arena.tryEndScope());
    arena.clear();
    try testing.expectEqual(2, drops);
    try testing.expect(!outer.isValid() and !inner.isValid());
}

test "destructor error leaves chunks reusable and remaining destructors still run" {
    const Fail = struct {
        pub fn deinit(_: *@This()) error{DropFailed}!void {
            return error.DropFailed;
        }
    };
    var arena = try Arena.init(testing.allocator, 16);
    defer arena.deinit();
    var drops: usize = 0;
    var bytes = try arena.alloc(@as([8]u8, @splat(0)));
    defer bytes.deinit();
    var failed = try arena.alloc(Fail{});
    defer failed.deinit();
    var last = try arena.alloc(Counter{ .drops = &drops });
    defer last.deinit();
    try testing.expectError(error.DropFailed, arena.clearChecked());
    try testing.expectEqual(1, drops);
    try testing.expect(!bytes.isValid());
    var fresh = try arena.alloc(@as([16]u8, @splat(1)));
    defer fresh.deinit();
    try testing.expectEqual(16, arena.capacity());
    var again = try arena.alloc(Fail{});
    defer again.deinit();
    try testing.expectError(error.DropFailed, arena.deinitChecked());
    try testing.expect(!again.isValid());
}

test "destructors run in order after invalidation and cannot overwrite live data" {
    const Guard = struct {
        arena: *Arena,
        previous: *ArenaBox(u8),
        sequence: *usize,
        index: usize,

        pub fn deinit(self: *@This()) !void {
            try testing.expect(!self.previous.isValid());
            self.arena.clear();
            try testing.expectError(error.ArenaBusy, self.arena.alloc(@as(u8, 99)));
            try testing.expectEqual(self.index, self.sequence.*);
            self.sequence.* += 1;
        }
    };
    var arena = try Arena.init(testing.allocator, 64);
    defer arena.deinit();
    var previous = try arena.alloc(@as(u8, 1));
    defer previous.deinit();
    var sequence: usize = 0;
    for (0..10) |i| {
        var guard = try arena.alloc(Guard{ .arena = &arena, .previous = &previous, .index = i, .sequence = &sequence });
        guard.deinit();
    }
    try arena.clearChecked();
    try testing.expectEqual(10, sequence);
}

test "failed initializer does not commit chunk space" {
    var arena = try Arena.init(testing.allocator, 8);
    defer arena.deinit();
    const Init = struct {
        fn run(success: bool) ![8]u8 {
            if (!success) return error.InitFailed;
            return @splat(7);
        }
    };
    try testing.expectError(error.InitFailed, arena.allocWith([8]u8, false, Init.run));
    var full = try arena.allocWith([8]u8, true, Init.run);
    defer full.deinit();
    try testing.expectEqual(7, full.get()[7]);
    try testing.expectEqual(8, arena.capacity());
}

fn checkArenaOom(allocator: Allocator) !void {
    var arena = try Arena.init(allocator, 16);
    var drops: usize = 0;
    var inserted: usize = 0;
    defer {
        arena.deinit();
        std.debug.assert(drops == inserted);
    }
    for (0..32) |_| {
        var box = try arena.alloc(Counter{ .drops = &drops });
        inserted += 1;
        box.deinit();
    }
}

test "allocation failures preserve ownership of uncommitted values" {
    try testing.checkAllAllocationFailures(testing.allocator, checkArenaOom, .{});
}

test "randomized aligned values survive spills across frames" {
    var prng = std.Random.DefaultPrng.init(741);
    const random = prng.random();
    var arena = try Arena.init(testing.allocator, 39);
    defer arena.deinit();
    for (0..32) |_| {
        var boxes: [64]ArenaBox(u64) = undefined;
        var values: [64]u64 = undefined;
        var count: usize = 0;
        defer for (boxes[0..count]) |*box| box.deinit();
        for (&boxes, &values) |*box, *value| {
            for (0..random.uintLessThan(u8, 8)) |_| {
                var pad = try arena.alloc(@as(u8, 0));
                pad.deinit();
            }
            value.* = random.int(u64);
            box.* = try arena.alloc(value.*);
            count += 1;
        }
        for (&boxes, values) |*box, value| try testing.expectEqual(value, box.get().*);
        arena.clear();
        for (&boxes) |*box| try testing.expect(!box.isValid());
    }
}

test "recursive teardown is deferred until every element has been dropped" {
    const Request = struct {
        arena: *Arena,
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.arena.clear();
        }
    };
    for ([_]bool{ true, false }) |from_clear| {
        var arena = try Arena.init(testing.allocator, 8);
        defer arena.deinit();
        var drops: usize = 0;
        var request = try arena.alloc(Request{ .arena = &arena });
        defer request.deinit();
        var final = try arena.alloc(Counter{ .drops = &drops });
        defer final.deinit();
        if (from_clear) arena.clear() else arena.deinit();
        try testing.expectEqual(1, drops);
        try testing.expect(!final.isValid());
        try testing.expectEqual(.destroyed, arena.phase);
    }
}

test "error unions can be stored as values independently of initializer errors" {
    var arena = try Arena.init(testing.allocator, 32);
    defer arena.deinit();
    const Result = error{Canceled}!u32;
    var box = try arena.alloc(@as(Result, error.Canceled));
    defer box.deinit();
    try testing.expectError(error.Canceled, box.get().*);
}

test "allocInPlace constructs directly, rolls back failures and preserves alignment" {
    const Big = struct {
        tag: u64 align(32),
        scratch: [48]u8 = undefined,
        drops: *usize,

        fn initOk(dst: *@This(), ctx: anytype) void {
            dst.tag = ctx.tag;
            dst.drops = ctx.drops;
        }
        fn initFail(_: *@This(), fail: bool) error{Boom}!void {
            if (fail) return error.Boom;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += @intCast(self.tag);
        }
    };
    var arena = try Arena.init(testing.allocator, 128);
    defer arena.deinit();
    var drops: usize = 0;
    try testing.expectError(error.Boom, arena.allocInPlace(Big, true, Big.initFail));
    try testing.expectEqual(0, arena.chunks.items[0].offset);
    var box = try arena.allocInPlace(Big, .{ .tag = 7, .drops = &drops }, Big.initOk);
    defer box.deinit();
    try testing.expectEqual(0, @intFromPtr(box.get()) % 32);
    try testing.expectEqual(7, box.get().tag);
    try testing.expectEqual(0, drops);
    arena.clear();
    try testing.expectEqual(7, drops);
    try testing.expectError(error.InvalidArenaBox, box.tryGet());
}
