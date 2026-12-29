//! GPUI examples/text_layout.rs at 8033604e6b36, Apache-2.0.
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;

const Layout = struct {
    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(Layout) {
        return cx.create(Layout{});
    }

    pub fn render(_: *Layout, _: *Window, cx: *gpui.Context(Layout)) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).bg(gpui.white()).flex().flexCol().gap2().p4().sizeFull();
        errdefer root.deinit();
        inline for (.{ "", " (underline)", " (line_through)" }, 0..) |suffix, decoration| {
            inline for (.{ "left", "center", "right" }, 0..) |label, alignment| {
                var line = try div(Window, a);
                line = switch (alignment) {
                    0 => line,
                    1 => line.textCenter(),
                    else => line.textRight(),
                };
                line = switch (decoration) {
                    0 => line,
                    1 => line.textDecoration1(),
                    else => line.lineThrough(),
                };
                root = root.child(line.child("Text " ++ label ++ suffix));
            }
        }
        {
            var row = (try div(Window, a)).flex().gap2().justifyBetween();
            errdefer row.deinit();
            row = row.child((try div(Window, a)).w(px(400)).border1().borderColor(gpui.blue()).p1().whitespaceNowrap()
                .overflowHidden().textCenter().child("A long non-wrapping text align center"));
            row = row.child((try div(Window, a)).w32().border1().borderColor(gpui.blue()).p1().whitespaceNowrap()
                .overflowHidden().textRight().child("100%"));
            root = root.child(row);
        }
        var row = (try div(Window, a)).flex().gap2().justifyBetween();
        errdefer row.deinit();
        const rich = try (try gpui.StyledText.init(a, "ABCD")).withHighlights(&.{
            .init(0, 1, gpui.FontWeight.EXTRA_BOLD), .init(2, 3, gpui.FontStyle.italic),
        });
        return root.child(row.child(rich));
    }
};

pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(800), px(600)), cx.platform().displayContext()) }, Layout.make);
    if (!headless) return cx.activate(true);
    const scene = (try h.erase().resolve(cx)).window.scene();
    var boxes: usize = 0;
    for (scene.quads.items) |quad| if (quad.border_color.eql(gpui.blue())) {
        boxes += 1;
    };
    // One-pixel borders can be emitted as four independent edge quads.
    if (boxes != 2 and boxes != 8) return error.MissingAlignedTextBoxes;
    if (scene.underlines.items.len < 6) return error.MissingTextDecorations;
}
test "text layout paints both alignments and six decorated lines" {
    try tabs.testLaunch(launch);
}
