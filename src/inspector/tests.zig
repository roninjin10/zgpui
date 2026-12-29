//! Inspector tests for the Zig rewrite of crates/gpui/src/window.rs
//! and inspector.rs, Apache-2.0, upstream 8033604e6b36.
const std = @import("std");
const t = std.testing;
const api = @import("../inspector.zig");
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const Div = @import("../div.zig").Div(Window);
const g = @import("../geometry.zig");
const px = g.px;
const ts = @import("../text_system.zig");
const c = @import("../color.zig");
const style = @import("../style.zig");
const Id = api.InspectorElementId;

test "inspector window open, disambiguate anonymous siblings, edit one style and release all bookkeeping" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&cx, &system, .{ .viewport = .init(px(800), px(240)) });
    defer w.destroy();
    var controller: api.WindowInspector = .{};
    defer controller.deinit();
    try t.expectEqual(w.viewportSize(), controller.rootSize(w));
    var path = api.InspectorElementPath{ .global_id = try .init(t.allocator, &.{.from("inspector-root")}), .source_location = @src() };
    defer path.global_id.deinit();
    try t.expectError(error.InspectorClosed, controller.buildInspectorElementId(w, &path));
    for (0..2) |_| {
        try controller.toggleInspector(w, &cx);
        try t.expect(controller.isInspectorPicking(&cx));
        try t.expectEqual(px(320), controller.rootSize(w).width);
        var ids: [3]Id = undefined;
        var n: usize = 0;
        defer for (ids[0..n]) |*id| id.deinit();
        for (&ids, 0..) |*id, i| {
            id.* = try controller.buildInspectorElementId(w, &path);
            n += 1;
            try t.expectEqual(i, id.instance_id);
            try t.expect(api.pathEql(path, id.path));
        }
        try t.expect(!api.idEql(ids[0], ids[1]));
        const frame = &w.rendered_frame.inspector;
        try t.expectEqual(3, frame.next_instance_ids.get(path).?);
        for ([_]usize{ 2, 0, 1 }) |index| {
            const box = try w.pointer.insertHitbox(.init(.init(px(@floatFromInt(index * 10)), px(0)), .init(px(10), px(10))), .normal);
            try controller.insertInspectorHitbox(w, box.id, &ids[index], &cx);
        }
        try w.pointer.dispatchMouseMove(.init(px(15), px(5)));
        try controller.handleInspectorMouseEvent(w, .{ .mouse_move = &.{} }, &cx);
        const updates = w.update_count;
        try controller.handleInspectorMouseEvent(w, .{ .mouse_down = &.{} }, &cx);
        try t.expectEqual(updates, w.update_count);
        try t.expect(!controller.isInspectorPicking(&cx));
        try t.expect(controller.view.?.read(&cx).matches(&ids[1]));
        frame.clear();
        w.pointer.beginFrame();
        const base = @import("../styled.zig").styled(style.StyleRefinement{}).size(px(10)).finish();
        for (0..3) |index| {
            var next = try controller.buildInspectorElementId(w, &path);
            defer next.deinit();
            const state = try controller.divInspectorState(&next, base, &cx);
            try t.expectEqual(index == 1, state != null);
        }
        const Edit = struct {
            fn edit(state: *?api.DivInspectorState, _: *Window) !u8 {
                try t.expectEqual(g.Length.from(px(10)), state.*.?.base_style.size.width.?);
                state.*.?.base_style.size.width = .from(px(25));
                return 7;
            }
        };
        try t.expectEqual(null, try controller.withInspectorState(api.DivInspectorState, &ids[0], w, &cx, Edit.edit));
        try t.expectEqual(7, (try controller.withInspectorState(api.DivInspectorState, &ids[1], w, &cx, Edit.edit)).?);
        try t.expectEqual(g.Length.from(px(25)), (try controller.divInspectorState(&ids[1], base, &cx)).?.base_style.size.width.?);
        try controller.toggleInspector(w, &cx);
        try t.expectEqual(0, frame.next_instance_ids.capacity());
        try t.expectEqual(0, frame.hitboxes.capacity());
        try t.expectEqual(null, try controller.divInspectorState(&ids[1], base, &cx));
    }
}

const Context = app.Context(api.Inspector);
const Inputs = @import("../interactive.zig");

const Surface = struct {
    cx: App,
    fonts: ts.NoopTextSystem,
    system: ts.TextSystem,
    w: *Window,
    controller: api.WindowInspector,

    fn init(self: *Surface, a: std.mem.Allocator) !void {
        self.cx = try App.init(a, t.io);
        errdefer self.cx.deinit();
        self.fonts = ts.NoopTextSystem.init();
        self.system = try ts.TextSystem.init(a, t.io, .init(&self.fonts));
        errdefer self.system.deinit();
        self.w = try Window.create(&self.cx, &self.system, .{ .viewport = .init(px(800), px(240)) });
        errdefer self.w.destroy();
        self.controller = .{};
        try self.controller.toggleInspector(self.w, &self.cx);
    }
    fn deinit(self: *Surface) void {
        self.controller.deinit();
        self.w.destroy();
        self.system.deinit();
        self.cx.deinit();
    }
    fn inspector(self: *Surface) *const api.Inspector {
        return self.controller.view.?.read(&self.cx);
    }
    fn event(self: *Surface, input: Inputs.MouseEvent) !void {
        try self.controller.handleInspectorMouseEvent(self.w, input, &self.cx);
    }
    fn scroll(self: *Surface, delta: Inputs.ScrollDelta) !void {
        try self.event(.{ .scroll = &.{ .delta = delta } });
    }
};

fn sampleId(a: std.mem.Allocator, index: usize) !Id {
    return .{
        .path = .{ .global_id = try .init(a, &.{.from("root")}), .source_location = @src() },
        .instance_id = index,
    };
}

test "inspector depth obeys pages, pixels, X11 lines, empty stacks and unregistered hitboxes" {
    var surface: Surface = undefined;
    try surface.init(t.allocator);
    defer surface.deinit();
    const w = surface.w;
    const controller = &surface.controller;
    try surface.scroll(.{ .pages = .{ .y = 1 } });
    try t.expectEqual(-0.5, surface.inspector().pick_depth.?);
    try t.expectEqual(null, surface.inspector().activeElementId());
    try surface.event(.{ .mouse_down = &.{} });
    try t.expect(surface.inspector().isPicking());
    for (0..7) |i| {
        var id = try sampleId(t.allocator, 6 - i);
        defer id.deinit();
        const hit = try w.pointer.insertHitbox(.init(.{}, .init(px(50), px(50))), .normal);
        try controller.insertInspectorHitbox(w, hit.id, if (i == 3) null else &id, &surface.cx);
    }
    try w.pointer.dispatchMouseMove(.init(px(25), px(25)));
    try surface.event(.{ .mouse_move = &.{} });
    try t.expectEqual(0, surface.inspector().activeElementId().?.instance_id);
    try t.expectEqual(0, surface.inspector().pick_depth.?);
    for ([_]f32{ 1, 1, -1 }, [_]f32{ 1, 2, 1 }) |pages, expected| {
        try surface.scroll(.{ .pages = .{ .y = pages } });
        try t.expectEqual(expected, surface.inspector().pick_depth.?);
        try t.expectEqual(@as(usize, @intFromFloat(expected)), surface.inspector().activeElementId().?.instance_id);
    }
    try surface.scroll(.{ .lines = .{ .x = 1000, .y = 3 } });
    try surface.scroll(.{ .pixels = .{ .y = px(18) } });
    try t.expectEqual(2.5, surface.inspector().pick_depth.?);
    try surface.scroll(.{ .pixels = .{ .y = px(18) } });
    try t.expectEqual(3, surface.inspector().pick_depth.?);
    try t.expectEqual(4, surface.inspector().activeElementId().?.instance_id);
    // Fractional depth is preserved while moving within the same selection.
    try surface.event(.{ .mouse_move = &.{} });
    try t.expectEqual(3, surface.inspector().pick_depth.?);
    try surface.scroll(.{ .pages = .{ .y = std.math.inf(f32) } });
    try t.expectEqual(6.5, surface.inspector().pick_depth.?);
    try t.expectEqual(6, surface.inspector().activeElementId().?.instance_id);
    try surface.scroll(.{ .lines = .{ .y = -99 } });
    try t.expectEqual(0, surface.inspector().pick_depth.?);
    var prng = std.Random.DefaultPrng.init(13625);
    var depth: f32 = 0;
    for (0..1000) |_| {
        const delta = prng.random().intRangeAtMost(i16, -200, 200);
        const pixels: f32 = @floatFromInt(delta);
        depth = std.math.clamp(depth + pixels / 36, 0, 6.5);
        try surface.scroll(.{ .pixels = .{ .y = px(pixels) } });
        const index: usize = @intFromFloat(depth);
        try t.expectEqual(depth, surface.inspector().pick_depth.?);
        try t.expectEqual(if (index == 3) 4 else index, surface.inspector().activeElementId().?.instance_id);
    }
    try surface.event(.{ .mouse_down = &.{ .button = .right } });
    try t.expect(!surface.inspector().isPicking());
    var selected = surface.inspector().activeElementId().?.clone();
    defer selected.deinit();
    try surface.scroll(.{ .pages = .{ .y = -100 } });
    try surface.event(.{ .mouse_move = &.{} });
    try t.expect(surface.inspector().matches(&selected));
    try t.expectEqual(null, surface.inspector().pick_depth);
    try w.resize(.init(px(75), px(30)), 2);
    try t.expectEqual(px(0), controller.rootSize(w).width);
}

test "inspector state slots drop on clear, selection change and callback errors" {
    const Resource = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn put(slot: *?@This(), w: *Host) !void {
            try t.expectEqual(null, slot.*);
            slot.* = .{ .drops = &w.drops };
            return error.AfterInsert;
        }
        fn clear(slot: *?@This(), _: *Host) void {
            slot.*.?.deinit();
            slot.* = null;
        }
        const Host = struct {
            drops: usize = 0,
            refreshed: usize = 0,
            pub fn refresh(self: *@This()) void {
                self.refreshed += 1;
            }
        };
    };
    var s = api.Inspector.init(t.allocator);
    defer s.deinit();
    var host: Resource.Host = .{};
    try t.expectError(error.AfterInsert, s.withActiveElementState(Resource, &host, Resource.put));
    try t.expectEqual(1, host.drops);
    var first = try sampleId(t.allocator, 1);
    defer first.deinit();
    var same = try sampleId(t.allocator, 1);
    defer same.deinit();
    var other = try sampleId(t.allocator, 2);
    defer other.deinit();
    try t.expectEqual(api.IdContext.hash(.{}, first), api.IdContext.hash(.{}, same));
    try t.expect(api.IdContext.eql(.{}, first, same));
    same.path.source_location.column += 1;
    try t.expect(!api.idEql(first, same));
    same.path.source_location.column -= 1;
    s.hover(&first, &host);
    try t.expectError(error.AfterInsert, s.withActiveElementState(Resource, &host, Resource.put));
    s.select(&same, &host);
    s.hover(&other, &host);
    try t.expectEqual(1, host.refreshed);
    try t.expectEqual(1, host.drops);
    try s.withActiveElementState(Resource, &host, Resource.clear);
    try t.expectEqual(2, host.drops);
    try t.expectError(error.AfterInsert, s.withActiveElementState(Resource, &host, Resource.put));
    s.startPicking();
    s.pick_depth = 3.5;
    s.hover(&other, &host);
    try t.expectEqual(0, s.pick_depth.?);
    try t.expectEqual(3, host.drops);
    try t.expectEqual(2, host.refreshed);
}

fn styleLifetime(a: std.mem.Allocator) !void {
    var inspector = api.Inspector.init(a);
    defer inspector.deinit();
    const Host = struct {
        pub fn refresh(_: *@This()) void {}
    };
    var host = Host{};
    var id = try sampleId(a, 0);
    defer id.deinit();
    inspector.select(&id, &host);
    var name = "Inter".*;
    var suffix = "...".*;
    var shadows = [_]style.BoxShadow{.init(px(1), px(2), c.red())};
    const fonts = @import("../font.zig");
    var features = [_]fonts.FontFeature{.{ .tag = .CALT, .value = 1 }};
    const patch: style.StyleRefinement = .{ .box_shadow = &shadows, .text = .{
        .font_family = &name,
        .font_features = .init(&features),
        .font_fallbacks = .fromFonts(&.{ &name, "Other" }),
        .text_overflow = .{ .truncate_middle = &suffix },
    } };
    const retained = (try inspector.divInspectorState(&id, patch)).?;
    name[0] = 'A';
    suffix[1] = 'x';
    shadows[0].offset.x = px(9);
    features[0].value = 0;
    const copy = (try inspector.divInspectorState(&id, .{})).?;
    try t.expect(retained == copy);
    const text = copy.base_style.text;
    try t.expectEqualStrings("Inter", text.font_family.?);
    try t.expectEqualStrings("Inter", text.font_fallbacks.?.families[0]);
    try t.expectEqualStrings("...", text.text_overflow.?.truncate_middle);
    try t.expectEqual(true, text.font_features.?.isCaltEnabled().?);
    try t.expectEqual(px(1), copy.base_style.box_shadow.?[0].offset.x);
}

test "inspector deep copies Div state and unwinds every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, styleLifetime, .{});
}

const PanelProbe = struct {
    factories: usize = 0,
    renders: usize = 0,
    renderer_drops: usize = 0,
    fail_factory: bool = false,
    fail_renderer: bool = false,
    fail_panel: bool = false,

    const Renderer = struct {
        probe: *PanelProbe,
        local_count: usize = 0,
        pub fn call(self: *@This(), id: *const Id, value: *const u32, _: *Window, cx: *App) !Div {
            self.local_count += 1;
            self.probe.renders += 1;
            try t.expectEqual(1, id.instance_id);
            try t.expectEqual(42, value.*);
            if (self.probe.fail_renderer) return error.RendererFailed;
            return (try Div.initAt(cx.allocator, @src())).w(px(@floatFromInt(self.local_count * 10))).h(px(20)).bg(c.red());
        }
        pub fn deinit(self: *@This()) void {
            self.probe.renderer_drops += 1;
        }
    };
    pub fn call(self: *PanelProbe, _: *Window, _: *App) !Renderer {
        self.factories += 1;
        if (self.fail_factory) return error.FactoryFailed;
        return .{ .probe = self };
    }
    const Panel = struct {
        probe: *PanelProbe,
        pub fn call(self: *@This(), inspector: *api.Inspector, w: *Window, cx: *Context) anyerror!Window.AnyElement {
            if (self.probe.fail_panel) return error.PanelFailed;
            var recursive = try inspector.render(w, cx);
            defer recursive.deinit();
            try t.expect(try recursive.downcastMut(Window.E.Empty) != null);
            const children = try inspector.renderInspectorStates(w, cx);
            defer cx.app.allocator.free(children);
            if (children.len != 1) {
                for (children) |*child| child.deinit();
                return error.ExpectedSingleRenderer;
            }
            return children[0];
        }
    };
    fn set(value: *?u32, _: *Window) void {
        value.* = 42;
    }
    fn unregistered(value: *?bool, _: *Window) void {
        value.* = true;
    }
};

fn installState(surface: *Surface) !void {
    var id = try sampleId(surface.cx.allocator, 1);
    defer id.deinit();
    const controller = &surface.controller;
    const cx = &surface.cx;
    var lease = try cx.entities.tryLease(&controller.view.?);
    lease.getMut().select(&id, surface.w);
    cx.entities.endLease(&lease);
    _ = try controller.withInspectorState(u32, &id, surface.w, cx, PanelProbe.set);
    _ = try controller.withInspectorState(bool, &id, surface.w, cx, PanelProbe.unregistered);
}

test "inspector actual entity draws Empty, retries failed panel and factory, caches renderer per inspector" {
    var probe: PanelProbe = .{};
    var replacement: PanelProbe = .{};
    var surface: Surface = undefined;
    try surface.init(t.allocator);
    defer surface.deinit();
    const w = surface.w;
    const controller = &surface.controller;
    const cx = &surface.cx;
    try installState(&surface);
    const empty = try w.draw(try controller.view.?.clone());
    try t.expectEqual(0, empty.quads.items.len);
    try api.setInspectorRenderer(cx, PanelProbe.Panel{ .probe = &probe });
    try api.registerInspectorElement(cx, u32, &probe);
    probe.fail_panel = true;
    try t.expectError(error.PanelFailed, w.draw(try controller.view.?.clone()));
    probe.fail_panel = false;
    probe.fail_factory = true;
    try t.expectError(error.FactoryFailed, w.draw(try controller.view.?.clone()));
    probe.fail_factory = false;
    probe.fail_renderer = true;
    try t.expectError(error.RendererFailed, w.draw(try controller.view.?.clone()));
    probe.fail_renderer = false;
    try t.expectEqual(1, surface.inspector().activeElementId().?.instance_id);
    const scene = try w.draw(try controller.view.?.clone());
    try t.expectEqual(1, scene.quads.items.len);
    try t.expectEqual(@as(f32, 20), scene.quads.items[0].bounds.size.width.value);
    try api.registerInspectorElement(cx, u32, &replacement);
    const next = try w.draw(try controller.view.?.clone());
    try t.expectEqual(@as(f32, 30), next.quads.items[0].bounds.size.width.value);
    try t.expectEqual(2, probe.factories);
    try t.expectEqual(3, probe.renders);
    try t.expectEqual(0, replacement.factories);
    try controller.toggleInspector(w, cx);
    try controller.toggleInspector(w, cx);
    try installState(&surface);
    const fresh = try w.draw(try controller.view.?.clone());
    try t.expectEqual(@as(f32, 10), fresh.quads.items[0].bounds.size.width.value);
    try t.expectEqual(1, replacement.factories);
    try t.expectEqual(1, probe.renderer_drops);
}

fn renderFailures(a: std.mem.Allocator) !void {
    var probe: PanelProbe = .{};
    var surface: Surface = undefined;
    try surface.init(a);
    defer surface.deinit();
    const cx = &surface.cx;
    try installState(&surface);
    try api.setInspectorRenderer(cx, PanelProbe.Panel{ .probe = &probe });
    try api.registerInspectorElement(cx, u32, &probe);
    // Exercise the same entity lease as the view renderer without involving
    // platform, text or layout allocations in the failure matrix.
    const Render = struct {
        w: *Window,
        pub fn call(self: *@This(), inspector: *api.Inspector, context: *Context) !void {
            var element = try inspector.render(self.w, context);
            defer element.deinit();
            try t.expect(try element.downcastMut(Div) != null);
            const again = try inspector.renderInspectorStates(self.w, context);
            defer api.deinitElements(inspector.allocator, again);
            try t.expectEqual(1, again.len);
        }
    };
    var render = Render{ .w = surface.w };
    try cx.updateEntity(&surface.controller.view.?, &render);
    try cx.checkEffects();
}

test "inspector registration, callbacks and erased elements unwind every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, renderFailures, .{});
}

test "inspector variable-length edits outlive their input and remain valid through the current paint" {
    const elements = @import("../element.zig");
    var arena = try elements.ElementArena.init(t.allocator, 8192);
    defer arena.deinit();
    var scope = elements.ElementArenaScope.enter(&arena);
    defer scope.deinit();
    const Host = struct {
        input: [5]u8 = "Serif".*,
        pub fn refresh(_: *@This()) void {}
        fn edit(slot: *?api.DivInspectorState, self: *@This()) void {
            slot.*.?.base_style.text.font_family = &self.input;
        }
    };
    var host: Host = .{};
    var s = api.Inspector.init(t.allocator);
    defer s.deinit();
    var id = try sampleId(t.allocator, 1);
    defer id.deinit();
    s.select(&id, &host);
    try t.expectEqual(null, try s.divInspectorState(&id, null));
    const initial = (try s.divInspectorState(&id, .{ .text = .{ .font_family = "Inter" } })).?.base_style;
    try s.withActiveElementState(api.DivInspectorState, &host, Host.edit);
    host.input[0] = 'X';
    const edited = (try s.divInspectorState(&id, .{})).?.base_style;
    id.instance_id += 1;
    s.select(&id, &host);
    try t.expectEqualStrings("Inter", initial.text.font_family.?);
    try t.expectEqualStrings("Serif", edited.text.font_family.?);
}

test "inspector factory is hidden during invocation, rehash is safe, independent caches survive selection changes" {
    const Proto = struct {
        nested: *api.Inspector,
        context: *Context,
        created: usize = 0,
        visits: usize = 0,

        const Renderer = struct {
            proto: *ProtoType,
            pub fn call(self: *@This(), _: *const Id, value: *const u32, _: *Window, _: *App) !Window.E.Empty {
                try t.expectEqual(42, value.*);
                self.proto.visits += 1;
                return .{};
            }
        };
        const ProtoType = @This();

        fn Additional(comptime T: type) type {
            return struct {
                fn make(_: *Window, _: *App) *const fn (*const Id, *const T, *Window, *App) Window.E.Empty {
                    return render;
                }
                fn render(_: *const Id, _: *const T, _: *Window, _: *App) Window.E.Empty {
                    return .{};
                }
            };
        }

        pub fn call(self: *@This(), w: *Window, cx: *App) anyerror!Renderer {
            self.created += 1;
            if (self.created == 1) {
                const inside = try self.nested.renderInspectorStates(w, self.context);
                defer api.deinitElements(t.allocator, inside);
                try t.expectEqual(0, inside.len);
                // Reallocate the registry while this factory is checked out.
                inline for (0..13) |i| {
                    const T = [i]u8;
                    try api.registerInspectorElement(cx, T, Additional(T).make);
                }
                try api.registerInspectorElement(cx, bool, Additional(bool).make);
            }
            return .{ .proto = self };
        }
    };
    var surface: Surface = undefined;
    try surface.init(t.allocator);
    defer surface.deinit();
    const w = surface.w;
    var ctx: Context = .{ .app = &surface.cx, .handle = &surface.controller.view.? };
    var first = api.Inspector.init(t.allocator);
    defer first.deinit();
    var nested = api.Inspector.init(t.allocator);
    defer nested.deinit();
    var probe = Proto{ .nested = &nested, .context = &ctx };
    try api.registerInspectorElement(&surface.cx, u32, &probe);
    var id = try sampleId(t.allocator, 1);
    defer id.deinit();
    for ([_]*api.Inspector{ &first, &nested }) |instance| {
        instance.select(&id, w);
        try instance.withActiveElementState(u32, w, PanelProbe.set);
    }
    for ([_]*api.Inspector{ &first, &nested }) |instance| {
        const children = try instance.renderInspectorStates(w, &ctx);
        defer api.deinitElements(t.allocator, children);
        try t.expectEqual(1, children.len);
    }
    id.instance_id = 2;
    first.select(&id, w);
    try first.withActiveElementState(bool, w, PanelProbe.unregistered);
    try first.withActiveElementState(u32, w, PanelProbe.set);
    const both = try first.renderInspectorStates(w, &ctx);
    defer api.deinitElements(t.allocator, both);
    try t.expectEqual(2, both.len);
    try t.expectEqual(2, probe.created);
    try t.expectEqual(3, probe.visits);
}
