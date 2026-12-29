//! Apple SDK declarations for the Apache-2.0 Zig rewrite of GPUI's
//! crates/gpui/src/assets/image_adapter.rs and crates/gpui_platform_macos/src/pasteboard.rs.
//! The Core Foundation create/copy rule applies throughout. Getters borrow.

const std = @import("std");

pub const Ref = *const anyopaque;
pub const String = *const opaque {};
pub const Array = *const opaque {};
pub const Dictionary = *const opaque {};
pub const Data = *opaque {};
pub const Source = *opaque {};
pub const Destination = *opaque {};
pub const Image = *opaque {};
pub const ColorSpace = *opaque {};
pub const Provider = *opaque {};
pub const Context = *opaque {};
pub const Scalar = if (@sizeOf(usize) == 8) f64 else f32;
pub const Rect = extern struct { x: Scalar = 0, y: Scalar = 0, width: Scalar, height: Scalar };
pub const Transform = extern struct { a: Scalar, b: Scalar, c: Scalar, d: Scalar, tx: Scalar, ty: Scalar };

pub extern fn CFRelease(Ref) void;
pub extern fn CFRetain(Ref) Ref;
pub extern fn CFEqual(Ref, Ref) u8;
extern fn CFGetTypeID(Ref) usize;
pub extern fn CFDataCreate(?Ref, [*]const u8, isize) ?Data;
pub extern fn CFDataCreateMutable(?Ref, isize) ?Data;
pub extern fn CFDataAppendBytes(Data, [*]const u8, isize) void;
pub extern fn CFDataReplaceBytes(Data, Range, [*]const u8, isize) void;
pub extern fn CFDataGetLength(Data) isize;
pub extern fn CFDataGetBytePtr(Data) ?[*]const u8;
pub extern fn CFArrayGetCount(Array) isize;
pub extern fn CFArrayGetValueAtIndex(Array, isize) Ref;
extern fn CFArrayGetTypeID() usize;
extern fn CFDictionaryGetTypeID() usize;
pub extern fn CFDictionaryGetValue(Dictionary, Ref) ?Ref;
extern fn CFDictionaryCreate(?Ref, [*]const Ref, [*]const Ref, isize, Ref, Ref) ?Dictionary;
extern const kCFTypeDictionaryKeyCallBacks: [6]usize;
extern const kCFTypeDictionaryValueCallBacks: [5]usize;
pub extern const kCFBooleanFalse: Ref;
pub extern const kCFBooleanTrue: Ref;
extern fn CFNumberGetTypeID() usize;
extern fn CFNumberGetValue(Ref, isize, *anyopaque) u8;
extern fn CFNumberCreate(?Ref, isize, Ref) ?Ref;
extern fn CFStringCreateWithBytes(?Ref, [*]const u8, isize, u32, u8) ?String;
extern fn CFStringGetLength(String) isize;
pub const Range = extern struct { location: isize, length: isize };
extern fn CFStringGetBytes(String, Range, u32, u8, u8, [*]u8, isize, *isize) isize;
const utf8 = 0x08000100;

pub fn string(bytes: []const u8) !String {
    if (bytes.len > std.math.maxInt(isize) or !std.unicode.utf8ValidateSlice(bytes))
        return error.InvalidUtf8;
    return CFStringCreateWithBytes(null, bytes.ptr, @intCast(bytes.len), utf8, 0) orelse error.OutOfMemory;
}

/// Fails closed on truncation or an invalid Unicode sequence, including for
/// identifiers containing a NUL that a C-string conversion would silently trim.
pub fn toUtf8(value: String, buffer: []u8) ?[]const u8 {
    const len = CFStringGetLength(value);
    var used: isize = 0;
    if (CFStringGetBytes(value, .{ .location = 0, .length = len }, utf8, 0, 0, buffer.ptr, @intCast(buffer.len), &used) != len)
        return null;
    return buffer[0..@intCast(used)];
}

pub fn dictionary(keys: []const Ref, values: []const Ref) !Dictionary {
    std.debug.assert(keys.len == values.len);
    return CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse error.OutOfMemory;
}

pub fn getDict(parent: ?Dictionary, key: String) ?Dictionary {
    const value = CFDictionaryGetValue(parent orelse return null, key) orelse return null;
    return if (CFGetTypeID(value) == CFDictionaryGetTypeID()) @ptrCast(value) else null;
}

pub fn getArray(parent: Dictionary, key: String) ?Array {
    const value = CFDictionaryGetValue(parent, key) orelse return null;
    return if (CFGetTypeID(value) == CFArrayGetTypeID()) @ptrCast(value) else null;
}

fn numberType(comptime T: type) isize {
    return switch (T) {
        i64 => 4, // kCFNumberSInt64Type
        f64 => 6, // kCFNumberFloat64Type
        else => @compileError("unsupported CFNumber type"),
    };
}

pub fn number(value: anytype) !Ref {
    return CFNumberCreate(null, numberType(@TypeOf(value)), &value) orelse error.OutOfMemory;
}

pub fn getNumber(comptime T: type, parent: ?Dictionary, key: String) ?T {
    const value = CFDictionaryGetValue(parent orelse return null, key) orelse return null;
    if (CFGetTypeID(value) != CFNumberGetTypeID()) return null;
    var result: T = undefined;
    if (CFNumberGetValue(value, numberType(T), &result) == 0) return null;
    return result;
}

// UTType and its NSString/NSDictionary results are autoreleased. Bound their
// lifetimes even on worker threads without an ambient autorelease pool.
pub extern fn objc_autoreleasePoolPush() *anyopaque;
pub extern fn objc_autoreleasePoolPop(*anyopaque) void;
extern fn objc_getClass([*:0]const u8) ?Ref;
extern fn sel_registerName([*:0]const u8) Ref;
extern fn objc_msgSend() void;
pub extern const UTTagClassFilenameExtension: String;
pub extern const UTTagClassMIMEType: String;

pub fn utType(selector: [*:0]const u8, value: String) ?Ref {
    const send: *const fn (Ref, Ref, String) callconv(.c) ?Ref = @ptrCast(&objc_msgSend);
    return send(objc_getClass("UTType") orelse return null, sel_registerName(selector), value);
}

pub fn property(comptime T: type, object: Ref, selector: [*:0]const u8) T {
    const send: *const fn (Ref, Ref) callconv(.c) T = @ptrCast(&objc_msgSend);
    return send(object, sel_registerName(selector));
}

pub extern fn CGImageSourceCopyTypeIdentifiers() ?Array;
pub extern fn CGImageSourceCreateWithData(Data, ?Dictionary) ?Source;
pub extern fn CGImageSourceGetType(Source) ?String;
pub extern fn CGImageSourceGetCount(Source) usize;
pub extern fn CGImageSourceGetPrimaryImageIndex(Source) usize;
pub extern fn CGImageSourceCopyProperties(Source, ?Dictionary) ?Dictionary;
pub extern fn CGImageSourceCopyPropertiesAtIndex(Source, usize, ?Dictionary) ?Dictionary;
pub extern fn CGImageSourceCreateImageAtIndex(Source, usize, ?Dictionary) ?Image;
pub extern fn CGImageSourceGetStatusAtIndex(Source, usize) i32;
pub extern const kCGImageSourceTypeIdentifierHint: String;
pub extern const kCGImageSourceShouldCache: String;
pub extern const kCGImagePropertyPixelWidth: String;
pub extern const kCGImagePropertyPixelHeight: String;
pub extern const kCGImagePropertyDepth: String;
pub extern const kCGImagePropertyColorModel: String;
pub extern const kCGImagePropertyColorModelGray: String;
pub extern const kCGImagePropertyColorModelCMYK: String;
pub extern const kCGImagePropertyHasAlpha: String;
pub extern const kCGImagePropertyOrientation: String;
pub extern const kCGImagePropertyGIFDictionary: String;
pub extern const kCGImagePropertyPNGDictionary: String;
pub extern const kCGImagePropertyWebPDictionary: String;
pub extern const kCGImagePropertyHEICSDictionary: String;
pub extern const kCGImagePropertyGIFLoopCount: String;
pub extern const kCGImagePropertyGIFDelayTime: String;
pub extern const kCGImagePropertyGIFUnclampedDelayTime: String;
pub extern const kCGImagePropertyGIFCanvasPixelWidth: String;
pub extern const kCGImagePropertyGIFCanvasPixelHeight: String;

pub extern fn CGImageDestinationCopyTypeIdentifiers() ?Array;
pub extern fn CGImageDestinationCreateWithData(Data, String, usize, ?Dictionary) ?Destination;
pub extern fn CGImageDestinationSetProperties(Destination, Dictionary) void;
pub extern fn CGImageDestinationAddImage(Destination, Image, ?Dictionary) void;
pub extern fn CGImageDestinationFinalize(Destination) bool;
pub extern const kCGImageDestinationLossyCompressionQuality: String;

pub extern const kCGColorSpaceSRGB: String;
pub extern fn CGColorSpaceCreateWithName(String) ?ColorSpace;
pub extern fn CGColorSpaceGetName(ColorSpace) ?String;
pub extern fn CGColorSpaceRelease(ColorSpace) void;
pub extern fn CGImageGetWidth(Image) usize;
pub extern fn CGImageGetHeight(Image) usize;
pub extern fn CGImageGetBitsPerPixel(Image) usize;
pub extern fn CGImageGetBitsPerComponent(Image) usize;
pub extern fn CGImageGetBytesPerRow(Image) usize;
pub extern fn CGImageGetBitmapInfo(Image) u32;
pub extern fn CGImageGetColorSpace(Image) ?ColorSpace;
pub extern fn CGImageGetDecode(Image) ?[*]const Scalar;
pub extern fn CGImageGetDataProvider(Image) ?Provider;
pub extern fn CGDataProviderCopyData(Provider) ?Data;
pub extern fn CGDataProviderCreateWithCFData(Data) ?Provider;
pub extern fn CGDataProviderRelease(Provider) void;
pub extern fn CGImageCreate(usize, usize, usize, usize, usize, ColorSpace, u32, Provider, ?[*]const Scalar, bool, i32) ?Image;
pub extern fn CGImageRelease(Image) void;
pub extern fn CGBitmapContextCreate(*anyopaque, usize, usize, usize, usize, ColorSpace, u32) ?Context;
pub extern fn CGContextConcatCTM(Context, Transform) void;
pub extern fn CGContextSetBlendMode(Context, i32) void;
pub extern fn CGContextDrawImage(Context, Rect, Image) void;
pub extern fn CGContextRelease(Context) void;
