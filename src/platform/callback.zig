//! Main-thread native callback ownership. All registrations take a callback
//! by value and release it when replaced, discarded or shut down. The arguments
//! to invoke are borrowed during the call.
const std = @import("std");
const binding = @import("binding.zig");
const Allocator = std.mem.Allocator;

pub fn Callback(comptime Signature: type) type {
    return struct {
        const Self = @This();
        pub const Args = std.meta.ArgsTuple(Signature);
        pub const Result = binding.Result(Signature);

        context: ?*anyopaque = null,
        call: *const fn (?*anyopaque, Args) Result,
        release: ?*const fn (?*anyopaque) void = null,

        /// Bind a borrowed pointer and a typed function taking that pointer
        /// followed by the ordinary parameters of Signature.
        pub fn init(ptr: anytype, comptime function: anytype) Self {
            const P = @TypeOf(ptr);
            const Adapter = struct {
                fn run(raw: ?*anyopaque, args: Args) Result {
                    const value: P = @ptrCast(@alignCast(raw.?));
                    return @call(.auto, function, .{value} ++ args);
                }
            };
            return .{ .context = @ptrCast(@constCast(ptr)), .call = Adapter.run };
        }

        /// Own a capture on success and call its deinit() or deinit(allocator)
        /// on release. The function takes a mutable pointer to the capture.
        pub fn initOwned(a: Allocator, capture: anytype, comptime function: anytype) !Self {
            const Box = struct {
                allocator: Allocator,
                value: @TypeOf(capture),
                fn run(raw: ?*anyopaque, args: Args) Result {
                    const box: *@This() = @ptrCast(@alignCast(raw.?));
                    return @call(.auto, function, .{&box.value} ++ args);
                }
                fn destroy(raw: ?*anyopaque) void {
                    const box: *@This() = @ptrCast(@alignCast(raw.?));
                    const allocator = box.allocator;
                    binding.drop(allocator, &box.value);
                    allocator.destroy(box);
                }
            };
            const box = try a.create(Box);
            box.* = .{ .allocator = a, .value = capture };
            return .{ .context = box, .call = Box.run, .release = Box.destroy };
        }

        pub fn invoke(self: Self, args: Args) Result {
            return self.call(self.context, args);
        }

        pub fn deinit(self: *Self) void {
            const release = self.release orelse return;
            self.release = null;
            release(self.context);
        }

        pub fn invokeOnce(self: Self, args: Args) Result {
            var owned = self;
            defer owned.deinit();
            return owned.invoke(args);
        }
    };
}

/// A callback can replace itself or close its window while invoked. The
/// stack-local restore flag lets the owner invalidate its address before
/// destruction without requiring a heap allocation or pinning the owner.
/// A nested invocation sees an empty slot unless a replacement was installed.
pub fn Slot(comptime C: type) type {
    return struct {
        const Self = @This();
        value: ?C = null,
        pending_restore: ?*bool = null,

        pub fn take(self: *Self) ?C {
            if (self.pending_restore) |pending| pending.* = false;
            self.pending_restore = null;
            defer self.value = null;
            return self.value;
        }

        pub fn replace(self: *Self, callback: C) void {
            var previous = self.take();
            self.value = callback;
            if (previous) |*old| old.deinit();
        }

        pub fn deinit(self: *Self) void {
            if (self.take()) |value| {
                var owned = value;
                owned.deinit();
            }
        }

        pub fn invoke(self: *Self, args: C.Args) ?C.Result {
            var current = self.value orelse return null;
            self.value = null;
            var restore = true;
            self.pending_restore = &restore;
            defer {
                if (restore) {
                    self.pending_restore = null;
                    self.value = current;
                } else current.deinit();
            }
            return current.invoke(args);
        }

        pub fn invokeOnce(self: *Self, args: C.Args) ?C.Result {
            const current = self.take() orelse return null;
            return current.invokeOnce(args);
        }
    };
}
