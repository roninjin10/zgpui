//! GPUI examples/text_wrapper.rs at 8033604e6b36, Apache-2.0.
//! Resize the window to compare clipping, truncation, clamping and wrapping.
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;

const paragraph = "The longest word 你好世界这段是中文，こんにちはこの段落は日本語です in any of the major " ++
    "English language dictionaries is pneumonoultramicroscopicsilicovolcanoconiosis, a word that " ++
    "refers to a lung disease contracted from the inhalation of very fine silica particles, " ++
    "a url https://github.com/zed-industries/zed/pull/35724?query=foo&bar=2, " ++
    "specifically from a volcano; medically, it is the same as silicosis.";

const Wrapper = struct {
    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(Wrapper) {
        return cx.create(Wrapper{});
    }
    pub fn render(_: *Wrapper, _: *Window, cx: *gpui.Context(Wrapper)) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).id("page").sizeFull().flex().flexCol().p2().gap2().bg(gpui.white());
        errdefer root.deinit();
        {
            var row = (try div(Window, a)).flex().flexRow().flexShrink0().gap2();
            errdefer row.deinit();
            inline for (.{ "longer text in flex 1", "short flex" }) |s| {
                row = row.child((try div(Window, a)).flex().border1().borderColor(gpui.red()).textEllipsis().child(s));
            }
            row = row.child((try div(Window, a)).overflowHidden().border1().borderColor(gpui.red()).textEllipsis().wFull().child("A short text in normal div"));
            root = root.child(row);
        }
        root = root.child((try div(Window, a)).flexShrink0().textXl().truncate().border1().borderColor(gpui.blue()).child("ELLIPSIS: " ++ paragraph));
        root = root.child((try div(Window, a)).flexShrink0().textXl().overflowHidden().textEllipsis().lineClamp(2).border1().borderColor(gpui.blue()).child("ELLIPSIS 2 lines: " ++ paragraph));
        root = root.child((try div(Window, a)).flexShrink0().textXl().overflowHidden().textOverflow(.{ .truncate = "" }).border1().borderColor(gpui.green()).child("TRUNCATE: " ++ paragraph));
        root = root.child((try div(Window, a)).flexShrink0().textXl().overflowHidden().textOverflow(.{ .truncate = "" }).lineClamp(3).border1().borderColor(gpui.green()).child("TRUNCATE 3 lines: " ++ paragraph));
        root = root.child((try div(Window, a)).flexShrink0().textXl().whitespaceNowrap().overflowHidden().border1().borderColor(gpui.black()).child("NOWRAP: " ++ paragraph));
        return root.child((try div(Window, a)).textXl().wFull().child(paragraph));
    }
};

pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(800), px(600)), cx.platform().displayContext()) }, Wrapper.make);
    if (!headless) return cx.activate(true);
    const scene = (try h.erase().resolve(cx)).window.scene();
    var counts: [4]usize = @splat(0);
    for (scene.quads.items) |quad| {
        if (quad.border_color.a == 0) continue;
        for ([_]gpui.Hsla{ gpui.red(), gpui.blue(), gpui.green(), gpui.black() }, 0..) |color, i| if (quad.border_color.eql(color)) {
            counts[i] += 1;
        };
    }
    // A thin border may be painted as a separate quad for each edge.
    for (counts, [_]usize{ 3, 2, 2, 1 }) |actual, boxes| {
        if (actual != boxes and actual != boxes * 4) return error.MissingOverflowExample;
    }
}
test "text wrapping and truncation modes produce their bordered rows" {
    try tabs.testLaunch(launch);
}
