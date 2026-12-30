//! Pixel scrolling over text, list and nested views. Zig rewrite under Apache-2.0
//! of crates/gpui_platform/benches/randomized_element_tree.rs at 8033604e6b36.
const std = @import("std");
const c = @import("common.zig");
const d = @import("../../div.zig");
const uniform = @import("../../uniform_list.zig");
const px = c.px;
const rgb = c.rgb;

pub const Workload = enum {
    text,
    virtual,
    nested,

    pub fn name(self: Workload) c.String {
        return switch (self) {
            .text => "editor-like-text",
            .virtual => "uniform-list",
            .nested => "pane-with-static-siblings",
        };
    }
};

const Pane = struct {
    workload: Workload,
    handle: d.ScrollHandle,
    list_handle: uniform.UniformListScrollHandle,
    distance: f32 = 600,
    direction: f32 = 1,

    fn init(a: std.mem.Allocator, workload: Workload) !Pane {
        var list = try uniform.UniformListScrollHandle.init(a);
        errdefer list.deinit();
        const handle = if (workload == .virtual) list.state.base_handle.clone() else try d.ScrollHandle.init(a);
        return .{ .list_handle = list, .handle = handle, .workload = workload };
    }
    pub fn deinit(self: *Pane) void {
        self.handle.deinit();
        self.list_handle.deinit();
    }
    fn scroll(self: *Pane) void {
        if (self.distance >= 6000) self.direction = -1 else if (self.distance <= 600) self.direction = 1;
        self.distance += self.direction * 12;
        self.handle.setOffset(c.g.point(px(0), px(-self.distance)));
    }
    fn advance(self: *Pane, _: *c.Window, cx: *c.Context(Pane)) void {
        self.scroll();
        cx.notify();
    }
    fn row(w: *c.Window, index: usize) !c.Div {
        var line = (try c.div(w)).flex().h(px(22)).flexShrink0();
        errdefer line.deinit();
        {
            var number = (try c.div(w)).w(px(64)).textColor(rgb(0x858585));
            errdefer number.deinit();
            line = line.child(number.child(try c.label(w, "{d:>5}", .{index})));
        }
        line = line.child((try c.div(w)).textColor(rgb(0xc586c0)).child("let "));
        {
            var name = (try c.div(w)).textColor(rgb(0x9cdcfe));
            errdefer name.deinit();
            line = line.child(name.child(try c.label(w, "line_{d}", .{index})));
        }
        return line.child((try c.div(w)).textColor(rgb(0xd4d4d4)).child(" = document.visible_lines(viewport);"));
    }

    const Rows = struct {
        pub fn call(_: *const Rows, range: d.RowRange, w: *c.Window, _: *c.App, output: *uniform.UniformListItems(c.Window)) !void {
            for (range.start..range.end) |i| try output.append(try row(w, i));
        }
    };
    pub fn render(self: *Pane, w: *c.Window, _: *c.Context(Pane)) !c.Div {
        var container = (try c.div(w)).sizeFull().fontFamily(c.installed_font).textSize(px(14)).bg(rgb(0x202020));
        errdefer container.deinit();
        if (self.workload == .virtual) {
            const list = (try uniform.uniformList(c.Window, w.allocator, "scroll-rows", 5000, Rows{})).sizeFull().trackScroll(self.list_handle);
            return container.child(list);
        }
        container = container.id("scroll-text").overflowYScroll().trackScroll(self.handle);
        for (0..1000) |i| container = container.child(try row(w, i));
        return container;
    }
};

const StaticPanel = struct {
    status: bool,
    pub fn render(self: *StaticPanel, w: *c.Window, _: *c.Context(StaticPanel)) !c.Div {
        var panel = (try c.div(w)).sizeFull().bg(rgb(0x303030)).textColor(rgb(0xcccccc));
        errdefer panel.deinit();
        const count: usize = if (self.status) 1 else 40;
        for (0..count) |i| {
            var item = (try c.div(w)).h(px(22));
            errdefer item.deinit();
            panel = panel.child(item.child(try c.label(w, "{s} {d}", .{ if (self.status) "Status" else "File", i })));
        }
        return panel;
    }
};

const Root = struct {
    pane: c.Entity(Pane),
    sidebar: c.Entity(StaticPanel),
    status: c.Entity(StaticPanel),
    nested: bool,

    const Build = struct {
        workload: Workload,
        pub fn call(self: *const @This(), _: *c.Window, cx: *c.App) !c.Entity(Root) {
            var pane = try Pane.init(cx.allocator, self.workload);
            var entity = cx.create(pane) catch |err| {
                pane.deinit();
                return err;
            };
            errdefer entity.deinit();
            var sidebar = try cx.create(StaticPanel{ .status = false });
            errdefer sidebar.deinit();
            var status = try cx.create(StaticPanel{ .status = true });
            errdefer status.deinit();
            return cx.create(Root{ .pane = entity, .sidebar = sidebar, .status = status, .nested = self.workload == .nested });
        }
    };
    pub fn deinit(self: *Root) void {
        self.pane.deinit();
        self.sidebar.deinit();
        self.status.deinit();
    }
    fn wrap(element: c.Div, handle: anytype) !c.Div {
        var el = element;
        errdefer el.deinit();
        return el.child(try handle.clone());
    }
    pub fn render(self: *Root, w: *c.Window, _: *c.Context(Root)) !c.Div {
        var root = (try c.div(w)).sizeFull().flex().flexCol();
        errdefer root.deinit();
        {
            var content = (try c.div(w)).flex().flex1().minH0();
            errdefer content.deinit();
            if (self.nested) content = content.child(try wrap((try c.div(w)).w(px(220)).hFull(), &self.sidebar));
            content = content.child(try wrap((try c.div(w)).flex1().minW0().hFull().overflowHidden(), &self.pane));
            root = root.child(content);
        }
        if (self.nested) root = root.child(try wrap((try c.div(w)).h(px(28)), &self.status));
        return root;
    }
};

pub fn measure(cx: *c.Cx, workload: Workload) !void {
    var win = try cx.addEmptyWindow();
    defer c.close(&win);
    var root = try win.replaceRoot(&Root.Build{ .workload = workload });
    defer root.deinit();
    var pane = try root.read(cx.application.runtime.appContext()).pane.clone();
    defer pane.deinit();
    try cx.runUntilIdle();
    for (0..8) |_| {
        try win.updateWindowEntity(&pane, Pane.advance);
        try cx.runUntilIdle();
    }
    try cx.benchRenderer(&pane, Pane.advance);
}

test "tree workload scroll reverses without a stationary frame and virtual uses the list offset" {
    const t = std.testing;
    for (std.enums.values(Workload)) |workload| {
        var pane = try Pane.init(t.allocator, workload);
        defer pane.deinit();
        for (0..1800) |index| {
            const prev = pane.distance;
            pane.scroll();
            try t.expectEqual(12, @abs(prev - pane.distance));
            try t.expect(pane.distance >= 600 and pane.distance <= 6000);
            if (index == 7) try t.expectEqual(696, pane.distance);
            if (index == 449) try t.expectEqual(6000, pane.distance);
            const base = pane.list_handle.state.base_handle.offset();
            try t.expectEqual(if (workload == .virtual) -pane.distance else 0, base.y.value);
        }
        try t.expectEqual(600, pane.distance);
    }
}
