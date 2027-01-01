//! Native ABI for the Zig rewrite of zed-industries/gpui
//! crates/gpui_platform_macos/src/{events,keyboard,platform}.rs under Apache-2.0.
//! The signatures follow the macOS SDK, including UInt8 for LMGetKbdType.
//! Objective-C calls use the method's fixed ABI even on Apple Silicon.

pub const Object = *anyopaque;
pub const Selector = *opaque {};
pub const Point = extern struct { x: f64, y: f64 };

pub extern fn objc_msgSend() void;
pub extern fn objc_getClass(name: [*:0]const u8) ?Object;
pub extern fn sel_registerName(name: [*:0]const u8) Selector;
pub extern fn objc_autoreleasePoolPush() Object;
pub extern fn objc_autoreleasePoolPop(pool: Object) void;
extern fn pthread_main_np() c_int;

pub fn onMainThread() bool {
    return pthread_main_np() != 0;
}

/// Invoke a parameterless getter on a borrowed object.
pub fn get(comptime Result: type, object: Object, comptime name: [:0]const u8) Result {
    const send: *const fn (Object, Selector) callconv(.c) Result = @ptrCast(&objc_msgSend);
    return send(object, sel_registerName(name));
}

/// Preserve embedded NULs so the key parser sees every control character.
/// The UTF-8 bytes are borrowed within the current autorelease pool.
pub fn utf8(string: ?Object) []const u8 {
    const value = string orelse return "";
    const ptr = get(?[*]const u8, value, "UTF8String") orelse return "";
    const length: *const fn (Object, Selector, usize) callconv(.c) usize = @ptrCast(&objc_msgSend);
    const utf8_encoding = 4; // NSUTF8StringEncoding
    return ptr[0..length(value, sel_registerName("lengthOfBytesUsingEncoding:"), utf8_encoding)];
}

pub extern fn CFRelease(object: Object) void;
pub extern fn CFEqual(a: Object, b: Object) u8;
pub extern fn CFBooleanGetValue(value: Object) u8;
pub extern fn CFDataGetBytePtr(data: Object) ?[*]const u8;
pub extern fn CFDataGetLength(data: Object) isize;

pub extern fn TISCopyCurrentKeyboardLayoutInputSource() ?Object;
pub extern fn TISCopyCurrentKeyboardInputSource() ?Object;
pub extern fn TISGetInputSourceProperty(source: Object, property_key: Object) ?Object;
pub extern const kTISPropertyUnicodeKeyLayoutData: Object;
pub extern const kTISPropertyInputSourceID: Object;
pub extern const kTISPropertyLocalizedName: Object;
pub extern const kTISPropertyInputSourceIsASCIICapable: Object;
pub extern const kTISPropertyInputSourceType: Object;
pub extern const kTISTypeKeyboardInputMode: Object;
pub extern fn LMGetKbdType() u8;
pub extern fn UCKeyTranslate(
    layout: [*]const u8,
    code: u16,
    action: u16,
    modifiers: u32,
    keyboard_type: u32,
    options: u32,
    dead_key_state: *u32,
    max_length: usize,
    actual_length: *usize,
    characters: [*]u16,
) i32;

pub extern const NSTextInputContextKeyboardSelectionDidChangeNotification: Object;
pub extern fn CFNotificationCenterGetLocalCenter() Object;
pub extern fn CFNotificationCenterAddObserver(
    center: Object,
    observer: Object,
    callback: *const fn (Object, Object, ?Object, ?Object, ?Object) callconv(.c) void,
    name: Object,
    object: ?Object,
    suspension_behavior: isize,
) void;
pub extern fn CFNotificationCenterRemoveObserver(center: Object, observer: Object, name: Object, object: ?Object) void;
