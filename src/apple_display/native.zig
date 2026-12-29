//! System ABI used by the Zig rewrite of crates/gpui_platform_{apple,macos}/src
//! display services in zed-industries/gpui (Apache-2.0). Only the selectors
//! and runtime functions required by the display backend are declared here.

const std = @import("std");
const builtin = @import("builtin");

pub const Object = *anyopaque;
pub const Selector = *opaque {};
pub const Size = extern struct { width: f64, height: f64 };
pub const Rect = extern struct { origin: extern struct { x: f64, y: f64 }, size: Size };
pub const Bool = if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .macos) i8 else bool;

pub fn boolean(value: bool) Bool {
    return if (Bool == bool) value else @intFromBool(value);
}

/// The callee takes ownership on successful initialization only. If supplied,
/// destroy runs on the main thread after the last application callback exits.
pub const Callback = struct {
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque) void,
    destroy: ?*const fn (?*anyopaque) void = null,

    pub fn deinit(self: Callback) void {
        if (self.destroy) |drop| drop(self.context);
    }
};

extern fn pthread_main_np() c_int;
extern fn objc_autoreleasePoolPush() Object;
extern fn objc_autoreleasePoolPop(pool: Object) void;
extern fn objc_getClass(name: [*:0]const u8) ?Object;
pub extern fn sel_registerName(name: [*:0]const u8) Selector;
extern fn objc_msgSend() void;
extern fn objc_msgSend_stret() void;
extern fn objc_retain(value: Object) Object;
extern fn objc_release(value: Object) void;

pub fn mainThread() void {
    if (pthread_main_np() == 0) @panic("Apple display operation requires the main thread");
}

pub const Pool = struct {
    token: Object,
    pub fn init() Pool {
        return .{ .token = objc_autoreleasePoolPush() };
    }
    pub fn deinit(self: Pool) void {
        objc_autoreleasePoolPop(self.token);
    }
};

pub const retain = objc_retain;
pub const release = objc_release;
pub const sel = sel_registerName;

pub fn class(comptime name: [:0]const u8) Object {
    return objc_getClass(name) orelse @panic("missing framework class " ++ name);
}

/// objc_msgSend is not variadic on arm64. Match the actual method prototype
/// at every call site, including the separate Intel large-struct return ABI.
pub inline fn send(comptime R: type, receiver: Object, comptime name: [:0]const u8, args: anytype) R {
    const Fn = switch (args.len) {
        0 => fn (Object, Selector) callconv(.c) R,
        1 => fn (Object, Selector, @TypeOf(args[0])) callconv(.c) R,
        2 => fn (Object, Selector, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
        4 => fn (Object, Selector, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(.c) R,
        else => @compileError("unhandled Objective-C method arity"),
    };
    const stret = builtin.cpu.arch == .x86_64 and R == Rect;
    const method: *const Fn = @ptrCast(if (stret) &objc_msgSend_stret else &objc_msgSend);
    return @call(.auto, method, .{ receiver, sel(name) } ++ args);
}

pub fn responds(receiver: Object, name: [:0]const u8) bool {
    return send(Bool, receiver, "respondsToSelector:", .{sel(name)}) != boolean(false);
}

pub fn string(value: [*:0]const u8) Object {
    return send(Object, class("NSString"), "stringWithUTF8String:", .{value});
}

/// Priority donation matters when CoreVideo's real-time thread meets the UI.
pub const Lock = struct {
    value: std.c.os_unfair_lock = .{},
    pub fn lock(self: *Lock) void {
        std.c.os_unfair_lock_lock(&self.value);
    }
    pub fn unlock(self: *Lock) void {
        std.c.os_unfair_lock_unlock(&self.value);
    }
};
