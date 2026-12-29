//! Eligibility for independent horizontal Canvas rendering of one grapheme.
//! Adapted from gpui_platform_web/src/canvas_fallback.rs, Apache-2.0.
const std = @import("std");
const font = @import("../font.zig");
const ranges = @import("emoji.zig").ranges;
const Str = []const u8;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
fn oneOf(text: Str, list: []const Str) bool {
    for (list) |item| if (eq(text, item)) return true;
    return false;
}
fn contains(cp: u21, list: Str) bool {
    var it = std.unicode.Utf8View.initUnchecked(list).iterator();
    while (it.nextCodepoint()) |c| if (c == cp) return true;
    return false;
}
fn inside(cp: u21, lo: u21, hi: u21) bool {
    return cp >= lo and cp <= hi;
}
pub const CanvasFontFallback = enum {
    disabled,
    emoji,
    emoji_and_cjk,
    pub const default: CanvasFontFallback = .emoji;
    pub fn allows(self: CanvasFontFallback, is_emoji: bool) bool {
        return self == .emoji_and_cjk or (self == .emoji and is_emoji);
    }
};
pub const CanvasFallback = struct { is_emoji: bool, emoji_presentation: bool };

pub fn classifyCanvasFallback(cluster: Str) ?CanvasFallback {
    if (cluster.len == 0 or (cluster.len == 1 and cluster[0] < 128)) return null;
    var it = font.GraphemeIterator.init(cluster) catch return null;
    if ((it.next() orelse return null).len != cluster.len) return null;
    if (cjk(cluster)) return .{ .is_emoji = false, .emoji_presentation = false };
    return .{ .is_emoji = true, .emoji_presentation = emoji(cluster) orelse return null };
}

fn cjk(text: Str) bool {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    const c = it.nextCodepoint().?;
    const next = it.nextCodepoint();
    const last = it.nextCodepoint();
    if (last != null and it.nextCodepoint() != null) return false;
    if (inside(c, 0x1100, 0x1112)) return inside(next orelse return false, 0x1161, 0x1175) and (last == null or inside(last.?, 0x11a8, 0x11c2));
    if (last != null) return false;
    return switch (c) {
        0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfa6d, 0xfa70...0xfad9, 0x20000...0x2a6df, 0x2a700...0x2b739, 0x2b740...0x2b81d, 0x2b820...0x2cea1, 0x2ceb0...0x2ebe0, 0x2ebf0...0x2ee5d, 0x2f800...0x2fa1d, 0x30000...0x3134a, 0x31350...0x323af => next == null or inside(next.?, 0xfe00, 0xfe02) or inside(next.?, 0xe0100, 0xe01ef),
        0x3041...0x3096, 0x30a1...0x30fa => next == null or switch (next.?) {
            0x3099 => contains(c, "うかきくけこさしすせそたちつてとはひふへほウカキクケコサシスセソタチツテトハヒフヘホワヰヱヲ"),
            0x309a => contains(c, "はひふへほハヒフヘホ"),
            else => false,
        },
        0xac00...0xd7a3 => next == null or ((c - 0xac00) % 28 == 0 and inside(next.?, 0x11a8, 0x11c2)),
        0x3131...0x3163, 0xff01...0xff5e, 0xffe0...0xffe6 => next == null,
        else => next == null and contains(c, "、。〈〉《》「」『』【】〔〕・ー々〆〇〜"),
    };
}
fn properties(c: u21) u3 {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const first, const last, const flags = ranges[mid];
        if (c < first) hi = mid else if (c > last) lo = mid + 1 else return flags;
    }
    return 0;
}
fn unit(text: Str) ?bool {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    const flags = properties(it.nextCodepoint() orelse return null);
    if (flags == 0) return null;
    var presentation = flags & 2 != 0;
    var next = it.nextCodepoint();
    const explicit_text = next == 0xfe0e;
    if (explicit_text or next == 0xfe0f) {
        presentation = !explicit_text;
        next = it.nextCodepoint();
    }
    if (next) |c| {
        if (explicit_text or flags & 4 == 0 or !inside(c, 0x1f3fb, 0x1f3ff) or it.nextCodepoint() != null) return null;
        presentation = true;
    }
    return presentation;
}
fn person(text: Str) bool {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    return contains(it.nextCodepoint() orelse return false, "👨👩🧑") and unit(text) == true;
}
fn family(parts: []const Str) bool {
    const parent = parts[0];
    var children = parts[1..];
    if (children.len > 1 and ((eq(parent, "👨") and eq(children[0], "👩")) or eq(parent, children[0]))) children = children[1..];
    if (children.len > 2) return false;
    if (eq(parent, "🧑")) return eq(children[0], "🧒") and (children.len == 1 or eq(children[1], "🧒"));
    if (!oneOf(parent, &.{ "👨", "👩" })) return false;
    return oneOf(children[0], &.{ "👦", "👧" }) and (children.len == 1 or eq(children[1], "👦") or (eq(children[0], "👧") and eq(children[1], "👧")));
}
fn joined(text: Str) bool {
    if (oneOf(text, &.{ "🏳️‍🌈", "🏳️‍⚧️", "🏴‍☠️", "❤️‍🔥", "❤️‍🩹", "👁️‍🗨️", "🐻‍❄️", "🐕‍🦺", "🐈‍⬛", "🐦‍⬛", "🐦‍🔥", "🍋‍🟩", "🍄‍🟫", "⛓️‍💥", "😮‍💨", "😵‍💫", "😶‍🌫️", "🙂‍↔️", "🙂‍↕️" })) return true;
    var parts: [4]Str = undefined;
    var len: usize = 0;
    var it = std.mem.splitSequence(u8, text, "\u{200d}");
    while (it.next()) |piece| {
        if (len == 4) return false;
        parts[len] = piece;
        len += 1;
    }
    if (family(parts[0..len])) return true;
    if (!person(parts[0])) return false;
    return switch (len) {
        2 => oneOf(parts[1], &.{ "⚕️", "⚖️", "✈️", "🌾", "🍳", "🎓", "🎤", "🎨", "🏫", "🏭", "💻", "💼", "🔧", "🔬", "🚀", "🚒", "🍼", "🎄", "🦯", "🦼", "🦽", "🦰", "🦱", "🦲", "🦳" }),
        3 => oneOf(parts[1], &.{ "❤️", "🤝" }) and person(parts[2]),
        4 => eq(parts[1], "❤️") and eq(parts[2], "💋") and person(parts[3]),
        else => false,
    };
}
fn emoji(text: Str) ?bool {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    const base = it.nextCodepoint().?;
    if (inside(base, '0', '9') or base == '#' or base == '*') return if (oneOf(text[1..], &.{ "\u{20e3}", "\u{fe0f}\u{20e3}" })) true else null;
    if (inside(base, 0x1f1e6, 0x1f1ff)) return if (inside(it.nextCodepoint() orelse return null, 0x1f1e6, 0x1f1ff) and it.nextCodepoint() == null) true else null;
    if (oneOf(text, &.{ "🏴\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", "🏴\u{e0067}\u{e0062}\u{e0073}\u{e0063}\u{e0074}\u{e007f}", "🏴\u{e0067}\u{e0062}\u{e0077}\u{e006c}\u{e0073}\u{e007f}" })) return true;
    if (std.mem.find(u8, text, "\u{200d}") != null) return if (joined(text)) true else null;
    return unit(text);
}
test "web: Canvas policy excludes incomplete clusters and preserves explicit text and emoji presentation" {
    for ([_]Str{ "漢", "﨑", "葛\u{e0100}", "각", "（", "각", "か\u{3099}", "「", "ㄱ", "ハ\u{309a}", "ー", "𠀀", "㐀" }) |text| {
        const value = classifyCanvasFallback(text).?;
        try std.testing.expect(!value.is_emoji and !value.emoji_presentation);
        try std.testing.expect(!CanvasFontFallback.emoji.allows(value.is_emoji));
        try std.testing.expect(CanvasFontFallback.emoji_and_cjk.allows(value.is_emoji));
    }
    for ([_]Str{ "🍄‍🟫", "😵‍💫", "🧑🏽‍❤️‍💋‍🧑🏼", "👨‍👩‍👧‍👦", "👨🏻‍❤️‍👨🏿", "👩🏽‍💻", "🧑‍⚕️", "🐦‍🔥", "✈️", "🏴‍☠️", "☝🏽", "😀", "🇯🇵", "1️⃣", "©️", "🏳️‍🌈" }) |text| {
        const value = classifyCanvasFallback(text).?;
        try std.testing.expect(value.is_emoji and value.emoji_presentation);
    }
    for ([_]Str{ "©", "🕸", "🕸︎", "❤︎", "😀︎" }) |text| {
        const value = classifyCanvasFallback(text).?;
        try std.testing.expect(value.is_emoji and !value.emoji_presentation);
    }
    for ([_]Str{ "", "a", "AB", "Ж", "Ж\u{301}", "☺\u{301}", "漢漢", "漢\u{fe03}", "あ\u{3099}", "각ᆨ", "ᄀ", "🦰", "🇯", "🇯🇰🇫", "😀🏽", "👍🏽🏽", "👍︎🏽", "👩‍👨‍👧", "👩‍", "🐕‍🐈", "👩‍💻‍🚀", "😀‍😀", "👨🏻‍👩‍👧", "1️", "a\u{20e3}", "\u{2a6e0}", "\xff" }) |text| try std.testing.expect(classifyCanvasFallback(text) == null);
}
