//! Windows ABI used by the Zig rewrite of crates/gpui_platform_windows/src/direct_write.rs
//! under Apache-2.0. Interface layouts follow dwrite.h through dwrite_3.h.
//! Gaps cover unused inherited slots. The versioned overloads are distinct slots.
const std = @import("std");

pub const cc: std.builtin.CallingConvention = if (@import("builtin").os.tag == .windows) .winapi else .c;
pub const Guid = std.os.windows.GUID;
pub const iid_unknown = Guid.parse("{00000000-0000-0000-C000-000000000046}");
pub const iid_factory = Guid.parse("{958db99a-be2a-4f09-af7d-65189803d1d3}");
pub const iid_face = Guid.parse("{d37d7598-09be-4222-a236-2081341cc1f2}");
pub const iid_format = Guid.parse("{5f174b49-0d8b-4cfb-8bca-f1cce9d06c67}");
pub const iid_params = Guid.parse("{94413cf4-a6fc-4248-8b50-6674348fcad3}");
pub const iid_collection = Guid.parse("{53585141-d9f8-4095-8321-d73cf6bd116c}");
pub const iid_renderer = Guid.parse("{ef8a8135-5cc6-45fe-8825-c5a0724eb819}");
pub const iid_snap = Guid.parse("{eaf3a2da-ecf4-4d24-b644-b34f6842024b}");
pub const iid_source = Guid.parse("{688e1a58-5094-47c8-adc8-fbcea60ae92b}");
pub const Ptr = *anyopaque;
pub const Wide = [*:0]const u16;
pub const Hr = i32;
pub const no_color: Hr = @bitCast(@as(u32, 0x8898500c));
pub const invalid_arg: Hr = @bitCast(@as(u32, 0x80070057));
pub const null_pointer: Hr = @bitCast(@as(u32, 0x80004003));
pub const not_implemented: Hr = @bitCast(@as(u32, 0x80004001));
pub const failed: Hr = @bitCast(@as(u32, 0x80004005));
const no_interface: Hr = @bitCast(@as(u32, 0x80004002));

extern "dwrite" fn DWriteCreateFactory(u32, *const Guid, *Factory) callconv(cc) Hr;
pub extern "kernel32" fn GetUserDefaultLocaleName([*]u16, i32) callconv(cc) i32;
pub extern "user32" fn SystemParametersInfoW(u32, u32, Ptr, u32) callconv(cc) i32;

pub fn createFactory() !Factory {
    if (@import("builtin").os.tag != .windows) return error.UnsupportedPlatform;
    return out(Factory, DWriteCreateFactory, .{ 0, &iid_factory });
}

pub fn check(hr: Hr) !void {
    if (hr >= 0) return;
    return switch (hr) {
        @as(i32, @bitCast(@as(u32, 0x8007000e))) => error.OutOfMemory,
        @as(i32, @bitCast(@as(u32, 0x88985000))) => error.InvalidFontData,
        @as(i32, @bitCast(@as(u32, 0x88985002))) => error.FontNotFound,
        @as(i32, @bitCast(@as(u32, 0x88985003))) => error.FontFileNotFound,
        @as(i32, @bitCast(@as(u32, 0x88985004))) => error.FontFileAccessDenied,
        no_interface => error.UnsupportedDirectWriteInterface,
        invalid_arg => error.DirectWriteInvalidArgument,
        no_color => error.NoColorGlyph,
        else => error.DirectWriteFailure,
    };
}

/// Extract one non-null result from a successful COM call. Optional results
/// (notably MapCharacters) are handled separately by the caller.
pub fn out(comptime T: type, method: anytype, args: anytype) !T {
    if (@typeInfo(T) == .pointer) {
        var ptr: ?T = null;
        const result: *T = @ptrCast(&ptr);
        try check(@call(.auto, method, args ++ .{result}));
        return ptr orelse error.NullDirectWriteResult;
    }
    var result: T = undefined;
    try check(@call(.auto, method, args ++ .{&result}));
    return result;
}

pub const Unknown = extern struct {
    query: *const fn (Ptr, *const Guid, ?*?Ptr) callconv(cc) Hr,
    add_ref: *const fn (Ptr) callconv(cc) u32,
    release: *const fn (Ptr) callconv(cc) u32,
};

fn unknown(obj: Ptr) *const Unknown {
    const header: *const extern struct { v: *const Unknown } = @ptrCast(@alignCast(obj));
    return header.v;
}

pub fn query(comptime T: type, obj: Ptr, iid: *const Guid) !T {
    var result: ?Ptr = null;
    try check(unknown(obj).query(obj, iid, &result));
    return @ptrCast(@alignCast(result orelse return error.UnsupportedDirectWriteInterface));
}

pub fn retain(obj: anytype) @TypeOf(obj) {
    _ = unknown(obj).add_ref(obj);
    return obj;
}

pub fn release(obj: Ptr) void {
    _ = unknown(obj).release(obj);
}

/// Both callbacks are borrowed synchronously by DirectWrite. The stack owner
/// holds reference one for the whole call. QueryInterface shares the identity
/// of the single inherited interface, including IDWritePixelSnapping.
pub fn callbackUnknown(comptime T: type, comptime interfaces: []const Guid) Unknown {
    const Methods = struct {
        fn queryInterface(ptr: Ptr, iid: *const Guid, output: ?*?Ptr) callconv(cc) Hr {
            const pp = output orelse return null_pointer;
            pp.* = null;
            for (interfaces) |id| {
                if (std.meta.eql(iid.*, id)) {
                    pp.* = retain(ptr);
                    return 0;
                }
            }
            return no_interface;
        }
        fn addRef(ptr: Ptr) callconv(cc) u32 {
            const self: *T = @ptrCast(@alignCast(ptr));
            return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
        }
        fn drop(ptr: Ptr) callconv(cc) u32 {
            const self: *T = @ptrCast(@alignCast(ptr));
            return @atomicRmw(u32, &self.refs, .Sub, 1, .monotonic) - 1;
        }
    };
    return .{ .query = Methods.queryInterface, .add_ref = Methods.addRef, .release = Methods.drop };
}

pub const LogFont = extern struct { dimensions: [5]i32, flags: [8]u8, name: [32]u16 };
pub const Point = extern struct { x: f32, y: f32 };
pub const Matrix = extern struct { m11: f32 = 1, m12: f32 = 0, m21: f32 = 0, m22: f32 = 1, dx: f32 = 0, dy: f32 = 0 };
pub const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const UnicodeRange = extern struct { first: u32, last: u32 };
pub const TextRange = extern struct { start: u32, len: u32 };
pub const Feature = extern struct { tag: u32, parameter: u32 };
pub const Property = extern struct { id: u32, value: Wide, locale: ?Wide = null };
pub const FontMetrics = extern struct {
    em: u16,
    ascent: u16,
    descent: u16,
    gap: i16,
    cap: u16,
    x_height: u16,
    underline: i16,
    thickness: u16,
    strike: i16,
    strike_thickness: u16,
    left: i16,
    top: i16,
    right: i16,
    bottom: i16,
    scripts: [8]i16,
    typographic: i32,
};
pub const GlyphMetrics = extern struct {
    left: i32,
    width: u32,
    right: i32,
    top: i32,
    height: u32,
    bottom: i32,
    vertical_origin: i32,
};
pub const TextMetrics = extern struct {
    left: f32,
    top: f32,
    width: f32,
    full_width: f32,
    height: f32,
    layout_width: f32,
    layout_height: f32,
    depth: u32,
    lines: u32,
};
pub const Hit = extern struct {
    position: u32,
    length: u32,
    left: f32,
    top: f32,
    width: f32,
    height: f32,
    level: u32,
    is_text: i32,
    trimmed: i32,
};
pub const Offset = extern struct { advance: f32 = 0, ascender: f32 = 0 };
pub const GlyphRun = extern struct {
    face: ?Ptr,
    em: f32,
    count: u32,
    indices: ?[*]const u16,
    advances: ?[*]const f32,
    offsets: ?[*]const Offset,
    sideways: i32 = 0,
    level: u32 = 0,
};
pub const Description = extern struct {
    locale: ?Wide,
    string: ?[*]const u16,
    len: u32,
    clusters: ?[*]const u16,
    position: u32,
};
pub const Color = extern struct { r: f32, g: f32, b: f32, a: f32 };
pub const ColorRun = extern struct {
    // The base structure's trailing padding precedes the extension on Win64.
    base: extern struct { run: GlyphRun, description: ?*const Description, x: f32, y: f32, color: Color, palette: u16 },
    format: u32,
    measuring: u32,
};

// IDWriteFactory5 (GetSystemFontCollection and CreateGlyphRunAnalysis from
// Factory3, TranslateColorGlyphRun from Factory4, builder and loader from 5).
pub const Factory = *extern struct {
    v: *const extern struct {
        base: [10]Ptr,
        rendering_params: *const fn (Ptr, *Ptr) callconv(cc) Hr,
        monitor: [2]Ptr,
        register: *const fn (Ptr, Loader) callconv(cc) Hr,
        unregister: *const fn (Ptr, Loader) callconv(cc) Hr,
        format: *const fn (Ptr, Wide, Collection, u32, u32, u32, f32, Wide, *Ptr) callconv(cc) Hr,
        typography: *const fn (Ptr, *Typography) callconv(cc) Hr,
        gdi: Ptr,
        layout: *const fn (Ptr, [*]const u16, u32, Ptr, f32, f32, *Layout) callconv(cc) Hr,
        layout_helpers: [7]Ptr,
        fallback: *const fn (Ptr, *Fallback) callconv(cc) Hr,
        fallback_builder: *const fn (Ptr, *FallbackBuilder) callconv(cc) Hr,
        factory2: [3]Ptr,
        analysis: *const fn (Ptr, *const GlyphRun, ?*const Matrix, u32, u32, u32, u32, f32, f32, *Analysis) callconv(cc) Hr,
        set_helpers: [5]Ptr,
        collection: *const fn (Ptr, Set, *Collection) callconv(cc) Hr,
        system: *const fn (Ptr, i32, *Collection, i32) callconv(cc) Hr,
        queue: Ptr,
        translate: *const fn (Ptr, Point, *const GlyphRun, ?*const Description, u32, u32, ?*const Matrix, u32, *Colors) callconv(cc) Hr,
        origins: [2]Ptr,
        builder: *const fn (Ptr, *Builder) callconv(cc) Hr,
        loader: *const fn (Ptr, *Loader) callconv(cc) Hr,
        remote_loader: Ptr,
        container_type: *const fn (Ptr, [*]const u8, u32) callconv(cc) u32,
        unpack: *const fn (Ptr, u32, [*]const u8, u32, *Stream) callconv(cc) Hr,
    },
};

pub const RenderingParams = *extern struct {
    v: *const extern struct {
        base: Unknown,
        gamma: *const fn (Ptr) callconv(cc) f32,
        contrast: *const fn (Ptr) callconv(cc) f32,
        level: Ptr,
        geometry: *const fn (Ptr) callconv(cc) u32,
        mode: Ptr,
        grayscale_contrast: *const fn (Ptr) callconv(cc) f32,
    },
};
pub const Builder = *extern struct {
    v: *const extern struct {
        base: [5]Ptr,
        add_set: *const fn (Ptr, Set) callconv(cc) Hr,
        create_set: *const fn (Ptr, *Set) callconv(cc) Hr,
        add_file: *const fn (Ptr, File) callconv(cc) Hr,
    },
};
pub const Loader = *extern struct {
    v: *const extern struct {
        base: [4]Ptr,
        memory_file: *const fn (Ptr, Factory, [*]const u8, u32, ?Ptr, *File) callconv(cc) Hr,
    },
};
pub const File = *extern struct {
    v: *const extern struct {
        base: Unknown,
        key: *const fn (Ptr, *?[*]const u8, *u32) callconv(cc) Hr,
        loader: *const fn (Ptr, *FileLoader) callconv(cc) Hr,
    },
};
pub const FileLoader = *extern struct {
    v: *const extern struct {
        base: Unknown,
        stream: *const fn (Ptr, [*]const u8, u32, *Stream) callconv(cc) Hr,
    },
};
pub const Stream = *extern struct {
    v: *const extern struct {
        base: Unknown,
        read: *const fn (Ptr, *?[*]const u8, u64, u64, *?Ptr) callconv(cc) Hr,
        release_fragment: *const fn (Ptr, ?Ptr) callconv(cc) void,
        size: *const fn (Ptr, *u64) callconv(cc) Hr,
    },
};
pub const Collection = *extern struct {
    v: *const extern struct {
        base: Unknown,
        count: *const fn (Ptr) callconv(cc) u32,
        family: *const fn (Ptr, u32, *Family) callconv(cc) Hr,
        find: Ptr,
        from_face: *const fn (Ptr, Face, *Font) callconv(cc) Hr,
        set: *const fn (Ptr, *Set) callconv(cc) Hr,
    },
};
pub const Family = *extern struct {
    v: *const extern struct {
        base: Unknown,
        collection: *const fn (Ptr, *Ptr) callconv(cc) Hr,
        list: [2]Ptr,
        names: *const fn (Ptr, *Localized) callconv(cc) Hr,
    },
};
pub const Localized = *extern struct {
    v: *const extern struct {
        base: Unknown,
        count: *const fn (Ptr) callconv(cc) u32,
        find: *const fn (Ptr, Wide, *u32, *i32) callconv(cc) Hr,
        locale: [2]Ptr,
        length: *const fn (Ptr, u32, *u32) callconv(cc) Hr,
        string: *const fn (Ptr, u32, [*]u16, u32) callconv(cc) Hr,
    },
};
pub const Strings = *extern struct {
    v: *const extern struct {
        base: Unknown,
        count: *const fn (Ptr) callconv(cc) u32,
        locale: [2]Ptr,
        length: *const fn (Ptr, u32, *u32) callconv(cc) Hr,
        string: *const fn (Ptr, u32, [*]u16, u32) callconv(cc) Hr,
    },
};
pub const Set = *extern struct {
    v: *const extern struct {
        base: Unknown,
        count: *const fn (Ptr) callconv(cc) u32,
        reference: *const fn (Ptr, u32, *Reference) callconv(cc) Hr,
        find: [2]Ptr,
        properties: *const fn (Ptr, u32, *Strings) callconv(cc) Hr,
        localized_properties: *const fn (Ptr, u32, Wide, *Strings) callconv(cc) Hr,
        occurrence: [2]Ptr,
        matching: *const fn (Ptr, Wide, u32, u32, u32, *Set) callconv(cc) Hr,
        by_property: *const fn (Ptr, *const Property, u32, *Set) callconv(cc) Hr,
    },
};
pub const Reference = *extern struct {
    v: *const extern struct {
        base: Unknown,
        face: *const fn (Ptr, *Face) callconv(cc) Hr,
        simulated: Ptr,
        equals: *const fn (Ptr, Ptr) callconv(cc) i32,
    },
};
pub const Font = *extern struct {
    v: *const extern struct {
        base: Unknown,
        family: *const fn (Ptr, *Family) callconv(cc) Hr,
        properties: [9]Ptr,
        face: *const fn (Ptr, *Ptr) callconv(cc) Hr,
    },
};
// IDWriteFontFace3
pub const Face = *extern struct {
    v: *const extern struct {
        base: [4]Ptr,
        files: *const fn (Ptr, *u32, ?*File) callconv(cc) Hr,
        index: *const fn (Ptr) callconv(cc) u32,
        properties: [3]Ptr,
        glyph_count: *const fn (Ptr) callconv(cc) u16,
        glyph_metrics: *const fn (Ptr, *const u16, u32, *GlyphMetrics, i32) callconv(cc) Hr,
        glyph_indices: *const fn (Ptr, *const u32, u32, *u16) callconv(cc) Hr,
        table: *const fn (Ptr, u32, *?[*]const u8, *u32, *?Ptr, *i32) callconv(cc) Hr,
        release_table: *const fn (Ptr, ?Ptr) callconv(cc) void,
        gdi: [4]Ptr,
        metrics: *const fn (Ptr, *FontMetrics) callconv(cc) void,
        caret: [2]Ptr,
        ranges: *const fn (Ptr, u32, ?[*]UnicodeRange, *u32) callconv(cc) Hr,
        variants: [13]Ptr,
        reference: *const fn (Ptr, *Reference) callconv(cc) Hr,
        panose: Ptr,
        weight: *const fn (Ptr) callconv(cc) u32,
        stretch: *const fn (Ptr) callconv(cc) u32,
        style: *const fn (Ptr) callconv(cc) u32,
        names: *const fn (Ptr, *Localized) callconv(cc) Hr,
        info: [3]Ptr,
        mode: *const fn (Ptr, f32, f32, f32, ?*const Matrix, i32, u32, u32, ?Ptr, *u32, *u32) callconv(cc) Hr,
    },
};
pub const Typography = *extern struct {
    v: *const extern struct {
        base: Unknown,
        add: *const fn (Ptr, Feature) callconv(cc) Hr,
        count: *const fn (Ptr) callconv(cc) u32,
        feature: *const fn (Ptr, u32, *Feature) callconv(cc) Hr,
    },
};
pub const FallbackBuilder = *extern struct {
    v: *const extern struct {
        base: Unknown,
        mapping: *const fn (Ptr, [*]const UnicodeRange, u32, *const Wide, u32, Collection, ?Wide, ?Wide, f32) callconv(cc) Hr,
        mappings: *const fn (Ptr, Fallback) callconv(cc) Hr,
        create: *const fn (Ptr, *Fallback) callconv(cc) Hr,
    },
};
pub const Fallback = *extern struct {
    v: *const extern struct {
        base: Unknown,
        map: *const fn (Ptr, Ptr, u32, u32, Collection, Wide, u32, u32, u32, *u32, *?Font, *f32) callconv(cc) Hr,
    },
};
pub const Format = *extern struct {
    v: *const extern struct {
        base: [5]Ptr,
        wrap: *const fn (Ptr, u32) callconv(cc) Hr,
        direction: *const fn (Ptr, u32) callconv(cc) Hr,
        flow: Ptr,
        tab: *const fn (Ptr, f32) callconv(cc) Hr,
        properties: [25]Ptr,
        fallback: *const fn (Ptr, Fallback) callconv(cc) Hr,
    },
};
pub const Layout = *extern struct {
    v: *const extern struct {
        base: [28]Ptr,
        max_width: *const fn (Ptr, f32) callconv(cc) Hr,
        max_height: Ptr,
        collection: *const fn (Ptr, Collection, TextRange) callconv(cc) Hr,
        family: *const fn (Ptr, Wide, TextRange) callconv(cc) Hr,
        weight: *const fn (Ptr, u32, TextRange) callconv(cc) Hr,
        style: *const fn (Ptr, u32, TextRange) callconv(cc) Hr,
        stretch: Ptr,
        size: *const fn (Ptr, f32, TextRange) callconv(cc) Hr,
        effects: [4]Ptr,
        typography: *const fn (Ptr, Typography, TextRange) callconv(cc) Hr,
        getters: [17]Ptr,
        draw: *const fn (Ptr, Ptr, Ptr, f32, f32) callconv(cc) Hr,
        lines: Ptr,
        metrics: *const fn (Ptr, *TextMetrics) callconv(cc) Hr,
        other_metrics: [4]Ptr,
        hit: *const fn (Ptr, u32, i32, *f32, *f32, *Hit) callconv(cc) Hr,
    },
};
pub const Analysis = *extern struct {
    v: *const extern struct {
        base: Unknown,
        bounds: *const fn (Ptr, u32, *Rect) callconv(cc) Hr,
        texture: *const fn (Ptr, u32, *const Rect, [*]u8, u32) callconv(cc) Hr,
    },
};
pub const Colors = *extern struct {
    v: *const extern struct {
        base: Unknown,
        next: *const fn (Ptr, *i32) callconv(cc) Hr,
        current_base: Ptr,
        current: *const fn (Ptr, **const ColorRun) callconv(cc) Hr,
    },
};

test "DirectWrite inherited ABI slots and value records" {
    const t = std.testing;
    inline for (.{
        .{ Factory, "loader", 44 }, .{ Factory, "translate", 40 }, .{ Factory, "analysis", 31 },
        .{ Face, "mode", 44 },      .{ Face, "metrics", 18 },      .{ Layout, "draw", 58 },
        .{ Layout, "hit", 65 },     .{ Format, "fallback", 34 },   .{ Set, "matching", 11 },
    }) |entry| {
        const v = std.meta.Child(@FieldType(std.meta.Child(entry[0]), "v"));
        try t.expectEqual(entry[2] * @sizeOf(Ptr), @offsetOf(v, entry[1]));
    }
    try t.expectEqual(92, @sizeOf(LogFont));
    try t.expectEqual(48, @sizeOf(FontMetrics));
    try t.expectEqual(36, @sizeOf(Hit));
    try t.expectEqual(if (@sizeOf(Ptr) == 8) 88 else 64, @offsetOf(ColorRun, "format"));
}
