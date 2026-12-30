//! Shared wasm memory can grow from any worker. Allocation classes share
//! free slots across threads, including memory returned by the window.
//! No browser API or user callback runs in a critical section.
const std = @import("std");
const builtin = @import("builtin");
const A = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const page = std.wasm.page_size;
pub const enabled = builtin.cpu.arch == .wasm32 and !builtin.single_threaded;
pub const allocator = if (enabled) A{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } } else std.heap.wasm_allocator;
const Bin = struct {
    lock: std.atomic.Mutex = .unlocked,
    next: usize = 0,
    first: usize = 0,
    fn enter(self: *Bin) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }
};
var bins: [32]Bin = @splat(.{});

fn slot(n: usize, alignment: Alignment) ?usize {
    if (alignment.toByteUnits() > page) return null;
    return std.math.ceilPowerOfTwo(usize, @max(n, @sizeOf(usize), alignment.toByteUnits())) catch null;
}
fn alloc(_: *anyopaque, n: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const size = slot(n, alignment) orelse return null;
    const bin = &bins[std.math.log2(size)];
    bin.enter();
    defer bin.lock.unlock();
    if (bin.first != 0) {
        const head: *usize = @ptrFromInt(bin.first);
        bin.first = head.*;
        return @ptrCast(head);
    }
    if (bin.next % page == 0) {
        const index = @wasmMemoryGrow(0, @max(1, size / page));
        if (index < 0) return null;
        bin.next = @as(usize, @intCast(index)) * page;
    }
    const start = bin.next;
    bin.next += size;
    return @ptrFromInt(start);
}
fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, n: usize, _: usize) bool {
    return slot(memory.len, alignment) == slot(n, alignment);
}
fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, n, ra)) memory.ptr else null;
}
fn free(_: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    const bin = &bins[std.math.log2(slot(memory.len, alignment).?)];
    const head: *usize = @ptrCast(@alignCast(memory.ptr));
    bin.enter();
    defer bin.lock.unlock();
    head.* = bin.first;
    bin.first = @intFromPtr(head);
}
