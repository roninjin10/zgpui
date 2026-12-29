//! Objective-C ABI used by the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/{pasteboard,quick_look,system_notifications}.rs.
//! Each send has a fixed C signature, including the arguments after _cmd.
//! A variadic call would put those arguments on the stack on Apple Silicon.

const std = @import("std");
const builtin = @import("builtin");

pub const Id = *anyopaque;
pub const nil: ?Id = null;
pub const Sel = *opaque {};
pub const Bool = if (builtin.cpu.arch == .aarch64) bool else i8;
pub const bool_encoding = if (Bool == bool) "B" else "c";

pub fn fromBool(value: bool) Bool {
    return if (Bool == bool) value else @intFromBool(value);
}

pub fn toBool(value: Bool) bool {
    return if (Bool == bool) value else value != 0;
}

extern fn objc_msgSend() callconv(.c) void;
extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn objc_autoreleasePoolPush() Id;
extern fn objc_autoreleasePoolPop(pool: Id) void;
extern fn objc_retain(object: Id) Id;
extern fn objc_release(object: Id) void;
extern fn objc_autorelease(object: Id) Id;
extern fn class_addMethod(cls: Id, selector: Sel, implementation: *const anyopaque, encoding: [*:0]const u8) Bool;
extern fn objc_getProtocol(name: [*:0]const u8) ?Id;
extern fn class_conformsToProtocol(cls: Id, protocol: Id) Bool;
extern fn class_addProtocol(cls: Id, protocol: Id) Bool;

/// A direct class reference also prevents the linker from dropping its framework.
pub fn class(comptime name: [:0]const u8) Id {
    return @extern(Id, .{ .name = "OBJC_CLASS_$_" ++ name });
}

pub fn send(comptime R: type, receiver: Id, comptime name: [:0]const u8, args: anytype) R {
    const F = switch (args.len) {
        0 => fn (Id, Sel) callconv(.c) R,
        1 => fn (Id, Sel, @TypeOf(args[0])) callconv(.c) R,
        2 => fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
        3 => fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.c) R,
        4 => fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(.c) R,
        else => @compileError("unsupported selector arity"),
    };
    comptime std.debug.assert(std.mem.countScalar(u8, name, ':') == args.len);
    const invoke: *const F = @ptrCast(&objc_msgSend);
    return @call(.auto, invoke, .{ receiver, sel_registerName(name) } ++ args);
}

pub fn flag(receiver: Id, comptime name: [:0]const u8, args: anytype) bool {
    return toBool(send(Bool, receiver, name, args));
}

pub fn addMethod(cls: Id, comptime selector: [:0]const u8, implementation: anytype, comptime encoding: [:0]const u8) !void {
    if (!toBool(class_addMethod(cls, sel_registerName(selector), @ptrCast(implementation), encoding)))
        return error.MethodRegistrationFailed;
}

pub fn addProtocol(cls: Id, name: [*:0]const u8) !void {
    const protocol = objc_getProtocol(name) orelse return error.ProtocolUnavailable;
    if (!toBool(class_conformsToProtocol(cls, protocol)) and !toBool(class_addProtocol(cls, protocol)))
        return error.ProtocolRegistrationFailed;
}

pub const Pool = struct {
    token: Id,

    pub fn init() Pool {
        return .{ .token = objc_autoreleasePoolPush() };
    }

    pub fn deinit(self: Pool) void {
        objc_autoreleasePoolPop(self.token);
    }
};

pub const retain = objc_retain;
pub const release = objc_release;
pub const autorelease = objc_autorelease;

const utf8_encoding: usize = 4; // NSUTF8StringEncoding

/// Return an autoreleased NSString. Never treat a byte slice as a C string.
pub fn string(bytes: []const u8) error{InvalidString}!Id {
    const instance = send(?Id, class("NSString"), "alloc", .{}) orelse return error.InvalidString;
    const value = send(?Id, instance, "initWithBytes:length:encoding:", .{ bytes.ptr, bytes.len, utf8_encoding }) orelse return error.InvalidString;
    return autorelease(value);
}

/// Borrow the UTF-8 buffer for at most the lifetime of the NSString and pool.
pub fn utf8(value: Id) ?[]const u8 {
    const ptr = send(?[*]const u8, value, "UTF8String", .{}) orelse return null;
    return ptr[0..send(usize, value, "lengthOfBytesUsingEncoding:", .{utf8_encoding})];
}

pub fn array(objects: []const Id) error{NativeAllocationFailed}!Id {
    return send(?Id, class("NSArray"), "arrayWithObjects:count:", .{ objects.ptr, objects.len }) orelse error.NativeAllocationFailed;
}
