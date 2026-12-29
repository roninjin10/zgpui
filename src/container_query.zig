//! Zig rewrite under Apache-2.0 of crates/gpui/src/elements/container_query.rs
//! from zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! The container participates in layout as a leaf. Its callback runs once
//! during prepaint and returns any value accepted by Elements(W).intoAnyElement.
//! Rendered children get their own layout root at the container's absolute origin.
const std = @import("std");
const e = @import("element.zig");
const common = @import("element/common.zig");
const App = @import("app.zig").App;
const g = @import("geometry.zig");
const s = @import("style.zig");
const Callback = @import("div/callback.zig").Callback;
const Allocator = std.mem.Allocator;
const Size = g.Size(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const GlobalId = ?*const e.GlobalElementId;

/// Render accepts (size, window, app). Pass a pointer to borrow a callable
/// or a value to transfer ownership, including on construction failure.
pub fn containerQuery(comptime W: type, allocator: Allocator, render: anytype) !ContainerQuery(W) {
    return .init(allocator, render);
}

/// A styled leaf filling its parent by default. Child layout cannot resize it.
pub fn ContainerQuery(comptime W: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    const Render = Callback(struct { Size, *W, *App }, UI.AnyElement);
    return struct {
        const Self = @This();
        pub const RequestLayoutState = void;
        pub const PrepaintState = ?UI.AnyElement;

        render_once: ?Render,
        refinement: s.StyleRefinement = .{},

        pub fn init(allocator: Allocator, render: anytype) !Self {
            const Adapter = struct {
                fn run(f: anytype, args: anytype) anyerror!UI.AnyElement {
                    const value = try common.unwrap(@import("entity.zig").invoke(f, args));
                    return UI.intoAnyElement(value);
                }
            };
            const callback = try Render.initMapped(allocator, render, Adapter.run);
            return (Self{ .render_once = callback }).sizeFull();
        }

        pub fn deinit(self: *Self) void {
            if (self.render_once) |*render| render.deinit();
            self.* = undefined;
        }

        pub fn id(_: *const Self) ?e.ElementId {
            return null;
        }
        pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
            return null;
        }

        /// Use styled.zig's styled(value) for the full set of style setters.
        pub fn style(self: *Self) *s.StyleRefinement {
            return &self.refinement;
        }
        const StyleMethods = @import("styled.zig").Methods(Self);
        pub const w = StyleMethods.w;
        pub const h = StyleMethods.h;
        pub const size = StyleMethods.size;
        pub const wFull = StyleMethods.wFull;
        pub const hFull = StyleMethods.hFull;
        pub const sizeFull = StyleMethods.sizeFull;
        pub const absolute = StyleMethods.absolute;
        pub const left = StyleMethods.left;
        pub const top = StyleMethods.top;

        pub fn requestLayout(self: *Self, _: GlobalId, _: Inspector, window: *W, cx: *App) !UI.LayoutRequest(void) {
            return .{
                .layout_id = try common.unwrap(window.requestLayout(self.refinement.resolve(), &.{}, cx)),
                .state = {},
            };
        }

        pub fn prepaint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, _: *void, window: *W, cx: *App) anyerror!PrepaintState {
            // Take before invoking user code. A nested render can allocate
            // more elements, change the layout tree or revisit this query.
            var render = self.render_once orelse return null;
            self.render_once = null;
            var child = blk: {
                defer render.deinit();
                break :blk try render.call(.{ bounds.size, window, cx });
            };
            errdefer child.deinit();
            const space: UI.Space = .init(.{ .definite = bounds.size.width }, .{ .definite = bounds.size.height });
            var focus = try child.prepaintAsRoot(bounds.origin, space, window, cx);
            if (focus) |*handle| handle.deinit();
            return child;
        }

        pub fn paint(_: *Self, _: GlobalId, _: Inspector, _: Bounds, _: *void, prepared: *PrepaintState, window: *W, cx: *App) anyerror!void {
            if (prepared.*) |*child| try child.paint(window, cx);
        }
    };
}

const t = std.testing;
const Fixture = @import("element_primitives/testing.zig").Fixture;
const Window = @import("window.zig").Window;
const div = @import("div.zig");
const px = g.px;

test "container query sizes nested fresh layout roots and preserves absolute offsets" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(360), px(240)), 1);
    defer fixture.deinit();
    const Renderer = struct {
        outer: ?Size = null,
        inner: ?Size = null,
        pub fn call(self: *@This(), extent: Size, _: *Window, cx: *App) !ContainerQuery(Window) {
            self.outer = extent;
            const Inner = struct {
                result: *?Size,
                pub fn call(ctx: *@This(), actual: Size, _: *Window, app: *App) !div.Div(Window) {
                    ctx.result.* = actual;
                    // Deliberately overflows. The enclosing query's size is final.
                    return (try div.div(Window, app.allocator)).w(px(400)).hFull().bg(@import("color.zig").red());
                }
            };
            return (try containerQuery(Window, cx.allocator, Inner{ .result = &self.inner })).w(g.relative(0.5));
        }
    };
    var renderer: Renderer = .{};
    const query = (try containerQuery(Window, t.allocator, &renderer)).absolute().left(px(31)).top(px(7)).w(px(200)).h(px(80));
    const scene = try fixture.window.draw((try div.div(Window, t.allocator)).sizeFull().child(query));
    try t.expectEqual(g.size(px(200), px(80)), renderer.outer.?);
    try t.expectEqual(g.size(px(100), px(80)), renderer.inner.?);
    try t.expectEqual(1, scene.quads.items.len);
    try t.expectEqual(Bounds.init(.init(px(31), px(7)), .init(px(400), px(80))).scale(1), scene.quads.items[0].bounds);
}

test "container query takes its callback before reentry, drops failures and supports IntoElement" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(180), px(70)), 1);
    defer fixture.deinit();
    const Renderer = struct {
        owner: *ContainerQuery(Window),
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn call(self: *@This(), extent: Size, window: *Window, cx: *App) anyerror!Window.E.Empty {
            var state: void = {};
            try t.expect(try self.owner.prepaint(null, null, .init(.{}, extent), &state, window, cx) == null);
            return error.RenderFailed;
        }
    };
    var query: ContainerQuery(Window) = undefined;
    var drops: usize = 0;
    query = try containerQuery(Window, t.allocator, Renderer{ .owner = &query, .drops = &drops });
    defer query.deinit();
    var state: void = {};
    try t.expectError(error.RenderFailed, query.prepaint(null, null, .{}, &state, fixture.window, &fixture.app));
    try t.expectEqual(1, drops);
    var none = try query.prepaint(null, null, .{}, &state, fixture.window, &fixture.app);
    try query.paint(null, null, .{}, &state, &none, fixture.window, &fixture.app);
    var unused = try containerQuery(Window, t.allocator, Renderer{ .owner = &query, .drops = &drops });
    unused.deinit();
    try t.expectEqual(2, drops);
    const Choice = struct {
        narrow: bool,
        pub fn intoElement(self: @This()) !div.Div(Window) {
            return (try div.div(Window, t.allocator)).size(px(if (self.narrow) 32 else 64)).bg(@import("color.zig").red());
        }
        fn render(extent: Size, _: *Window, _: *App) !@This() {
            try t.expectEqual(g.size(px(180), px(70)), extent);
            return .{ .narrow = extent.width.value < 240 };
        }
    };
    const scene = try fixture.window.draw(try containerQuery(Window, t.allocator, Choice.render));
    try t.expectEqual(32, scene.quads.items[0].bounds.size.width.value);
}

test "container query may measure text reentrantly and build a fresh child after resize" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(400), px(90)), 1);
    defer fixture.deinit();
    const Measure = struct {
        measured: ?g.Pixels = null,
        pub fn call(self: *@This(), extent: Size, window: *Window, cx: *App) !div.Div(Window) {
            // Measure a label to decide whether to allocate space for an icon.
            var label = @import("text.zig").Text.newInaccessible("Menu label");
            defer label.deinit();
            var request = try label.requestLayout(null, null, window, cx);
            defer request.state.deinit();
            try window.computeLayout(request.layout_id, Window.AvailableSpace.maxSize(), cx);
            const bounds = try window.layoutBounds(request.layout_id);
            try label.prepaint(null, null, bounds, &request.state, window, cx);
            try t.expect(request.state.isPlaced());
            if (self.measured) |width| try t.expectEqual(width, bounds.size.width);
            self.measured = bounds.size.width;
            const room = bounds.size.width.value < extent.width.value;
            return (try div.div(Window, cx.allocator)).size(px(if (room) 32 else 8)).bg(@import("color.zig").blue());
        }
    };
    var measure: Measure = .{};
    for ([_]f32{ 400, 20, 400 }, [_]f32{ 32, 8, 32 }) |width, expected| {
        try fixture.window.resize(g.size(px(width), px(90)), 1);
        const rendered = try fixture.window.draw(try containerQuery(Window, t.allocator, &measure));
        try t.expectEqual(expected, rendered.quads.items[0].bounds.size.width.value);
    }
}

test "container query owns callback construction failure and cleans up a failed child prepaint" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(120), px(80)), 1);
    defer fixture.deinit();
    const Child = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: Bounds, _: *Window, _: *App) !void {
            return error.ChildFailed;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn paint(_: Bounds, _: void, _: *Window, _: *App) void {
            unreachable;
        }
    };
    const Renderer = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn call(self: *@This(), _: Size, _: *Window, cx: *App) !@import("canvas.zig").Canvas(Window, void) {
            return @import("canvas.zig").canvas(Window, cx.allocator, Child{ .drops = self.drops }, Child.paint);
        }
    };
    var drops: usize = 0;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, containerQuery(Window, failing.allocator(), Renderer{ .drops = &drops }));
    try t.expectEqual(1, drops);
    const query = try containerQuery(Window, t.allocator, Renderer{ .drops = &drops });
    try t.expectError(error.ChildFailed, fixture.window.draw(query));
    try t.expectEqual(3, drops);
    try t.expect(fixture.window.state.balanced());
    _ = try fixture.window.draw(Window.E.Empty{});
}
