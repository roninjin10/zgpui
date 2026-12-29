//! Shared callback storage for the Apache-2.0 Zig rewrite of
//! crates/gpui/src/assets/{image_source,image_loader}.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Borrow a stable implementation or move a value into an atomic owner.
/// A borrowed implementation must outlive all retained callbacks.
pub const Capture = struct {
    ptr: *const anyopaque,
    owner: ?*Owner = null,

    const Owner = struct {
        refs: std.atomic.Value(usize) = .init(1),
        allocator: Allocator,
        destroy: *const fn (*Owner) void,
    };

    pub fn initOwned(a: Allocator, value: anytype) !Capture {
        const T = @TypeOf(value);
        const Box = struct {
            owner: Owner,
            value: T,
            fn destroy(owner: *Owner) void {
                const box: *@This() = @alignCast(@fieldParentPtr("owner", owner));
                if (comptime std.meta.hasFn(T, "deinit")) box.value.deinit();
                owner.allocator.destroy(box);
            }
        };
        const box = try a.create(Box);
        box.* = .{ .owner = .{ .allocator = a, .destroy = Box.destroy }, .value = value };
        return .{ .ptr = &box.value, .owner = &box.owner };
    }
    pub fn get(self: Capture, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.ptr));
    }
    pub fn clone(self: Capture) Capture {
        if (self.owner) |owner| {
            if (owner.refs.fetchAdd(1, .monotonic) >= std.math.maxInt(isize)) @panic("too many image callback handles");
        }
        return self;
    }
    pub fn deinit(self: *Capture) void {
        if (self.owner) |owner| {
            if (owner.refs.fetchSub(1, .acq_rel) == 1) owner.destroy(owner);
        }
        self.* = undefined;
    }
};
