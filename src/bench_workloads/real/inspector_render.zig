//! Closed-inspector grid and file panel. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform/benches/inspector_render.rs in zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const Window = ui.Window;
const App = ui.App;
const Context = ui.Context;
const div = ui.div;
const px = ui.px;
const rgb = ui.rgb;
const enabled = @import("../../inspector.zig").enabled;

pub const grid_scales = [_]usize{ 100, 1000, 10000 };
pub const panel_scales = [_]usize{ 50, 500 };
pub const Lifecycle = struct {
    cycles: usize = 0,
    other: bool = false,
};
pub const lifecycles: []const Lifecycle = if (enabled)
    &.{ .{}, .{ .cycles = 2 }, .{ .other = true }, .{ .cycles = 2, .other = true } }
else
    &.{.{}};

pub const Input = struct {
    scale: usize,
    lifecycle: Lifecycle,

    pub fn label(comptime self: Input, comptime unit: []const u8) []const u8 {
        return std.fmt.comptimePrint("{d}-{s}-{d}-cycles{s}", .{
            self.scale, unit, self.lifecycle.cycles, if (self.lifecycle.other) "-other-window" else "",
        });
    }
};

fn toggle(w: *Window, app: *App) !void {
    try w.toggleInspector(app);
    w.refresh();
}
fn activate(w: *Window, _: *App) void {
    w.activateWindow();
}
fn active(w: *Window, _: *App) bool {
    return w.isWindowActive();
}

/// The application retains both windows through the measurement. Restore
/// activation after opening the second one to avoid background throttling.
pub fn measure(comptime T: type, cx: *ui.Cx, input: Input, label: []const u8) !void {
    var win = try ui.emptyWindow(cx);
    var view = try ui.mount(&win, T, input.scale);
    defer view.deinit();
    var other_window: ?ui.Win = null;
    if (enabled) {
        for (0..2 * input.lifecycle.cycles) |step| {
            try win.update(toggle);
            try cx.runUntilIdle();
            if (try win.update(Window.isInspectorPicking) != (step % 2 == 0))
                return error.IncorrectInspectorTransition;
        }
        if (try win.update(Window.isInspectorPicking)) return error.InspectorStillOpen;
        if (input.lifecycle.other) {
            other_window = try ui.emptyWindow(cx);
            try other_window.?.update(Window.toggleInspector);
            if (!try other_window.?.update(Window.isInspectorPicking)) return error.InspectorDidNotOpen;
        }
        try win.update(activate);
        try cx.runUntilIdle();
        if (!try win.update(active)) return error.InactiveMeasuredWindow;
    }
    try cx.runUntilIdle();
    try ui.redraw(&win);
    try cx.benchRenderer(&view, T.step);
    if (enabled) {
        if (try win.update(Window.isInspectorPicking)) return error.InspectorStillOpen;
        if (other_window) |*other| {
            if (!try other.update(Window.isInspectorPicking)) return error.InspectorClosedDuringMeasurement;
        }
    }
    const state = try cx.application.runtime.appContext().entities.tryRead(&view);
    const frames = cx.bencher.iterations;
    if (frames == 0) return error.IncorrectFrameCount;
    if (T == BareGrid) {
        if (state.alternate != (frames % 2 == 1)) return error.IncorrectGridColor;
    } else {
        if (state.selected_row != frames % input.scale) return error.IncorrectSelectedRow;
    }
    var buf: [96]u8 = undefined;
    ui.stats(try ui.scene(&win), try std.fmt.bufPrint(&buf, "inspector/{s}", .{label}));
}

const column_count = 100;
const node_size = 6;
pub const BareGrid = struct {
    node_count: usize,
    alternate: bool = false,

    pub fn init(_: std.mem.Allocator, count: usize) !BareGrid {
        return .{ .node_count = count };
    }
    fn step(self: *BareGrid, _: *Window, ctx: *Context(BareGrid)) void {
        self.alternate = !self.alternate;
        ctx.notify();
    }
    pub fn render(self: *BareGrid, w: *Window, _: *Context(BareGrid)) !ui.Div {
        const bg = rgb(if (self.alternate) 0x334455 else 0x445566);
        var grid = (try div(w, @src())).id("bare-grid").flex().flexCol().size(px(column_count * node_size));
        errdefer grid.deinit();
        for (0..self.node_count / column_count) |index| {
            var row = (try div(w, @src())).id(.{ "row", index }).flex().h(px(node_size)).flexShrink0();
            errdefer row.deinit();
            for (0..column_count) |col| {
                var node = (try div(w, @src())).id(.{ "node", col }).size(px(node_size)).flexShrink0()
                    .bg(bg).border1().borderColor(rgb(0x8899aa)).rounded(px(2));
                if (col % 2 == 0) node = node.cursorPointer();
                row = row.child(node);
            }
            grid = grid.child(row);
        }
        return grid;
    }
};

const row_height = 24;
pub const Panel = struct {
    allocator: std.mem.Allocator,
    labels: []ui.String,
    counts: []ui.String,
    selected_row: usize = 0,

    pub fn init(a: std.mem.Allocator, count: usize) !Panel {
        const labels = try a.alloc(ui.String, count);
        errdefer a.free(labels);
        const counts = try a.alloc(ui.String, count);
        errdefer a.free(counts);
        @memset(labels, .{});
        @memset(counts, .{});
        errdefer for (labels, counts) |*l, *c| {
            l.deinit();
            c.deinit();
        };
        for (labels, counts, 0..) |*label, *n, i| {
            label.* = try ui.format(a, "crates/module_{d}/src/file_{d}.rs", .{ i % 17, i });
            n.* = try ui.format(a, "{d}", .{i * 7 % 100});
        }
        return .{ .allocator = a, .labels = labels, .counts = counts };
    }
    pub fn deinit(self: *Panel) void {
        for (self.labels, self.counts) |*l, *c| {
            l.deinit();
            c.deinit();
        }
        self.allocator.free(self.labels);
        self.allocator.free(self.counts);
    }
    fn step(self: *Panel, _: *Window, ctx: *Context(Panel)) void {
        self.selected_row = (self.selected_row + 1) % self.labels.len;
        ctx.notify();
    }
    pub fn render(self: *Panel, w: *Window, _: *Context(Panel)) !ui.Div {
        var panel = (try div(w, @src())).id("panel").flex().flexCol().w(px(320))
            .h(px(@floatFromInt(row_height * self.labels.len))).bg(rgb(0x1b1f24));
        errdefer panel.deinit();
        for (self.labels, self.counts, 0..) |*label, *count, i| {
            var row = (try div(w, @src())).id(.{ "row", i }).flex().itemsCenter().gap2().px2().h(px(row_height))
                .flexShrink0().roundedSm().cursorPointer().hover(ui.background(0x2a3038)).active(ui.background(0x343c46));
            errdefer row.deinit();
            if (i == self.selected_row) row = row.bg(rgb(0x1f4f82));
            row = row.onClick(ui.click).child((try div(w, @src())).size4().flexShrink0().roundedSm()
                .bg(rgb(if (i % 3 == 0) 0x6aa1ff else 0x8fbf6a)));
            row = row.child((try div(w, @src())).flex1().overflowHidden().textSm().textColor(rgb(0xd0d4da)).child(label.clone()));
            row = row.child((try div(w, @src())).textXs().textColor(rgb(0x8a919c)).child(count.clone()));
            panel = panel.child(row);
        }
        return panel;
    }
};

test "real benchmark panel releases partially initialized file labels" {
    const Probe = struct {
        fn build(a: std.mem.Allocator) !void {
            var panel = try Panel.init(a, 5);
            defer panel.deinit();
            try std.testing.expectEqualStrings("crates/module_4/src/file_4.rs", panel.labels[4].asStr());
            try std.testing.expectEqualStrings("28", panel.counts[4].asStr());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.build, .{});
}
