//! Objective-C ABI and screen conversion for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/window.rs and AccessKit macOS util.rs.
const std = @import("std");
const builtin = @import("builtin");
const a = @import("../a11y.zig");
pub const objc = @import("../macos_services/objc.zig");
pub const Id = objc.Id;
pub const Sel = objc.Sel;
pub const Bool = objc.Bool;
pub const Point = extern struct { x: f64 = 0, y: f64 = 0 };
pub const Size = extern struct { width: f64 = 0, height: f64 = 0 };
pub const Rect = extern struct { origin: Point = .{}, size: Size = .{} };
pub const Range = extern struct {
    location: usize = 0,
    length: usize = 0,

    pub fn between(start: usize, end: usize) Range {
        return .{ .location = @min(start, end), .length = @max(start, end) - @min(start, end) };
    }
};

pub extern fn objc_allocateClassPair(base: Id, name: [*:0]const u8, extra: usize) ?Id;
pub extern fn objc_disposeClassPair(cls: Id) void;
pub extern fn objc_registerClassPair(cls: Id) void;
pub extern fn object_getClass(object: Id) Id;
pub extern fn object_setClass(object: Id, cls: Id) Id;
pub extern fn class_getSuperclass(cls: Id) ?Id;
pub extern fn class_addIvar(cls: Id, name: [*:0]const u8, size: usize, alignment: u8, types: [*:0]const u8) Bool;
pub extern fn class_getInstanceVariable(cls: Id, name: [*:0]const u8) ?Id;
pub extern fn ivar_getOffset(ivar: Id) isize;
pub extern fn sel_registerName(name: [*:0]const u8) Sel;
pub extern fn sel_getName(selector: Sel) [*:0]const u8;
pub extern fn NSAccessibilityRoleDescription(role: Id, subrole: ?Id) ?Id;
extern fn objc_msgSend_stret() void;
extern fn pthread_main_np() c_int;

pub fn isMain() bool {
    return pthread_main_np() != 0;
}

pub fn requireMain() void {
    if (!isMain()) @panic("NSView mutation requires the main thread");
}

/// x86_64 returns NSRect indirectly, even though NSPoint and NSRange fit in registers.
pub fn send(comptime R: type, receiver: Id, comptime name: [:0]const u8, args: anytype) R {
    if (builtin.cpu.arch == .x86_64 and R == Rect) {
        const F = switch (args.len) {
            0 => fn (Id, Sel) callconv(.c) Rect,
            1 => fn (Id, Sel, @TypeOf(args[0])) callconv(.c) Rect,
            else => @compileError("unhandled stret arity"),
        };
        const invoke: *const F = @ptrCast(&objc_msgSend_stret);
        return @call(.auto, invoke, .{ receiver, sel_registerName(name) } ++ args);
    }
    return objc.send(R, receiver, name, args);
}

pub fn string(bytes: ?[]const u8) ?Id {
    return objc.string(bytes orelse return null) catch null;
}

pub fn number(value: ?f64) ?Id {
    return send(?Id, objc.class("NSNumber"), "numberWithDouble:", .{value orelse return null});
}

pub fn borrowed(object: Id) Id {
    return objc.autorelease(objc.retain(object));
}

/// Cache the affine transform for concurrent readers. Main-thread queries
/// sample it again so moves and changes of backing screen take effect even
/// between two frames. NSView may be flipped, scaled, rotated or nested.
pub const Geometry = struct {
    origin: Point,
    dx: Point,
    dy: Point,
    size: Size,

    fn screen(view: Id, window: Id, p: Point) Point {
        const local = send(Point, view, "convertPoint:toView:", .{ p, objc.nil });
        return send(Point, window, "convertPointToScreen:", .{local});
    }

    pub fn capture(view: Id) Geometry {
        requireMain();
        const bounds = send(Rect, view, "bounds", .{});
        const window = send(?Id, view, "window", .{}) orelse {
            const view_frame = send(Rect, view, "frame", .{});
            return .{
                .origin = .{ .x = view_frame.origin.x, .y = view_frame.origin.y + view_frame.size.height },
                .dx = .{ .x = 1 },
                .dy = .{ .y = -1 },
                .size = view_frame.size,
            };
        };
        const scale = send(f64, window, "backingScaleFactor", .{});
        const factor = if (scale > 0 and std.math.isFinite(scale)) scale else 1;
        const flipped = objc.flag(view, "isFlipped", .{});
        const start: Point = .{
            .x = bounds.origin.x,
            .y = bounds.origin.y + if (flipped) @as(f64, 0) else bounds.size.height,
        };
        const p = screen(view, window, start);
        const x = screen(view, window, .{ .x = start.x + 1, .y = start.y });
        const y = screen(view, window, .{ .x = start.x, .y = start.y + (if (flipped) @as(f64, 1) else -1) });
        return .{
            .origin = p,
            .dx = .{ .x = (x.x - p.x) / factor, .y = (x.y - p.y) / factor },
            .dy = .{ .x = (y.x - p.x) / factor, .y = (y.y - p.y) / factor },
            .size = .{ .width = bounds.size.width * factor, .height = bounds.size.height * factor },
        };
    }

    pub fn devicePoint(self: Geometry, p: Point) ?Point {
        const det = self.dx.x * self.dy.y - self.dx.y * self.dy.x;
        if (!std.math.isFinite(det) or det == 0) return null;
        const x = p.x - self.origin.x;
        const y = p.y - self.origin.y;
        return .{ .x = (x * self.dy.y - y * self.dy.x) / det, .y = (y * self.dx.x - x * self.dx.y) / det };
    }

    fn screenPoint(self: Geometry, x: f64, y: f64) Point {
        return .{ .x = self.origin.x + x * self.dx.x + y * self.dy.x, .y = self.origin.y + x * self.dx.y + y * self.dy.y };
    }

    pub fn frame(self: Geometry, rect: a.Rect) Rect {
        const first = self.screenPoint(rect.x0, rect.y0);
        const last = self.screenPoint(rect.x1, rect.y1);
        const other = self.screenPoint(rect.x1, rect.y0);
        const fourth = self.screenPoint(rect.x0, rect.y1);
        const x = @min(first.x, last.x, other.x, fourth.x);
        const y = @min(first.y, last.y, other.y, fourth.y);
        return .{
            .origin = .{ .x = x, .y = y },
            .size = .{
                .width = @max(first.x, last.x, other.x, fourth.x) - x,
                .height = @max(first.y, last.y, other.y, fourth.y) - y,
            },
        };
    }
};

pub fn contains(rect: a.Rect, p: Point) bool {
    return p.x >= rect.x0 and p.x < rect.x1 and p.y >= rect.y0 and p.y < rect.y1;
}

test "rotated retina geometry includes all corners and inverts the transform" {
    const g: Geometry = .{
        .origin = .{ .x = -40, .y = 700 },
        .dx = .{ .x = 0.5, .y = 0.5 },
        .dy = .{ .x = 0.5, .y = -0.5 },
        .size = .{},
    };
    try std.testing.expectEqual(Rect{ .origin = .{ .x = -40, .y = 690 }, .size = .{ .width = 30, .height = 30 } }, g.frame(.{ .x1 = 40, .y1 = 20 }));
    try std.testing.expectEqual(Point{ .x = 40, .y = 20 }, g.devicePoint(.{ .x = -10, .y = 710 }).?);
}
