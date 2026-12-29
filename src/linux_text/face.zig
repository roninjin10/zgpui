//! Face identity, variable coordinates and metrics for the Apache-2.0 Zig
//! rewrite of crates/gpui_renderer_wgpu/src/cosmic_text_system.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const n = @import("native.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const ot = @import("../font/opentype.zig");
const p = @import("../text_system/platform.zig");

/// Normalize the request before using it as a cache key.
pub fn weightOf(value: f.FontWeight) u16 {
    if (std.math.isNan(value.value)) return 400;
    return @intFromFloat(std.math.clamp(@round(value.value), 1, 1000));
}

fn fixed(bytes: []const u8, offset: usize) u16 {
    const v: i32 = @bitCast(ot.be32(bytes, offset));
    return @intCast(@max(0, (@as(i64, v) + 32768) >> 16));
}

/// A validated view of fvar. Named weights participate in CSS matching,
/// while drawing uses the actual (possibly intermediate) requested weight.
const Axis = struct {
    min: u16,
    max: u16,
    instances: []const u8,
    stride: usize,
    offset: usize,

    fn read(bytes: []const u8) ?Axis {
        if (bytes.len < 16 or ot.be16(bytes, 0) != 1) return null;
        const start: usize = ot.be16(bytes, 4);
        const count: usize = ot.be16(bytes, 8);
        const axis_size: usize = ot.be16(bytes, 10);
        const stride: usize = ot.be16(bytes, 14);
        if (start > bytes.len or axis_size < 20 or count > (bytes.len - start) / axis_size) return null;
        const instances = bytes[start + count * axis_size ..];
        const instance_count: usize = ot.be16(bytes, 12);
        for (0..count) |i| {
            const axis = bytes[start + i * axis_size ..];
            if (!std.mem.eql(u8, axis[0..4], "wght")) continue;
            const min = fixed(axis, 4);
            const max = fixed(axis, 12);
            if (min > max) return null;
            return .{
                .min = min,
                .max = max,
                .stride = stride,
                .offset = 4 + i * 4,
                .instances = if (stride >= 4 + count * 4 and instance_count <= instances.len / stride)
                    instances[0 .. instance_count * stride]
                else
                    &.{},
            };
        }
        return null;
    }

    fn clamp(self: Axis, weight: u16) u16 {
        return std.math.clamp(weight, self.min, self.max);
    }
};

fn distance(x: u16, y: u16) u32 {
    return @max(x, y) - @min(x, y);
}

// With a target from 400 to 500, CSS prefers up to 500, then lighter,
// then heavier. Outside that range search away from normal first.
fn weightRank(weight: u16, target: u16) u32 {
    const band: u32 = if (target < 400)
        @intFromBool(weight > target)
    else if (target > 500)
        @intFromBool(weight < target)
    else if (weight < target)
        1
    else if (weight > 500)
        2
    else
        0;
    return (band << 16) | distance(weight, target);
}

fn mapsUnicode(directory: ot.Directory) bool {
    const cmap = directory.table("cmap".*) orelse return false;
    if (cmap.len < 4) return false;
    var list = ot.records(cmap, 4, ot.be16(cmap, 2), 8) orelse return false;
    while (list.len != 0) : (list = list[8..]) {
        const platform = ot.be16(list, 0);
        const encoding = ot.be16(list, 2);
        if (platform == 0 or (platform == 3 and (encoding <= 1 or encoding == 10))) return true;
    }
    return false;
}

/// The blob, face and nominal charmap share one immutable FontData. Only
/// the FreeType scaler changes coordinates and is always under the write lock.
pub const Face = struct {
    file: p.FontData,
    ft: *n.Face,
    hb: n.HbFace,
    nominal: n.HbFont,
    family: []const u8,
    aliases: std.ArrayList([]const u8) = .empty,
    info: f.FontFaceInfo,
    weight: u16,
    width: u16,
    style: f.FontStyle,
    axis: ?Axis,
    active_weight: ?u16 = null,
    can_map: bool,
    usable_primary: bool = false,
    mono: bool,
    // Keys borrow the loaded descriptors. The backend owns those instances.
    instances: std.HashMapUnmanaged(f.Font, f.FontId, f.Font.Context, 80) = .empty,

    pub fn init(a: Allocator, api: *const n.Api, library: n.Library, data: p.FontData) !Face {
        const dir = ot.Directory.init(data.data, data.index) orelse return error.InvalidFontData;
        if (data.data.len > std.math.maxInt(i32) or data.index > 0xffff) return error.InvalidFontData;
        var ft: *n.Face = undefined;
        const status = api.ft.New_Memory_Face(library, data.data.ptr, @intCast(data.data.len), @intCast(data.index), &ft);
        if (status != 0) return if (status == 0x40) error.OutOfMemory else error.InvalidFontData;
        errdefer _ = api.ft.Done_Face(ft);
        const family = if (ft.family_name) |ptr| std.mem.span(ptr) else "";

        const hb = &api.hb;
        const blob = hb.blob_create(data.data.ptr, @intCast(data.data.len), 1, null, null);
        defer hb.blob_destroy(blob);
        const face = hb.face_create(blob, data.index);
        errdefer hb.face_destroy(face);
        if (hb.face_get_glyph_count(face) == 0) return error.InvalidFontData;
        const nominal = try newHbFont(hb, face);
        errdefer hb.font_destroy(nominal);
        const os2 = dir.table("OS/2".*) orelse &.{};
        const flags = if (os2.len >= 64) ot.be16(os2, 62) else 0;
        const weight = if (os2.len >= 6) ot.be16(os2, 4) else 0;
        const width = if (os2.len >= 8) ot.be16(os2, 6) else 0;
        var result: Face = .{
            .file = data,
            .ft = ft,
            .hb = face,
            .nominal = nominal,
            .family = family,
            .info = try .fromFontData(a, data.data, data.index, .{ .colr = .layers, .bitmaps = .drawn }),
            .weight = if (weight != 0) weight else if (ft.style_flags & 2 != 0) 700 else 400,
            .width = if (width >= 1 and width <= 9) width else 5,
            .style = if (flags & 0x200 != 0) .oblique else if (flags & 1 != 0 or ft.style_flags & 1 != 0) .italic else .normal,
            .axis = Axis.read(dir.table("fvar".*) orelse &.{}),
            .can_map = mapsUnicode(dir),
            .mono = ft.flags & 4 != 0,
        };
        errdefer result.info.deinit(a);
        errdefer result.freeAliases(a);
        // FreeType's char* family name may be a lossy legacy encoding. Prefer
        // an English UTF-8 typographic family and keep all localized aliases.
        var count: u32 = 0;
        const names = hb.ot_name_list_names(face, &count);
        var best: u8 = 0;
        for (0..count) |i| {
            const entry = names[i];
            if (entry.name_id != 1 and entry.name_id != 16) continue;
            const lang = entry.language orelse continue;
            var len: u32 = 0;
            const needed = hb.ot_name_get_utf8(face, entry.name_id, lang, &len, null);
            if (needed == 0 or needed == std.math.maxInt(u32)) continue;
            len = needed + 1;
            const name = try a.alloc(u8, len);
            errdefer a.free(name);
            _ = hb.ot_name_get_utf8(face, entry.name_id, lang, &len, name.ptr);
            if (len != needed or std.mem.findScalar(u8, name[0..len], 0) != null) {
                a.free(name);
                continue;
            }
            try result.aliases.append(a, name);
            const language = std.mem.span(hb.language_to_string(lang));
            const english = std.mem.eql(u8, language, "en") or std.mem.startsWith(u8, language, "en-");
            const name_rank: u8 = 1 + @as(u8, @intFromBool(english)) + 2 * @as(u8, @intFromBool(entry.name_id == 16));
            if (name_rank > best) {
                best = name_rank;
                result.family = name[0..len];
            }
        }
        if (result.family.len == 0 or !std.unicode.utf8ValidateSlice(result.family)) return error.InvalidFontData;
        const ps = if (api.ft.Get_Postscript_Name(ft)) |ptr| std.mem.span(ptr) else "";
        result.usable_primary = result.glyph(hb, 'm') != null or std.mem.eql(u8, ps, "SegoeFluentIcons") or std.mem.eql(u8, ps, "Segoe Fluent Icons");
        result.file = data.clone();
        return result;
    }

    fn freeAliases(self: *Face, a: Allocator) void {
        for (self.aliases.items) |name| a.free(name);
        self.aliases.deinit(a);
    }

    pub fn deinit(self: *Face, a: Allocator, api: *const n.Api) void {
        self.instances.deinit(a);
        self.freeAliases(a);
        self.info.deinit(a);
        api.hb.font_destroy(self.nominal);
        api.hb.face_destroy(self.hb);
        _ = api.ft.Done_Face(self.ft);
        self.file.deinit();
    }

    pub fn matches(self: *const Face, name: []const u8) bool {
        if (std.mem.eql(u8, self.family, name)) return true;
        for (self.aliases.items) |alias| if (std.mem.eql(u8, alias[0 .. alias.len - 1], name)) return true;
        return false;
    }

    pub fn glyph(self: *const Face, hb: *const n.HarfBuzz, ch: u21) ?f.GlyphId {
        var id: u32 = 0;
        // HarfBuzz's OT funcs implement format 13 and the Microsoft symbol
        // U+F000 remapping. A Mac Roman-only face has no Unicode coverage.
        if (!self.can_map or hb.font_get_nominal_glyph(self.nominal, ch, &id) == 0 or id == 0) return null;
        return .init(id);
    }

    pub fn drawnWeight(self: *const Face, requested: u16) u16 {
        return if (self.axis) |axis| axis.clamp(requested) else self.weight;
    }

    pub fn rank(self: *const Face, target: u16, style: f.FontStyle, fallback: bool) u32 {
        const style_rank: u32 = if (self.style == style) 0 else if (fallback or self.style == .oblique or (style == .oblique and self.style == .italic)) 1 else 2;
        const stretch: u32 = if (fallback) 0 else if (self.width <= 5) 5 - self.width else self.width - 1;
        var score: u32 = std.math.maxInt(u32);
        if (self.axis) |axis| {
            var bytes = axis.instances;
            while (bytes.len != 0) : (bytes = bytes[axis.stride..]) {
                const w = axis.clamp(fixed(bytes, axis.offset));
                score = @min(score, if (fallback) distance(w, target) else weightRank(w, target));
            }
        }
        if (score == std.math.maxInt(u32)) {
            const w = self.drawnWeight(self.weight);
            score = if (fallback) distance(w, target) else weightRank(w, target);
        }
        return (stretch << 21) | (style_rank << 18) | score;
    }

    /// Set the exact normalized coordinates used by HarfBuzz, including avar.
    pub fn activate(self: *Face, api: *const n.Api, a: Allocator, font: n.HbFont, weight: u16) !*n.Face {
        if (self.axis != null and self.active_weight != weight) {
            var count: u32 = 0;
            const coords = api.hb.font_get_var_coords_normalized(font, &count);
            if (count == 0 or coords == null) return error.InvalidVariation;
            const fixed_coords = try a.alloc(c_long, count);
            defer a.free(fixed_coords);
            for (fixed_coords, 0..) |*v, i| v.* = @as(c_long, coords[i]) * 4;
            self.active_weight = null;
            if (api.ft.Set_Var_Blend_Coordinates(self.ft, count, fixed_coords.ptr) != 0) return error.InvalidVariation;
            self.active_weight = weight;
        }
        return self.ft;
    }

    pub fn checkGlyph(self: *const Face, glyph_id: f.GlyphId) !void {
        if (glyph_id.value > 0xffff or glyph_id.value >= self.ft.num_glyphs) return error.InvalidGlyphId;
    }
};

fn newHbFont(hb: *const n.HarfBuzz, face: n.HbFace) !n.HbFont {
    const font = hb.font_create(face);
    if (font == hb.font_get_empty()) return error.OutOfMemory;
    hb.ot_font_set_funcs(font);
    return font;
}

pub fn instance(hb: *const n.HarfBuzz, face: *Face, weight: u16) !n.HbFont {
    const font = try newHbFont(hb, face.hb);
    if (face.axis != null)
        hb.font_set_variations(font, &.{.{ .tag = n.tag("wght"), .value = @floatFromInt(weight) }}, 1);
    return font;
}

fn metric(hb: *const n.HarfBuzz, font: n.HbFont, comptime name: *const [4]u8, default: i32) f32 {
    var value: i32 = undefined;
    return @floatFromInt(if (hb.ot_metrics_get_position(font, n.tag(name), &value) != 0) value else default);
}

pub fn metrics(hb: *const n.HarfBuzz, face: *Face, font: n.HbFont) f.FontMetrics {
    const ft = face.ft;
    const em = hb.face_get_upem(face.hb);
    const ascent = metric(hb, font, "hasc", ft.ascender);
    const descent = metric(hb, font, "hdsc", ft.descender);
    const dir = ot.Directory.init(face.file.data, face.file.index).?;
    const head = dir.table("head".*) orelse &.{};
    const hhea = dir.table("hhea".*) orelse &.{};
    var bounds: g.Bounds(f32) = .{
        .origin = .{ .y = descent },
        .size = .{ .width = if (hhea.len >= 12) @floatFromInt(ot.be16(hhea, 10)) else @floatFromInt(em), .height = ascent - descent },
    };
    if (head.len >= 44) {
        var corners: [4]f32 = undefined;
        for (&corners, 0..) |*v, i| v.* = @floatFromInt(@as(i16, @bitCast(ot.be16(head, 36 + 2 * i))));
        const x, const y, const right, const top = corners;
        if (right > x and top > y)
            bounds = .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = right - x, .height = top - y } };
    }
    return .{
        .units_per_em = em,
        .ascent = ascent,
        .descent = descent,
        .line_gap = metric(hb, font, "hlgp", 0),
        .underline_position = metric(hb, font, "undo", ft.underline_position),
        .underline_thickness = metric(hb, font, "unds", ft.underline_thickness),
        .cap_height = metric(hb, font, "cpht", 0),
        .x_height = metric(hb, font, "xhgt", 0),
        .bounding_box = bounds,
    };
}

test "Linux OpenType weight normalization and malformed axes" {
    const t = std.testing;
    try t.expectEqual(1, weightOf(.init(-12)));
    try t.expectEqual(1000, weightOf(.init(std.math.inf(f32))));
    try t.expectEqual(400, weightOf(.init(std.math.nan(f32))));
    try t.expectEqual(551, weightOf(.init(550.5)));
    try t.expect(weightRank(500, 400) < weightRank(300, 400));
    try t.expect(weightRank(700, 550) < weightRank(500, 550));
    const data = @embedFile("../apple_text/fixtures/GpuiTestWeightAxis.ttf");
    const table = ot.Directory.init(data, 0).?.table("fvar".*).?;
    var copy = table[0..36].*;
    try t.expectEqual(100, Axis.read(&copy).?.min);
    std.mem.swap([4]u8, copy[20..24], copy[28..32]);
    try t.expect(Axis.read(&copy) == null);
    for (0..36) |len| try t.expect(Axis.read(copy[0..len]) == null);
}
