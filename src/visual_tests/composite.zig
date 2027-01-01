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
        .still_pointer => stillPointer(v),
        .overlays => overlays(v),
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
    if (v.spec.kind.? == .still_pointer) return interactiveRow(v, try v.fmt("Row {d}", .{index}), h);
    if (v.spec.kind.? == .layout) return (try item(v, "120 × 24")).wFull();
    return (try v.div()).wFull().h(px(h)).px2().flex().itemsCenter().justifyBetween().bg(if (index % 2 == 0) v.p.surface else v.p.background)
        .borderB1().borderColor(v.p.border).child(try v.fmt("Row {d}", .{index}))
        .child((try v.div()).textColor(v.p.muted_text).fontFamily(mono).child(try v.fmt("{d} px", .{h})));
}
const Single = struct {
    v: *V,
    pub fn call(self: *Single, index: usize, _: *W, _: *App) !Div {
        return listRow(self.v, index, if (self.v.spec.kind.? == .still_pointer) 24 + cells.float(index % 3) * 8 else 24 + cells.float(index % 4) * 12);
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

// Port of gpui_visual_tests/src/scenes/interaction.rs.
const patchBuilder = styled(style.StyleRefinement{});
const Palette = @import("scene.zig").Palette;
const deferred = @import("../deferred.zig").deferred;

fn highlighted(p: Palette) style.StyleRefinement {
    return patchBuilder.bg(p.accent).textColor(p.accent_text).finish();
}

fn interactiveRow(v: *V, name: Str, height: f32) !Div {
    return (try v.div()).id(name).flexNone().wFull().h(px(height)).px2().flex().itemsCenter().borderB1().borderColor(v.p.border).hover(highlighted(v.p)).child(name);
}

fn stillPointer(v: *V) !Div {
    if (v.panels != null) return panelContainer(v);
    var rows = (try v.div()).id("rows").sizeFull().overflowYScroll().flex().flexCol();
    if (v.inserted) rows = rows.child(try interactiveRow(v, "New", 24));
    for (0..30) |i| rows = rows.child(try listRow(v, i, 24));
    const fixed = (try uniform.uniformList(W, v.a, "uniform", 100, Many{ .v = v })).sizeFull();
    const variable = (try list.list(W, v.list.?, Single{ .v = v })).sizeFull();
    var panels = (try v.div()).relative().sizeFull();
    inline for (.{ rows, fixed, variable }, .{ "div", "uniform_list", "list" }, 0..) |body, name, i| {
        const x = 24 + i * 184;
        panels = panels.child((try v.at(x, 44)).child(try v.label(name)))
            .child((try v.at(x - 10, 147)).w(px(8)).h(px(2)).bg(v.p.tick))
            .child((try v.at(x, 64)).w(px(160)).h(px(216)).overflowHidden().bg(v.p.surface).child(body));
    }
    return panels;
}

fn panelContainer(v: *V) !Div {
    const panels = W.Views.cached(try v.panels.?.clone(), cells.fullSize());
    var root = (try v.div()).relative().sizeFull().child(try v.root()).child((try v.div()).absolute().inset0().child(panels));
    if (v.show_modal) root = root.child((try v.div()).absolute().inset0().occlude().bg(@import("../color.zig").black().opacity(0.3)).flex().itemsCenter().justifyCenter()
        .child((try v.div()).p4().roundedMd().bg(v.p.raised).border1().borderColor(v.p.border).child("Dialog")));
    return root;
}

fn boxed(p: Palette, el: Div) Div {
    return el.bg(p.surface).border1().borderColor(p.border).roundedMd();
}
fn floating(p: Palette, el: Div) Div {
    return boxed(p, el).bg(p.raised).shadowMd();
}
fn overlayButton(v: *V, x: f32, y: f32, name: Str) !Div {
    return boxed(v.p, try v.at(x, y)).id(name).w(px(88)).h(px(28)).flex().itemsCenter().justifyCenter().hover(patchBuilder.borderColor(v.p.accent).finish()).child(name);
}

const Popup = struct {
    p: Palette,
    width: f32,
    text: Str,
    offset: ?g.Point(g.Pixels) = null,
    pub fn call(self: *Popup, _: *W, cx: *App) !?@import("../view.zig").AnyView(W) {
        return @import("../view.zig").AnyView(W).from(try cx.create(self.*));
    }
    fn preview(value: *const Palette, offset: g.Point(g.Pixels), _: *W, cx: *App) !@import("../entity.zig").Entity(Popup) {
        return cx.create(Popup{ .p = value.*, .width = 88, .text = "Dragged", .offset = offset });
    }
    pub fn render(self: *Popup, _: *W, cx: *@import("../app.zig").Context(Popup)) !Div {
        const fonts = @import("fonts.zig");
        var el = (try Div.init(cx.app.allocator)).textColor(self.p.text).fontFamily(fonts.UI_FONT).textSize(px(13));
        el.textStyle().font_fallbacks = fonts.fallbackFonts(&.{});
        el = floating(self.p, el).w(px(self.width));
        if (self.offset) |offset| return (try Div.init(cx.app.allocator)).pl(offset.x).pt(offset.y).child(el.p1().child(self.text));
        return el.p2().child(self.text);
    }
    fn over(base: style.StyleRefinement, value: *const Palette, _: *W, _: *App) style.StyleRefinement {
        return styled(base).borderColor(value.accent).finish();
    }
};

fn overlays(v: *V) !Div {
    const p = v.p;
    const panelBox = boxed(p, try v.at(136, 56)).w(px(200)).h(px(72)).p2().overflowHidden()
        .child("A panel that clips its content at its edges, which cut this text off.")
        .child(try deferred(W, floating(p, try v.at(24, 40)).w(px(120)).h(px(72)).p2().child("Deferred popover")));
    var root = (try v.div()).relative().sizeFull().child(try v.root())
        .child((try overlayButton(v, 16, 56, "Tooltip")).tooltip(Popup{ .p = p, .width = 120, .text = "Below and right" }))
        .child(try overlayButton(v, 16, 96, "Behind")).child(panelBox)
        .child(boxed(p, try v.at(136, 136)).w(px(200)).h(px(56)).p2().flex().justifyEnd().child("After"));
    inline for (.{ 1, 0 }) |priority| {
        var tile = boxed(p, try v.at(if (priority == 1) 368 else 408, if (priority == 1) 56 else 88)).w(px(96)).h(px(64)).p1().flex().itemsEnd().justifyEnd();
        if (priority == 1) tile = tile.bg(p.accent).textColor(p.accent_text);
        root = root.child((try deferred(W, tile.child(if (priority == 1) "priority 1" else "priority 0"))).withPriority(priority));
    }
    root = root.child((try overlayButton(v, 256, 234, "Wide")).tooltip(Popup{ .p = p, .width = 420, .text = "Ends at the right edge" }))
        .child((try overlayButton(v, 464, 324, "Corner")).tooltip(Popup{ .p = p, .width = 120, .text = "Above and left" }))
        .child((try overlayButton(v, 16, 234, "Drag me")).onDrag(p, Popup.preview))
        .child(boxed(p, try v.at(88, 280)).w(px(120)).h(px(56)).p2().dragOver(Palette, Popup.over).child("Drop here"));
    if (v.show_modal) {
        var menu = floating(p, try v.at(40, 60)).id("menu").occlude().w(px(120)).p1();
        inline for (.{ "First", "Second", "Third" }) |name| menu = menu.child((try v.div()).id(name).h(px(28)).px2().flex().itemsCenter().roundedSm().hover(highlighted(p)).child(name));
        root = root.child(try deferred(W, menu));
    }
    return root;
}
