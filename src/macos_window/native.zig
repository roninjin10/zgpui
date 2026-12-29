//! AppKit ABI for the Zig rewrite of gpui_platform_macos/src/window.rs
//! and window/native_views.rs (zed-industries/gpui, Apache-2.0).
const std = @import("std");
const builtin = @import("builtin");
const g = @import("../geometry.zig");
const base = @import("../apple_display/native.zig");
pub const Id = base.Object;
pub const Sel = base.Selector;
pub const Bool = base.Bool;
pub const boolean = base.boolean;
pub const pool = base.Pool;
pub const class = base.class;
pub const sel = base.sel;
pub const release = base.release;
pub const retain = base.retain;
pub const responds = base.responds;
pub const string = base.string;
pub const nil: ?Id = null;
pub const b = if (Bool == bool) "B" else "c";
pub const rect_encoding = "{CGRect={CGPoint=dd}{CGSize=dd}}";
pub const point_encoding = "{CGPoint=dd}";
pub const range_encoding = "{_NSRange=QQ}";
pub const not_found = std.math.maxInt(isize);
pub const Point = extern struct { x: f64 = 0, y: f64 = 0 };
pub const Size = extern struct {
    width: f64 = 0,
    height: f64 = 0,
    pub fn from(s: g.Size(g.Pixels)) Size {
        return .{ .width = s.width.value, .height = s.height.value };
    }
    pub fn pixels(self: Size) g.Size(g.Pixels) {
        return .init(g.px(@floatCast(self.width)), g.px(@floatCast(self.height)));
    }
};
pub const Rect = extern struct { origin: Point = .{}, size: Size = .{} };
pub const Version = extern struct { major: isize, minor: isize, patch: isize = 0 };
pub const Range = extern struct {
    location: usize = not_found,
    length: usize = 0,
    const UTF16 = @import("../input.zig").UTF16Range;
    pub fn from(value: ?UTF16) Range {
        const v = value orelse return .{};
        if (v.end < v.start) return .{};
        return .{ .location = v.start, .length = v.end - v.start };
    }
    pub fn utf16(self: Range) ?UTF16 {
        if (self.location == not_found) return null;
        return .init(self.location, std.math.add(usize, self.location, self.length) catch return null);
    }
};
pub extern fn pthread_main_np() c_int;
pub extern fn objc_getClass(name: [*:0]const u8) ?Id;
pub extern fn objc_allocateClassPair(superclass: Id, name: [*:0]const u8, extra: usize) ?Id;
pub extern fn objc_disposeClassPair(c: Id) void;
pub extern fn objc_registerClassPair(c: Id) void;
extern fn objc_getProtocol(name: [*:0]const u8) ?Id;
extern fn class_addProtocol(c: Id, proto: Id) bool;
extern fn class_addMethod(c: Id, selector: Sel, imp: *const anyopaque, types: [*:0]const u8) bool;
extern fn class_addIvar(c: Id, name: [*:0]const u8, size: usize, alignment: u8, encoding: [*:0]const u8) bool;
extern fn class_getInstanceVariable(c: Id, name: [*:0]const u8) ?Id;
extern fn object_getClass(obj: Id) Id;
extern fn ivar_getOffset(ivar: Id) isize;
extern fn objc_msgSend() void;
extern fn objc_msgSendSuper() void;
extern fn objc_msgSend_stret() void;
extern fn objc_msgSendSuper_stret() void;
pub extern const NSRunLoopCommonModes: Id;
pub extern const NSFilenamesPboardType: Id;
pub extern fn NSBeep() void;
pub fn allocate(comptime parent: [:0]const u8, name: [:0]const u8) !Id {
    return objc_allocateClassPair(class(parent), name, 0) orelse error.ClassRegistrationFailed;
}
pub fn add(c: Id, name: [:0]const u8, imp: *const anyopaque, encoding: [:0]const u8) !void {
    if (!class_addMethod(c, sel(name), imp, encoding)) return error.MethodRegistrationFailed;
}
pub fn protocol(c: Id, name: [:0]const u8) !void {
    const p = objc_getProtocol(name) orelse return error.UnknownProtocol;
    if (!class_addProtocol(c, p)) return error.ProtocolRegistrationFailed;
}
pub fn addSlot(c: Id) !void {
    if (!class_addIvar(c, "windowState", @sizeOf(Id), @ctz(@as(usize, @alignOf(Id))), "^v")) return error.IvarRegistrationFailed;
}
/// The ivar is weak. Both objects are retained by their owning Zig window.
/// Clearing them before release also cancels tasks that retained a view.
pub fn slot(comptime T: type, obj: Id) *?*T {
    const ivar = class_getInstanceVariable(object_getClass(obj), "windowState").?;
    return @ptrFromInt(@intFromPtr(obj) + @as(usize, @intCast(ivar_getOffset(ivar))));
}
const Super = extern struct { receiver: Id, superclass: Id };

/// Cast each IMP to its fixed signature. Variadic calls pass arguments on
/// the stack on Apple Silicon and are incorrect for Objective-C dispatch.
inline fn invoke(comptime R: type, receiver: anytype, selector: Sel, args: anytype) R {
    const T = @TypeOf(receiver);
    const F = switch (args.len) {
        0 => fn (T, Sel) callconv(.c) R,
        1 => fn (T, Sel, @TypeOf(args[0])) callconv(.c) R,
        2 => fn (T, Sel, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
        3 => fn (T, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.c) R,
        4 => fn (T, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(.c) R,
        5 => fn (T, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3]), @TypeOf(args[4])) callconv(.c) R,
        else => @compileError("unsupported selector arity"),
    };
    const stret = builtin.cpu.arch == .x86_64 and R == Rect;
    const f: *const F = if (T == Id)
        @ptrCast(if (stret) &objc_msgSend_stret else &objc_msgSend)
    else
        @ptrCast(if (stret) &objc_msgSendSuper_stret else &objc_msgSendSuper);
    return @call(.auto, f, .{ receiver, selector } ++ args);
}
pub inline fn send(comptime R: type, obj: Id, name: [:0]const u8, args: anytype) R {
    return invoke(R, obj, sel(name), args);
}
pub inline fn super(comptime R: type, obj: Id, parent: Id, selector: Sel, args: anytype) R {
    return invoke(R, &Super{ .receiver = obj, .superclass = parent }, selector, args);
}
pub fn windowBase(obj: Id) Id {
    return if (is(obj, "NSPanel")) class("NSPanel") else class("NSWindow");
}
pub fn is(obj: ?Id, comptime name: [:0]const u8) bool {
    return send(Bool, obj orelse return false, "isKindOfClass:", .{class(name)}) != boolean(false);
}
pub fn yes(obj: ?Id, name: [:0]const u8) bool {
    return send(Bool, obj orelse return false, name, .{}) != boolean(false);
}
pub fn get(obj: ?Id, name: [:0]const u8) ?Id {
    return send(?Id, obj orelse return null, name, .{});
}
pub fn app() Id {
    return send(Id, class("NSApplication"), "sharedApplication", .{});
}
pub fn alloc(comptime name: [:0]const u8) Id {
    return send(Id, class(name), "alloc", .{});
}
pub fn ns(value: []const u8) !Id {
    const obj = send(?Id, alloc("NSString"), "initWithBytes:length:encoding:", .{ value.ptr, value.len, @as(usize, 4) }) orelse return error.InvalidUtf8;
    return send(Id, obj, "autorelease", .{});
}
/// Match Path::to_string_lossy for represented filenames. Native file
/// URLs elsewhere must retain the original file-system representation.
pub fn displayPath(a: std.mem.Allocator, path: []const u8) !Id {
    if (std.unicode.utf8ValidateSlice(path)) return ns(path);
    const valid = try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(path)});
    defer a.free(valid);
    return ns(valid);
}
/// NSString can contain U+0000. Read its byte length independently.
pub fn bytes(obj: ?Id) []const u8 {
    const s = obj orelse return "";
    const ptr = send(?[*]const u8, s, "UTF8String", .{}) orelse return "";
    return ptr[0..send(usize, s, "lengthOfBytesUsingEncoding:", .{@as(usize, 4)})];
}
pub fn item(array: Id, i: usize) Id {
    return send(Id, array, "objectAtIndex:", .{i});
}
pub fn count(array: Id) usize {
    return send(usize, array, "count", .{});
}
pub fn arrayOf(obj: Id) Id {
    return send(Id, class("NSArray"), "arrayWithObject:", .{obj});
}
pub fn atLeast(major: isize, minor: isize) bool {
    return send(Bool, get(class("NSProcessInfo"), "processInfo").?, "isOperatingSystemAtLeastVersion:", .{Version{ .major = major, .minor = minor }}) != boolean(false);
}
pub fn screenId(screen: ?Id) ?u32 {
    const dict = get(screen, "deviceDescription") orelse return null;
    const number = send(?Id, dict, "objectForKey:", .{string("NSScreenNumber")}) orelse return null;
    return send(u32, number, "unsignedIntValue", .{});
}
pub fn screenFor(id: @import("../platform_types.zig").DisplayId) ?Id {
    const screens = get(class("NSScreen"), "screens") orelse return null;
    for (0..count(screens)) |i| {
        const screen = item(screens, i);
        if ((screenId(screen) orelse continue) == id.toU64()) return screen;
    }
    return null;
}
pub fn frame(obj: ?Id) Rect {
    return send(Rect, obj orelse return .{}, "frame", .{});
}
pub fn mousePoint(p: Point, height: g.Pixels) g.Point(g.Pixels) {
    return .init(g.px(@floatCast(p.x)), g.px(height.value - @as(f32, @floatCast(p.y))));
}
pub fn toBounds(r: Rect, screen: Rect) g.Bounds(g.Pixels) {
    return .init(.init(g.px(@floatCast(r.origin.x - screen.origin.x)), g.px(@floatCast(screen.size.height - r.origin.y - r.size.height + screen.origin.y))), r.size.pixels());
}
pub fn toRect(bounds: g.Bounds(g.Pixels), screen: Rect) Rect {
    return .{
        .origin = .{ .x = screen.origin.x + bounds.origin.x.value, .y = screen.origin.y + screen.size.height - bounds.origin.y.value - bounds.size.height.value },
        .size = .from(bounds.size),
    };
}
pub fn preference(key: [*:0]const u8) []const u8 {
    const defaults = get(class("NSUserDefaults"), "standardUserDefaults") orelse return "";
    const domain = send(?Id, defaults, "persistentDomainForName:", .{string("NSGlobalDomain")}) orelse return "";
    const value = send(?Id, domain, "objectForKey:", .{string(key)});
    return if (is(value, "NSString")) bytes(value) else "";
}
