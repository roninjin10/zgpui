//! Interaction style comparisons from gpui_visual_tests/src/scenes/style_cases.rs.
const std = @import("std");
const s = @import("scene.zig");
const cells = @import("cells.zig");
const W = cells.W;
const Div = cells.Div;
const app = @import("../app.zig");
const App = app.App;
const Focus = @import("../focus.zig").FocusHandle;
const Style = @import("../style.zig").StyleRefinement;
const styled = @import("../styled.zig").styled;
const g = @import("../geometry.zig");
const Point = g.Point(g.Pixels);
const px = g.px;
const Frame = @import("render.zig").FrameContext;
const away = cells.point(230, 110);
const beside = cells.point(90, 30);
const on = cells.point(110, 50);
const other = cells.point(20, 100);
const source = cells.point(20, 20);

fn press(f: *Frame, p: Point) !void {
    try f.moveMouse(p);
    try f.mouseDown(p);
}
fn click(f: *Frame, p: Point) !void {
    try press(f, p);
    try f.mouseUp(p);
}
const Trigger = enum {
    hover,
    group_hover,
    active,
    group_active,
    focus,
    in_focus,
    focus_visible,
    drag_over,
    group_drag_over,
    fn placements(t: Trigger) []const Placement {
        return switch (t) {
            .hover, .active, .drag_over => &.{ .element, .parent },
            .focus, .focus_visible => &.{.element},
            .in_focus => &.{ .element, .child },
            else => &.{ .own, .nested_own, .member, .nested_member },
        };
    }
    fn frame(comptime t: Trigger, comptime i: usize) s.Frame {
        return .init(([_][]const u8{ "before", "beside", "triggered", "after" })[i], struct {
            fn prepare(f: *Frame) !void {
                switch (t) {
                    .hover, .group_hover => try f.moveMouse(([_]Point{ away, beside, on, away })[i]),
                    .active, .group_active => switch (i) {
                        0 => try f.moveMouse(on),
                        1 => try press(f, beside),
                        2 => {
                            try f.mouseUp(beside);
                            try press(f, on);
                        },
                        else => try f.mouseUp(on),
                    },
                    .focus, .in_focus => if (i == 0) try f.moveMouse(on) else try click(f, if (i == 2) on else other),
                    .focus_visible => if (i == 2) try f.pressKey("a") else try click(f, if (i == 1) on else other),
                    .drag_over, .group_drag_over => {
                        if (i == 0) try press(f, source);
                        try f.dragMouse(([_]Point{ away, beside, on, away })[i]);
                        if (i == 3) try f.mouseUp(away);
                    },
                }
            }
        }.prepare);
    }
};
const Placement = enum { element, parent, child, own, nested_own, member, nested_member };
const Application = enum { never, always, triggered };
pub const Case = struct {
    trigger: Trigger,
    placement: Placement,
    identified: bool,
    application: Application = .triggered,
    pub fn scene(c: Case, application: Application) s.SceneSpec {
        var config = c;
        config.application = application;
        return .{ .name = "style_case", .description = "Interaction style", .size = cells.extent(240, 120), .style_case = config, .frames = switch (c.trigger) {
            inline else => |t| comptime &.{ t.frame(0), t.frame(1), t.frame(2), t.frame(3) },
        } };
    }
    pub fn build(c: Case, p: s.Palette, cx: *App) !W.Views.AnyView {
        var focus = try cx.focusHandle();
        errdefer focus.deinit();
        var child = try cx.focusHandle();
        errdefer child.deinit();
        var second = try cx.focusHandle();
        errdefer second.deinit();
        const view = try cx.create(View{ .c = c, .p = p, .focus = focus, .child = child, .second = second });
        return W.Views.AnyView.from(view);
    }
};

pub fn cases() []const Case {
    return comptime blk: {
        var all: [38]Case = undefined;
        var i = 0;
        for (std.enums.values(Trigger)) |t| for (t.placements()) |placement| {
            for ([_]bool{ true, false }) |id| {
                if (!id and (t == .active or t == .group_active)) continue;
                all[i] = .{ .trigger = t, .placement = placement, .identified = id };
                i += 1;
            }
        };
        const result = all;
        break :blk &result;
    };
}
const Preview = struct {
    fn create(_: *const s.Palette, _: Point, _: *W, cx: *App) !@import("../entity.zig").Entity(Preview) {
        return cx.create(Preview{});
    }
    pub fn render(_: *Preview, _: *W, cx: *app.Context(Preview)) !Div {
        return Div.init(cx.app.allocator);
    }
};
const View = struct {
    c: Case,
    p: s.Palette,
    focus: Focus,
    child: Focus,
    second: Focus,
    pub fn deinit(v: *View) void {
        v.focus.deinit();
        v.child.deinit();
        v.second.deinit();
    }
    fn effect(p: s.Palette, el: anytype, layout: bool) @TypeOf(el) {
        const result = el.bg(p.accent).borderColor(p.tick).rounded(px(6));
        return if (layout) result.pl(px(12)).textColor(p.accent_text) else result;
    }
    fn over(base: Style, p: *const s.Palette, _: *W, _: *App) Style {
        return effect(p.*, styled(base), false).finish();
    }
    fn apply(v: *View, el: Div) Div {
        const e = if (v.c.identified) el.id("styled") else el;
        const layout = switch (v.c.trigger) {
            .hover, .group_hover => v.c.identified,
            .drag_over, .group_drag_over => false,
            else => true,
        };
        const patch = effect(v.p, styled(Style{}), layout).finish();
        return switch (v.c.application) {
            .never => e,
            .always => effect(v.p, e, layout),
            .triggered => switch (v.c.trigger) {
                .hover => e.hover(patch),
                .group_hover => e.groupHover("g", patch),
                .active => e.active(patch),
                .group_active => e.groupActive("g", patch),
                .focus => e.focus(patch),
                .in_focus => e.inFocus(patch),
                .focus_visible => e.focusVisible(patch),
                .drag_over => e.dragOver(s.Palette, over),
                .group_drag_over => e.groupDragOver(s.Palette, "g", patch),
            },
        };
    }
    fn noop(_: *const @import("../interactive.zig").ClickEvent, _: *W, _: *App) void {}
    fn at(a: std.mem.Allocator, x: f32, y: f32, w: f32, h: f32) !Div {
        return (try Div.init(a)).absolute().left(px(x)).top(px(y)).w(px(w)).h(px(h));
    }
    fn boxed(v: *View, e: Div) Div {
        return e.bg(v.p.surface).border1().borderColor(v.p.border).textColor(v.p.text);
    }
    pub fn render(v: *View, _: *W, cx: *app.Context(View)) !Div {
        const a = cx.app.allocator;
        const e = v.boxed(try at(a, 20, 20, 80, 40));
        const subject = switch (v.c.placement) {
            .element => v.apply(e.trackFocus(&v.focus).child("Element")),
            .parent => v.apply(e.child((try at(a, 0, 0, 40, 30)).id("child").onClick(noop).child("Child"))),
            .own, .nested_own => v.apply(e.group("g").child("Group")),
            .child, .member, .nested_member => blk: {
                const inner = v.boxed(try at(a, 30, 6, 40, 26)).child("Aa");
                break :blk if (v.c.placement == .child) e.trackFocus(&v.focus).child(v.apply(inner.trackFocus(&v.child))) else e.group("g").child(v.apply(inner));
            },
        };
        var outer = (try at(a, 80, 20, 140, 80)).bg(v.p.raised);
        if (v.c.placement == .nested_member or v.c.placement == .nested_own) outer = outer.group("g");
        return (try Div.init(a)).relative().sizeFull()
            .child((try at(a, 10, 10, 20, 20)).id("drag source").bg(v.p.border).onDrag(v.p, Preview.create))
            .child((try at(a, 10, 90, 20, 20)).trackFocus(&v.second).bg(v.p.border))
            .child(outer.child(subject));
    }
};
