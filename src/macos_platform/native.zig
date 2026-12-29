//! AppKit and Foundation ABI for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/{gpui_platform_macos,platform}.rs.
const std = @import("std");
pub const objc = @import("../macos_services/objc.zig");
pub const Id = objc.Id;
pub const send = objc.send;
pub const class = objc.class;
pub const Sel = objc.Sel;
pub const Pool = objc.Pool;
pub const nil = objc.nil;
pub const boolean = objc.fromBool;
pub const string = objc.string;
pub const sel = sel_registerName;
pub const dispatchMain = @import("../macos_services/notifications_native.zig").dispatchMain;

extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn pthread_main_np() c_int;
extern fn objc_msgSend_stret() callconv(.c) void;

pub fn checkMain() error{NotMainThread}!void {
    if (pthread_main_np() == 0) return error.NotMainThread;
}

pub fn get(receiver: ?Id, comptime name: [:0]const u8) ?Id {
    return send(?Id, receiver orelse return null, name, .{});
}

pub fn utf8(value: ?Id) []const u8 {
    return objc.utf8(value orelse return "") orelse "";
}

pub fn workspace() Id {
    return send(Id, class("NSWorkspace"), "sharedWorkspace", .{});
}

pub fn processInfo() Id {
    return send(Id, class("NSProcessInfo"), "processInfo", .{});
}

pub const Version = extern struct { major: isize, minor: isize, patch: isize };

pub fn osVersion() Version {
    if (@import("builtin").cpu.arch == .x86_64) {
        const invoke: *const fn (Id, Sel) callconv(.c) Version = @ptrCast(&objc_msgSend_stret);
        return invoke(processInfo(), sel("operatingSystemVersion"));
    }
    return send(Version, processInfo(), "operatingSystemVersion", .{});
}

/// NSNotFound is NSIntegerMax, even though NSRange stores NSUInteger.
pub const NSRange = extern struct {
    location: usize,
    length: usize,
    pub const Range = struct { start: usize, end: usize };
    pub const encoding = "{_NSRange=QQ}";
    pub const ref_encoding = "^" ++ encoding;

    pub fn invalid() NSRange {
        return .{ .location = std.math.maxInt(isize), .length = 0 };
    }

    pub fn isValid(self: NSRange) bool {
        return self.location != invalid().location;
    }

    pub fn toRange(self: NSRange) ?Range {
        if (!self.isValid()) return null;
        return .{ .start = self.location, .end = std.math.add(usize, self.location, self.length) catch return null };
    }

    pub fn fromRange(range: Range) NSRange {
        return .{ .location = range.start, .length = range.end -| range.start };
    }
};

test "range sentinel, reversed and corrupt native ranges" {
    const expect = std.testing.expect;
    try expect(NSRange.invalid().toRange() == null);
    try expect(NSRange.fromRange(.{ .start = 10, .end = 3 }).length == 0);
    try expect(NSRange.fromRange(.{ .start = 3, .end = 10 }).toRange().?.end == 10);
    try expect((NSRange{ .location = std.math.maxInt(usize), .length = 1 }).toRange() == null);
}

test "nullable NSString and embedded zero roundtrip" {
    const pool = Pool.init();
    defer pool.deinit();
    try std.testing.expectEqualStrings("", utf8(null));
    try std.testing.expectEqualStrings("ß\x00a", utf8(try string("ß\x00a")));
    try std.testing.expect(osVersion().major > 0);
}
