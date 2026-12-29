//! Security and Core Foundation ABI for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/keychain.rs. Only Create and Copy return
//! owned references. Exported constants and dictionary lookups are borrowed.

pub const Ref = *const anyopaque;
const Range = extern struct { location: isize, length: isize };
const utf8 = 0x08000100;

pub extern const kSecClass: Ref;
pub extern const kSecClassGenericPassword: Ref;
pub extern const kSecClassInternetPassword: Ref;
pub extern const kSecAttrService: Ref;
pub extern const kSecAttrServer: Ref;
pub extern const kSecAttrAccount: Ref;
pub extern const kSecValueData: Ref;
pub extern const kSecReturnAttributes: Ref;
pub extern const kSecReturnData: Ref;
pub extern const kCFBooleanTrue: ?Ref;

pub extern fn SecItemUpdate(query: Ref, attributes: Ref) i32;
pub extern fn SecItemAdd(attributes: Ref, result: ?*?Ref) i32;
pub extern fn SecItemCopyMatching(query: Ref, result: *?Ref) i32;
pub extern fn SecItemDelete(query: Ref) i32;

pub extern fn CFRelease(Ref) void;
pub extern fn CFGetTypeID(Ref) usize;
pub extern fn CFDictionaryGetTypeID() usize;
pub extern fn CFStringGetTypeID() usize;
pub extern fn CFDataGetTypeID() usize;
pub extern fn CFDictionaryGetValue(Ref, Ref) ?Ref;
pub extern fn CFDataGetLength(Ref) isize;
pub extern fn CFDataGetBytePtr(Ref) ?[*]const u8;
pub extern fn CFStringGetLength(Ref) isize;
extern fn CFStringGetBytes(Ref, Range, u32, u8, u8, ?[*]u8, isize, *isize) isize;
extern fn CFStringCreateWithBytes(?Ref, [*]const u8, isize, u32, u8) ?Ref;
extern fn CFDataCreate(?Ref, [*]const u8, isize) ?Ref;
extern fn CFDictionaryCreate(?Ref, [*]const Ref, [*]const Ref, isize, Ref, Ref) ?Ref;

// Only the addresses of these callback structures are passed back to CF.
extern const kCFTypeDictionaryKeyCallBacks: [6]usize;
extern const kCFTypeDictionaryValueCallBacks: [5]usize;

pub fn string(bytes: []const u8) ?Ref {
    return CFStringCreateWithBytes(null, inputPtr(bytes), @intCast(bytes.len), utf8, 0);
}

pub fn data(bytes: []const u8) ?Ref {
    return CFDataCreate(null, inputPtr(bytes), @intCast(bytes.len));
}

fn inputPtr(bytes: []const u8) [*]const u8 {
    // A zero-length Zig slice need not carry a valid pointer for C.
    return if (bytes.len == 0) "".ptr else bytes.ptr;
}

pub fn dictionary(keys: []const Ref, values: []const Ref) ?Ref {
    return CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

/// Returns the number of UTF-16 units converted. A null buffer measures
/// UTF-8 bytes without a terminator, preserving embedded zeroes and the BOM.
pub fn getBytes(value: Ref, units: isize, buffer: ?[]u8, used: *isize) isize {
    const range = Range{ .location = 0, .length = units };
    return CFStringGetBytes(value, range, utf8, 0, 0, if (buffer) |b| b.ptr else null, if (buffer) |b| @intCast(b.len) else 0, used);
}
