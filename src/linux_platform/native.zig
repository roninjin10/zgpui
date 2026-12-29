//! Public shared-library ABI loader for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/*.rs. No C headers or sysroot required.
const std = @import("std");
const builtin = @import("builtin");

pub fn Library(comptime Api: type, comptime soname: [:0]const u8, comptime prefix: []const u8) type {
    return struct {
        handle: std.DynLib,
        api: Api,
        const Self = @This();

        pub fn init() !Self {
            if (@import("unix.zig").desktop and (!builtin.link_libc or builtin.link_mode == .static)) return error.DynamicLibcRequired;
            var handle = try std.DynLib.openZ(soname);
            errdefer handle.close();
            var api: Api = undefined;
            inline for (@typeInfo(Api).@"struct".field_names) |name| {
                @field(api, name) = handle.lookup(@FieldType(Api, name), prefix ++ name) orelse return error.MissingNativeSymbol;
            }
            return .{ .handle = handle, .api = api };
        }

        pub fn deinit(self: *Self) void {
            self.handle.close();
            self.* = undefined;
        }
    };
}

pub fn string(a: std.mem.Allocator, bytes: []const u8) ![:0]u8 {
    if (std.mem.findScalar(u8, bytes, 0) != null) return error.EmbeddedNul;
    return a.dupeSentinel(u8, bytes, 0);
}
