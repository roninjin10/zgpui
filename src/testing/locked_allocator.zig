const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;

// checkAllAllocationFailures' bookkeeping is single-threaded. Serialize
// access while both queue consumers and the owner may release allocations.
pub const LockedAllocator = struct {
    inner: Allocator,
    mutex: Io.Mutex = .init,

    pub fn allocator(self: *LockedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = free,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
        } };
    }
    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(t.io);
        defer self.mutex.unlock(t.io);
        return self.inner.rawAlloc(len, alignment, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(t.io);
        defer self.mutex.unlock(t.io);
        self.inner.rawFree(memory, alignment, ret);
    }
};
