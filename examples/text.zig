//! GPUI examples/text.rs at 8033604e6b36, Apache-2.0.
//! Click the family name to cycle fonts. Scroll past the glyph samples to
//! compare inverted pairs at nine steps of the typographic scale.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const App = gpui.App;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const relative = gpui.relative;
const families = [_][]const u8{ "Lilex", ".SystemUIFont", "Menlo", "Monaco", "Courier New" };
const characters = [_][]const u8{
    "1",  "2",  "3",  "4",  "5",  "6",  "7",  "8", "9", "0", "A", "B", "C", "D", "E", "F", "G",
    "H",  "I",  "J",  "K",  "L",  "M",  "N",  "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y",
    "Z",  "a",  "b",  "c",  "d",  "e",  "f",  "g", "h", "i", "j", "k", "l", "m", "n", "p", "q",
    "r",  "s",  "t",  "u",  "v",  "w",  "x",  "y", "z",
    "ẞ",
    "ſ",
    "ß",
    "ð",
    "Þ",
    "þ",
    "α",
    "β",
    "Γ",
    "γ",
    "Δ",
    "δ",
    "η",
    "θ",
    "ι",
    "κ",
    "Λ",
    "λ",
    "μ",
    "ν",
    "ξ",
    "π",
    "τ",
    "υ",
    "φ",
    "χ",
    "ψ",
    "∂",
    "а",
    "в",
    "Ж",
    "ж",
    "З",
    "з",
    "К",
    "к",
    "л",
    "м",
    "Н",
    "н",
    "Р",
    "р",
    "У",
    "у",
    "ф",
    "ч",
    "ь",
    "ы",
    "Э",
    "э",
    "Я",
    "я",
    "ij",
    "öẋ",
    ".,",
    "⣝⣑",
    "~",  "*",  "_",  "^",  "`",  "'",  "(",  "{",
    "«",
    "#",  "&",  "@",  "$",
    "¢",
    "%",  "|",  "?",
    "¶",
    "µ",
    "❮",
    "<=", "!=", "==", "--", "++", "=>", "->",
    "🏀",
    "🎊",
    "😍",
    "❤️",
    "👍",
    "👎",
};

pub const TextContext = struct {
    font_size: f32 = 16,
    line_height: f32 = 1.3,
    type_scale: f32 = 1.33,

    pub fn getGlobal(cx: *App) *const TextContext {
        return cx.global(TextContext);
    }
    fn scaleSteps(self: TextContext) [9]f32 {
        const scale = self.type_scale;
        var steps: [9]f32 = undefined;
        steps[0] = 1 / (scale * scale);
        steps[1] = 1 / scale;
        steps[2] = 1;
        for (3..steps.len) |i| steps[i] = steps[i - 1] * scale;
        return steps;
    }
};

const Theme = struct {
    bg: gpui.Hsla = gpui.white(),
    fg: gpui.Hsla = gpui.black(),
    fn inverted(self: Theme) Theme {
        return .{ .fg = self.bg, .bg = self.fg };
    }
};

const Specimen = struct {
    index: usize,
    scale: f32 = 1,
    invert: bool = false,
    text_style: ?gpui.TextStyle = null,

    pub fn render(self: Specimen, w: *Window, cx: *App) !Div {
        const context = TextContext.getGlobal(cx);
        var font_size = context.font_size;
        var height = context.line_height;
        if (self.text_style) |style| {
            font_size = style.font_size.toPixels(w.remSize()).value;
            height = switch (style.line_height) {
                .absolute => |len| len.toPixels(w.remSize()).value,
                .fraction => |factor| factor,
            };
        }
        const theme = if (self.invert) (Theme{}).inverted() else Theme{};
        return (try div(Window, cx.allocator)).id(gpui.ElementId.namedUsize("specimen", self.index)).bg(theme.bg).textColor(theme.fg)
            .textSize(px(font_size * self.scale)).lineHeight(relative(height)).p(px(10))
            .child("The quick brown fox jumps over the lazy dog");
    }
};

const CharacterGrid = struct {
    const columns = 20;
    pub fn render(_: CharacterGrid, _: *Window, cx: *App) !Div {
        const a = cx.allocator;
        const theme = Theme{};
        var grid = (try div(Window, a)).p4().gap2().flex().flexCol();
        errdefer grid.deinit();
        var index: usize = 0;
        while (index < characters.len) {
            var row = (try div(Window, a)).wFull().flex().flexRow();
            errdefer row.deinit();
            for (0..columns) |_| {
                if (index < characters.len) {
                    row = row.child((try div(Window, a)).textCenter().size(px(62)).bg(theme.bg).textColor(theme.fg)
                        .textSize(px(24)).lineHeight(relative(1)).child(characters[index]));
                    index += 1;
                } else row = row.child((try div(Window, a)).flex1());
            }
            grid = grid.child(row);
        }
        return grid;
    }
};

const Typography = struct {
    const Cx = gpui.Context(Typography);
    family: usize = 0,
    next_id: usize = 0,

    fn make(_: *Window, cx: *App) !gpui.Entity(Typography) {
        return cx.create(Typography{});
    }
    fn cycle(self: *Typography, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.family = (self.family + 1) % families.len;
        cx.notify();
    }
    pub fn render(self: *Typography, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        const context = TextContext.getGlobal(cx.app);
        const family = families[self.family];
        var root = (try div(Window, a)).fontFamily(family).sizeFull();
        errdefer root.deinit();
        {
            var toolbar = (try div(Window, a)).bg(gpui.white()).borderB1().borderColor(gpui.black()).p3().flex();
            errdefer toolbar.deinit();
            const button = (try div(Window, a)).id(family).flexNone().child(family).bg(gpui.black()).textColor(gpui.white())
                .active(gpui.StyleRefinement{ .opacity = 0.8 }).px3().py1().onClick(tabs.listen(cx, cycle));
            root = root.child(toolbar.child(button));
        }
        {
            var page = (try div(Window, a)).id("text-example").overflowYScroll().overflowXHidden().bg(gpui.white()).sizeFull();
            errdefer page.deinit();
            {
                var examples = (try div(Window, a)).flex().flexCol().p3().textSize(px(context.font_size)).lineHeight(relative(context.line_height));
                errdefer examples.deinit();
                for ([_][]const u8{
                    "CJK: 中文「日本語」한글",
                    "Kana: が / か\u{3099}; Hangul: 각 / \u{1100}\u{1161}\u{11a8}",
                    "Emoji: 😀 ❤️ ❤\u{fe0e} 👍🏽 🇯🇵 1\u{fe0f}\u{20e3} 👩‍💻 👨‍👩‍👧‍👦",
                }) |label| examples = examples.child((try div(Window, a)).child(label));
                page = page.child(examples);
            }
            page = page.child((try div(Window, a)).child(CharacterGrid{}));
            var specimens = try div(Window, a);
            errdefer specimens.deinit();
            for (context.scaleSteps()) |scale| {
                for ([_]bool{ false, true }) |invert| {
                    self.next_id +%= 1;
                    specimens = specimens.child(Specimen{ .index = self.next_id, .scale = scale, .invert = invert });
                }
            }
            root = root.child(page.child(specimens));
        }
        return root.child((try div(Window, a)).w(px(240)).hFull().bg(gpui.defaultColors(cx.app).container));
    }
};

pub fn launch(cx: *App, headless: bool) !void {
    try cx.setMenus(&.{.{ .name = .newStatic("GPUI Typography") }});
    cx.textSystem().addFonts(&.{@embedFile("fonts/lilex/Lilex-Regular.ttf")}) catch |err| if (err == error.OutOfMemory) return err;
    try cx.setGlobal(gpui.GlobalColors{});
    try cx.setGlobal(TextContext{});
    const h = try cx.openWindow(.{
        .titlebar = .{ .title = .newStatic("GPUI Typography") },
        .window_bounds = .{ .windowed = .{ .size = gpui.size(px(920), px(720)) } },
    }, Typography.make);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    if ((try h.read(cx)).next_id < 18) return error.MissingSpecimens;
    const position = gpui.point(px(18), px(18));
    w.pointer.setHovered(true);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = position } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = position } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = position } });
    if ((try h.read(cx)).family != 1) return error.FontDidNotCycle;
    try host.draw(true);
    if ((try h.read(cx)).next_id < 36) return error.SpecimensDidNotRedraw;
}

test "typography compares inverted pairs and switches family on click" {
    try tabs.testLaunch(launch);
}
test "type scale has two smaller sizes, the base, then six larger sizes" {
    const steps = (TextContext{}).scaleSteps();
    try std.testing.expectEqual(1, steps[2]);
    for (steps[1..], steps[0..8]) |next, prev| try std.testing.expectApproxEqAbs(prev * 1.33, next, 0.0001);
}
