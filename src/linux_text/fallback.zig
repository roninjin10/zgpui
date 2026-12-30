//! Unix script preferences for GPUI's Linux shaper. Zig rewrite under
//! Apache-2.0 of crates/gpui_renderer_wgpu/src/cosmic_text_system.rs and
//! cosmic-text 0.19.0 src/font/{fallback/{unix,mod},system}.rs.
const std = @import("std");
const tag = @import("native.zig").tag;
const Family = []const u8;

/// FontSystem::new_without_system_fonts uses en-US. A desktop database
/// takes its first locale from the Unix message locale at construction.
pub const Han = enum {
    sc,
    jp,
    kr,
    hk,
    tc,

    pub fn fromLocale(value: []const u8) Han {
        const locale = value[0 .. std.mem.findAny(u8, value, ":.@") orelse value.len];
        if (std.mem.eql(u8, locale, "ja")) return .jp;
        if (std.mem.eql(u8, locale, "ko")) return .kr;
        if (std.mem.eql(u8, locale, "zh-HK") or std.mem.eql(u8, locale, "zh_HK")) return .hk;
        if (std.mem.eql(u8, locale, "zh-TW") or std.mem.eql(u8, locale, "zh_TW")) return .tc;
        return .sc;
    }

    pub fn desktop() Han {
        if (@import("builtin").link_libc) {
            for ([_][*:0]const u8{ "LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
                const value = std.c.getenv(name) orelse continue;
                if (value[0] != 0) return fromLocale(std.mem.span(value));
            }
        }
        return .sc;
    }

    fn families(self: Han) []const Family {
        return switch (self) {
            .jp => &.{"Noto Sans CJK JP"},
            .kr => &.{"Noto Sans CJK KR"},
            .hk => &.{"Noto Sans CJK HK"},
            .tc => &.{"Noto Sans CJK TC"},
            .sc => &.{"Noto Sans CJK SC"},
        };
    }
};

pub const common = [_]Family{
    "Noto Sans",         "DejaVu Sans",        "FreeSans",
    "Noto Sans Mono",    "DejaVu Sans Mono",   "FreeMono",
    "Noto Sans Symbols", "Noto Sans Symbols2", "Noto Color Emoji",
};

/// HarfBuzz script values are ISO 15924 tags. Keep script preference
/// separate from OpenType script guessing and the explicit user cascade.
pub fn familiesFor(script: u32, han: Han) []const Family {
    return switch (script) {
        tag("Adlm") => &.{ "Noto Sans Adlam", "Noto Sans Adlam Unjoined" },
        tag("Arab") => &.{"Noto Sans Arabic"},
        tag("Armn") => &.{"Noto Sans Armenian"},
        tag("Beng") => &.{"Noto Sans Bengali"},
        tag("Bopo"), tag("Hani") => han.families(),
        tag("Brai") => &.{"FreeMono"},
        tag("Buhd") => &.{"Noto Sans Buhid"},
        tag("Cakm") => &.{"Noto Sans Chakma"},
        tag("Cher") => &.{"Noto Sans Cherokee"},
        tag("Dsrt") => &.{"Noto Sans Deseret"},
        tag("Deva") => &.{"Noto Sans Devanagari"},
        tag("Ethi") => &.{"Noto Sans Ethiopic"},
        tag("Geor") => &.{"Noto Sans Georgian"},
        tag("Goth") => &.{"Noto Sans Gothic"},
        tag("Gran") => &.{"Noto Sans Grantha"},
        tag("Gujr") => &.{"Noto Sans Gujarati"},
        tag("Guru") => &.{"Noto Sans Gurmukhi"},
        tag("Hang") => Han.kr.families(),
        tag("Hano") => &.{"Noto Sans Hanunoo"},
        tag("Hebr") => &.{"Noto Sans Hebrew"},
        tag("Hira"), tag("Kana") => Han.jp.families(),
        tag("Java") => &.{"Noto Sans Javanese"},
        tag("Knda") => &.{"Noto Sans Kannada"},
        tag("Khmr") => &.{"Noto Sans Khmer"},
        tag("Laoo") => &.{"Noto Sans Lao"},
        tag("Mlym") => &.{"Noto Sans Malayalam"},
        tag("Mong") => &.{"Noto Sans Mongolian"},
        tag("Mymr") => &.{"Noto Sans Myanmar"},
        tag("Orya") => &.{"Noto Sans Oriya"},
        tag("Runr") => &.{"Noto Sans Runic"},
        tag("Sinh") => &.{"Noto Sans Sinhala"},
        tag("Syrc") => &.{"Noto Sans Syriac"},
        tag("Tglg") => &.{"Noto Sans Tagalog"},
        tag("Tagb") => &.{"Noto Sans Tagbanwa"},
        tag("Tale") => &.{"Noto Sans Tai Le"},
        tag("Lana") => &.{"Noto Sans Tai Tham"},
        tag("Tavt") => &.{"Noto Sans Tai Viet"},
        tag("Taml") => &.{"Noto Sans Tamil"},
        tag("Telu") => &.{"Noto Sans Telugu"},
        tag("Thaa") => &.{"Noto Sans Thaana"},
        tag("Thai") => &.{"Noto Sans Thai"},
        tag("Tibt") => &.{"Noto Serif Tibetan"},
        tag("Tfng") => &.{"Noto Sans Tifinagh"},
        tag("Vaii") => &.{"Noto Sans Vai"},
        tag("Yiii") => &.{ "Noto Sans Yi", "Noto Sans CJK SC" },
        else => &.{},
    };
}

test "Unix fallback separates locale-selected Han from Kana and Hangul" {
    const t = std.testing;
    for ([_][]const u8{ "en-US", "ja:en", "ko", "zh_HK.UTF-8", "zh-TW@custom" }, [_]Han{ .sc, .jp, .kr, .hk, .tc }) |locale, han| {
        try t.expectEqual(han, Han.fromLocale(locale));
        try t.expectEqualStrings(han.families()[0], familiesFor(tag("Hani"), han)[0]);
        try t.expectEqualStrings("Noto Sans CJK JP", familiesFor(tag("Kana"), han)[0]);
        try t.expectEqualStrings("Noto Sans CJK KR", familiesFor(tag("Hang"), han)[0]);
    }
    try t.expectEqualStrings("FreeMono", familiesFor(tag("Brai"), .sc)[0]);
    try t.expectEqual(0, familiesFor(tag("Latn"), .sc).len);
    try t.expectEqual(0, familiesFor(tag("Zinh"), .sc).len);
}
