//! Color glyph coverage and fallback classification. Apache-2.0 Zig rewrite
//! of crates/gpui/src/text_system/font_face_info.rs. No dependency on a
//! shaping engine, platform font object or raster library.
const std = @import("std");
const font = @import("../font.zig");
const ot = @import("opentype.zig");
const bitmap = @import("bitmap.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

/// Choose whether the rasterizer supports COLRv1 paint graphs.
pub const ColrSupport = enum { layers, layers_and_paint_graphs };
/// A rasterizer that ignores bitmap tables draws the available outlines.
pub const ColorBitmapSupport = enum { drawn, not_drawn };
pub const ColorGlyphSupport = struct {
    colr: ColrSupport,
    bitmaps: ColorBitmapSupport,
};

/// A compact sorted list of color glyph IDs and the face's spacing class.
/// Malformed or unreadable faces default to proportional with no color.
/// Only allocation failure propagates as an error.
pub const FontFaceInfo = struct {
    color_glyphs: []const u16 = &.{},
    fallback_class: font.FallbackFontClass = .proportional,

    /// Read a standalone TTF/OTF (index 0) or a member of a collection.
    pub fn fromFontData(allocator: Allocator, data: Bytes, face_index: u32, support: ColorGlyphSupport) Allocator.Error!FontFaceInfo {
        const directory = ot.Directory.init(data, face_index) orelse return .{};
        return fromTables(allocator, directory, support);
    }

    fn lookup(provider: anytype, comptime tag: *const [4]u8) ?Bytes {
        const T = @TypeOf(provider);
        if (comptime @typeInfo(T) == .@"fn" or (@typeInfo(T) == .pointer and @typeInfo(@typeInfo(T).pointer.child) == .@"fn")) {
            return provider(tag.*);
        }
        return provider.table(tag.*);
    }

    /// Pass a function ([4]u8) -> ?[]const u8 or an object exposing table(tag).
    /// Returned buffers must remain valid until this call finishes. A provider
    /// that allocates tables can use a temporary arena for their lifetime.
    pub fn fromTables(allocator: Allocator, provider: anytype, support: ColorGlyphSupport) Allocator.Error!FontFaceInfo {
        const head = lookup(provider, "head");
        const hhea = lookup(provider, "hhea");
        const maxp = lookup(provider, "maxp");
        if (head == null or hhea == null or maxp == null) return .{};
        if (head.?.len < 54 or hhea.?.len < 36 or maxp.?.len < 6) return .{};
        const em = ot.be16(head.?, 18);
        const count = ot.be16(maxp.?, 4);
        if (count == 0 or em < 16 or em > 16384) return .{};

        var result: FontFaceInfo = .{};
        if (lookup(provider, "post")) |post| {
            if (post.len >= 32 and ot.be32(post, 12) != 0) result.fallback_class = .monospace;
        }

        var layers: ot.Layers = .{};
        if (lookup(provider, "COLR")) |colr| {
            if (colr.len >= 14 and ot.hasPalettes(lookup(provider, "CPAL") orelse &.{})) {
                layers = .init(colr, support.colr == .layers_and_paint_graphs);
            }
        }
        var strike: ?bitmap.Strike = null;
        var cbdt: ?bitmap.Cbdt = null;
        if (support.bitmaps == .drawn) {
            if (lookup(provider, "CBDT")) |data| {
                if (lookup(provider, "CBLC")) |locations| cbdt = .init(data, locations);
            }
            if (lookup(provider, "sbix")) |data| strike = .largest(data, count);
        }
        if (layers.bases.len == 0 and layers.paints.len == 0 and strike == null and cbdt == null) return result;

        var ids: std.ArrayList(u16) = .empty;
        errdefer ids.deinit(allocator);
        for (0..count) |i| {
            const id: u16 = @intCast(i);
            // A selected sbix strike supersedes CBDT, even for empty images.
            if (layers.contains(id) or (if (strike) |s| s.hasImage(id) else if (cbdt) |c| c.hasImage(id) else false)) {
                try ids.append(allocator, id);
            }
        }
        result.color_glyphs = try ids.toOwnedSlice(allocator);
        return result;
    }

    pub fn clone(self: FontFaceInfo, allocator: Allocator) Allocator.Error!FontFaceInfo {
        return .{ .color_glyphs = try allocator.dupe(u16, self.color_glyphs), .fallback_class = self.fallback_class };
    }

    pub fn deinit(self: *FontFaceInfo, allocator: Allocator) void {
        allocator.free(self.color_glyphs);
        self.* = .{};
    }

    pub fn isColorGlyph(self: FontFaceInfo, glyph_id: font.GlyphId) bool {
        const id = std.math.cast(u16, glyph_id.value) orelse return false;
        return std.sort.binarySearch(u16, self.color_glyphs, id, order) != null;
    }

    fn order(id: u16, candidate: u16) std.math.Order {
        return std.math.order(id, candidate);
    }

    pub fn fallbackClass(self: FontFaceInfo) font.FallbackFontClass {
        return self.fallback_class;
    }
};

// Apache-2.0 fixtures from crates/gpui/test_fonts. make_test_color_font.py
// assigns A to glyph 1 and m to glyph 3 in both files.
const color_font = @embedFile("fixtures/GpuiTestColor.ttf");
const color_v1_font = @embedFile("fixtures/GpuiTestColorV1.ttf");
const layers_only = ColorGlyphSupport{ .colr = .layers, .bitmaps = .drawn };
const graphs = ColorGlyphSupport{ .colr = .layers_and_paint_graphs, .bitmaps = .drawn };

fn checkFixture(allocator: Allocator, data: Bytes, support: ColorGlyphSupport, expected: bool) !void {
    var info = try FontFaceInfo.fromFontData(allocator, data, 0, support);
    defer info.deinit(allocator);
    const dir = ot.Directory.init(data, 0).?;
    var tables = try FontFaceInfo.fromTables(allocator, dir, support);
    defer tables.deinit(allocator);
    var copy = try info.clone(allocator);
    defer copy.deinit(allocator);
    for ([_]FontFaceInfo{ info, tables, copy }) |face| {
        try testing.expectEqual(expected, face.isColorGlyph(.init(1)));
        try testing.expect(!face.isColorGlyph(.init(3)));
        try testing.expect(!face.isColorGlyph(.init(65537)));
        try testing.expectEqual(font.FallbackFontClass.proportional, face.fallbackClass());
        try testing.expectEqual(@as(usize, @intFromBool(expected)), face.color_glyphs.len);
    }
}

test "upstream COLR layers and paint graphs by file and individual tables" {
    try checkFixture(testing.allocator, color_font, layers_only, true);
    try checkFixture(testing.allocator, color_v1_font, layers_only, false);
    try checkFixture(testing.allocator, color_v1_font, graphs, true);
    try testing.checkAllAllocationFailures(testing.allocator, checkFixture, .{ color_font, graphs, true });
}

const Override = struct {
    dir: ot.Directory,
    tag: [4]u8,
    replacement: ?Bytes,
    lookups: usize = 0,

    pub fn table(self: *Override, tag: [4]u8) ?Bytes {
        self.lookups += 1;
        if (std.mem.eql(u8, &tag, &self.tag)) return self.replacement;
        return self.dir.table(tag);
    }

    fn read(self: *Override) !FontFaceInfo {
        return FontFaceInfo.fromTables(testing.allocator, self, graphs);
    }
};

test "missing or unusable palettes and disabled bitmap lookups" {
    const Provider = struct {
        fn table(tag: [4]u8) ?Bytes {
            if (std.mem.eql(u8, &tag, "CPAL")) return null;
            for ([_]Bytes{ "CBDT", "CBLC", "sbix" }) |disabled| {
                if (std.mem.eql(u8, &tag, disabled)) @panic("bitmap lookup was disabled");
            }
            return ot.Directory.init(color_font, 0).?.table(tag);
        }
    };
    const support = ColorGlyphSupport{ .colr = .layers, .bitmaps = .not_drawn };
    var disabled = try FontFaceInfo.fromTables(testing.allocator, Provider.table, support);
    defer disabled.deinit(testing.allocator);
    try testing.expect(!disabled.isColorGlyph(.init(1)));

    const dir = ot.Directory.init(color_font, 0).?;
    const palette = dir.table("CPAL".*).?;
    var empty = palette[0..18].*;
    empty[3] = 0;
    var invalid_index = palette[0..18].*;
    @memset(invalid_index[12..14], 0xff);
    var version = palette[0..18].*;
    version[1] = 2;
    for ([_]Bytes{ &@as([12]u8, @splat(0)), &empty, &invalid_index, palette[0..12], palette[0 .. palette.len - 1], &version }) |bad| {
        var provider = Override{ .dir = dir, .tag = "CPAL".*, .replacement = bad };
        var info = try provider.read();
        defer info.deinit(testing.allocator);
        try testing.expect(!info.isColorGlyph(.init(1)));
    }
}

test "paint graphs require a valid root format and enough bytes for that format" {
    const dir = ot.Directory.init(color_v1_font, 0).?;
    var colr = dir.table("COLR".*).?[0..55].*;
    var provider = Override{ .dir = dir, .tag = "COLR".*, .replacement = &colr };
    // Root PaintGlyph at offset 44 needs six bytes. Children are read by the rasterizer.
    for ([_]usize{ 44, 49, 50 }) |len| {
        provider.replacement = colr[0..len];
        var info = try provider.read();
        defer info.deinit(testing.allocator);
        try testing.expectEqual(len == 50, info.isColorGlyph(.init(1)));
    }
    colr[44] = 255;
    provider.replacement = &colr;
    var unknown = try provider.read();
    defer unknown.deinit(testing.allocator);
    try testing.expect(!unknown.isColorGlyph(.init(1)));
}

test "fallback classification requires valid metrics and follows post isFixedPitch" {
    const dir = ot.Directory.init(color_font, 0).?;
    var post = dir.table("post".*).?[0..32].*;
    post[12] = 1;
    var provider = Override{ .dir = dir, .tag = "post".*, .replacement = &post };
    var mono = try provider.read();
    defer mono.deinit(testing.allocator);
    try testing.expectEqual(font.FallbackFontClass.monospace, mono.fallbackClass());
    provider.replacement = post[0..31];
    var truncated = try provider.read();
    defer truncated.deinit(testing.allocator);
    try testing.expectEqual(font.FallbackFontClass.proportional, truncated.fallbackClass());
    for ([_][4]u8{ "head".*, "hhea".*, "maxp".* }, [_]usize{ 54, 36, 6 }) |tag, min| {
        provider.tag = tag;
        for ([_]?Bytes{ null, dir.table(tag).?[0 .. min - 1] }) |invalid| {
            provider.replacement = invalid;
            provider.lookups = 0;
            var info = try provider.read();
            defer info.deinit(testing.allocator);
            try testing.expectEqual(0, info.color_glyphs.len);
            try testing.expectEqual(3, provider.lookups);
        }
    }
    provider.tag = "maxp".*;
    provider.replacement = &@as([6]u8, @splat(0));
    var empty = try provider.read();
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(0, empty.color_glyphs.len);
    provider.tag = "head".*;
    var head = dir.table(provider.tag).?[0..54].*;
    provider.replacement = &head;
    for ([_]u16{ 0, 15, 16, 16384, 16385, 65535 }) |em| {
        std.mem.writeInt(u16, head[18..20], em, .big);
        var info = try provider.read();
        defer info.deinit(testing.allocator);
        try testing.expectEqual(em >= 16 and em <= 16384, info.isColorGlyph(.init(1)));
    }
}

test "collection offsets are file-relative, including extended v2.1 directories" {
    var file = @as([40]u8, @splat(0)) ++ color_font.*;
    @memcpy(file[0..4], "ttcf");
    file[5] = 2;
    file[11] = 2;
    file[19] = 40;
    const count = ot.be16(&file, 44);
    for (0..count) |i| {
        const pos = 40 + 12 + i * 16 + 8;
        std.mem.writeInt(u32, file[pos..][0..4], ot.be32(&file, pos) + 40, .big);
    }
    for ([_]u32{ 0, 1, 2, std.math.maxInt(u32) }) |index| {
        var info = try FontFaceInfo.fromFontData(testing.allocator, &file, index, layers_only);
        defer info.deinit(testing.allocator);
        try testing.expectEqual(index == 1, info.isColorGlyph(.init(1)));
    }
    file[7] = 1;
    file[35] = 1;
    file[39] = 40;
    var extended = try FontFaceInfo.fromFontData(testing.allocator, &file, 0, graphs);
    defer extended.deinit(testing.allocator);
    try testing.expect(extended.isColorGlyph(.init(1)));
    var single = try FontFaceInfo.fromFontData(testing.allocator, color_font, 1, layers_only);
    defer single.deinit(testing.allocator);
    try testing.expectEqual(0, single.color_glyphs.len);
}

test "truncated and randomly damaged font files only yield sorted in-range glyphs" {
    var prng = std.Random.DefaultPrng.init(0xface_8033604e);
    const rng = prng.random();
    var bytes = color_v1_font.*;
    for (0..bytes.len + 1000) |i| {
        bytes = color_v1_font.*;
        const len = @min(i, bytes.len);
        if (i >= bytes.len) {
            for (0..4) |_| bytes[rng.uintLessThan(usize, bytes.len)] = rng.int(u8);
        }
        var info = try FontFaceInfo.fromFontData(testing.allocator, bytes[0..len], 0, graphs);
        defer info.deinit(testing.allocator);
        if (len < 1006) try testing.expectEqual(0, info.color_glyphs.len);
        for (info.color_glyphs, 0..) |id, j| {
            if (j != 0) try testing.expect(id > info.color_glyphs[j - 1]);
            try testing.expect(info.isColorGlyph(.init(id)));
        }
    }
}

test "upstream Lilex is monospace when read as a file or as separate tables" {
    // Unmodified upstream assets/fonts/lilex, licensed under the adjacent OFL.txt.
    const data = @embedFile("fixtures/lilex/Lilex-Regular.ttf");
    var info = try FontFaceInfo.fromFontData(testing.allocator, data, 0, graphs);
    defer info.deinit(testing.allocator);
    const dir = ot.Directory.init(data, 0).?;
    var tables = try FontFaceInfo.fromTables(testing.allocator, dir, graphs);
    defer tables.deinit(testing.allocator);
    for ([_]FontFaceInfo{ info, tables }) |face| {
        try testing.expectEqual(font.FallbackFontClass.monospace, face.fallbackClass());
        try testing.expectEqual(0, face.color_glyphs.len);
    }
}

test "COLR combines with bitmap coverage and a selected sbix strike takes precedence over CBDT" {
    const Provider = struct {
        sbix: ?Bytes = null,
        // Only glyph 2 has a CBDT image. The color fixture supplies COLR glyph 1.
        const cbdt = [_]u8{ 0, 3, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 1, 0x89 };
        const cblc = [_]u8{ 0, 3, 0, 0, 0, 0, 0, 1, 0, 0, 0, 56, 0, 0, 0, 20, 0, 0, 0, 1 } ++
            @as([28]u8, @splat(0)) ++ [_]u8{
            0, 2, 0, 2,  16, 16, 32, 1, 0, 2, 0, 2,  0, 0, 0, 8,
            0, 3, 0, 17, 0,  0,  0,  4, 0, 0, 0, 10,
        };
        pub fn table(self: @This(), tag: [4]u8) ?Bytes {
            if (std.mem.eql(u8, &tag, "CBDT")) return &cbdt;
            if (std.mem.eql(u8, &tag, "CBLC")) return &cblc;
            if (std.mem.eql(u8, &tag, "sbix")) return self.sbix;
            return ot.Directory.init(color_font, 0).?.table(tag);
        }
    };
    var combined = try FontFaceInfo.fromTables(testing.allocator, Provider{}, graphs);
    defer combined.deinit(testing.allocator);
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, combined.color_glyphs);

    // A valid empty strike means glyph 2 falls back to its outline.
    const sbix = [_]u8{ 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 12, 0, 20, 0, 72 } ++ @as([20]u8, @splat(0));
    var selected = try FontFaceInfo.fromTables(testing.allocator, Provider{ .sbix = &sbix }, graphs);
    defer selected.deinit(testing.allocator);
    try testing.expectEqualSlices(u16, &.{1}, selected.color_glyphs);
}
