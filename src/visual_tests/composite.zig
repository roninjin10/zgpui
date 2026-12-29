//! Zig rewrite under Apache-2.0 of crates/gpui_visual_tests/src/scenes/composite.rs.
//! Layout, scrolling, input and animation use the same elements as application views.
const std = @import("std");
const cells = @import("cells.zig");
const animation = @import("../animation.zig");
const styled = @import("../styled.zig").styled;
const style = @import("../style.zig");
const g = @import("../geometry.zig");
const list = @import("../list.zig");
const uniform = @import("../uniform_list.zig");
const App = @import("../app.zig").App;
const W = cells.W;
const V = cells.SceneView;
const Div = cells.Div;
const Str = cells.Str;
const px = g.px;
const mono = @import("fonts.zig").MONO_FONT;
const Svg = @import("../svg.zig").Svg(W);

pub fn build(v: *V, w: *W) !Div {
    return switch (v.spec.kind.?) {
        .atlas_filler => blk: {
            var el = (try v.div()).flex().flexWrap().gap1();
            for (0..v.count) |i| el = el.child((try v.img(i)).size(px(180)));
            break :blk (try v.root()).child(el);
        },
        .states => states(v),
        .animation_frames => tracks(v),
        .layout => layout(v, w),
        .lists_scrolled => lists(v),
        .kitchen_sink => @import("editor.zig").build(v),
        else => unreachable,
    };
}
fn states(v: *V) !Div {
    const p = v.p;
    const patch = styled(style.StyleRefinement{});
    const button = (try v.box(120, 32)).id("button").flex().itemsCenter().justifyCenter().roundedMd().bg(p.surface).border1().borderColor(p.border)
        .hover(patch.bg(p.raised).borderColor(p.accent).finish())
        .active(patch.bg(p.accent).textColor(p.accent_text).finish()).child("Button");
    const card = (try v.at(160, 60)).id("card").group("card").w(px(240)).h(px(64)).p4().flex().itemsCenter().justifyBetween().roundedLg().border1().borderColor(p.border)
        .groupHover("card", patch.borderColor(p.accent).finish()).child(button)
        .child((try v.box(10, 10)).roundedFull().bg(p.accent).invisible().groupHover("card", patch.visible().finish()));
    const field = (try v.at(160, 148)).id("field").trackFocus(&v.focus.?).w(px(240)).h(px(32)).px2().flex().itemsCenter().roundedMd().bg(p.background).border2().borderColor(p.border)
        .focusVisible(patch.borderColor(p.accent).finish()).textColor(p.muted_text).child("Text field");
    const disabled = (try v.at(160, 208)).w(px(120)).h(px(32)).flex().itemsCenter().justifyCenter().roundedMd().bg(p.surface).border1().borderColor(p.border).opacity(0.5).child("Disabled");
    return (try v.div()).relative().sizeFull().child(try v.root())
        .child((try v.at(16, 84)).child(try v.label("hover / active")))
        .child((try v.at(16, 156)).child(try v.label("focus visible")))
        .child((try v.at(16, 216)).child(try v.label("disabled")))
        .child(card).child(field).child(disabled);
}
fn block(v: *V) !Div {
    return (try v.div()).absolute().top(px(8)).h(px(24)).bg(v.p.accent);
}
fn move(el: Div, delta: f32) Div {
    return el.left(px(8 + 300 * delta));
}
fn fade(el: Div, delta: f32) Div {
    return el.opacity(delta);
}
fn grow(el: Div, delta: f32) Div {
    return el.w(px(20 + 100 * delta));
}
fn rotate(el: Svg, delta: f32) Svg {
    return el.withTransformation(.rotate(g.turns(delta)));
}
fn track(v: *V, label: Str, content: anytype) !Div {
    return (try v.div()).flex().itemsCenter().gap2().child((try v.div()).w(px(80)).flexNone().child(try v.label(label)))
        .child((try v.box(400, 40)).relative().bg(v.p.surface).child(content));
}
fn tracks(v: *V) !Div {
    const second = animation.Animation.init(.fromSeconds(1));
    const arrow = (try v.svg(@import("images.zig").pointer_svg)).size(px(32)).textColor(v.p.accent);
    return (try v.root())
        .child(try track(v, "move", animation.withAnimation(W, (try block(v)).w(px(24)), "move", second.withEasing(animation.easing.easeInOut), move)))
        .child(try track(v, "fade", animation.withAnimation(W, (try block(v)).left(px(8)).w(px(120)), "fade", second, fade)))
        .child(try track(v, "grow", animation.withAnimation(W, (try block(v)).left(px(8)), "grow", second, grow)))
        .child(try track(v, "rotate", (try v.at(8, 4)).child(animation.withAnimation(W, arrow, "rotate", second, rotate))));
}
fn item(v: *V, label: Str) !Div {
    return (try v.div()).h(px(24)).minW(px(24)).px1().flex().itemsCenter().justifyCenter().roundedSm().bg(v.p.accent).textColor(v.p.accent_text).textSize(px(11)).child(label);
}
fn padded(v: *V, element: anytype) !Div {
    const frame = (try v.div()).absolute().w(px(160)).hFull().bg(v.p.background);
    return (try v.div()).relative().w(px(200)).child(frame).child(element.w(px(160)).h(px(64)).p(g.relative(0.1)));
}
fn layout(v: *V, w: *W) !Div {
    var grid = (try v.div()).grid().gridCols(4).gap1();
    for ([_]Str{ "A", "B", "C", "D", "E", "F", "G", "H", "I", "J" }, 0..) |name, i| {
        const el = try item(v, name);
        grid = grid.child(switch (i) {
            1 => el.colSpan(2),
            4 => el.rowSpan(2).hFull(),
            else => el,
        });
    }
    var wrap = (try v.div()).flex().flexWrap().gap1();
    for ([_]f32{ 40, 70, 30, 90, 50, 60, 80, 40 }, 1..) |width, index| wrap = wrap.child((try item(v, try v.fmt("{d}", .{index}))).w(px(width)));
    var justify = (try v.div()).flex().flexCol().gap1();
    for ([_]Str{ "start", "center", "end", "between", "around" }, 0..) |name, i| {
        const line = (try v.div()).flex().bg(v.p.background);
        const row = switch (i) {
            0 => line.justifyStart(),
            1 => line.justifyCenter(),
            2 => line.justifyEnd(),
            3 => line.justifyBetween(),
            else => line.justifyAround(),
        };
        justify = justify.child(row.child(try item(v, name)).child(try item(v, "·")).child(try item(v, "·")));
    }
    const min_max = (try v.div()).flex().gap1().child((try item(v, "grow")).flexGrow1()).child((try item(v, "max 60")).flexGrow1().maxW(px(60))).child((try item(v, "min 80")).flexGrow1().minW(px(80)));
    const absolute = (try v.div()).relative().h(px(96))
        .child((try item(v, "TL")).absolute().top0().left0())
        .child((try item(v, "TR")).absolute().top0().right0())
        .child((try item(v, "BL")).absolute().bottom0().left0())
        .child((try item(v, "BR+8")).absolute().bottom(px(-8)).right(px(-8)));
    const cards = (try v.div()).flex().flexWrap().gap4().itemsStart()
        .child(try v.card("grid", 260, grid)).child(try v.card("flex wrap", 260, wrap)).child(try v.card("justify", 260, justify))
        .child(try v.card("min / max width", 260, min_max)).child(try v.card("absolute", 260, absolute));
    const panels = (try v.div()).flex().gap4()
        .child(try v.card("div · padding 10%", 260, try padded(v, (try v.div()).child((try item(v, "120 × 24")).wFull()))))
        .child(try v.card("list · padding 10%", 260, try padded(v, try list.list(W, v.list.?, Single{ .v = v }))))
        .child(try v.card("uniform_list · padding 10%", 260, try padded(v, try uniform.uniformList(W, v.a, "padded", 1, Many{ .v = v }))));
    const size = w.viewportSize();
    const popover = @import("../anchored.zig").anchored(W, v.a).position(cells.point(size.width.value - 40, size.height.value - 30)).snapToWindowWithMargin(px(8))
        .child((try v.div()).w(px(160)).p2().roundedMd().bg(v.p.raised).border1().borderColor(v.p.border)
        .shadow(try v.shadows(&.{cells.shadow(0, 4, 12, v.p.shadow)})).child("Anchored popover snapped into the window"));
    return (try v.root()).child(cards).child(panels).child(popover);
}

fn listRow(v: *V, index: usize, h: f32) !Div {
    if (v.spec.kind.? == .layout) return (try item(v, "120 × 24")).wFull();
    return (try v.div()).wFull().h(px(h)).px2().flex().itemsCenter().justifyBetween().bg(if (index % 2 == 0) v.p.surface else v.p.background)
        .borderB1().borderColor(v.p.border).child(try v.fmt("Row {d}", .{index}))
        .child((try v.div()).textColor(v.p.muted_text).fontFamily(mono).child(try v.fmt("{d} px", .{h})));
}
const Single = struct {
    v: *V,
    pub fn call(self: *Single, index: usize, _: *W, _: *App) !Div {
        return listRow(self.v, index, 24 + cells.float(index % 4) * 12);
    }
};
const Many = struct {
    v: *V,
    pub fn call(self: *Many, range: list.RowRange, _: *W, _: *App, output: *uniform.UniformListItems(W)) !void {
        for (range.start..range.end) |i| try output.append(try listRow(self.v, i, 24));
    }
};
fn panel(v: *V, label: Str, content: anytype) !Div {
    return (try v.div()).flex().flexCol().gap1().child(try v.label(label)).child((try v.box(270, 300)).border1().borderColor(v.p.border).child(content));
}
fn lists(v: *V) !Div {
    const fixed = (try uniform.uniformList(W, v.a, "uniform", 1000, Many{ .v = v })).trackScroll(v.uniform.?).sizeFull();
    const variable = (try list.list(W, v.list.?, Single{ .v = v })).sizeFull();
    return (try v.root()).child((try v.div()).flex().gap6().child(try panel(v, "uniform_list", fixed)).child(try panel(v, "list", variable)));
}
