//! Non-virtualized dashboard and interactive canvas rows. Zig rewrite under
//! Apache-2.0 of crates/gpui_platform/benches/dashboard_table.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const App = ui.App;
const Window = ui.Window;
const Context = ui.Context;
const Div = ui.Div;
const div = ui.div;
const px = ui.px;
const rgb = ui.rgb;
const point = ui.point;
const semibold = @import("../../font.zig").FontWeight.SEMIBOLD;
const scene = @import("../../scene.zig");
const Allocator = std.mem.Allocator;
const String = ui.String;
const header_height = 40;
const row_height = 44;
const hover_color = 0xf5f5ff;
const dimensions = ui.Size.init(px(1280), px(800));
pub const sizes = [_]usize{ 30, 300, 3000 };
pub const Scenario = enum { refresh, hover, scroll };

const Row = struct {
    number: String = .{},
    customer: String = .{},
    initials: String = .{},
    status: String = .{},
    amount: String = .{},
    progress: f32 = 0,
    avatar: u32 = 0,
    fn init(a: Allocator, i: usize) !Row {
        const names = [_][]const u8{ "Ada Lovelace", "Grace Hopper", "Alan Turing", "Edsger Dijkstra" };
        const statuses = [_][]const u8{ "Paid", "Pending", "Refunded", "Shipped" };
        const avatars = [_]u32{ 0x6366f1, 0xf59e0b, 0x10b981, 0xef4444 };
        const name = names[i % names.len];
        var initials: [2]u8 = undefined;
        var words = std.mem.tokenizeScalar(u8, name, ' ');
        for (&initials) |*ch| ch.* = words.next().?[0];
        var row = Row{ .progress = @as(f32, @floatFromInt(i * 13 % 100)) / 100, .avatar = avatars[i % 4] };
        errdefer row.deinit();
        row.number = try ui.format(a, "#{d}", .{10_000 + i});
        row.customer = try .init(a, name);
        row.initials = try .init(a, &initials);
        row.status = try .init(a, statuses[i % 4]);
        row.amount = try ui.format(a, "${d}.{d:0>2}", .{ 20 + i * 7 % 900, i % 100 });
        return row;
    }
    fn deinit(self: *Row) void {
        inline for (.{ "number", "customer", "initials", "status", "amount" }) |field| @field(self, field).deinit();
    }
};

fn columns(w: *Window, height: f32) !Div {
    return (try div(w, @src())).flex().flexRow().itemsCenter().flexNone().wFull().h(px(height)).px(px(16)).borderB1().overflowHidden();
}
const Click = struct {
    index: usize,
    pub fn call(self: *const Click, table: *Table, _: *const ui.input.ClickEvent, _: *Window, ctx: *Context(Table)) void {
        table.clicked = self.index;
        ctx.notify();
    }
};
fn renderRow(w: *Window, i: usize, row: *const Row, ctx: *Context(Table)) !Div {
    var el = (try columns(w, row_height)).id(i).onClick(ctx.listener(Click{ .index = i }))
        .borderColor(rgb(0xeeeeee)).bg(rgb(0xffffff)).hover(ui.background(hover_color));
    errdefer el.deinit();
    el = el.child((try div(w, @src())).w(px(120)).textColor(rgb(0x777777)).child(row.number.clone()));
    {
        var customer = (try div(w, @src())).flex().flexRow().itemsCenter().gap(px(10)).w(px(260));
        errdefer customer.deinit();
        customer = customer.child((try div(w, @src())).flex().flexNone().itemsCenter().justifyCenter().size(px(28))
            .roundedFull().bg(rgb(row.avatar)).textSize(px(11)).fontWeight(semibold).textColor(rgb(0xffffff)).child(row.initials.clone()));
        el = el.child(customer.child(row.customer.clone()));
    }
    {
        var status = (try div(w, @src())).w(px(140));
        errdefer status.deinit();
        status = status.child((try div(w, @src())).h(px(22)).px(px(10)).rounded(px(11)).bg(rgb(0xe0f2fe))
            .textSize(px(12)).fontWeight(semibold).textColor(rgb(0x0369a1)).child(row.status.clone()));
        el = el.child(status);
    }
    {
        var progress = (try div(w, @src())).w(px(200));
        errdefer progress.deinit();
        var track = (try div(w, @src())).w(px(160)).h(px(6)).rounded(px(3)).bg(rgb(0xe5e7eb));
        errdefer track.deinit();
        track = track.child((try div(w, @src())).hFull().w(px(160 * row.progress)).rounded(px(3)).bg(rgb(0x6366f1)));
        el = el.child(progress.child(track));
    }
    return el.child((try div(w, @src())).flex().flex1().justifyEnd().fontWeight(semibold).child(row.amount.clone()));
}

const Table = struct {
    a: Allocator,
    rows: []Row,
    renders: usize = 0,
    clicked: ?usize = null,
    sorted: bool = false,
    pub fn init(a: Allocator, count: usize) !Table {
        var table = Table{ .a = a, .rows = try a.alloc(Row, count) };
        @memset(table.rows, .{});
        errdefer table.deinit();
        for (table.rows, 0..) |*row, i| row.* = try Row.init(a, i);
        return table;
    }
    pub fn deinit(self: *Table) void {
        for (self.rows) |*row| row.deinit();
        self.a.free(self.rows);
    }
    fn sort(self: *Table, _: *const ui.input.ClickEvent, _: *Window, ctx: *Context(Table)) void {
        self.sorted = !self.sorted;
        ctx.notify();
    }
    pub fn render(self: *Table, w: *Window, ctx: *Context(Table)) !Div {
        self.renders += 1;
        var scroll = (try div(w, @src())).id("scroll").sizeFull().overflowYScroll().bg(rgb(0xf8fafc))
            .fontFamily("IBM Plex Sans").textSize(px(14)).textColor(rgb(0x111827));
        errdefer scroll.deinit();
        var body = (try div(w, @src())).flex().flexCol().wFull();
        errdefer body.deinit();
        body = body.child((try columns(w, header_height)).id("header").onClick(ctx.listener(sort)).bg(rgb(0xf1f5f9))
            .child("Order  Customer  Status  Progress  Amount"));
        for (self.rows, 0..) |*row, i| body = body.child(try renderRow(w, i, row, ctx));
        if (self.rows.len == 0) body = body.child("empty");
        return scroll.child(body);
    }
};

fn rowPosition(i: usize) ui.Point {
    return point(px(400), px(@floatFromInt(header_height + row_height * i + 22)));
}
const Frame = struct {
    scenario: Scenario,
    step: usize = 0,
    pub fn call(self: *Frame, _: *Table, w: *Window, ctx: *Context(Table)) !void {
        self.step += 1;
        switch (self.scenario) {
            .refresh => {
                w.refresh();
                ctx.notify();
            },
            .hover => try ui.move(w, rowPosition(2 + self.step % 2)),
            .scroll => {
                const dy: f32 = if (self.step / 4 % 2 == 0) -10 else 10;
                _ = try w.dispatchEvent(&.{ .scroll = .{ .position = point(px(400), px(400)), .delta = .{ .pixels = point(px(0), px(dy)) } } });
            },
        }
    }
};
fn fonts(cx: *App) !void {
    try cx.textSystem().addFonts(ui.font_files[0..2]);
}
fn moveToRow(w: *Window, _: *App) !void {
    try ui.move(w, rowPosition(5));
}
fn clickRow(w: *Window, _: *App) !void {
    const p = rowPosition(5);
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = p, .click_count = 1 } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = p, .click_count = 1 } });
}

/// Keep all atlas tile identities and compare fields, ignoring struct padding.
fn checkFrame(win: *ui.Win, hover: bool) !void {
    const a = win.cx.shared.allocator();
    const before = try ui.scene(win);
    const quads = try a.dupe(scene.Quad, before.quads.items);
    defer a.free(quads);
    const mono = try a.dupe(scene.MonochromeSprite, before.monochrome_sprites.items);
    defer a.free(mono);
    const subpixel = try a.dupe(scene.SubpixelSprite, before.subpixel_sprites.items);
    defer a.free(subpixel);
    try ui.redraw(win);
    const after = try ui.scene(win);
    inline for (.{ quads, mono, subpixel }, .{ after.quads.items, after.monochrome_sprites.items, after.subpixel_sprites.items }) |x, y| {
        if (x.len != y.len) return error.StaleDashboardFrame;
        for (x, y) |l, r| if (!std.meta.eql(l, r)) return error.StaleDashboardFrame;
    }
    if (hover) {
        for (after.quads.items) |q| if (q.background.eql(.from(rgb(hover_color)))) return;
        return error.MissingHoveredRow;
    }
}

/// Measure a frame sequence, then compare it with a complete repaint and
/// exercise the surviving row listener outside the measured interval.
pub fn measureTable(cx: *ui.Cx, count: usize, scenario: Scenario, install_fonts: bool) !void {
    if (install_fonts) try cx.update(fonts);
    var win = try ui.emptyWindow(cx);
    try win.simulateResize(dimensions);
    var view = try ui.mount(&win, Table, count);
    defer view.deinit();
    try ui.redraw(&win);
    const initial = try ui.scene(&win);
    var label: [80]u8 = undefined;
    ui.stats(initial, try std.fmt.bufPrint(&label, "dashboard-table/{s}-{d}", .{ @tagName(scenario), count }));
    const counts = initial.primitiveCounts();
    if (counts.monochrome_sprites + counts.subpixel_sprites <= 100) return error.MissingDashboardText;
    const app = cx.application.runtime.appContext();
    const renders_before = (try app.entities.tryRead(&view)).renders;
    var frame = Frame{ .scenario = scenario };
    try cx.benchRenderer(&view, &frame);
    std.mem.doNotOptimizeAway((try app.entities.tryRead(&view)).renders - renders_before);
    try checkFrame(&win, scenario == .hover);
    try win.update(moveToRow);
    try cx.runUntilIdle();
    try win.update(clickRow);
    if ((try app.entities.tryRead(&view)).clicked == null) return error.MissingRowClick;
    if (frame.step == 0 or frame.step != cx.bencher.iterations) return error.IncorrectFrameCount;
}

const Index = struct {
    index: usize,
    pub fn call(self: *const Index, _: ui.Bounds, _: *Window, _: *App) usize {
        return self.index;
    }
};
const Prepaint = struct {
    index: usize,
    pub fn call(self: *const Prepaint, bounds: []const ui.Bounds, _: *Window, _: *App) !void {
        if (bounds.len != 1) {
            std.debug.print("row {d} had {d} child bounds\n", .{ self.index, bounds.len });
            return error.IncorrectChildCount;
        }
    }
};
const Order = struct {
    index: usize,
    pub fn call(self: *const Order, _: *Window, _: *App) []const usize {
        std.mem.doNotOptimizeAway(self.index);
        return &.{0};
    }
};
const Hover = struct {
    index: usize,
    pub fn call(self: *const Hover, rows: *InteractiveRows, _: *const ui.input.MouseMoveEvent, _: *Window, _: *Context(InteractiveRows)) void {
        rows.hovered = self.index;
    }
};
const Paint = struct {
    painted: *usize,
    pub fn call(self: *const Paint, bounds: ui.Bounds, row: usize, w: *Window, _: *App) !void {
        if (self.painted.* != row) return error.IncorrectPaintOrder;
        self.painted.* = row + 1;
        try w.paintQuad(@import("../../window.zig").fill(bounds, rgb(0x446688)));
    }
};
const InteractiveRows = struct {
    count: usize,
    painted: usize = 0,
    hovered: ?usize = null,
    pub fn init(_: Allocator, count: usize) !InteractiveRows {
        return .{ .count = count };
    }
    pub fn render(self: *InteractiveRows, w: *Window, ctx: *Context(InteractiveRows)) !Div {
        self.painted = 0;
        var body = (try div(w, @src())).sizeFull().flex().flexCol().imageCache(@import("../../image_cache.zig").retainAll("rows"));
        errdefer body.deinit();
        for (0..self.count) |i| {
            var row = (try div(w, @src())).flexNone().wFull().h(px(20)).onMouseMove(ctx.listener(Hover{ .index = i }))
                .onChildrenPrepainted(Prepaint{ .index = i }).withDynamicPrepaintOrder(Order{ .index = i });
            errdefer row.deinit();
            const canvas = try @import("../../canvas.zig").canvas(Window, w.allocator, Index{ .index = i }, Paint{ .painted = &self.painted });
            body = body.child(row.child(canvas.sizeFull()));
        }
        return body;
    }
    fn step(_: *InteractiveRows, w: *Window, ctx: *Context(InteractiveRows)) void {
        w.refresh();
        ctx.notify();
    }
    fn move(w: *Window, _: *App) !void {
        try ui.move(w, point(px(10), px(50)));
    }
};

/// Paint every canvas in order and verify hover dispatch after the last frame.
pub fn interactiveRows(cx: *ui.Cx, count: usize) !void {
    var win = try ui.emptyWindow(cx);
    try win.simulateResize(dimensions);
    var rows = try ui.mount(&win, InteractiveRows, count);
    defer rows.deinit();
    try cx.benchRenderer(&rows, InteractiveRows.step);
    const app = cx.application.runtime.appContext();
    if ((try app.entities.tryRead(&rows)).painted != count) return error.MissingPaint;
    try win.update(InteractiveRows.move);
    if ((try app.entities.tryRead(&rows)).hovered != 2) return error.IncorrectHover;
}

test "real benchmark dashboard deterministic rows and empty table" {
    const t = std.testing;
    var empty = try Table.init(t.allocator, 0);
    defer empty.deinit();
    var data = try Table.init(t.allocator, 301);
    defer data.deinit();
    try t.expectEqualStrings("#10300", data.rows[300].number.asStr());
    try t.expectEqualStrings("ED", data.rows[3].initials.asStr());
    try t.expectEqualStrings("$27.01", data.rows[1].amount.asStr());
    try t.expectEqualStrings("$320.00", data.rows[300].amount.asStr());
}

test "real benchmark dashboard generated values repeat at independent periods" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(0xeafe_0083);
    const random = prng.random();
    for (0..256) |_| {
        const index = random.uintLessThan(usize, sizes[sizes.len - 1]);
        var row = try Row.init(t.allocator, index);
        defer row.deinit();
        var later = try Row.init(t.allocator, index + 900);
        defer later.deinit();
        try t.expectEqualStrings(row.amount.asStr(), later.amount.asStr());
        try t.expectEqualStrings(row.status.asStr(), later.status.asStr());
        try t.expectEqualStrings(row.initials.asStr(), later.initials.asStr());
        try t.expectEqual(row.avatar, later.avatar);
        try t.expectEqual(row.progress, later.progress);
        try t.expect(row.progress >= 0 and row.progress < 1);
        try t.expectEqual(10000 + index, try std.fmt.parseInt(usize, row.number.asStr()[1..], 10));
    }
}

const DashboardTest = struct {
    const test_context = @import("../../test_context.zig");
    const Root = test_context.WindowView(Table);
    const State = struct { clicked: ?usize, sorted: bool, renders: usize };

    fn build(_: *Window, cx: *Context(Table)) !Table {
        return Table.init(cx.app.allocator, 30);
    }
    fn open(cx: *const test_context.TestAppContext) !Root {
        var root = try cx.addWindowView(build);
        errdefer root.deinit();
        // A header and three full rows. Scrolling one row clips the first.
        try root.cx.simulateResize(.init(px(1280), px(172)));
        try root.cx.simulateScaleFactorChange(1);
        return root;
    }
    fn snapshot(table: *const Table, _: *const App) State {
        return .{ .clicked = table.clicked, .sorted = table.sorted, .renders = table.renders };
    }
    fn state(root: *const Root) !State {
        return root.view.readWith(&root.cx, snapshot);
    }

    // The test platform needs no GPU. Inspect the actual submitted row quads
    // in device pixels and the independent logical hit test used by input.
    const Expected = struct {
        rows: usize,
        header: bool = false,
        hovered_y: ?f32 = null,
        height: f32 = 172,
        scale: f32 = 1,

        pub fn call(self: *const @This(), w: *Window, _: *App) !void {
            const t = std.testing;
            const viewport = ui.Size.init(px(1280), px(self.height));
            try t.expectEqual(viewport, w.viewportSize());
            try t.expectEqual(self.scale, w.scaleFactor());
            var visible: usize = 0;
            var headers: usize = 0;
            var highlighted: ?scene.Quad = null;
            for (w.scene().quads.items) |q| {
                if (q.background.eql(.from(rgb(0xf1f5f9)))) headers += 1;
                if (q.background.eql(.from(rgb(hover_color)))) {
                    try t.expect(highlighted == null);
                    highlighted = q;
                    visible += 1;
                } else if (q.background.eql(.from(rgb(0xffffff)))) visible += 1;
            }
            try t.expectEqual(self.rows, visible);
            try t.expectEqual(@as(usize, @intFromBool(self.header)), headers);
            var hit: ?ui.Bounds = null;
            for (w.pointer.recordedHitboxes()) |box| {
                if (box.bounds.size.height.value != row_height or !box.isHovered(&w.pointer)) continue;
                try t.expect(hit == null);
                hit = box.bounds;
            }
            if (self.hovered_y) |y| {
                const row = ui.Bounds.init(.init(px(0), px(y)), .init(px(1280), px(44)));
                try t.expectEqual(row, hit orelse return error.MissingRowHitbox);
                const q = highlighted orelse return error.MissingRowHighlight;
                try t.expectEqual(row.scale(self.scale), q.bounds);
                const clipped = row.intersect(.init(.{}, viewport));
                try t.expectEqual(clipped.scale(self.scale), q.bounds.intersect(q.content_mask.bounds));
            } else {
                try t.expect(highlighted == null);
                try t.expect(hit == null);
            }
        }
    };

    fn check(win: *const test_context.VisualTestContext, expected: Expected) !void {
        try win.runUntilParkedWithFrame();
        try win.update(&expected);
    }
};

test "real benchmark dashboard retargets a stationary pointer on scroll without transferring the press" {
    const t = std.testing;
    const D = DashboardTest;
    var cx = try D.test_context.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    var root = try D.open(&cx);
    defer root.deinit();
    const win = &root.cx;
    try D.check(win, .{ .rows = 3, .header = true });
    try win.simulateMouseMove(rowPosition(0), null, .{});
    try D.check(win, .{ .rows = 3, .header = true, .hovered_y = 40 });
    try win.simulateClick(rowPosition(0), .{});
    try t.expectEqual(@as(?usize, 0), (try D.state(&root)).clicked);

    const pos = rowPosition(1);
    try win.simulateMouseMove(pos, null, .{});
    try win.simulateMouseDown(pos, .left, .{});
    try D.check(win, .{ .rows = 3, .header = true, .hovered_y = 84 });
    const before = (try D.state(&root)).renders;
    try win.simulateScroll(pos, .init(px(0), px(-44)));
    try D.check(win, .{ .rows = 4, .hovered_y = 84 });
    try t.expect((try D.state(&root)).renders > before);
    // Row 1 received the down, row 2 is now under the cursor. Neither
    // may receive a click until the next complete down/up pair.
    try win.simulateMouseUp(pos, .left, .{});
    try t.expectEqual(@as(?usize, 0), (try D.state(&root)).clicked);
    try win.simulateClick(pos, .{});
    try t.expectEqual(@as(?usize, 2), (try D.state(&root)).clicked);

    try win.simulateScroll(pos, .init(px(0), px(44)));
    const header = point(px(400), px(20));
    try win.simulateMouseMove(header, null, .{});
    try D.check(win, .{ .rows = 3, .header = true });
    try t.expect(!(try D.state(&root)).sorted);
    for ([_]bool{ true, false }) |sorted| {
        try win.simulateClick(header, .{});
        try D.check(win, .{ .rows = 3, .header = true });
        const after = try D.state(&root);
        try t.expectEqual(sorted, after.sorted);
        try t.expectEqual(@as(?usize, 2), after.clicked);
    }
}

test "real benchmark dashboard clamps scrolling and clips both ends after resize at double scale" {
    const t = std.testing;
    const D = DashboardTest;
    var cx = try D.test_context.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    var root = try D.open(&cx);
    defer root.deinit();
    const win = &root.cx;
    const pos = rowPosition(2);
    try win.simulateMouseMove(pos, null, .{});
    try win.simulateScroll(pos, .init(px(0), px(-10000)));
    try D.check(win, .{ .rows = 4, .hovered_y = 128 });
    try win.simulateClick(pos, .{});
    try D.check(win, .{ .rows = 4, .hovered_y = 128 });
    const bottom = try D.state(&root);
    try t.expectEqual(@as(?usize, 29), bottom.clicked);
    try win.simulateScroll(pos, .init(px(0), px(-44)));
    try D.check(win, .{ .rows = 4, .hovered_y = 128 });
    try t.expectEqual(bottom.renders, (try D.state(&root)).renders);

    // Growing the viewport must reclamp the offset by exactly one row.
    try win.simulateResize(.init(px(1280), px(216)));
    try win.simulateScaleFactorChange(2);
    try D.check(win, .{ .height = 216, .scale = 2, .rows = 5, .hovered_y = 128 });
    try win.simulateClick(pos, .{});
    try t.expectEqual(@as(?usize, 28), (try D.state(&root)).clicked);

    const tail = point(px(400), px(204));
    const outside = point(px(400), px(230));
    try win.simulateMouseMove(tail, null, .{});
    try win.simulateScroll(tail, .init(px(0), px(22)));
    try D.check(win, .{ .height = 216, .scale = 2, .rows = 6, .hovered_y = 194 });
    // The last row extends to 238, but only its first 22 pixels are visible.
    try win.simulateMouseMove(outside, null, .{});
    try win.simulateClick(outside, .{});
    try D.check(win, .{ .height = 216, .scale = 2, .rows = 6 });
    try t.expectEqual(@as(?usize, 28), (try D.state(&root)).clicked);
    try win.simulateMouseMove(tail, null, .{});
    try win.simulateClick(tail, .{});
    try t.expectEqual(@as(?usize, 29), (try D.state(&root)).clicked);
    const head = point(px(400), px(10));
    try win.simulateMouseMove(head, null, .{});
    try win.simulateClick(head, .{});
    try D.check(win, .{ .height = 216, .scale = 2, .rows = 6, .hovered_y = -26 });
    try t.expectEqual(@as(?usize, 24), (try D.state(&root)).clicked);
    try win.update(ui.refresh);
    try D.check(win, .{ .height = 216, .scale = 2, .rows = 6, .hovered_y = -26 });
}

test "real benchmark dashboard input trace agrees with independent clipping and selection after every frame" {
    const D = DashboardTest;
    const t = std.testing;
    var cx = try D.test_context.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    var root = try D.open(&cx);
    defer root.deinit();
    const win = &root.cx;
    const seed = 0x5b4e_94f3;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    // The oracle uses only the table's logical dimensions and delivered
    // inputs. It never reads the scroll handle, layout tree or hit test.
    const model = struct {
        fn position(y: i32) ui.Point {
            return point(px(400), px(@as(f32, @floatFromInt(y)) + 0.5));
        }
    };
    var y: i32 = 60;
    var height: i32 = 172;
    var scale: f32 = 1;
    var top: i32 = 0;
    var sorted = false;
    var clicked: ?usize = null;
    try win.simulateMouseMove(model.position(y), null, .{});
    for (0..96) |step| {
        const op = rng.int(u3);
        errdefer std.debug.print("dashboard seed {d} step {d} op {d} y {d} offset {d} height {d} scale {d}\n", .{ seed, step, op, y, top, height, scale });
        switch (op) {
            0, 1 => {
                y = rng.intRangeLessThan(i32, 0, height + 20);
                try win.simulateMouseMove(model.position(y), null, .{});
            },
            2, 3 => {
                const delta = if (op == 2) rng.intRangeAtMost(i32, -56, 56) * 2 else if (rng.boolean()) @as(i32, 2000) else @as(i32, -2000);
                try win.simulateScroll(model.position(y), .init(px(0), px(@floatFromInt(delta))));
                if (y < height) top -= delta;
            },
            4 => {
                height = rng.intRangeAtMost(i32, 60, 142) * 2;
                try win.simulateResize(.init(px(1280), px(@floatFromInt(height))));
            },
            5 => {
                scale = ([_]f32{ 1, 1.5, 2 })[rng.uintLessThan(usize, 3)];
                try win.simulateScaleFactorChange(scale);
            },
            6 => {
                try win.simulateClick(model.position(y), .{});
                if (y < height) {
                    if (y + top < 40) {
                        sorted = !sorted;
                    } else if (@mod(y + top - 40, 44) != 43) {
                        clicked = @intCast(@divFloor(y + top - 40, 44));
                    }
                }
            },
            7 => try win.update(ui.refresh),
        }
        top = std.math.clamp(top, 0, 40 + 30 * 44 - height);
        var expected = D.Expected{ .rows = 0, .header = top < 40, .height = @floatFromInt(height), .scale = scale };
        for (0..30) |i| {
            const start = 40 + 44 * @as(i32, @intCast(i)) - top;
            if (start < height and start + 44 > 0) expected.rows += 1;
            // Rows paint their opaque bottom border. GPUI applies the
            // overflow mask inside that border before inserting the hitbox.
            if (y < height and start <= y and y < start + 43) expected.hovered_y = @floatFromInt(start);
        }
        try D.check(win, expected);
        const current = try D.state(&root);
        try t.expectEqual(clicked, current.clicked);
        try t.expectEqual(sorted, current.sorted);
    }
}
