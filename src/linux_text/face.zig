//! Face identity, variable coordinates and metrics for the Apache-2.0 Zig
//! rewrite of crates/gpui_renderer_wgpu/src/cosmic_text_system.rs,
//! zed-font-kit 94b0f28 src/matching.rs, cosmic-text 0.19 src/font/system.rs,
//! and the metrics paths in swash and skrifa 0.40.
const std = @import("std");
const Allocator = std.mem.Allocator;
const n = @import("native.zig");
const f = @import("../font.zig");
const matching = @import("../font/matching.zig");
const design = @import("metrics.zig");
const ot = @import("../font/opentype.zig");
const p = @import("../text_system/platform.zig");

/// Normalize variable coordinates and the explicit cascade's target weight.
pub fn weightOf(value: f.FontWeight) u16 {
    if (std.math.isNan(value.value)) return 400;
    return @intFromFloat(std.math.clamp(@round(value.value), 1, 1000));
}

/// Font-kit matches integral face weights against the unrounded query.
/// Preserve which side of the rounded value was requested, including exact
/// equality, without caching a distinct selection for every fractional value.
pub fn selectionWeight(weight: f.FontWeight) f.FontWeight {
    const rounded: f32 = @floatFromInt(weightOf(weight));
    if (weight.value < rounded) return .init(rounded - 0.25);
    if (weight.value > rounded) return .init(rounded + 0.25);
    return .init(rounded);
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

fn weightRank(weight: u16, target: f32) u32 {
    // Within each tier the nearest face is simply the heaviest below the
    // request or the lightest above it. Keep the query fractional.
    const candidate: f32 = @floatFromInt(weight);
    const tier: u32 = matching.weightTier(candidate, target);
    return (tier << 16) | (if (candidate < target) ~weight else weight);
}

// GPUI selects the primary face with the original font-kit query before
// rounding for cosmic-text's variable coordinates and fallback cascade.
const MatchWeight = union(enum) {
    primary: f32,
    fallback: u16,

    fn score(self: MatchWeight, w: u16) u32 {
        return switch (self) {
            .primary => |target| weightRank(w, target),
            .fallback => |target| distance(w, target),
        };
    }
};

/// The AutoFallback rule in Skrifa's glyf scaler. Instructed TrueType
/// and PostScript outlines go through their own interpreters.
pub fn usesAutoHinting(dir: ot.Directory) bool {
    const maxp = dir.table("maxp".*) orelse &.{};
    return dir.table("glyf".*) != null and
        (maxp.len < 28 or ot.be16(maxp, 26) == 0) and
        (dir.table("fpgm".*) orelse @as([]const u8, &.{})).len == 0 and
        (dir.table("prep".*) orelse @as([]const u8, &.{})).len == 0;
}

const ScalerFile = struct {
    bytes: []const u8,
    allocator: Allocator,

    pub fn deinit(self: *ScalerFile) void {
        self.allocator.free(self.bytes);
    }
};

pub const ScalerData = @import("../arc_cow.zig").Arc(ScalerFile);

/// Skrifa 0.40 src/charmap.rs iterates only format 4 and 12 subtables
/// when assigning autohint scripts. A format 13 last-resort glyph can
/// cover every script in Unicode. Enumerating its mappings in FreeType
/// assigns it an arbitrary script instead of the unassigned-glyph style.
///
/// Probe the original directory when dest is null. Read the original
/// even when filtering a duplicate, as TTC members can share tables.
fn filterCharmap(dir: ot.Directory, dest: ?[]u8) bool {
    if (!usesAutoHinting(dir)) return false;
    const cmap = dir.table("cmap".*) orelse return false;
    if (cmap.len < 4 or ot.be16(cmap, 0) != 0) return false;
    const records = ot.records(cmap, 4, ot.be16(cmap, 2), 8) orelse return false;
    var supported = false;
    var unsupported = false;
    for (0..records.len / 8) |i| {
        const record = records[i * 8 ..];
        const platform = ot.be16(record, 0);
        const encoding = ot.be16(record, 2);
        if (platform != 0 and !(platform == 3 and (encoding <= 1 or encoding == 10))) continue;
        const start = ot.be32(record, 4);
        if (start < 4 + records.len) continue;
        const subtable = ot.resolve(cmap, start) orelse continue;
        if (subtable.len < 2) continue;
        switch (ot.be16(subtable, 0)) {
            4, 12 => supported = true,
            // Format 14 augments a base map with variation selectors.
            14 => continue,
            else => {
                unsupported = true;
                const output = dest orelse return true;
                // An unknown platform is ignored by FT_Select_Charmap(UNICODE).
                // Leave the shared subtable intact for other encoding records.
                const offset = @intFromPtr(record.ptr) - @intFromPtr(dir.file.ptr);
                @memset(output[offset..][0..2], 0xff);
            },
        }
    }
    if (unsupported and !supported) {
        // Without any Unicode cmap FreeType creates one from PostScript
        // glyph names. An empty format 12 prevents those synthetic Latin
        // hints on glyphs whose names happen to be letters.
        const empty = [_]u8{
            0, 0, 0, 1, // one encoding record
            0, 3, 0, 10, 0, 0, 0, 12, // Windows UCS-4
            0, 12, 0, 0, 0, 0, 0, 16, // format and length
            0, 0, 0, 0, 0, 0, 0, 0, // language and group count
        };
        const offset = @intFromPtr(cmap.ptr) - @intFromPtr(dir.file.ptr);
        if (cmap.len >= empty.len) @memcpy(dest.?[offset..][0..empty.len], &empty);
    }
    return unsupported;
}

/// One immutable scaler view per affected file, shared across collection
/// members, glyphs and weights. Ordinary faces require no additional copy.
/// Complete all edits before exposing any bytes to FT_New_Memory_Face.
fn scalerData(a: Allocator, dir: ot.Directory, shared: ?ScalerData) !?ScalerData {
    if (!filterCharmap(dir, null)) return null;
    if (shared) |data| return data.clone();
    const copy = try a.dupe(u8, dir.file);
    errdefer a.free(copy);
    _ = filterCharmap(dir, copy);
    if (std.mem.eql(u8, dir.file[0..4], "ttcf")) {
        // The backend supports the low 16 bits of a face index.
        const count = @min(ot.be32(dir.file, 8), 65536);
        for (0..count) |i| {
            const other = ot.Directory.init(dir.file, @intCast(i)) orelse continue;
            if (other.entries.ptr != dir.entries.ptr) _ = filterCharmap(other, copy);
        }
    }
    return try ScalerData.init(a, .{ .allocator = a, .bytes = copy });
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
    scaler_data: ?ScalerData = null,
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
    emoji: bool = false,
    mono: bool,
    // Keys borrow the loaded descriptors. The backend owns those instances.
    instances: std.HashMapUnmanaged(f.Font, f.FontId, f.Font.Context, 80) = .empty,

    pub fn init(a: Allocator, api: *const n.Api, library: n.Library, data: p.FontData, shared: ?ScalerData) !Face {
        const dir = ot.Directory.init(data.data, data.index) orelse return error.InvalidFontData;
        if (data.data.len > std.math.maxInt(i32) or data.index > 0xffff) return error.InvalidFontData;
        var owned = try scalerData(a, dir, shared);
        errdefer if (owned) |*view| view.deinit();
        const source = if (owned) |view| view.asRef().bytes else data.data;
        var ft: *n.Face = undefined;
        const status = api.ft.New_Memory_Face(library, source.ptr, @intCast(source.len), @intCast(data.index), &ft);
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
            .scaler_data = owned,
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
        result.emoji = std.mem.find(u8, ps, "Emoji") != null;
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
        if (self.scaler_data) |*view| view.deinit();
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

    /// Only matching weights enter the script and common family passes.
    pub fn supportsWeight(self: *const Face, requested: u16) bool {
        return self.weight == requested or self.drawnWeight(requested) == requested;
    }

    /// Lexicographic FontMatchKey, with database order breaking ties.
    /// Explicit user fallbacks instead use style first, then weight distance.
    pub fn automaticRank(self: *const Face, weight: u16, primary: *const Face) u64 {
        const style: u64 = if (self.style == primary.style) 0 else if (self.style == .normal or primary.style == .normal) 2 else 1;
        return (@as(u64, @intFromBool(!self.emoji)) << 42) |
            (@as(u64, distance(weight, self.weight)) << 26) |
            (@as(u64, distance(primary.width, self.width)) << 22) |
            (style << 20) | (@as(u64, self.weight) << 4) | self.width;
    }

    pub fn rank(self: *const Face, target: MatchWeight, style: f.FontStyle) u32 {
        const fallback = target == .fallback;
        const style_rank: u32 = if (fallback) @intFromBool(self.style != style) else matching.styleRank(self.style, style);
        const stretch: u32 = if (fallback) 0 else if (self.width <= 5) 5 - self.width else self.width - 1;
        var score: u32 = std.math.maxInt(u32);
        if (self.axis) |axis| {
            var bytes = axis.instances;
            while (bytes.len != 0) : (bytes = bytes[axis.stride..]) {
                const w = axis.clamp(fixed(bytes, axis.offset));
                score = @min(score, target.score(w));
            }
        }
        if (score == std.math.maxInt(u32)) {
            const w = self.drawnWeight(self.weight);
            score = target.score(w);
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

/// Resolve the unscaled public and shaping metrics together, once per
/// physical instance. The HarfBuzz coordinates are borrowed during read.
pub fn instanceMetrics(hb: *const n.HarfBuzz, face: *Face, font: n.HbFont) design.Metrics {
    var count: u32 = 0;
    const ptr = hb.font_get_var_coords_normalized(font, &count);
    const coords: []const i32 = if (ptr == null or count == 0) &.{} else ptr[0..count];
    const dir = ot.Directory.init(face.file.data, face.file.index).?;
    var result = design.read(dir, hb.face_get_upem(face.hb), coords);
    // OS/2 before version 2 omits both heights. Use this instance's
    // unscaled glyph tops, including its variation coordinates.
    if (result.font.cap_height == 0) result.font.cap_height = glyphTop(hb, face, font, 'H');
    if (result.font.x_height == 0) result.font.x_height = glyphTop(hb, face, font, 'x');
    return result;
}

fn glyphTop(hb: *const n.HarfBuzz, face: *const Face, font: n.HbFont, ch: u21) f32 {
    const glyph = face.glyph(hb, ch) orelse return 0;
    var extents: n.GlyphExtents = undefined;
    if (hb.font_get_glyph_extents(font, glyph.value, &extents) == 0) return 0;
    return @floatFromInt(extents.y_bearing);
}

pub fn metrics(hb: *const n.HarfBuzz, face: *Face, font: n.HbFont) f.FontMetrics {
    return instanceMetrics(hb, face, font).font;
}

test "Linux OpenType weight normalization and malformed axes" {
    const t = std.testing;
    try t.expectEqual(1, weightOf(.init(-12)));
    try t.expectEqual(1000, weightOf(.init(std.math.inf(f32))));
    try t.expectEqual(400, weightOf(.init(std.math.nan(f32))));
    try t.expectEqual(551, weightOf(.init(550.5)));
    try t.expect(weightRank(500, 400) < weightRank(300, 400));
    try t.expect(weightRank(500, 449) < weightRank(400, 449));
    try t.expect(weightRank(500, 400.25) < weightRank(400, 400.25));
    try t.expect(weightRank(500, 449.75) < weightRank(400, 449.75));
    try t.expect(weightRank(400, 499.75) < weightRank(500, 499.75));
    try t.expect(weightRank(700, 500.25) < weightRank(500, 500.25));
    try t.expect(weightRank(300, 399.75) < weightRank(400, 399.75));
    try t.expect(weightRank(400, 450) < weightRank(500, 450));
    try t.expect(weightRank(400, 499) < weightRank(498, 499));
    try t.expect(weightRank(499, 499) < weightRank(400, 499));
    try t.expect(weightRank(700, 550) < weightRank(500, 550));
    const data = @embedFile("../apple_text/fixtures/GpuiTestWeightAxis.ttf");
    const table = ot.Directory.init(data, 0).?.table("fvar".*).?;
    var copy = table[0..36].*;
    try t.expectEqual(100, Axis.read(&copy).?.min);
    std.mem.swap([4]u8, copy[20..24], copy[28..32]);
    try t.expect(Axis.read(&copy) == null);
    for (0..36) |len| try t.expect(Axis.read(copy[0..len]) == null);
}
