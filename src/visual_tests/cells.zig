//! Scene view state and labelled grids. Zig rewrite under Apache-2.0 of
//! crates/gpui_visual_tests/src/{cells,scene,scenes}.rs.
const std = @import("std");
const s = @import("scene.zig");
const ui = @import("../window.zig");
const g = @import("../geometry.zig");
const d = @import("../div.zig");
const images = @import("images.zig");
const assets = @import("../assets.zig");
const App = @import("../app.zig").App;
const Context = @import("../app.zig").Context;
const style = @import("../style.zig");
const px = g.px;
pub const W = ui.Window;
pub const Div = d.Div(W);
pub const Bounds = g.Bounds(g.Pixels);
pub const Canvas = @import("../canvas.zig").Canvas(W, void);
pub const Str = []const u8;
pub fn point(x: f32, y: f32) g.Point(g.Pixels) {
    return .init(px(x), px(y));
}
pub fn extent(w: f32, h: f32) g.Size(g.Pixels) {
    return .init(px(w), px(h));
}
pub fn float(i: usize) f32 {
    return @floatFromInt(i);
}
pub fn fullSize() style.StyleRefinement {
    return @import("../styled.zig").styled(style.StyleRefinement{}).sizeFull().finish();
}
pub fn shadow(x: f32, y: f32, blur: f32, color: @import("../color.zig").Hsla) style.BoxShadow {
    return style.BoxShadow.init(px(x), px(y), color).blurRadius(px(blur));
}

const Square = struct {
    color: @import("../color.zig").Hsla,
    pub fn render(self: *Square, _: *W, cx: *Context(Square)) !Div {
        return (try Div.init(cx.app.allocator)).size(px(40)).bg(self.color);
    }
};

/// Mounted state. Assets, scroll offsets, cached children and focus survive frame changes.
pub const SceneView = struct {
    spec: s.SceneSpec,
    p: s.Palette,
    a: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    focus: ?@import("../focus.zig").FocusHandle = null,
    panels: ?@import("../entity.zig").Entity(SceneView) = null,
    inserted: bool = false,
    show_modal: bool = false,
    list: ?@import("../list.zig").ListState(W) = null,
    uniform: ?@import("../uniform_list.zig").UniformListScrollHandle = null,
    scroll: [2]?d.ScrollHandle = .{ null, null },
    square: ?@import("../entity.zig").Entity(Square) = null,
    sprites: [16]assets.RenderImage = undefined,
    count: usize = 0,
    renders: usize = 0,

    pub fn build(spec: s.SceneSpec, p: s.Palette, w: *W, cx: *App) !W.Views.AnyView {
        const a = cx.allocator;
        var v = SceneView{ .spec = spec, .p = p, .scratch = .init(a), .a = a };
        errdefer v.deinit();
        switch (spec.kind orelse return error.InvalidScene) {
            .opacity_blend => {
                v.square = try cx.create(Square{ .color = p.accent });
                v.addImage(.icon) catch |err| if (err == error.OutOfMemory) return err;
            },
            .draw_order => try v.addImage(.bars),
            .sprites => {
                try v.addImage(.bars);
                try v.addImage(.plate);
                try v.addImage(.hues);
            },
            .image_fit => try v.addImage(.fit),
            .atlas_filler => for (0..16) |i| try v.addImage(.{ .noise = .{ .side = 512, .seed = spec.seed *% 16 +% @as(u32, @intCast(i)) } }),
            .content_masks => for (&v.scroll) |*handle| {
                handle.* = try .init(a);
                handle.*.?.setOffset(point(0, -37.5));
            },
            .kitchen_sink => {
                v.focus = try cx.focusHandle();
                try w.focus(&v.focus.?, cx);
            },
            .states => v.focus = (try cx.focusHandle()).tabIndex(1).tabStop(true),
            .still_pointer => {
                var child = SceneView{ .spec = spec, .p = p, .scratch = .init(a), .a = a };
                errdefer child.deinit();
                child.list = try .init(a, 100, .top, px(100));
                v.panels = try cx.create(child);
            },
            .layout => v.list = try .init(a, 1, .top, px(0)),
            .lists_scrolled => {
                v.uniform = try .init(a);
                v.uniform.?.state.base_handle.setOffset(point(0, -12007.5));
                v.list = try .init(a, 200, .top, px(200));
                v.list.?.scrollTo(.{ .item_ix = 50, .offset_in_item = px(10.5) });
            },
            else => {},
        }
        return .from(try cx.create(v));
    }
    fn addImage(self: *SceneView, kind: images.Source) !void {
        self.sprites[self.count] = try kind.render(self.a);
        self.count += 1;
    }
    pub fn deinit(self: *SceneView) void {
        for (self.sprites[0..self.count]) |*item| item.deinit();
        if (self.panels) |*panels| panels.deinit();
        if (self.square) |*square| square.deinit();
        if (self.focus) |*focus| focus.deinit();
        if (self.uniform) |*uniform| uniform.deinit();
        if (self.list) |*list| list.deinit();
        for (&self.scroll) |*handle| if (handle.*) |*v| v.deinit();
        self.scratch.deinit();
    }
    pub fn openModal(self: *SceneView, _: *W, cx: *Context(SceneView)) void {
        self.show_modal = true;
        cx.notify();
    }
    pub fn render(self: *SceneView, w: *W, _: *Context(SceneView)) anyerror!Div {
        _ = self.scratch.reset(.retain_capacity);
        self.renders += 1;
        return switch (self.spec.kind.?) {
            .text_scripts, .text_sizes, .text_contrast, .text_subpixel, .text_baselines, .text_shaping, .text_wrap, .text_decorations => @import("text.zig").build(self),
            .kitchen_sink, .layout, .lists_scrolled, .states, .still_pointer, .overlays, .animation_frames, .atlas_filler => @import("composite.zig").build(self, w),
            else => @import("primitives.zig").build(self),
        };
    }
    /// Borrowed labels and shadow arrays live until the next render. Elements
    /// and their retained interactions are dropped by Window's element arena.
    pub fn fmt(self: *SceneView, comptime format: Str, args: anytype) !Str {
        return std.fmt.allocPrint(self.scratch.allocator(), format, args);
    }
    pub fn div(self: *SceneView) !Div {
        // Listeners may outlive the scene after a view replacement. Keep the
        // interaction box on the app allocator, and only child arrays in scratch.
        var el = try Div.init(self.a);
        el.allocator = self.scratch.allocator();
        return el;
    }
    pub fn box(self: *SceneView, width: f32, height: f32) !Div {
        return (try self.div()).w(px(width)).h(px(height));
    }
    pub fn at(self: *SceneView, x: f32, y: f32) !Div {
        return (try self.div()).absolute().left(px(x)).top(px(y));
    }
    pub fn root(self: *SceneView) !Div {
        const title = if (self.spec.kind.? == .draw_order) "draw order · top: blue behind / bottom: blue in front" else self.spec.name;
        return (try self.div()).flex().flexCol().gap3().p4().sizeFull().child((try self.div()).textSize(px(12)).fontWeight(.SEMIBOLD).textColor(self.p.muted_text).child(title));
    }
    pub fn label(self: *SceneView, value: Str) !Div {
        return (try self.div()).textSize(px(10)).lineHeight(px(14)).textColor(self.p.muted_text).child(value);
    }
    pub fn row(self: *SceneView, value: Str) !Div {
        return (try self.div()).flex().gap2().itemsCenter().child((try self.div()).w(px(120)).flexNone().child(try self.label(value)));
    }
    pub fn header(self: *SceneView, labels: []const Str, width: f32) !Div {
        var content = (try self.div()).flex().gap4();
        for (labels) |value| content = content.child((try self.div()).w(px(width)).flexNone().child(try self.label(value)));
        return (try self.row("")).child(content);
    }
    pub fn card(self: *SceneView, name: Str, width: f32, content: anytype) !Div {
        return (try self.div()).flex().flexCol().gap1().child(try self.label(name)).child((try self.div()).w(px(width)).p1().bg(self.p.surface).border1().borderColor(self.p.border).child(content));
    }
    pub fn shadows(self: *SceneView, list: []const style.BoxShadow) ![]const style.BoxShadow {
        return self.scratch.allocator().dupe(style.BoxShadow, list);
    }
    pub fn img(self: *SceneView, index: usize) !@import("../img.zig").Img(W) {
        return @import("../img.zig").img(W, self.a, &self.sprites[index]);
    }
    pub fn svg(self: *SceneView, bytes: Str) !@import("../svg.zig").Svg(W) {
        return (try @import("../svg.zig").svg(W, self.a)).data(bytes);
    }
    pub fn painted(self: *SceneView, painter: anytype) !Canvas {
        return (try Canvas.init(self.a, noPrepare, painter)).sizeFull();
    }
    pub fn shape(self: *SceneView, width: f32, height: f32, painter: anytype) !Div {
        return (try self.box(width, height)).flexNone().child(try self.painted(painter));
    }
    pub fn grid(self: *SceneView, width: f32, height: f32, labels: []const Str) !Grid {
        var top = (try self.div()).flex().gap2().child((try self.div()).w(px(120)).flexNone());
        for (labels) |name| top = top.child((try self.div()).w(px(width)).flexNone().flex().justifyCenter().child(try self.label(name)));
        return .{ .view = self, .width = width, .height = height, .content = (try self.div()).flex().flexCol().gap2().child(top) };
    }
};
fn noPrepare(_: Bounds, _: *W, _: *App) void {}
pub const Grid = struct {
    view: *SceneView,
    width: f32,
    height: f32,
    content: Div,
    pub fn cell(self: Grid, content: anytype) !Div {
        const v = self.view;
        return (try v.box(self.width, self.height)).relative().flexNone()
            .child((try v.div()).absolute().inset0().child(try v.painted(Marker{ .v = v, .kind = .checker })))
            .child((try v.div()).absolute().inset0().flex().itemsCenter().justifyCenter().child(content))
            .child((try v.div()).absolute().inset0().child(try v.painted(Marker{ .v = v, .kind = .ticks })));
    }
    pub fn append(self: *Grid, row_element: Div) void {
        self.content = self.content.child(row_element);
    }
};
pub const Marker = struct {
    v: *SceneView,
    kind: enum { checker, ticks, reference },
    pub fn call(self: *Marker, b: Bounds, _: void, w: *W, _: *App) !void {
        const p = self.v.p;
        const hair = 1 / w.scaleFactor();
        const width = b.size.width.value;
        const height = b.size.height.value;
        switch (self.kind) {
            .reference => try w.paintQuad(ui.fill(.init(b.origin, extent(hair, height)), p.tick)),
            .checker => {
                try w.paintQuad(ui.fill(b, p.checker[1]));
                const cols: usize = @intFromFloat(@ceil(width / 8));
                const rows: usize = @intFromFloat(@ceil(height / 8));
                for (0..rows) |y| {
                    var x = y % 2;
                    while (x < cols) : (x += 2) {
                        const square = Bounds.init(b.origin.add(point(float(x) * 8, float(y) * 8)), extent(8, 8));
                        try w.paintQuad(ui.fill(square.intersect(b), p.checker[0]));
                    }
                }
            },
            .ticks => for (0..4) |i| {
                const right = i % 2 == 1;
                const bottom = i >= 2;
                const x = b.origin.x.value + width - hair;
                const y = b.origin.y.value + height - hair;
                try w.paintQuad(ui.fill(.init(point(if (right) x + hair - 6 else b.origin.x.value, if (bottom) y else b.origin.y.value), extent(6, hair)), p.tick));
                try w.paintQuad(ui.fill(.init(point(if (right) x else b.origin.x.value, if (bottom) y + hair - 6 else b.origin.y.value), extent(hair, 6)), p.tick));
            },
        }
    }
};
