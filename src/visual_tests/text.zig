//! Zig rewrite under Apache-2.0 of crates/gpui_visual_tests/src/scenes/text.rs.
const cells = @import("cells.zig");
const fonts = @import("fonts.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const catalog = @import("catalog.zig");
const rgb = @import("scene.zig").rgb;
const Div = cells.Div;
const V = cells.SceneView;
const Str = cells.Str;
const px = g.px;
const mono = fonts.MONO_FONT;
const ui = fonts.UI_FONT;
const StyledText = @import("../text.zig").StyledText;
pub fn span(start: usize, end: usize, s: style.HighlightStyle) style.HighlightSpan {
    return .{ .start = start, .end = end, .style = s };
}
pub fn highlighted(v: *V, value: Str, spans: []const style.HighlightSpan) !StyledText {
    return (try StyledText.init(v.a, value)).withHighlights(spans);
}
pub fn build(v: *V) !Div {
    return switch (v.spec.kind.?) {
        .text_sizes => sizes(v),
        .text_contrast => contrast(v),
        .text_subpixel => subpixel(v),
        .text_baselines => baselines(v),
        .text_shaping => shaping(v),
        .text_wrap => wrap(v),
        .text_decorations => decorations(v),
        .text_scripts => scripts(v),
        else => unreachable,
    };
}
fn scripts(v: *V) !Div {
    var root = (try v.root()).gap2();
    for (catalog.SCRIPT_SAMPLES) |sample| root = root.child((try v.row(sample[0])).child((try v.div()).textSize(px(20)).child(sample[1])));
    var wrapped = (try v.div()).flex().gap4().itemsStart();
    for (catalog.WRAPPED_SCRIPT_SAMPLES) |sample| wrapped = wrapped.child((try v.div()).w(px(200)).p1().bg(v.p.surface).textSize(px(16)).child(sample[1]));
    return root.child((try v.row("wrapped")).child(wrapped)).child((try v.row("not covered")).child((try v.div()).textSize(px(20)).child("private use \u{E000}\u{E001}, \u{F0000}\u{F0001}")));
}
fn sizes(v: *V) !Div {
    var root = (try v.root()).gap2().child(try v.header(&.{ "Plex Regular", "Plex SemiBold Italic", "Lilex Regular", "Lilex Bold" }, 350));
    const faces = [_]f.Font{ .init(ui), .{ .family = ui, .weight = .SEMIBOLD, .style = .italic }, .init(mono), f.Font.init(mono).bold() };
    for ([_]f32{ 8, 9, 10, 11, 12, 13, 14, 16, 20, 32, 48 }) |sz| {
        var line = (try v.div()).flex().gap4();
        for (faces) |face| line = line.child((try v.div()).w(px(350)).flexNone().whitespaceNowrap().font(face).textSize(px(sz)).child("Hxbg 0Oo1lI"));
        root = root.child((try v.row(try v.fmt("{d} px", .{sz}))).child(line));
    }
    return root;
}
fn contrast(v: *V) !Div {
    const p = v.p;
    const light = p.backdrop == .light;
    const values = if (light) [_]u32{ 0, 0x333333, 0x555555, 0x777777, 0x999999, 0, 0xdc2626, 0 } else [_]u32{ 0xffffff, 0xcccccc, 0xaaaaaa, 0x888888, 0x666666, 0, 0xf87171, 0 };
    var root = (try v.root()).gap2().child(try v.header(&.{ "Plex 11", "Plex 13", "Plex 16", "Lilex 13" }, 210));
    for (values, 0..) |value, r| {
        const name: Str = switch (r) {
            5 => "accent",
            7 => "on accent",
            else => try v.fmt("#{x:0>6}", .{value}),
        };
        const color = switch (r) {
            5 => p.accent,
            7 => p.accent_text,
            else => rgb(value),
        };
        var line = (try v.div()).flex().gap4();
        for ([_]f32{ 11, 13, 16, 13 }, 0..) |sz, i| {
            const sample: Str = switch (i) {
                0, 1 => "The quick brown fox jumps over",
                2 => "The quick brown fox jumps",
                else => "fn main() { let x = 1; }",
            };
            const el = (try v.div()).w(px(210)).flexNone().px1().py0p5().lineHeight(px(24)).whitespaceNowrap().overflowHidden().fontFamily(if (i == 3) mono else ui).textSize(px(sz)).textColor(color).child(sample);
            line = line.child(if (r == 7) el.bg(p.accent) else el);
        }
        root = root.child((try v.row(name)).child(line));
    }
    return root;
}
fn subpixel(v: *V) !Div {
    var root = (try v.root()).gap2().child(try v.header(&.{ "Plex 13", "Lilex 13" }, 160));
    for (0..8) |i| {
        const offset = cells.float(i) / 8;
        var line = (try v.div()).flex().gap4();
        for ([_]Str{ ui, mono }) |family| {
            const tick = (try v.at(8, 0)).hFull().w(px(1)).child(try v.painted(cells.Marker{ .v = v, .kind = .reference }));
            const word = (try v.at(12 + offset, 8)).fontFamily(family).textSize(px(13)).whitespaceNowrap().child("illusion|");
            line = line.child((try v.box(160, 36)).relative().flexNone().bg(v.p.surface).child(tick).child(word));
        }
        root = root.child((try v.row(try v.fmt("+{d}", .{offset}))).child(line));
    }
    return root;
}
fn baselines(v: *V) !Div {
    var root = try v.root();
    for ([_]Str{ "baseline", "start", "center", "end" }, 0..) |label, i| {
        const el = (try v.div()).flex().gap3().bg(v.p.surface).px2();
        const line = switch (i) {
            0 => el.itemsBaseline(),
            1 => el.itemsStart(),
            2 => el.itemsCenter(),
            else => el.itemsEnd(),
        };
        root = root.child((try v.row(label)).child(line
            .child((try v.div()).fontFamily(ui).textSize(px(10)).child("Small"))
            .child((try v.div()).fontFamily(mono).textSize(px(16)).child("Mono"))
            .child((try v.div()).fontFamily(ui).fontWeight(.SEMIBOLD).textSize(px(32)).child("Large"))
            .child((try v.div()).fontFamily(ui).italic().textSize(px(20)).child("Italic"))
            .child((try v.box(24, 24)).bg(v.p.accent))));
    }
    var paragraphs = (try v.div()).flex().gap3().itemsStart();
    for ([_]Str{ "1", "1.25", "1.5", "2", "24 px" }, [_]f32{ 1, 1.25, 1.5, 2, 24 }) |name, h| {
        const value = if (h == 24) g.DefiniteLength.from(px(24)) else g.relative(h);
        const item = (try v.div()).w(px(110)).bg(v.p.surface).textSize(px(13)).lineHeight(value).child("Wrapping text across three short lines here");
        paragraphs = paragraphs.child((try v.div()).flex().flexCol().gap1().child(try v.label(name)).child(item));
    }
    return root.child((try v.row("line height")).child(paragraphs));
}

fn shaping(v: *V) !Div {
    const ligatures = "=> != === -> <= >= :: |> www <!-- -->";
    var root = try v.root();
    root = root.child((try v.row("ligatures")).child((try v.div()).fontFamily(mono).textSize(px(18)).child(ligatures)));
    root = root.child((try v.row("ligatures off")).child((try v.div()).font(.{ .family = mono, .features = .disableLigatures() }).textSize(px(18)).child(ligatures)));
    var colors = (try v.div()).flex().gap4().itemsBaseline();
    for ([_]f32{ 16, 32, 48 }) |size| colors = colors.child((try v.div()).font(.{ .family = "GpuiTestColor", .fallbacks = fonts.fallbackFonts(&.{mono}) }).textSize(px(size)).child("AmbAm"));
    root = root.child((try v.row("color glyphs")).child(colors));
    var faces = (try v.div()).flex().gap4();
    for ([_]f.FontWeight{ .NORMAL, .BOLD }) |weight| faces = faces.child((try v.div()).font(.{ .family = "GpuiTestColor", .weight = weight, .fallbacks = fonts.fallbackFonts(&.{"GpuiTestFallback"}) }).textSize(px(32)).child("Amxm"));
    root = root.child((try v.row("face fallback")).child(faces));
    root = root.child((try v.row("combining marks")).child((try v.div()).flex().gap6().textSize(px(24)).child("e\u{301} n\u{303} a\u{308} o\u{302}\u{323}").child("é ñ ä ộ")));
    root = root.child((try v.row("kerning")).child((try v.div()).textSize(px(28)).child("AVATAR Ty To Wa LT P.")));
    // Upstream's mixed runs change color for Lilex and leave the inherited family intact.
    const mixed = try highlighted(v, "Plex Lilex bold italic", &.{
        span(0, 5, .{ .font_weight = .NORMAL, .font_style = .normal }),
        span(5, 11, .{ .font_weight = .NORMAL, .font_style = .normal, .color = v.p.accent }),
        span(11, 16, .{ .font_weight = .BOLD, .font_style = .normal }),
        span(16, 22, .{ .font_weight = .NORMAL, .font_style = .italic, .color = v.p.accent }),
    });
    return root.child((try v.row("mixed runs")).child((try v.div()).textSize(px(20)).child(mixed)));
}
fn wrap(v: *V) !Div {
    const paragraph = "The quick brown fox jumps over the lazy dog near the riverbank.";
    var cards = (try v.div()).flex().flexWrap().gap4().itemsStart();
    const labels = [_]Str{ "wrap", "long word", "ellipsis end", "ellipsis start", "ellipsis middle", "clamp 2 lines", "nowrap, clipped", "tab stops", "selection", "right aligned", "centered" };
    for (labels, 0..) |name, i| {
        const el = try v.div();
        const content = switch (i) {
            0 => el.child(paragraph),
            1 => el.child("Supercalifragilisticexpialidocious_and_even_longer"),
            2 => el.truncate().child(paragraph),
            3 => el.whitespaceNowrap().overflowHidden().textEllipsisStart().child(paragraph),
            4 => el.whitespaceNowrap().overflowHidden().textEllipsisMiddle().child(paragraph),
            5 => el.lineClamp(2).textEllipsis().child(paragraph),
            6 => el.whitespaceNowrap().overflowHidden().child(paragraph),
            7 => el.fontFamily(mono).child("a\tbb\tccc\nddd\te\tf\n\tindented"),
            8 => el.child(try highlighted(v, "Select across the line break here", &.{span(7, 31, .{ .background_color = v.p.selection })})),
            9 => el.textRight().child(paragraph),
            else => el.textCenter().child(paragraph),
        };
        cards = cards.child(try v.card(name, 180, content));
    }
    return (try v.root()).child(cards);
}
fn decorations(v: *V) !Div {
    const p = v.p;
    const sample = "Typography quickly jumps";
    var root = (try v.root()).gap4().child(try v.header(&.{ "13 px", "20 px" }, 380));
    const names = [_]Str{ "underline", "wavy underline", "strikethrough", "highlights across runs", "underline across runs", "text background" };
    for (names, 0..) |name, i| {
        var line = (try v.div()).flex().gap4();
        for ([_]f32{ 13, 20 }) |sz| {
            const el = (try v.div()).w(px(380)).flexNone().whitespaceNowrap().textSize(px(sz));
            const underline = f.UnderlineStyle{ .thickness = px(@round(sz / 13)), .color = p.accent, .wavy = false };
            line = line.child(switch (i) {
                0 => el.underline().child(sample),
                1 => el.underline().textDecorationWavy().textDecoration2().textDecorationColor(rgb(0xef4444)).child(sample),
                2 => el.lineThrough().child(sample),
                3 => el.fontFamily(mono).child(try highlighted(v, "let value = compute(input, 42);", &.{
                    span(0, 3, .{ .color = p.syntax.keyword }),                                                           span(4, 9, .{ .background_color = p.selection }),
                    span(12, 19, .{ .color = p.syntax.function, .font_weight = .BOLD, .background_color = p.selection }), span(19, 25, .{ .background_color = p.selection }),
                    span(27, 29, .{ .color = p.syntax.number }),
                })),
                4 => el.child(try highlighted(v, "plain then bold text", &.{ span(0, 11, .{ .underline = underline }), span(11, 20, .{ .underline = underline, .font_weight = .BOLD }) })),
                else => el.textBg(p.selection).child(sample),
            });
        }
        root = root.child((try v.row(name)).child(line));
    }
    return root;
}
