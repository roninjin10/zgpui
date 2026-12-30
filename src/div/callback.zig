//! Typed closures for retained input callbacks. A pointer argument borrows
//! its target. A value is moved and its destructor runs on last release.
const std = @import("std");
const Allocator = std.mem.Allocator;
const invoke = @import("../entity.zig").invoke;
const common = @import("../element/common.zig");
const storage = @import("../element/arena.zig");

pub fn Callback(comptime Args: type, comptime R: type) type {
    return struct {
        const Self = @This();
        const Header = struct {
            allocator: Allocator,
            refs: usize = 1,
            call: *const fn (*Header, Args) anyerror!R,
            destroy: *const fn (*Header) void,
        };
        header: *Header,

        pub fn init(a: Allocator, listener: anytype) !Self {
            return initMapped(a, listener, invoke);
        }

        // A draw callback is owned only by the element, never by a
        // published event record. It cannot be cloned out of that owner.
        pub const Local = struct {
            header: *Header,

            pub fn init(a: Allocator, owner: anytype, listener: anytype) !Local {
                const result = try create(a, listener, invoke, owner);
                return .{ .header = result.header };
            }
            pub fn deinit(self: *Local) void {
                var owned = Self{ .header = self.header };
                owned.deinit();
                self.* = undefined;
            }
            pub fn call(self: Local, args: Args) anyerror!R {
                // The ordinary call keeps the old capture alive across a
                // replacement made from inside the callback itself.
                return (Self{ .header = self.header }).call(args);
            }
        };

        /// Consumes listener even on allocation failure. map(listener,args)
        /// handles typed value projection at the point of invocation.
        pub fn initMapped(a: Allocator, listener: anytype, comptime map: anytype) !Self {
            return create(a, listener, map, {});
        }

        fn Capture(comptime T: type, comptime direct: anytype, comptime map: anytype) type {
            const function = @typeInfo(T) == .@"fn";
            return struct {
                header: Header,
                value: if (function) void else T,

                fn call(h: *Header, args: Args) anyerror!R {
                    const self: *@This() = @alignCast(@fieldParentPtr("header", h));
                    const f = switch (@typeInfo(T)) {
                        .@"fn" => direct,
                        .pointer => self.value,
                        else => &self.value,
                    };
                    const result = try common.unwrap(map(f, args));
                    return result;
                }
                fn dropCapture(h: *Header) void {
                    const self: *@This() = @alignCast(@fieldParentPtr("header", h));
                    common.drop(h.allocator, &self.value);
                }
                fn destroy(h: *Header) void {
                    const self: *@This() = @alignCast(@fieldParentPtr("header", h));
                    const allocator = h.allocator;
                    common.drop(allocator, &self.value);
                    allocator.destroy(self);
                }
            };
        }

        // The first retained listener can share a reservation with its
        // binding bundle. The callback may also be cloned independently or
        // be held by an in-flight call when the bundle is destroyed. Drop
        // each object at its own last reference, then free the pair.
        pub fn initBeside(comptime Owner: type, a: Allocator, listener: anytype, comptime map: anytype) !struct {
            owner: *Owner,
            release_owner: *const fn (*Owner) void,
            callback: Self,
        } {
            const T = @TypeOf(listener);
            const function = @typeInfo(T) == .@"fn";
            const Box = Capture(T, if (function) listener else {}, map);
            const Pair = struct {
                owner: Owner,
                capture: Box,
                remaining: u8,

                fn release(self: *@This()) void {
                    self.remaining -= 1;
                    if (self.remaining == 0) self.capture.header.allocator.destroy(self);
                }
                fn releaseOwner(owner: *Owner) void {
                    const self: *@This() = @alignCast(@fieldParentPtr("owner", owner));
                    self.release();
                }
                fn destroy(h: *Header) void {
                    const capture: *Box = @alignCast(@fieldParentPtr("header", h));
                    const self: *@This() = @alignCast(@fieldParentPtr("capture", capture));
                    Box.dropCapture(h);
                    self.release();
                }
            };
            var value = if (function) {} else listener;
            errdefer common.drop(a, &value);
            const pair = try a.create(Pair);
            pair.remaining = 2;
            pair.capture = .{ .header = .{ .allocator = a, .call = Box.call, .destroy = Pair.destroy }, .value = value };
            return .{ .owner = &pair.owner, .release_owner = Pair.releaseOwner, .callback = .{ .header = &pair.capture.header } };
        }

        fn create(a: Allocator, listener: anytype, comptime map: anytype, owner: anytype) !Self {
            const T = @TypeOf(listener);
            const function = @typeInfo(T) == .@"fn";
            const Box = Capture(T, if (function) listener else {}, map);
            var value = if (function) {} else listener;
            errdefer common.drop(a, &value);
            if (@TypeOf(owner) != void and owner.* == .arena and storage.drawInProgress()) {
                // Other apps can nest their draws. Sharing the allocator is
                // insufficient; require the owner's exact live arena.
                const arena = try storage.elementArena();
                if (owner.arena.isValid() and arena.validity == owner.arena.validity and arena.fitsInChunk(Box)) {
                    // The element already owns the frame lifetime. It drops
                    // the capture on replacement, abandonment or teardown.
                    // Box has no arena destructor, and the arena preserves
                    // the backing bytes through all element destructors.
                    var local = try arena.alloc(Box{
                        .header = .{ .allocator = a, .call = Box.call, .destroy = Box.dropCapture },
                        .value = value,
                    });
                    defer local.deinit();
                    return .{ .header = &local.getMut().header };
                }
            }
            const box = try a.create(Box);
            box.* = .{ .header = .{ .allocator = a, .call = Box.call, .destroy = Box.destroy }, .value = value };
            return .{ .header = &box.header };
        }

        pub fn clone(self: Self) Self {
            self.header.refs += 1;
            return self;
        }
        pub fn deinit(self: *Self) void {
            self.header.refs -= 1;
            if (self.header.refs == 0) self.header.destroy(self.header);
            self.* = undefined;
        }
        pub fn call(self: Self, args: Args) anyerror!R {
            var hold = self.clone();
            defer hold.deinit();
            return self.header.call(self.header, args);
        }
    };
}

pub fn replace(a: Allocator, ptr: anytype, value: @TypeOf(ptr.*)) void {
    common.drop(a, ptr);
    ptr.* = value;
}

pub fn append(a: Allocator, list: anytype, value: std.meta.Elem(@TypeOf(list.items))) !void {
    var owned = value;
    errdefer common.drop(a, &owned);
    try list.append(a, owned);
}

pub fn clear(a: Allocator, list: anytype) void {
    for (list.items) |*item| common.drop(a, item);
    list.deinit(a);
}

test "retained listener owners, captures and clones can be released in any order" {
    const t = std.testing;
    const Listener = Callback(struct { usize }, usize);
    const Owner = struct { stamp: [47]usize };
    const Probe = struct {
        value: usize,
        drops: *usize,

        pub fn call(self: *const @This(), generation: usize) usize {
            return self.value + generation;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Slot = struct {
        owner: *Owner,
        release: *const fn (*Owner) void,
        copies: [2]Listener,
        live: usize = 2,
    };
    var rng = std.Random.DefaultPrng.init(0x76f9_12ae);
    const random = rng.random();
    var arena = try storage.ElementArena.init(t.allocator, 1024);
    defer arena.deinit();
    for (0..64) |trial| {
        var slots: [64]Slot = undefined;
        var drops: [slots.len]usize = @splat(0);
        var order: [slots.len * 3]usize = undefined;
        for (&order, 0..) |*v, i| v.* = i;
        random.shuffle(usize, &order);
        var scope = storage.ElementArenaScope.enter(&arena);
        var open = true;
        defer if (open) scope.deinit();
        const close_at = random.uintLessThan(usize, order.len + 1);
        for (&slots, 0..) |*slot, i| {
            const pair = try Listener.initBeside(Owner, t.allocator, Probe{ .value = trial + i, .drops = &drops[i] }, invoke);
            pair.owner.stamp = @splat(trial + i);
            slot.* = .{ .owner = pair.owner, .release = pair.release_owner, .copies = .{ pair.callback, pair.callback.clone() } };
        }
        for (order, 0..) |event, step| {
            if (step == close_at) {
                scope.deinit();
                open = false;
            }
            const index = event / 3;
            const slot = &slots[index];
            if (event % 3 == 2) {
                try t.expect(std.mem.allEqual(usize, &slot.owner.stamp, trial + index));
                slot.release(slot.owner);
            } else {
                const listener = &slot.copies[event % 3];
                try t.expectEqual(trial + index + step, try listener.call(.{step}));
                listener.deinit();
                slot.live -= 1;
            }
            try t.expectEqual(@as(usize, @intFromBool(slot.live == 0)), drops[index]);
        }
        try t.expect(std.mem.allEqual(usize, &drops, 1));
    }
}
