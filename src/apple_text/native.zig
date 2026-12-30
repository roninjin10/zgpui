//! Apple ABI used by the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/{text_system,open_type}.rs.
//! All supported Apple targets use 64-bit CGFloat and CFIndex. Create, Copy
//! and Retain transfer a reference. Get and array/dictionary lookups borrow.
//! Mutable CF objects are confined to their creator until construction ends.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Ref = *const anyopaque;
pub const Point = extern struct { x: f64, y: f64 };
pub const Size = extern struct { width: f64, height: f64 };
pub const Rect = extern struct { origin: Point, size: Size };
pub const Range = extern struct {
    location: isize = 0,
    length: isize = 0,

    pub fn init(start: usize, len: usize) Range {
        return .{ .location = @intCast(start), .length = @intCast(len) };
    }
};
pub const Setting = extern struct {
    spec: enum(u32) { tab_stops = 4, default_tab_interval = 5 },
    value_size: usize,
    value: Ref,
};

/// Drain temporary Objective-C objects, including on worker threads with
/// no application event loop. All stored objects have independent ownership.
pub extern fn objc_autoreleasePoolPush() *anyopaque;
pub extern fn objc_autoreleasePoolPop(*anyopaque) void;

pub extern fn CFRetain(Ref) Ref;
pub extern fn CFRelease(Ref) void;
pub extern fn CFEqual(Ref, Ref) u8;
pub extern fn CFGetTypeID(Ref) usize;
pub extern fn CFArrayGetTypeID() usize;
pub extern fn CFNumberGetTypeID() usize;
pub extern fn CFStringGetTypeID() usize;
pub extern fn CFDictionaryGetTypeID() usize;
pub extern fn CFURLGetTypeID() usize;
pub extern fn CFDataCreate(?Ref, [*]const u8, isize) ?Ref;
pub extern fn CFDataGetLength(Ref) isize;
pub extern fn CFDataGetBytePtr(Ref) ?[*]const u8;
pub extern fn CFStringCreateWithCharacters(?Ref, [*]const u16, isize) ?Ref;
extern fn CFStringCreateWithBytes(?Ref, [*]const u8, isize, u32, u8) ?Ref;
pub extern fn CFStringGetLength(Ref) isize;
pub extern fn CFStringCreateMutable(?Ref, isize) ?Ref;
pub extern fn CFStringAppendCharacters(Ref, [*]const u16, isize) void;
pub extern fn CFStringNormalize(Ref, isize) void;
pub extern fn CFStringGetCharacterAtIndex(Ref, isize) u16;
extern fn CFStringGetBytes(Ref, Range, u32, u8, u8, ?[*]u8, isize, *isize) isize;
extern fn CFNumberCreate(?Ref, isize, Ref) ?Ref;
pub extern fn CFNumberGetValue(Ref, isize, *anyopaque) u8;
pub extern fn CFArrayGetCount(Ref) isize;
pub extern fn CFArrayGetValueAtIndex(Ref, isize) ?Ref;
pub extern fn CFArrayAppendValue(Ref, Ref) void;
extern fn CFArrayCreateMutable(?Ref, isize, Ref) ?Ref;
extern fn CFDictionaryCreate(?Ref, [*]const Ref, [*]const Ref, isize, Ref, Ref) ?Ref;
pub extern fn CFDictionaryGetValue(Ref, Ref) ?Ref;
pub extern fn CFSetCreate(?Ref, [*]const Ref, isize, Ref) ?Ref;
pub extern fn CFLocaleCopyPreferredLanguages() ?Ref;
pub extern fn CFPreferencesCopyAppValue(Ref, Ref) ?Ref;
pub extern const kCFPreferencesCurrentApplication: Ref;
pub extern fn CFAttributedStringCreate(?Ref, Ref, ?Ref) ?Ref;
pub extern fn CFAttributedStringCreateMutable(?Ref, isize) ?Ref;
pub extern fn CFAttributedStringReplaceString(Ref, Range, Ref) void;
pub extern fn CFAttributedStringSetAttribute(Ref, Range, Ref, Ref) void;
// Only the addresses of these callback structures are passed back to CF.
extern const kCFTypeArrayCallBacks: [5]usize;
extern const kCFTypeDictionaryKeyCallBacks: [6]usize;
extern const kCFTypeDictionaryValueCallBacks: [5]usize;
pub extern const kCFTypeSetCallBacks: [6]usize;

pub extern const kCTFontFamilyNameKey: Ref;
pub extern const kCTFontFullNameKey: Ref;
pub extern const kCTFontPostScriptNameKey: Ref;
pub extern const kCTFontFamilyNameAttribute: Ref;
pub extern const kCTFontTraitsAttribute: Ref;
pub extern const kCTFontFeatureSettingsAttribute: Ref;
pub extern const kCTFontCascadeListAttribute: Ref;
pub extern const kCTFontURLAttribute: Ref;
pub extern const kCTFontVariationAttribute: Ref;
pub extern const kCTFontVariationAxisIdentifierKey: Ref;
pub extern const kCTFontVariationAxisMinimumValueKey: Ref;
pub extern const kCTFontVariationAxisMaximumValueKey: Ref;
pub extern const kCTFontVariationAxisDefaultValueKey: Ref;
pub extern const kCTFontSymbolicTrait: Ref;
pub extern const kCTFontWidthTrait: Ref;
pub extern const kCTFontWeightTrait: Ref;
pub extern const kCTFontSlantTrait: Ref;
pub extern const kCTFontOpenTypeFeatureTag: Ref;
pub extern const kCTFontOpenTypeFeatureValue: Ref;
pub extern const kCTFontAttributeName: Ref;
pub extern const kCTParagraphStyleAttributeName: Ref;
pub extern fn CTFontManagerCreateFontDescriptorsFromData(Ref) ?Ref;
pub extern fn CTFontCollectionCreateFromAvailableFonts(?Ref) ?Ref;
pub extern fn CTFontCollectionCreateMatchingFontDescriptors(Ref) ?Ref;
pub extern fn CTFontDescriptorCreateMatchingFontDescriptors(Ref, ?Ref) ?Ref;
pub extern fn CTFontDescriptorCreateWithAttributes(Ref) ?Ref;
pub extern fn CTFontDescriptorCopyAttribute(Ref, Ref) ?Ref;
pub extern fn CTFontDescriptorGetTypeID() usize;
pub extern fn CTFontCreateWithFontDescriptor(Ref, f64, ?Ref) ?Ref;
pub extern fn CTFontCreateUIFontForLanguage(u32, f64, ?Ref) ?Ref;
pub extern fn CTFontCreateCopyWithAttributes(Ref, f64, ?Ref, ?Ref) ?Ref;
pub extern fn CTFontCreateCopyWithSymbolicTraits(Ref, f64, ?Ref, u32, u32) ?Ref;
pub extern fn CTFontCopyGraphicsFont(Ref, ?*?Ref) ?Ref;
pub extern fn CTFontCreateWithGraphicsFont(Ref, f64, ?Ref, ?Ref) ?Ref;
pub extern fn CGFontRelease(Ref) void;
pub extern fn CTFontCreateForString(Ref, Ref, Range) ?Ref;
pub extern fn CTFontCopyFontDescriptor(Ref) ?Ref;
pub extern fn CTFontCopyDefaultCascadeListForLanguages(Ref, ?Ref) ?Ref;
pub extern fn CTFontCopyName(Ref, Ref) ?Ref;
pub extern fn CTFontCopyTraits(Ref) ?Ref;
pub extern fn CTFontCopyVariationAxes(Ref) ?Ref;
pub extern fn CTFontCopyVariation(Ref) ?Ref;
pub extern fn CTFontCopyAvailableTables(Ref, u32) ?Ref;
pub extern fn CTFontCopyTable(Ref, u32, u32) ?Ref;
pub extern fn CTFontGetTypeID() usize;
pub extern fn CTFontGetSize(Ref) f64;
pub extern fn CTFontGetSymbolicTraits(Ref) u32;
pub extern fn CTFontGetUnitsPerEm(Ref) u32;
pub extern fn CTFontGetAscent(Ref) f64;
pub extern fn CTFontGetDescent(Ref) f64;
pub extern fn CTFontGetLeading(Ref) f64;
pub extern fn CTFontGetUnderlinePosition(Ref) f64;
pub extern fn CTFontGetUnderlineThickness(Ref) f64;
pub extern fn CTFontGetCapHeight(Ref) f64;
pub extern fn CTFontGetXHeight(Ref) f64;
pub extern fn CTFontGetBoundingBox(Ref) Rect;
pub extern fn CTFontGetBoundingRectsForGlyphs(Ref, u32, [*]const u16, ?[*]Rect, isize) Rect;
pub extern fn CTFontGetAdvancesForGlyphs(Ref, u32, [*]const u16, [*]Size, isize) f64;
pub extern fn CTFontGetGlyphsForCharacters(Ref, [*]const u16, [*]u16, isize) bool;
pub extern fn CTFontDrawGlyphs(Ref, [*]const u16, [*]const Point, usize, Ref) void;
pub extern fn CTParagraphStyleCreate([*]const Setting, usize) ?Ref;
pub extern fn CTLineCreateWithAttributedString(Ref) ?Ref;
pub extern fn CTLineGetTypographicBounds(Ref, ?*f64, ?*f64, ?*f64) f64;
pub extern fn CTLineGetGlyphRuns(Ref) Ref;
pub extern fn CTRunGetAttributes(Ref) Ref;
pub extern fn CTRunGetGlyphCount(Ref) isize;
pub extern fn CTRunGetGlyphs(Ref, Range, [*]u16) void;
pub extern fn CTRunGetPositions(Ref, Range, [*]Point) void;
pub extern fn CTRunGetStringIndices(Ref, Range, [*]isize) void;
pub extern fn CTRunGetGlyphsPtr(Ref) ?[*]const u16;
pub extern fn CTRunGetPositionsPtr(Ref) ?[*]const Point;
pub extern fn CTRunGetStringIndicesPtr(Ref) ?[*]const isize;

pub extern fn CGColorSpaceCreateDeviceRGB() ?Ref;
pub extern fn CGColorSpaceRelease(Ref) void;
pub extern fn CGBitmapContextCreate(*anyopaque, usize, usize, usize, usize, ?Ref, u32) ?Ref;
pub extern fn CGContextRelease(Ref) void;
pub extern fn CGContextTranslateCTM(Ref, f64, f64) void;
pub extern fn CGContextScaleCTM(Ref, f64, f64) void;
pub extern fn CGContextSetTextDrawingMode(Ref, i32) void;
pub extern fn CGContextSetAllowsAntialiasing(Ref, bool) void;
pub extern fn CGContextSetShouldAntialias(Ref, bool) void;
pub extern fn CGContextSetAllowsFontSubpixelPositioning(Ref, bool) void;
pub extern fn CGContextSetShouldSubpixelPositionFonts(Ref, bool) void;
pub extern fn CGContextSetAllowsFontSubpixelQuantization(Ref, bool) void;
pub extern fn CGContextSetShouldSubpixelQuantizeFonts(Ref, bool) void;
pub extern fn CGContextSetShouldSmoothFonts(Ref, bool) void;
pub extern fn CGContextSetGrayFillColor(Ref, f64, f64) void;

pub fn release(value: ?Ref) void {
    if (value) |ptr| CFRelease(ptr);
}

pub fn dataBytes(data: Ref) []const u8 {
    const ptr = CFDataGetBytePtr(data) orelse return &.{};
    return ptr[0..@intCast(CFDataGetLength(data))];
}

const utf8 = 0x08000100;
pub fn string(bytes: []const u8) !Ref {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return CFStringCreateWithBytes(null, bytes.ptr, @intCast(bytes.len), utf8, 0) orelse error.OutOfMemory;
}

/// Returns null for malformed or non-string attributes. Embedded NULs are
/// preserved since font names are slices at the platform boundary.
pub fn copyString(a: Allocator, value: Ref) !?[]u8 {
    if (CFGetTypeID(value) != CFStringGetTypeID()) return null;
    const len = CFStringGetLength(value);
    const range = Range{ .length = len };
    var used: isize = 0;
    if (CFStringGetBytes(value, range, utf8, 0, 0, null, 0, &used) != len) return null;
    const bytes = try a.alloc(u8, @intCast(used));
    if (CFStringGetBytes(value, range, utf8, 0, 0, bytes.ptr, used, &used) != len) {
        a.free(bytes);
        return null;
    }
    return bytes;
}

pub fn fontName(a: Allocator, font: Ref, key: Ref) !?[]u8 {
    const name = CTFontCopyName(font, key) orelse return null;
    defer CFRelease(name);
    return copyString(a, name);
}

pub fn number(value: anytype) !Ref {
    const kind = switch (@TypeOf(value)) {
        i32 => 3,
        i64 => 4,
        f64 => 6,
        else => @compileError("unsupported CFNumber type"),
    };
    return CFNumberCreate(null, kind, &value) orelse error.OutOfMemory;
}

pub fn numeric(dict: Ref, key: Ref) ?f64 {
    const value = CFDictionaryGetValue(dict, key) orelse return null;
    if (CFGetTypeID(value) != CFNumberGetTypeID()) return null;
    var result: f64 = undefined;
    if (CFNumberGetValue(value, 6, &result) == 0) return null;
    return result;
}

pub fn dictionary(keys: []const Ref, values: []const Ref) !Ref {
    std.debug.assert(keys.len == values.len);
    return CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse error.OutOfMemory;
}

pub fn array() !Ref {
    return CFArrayCreateMutable(null, 0, &kCFTypeArrayCallBacks) orelse error.OutOfMemory;
}

pub fn count(list: Ref) usize {
    return @intCast(CFArrayGetCount(list));
}

pub fn at(list: Ref, index: usize) Ref {
    return CFArrayGetValueAtIndex(list, @intCast(index)).?;
}

pub fn descriptor(keys: []const Ref, values: []const Ref) !Ref {
    const attrs = try dictionary(keys, values);
    defer CFRelease(attrs);
    return CTFontDescriptorCreateWithAttributes(attrs) orelse error.OutOfMemory;
}

pub fn lineWidth(line: Ref) f64 {
    return CTLineGetTypographicBounds(line, null, null, null);
}
