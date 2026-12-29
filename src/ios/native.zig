//! UIKit runtime support for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_ios/src/ios/{application,window,text_input}.rs.
//! Classes are registered once on main. The storage offset comes from the
//! runtime so UIKit can change the size of a superclass between OS releases.
const std = @import("std");
const objc = @import("../macos_services/objc.zig");
const p = @import("../platform.zig");
const px = @import("../geometry.zig").px;
pub const Id = objc.Id;
pub const Sel = objc.Sel;
pub const nil = objc.nil;
pub const retain = objc.retain;
pub const release = objc.release;
pub const autorelease = objc.autorelease;
pub const Pool = objc.Pool;
pub const string = objc.string;
pub const utf8 = objc.utf8;
pub const protocol = objc.addProtocol;
pub const sel = sel_registerName;
pub const lookup = objc_getClass;
pub const meta = object_getClass;
pub const Point = extern struct {
    x: f64 = 0,
    y: f64 = 0,
    pub fn logical(self: Point) p.Point {
        return .init(px(@floatCast(self.x)), px(@floatCast(self.y)));
    }
};
pub const Size = extern struct { width: f64 = 0, height: f64 = 0 };
pub const Rect = extern struct {
    origin: Point = .{},
    size: Size = .{},
    pub const encoding = "{CGRect={CGPoint=dd}{CGSize=dd}}";
    pub fn logical(self: Rect) p.Bounds {
        return .init(self.origin.logical(), .init(px(@floatCast(self.size.width)), px(@floatCast(self.size.height))));
    }
    pub fn fromBounds(b: p.Bounds) Rect {
        return .{ .origin = .{ .x = b.origin.x.value, .y = b.origin.y.value }, .size = .{ .width = b.size.width.value, .height = b.size.height.value } };
    }
};
pub const Insets = extern struct { top: f64, left: f64, bottom: f64, right: f64 };
pub const Range = extern struct { location: usize, length: usize };
extern fn pthread_main_np() c_int;
extern fn sel_registerName([*:0]const u8) Sel;
extern fn objc_getClass([*:0]const u8) ?Id;
extern fn object_getClass(Id) Id;
extern fn objc_allocateClassPair(Id, [*:0]const u8, usize) ?Id;
extern fn objc_disposeClassPair(Id) void;
extern fn objc_registerClassPair(Id) void;
extern fn class_addIvar(Id, [*:0]const u8, usize, u8, [*:0]const u8) bool;
extern fn class_getInstanceVariable(Id, [*:0]const u8) ?Id;
extern fn ivar_getOffset(Id) isize;
extern fn objc_msgSendSuper() void;
extern fn objc_msgSend_stret() void;
const Super = extern struct { receiver: Id, superclass: Id };

fn encodingFor(comptime T: type) []const u8 {
    return switch (T) {
        void => "v",
        bool => "B",
        isize => "q",
        Id, ?Id => "@",
        Sel => ":",
        Point => "{CGPoint=dd}",
        Rect => Rect.encoding,
        Range => "{_NSRange=QQ}",
        else => @compileError("unhandled UIKit callback type " ++ @typeName(T)),
    };
}

/// Check the Objective-C method encoding against the exact Zig IMP prototype
/// before erasing the pointer for class_addMethod. Class and id share an ABI.
pub fn method(cls: Id, comptime name: [:0]const u8, comptime imp: anytype, comptime encoding: [:0]const u8) !void {
    comptime {
        const info = @typeInfo(@typeInfo(@TypeOf(imp)).pointer.child).@"fn";
        if (info.param_types.len != 2 + std.mem.countScalar(u8, name, ':') or
            info.param_types[0] != Id or info.param_types[1] != Sel)
            @compileError("incorrect UIKit selector arity or receiver for " ++ name);
        var expected: []const u8 = if (encoding[0] == '#' and info.return_type.? == Id) "#" else encodingFor(info.return_type.?);
        for (info.param_types) |param| expected = expected ++ encodingFor(param.?);
        if (!std.mem.eql(u8, expected, encoding)) @compileError("incorrect UIKit method encoding for " ++ name ++ ", expected " ++ expected);
    }
    try objc.addMethod(cls, name, imp, encoding);
}

pub fn onMain() bool {
    return pthread_main_np() != 0;
}

pub fn class(comptime name: [:0]const u8) Id {
    return lookup(name) orelse @panic("Unavailable framework class " ++ name);
}

/// Apple arm64 requires fixed prototypes even for most scalar messages.
pub inline fn send(comptime R: type, obj: Id, comptime name: [:0]const u8, args: anytype) R {
    if (comptime @import("builtin").cpu.arch == .x86_64 and (R == Rect or R == Insets)) {
        const F = switch (args.len) {
            0 => fn (Id, Sel) callconv(.c) R,
            1 => fn (Id, Sel, @TypeOf(args[0])) callconv(.c) R,
            2 => fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
            else => @compileError("unexpected structure return"),
        };
        const f: *const F = @ptrCast(&objc_msgSend_stret);
        return @call(.auto, f, .{ obj, sel(name) } ++ args);
    }
    return objc.send(R, obj, name, args);
}

/// The lookup begins at our declared superclass, even for KVO subclasses.
pub fn super(comptime R: type, obj: Id, comptime parent: [:0]const u8, cmd: Sel, args: anytype) R {
    const F = switch (args.len) {
        0 => fn (*const Super, Sel) callconv(.c) R,
        1 => fn (*const Super, Sel, @TypeOf(args[0])) callconv(.c) R,
        else => @compileError("unexpected superclass message"),
    };
    const value = Super{ .receiver = obj, .superclass = class(parent) };
    const f: *const F = @ptrCast(&objc_msgSendSuper);
    return @call(.auto, f, .{ &value, cmd } ++ args);
}

pub fn get(obj: ?Id, comptime name: [:0]const u8) ?Id {
    return send(?Id, obj orelse return null, name, .{});
}

pub fn responds(obj: Id, comptime name: [:0]const u8) bool {
    return send(bool, obj, "respondsToSelector:", .{sel(name)});
}

pub fn isKind(obj: ?Id, cls: Id) bool {
    return send(bool, obj orelse return false, "isKindOfClass:", .{cls});
}

pub fn alloc(cls: Id) !Id {
    return get(cls, "alloc") orelse error.NativeAllocationFailed;
}

/// init-family messages consume the allocation even on a nil result.
pub fn create(cls: Id, comptime selector: [:0]const u8, args: anytype) !Id {
    return send(?Id, try alloc(cls), selector, args) orelse error.NativeInitializationFailed;
}

pub fn Class(comptime T: type, comptime name: [:0]const u8, comptime parent: [:0]const u8) type {
    return struct {
        pub var cls: Id = undefined;
        var offset: ?usize = null;

        pub fn register(comptime install: anytype) !void {
            if (offset != null) return;
            const fresh = objc_allocateClassPair(class(parent), name, 0) orelse return error.ClassRegistrationFailed;
            errdefer objc_disposeClassPair(fresh);
            const encoding = std.fmt.comptimePrint("[{d}C]", .{@sizeOf(T)});
            if (!class_addIvar(fresh, "_gpuiState", @sizeOf(T), @ctz(@as(usize, @alignOf(T))), encoding)) return error.IvarRegistrationFailed;
            try install(fresh);
            objc_registerClassPair(fresh);
            cls = fresh;
            offset = @intCast(ivar_getOffset(class_getInstanceVariable(fresh, "_gpuiState").?));
        }

        pub fn state(obj: Id) *T {
            return @ptrFromInt(@intFromPtr(obj) + offset.?);
        }

        pub fn new(value: T) !Id {
            const obj = try create(cls, "init", .{});
            state(obj).* = value;
            return obj;
        }
    };
}

pub fn center() Id {
    return get(class("NSNotificationCenter"), "defaultCenter").?;
}

pub fn observe(obj: Id, comptime selector: [:0]const u8, name: Id) void {
    send(void, center(), "addObserver:selector:name:object:", .{ obj, sel(selector), name, nil });
}

pub fn removeObserver(obj: Id) void {
    send(void, center(), "removeObserver:", .{obj});
}

pub fn report(err: anyerror) void {
    std.log.warn("GPUI iOS operation failed ({s})", .{@errorName(err)});
}
