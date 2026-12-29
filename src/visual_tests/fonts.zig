//! Fonts and fallback order from crates/gpui_visual_tests/src/render.rs.
//! Zig rewrite under Apache-2.0. See the OFL notices in fonts/ and LICENSE-APACHE.
const std = @import("std");
const f = @import("../font.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
pub const TOFU_FONT = "GpuiVisualTofu";
pub const UI_FONT = "IBM Plex Sans";
pub const MONO_FONT = "Lilex";
pub const FALLBACK_FONTS = [_]Str{ "Noto Sans Arabic", "Noto Sans Hebrew", "Noto Sans Devanagari", "Noto Sans CJK SC", TOFU_FONT };
pub const CJK_FONT = "src/visual_tests/fonts/noto/NotoSansCJKsc-Regular.otf";
pub const CJK_SHA256 = "2c76254f6fc379fddfce0a7e84fb5385bb135d3e399294f6eeb6680d0365b74b";

pub const embedded = [_]Str{
    @embedFile("fonts/ibm-plex-sans/IBMPlexSans-Regular.ttf"),
    @embedFile("fonts/ibm-plex-sans/IBMPlexSans-Italic.ttf"),
    @embedFile("fonts/ibm-plex-sans/IBMPlexSans-SemiBold.ttf"),
    @embedFile("fonts/ibm-plex-sans/IBMPlexSans-SemiBoldItalic.ttf"),
    @embedFile("fonts/lilex/Lilex-Regular.ttf"),
    @embedFile("fonts/lilex/Lilex-Bold.ttf"),
    @embedFile("fonts/lilex/Lilex-Italic.ttf"),
    @embedFile("fonts/lilex/Lilex-BoldItalic.ttf"),
    @embedFile("fonts/GpuiTestColor.ttf"),
    @embedFile("fonts/GpuiTestFallback-Regular.ttf"),
    @embedFile("fonts/GpuiTestFallback-Bold.ttf"),
    @embedFile("fonts/noto/NotoSansArabic-Regular.ttf"),
    @embedFile("fonts/noto/NotoSansHebrew-Regular.ttf"),
    @embedFile("fonts/noto/NotoSansDevanagari-Regular.ttf"),
    @embedFile("fonts/GpuiVisualTofu.ttf"),
};

pub const BundledFonts = struct {
    allocator: Allocator,
    files: [embedded.len + 1]Str,
    pub fn deinit(self: *BundledFonts) void {
        self.allocator.free(self.files[embedded.len]);
        self.* = undefined;
    }
};
/// The upstream 16 MB CJK fixture is provisioned separately, never fetched by the renderer.
pub fn bundledFonts(a: Allocator, io: std.Io) !BundledFonts {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, CJK_FONT, a, .limited(32 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.MissingCjkFont,
        else => return err,
    };
    errdefer a.free(bytes);
    try checkDigest(bytes, CJK_SHA256);
    return .{ .allocator = a, .files = embedded ++ [_]Str{bytes} };
}
fn checkDigest(bytes: Str, want: Str) !void {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), want)) return error.FixtureDigestMismatch;
}
/// Borrowed descriptor for compile-time family names. Do not deinit it.
/// Use fallbackFontsAlloc for runtime overrides or an independently owned list.
pub fn fallbackFonts(comptime families: []const Str) f.FontFallbacks {
    const list = comptime families[0..families.len].* ++ FALLBACK_FONTS;
    return .fromFonts(&list);
}
/// Clone a runtime prefix and the fixture fallback chain into owned storage.
/// Call FontFallbacks.deinit with the same allocator when finished.
pub fn fallbackFontsAlloc(a: Allocator, families: []const Str) !f.FontFallbacks {
    const names = try std.mem.concat(a, Str, &.{ families, &FALLBACK_FONTS });
    defer a.free(names);
    return f.FontFallbacks.fromFonts(names).clone(a);
}

test "visual runtime font overrides precede the complete fallback chain" {
    var owned = try fallbackFontsAlloc(std.testing.allocator, &.{ "Lilex", "GpuiTestFallback" });
    defer owned.deinit(std.testing.allocator);
    try std.testing.expect(owned.eql(fallbackFonts(&.{ "Lilex", "GpuiTestFallback" })));
    try std.testing.expectEqualStrings(TOFU_FONT, owned.families[owned.families.len - 1]);
}

test "visual exact upstream fixture hashes" {
    @setEvalBranchQuota(100000);
    comptime var lines = std.mem.tokenizeScalar(u8, @embedFile("fixtures.sha256"), '\n');
    inline while (comptime lines.next()) |line| {
        try checkDigest(@embedFile(line[66..]), line[0..64]);
    }
    try std.testing.expectError(error.FixtureDigestMismatch, checkDigest("", CJK_SHA256));
}

// crates/gpui_visual_tests/tests/fonts.rs. Inspect source clusters rather
// than glyph IDs, which are face-relative and may be ligatures.
const t = std.testing;
const Renderer = @import("render.zig").SceneRenderer;
fn expectTofu(owner: *Renderer, sample: Str, expected: []const u21) !void {
    const backend = owner.backend.platform();
    const ui = try backend.fontId(.{ .family = UI_FONT, .fallbacks = fallbackFonts(&.{}) });
    const tofu = try backend.fontId(.init(TOFU_FONT));
    var line = try backend.layoutLine(t.allocator, sample, @import("../geometry.zig").px(16), &.{.{ .len = sample.len, .font_id = ui }});
    defer line.deinit(t.allocator);
    var drawn: std.AutoHashMapUnmanaged(u21, void) = .empty;
    defer drawn.deinit(t.allocator);
    for (line.runs.items) |run| {
        if (run.font_id.value != tofu.value) continue;
        for (run.glyphs.items()) |glyph| {
            if (glyph.index >= sample.len) continue;
            const rest = sample[glyph.index..];
            const len = try std.unicode.utf8ByteSequenceLength(rest[0]);
            try drawn.put(t.allocator, try std.unicode.utf8Decode(rest[0..len]), {});
        }
    }
    errdefer std.debug.print("tofu coverage for {s}\n", .{sample});
    try t.expectEqual(expected.len, drawn.count());
    for (expected) |cp| try t.expect(drawn.contains(cp));
}
test "visual bundled fonts cover every script sample" {
    var files = bundledFonts(t.allocator, t.io) catch |err| switch (err) {
        error.MissingCjkFont => return error.SkipZigTest,
        else => return err,
    };
    defer files.deinit();
    const owner = try Renderer.initWithFonts(t.allocator, t.io, &files.files);
    defer owner.deinit();
    const catalog = @import("catalog.zig");
    for (catalog.SCRIPT_SAMPLES ++ catalog.WRAPPED_SCRIPT_SAMPLES) |sample| try expectTofu(owner, sample[1], &.{});
}
test "visual non-CJK fixtures shape, tofu covers BMP supplementary and consecutive characters" {
    var files: ?BundledFonts = bundledFonts(t.allocator, t.io) catch |err| switch (err) {
        error.MissingCjkFont => null,
        else => return err,
    };
    defer if (files) |*bundle| bundle.deinit();
    const owner = try Renderer.initWithFonts(t.allocator, t.io, if (files) |*bundle| &bundle.files else &embedded);
    defer owner.deinit();
    const catalog = @import("catalog.zig");
    for (catalog.SCRIPT_SAMPLES[0..6]) |sample| try expectTofu(owner, sample[1], &.{});
    try expectTofu(owner, catalog.WRAPPED_SCRIPT_SAMPLES[1][1], &.{});
    for ([_]u21{ 0x10000, 0x10001, 0x16a0, 0xe000, 0xf0000 }) |cp| {
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &buf);
        try expectTofu(owner, buf[0..len], &.{cp});
    }
    try expectTofu(owner, "\u{E000}\u{F0000}\u{1F600}", &.{ 0xE000, 0xF0000, 0x1F600 });
}
