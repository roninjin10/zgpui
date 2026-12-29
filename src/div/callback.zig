//! Typed closures for retained input callbacks. A pointer argument borrows
//! its target. A value is moved and its destructor runs on last release.
const std = @import("std");
const Allocator = std.mem.Allocator;
const invoke = @import("../entity.zig").invoke;
const common = @import("../element/common.zig");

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

        /// Consumes listener even on allocation failure. map(listener,args)
        /// handles typed value projection at the point of invocation.
        pub fn initMapped(a: Allocator, listener: anytype, comptime map: anytype) !Self {
            const T = @TypeOf(listener);
            const function = @typeInfo(T) == .@"fn";
            const Box = struct {
                header: Header,
                value: if (function) void else T,

                fn call(h: *Header, args: Args) anyerror!R {
                    const self: *@This() = @alignCast(@fieldParentPtr("header", h));
                    const f = switch (@typeInfo(T)) {
                        .@"fn" => listener,
                        .pointer => self.value,
                        else => &self.value,
                    };
                    const result = try common.unwrap(map(f, args));
                    return result;
                }
                fn destroy(h: *Header) void {
                    const self: *@This() = @alignCast(@fieldParentPtr("header", h));
                    const allocator = h.allocator;
                    common.drop(allocator, &self.value);
                    allocator.destroy(self);
                }
            };
            var value = if (function) {} else listener;
            errdefer common.drop(a, &value);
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
