//! Private Win32 ABI for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_windows/src/{wic,dialog,destination_list,system_notifications}.rs.
//! Interface slot numbers include inherited methods, starting with IUnknown.
const std = @import("std");

pub const windows = @import("builtin").os.tag == .windows;
pub const abi: std.lang.CallingConvention = if (windows) .winapi else .c;
pub const Guid = std.os.windows.GUID;
pub const wide = std.unicode.utf8ToUtf16LeStringLiteral;
pub const Wide = [*:0]const u16;
pub const HWND = std.os.windows.HWND;
pub const Handle = *anyopaque;

pub fn guid(comptime s: []const u8) Guid {
    return comptime Guid.parseNoBraces(s) catch @compileError("invalid GUID");
}

pub fn eql(a: Guid, b: Guid) bool {
    return std.meta.eql(a, b);
}

pub fn check(hr: i32) error{ AccessDenied, Cancelled, ComFailure, OutOfMemory, ApartmentNotInitialized, ApartmentModeConflict, ClassNotRegistered }!void {
    switch (@as(u32, @bitCast(hr))) {
        0...0x7fffffff => {},
        0x80070005 => return error.AccessDenied,
        0x8007000e => return error.OutOfMemory,
        0x800401f0 => return error.ApartmentNotInitialized,
        0x80010106 => return error.ApartmentModeConflict,
        0x80040154 => return error.ClassNotRegistered,
        0x800704c7 => return error.Cancelled,
        else => {
            std.log.debug("Windows service HRESULT 0x{x}", .{@as(u32, @bitCast(hr))});
            return error.ComFailure;
        },
    }
}

extern "ole32" fn CoCreateInstance(*const Guid, ?*Obj, u32, *const Guid, *?*Obj) callconv(abi) i32;
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(abi) i32;
extern "ole32" fn CoUninitialize() callconv(abi) void;
pub extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(abi) void;
pub extern "ole32" fn PropVariantClear(*Variant) callconv(abi) i32;

pub const Apartment = struct {
    pub fn init(mode: enum { sta, mta }) !Apartment {
        try check(CoInitializeEx(null, if (mode == .sta) 2 else 0));
        return .{};
    }
    pub fn deinit(_: Apartment) void {
        CoUninitialize();
    }
};

/// The PROPVARIANT header and payload cover both scalar and counted values.
pub const Variant = extern struct {
    kind: u16 = 0,
    reserved: [3]u16 = @splat(0),
    data: extern union {
        text: Wide,
        number: u64,
        pair: [2]usize,
    } = .{ .pair = @splat(0) },
};

/// Each successful create/query/out returns one owned COM reference.
pub const Obj = extern struct {
    vtable: [*]const *const anyopaque,

    pub fn create(class: Guid, iid: Guid, context: u32) !*Obj {
        var result: ?*Obj = null;
        try check(CoCreateInstance(&class, null, context, &iid, &result));
        return result orelse error.MissingObject;
    }

    pub fn query(self: *Obj, iid: Guid) !*Obj {
        return self.out(0, .{&iid});
    }

    pub fn release(self: *Obj) void {
        const drop: *const fn (*Obj) callconv(abi) u32 = @ptrCast(@alignCast(self.vtable[2]));
        _ = drop(self);
    }

    pub fn out(self: *Obj, comptime slot: usize, args: anytype) !*Obj {
        var result: ?*Obj = null;
        try self.call(slot, args ++ .{&result});
        return result orelse error.MissingObject;
    }

    /// Only ABI-sized scalars and pointers are accepted. The call sites
    /// supply the native parameter types including explicitly typed nulls.
    pub fn call(self: *Obj, comptime slot: usize, args: anytype) !void {
        const F = switch (args.len) {
            0 => fn (*Obj) callconv(abi) i32,
            1 => fn (*Obj, @TypeOf(args[0])) callconv(abi) i32,
            2 => fn (*Obj, @TypeOf(args[0]), @TypeOf(args[1])) callconv(abi) i32,
            3 => fn (*Obj, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(abi) i32,
            4 => fn (*Obj, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(abi) i32,
            else => @compileError("unsupported COM signature"),
        };
        const f: *const F = @ptrCast(@alignCast(self.vtable[slot]));
        try check(@call(.auto, f, .{self} ++ args));
    }
};

test "HRESULT success, shell cancellation and policy denial are distinct" {
    try check(1);
    try std.testing.expectError(error.Cancelled, check(@bitCast(@as(u32, 0x800704c7))));
    try std.testing.expectError(error.AccessDenied, check(@bitCast(@as(u32, 0x80070005))));
    try std.testing.expectError(error.ComFailure, check(-1));
    try std.testing.expectEqual(if (@sizeOf(usize) == 8) @as(usize, 24) else 16, @sizeOf(Variant));
}
