//! Shared ownership handoff for synchronous platform input callbacks.
//! A frame can withdraw or replace a handler while the old editor is still
//! executing. Each callback keeps its own handler alive until it returns.
pub fn HandlerSlot(comptime Handler: type) type {
    return struct {
        const Self = @This();
        value: ?Handler = null,
        generation: u64 = 0,

        /// A take of an empty slot still withdraws an outstanding borrow.
        pub fn take(self: *Self) ?Handler {
            self.generation +%= 1;
            defer self.value = null;
            return self.value;
        }
        pub fn replace(self: *Self, value: Handler) void {
            var old = self.take();
            self.value = value;
            if (old) |*box| box.deinit();
        }
        pub fn deinit(self: *Self) void {
            var old = self.take();
            if (old) |*box| box.deinit();
        }
        /// A nested query may find no available handler. Unlike take(), it
        /// does not cancel the outer borrow. The slot must outlive the call.
        pub fn borrow(self: *Self) ?Borrow {
            const value = self.value orelse return null;
            self.value = null;
            return .{ .slot = self, .value = value, .generation = self.generation };
        }
        pub const Borrow = struct {
            slot: *Self,
            value: Handler,
            generation: u64,
            pub fn current(self: *const Borrow) bool {
                return self.slot.generation == self.generation;
            }
            pub fn finish(self: *Borrow, active: bool) void {
                if (active and self.current()) self.slot.value = self.value else self.value.deinit();
            }
            pub fn deinit(self: *Borrow) void {
                self.finish(true);
            }
        };
    };
}
