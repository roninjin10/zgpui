//! Font descriptors, glyph keys, metrics, and styled text runs.
//! Zig rewrite under Apache-2.0 of zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37, crates/gpui/src/text_system.rs
//! (font data and MissingGlyphSink), text_system/{font_face_info,font_features,
//! font_fallbacks}.rs, and TextRenderingMode in platform.rs.
//!
//! Integration and ownership
//!
//! * Construct a borrowed descriptor with font("Family").bold().italic().
//!   Font, FontFeatures, FontFallbacks, TextRun and MissingGlyph borrow slices
//!   by default. Copying or applying builders is shallow. Use clone(allocator)
//!   before retaining transient inputs and deinit(allocator) once on the clone.
//!   JSON values use std.json.Parsed, and fallback names can borrow its input
//!   unless the caller selects .allocate = .alloc_always.
//! * FontFaceInfo.fromFontData and fromTables return owned results, independent
//!   of font bytes. Release with deinit. MissingGlyph.forTextIndices returns an
//!   owned batch for MissingGlyph.deinitMany or transfer to MissingGlyphSink.
//!   MissingGlyphState retains independent copies until eviction or reset.
//! * Use each key's Context in std.HashMap so equality compares string contents
//!   and canonical float bits. FontMetrics fields are unscaled. Methods ending
//!   in Px scale them without changing the sign of the y-up coordinates.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const json = std.json;
const geometry = @import("geometry.zig");
const px = geometry.px;
const features = @import("font/features.zig");
const missing = @import("font/missing_glyph.zig");
const decorations = @import("font/decoration.zig");
const face = @import("font/face.zig");

pub const Hsla = @import("color.zig").Hsla;
pub const Pixels = geometry.Pixels;
pub const FontFeature = features.FontFeature;
pub const FontFeatureTag = features.FontFeatureTag;
pub const InvalidFontFeatureTag = features.InvalidFontFeatureTag;
pub const FontFeatures = features.FontFeatures;
pub const FontFallbacks = features.FontFallbacks;
pub const FallbackFontClass = missing.FallbackFontClass;
pub const MissingGlyph = missing.MissingGlyph;
pub const MissingGlyphSink = missing.MissingGlyphSink;
pub const MissingGlyphState = missing.MissingGlyphState;
pub const GraphemeIterator = @import("font/grapheme.zig").GraphemeIterator;
pub const UnderlineStyle = decorations.UnderlineStyle;
pub const UnderlineStyleRefinement = decorations.UnderlineStyleRefinement;
pub const StrikethroughStyle = decorations.StrikethroughStyle;
pub const StrikethroughStyleRefinement = decorations.StrikethroughStyleRefinement;
pub const ColrSupport = face.ColrSupport;
pub const ColorBitmapSupport = face.ColorBitmapSupport;
pub const ColorGlyphSupport = face.ColorGlyphSupport;
pub const FontFaceInfo = face.FontFaceInfo;

pub const SUBPIXEL_VARIANTS_X: u8 = 4;
pub const SUBPIXEL_VARIANTS_Y: u8 = 1;
pub const MAX_REPORTED_MISSING_GLYPHS: usize = 1024;
pub const SYSTEM_UI_FONT = ".SystemUIFont";

/// Gap below the baseline reserved for the underline stroke. The descent
/// supplied by line layout here is positive, unlike FontMetrics.descent.
pub fn underlineYOffset(line_height: Pixels, ascent: Pixels, descent: Pixels) Pixels {
    const padding_top = (line_height.value - ascent.value - descent.value) / 2;
    return px(padding_top + ascent.value + descent.value * 0.618);
}

/// A context for std.HashMap and std.HashMapUnmanaged keys with hash and eql.
pub fn HashContext(comptime Key: type) type {
    return struct {
        pub fn hash(_: @This(), key: Key) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: Key, b: Key) bool {
            return a.eql(b);
        }
    };
}

fn Identifier(comptime kind: enum { font_id, family_id, glyph_id }) type {
    return extern struct {
        const Int = if (kind == .glyph_id) u32 else usize;
        value: Int,

        const Self = @This();
        pub const Context = HashContext(Self);

        pub fn init(value: Int) Self {
            return .{ .value = value };
        }
        pub fn eql(self: Self, other: Self) bool {
            return self.value == other.value;
        }
        pub fn hash(self: Self) u64 {
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&self.value));
        }
    };
}

/// Platform identifiers remain distinct even when their underlying widths match.
pub const FontId = Identifier(.font_id);
pub const FontFamilyId = Identifier(.family_id);
pub const GlyphId = Identifier(.glyph_id);

/// The rendering preference passed to the platform text rasterizer.
pub const TextRenderingMode = enum {
    platform_default,
    subpixel,
    grayscale,

    pub const default: TextRenderingMode = .platform_default;
};

/// Continuous stroke weight. The schema describes the conventional range,
/// while arithmetic, construction and parsing allow arbitrary f32 weights.
pub const FontWeight = struct {
    value: f32 = 400,

    pub const THIN: FontWeight = .init(100);
    pub const EXTRA_LIGHT: FontWeight = .init(200);
    pub const LIGHT: FontWeight = .init(300);
    pub const NORMAL: FontWeight = .init(400);
    pub const MEDIUM: FontWeight = .init(500);
    pub const SEMIBOLD: FontWeight = .init(600);
    pub const BOLD: FontWeight = .init(700);
    pub const EXTRA_BOLD: FontWeight = .init(800);
    pub const BLACK: FontWeight = .init(900);
    pub const ALL = [_]FontWeight{ .THIN, .EXTRA_LIGHT, .LIGHT, .NORMAL, .MEDIUM, .SEMIBOLD, .BOLD, .EXTRA_BOLD, .BLACK };
    pub const default = NORMAL;
    pub const Context = HashContext(FontWeight);

    pub const json_schema =
        \\{"type":"number","minimum":100,"maximum":900,"default":400,"description":"Font weight value between 100 (thin) and 900 (black)"}
    ;

    pub fn init(value: f32) FontWeight {
        return .{ .value = value };
    }

    pub fn parse(input: []const u8) std.fmt.ParseFloatError!FontWeight {
        if (std.mem.findAny(u8, input, "_xX") != null) return error.InvalidCharacter;
        const value = try std.fmt.parseFloat(f32, input);
        // Zig's float parser drops the sign of NaN, which is part of this key.
        return .init(if (std.math.isNan(value) and input[0] == '-') -value else value);
    }

    pub fn format(self: FontWeight, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.math.isNan(self.value)) return writer.writeAll("NaN");
        try writer.print("{d}", .{self.value});
    }

    pub fn add(self: FontWeight, other: FontWeight) FontWeight {
        return .init(self.value + other.value);
    }

    pub fn sub(self: FontWeight, other: FontWeight) FontWeight {
        return .init(self.value - other.value);
    }

    pub fn eql(self: FontWeight, other: FontWeight) bool {
        return geometry.canonicalFloatBits(self.value) == geometry.canonicalFloatBits(other.value);
    }

    pub fn cmp(self: FontWeight, other: FontWeight) std.math.Order {
        return geometry.canonicalFloatCmp(self.value, other.value);
    }

    pub fn hash(self: FontWeight) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&geometry.canonicalFloatBits(self.value)));
    }

    fn fromJsonNumber(value: f64) !FontWeight {
        if (!std.math.isFinite(value)) return error.InvalidNumber;
        return .init(@floatCast(value));
    }

    pub fn jsonStringify(self: FontWeight, out: *json.Stringify) json.Stringify.Error!void {
        if (!std.math.isFinite(self.value)) return out.write(null);
        try out.write(self.value);
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!FontWeight {
        if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
        return fromJsonNumber(try json.innerParse(f64, allocator, source, options));
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!FontWeight {
        return switch (source) {
            .float, .integer, .number_string => fromJsonNumber(try json.innerParseFromValue(f64, allocator, source, options)),
            else => error.UnexpectedToken,
        };
    }
};

/// Keep Zig tags lowercase and GPUI display and settings names capitalized.
fn EnumNames(comptime T: type, comptime names: []const []const u8) type {
    return struct {
        fn parse(name: []const u8) !T {
            for (names, 0..) |candidate, i| if (std.mem.eql(u8, candidate, name)) return @fromBackingInt(@intCast(i));
            return error.InvalidEnumTag;
        }

        pub fn format(self: T, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.writeAll(names[@backingInt(self)]);
        }

        pub fn jsonStringify(self: T, out: *json.Stringify) json.Stringify.Error!void {
            try out.write(names[@backingInt(self)]);
        }

        pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!T {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            return parse(try json.innerParse([]const u8, allocator, source, options));
        }

        pub fn jsonParseFromValue(_: Allocator, source: json.Value, _: json.ParseOptions) json.ParseFromValueError!T {
            if (source != .string) return error.UnexpectedToken;
            return parse(source.string);
        }
    };
}

pub const FontStyle = enum {
    normal,
    italic,
    oblique,

    pub const default: FontStyle = .normal;
    const Names = EnumNames(FontStyle, &.{ "Normal", "Italic", "Oblique" });
    pub const format = Names.format;
    pub const jsonStringify = Names.jsonStringify;
    pub const jsonParse = Names.jsonParse;
    pub const jsonParseFromValue = Names.jsonParseFromValue;
    pub const json_schema =
        \\{"type":"string","enum":["Normal","Italic","Oblique"]}
    ;
};

pub const TextAlign = enum {
    left,
    center,
    right,

    pub const default: TextAlign = .left;
    const Names = EnumNames(TextAlign, &.{ "Left", "Center", "Right" });
    pub const format = Names.format;
    pub const jsonStringify = Names.jsonStringify;
    pub const jsonParse = Names.jsonParse;
    pub const jsonParseFromValue = Names.jsonParseFromValue;
    pub const json_schema =
        \\{"type":"string","enum":["Left","Center","Right"]}
    ;
};

/// A borrowed font descriptor. Family and fallback names are UTF-8.
pub const Font = struct {
    family: []const u8 = SYSTEM_UI_FONT,
    features: FontFeatures = .{},
    fallbacks: ?FontFallbacks = null,
    weight: FontWeight = .NORMAL,
    style: FontStyle = .normal,

    pub const Context = HashContext(Font);

    pub fn init(family: []const u8) Font {
        return .{ .family = family };
    }

    pub fn bold(self: Font) Font {
        var result = self;
        result.weight = .BOLD;
        return result;
    }

    pub fn italic(self: Font) Font {
        var result = self;
        result.style = .italic;
        return result;
    }

    pub fn clone(self: Font, allocator: Allocator) Allocator.Error!Font {
        var result = self;
        result.family = try allocator.dupe(u8, self.family);
        errdefer allocator.free(result.family);
        result.features = try self.features.clone(allocator);
        errdefer result.features.deinit(allocator);
        if (self.fallbacks) |fallbacks| result.fallbacks = try fallbacks.clone(allocator);
        return result;
    }

    pub fn deinit(self: *Font, allocator: Allocator) void {
        allocator.free(self.family);
        self.features.deinit(allocator);
        if (self.fallbacks) |*fallbacks| fallbacks.deinit(allocator);
        self.* = .{};
    }

    pub fn eql(self: Font, other: Font) bool {
        return self.style == other.style and self.weight.eql(other.weight) and
            std.mem.eql(u8, self.family, other.family) and self.features.eql(other.features) and
            optionalEql(FontFallbacks, self.fallbacks, other.fallbacks);
    }

    pub fn hash(self: Font) u64 {
        var hasher = std.hash.Wyhash.init(self.weight.hash());
        hasher.update(self.family);
        std.hash.autoHash(&hasher, self.style);
        std.hash.autoHash(&hasher, self.features.hash());
        std.hash.autoHash(&hasher, if (self.fallbacks) |fallbacks| @as(?u64, fallbacks.hash()) else null);
        return hasher.final();
    }
};

pub const font = Font.init;

fn optionalEql(comptime T: type, a: ?T, b: ?T) bool {
    return if (a) |left| left.eql(b orelse return false) else b == null;
}

/// Text layout consumes UTF-8 byte lengths. Decoration colors default to the
/// foreground at paint time. A missing background leaves the surface intact.
pub const TextRun = struct {
    len: usize = 0,
    font: Font = .{},
    color: Hsla = .{},
    background_color: ?Hsla = null,
    underline: ?UnderlineStyle = null,
    strikethrough: ?StrikethroughStyle = null,

    /// A shallow view with a different byte length.
    pub fn withLen(self: TextRun, len: usize) TextRun {
        var result = self;
        result.len = len;
        return result;
    }

    pub fn clone(self: TextRun, allocator: Allocator) Allocator.Error!TextRun {
        var result = self;
        result.font = try self.font.clone(allocator);
        return result;
    }

    pub fn deinit(self: *TextRun, allocator: Allocator) void {
        self.font.deinit(allocator);
        self.* = .{};
    }

    pub fn eql(self: TextRun, other: TextRun) bool {
        return self.len == other.len and self.font.eql(other.font) and self.color.eql(other.color) and
            optionalEql(Hsla, self.background_color, other.background_color) and
            optionalEql(UnderlineStyle, self.underline, other.underline) and
            optionalEql(StrikethroughStyle, self.strikethrough, other.strikethrough);
    }
};

/// Raster bounds and atlas cache key. Scale and pixel size preserve NaN
/// payloads and normalize both signs of zero.
pub const RenderGlyphParams = struct {
    font_id: FontId,
    glyph_id: GlyphId,
    font_size: Pixels,
    subpixel_variant: geometry.Point(u8) = .{},
    scale_factor: f32,
    is_emoji: bool = false,
    subpixel_rendering: bool = false,
    dilation: u8 = 0,

    pub const Context = HashContext(RenderGlyphParams);

    inline fn packedWords(self: RenderGlyphParams) [3]u64 {
        return .{
            @as(u64, self.font_id.value),
            (@as(u64, self.glyph_id.value) << 32) | self.font_size.bits(),
            (@as(u64, geometry.canonicalFloatBits(self.scale_factor)) << 32) |
                (@as(u64, self.subpixel_variant.x) << 24) |
                (@as(u64, self.subpixel_variant.y) << 16) |
                (@as(u64, self.dilation) << 8) |
                (@as(u64, @intFromBool(self.is_emoji)) << 1) |
                @intFromBool(self.subpixel_rendering),
        };
    }

    pub fn eql(self: RenderGlyphParams, other: RenderGlyphParams) bool {
        const a = self.packedWords();
        const b = other.packedWords();
        return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
    }

    pub fn hash(self: RenderGlyphParams) u64 {
        const words = self.packedWords();
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&words));
    }
};

/// Raw face measurements in font units. Descent is normally negative.
/// The head table's bounding box is y-up, and variable instances may exceed it.
pub const FontMetrics = struct {
    units_per_em: u32,
    ascent: f32,
    descent: f32,
    line_gap: f32,
    underline_position: f32,
    underline_thickness: f32,
    cap_height: f32,
    x_height: f32,
    bounding_box: geometry.Bounds(f32),

    fn scale(self: FontMetrics, units: f32, font_size: Pixels) Pixels {
        const em: f32 = @floatFromInt(self.units_per_em);
        return px((units / em) * font_size.value);
    }

    pub fn ascentPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.ascent, font_size);
    }

    pub fn descentPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.descent, font_size);
    }

    pub fn lineGapPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.line_gap, font_size);
    }

    pub fn underlinePositionPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.underline_position, font_size);
    }

    pub fn underlineThicknessPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.underline_thickness, font_size);
    }

    pub fn capHeightPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.cap_height, font_size);
    }

    pub fn xHeightPx(self: FontMetrics, font_size: Pixels) Pixels {
        return self.scale(self.x_height, font_size);
    }

    pub fn boundingBoxPx(self: FontMetrics, font_size: Pixels) geometry.Bounds(Pixels) {
        const em: f32 = @floatFromInt(self.units_per_em);
        return self.bounding_box.div(em).mul(font_size.value).map(px);
    }

    /// Center the ascent and absolute descent even when padding is negative.
    pub fn baselineOffset(self: FontMetrics, font_size: Pixels, line_height: Pixels) Pixels {
        const ascent = self.ascentPx(font_size).value;
        const descent = -self.descentPx(font_size).value;
        return px((line_height.value - ascent - descent) / 2 + ascent);
    }
};

/// Map only the system UI sentinel, borrowing either input unchanged.
pub fn fontNameWithFallbacks(name: []const u8, system: []const u8) []const u8 {
    return if (std.mem.eql(u8, name, SYSTEM_UI_FONT)) system else name;
}

/// Accept SharedString references exposing asStr(), preserving object identity.
pub fn fontNameWithFallbacksShared(name: anytype, system: @TypeOf(name)) @TypeOf(name) {
    return if (std.mem.eql(u8, name.asStr(), SYSTEM_UI_FONT)) system else name;
}

test {
    _ = features;
    _ = missing;
    _ = GraphemeIterator;
    _ = decorations;
    _ = face;
}

test "public data types, platform defaults and system family identity" {
    testing.refAllDecls(@This());
    inline for (.{ FontId, FontFamilyId, GlyphId, FontWeight, FontFeatures, FontFeatureTag, FontFallbacks, Font, TextRun, RenderGlyphParams, FontMetrics, FontStyle, TextAlign, TextRenderingMode, UnderlineStyle, StrikethroughStyle, MissingGlyph, MissingGlyphSink, FontFaceInfo }) |T| {
        testing.refAllDecls(T);
    }
    try testing.expect(FontId != FontFamilyId);
    try testing.expectEqual(@sizeOf(usize), @sizeOf(FontId));
    try testing.expectEqual(@sizeOf(u32), @sizeOf(GlyphId));
    try testing.expectEqual(TextRenderingMode.platform_default, TextRenderingMode.default);
    try testing.expectEqual(TextAlign.left, TextAlign.default);
    const run: TextRun = .{};
    try testing.expect(run.font.eql(font(".SystemUIFont")));
    try testing.expect(run.color.eql(Hsla.transparentBlack()));
    try testing.expectEqualStrings("San Francisco", fontNameWithFallbacks(run.font.family, "San Francisco"));
    try testing.expectEqualStrings(".systemuifont", fontNameWithFallbacks(".systemuifont", "San Francisco"));
    const String = struct {
        text: []const u8,
        pub fn asStr(self: *const @This()) []const u8 {
            return self.text;
        }
    };
    const sentinel = String{ .text = SYSTEM_UI_FONT };
    const named = String{ .text = "Lilex" };
    const system = String{ .text = "SF Pro" };
    try testing.expect(fontNameWithFallbacksShared(&sentinel, &system) == &system);
    try testing.expect(fontNameWithFallbacksShared(&named, &system) == &named);
}

fn testClone(allocator: Allocator) !void {
    var family = "Lilex".*;
    var name = "Mono".*;
    var values = [_]FontFeature{.{ .tag = .CALT, .value = 1 }};
    const names = [_][]const u8{ &name, "Other" };
    var descriptor = font(&family).bold().italic();
    descriptor.features = .init(&values);
    descriptor.fallbacks = .fromFonts(&names);
    const run = TextRun{
        .len = "é".len,
        .font = descriptor,
        .color = Hsla.white(),
        .background_color = Hsla.black(),
        .underline = .{ .thickness = px(2), .color = Hsla.red(), .wavy = true },
        .strikethrough = .{ .thickness = px(1) },
    };
    var copy = try run.clone(allocator);
    defer copy.deinit(allocator);
    try testing.expect(run.eql(copy));
    try testing.expect(!run.withLen(1).eql(copy));
    try testing.expectEqual(run.font.hash(), copy.font.hash());
    try testing.expectEqual(FontStyle.italic, copy.font.style);
    try testing.expect(copy.font.weight.eql(.BOLD));
    var map: std.HashMapUnmanaged(Font, usize, Font.Context, 80) = .empty;
    defer map.deinit(allocator);
    try map.put(allocator, copy.font, 7);
    try testing.expectEqual(7, map.get(run.font).?);
    family[0] = 'X';
    name[0] = 'X';
    values[0].value = 0;
    try testing.expect(!run.eql(copy));
    try testing.expectEqualStrings("Lilex", copy.font.family);
    try testing.expectEqualStrings("Mono", copy.font.fallbacks.?.fallbackList()[0]);
    try testing.expect(copy.font.features.isCaltEnabled().?);
    try testing.expect(map.get(run.font) == null);
}

test "text run deep clone preserves cache keys and cleans up every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, testClone, .{});
    var empty = font("Example");
    empty.fallbacks = .{};
    try testing.expect(!empty.eql(font("Example")));
    const a = FontFallbacks.fromFonts(&.{ "ab", "c" });
    const b = FontFallbacks.fromFonts(&.{ "a", "bc" });
    try testing.expect(!a.eql(b));
    try testing.expect(a.hash() != b.hash());
}

test "continuous weights, parse and display, canonical equality and ordering" {
    for (FontWeight.ALL, 1..) |weight, index| {
        try testing.expectEqual(@as(f32, @floatFromInt(100 * index)), weight.value);
        try testing.expectEqual(.lt, weight.cmp(weight.add(.THIN)));
        try testing.expect(weight.add(.THIN).sub(.THIN).eql(weight));
    }
    try testing.expect((FontWeight{}).eql(.NORMAL));
    try testing.expect((try FontWeight.parse("4.255e2")).eql(.init(425.5)));
    try testing.expect((try FontWeight.parse("-10")).eql(.init(-10)));
    for ([_][]const u8{ "4_00", "0x1p4", " 400", "bold" }) |bad| {
        try testing.expectError(error.InvalidCharacter, FontWeight.parse(bad));
    }
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("700 Italic", try std.fmt.bufPrint(&buf, "{f} {f}", .{ FontWeight.BOLD, FontStyle.italic }));
    const positive = FontWeight.init(0);
    const negative = FontWeight.init(-0.0);
    try testing.expect(positive.eql(negative));
    try testing.expectEqual(.eq, positive.cmp(negative));
    try testing.expectEqual(positive.hash(), negative.hash());
    const nan = FontWeight.init(@bitCast(@as(u32, 0x7fc00001)));
    const other = FontWeight.init(@bitCast(@as(u32, 0x7fc00002)));
    try testing.expect(nan.eql(nan) and !nan.eql(other));
    try testing.expectEqual(.lt, nan.cmp(other));
    try testing.expect(!(try FontWeight.parse("-NaN")).eql(try FontWeight.parse("NaN")));
    try testing.expectError(error.InvalidNumber, json.parseFromSlice(FontWeight, testing.allocator, "1e999", .{}));
}

test "style enum wire names, transparent weights, color settings, and valid schemas" {
    const Config = struct {
        weight: FontWeight,
        style: FontStyle,
        alignment: TextAlign,
        underline: UnderlineStyle,
        strike: StrikethroughStyle,
    };
    const input =
        \\{"weight":425.5,"style":"Oblique","alignment":"Right","underline":{"thickness":2,"color":"#ff0000ff","wavy":true},"strike":{"thickness":1,"color":null}}
    ;
    const a = testing.allocator;
    const parsed = try json.parseFromSlice(Config, a, input, .{});
    defer parsed.deinit();
    const output = try json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(output);
    const value = try json.parseFromSlice(json.Value, a, output, .{});
    defer value.deinit();
    try testing.expectEqualStrings("Right", value.value.object.get("alignment").?.string);
    try testing.expectEqualStrings("Oblique", value.value.object.get("style").?.string);
    const copy = try json.parseFromValue(Config, a, value.value, .{});
    defer copy.deinit();
    try testing.expectEqualDeep(parsed.value, copy.value);
    try testing.expect(copy.value.weight.eql(.init(425.5)));
    try testing.expectError(error.InvalidEnumTag, json.parseFromSlice(FontStyle, a, "\"italic\"", .{}));
    try testing.expectError(error.UnexpectedToken, json.parseFromSlice(FontWeight, a, "\"400\"", .{}));
    inline for (.{ FontWeight, FontStyle, TextAlign, UnderlineStyle, StrikethroughStyle, FontFeatures, FontFallbacks }) |T| {
        const schema = try json.parseFromSlice(json.Value, a, T.json_schema, .{});
        defer schema.deinit();
        try testing.expect(schema.value.object.contains("type"));
    }
}

test "all rendering parameters participate in atlas cache identity" {
    const params = RenderGlyphParams{
        .font_id = .init(1),
        .glyph_id = .init(42),
        .font_size = px(0),
        .scale_factor = -0.0,
    };
    var map: std.HashMapUnmanaged(RenderGlyphParams, usize, RenderGlyphParams.Context, 80) = .empty;
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, params, 17);
    var same = params;
    same.font_size = px(-0.0);
    same.scale_factor = 0;
    try testing.expectEqual(17, map.get(same).?);
    const variants = .{
        .{ "font_id", FontId.init(9) },
        .{ "glyph_id", GlyphId.init(9) },
        .{ "font_size", px(12) },
        .{ "subpixel_variant", geometry.Point(u8).init(1, 0) },
        .{ "subpixel_variant", geometry.Point(u8).init(0, 1) },
        .{ "scale_factor", 2.0 },
        .{ "is_emoji", true },
        .{ "subpixel_rendering", true },
        .{ "dilation", 1 },
    };
    inline for (variants) |pair| {
        var changed = params;
        @field(changed, pair[0]) = pair[1];
        try testing.expect(!changed.eql(params));
        try testing.expect(map.get(changed) == null);
    }
    var prng = std.Random.DefaultPrng.init(0x47505549);
    for (0..2000) |_| {
        var key = params;
        key.scale_factor = @bitCast(prng.random().int(u32));
        key.font_size = px(@bitCast(prng.random().int(u32)));
        var canonical = key;
        canonical.scale_factor = @bitCast(geometry.canonicalFloatBits(key.scale_factor));
        canonical.font_size = px(@bitCast(key.font_size.bits()));
        try testing.expect(key.eql(canonical));
        try testing.expectEqual(key.hash(), canonical.hash());
    }
}

// Reference measurements from platform.rs NoopTextSystem.
const test_metrics = FontMetrics{
    .units_per_em = 1000,
    .ascent = 1025,
    .descent = -275,
    .line_gap = 0,
    .underline_position = -95,
    .underline_thickness = 60,
    .cap_height = 698,
    .x_height = 516,
    .bounding_box = .{ .origin = .init(-260, -245), .size = .init(1501, 1364) },
};

test "font metrics preserve negative descent and y-up bounds, baseline centers glyphs" {
    const m = test_metrics;
    const size = px(10);
    const height = px(20);
    const ascent = m.ascentPx(size);
    const descent = m.descentPx(size);
    const baseline = m.baselineOffset(size, height);
    try testing.expect(ascent.eql(px(10.25)));
    try testing.expect(descent.eql(px(-2.75)));
    try testing.expect(baseline.eql(px(13.75)));
    try testing.expect(baseline.sub(ascent).eql(height.sub(baseline).add(descent)));
    try testing.expectApproxEqAbs(@as(f32, 15.4495), underlineYOffset(height, ascent, descent.neg()).value, 0.00001);
    try testing.expect(m.baselineOffset(size, px(8)).eql(px(7.75)));
    try testing.expect(m.lineGapPx(size).isZero());
    try testing.expectApproxEqAbs(@as(f32, -0.95), m.underlinePositionPx(size).value, 0.00001);
    try testing.expectApproxEqAbs(@as(f32, 0.6), m.underlineThicknessPx(size).value, 0.00001);
    try testing.expectApproxEqAbs(@as(f32, 6.98), m.capHeightPx(size).value, 0.00001);
    try testing.expectApproxEqAbs(@as(f32, 5.16), m.xHeightPx(size).value, 0.00001);
    const bounds = m.boundingBoxPx(size);
    try testing.expectApproxEqAbs(@as(f32, -2.6), bounds.origin.x.value, 0.00001);
    try testing.expectApproxEqAbs(@as(f32, -2.45), bounds.origin.y.value, 0.00001);
    try testing.expectApproxEqAbs(@as(f32, 15.01), bounds.size.width.value, 0.00001);
    try testing.expectApproxEqAbs(@as(f32, 13.64), bounds.size.height.value, 0.00001);
}

test "random baselines split positive and negative leading evenly" {
    var prng = std.Random.DefaultPrng.init(0x61736365);
    const rng = prng.random();
    for (0..2000) |_| {
        var m = test_metrics;
        m.units_per_em = rng.intRangeAtMost(u32, 16, 16384);
        const em: f32 = @floatFromInt(m.units_per_em);
        m.ascent = rng.float(f32) * em * 2;
        m.descent = -rng.float(f32) * em;
        const size = px(rng.float(f32) * 200);
        const height = px(rng.float(f32) * 300);
        const baseline = m.baselineOffset(size, height).value;
        try testing.expectApproxEqAbs(baseline - m.ascentPx(size).value, height.value - baseline + m.descentPx(size).value, 0.0001);
    }
}
