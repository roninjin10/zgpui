//! Native ABI for the Apache-2.0 Zig rewrite of gpui_renderer_wgpu/src/cosmic_text_system.rs.
//! Only public record prefixes are accessed. FreeType owns every Face and Slot.
//! No C headers or target sysroot are needed to type-check the Linux backend.
const std = @import("std");
const builtin = @import("builtin");

pub fn tag(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .big);
}

pub const Vector = extern struct { x: c_long, y: c_long };
const Generic = extern struct { data: ?*anyopaque, finalizer: ?*anyopaque };
const Strike = extern struct { height: i16, width: i16, size: c_long, x_ppem: c_long, y_ppem: c_long };
pub const Bitmap = extern struct {
    rows: u32,
    width: u32,
    pitch: c_int,
    buffer: ?[*]const u8,
    num_grays: u16,
    pixel_mode: u8,
    palette_mode: u8,
    palette: ?*anyopaque,
};

pub const Slot = extern struct {
    library: *anyopaque,
    face: *Face,
    next: ?*Slot,
    glyph_index: c_uint,
    generic: Generic,
    metrics: extern struct {
        width: c_long,
        height: c_long,
        bearing_x: c_long,
        bearing_y: c_long,
        advance: c_long,
        vertical: [3]c_long,
    },
    linear_hori: c_long,
    linear_vert: c_long,
    advance: Vector,
    format: u32,
    bitmap: Bitmap,
    bitmap_left: c_int,
    bitmap_top: c_int,
};

pub const Face = extern struct {
    num_faces: c_long,
    index: c_long,
    flags: c_long,
    style_flags: c_long,
    num_glyphs: c_long,
    family_name: ?[*:0]const u8,
    style_name: ?[*:0]const u8,
    strike_count: c_int,
    strikes: [*c]const Strike,
    num_charmaps: c_int,
    charmaps: ?*anyopaque,
    generic: Generic,
    bbox: [4]c_long,
    units: u16,
    ascender: i16,
    descender: i16,
    height: i16,
    max_advance_width: i16,
    max_advance_height: i16,
    underline_position: i16,
    underline_thickness: i16,
    glyph: *Slot,
};

pub const LayerIterator = extern struct { num_layers: c_uint = 0, layer: c_uint = 0, p: ?*anyopaque = null };
pub const Library = *opaque {};
pub const FreeType = struct {
    Init_FreeType: *const fn (*Library) callconv(.c) c_int,
    Done_FreeType: *const fn (Library) callconv(.c) c_int,
    New_Memory_Face: *const fn (Library, [*]const u8, c_long, c_long, **Face) callconv(.c) c_int,
    Done_Face: *const fn (*Face) callconv(.c) c_int,
    Get_Postscript_Name: *const fn (*Face) callconv(.c) ?[*:0]const u8,
    Set_Var_Blend_Coordinates: *const fn (*Face, c_uint, [*]const c_long) callconv(.c) c_int,
    Get_Color_Glyph_Layer: *const fn (*Face, c_uint, *c_uint, *c_uint, *LayerIterator) callconv(.c) u8,
    Select_Size: *const fn (*Face, c_int) callconv(.c) c_int,
    Set_Char_Size: *const fn (*Face, c_long, c_long, c_uint, c_uint) callconv(.c) c_int,
    Set_Transform: *const fn (*Face, ?*const [4]c_long, ?*const Vector) callconv(.c) void,
    Load_Glyph: *const fn (*Face, c_uint, i32) callconv(.c) c_int,
    Render_Glyph: *const fn (*Slot, c_int) callconv(.c) c_int,
};

pub const HbFace = *opaque {};
pub const HbFont = *opaque {};
pub const Buffer = *opaque {};
const Blob = *opaque {};
const Unicode = *opaque {};
pub const Language = *opaque {};
const Name = extern struct { name_id: u32, private: u32, language: ?Language };
pub const Feature = extern struct { tag: u32, value: u32, start: u32 = 0, end: u32 = 0xffffffff };
pub const Variation = extern struct { tag: u32, value: f32 };
const Info = extern struct { codepoint: u32, mask: u32, cluster: u32, private: [2]u32 };
const Position = extern struct { x_advance: i32, y_advance: i32, x_offset: i32, y_offset: i32, private: u32 };

pub const GlyphExtents = extern struct {
    x_bearing: i32,
    y_bearing: i32,
    width: i32,
    height: i32,
};

pub const HarfBuzz = struct {
    font_get_glyph_extents: *const fn (HbFont, u32, *GlyphExtents) callconv(.c) c_int,
    blob_create: *const fn ([*]const u8, u32, c_int, ?*anyopaque, ?*const fn (?*anyopaque) callconv(.c) void) callconv(.c) Blob,
    blob_destroy: *const fn (Blob) callconv(.c) void,
    face_create: *const fn (Blob, u32) callconv(.c) HbFace,
    face_destroy: *const fn (HbFace) callconv(.c) void,
    face_get_glyph_count: *const fn (HbFace) callconv(.c) u32,
    face_get_upem: *const fn (HbFace) callconv(.c) u32,
    ot_name_list_names: *const fn (HbFace, *u32) callconv(.c) [*c]const Name,
    ot_name_get_utf8: *const fn (HbFace, u32, Language, *u32, ?[*]u8) callconv(.c) u32,
    language_from_string: *const fn ([*]const u8, c_int) callconv(.c) ?Language,
    language_to_string: *const fn (Language) callconv(.c) [*:0]const u8,
    ot_metrics_get_position: *const fn (HbFont, u32, *i32) callconv(.c) c_int,
    font_create: *const fn (HbFace) callconv(.c) HbFont,
    font_get_empty: *const fn () callconv(.c) HbFont,
    font_destroy: *const fn (HbFont) callconv(.c) void,
    ot_font_set_funcs: *const fn (HbFont) callconv(.c) void,
    font_set_variations: *const fn (HbFont, [*]const Variation, u32) callconv(.c) void,
    font_get_var_coords_normalized: *const fn (HbFont, *u32) callconv(.c) [*c]const i32,
    font_get_nominal_glyph: *const fn (HbFont, u32, *u32) callconv(.c) c_int,
    font_get_glyph_h_advance: *const fn (HbFont, u32) callconv(.c) i32,
    font_get_glyph_v_advance: *const fn (HbFont, u32) callconv(.c) i32,
    unicode_funcs_get_default: *const fn () callconv(.c) Unicode,
    unicode_script: *const fn (Unicode, u32) callconv(.c) u32,
    buffer_create: *const fn () callconv(.c) Buffer,
    buffer_destroy: *const fn (Buffer) callconv(.c) void,
    buffer_reset: *const fn (Buffer) callconv(.c) void,
    buffer_allocation_successful: *const fn (Buffer) callconv(.c) c_int,
    buffer_set_direction: *const fn (Buffer, c_int) callconv(.c) void,
    buffer_set_script: *const fn (Buffer, u32) callconv(.c) void,
    buffer_set_language: *const fn (Buffer, Language) callconv(.c) void,
    buffer_guess_segment_properties: *const fn (Buffer) callconv(.c) void,
    buffer_add_utf8: *const fn (Buffer, [*]const u8, c_int, u32, c_int) callconv(.c) void,
    buffer_get_glyph_infos: *const fn (Buffer, *u32) callconv(.c) [*c]const Info,
    buffer_get_glyph_positions: *const fn (Buffer, *u32) callconv(.c) [*c]const Position,
    shape_full: *const fn (HbFont, Buffer, [*]const Feature, u32, ?[*]const ?[*:0]const u8) callconv(.c) c_int,
};

pub const FriBidi = struct {
    get_bidi_types: *const fn ([*]const u32, c_int, [*]u32) callconv(.c) void,
    get_bracket_types: *const fn ([*]const u32, c_int, [*]const u32, [*]u32) callconv(.c) void,
    get_par_embedding_levels_ex: *const fn ([*]const u32, [*]const u32, c_int, *u32, [*]i8) callconv(.c) i8,
    reorder_line: *const fn (u32, [*]const u32, c_int, c_int, u32, [*]i8, ?[*]u32, ?[*]c_int) callconv(.c) i8,
};

pub const Config = *opaque {};
pub const Pattern = *opaque {};
pub const CharSet = *opaque {};
pub const FontSet = extern struct {
    count: c_int,
    capacity: c_int,
    fonts: [*c]const Pattern,
    pub fn items(self: *const FontSet) []const Pattern {
        return if (self.count <= 0) &.{} else self.fonts[0..@intCast(self.count)];
    }
};
const String = [*:0]const u8;
pub const Fontconfig = struct {
    InitLoadConfigAndFonts: *const fn () callconv(.c) ?Config,
    ConfigDestroy: *const fn (Config) callconv(.c) void,
    ConfigGetFonts: *const fn (Config, c_int) callconv(.c) ?*FontSet,
    ConfigSubstitute: *const fn (Config, Pattern, c_int) callconv(.c) c_int,
    DefaultSubstitute: *const fn (Pattern) callconv(.c) void,
    PatternCreate: *const fn () callconv(.c) ?Pattern,
    PatternDestroy: *const fn (Pattern) callconv(.c) void,
    PatternAddString: *const fn (Pattern, String, String) callconv(.c) c_int,
    PatternAddInteger: *const fn (Pattern, String, c_int) callconv(.c) c_int,
    PatternGetString: *const fn (Pattern, String, c_int, *String) callconv(.c) c_int,
    PatternGetInteger: *const fn (Pattern, String, c_int, *c_int) callconv(.c) c_int,
    PatternGetCharSet: *const fn (Pattern, String, c_int, *CharSet) callconv(.c) c_int,
    CharSetHasChar: *const fn (CharSet, u32) callconv(.c) c_int,
    WeightFromOpenType: *const fn (c_int) callconv(.c) c_int,
    FontSort: *const fn (Config, Pattern, c_int, ?*CharSet, *c_int) callconv(.c) ?*FontSet,
    FontSetDestroy: *const fn (*FontSet) callconv(.c) void,

    pub fn string(self: *const Fontconfig, pat: Pattern, key: String, index: c_int) ?[:0]const u8 {
        var value: String = undefined;
        return if (self.PatternGetString(pat, key, index, &value) == 0) std.mem.span(value) else null;
    }

    pub fn integer(self: *const Fontconfig, pat: Pattern, key: String) c_int {
        var value: c_int = 0;
        _ = self.PatternGetInteger(pat, key, 0, &value);
        return value;
    }
};

/// Resolve each library once per backend. The macOS path exercises the same
/// native code in fixture tests on Apple Silicon without querying desktop fonts.
pub const Api = struct {
    libs: [4]std.DynLib = undefined,
    count: usize = 0,
    ft: FreeType = undefined,
    hb: HarfBuzz = undefined,
    bidi: FriBidi = undefined,
    fc: Fontconfig = undefined,

    fn bind(self: *Api, target: anytype, comptime prefix: []const u8, comptime linux: [:0]const u8, comptime mac: [:0]const u8) !void {
        const lib = &self.libs[self.count];
        lib.* = try std.DynLib.openZ(if (builtin.os.tag == .macos) "/opt/homebrew/lib/" ++ mac else linux);
        self.count += 1;
        inline for (@typeInfo(@TypeOf(target.*)).@"struct".field_names) |field| {
            @field(target, field) = lib.lookup(@FieldType(@TypeOf(target.*), field), prefix ++ field) orelse return error.MissingNativeSymbol;
        }
    }

    pub fn init(system: bool) !Api {
        // Zig's standalone ELF loader cannot resolve a native library's dependencies.
        if (@import("../linux_platform/unix.zig").desktop and (!builtin.link_libc or builtin.link_mode == .static))
            return error.DynamicLibcRequired;
        var api: Api = .{};
        errdefer api.deinit();
        try api.bind(&api.ft, "FT_", "libfreetype.so.6", "libfreetype.6.dylib");
        try api.bind(&api.hb, "hb_", "libharfbuzz.so.0", "libharfbuzz.0.dylib");
        try api.bind(&api.bidi, "fribidi_", "libfribidi.so.0", "libfribidi.0.dylib");
        if (system) try api.loadFontconfig();
        return api;
    }

    pub fn loadFontconfig(self: *Api) !void {
        try self.bind(&self.fc, "Fc", "libfontconfig.so.1", "libfontconfig.1.dylib");
    }

    pub fn deinit(self: *Api) void {
        while (self.count != 0) {
            self.count -= 1;
            self.libs[self.count].close();
        }
    }
};
