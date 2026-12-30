//! Browser check of GPUI's missing-glyph subscription. The test page loads
//! the second family only after the foreground callback requests it.
const std = @import("std");
const ui = @import("zgpui");
const allocator = ui.web.entry.allocator;
const devanagari = "हिन्दी";
const sample = "A界😀👨‍👩‍👧‍👦か\u{3099}";
const expected = [_][]const u8{ "界", "か\u{3099}", "हि", "न्दी", "\u{10000}" };
var received: u32 = 0;

fn collect(batch: []const ui.MissingGlyph, _: *ui.App) void {
    for (batch) |item| {
        if (received >= expected.len or !std.mem.eql(u8, expected[received], item.grapheme) or item.font_class != .monospace) {
            received = std.math.maxInt(u32);
            return;
        }
        received += 1;
    }
}

fn layout(system: ui.PlatformTextSystem, id: ui.FontId, text: []const u8) !ui.LineLayout {
    return system.layoutLine(allocator, text, ui.px(24), &.{.{ .len = text.len, .font_id = id }});
}

fn policies(web: *ui.web.WebTextSystem, id: ui.FontId) !void {
    const saved = web.policy;
    defer web.policy = saved;
    for ([_]ui.web.CanvasFontFallback{ .disabled, .emoji_and_cjk }, [_]usize{ 4, 0 }) |policy, expected_count| {
        web.policy = policy;
        var line = try layout(web.platform(), id, sample);
        defer line.deinit(allocator);
        var count: usize = 0;
        for (line.runs.items) |run| for (run.glyphs.items()) |glyph| {
            if (glyph.id.value == 0) count += 1;
        };
        if (count != expected_count) return error.IncorrectFallbackPolicy;
    }
}

pub fn check(cx: *ui.App, web: *ui.web.WebTextSystem, phase: u32) !u32 {
    const system = web.platform();
    if (phase == 1) return received;
    const id = try system.fontId(.{ .family = "Lilex" });
    if (phase == 0) {
        try policies(web, id);
        var sub = try cx.onMissingGlyphs(collect);
        sub.detach();
        var line = try layout(system, id, sample);
        defer line.deinit(allocator);
        var emoji: usize = 0;
        var missing: usize = 0;
        for (line.runs.items) |run| for (run.glyphs.items()) |glyph| {
            if (glyph.id.value == 0) {
                missing += 1;
            } else if (glyph.is_emoji) {
                if (run.font_id.eql(id)) return error.ExpectedCanvasFallback;
                emoji += 1;
            }
        };
        if (emoji != 2 or missing != 2) return error.InvalidMixedCoverage;
        var before = try layout(system, id, devanagari);
        defer before.deinit(allocator);
        for (before.runs.items) |run| for (run.glyphs.items()) |glyph| {
            if (glyph.id.value != 0) return error.UnexpectedDevanagari;
        };
    } else {
        const installed = try system.fontId(.{ .family = "Noto Sans Devanagari" });
        var after = try layout(system, id, devanagari);
        defer after.deinit(allocator);
        if (after.runs.items.len != 1 or !after.runs.items[0].font_id.eql(installed)) return error.WrongFallbackFace;
        var ink = false;
        for (after.runs.items[0].glyphs.items()) |glyph| {
            if (glyph.id.value == 0) return error.UnresolvedAfterRegistration;
            const params = ui.RenderGlyphParams{ .font_id = installed, .glyph_id = glyph.id, .font_size = ui.px(24), .scale_factor = 1 };
            const bounds = try system.glyphRasterBounds(params);
            var bitmap = try system.rasterizeGlyph(allocator, params, bounds);
            defer bitmap.deinit(allocator);
            for (bitmap.data) |alpha| if (alpha != 0) {
                ink = true;
                break;
            };
        }
        if (!ink) return error.EmptyDevanagari;
        // A second delivery proves the subscription stayed live across
        // the font-generation change. Only the non-BMP probe is missing.
        var probe = try layout(system, id, expected[4]);
        defer probe.deinit(allocator);
    }
    return 0;
}
