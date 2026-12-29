//! Kitchen sink editor from crates/gpui_visual_tests/src/scenes/composite.rs.
//! Zig rewrite under Apache-2.0. Original snippet is display text only.
const std = @import("std");
const cells = @import("cells.zig");
const style = @import("../style.zig");
const text = @import("text.zig");
const rgb = @import("scene.zig").rgb;
const px = @import("../geometry.zig").px;
const V = cells.SceneView;
const Div = cells.Div;
const Str = cells.Str;
const CodeSpan = style.HighlightSpan;
const span = text.span;
const code = [_]Str{
    "use std::collections::HashMap;",                                "",                                                   "/// Counts how often each word appears.",
    "pub fn word_counts(text: &str) -> HashMap<String, usize> {",    "    let mut counts = HashMap::new();",               "    for word in text.split_whitespace() {",
    "        *counts.entry(word.to_lowercase()).or_insert(0) += 1;", "    }",                                              "    counts",
    "}",                                                             "",                                                   "fn main() {",
    "    let counts = word_counts(\"the cat and the hat\");",        "    println!(\"{} distinct words\", counts.len());", "    let limit = 42;",
    "}",
};

fn highlights(v: *V, line: Str, selected: bool) ![]const CodeSpan {
    const a = v.scratch.allocator();
    const syntax = v.p.syntax;
    var result: std.ArrayList(CodeSpan) = .empty;
    if (std.mem.indexOf(u8, line, "//")) |start| {
        try result.append(a, span(start, line.len, .{ .color = syntax.comment }));
        return result.items;
    }
    var i: usize = 0;
    while (i < line.len) {
        const start = i;
        const byte = line[i];
        i += 1;
        if (byte == '"') {
            i = if (std.mem.indexOfScalarPos(u8, line, i, '"')) |end| end + 1 else line.len;
            try result.append(a, span(start, i, .{ .color = syntax.string }));
        } else if (std.ascii.isDigit(byte)) {
            while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
            try result.append(a, span(start, i, .{ .color = syntax.number }));
        } else if (std.ascii.isAlphabetic(byte) or byte == '_') {
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
            const word = line[start..i];
            const keyword = for ([_]Str{ "use", "pub", "fn", "let", "mut", "for", "in" }) |k| {
                if (std.mem.eql(u8, word, k)) break true;
            } else false;
            const color = if (keyword) syntax.keyword else if (std.ascii.isUpper(byte)) syntax.type_name else if (std.mem.startsWith(u8, line[i..], "(") or std.mem.startsWith(u8, line[i..], "!(")) syntax.function else continue;
            try result.append(a, span(start, i, .{ .color = color }));
        }
    }
    if (!selected) return result.items;
    var merged = try style.combineHighlights(a, result.items, &.{span(8, 18, .{ .background_color = v.p.selection })});
    defer merged.deinit();
    var out: std.ArrayList(CodeSpan) = .empty;
    while (merged.next()) |entry| try out.append(a, entry);
    return out.items;
}
pub fn build(v: *V) !Div {
    const p = v.p;
    var tabs = (try v.div()).h(px(36)).flexNone().flex().itemsCenter().bg(p.surface).borderB1().borderColor(p.border);
    for ([_]Str{ "main.rs", "lib.rs", "Cargo.toml" }, 0..) |name, i| {
        const tab = (try v.div()).relative().hFull().px3().flex().itemsCenter().borderR1().borderColor(p.border).child(name);
        tabs = tabs.child(if (i == 0) tab.bg(p.background).child((try v.at(0, 0)).right0().h(px(2)).bg(p.accent)) else tab.textColor(p.muted_text));
    }
    tabs = tabs.child((try v.div()).flex1()).child((try v.box(200, 24)).id("search").trackFocus(&v.focus.?).mr2().px2().flex().itemsCenter().roundedMd().bg(p.background)
        .border1().borderColor(p.border).focus(@import("../styled.zig").styled(style.StyleRefinement{}).border2().borderColor(p.accent).finish()).textColor(p.muted_text).child("Search files"));
    const status = (try v.div()).h(px(24)).flexNone().px3().flex().itemsCenter().gap4().bg(p.surface).borderT1().borderColor(p.border).textSize(px(11)).textColor(p.muted_text)
        .child("Ln 7, Col 30").child((try v.div()).flex1()).child("UTF-8").child("Rust");
    const toast = (try v.div()).absolute().right(px(24)).bottom(px(40)).w(px(220)).p3().flex().gap2().itemsCenter().roundedLg().bg(p.raised).border1().borderColor(p.border)
        .shadow(try v.shadows(&.{cells.shadow(0, 6, 18, p.shadow)})).child((try v.box(8, 8)).roundedFull().bg(rgb(0x22c55e))).child("Saved main.rs");
    var root = (try v.div()).relative().sizeFull().flex().flexCol().child(tabs)
        .child((try v.div()).flex().flex1().minH0().child(try tree(v)).child(try editor(v))).child(status).child(toast);
    if (v.show_modal) root = root.child(try modal(v));
    return root;
}
const Triangle = struct {
    v: *V,
    pub fn call(self: *Triangle, b: cells.Bounds, _: void, w: *cells.W, _: *@import("../app.zig").App) !void {
        var builder = @import("../path.zig").PathBuilder.fill(w.allocator);
        defer builder.deinit();
        try builder.addPolygon(&.{ b.origin.add(cells.point(2, 4)), b.origin.add(cells.point(10, 4)), b.origin.add(cells.point(6, 9)) }, true);
        try @import("paths.zig").draw(w, &builder, self.v.p.muted_text);
    }
};
fn tree(v: *V) !Div {
    const p = v.p;
    var root = (try v.div()).w(px(200)).flexNone().hFull().overflowHidden().bg(p.surface).borderR1().borderColor(p.border).py1();
    const names = [_]Str{ "src", "main.rs", "lib.rs", "words", "count.rs", "a_rather_long_file_name_that_gets_clipped.rs", "tests", "Cargo.toml", "README.md" };
    for (names, [_]f32{ 0, 1, 1, 1, 2, 2, 0, 0, 0 }, 0..) |name, depth, i| {
        var icon = (try v.box(12, 12)).flexNone();
        if (i == 0 or i == 3 or i == 6) icon = icon.child(try v.painted(Triangle{ .v = v }));
        const row = (try v.div()).h(px(24)).pl(px(8 + 14 * depth)).flex().itemsCenter().gap1().whitespaceNowrap().child(icon).child(name);
        root = root.child(if (i == 1) row.bg(p.selection) else row);
    }
    return root;
}
fn editor(v: *V) !Div {
    const p = v.p;
    var gutter = (try v.div()).w(px(44)).flexNone().pr3().textRight().textColor(p.muted_text);
    var lines = (try v.div()).flex1().minW0().overflowHidden();
    for (code, 0..) |value, i| {
        const number = (try v.div()).h(px(20)).child(try v.fmt("{d}", .{i + 1}));
        gutter = gutter.child(if (i == 6) number.textColor(p.text) else number);
        const line = (try v.div()).relative().h(px(20)).whitespaceNowrap().child(try text.highlighted(v, value, try highlights(v, value, i == 4)));
        lines = lines.child(if (i == 6) line.bg(p.surface).child((try v.at(7.8 * 29, 2)).w(px(2)).h(px(16)).bg(p.accent)) else line);
    }
    const bar = (try v.div()).w(px(12)).flexNone().hFull().bg(p.surface).borderL1().borderColor(p.border)
        .child((try v.div()).mt(px(40)).mx(px(2)).h(px(120)).roundedFull().bg(p.border));
    return (try v.div()).relative().flex1().minW0().hFull().flex().fontFamily("Lilex").textSize(px(13)).lineHeight(px(20))
        .child((try v.div()).flex().flex1().minW0().pt2().child(gutter).child(lines)).child(bar).child(try completions(v));
}
fn completions(v: *V) !Div {
    const p = v.p;
    var menu = (try v.at(44 + 7.8 * 18, 148)).w(px(300)).p1().roundedMd().bg(p.raised).border1().borderColor(p.border)
        .shadow(try v.shadows(&.{ cells.shadow(0, 2, 4, p.shadow.opacity(0.5)), cells.shadow(0, 8, 16, p.shadow.opacity(0.5)) }));
    for ([_]Str{ "or_insert", "or_insert_with", "or_default", "key" }, [_]Str{ "fn(self, V) -> &mut V", "fn(self, F) -> &mut V", "fn(self) -> &mut V", "fn(&self) -> &K" }, 0..) |name, detail, i| {
        const row = (try v.div()).h(px(22)).px1().flex().itemsCenter().gap2().roundedSm()
            .child((try v.box(10, 10)).flexNone().roundedSm().bg(if (i == 3) p.syntax.keyword else p.syntax.function)).child(name).child((try v.div()).flex1())
            .child((try v.div()).textColor(p.muted_text).textSize(px(11)).child(detail));
        menu = menu.child(if (i == 0) row.bg(p.selection) else row);
    }
    return menu;
}
fn modal(v: *V) !Div {
    const p = v.p;
    var actions = (try v.div()).flex().justifyEnd().gap2();
    for ([_]Str{ "Cancel", "Discard" }, 0..) |name, i| {
        const button = (try v.div()).px3().py1().roundedMd().border1().borderColor(p.border).child(name);
        actions = actions.child(if (i == 1) button.bg(p.accent).textColor(p.accent_text).borderColor(p.accent) else button.bg(p.surface));
    }
    const dialog = (try v.div()).w(px(360)).p4().flex().flexCol().gap3().roundedLg().bg(p.raised).border1().borderColor(p.border)
        .shadow(try v.shadows(&.{cells.shadow(0, 12, 32, p.shadow)}))
        .child((try v.div()).textSize(px(16)).fontWeight(.SEMIBOLD).child("Discard changes?"))
        .child((try v.div()).textColor(p.muted_text).child("main.rs has unsaved changes that will be lost if you close it."))
        .child(actions);
    return (try v.div()).absolute().inset0().bg(rgb(0).opacity(0.45)).flex().itemsCenter().justifyCenter().child(dialog);
}
