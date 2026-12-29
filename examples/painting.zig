//! GPUI examples/painting.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const bench = @import("paths_bench.zig");
const A = std.mem.Allocator;
const Point = media.Point;
const point = media.point;
const Builder = gpui.PathBuilder;
const stop = gpui.linearColorStop;
const Line = std.ArrayList(Point);
const shape_count = 16;

const PaintingViewer = struct {
    const Self = @This();
    const Cx = gpui.Context(Self);
    const Shape = struct { path: gpui.Path, color: gpui.Background };
    a: A,
    defaults: std.ArrayList(Shape) = .empty,
    lines: std.ArrayList(Line) = .empty,
    start: Point = .{},
    painting: bool = false,
    dashed: bool = false,
    pub fn deinit(self: *Self) void {
        for (self.defaults.items) |*entry| entry.path.deinit();
        self.defaults.deinit(self.a);
        self.clear();
        self.lines.deinit(self.a);
    }
    fn clear(self: *Self) void {
        for (self.lines.items) |*line| line.deinit(self.a);
        self.lines.clearRetainingCapacity();
        self.painting = false;
    }
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(Self) {
        var v = Self{ .a = cx.allocator };
        errdefer v.deinit();
        try v.setup();
        return cx.create(v);
    }
    fn append(self: *Self, b: *Builder, color: anytype) !void {
        try self.defaults.ensureUnusedCapacity(self.a, 1);
        self.defaults.appendAssumeCapacity(.{ .path = try b.build(), .color = .from(color) });
    }

    /// Build the gear and letter contours locally using even-odd fill.
    fn gear(self: *Self) !void {
        var b = Builder.fill(self.a);
        defer b.deinit();
        for (0..128) |i| {
            const angle = @as(f32, @floatFromInt(i)) * (2 * std.math.pi / 128.0);
            const r: f32 = if (i % 4 == 0 or i % 4 == 3) 63 else 70;
            const p = point(70 + r * @cos(angle), 70 + r * @sin(angle));
            if (i == 0) try b.moveTo(p) else try b.lineTo(p);
        }
        try b.close();
        try b.appendSvg("M 124 70 A 54 54 0 0 0 16 70 A 54 54 0 0 0 124 70 Z " ++ "M 31 39 H 82 C 107 39 110 66 92 72 Q 99 74 101 84 Q 102 91 109 91 V 102 H 88 Q 81 102 81 91 Q 81 79 70 79 H 60 V 90 H 69 V 102 H 31 V 90 H 41 V 51 H 31 Z " ++ "M 60 51 V 66 H 77 C 86 66 86 51 77 51 Z");
        b.translate(point(10, 200));
        b.scale(0.9);
        try self.append(&b, gpui.black());
    }
    fn setup(self: *Self) !void {
        try self.defaults.ensureTotalCapacity(self.a, shape_count);
        for ([_]u32{ 0xff0000, 0x0000ff, 0x00ff00, 0 }, 0..) |color, i| {
            const x = 50 + 100 * @as(f32, @floatFromInt(i));
            var b = Builder.fill(self.a);
            defer b.deinit();
            try b.addPolygon(&.{ point(x, 50), point(x + 80, 50), point(x + 80, 130), point(x, 130) }, true);
            try self.append(&b, rgb(color).alpha(0.5));
        }
        for ([_]f32{ 530, 570 }) |x| {
            var b = Builder.fill(self.a);
            defer b.deinit();
            try b.moveTo(point(x + 30, 85));
            try b.arcTo(point(30, 30), px(0), false, false, point(x - 30, 85));
            try b.arcTo(point(30, 30), px(0), false, false, point(x + 30, 85));
            try b.close();
            try self.append(&b, gpui.red().opacity(0.5));
        }
        try self.gear();
        {
            var b = Builder.fill(self.a);
            defer b.deinit();
            try b.addPolygon(&.{ point(150, 300), point(200, 225), point(200, 275), point(250, 200) }, false);
            try self.append(&b, rgb(0x1d4ed8));
        }
        self.defaults.appendAssumeCapacity(.{ .path = try bench.star(self.a, 100), .color = bench.gold });
        {
            var b = Builder.fill(self.a);
            defer b.deinit();
            try b.moveTo(point(450, 280));
            try b.curveTo(point(530, 230), point(450, 230));
            try b.lineTo(point(570, 230));
            try b.curveTo(point(650, 280), point(650, 230));
            try b.close();
            try self.append(&b, gpui.linearGradient(180, stop(gpui.blue(), 0.4), stop(gpui.red(), 1)));
        }
        const slices = [_]Point{ point(871, 255), point(747, 163), point(679, 263), point(754, 349), point(854, 310) };
        for ([_]u32{ 0x1374e9, 0xe13527, 0x0751ce, 0x209742, 0xfbc10a }, 0..) |color, i| {
            var b = Builder.fill(self.a);
            defer b.deinit();
            try b.moveTo(slices[i]);
            try b.arcTo(point(96, 96), px(0), false, false, slices[(i + 1) % 5]);
            try b.lineTo(point(775, 255));
            try b.close();
            try self.append(&b, rgb(color));
        }
        var wave = Builder.stroke(self.a, px(1)).withStyle(.{ .stroke = .{ .line_width = 1, .line_join = .bevel } });
        defer wave.deinit();
        try wave.moveTo(point(40, 420));
        for (1..50) |i| {
            const x = 10 * @as(f32, @floatFromInt(i));
            try wave.lineTo(point(40 + x, 420 + @sin(x) * 40));
        }
        try self.append(&wave, gpui.green());
    }
    fn random(state: *u32) f32 {
        state.* ^= state.* << 13;
        state.* ^= state.* >> 17;
        state.* ^= state.* << 5;
        return @as(f32, @floatFromInt(state.*)) / @as(f32, @floatFromInt(std.math.maxInt(u32)));
    }
    fn push(self: *Self, points: []const Point) !void {
        try self.lines.ensureUnusedCapacity(self.a, 1);
        self.lines.appendAssumeCapacity(.fromOwnedSlice(try self.a.dupe(Point, points)));
    }
    fn scribble(self: *Self) !void {
        self.clear();
        var seed: u32 = 0x9e3779b9;
        for (0..30) |_| {
            var line: [121]Point = undefined;
            var x = 40 + random(&seed) * 860;
            var y = 80 + random(&seed) * 440;
            var angle = random(&seed) * 2 * std.math.pi;
            line[0] = point(x, y);
            for (line[1..]) |*p| {
                angle += (random(&seed) - 0.5) * 1.2;
                x += @cos(angle) * 12;
                y += @sin(angle) * 12;
                if (x < 40 or x > 900) {
                    angle = std.math.pi - angle;
                    x = std.math.clamp(x, 40, 900);
                }
                if (y < 80 or y > 520) {
                    angle = -angle;
                    y = std.math.clamp(y, 80, 520);
                }
                p.* = point(x, y);
            }
            try self.push(&line);
        }
    }
    fn grid(self: *Self) !void {
        self.clear();
        for (0..55) |i| {
            const y = 80 + 8 * @as(f32, @floatFromInt(i));
            try self.push(&.{ point(40, y), point(900, y) });
        }
        for (0..108) |i| {
            const x = 40 + 8 * @as(f32, @floatFromInt(i));
            try self.push(&.{ point(x, 80), point(x, 520) });
        }
    }
    const Control = enum { dash, scribble, grid, clear };
    fn control(self: *Self, cx: *Cx, comptime action: Control) !Div {
        const Handler = struct {
            fn click(view: *Self, _: *const gpui.ClickEvent, _: *Window, ctx: *Cx) !void {
                switch (action) {
                    .dash => view.dashed = !view.dashed,
                    .clear => view.clear(),
                    .grid => try view.grid(),
                    .scribble => try view.scribble(),
                }
                ctx.notify();
            }
        };
        const name: []const u8 = switch (action) {
            .dash => if (self.dashed) "Solid" else "Dashed",
            .scribble => "Scribble",
            .grid => "Grid",
            .clear => "Clear",
        };
        return (try div(Window, self.a)).id(name).child(name).bg(gpui.black()).textColor(gpui.white())
            .active(gpui.styled(gpui.StyleRefinement{}).opacity(0.8).finish())
            .flex().px3().py1().onClick(media.listen(cx, Handler.click));
    }
    fn down(self: *Self, e: *const gpui.MouseDownEvent, _: *Window, cx: *Cx) !void {
        try self.push(&.{e.position});
        self.start = e.position;
        self.painting = true;
        cx.notify();
    }
    fn move(self: *Self, e: *const gpui.MouseMoveEvent, _: *Window, cx: *Cx) !void {
        if (!self.painting) return;
        var p = e.position;
        if (e.modifiers.shift) {
            if (@abs(p.x.value - self.start.x.value) > @abs(p.y.value - self.start.y.value)) p.y = self.start.y else p.x = self.start.x;
        }
        try self.lines.items[self.lines.items.len - 1].append(self.a, p);
        cx.notify();
    }
    fn up(self: *Self, _: *const gpui.MouseUpEvent, _: *Window, _: *Cx) !void {
        self.painting = false;
    }
    const Painter = struct {
        shapes: []const Shape,
        lines: []const Line,
        dashed: bool,
        pub fn call(self: *@This(), _: media.Bounds, _: void, w: *Window, cx: *gpui.App) !void {
            for ([_]f32{ 70, 170, 270, 370, 450 }, 0..) |x, i| {
                const side: f32 = if (i == 4) 80 else 40;
                try w.paintQuad(gpui.fill(.init(point(x, if (i == 4) 50 else 70), gpui.size(px(side), px(side))), gpui.black()));
            }
            for (self.shapes) |item| try w.paintPath(item.path, item.color);
            for (self.lines) |line| {
                if (line.items.len < 2) continue;
                var b = Builder.stroke(cx.allocator, px(1));
                defer b.deinit();
                if (self.dashed) try b.dashArray(&.{ px(4), px(2) });
                try b.moveTo(line.items[0]);
                for (line.items[1..]) |p| try b.lineTo(p);
                var path = try b.build();
                defer path.deinit();
                try w.paintPath(path, gpui.black());
            }
        }
    };
    pub fn render(self: *Self, _: *Window, cx: *Cx) !Div {
        const a = self.a;
        var root = (try div(Window, a)).bg(gpui.white()).sizeFull().p4().flex().flexCol();
        errdefer root.deinit();
        {
            var head = (try div(Window, a)).flex().gap2().justifyBetween().itemsCenter()
                .child("Mouse down any point and drag to draw lines (Hold on shift key to draw straight lines)");
            errdefer head.deinit();
            var buttons = (try div(Window, a)).flex().gapX2();
            errdefer buttons.deinit();
            inline for (comptime std.meta.tags(Control)) |action| buttons = buttons.child(try self.control(cx, action));
            root = root.child(head.child(buttons));
        }
        var body = (try div(Window, a)).sizeFull().onMouseDown(.left, media.listen(cx, down)).onMouseMove(media.listen(cx, move))
            .onMouseUp(.left, media.listen(cx, up)).onMouseUpOut(.left, media.listen(cx, up));
        errdefer body.deinit();
        return root.child(body.child((try gpui.canvas(Window, a, media.prepare, Painter{ .shapes = self.defaults.items, .lines = self.lines.items, .dashed = self.dashed })).sizeFull()));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(if (headless) media.centered(cx, 1100, 700) else .{ .focus = true }, PaintingViewer.create);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    if (w.scene().paths.items.len != shape_count) return error.MissingDefaultShapes;
    w.pointer.setHovered(true);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = point(130, 490) } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = point(130, 490) } });
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = point(186, 492), .pressed_button = .left, .modifiers = .{ .shift = true } } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = point(186, 492) } });
    try host.draw(true);
    const view = try h.read(cx);
    if (view.lines.items.len != 1 or view.lines.items[0].items.len != 2 or view.painting or view.lines.items[0].items[1].y.value != 490) return error.BadConstrainedStroke;
    if (w.scene().paths.items.len != shape_count + 1) return error.StrokeMissing;
    var stress = PaintingViewer{ .a = cx.allocator };
    defer stress.deinit();
    try stress.scribble();
    if (stress.lines.items.len != 30 or stress.lines.items[0].items.len != 121) return error.BadScribble;
    try stress.grid();
    if (stress.lines.items.len != 163) return error.BadGrid;
    stress.clear();
    if (stress.lines.items.len != 0) return error.BadClear;
}
