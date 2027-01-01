//! In-process AppKit fixtures for the Apache-2.0 Zig rewrite of
//! zed-industries/gpui crates/gpui_platform_macos/src/events.rs.
//! These objects are never posted to an event queue or attached to a window.

const ns = @import("native.zig");
const Object = ns.Object;
const Selector = ns.Selector;
const Point = ns.Point;

pub fn string(text: [:0]const u8) Object {
    const create: *const fn (Object, Selector, [*:0]const u8) callconv(.c) Object = @ptrCast(&ns.objc_msgSend);
    return create(ns.objc_getClass("NSString").?, ns.sel_registerName("stringWithUTF8String:"), text);
}

pub fn key(kind: usize, flags: usize, chars: [:0]const u8, repeat: bool, code: u16) !Object {
    return keyWithText(kind, flags, string(chars), repeat, code);
}

pub fn keyWithText(kind: usize, flags: usize, text: Object, repeat: bool, code: u16) !Object {
    const create: *const fn (Object, Selector, usize, Point, usize, f64, isize, ?Object, Object, Object, bool, u16) callconv(.c) ?Object = @ptrCast(&ns.objc_msgSend);
    const sel = ns.sel_registerName("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:");
    return create(ns.objc_getClass("NSEvent").?, sel, kind, .{ .x = 0, .y = 0 }, flags, 0, 0, null, text, text, repeat, code) orelse error.NoKeyEvent;
}

pub fn mouse(kind: usize, flags: usize, position: Point, count: isize) !Object {
    const create: *const fn (Object, Selector, usize, Point, usize, f64, isize, ?Object, isize, isize, f32) callconv(.c) ?Object = @ptrCast(&ns.objc_msgSend);
    const sel = ns.sel_registerName("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:");
    return create(ns.objc_getClass("NSEvent").?, sel, kind, position, flags, 0, 0, null, 1, count, 0.5) orelse error.NoMouseEvent;
}

pub fn crossing(kind: usize, flags: usize, position: Point) !Object {
    const create: *const fn (Object, Selector, usize, Point, usize, f64, isize, ?Object, isize, isize, ?Object) callconv(.c) ?Object = @ptrCast(&ns.objc_msgSend);
    const sel = ns.sel_registerName("enterExitEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:trackingNumber:userData:");
    return create(ns.objc_getClass("NSEvent").?, sel, kind, position, flags, 0, 0, null, 1, 2, null) orelse error.NoCrossingEvent;
}

extern fn CGEventCreateMouseEvent(source: ?Object, kind: u32, point: Point, button: u32) ?Object;
extern fn CGEventCreateScrollWheelEvent2(source: ?Object, units: u32, count: u32, y: i32, x: i32, z: i32) ?Object;
extern fn CGEventSetIntegerValueField(event: Object, field: u32, value: i64) void;
extern fn CGEventSetFlags(event: Object, flags: u64) void;

fn fromCGEvent(event: Object) !Object {
    const create: *const fn (Object, Selector, Object) callconv(.c) ?Object = @ptrCast(&ns.objc_msgSend);
    return create(ns.objc_getClass("NSEvent").?, ns.sel_registerName("eventWithCGEvent:"), event) orelse error.NoNSEvent;
}

pub fn cgMouse(kind: u32, button: u32, flags: u64) !Object {
    const cg = CGEventCreateMouseEvent(null, kind, .{ .x = 12, .y = 24 }, button) orelse return error.NoCGEvent;
    defer ns.CFRelease(cg);
    CGEventSetIntegerValueField(cg, 1, 3); // kCGMouseEventClickState
    CGEventSetIntegerValueField(cg, 3, button); // kCGMouseEventButtonNumber
    CGEventSetFlags(cg, flags);
    return fromCGEvent(cg);
}

pub fn wheel(precise: bool, x: i32, y: i32) !Object {
    const cg = CGEventCreateScrollWheelEvent2(null, @intFromBool(!precise), 2, y, x, 0) orelse return error.NoCGEvent;
    defer ns.CFRelease(cg);
    return fromCGEvent(cg);
}

extern fn objc_allocateClassPair(super: Object, name: [*:0]const u8, extra: usize) ?Object;
extern fn objc_registerClassPair(cls: Object) void;
extern fn objc_disposeClassPair(cls: Object) void;
extern fn class_addMethod(cls: Object, selector: Selector, imp: *const anyopaque, types: [*:0]const u8) bool;
extern fn class_getInstanceMethod(cls: Object, selector: Selector) ?Object;
extern fn method_getTypeEncoding(method: Object) [*:0]const u8;
extern fn class_createInstance(cls: Object, extra_bytes: usize) ?Object;
extern fn object_getIndexedIvars(obj: Object) *usize;
extern fn object_dispose(obj: Object) ?Object;

/// AppKit provides no public NSEvent factories for pressure, swipe or pinch.
/// Exercise the same objc_msgSend path using an isolated receiver whose
/// selectors and method encodings are checked against the live NSEvent class.
pub const GestureReceiver = struct {
    class: Object,
    object: Object,

    pub fn init() !GestureReceiver {
        const class = objc_allocateClassPair(ns.objc_getClass("NSObject").?, "ZGPUIEventConversionTestReceiver", 0) orelse return error.NoClass;
        errdefer objc_disposeClassPair(class);
        try add(class, "type", &kind, 'Q');
        try add(class, "modifierFlags", &flags, 'Q');
        try add(class, "locationInWindow", &location, '{');
        try add(class, "stage", &stage, 'q');
        try add(class, "pressure", &pressure, 'f');
        try add(class, "phase", &phase, 'Q');
        try add(class, "magnification", &delta, 'd');
        try add(class, "deltaX", &delta, 'd');
        objc_registerClassPair(class);
        const object = class_createInstance(class, @sizeOf(usize)) orelse return error.NoInstance;
        return .{ .class = class, .object = object };
    }

    pub fn deinit(self: *GestureReceiver) void {
        _ = object_dispose(self.object);
        objc_disposeClassPair(self.class);
        self.* = undefined;
    }

    pub fn event(self: GestureReceiver, value: usize) Object {
        object_getIndexedIvars(self.object).* = value;
        return self.object;
    }

    fn add(class: Object, name: [:0]const u8, imp: *const anyopaque, encoding: u8) !void {
        const selector = ns.sel_registerName(name);
        const method = class_getInstanceMethod(ns.objc_getClass("NSEvent").?, selector) orelse return error.MissingNSEventMethod;
        const types = method_getTypeEncoding(method);
        if (types[0] != encoding) return error.UnexpectedReturnType;
        if (!class_addMethod(class, selector, imp, types)) return error.MethodRegistrationFailed;
    }

    fn kind(obj: Object, _: Selector) callconv(.c) usize {
        return object_getIndexedIvars(obj).*;
    }
    fn flags(_: Object, _: Selector) callconv(.c) usize {
        return 1 << 19;
    }
    fn location(_: Object, _: Selector) callconv(.c) Point {
        return .{ .x = -1.5, .y = 11.25 };
    }
    fn stage(_: Object, _: Selector) callconv(.c) isize {
        return 2;
    }
    fn pressure(_: Object, _: Selector) callconv(.c) f32 {
        return 0.625;
    }
    fn phase(_: Object, _: Selector) callconv(.c) usize {
        return 8;
    }
    fn delta(_: Object, _: Selector) callconv(.c) f64 {
        return -0.125;
    }
};
