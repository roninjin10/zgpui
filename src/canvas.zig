//! Zig rewrite under Apache-2.0 of crates/gpui/src/elements/canvas.rs
//! from zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! canvas(W, allocator, prepare, draw) infers the state T returned by
//! prepare(bounds, window, app). Both callbacks may fail. A callable value
//! is owned and dropped after its call or on cancellation. A pointer borrows
//! its target. Captured slices must remain valid for the receiving phase.
//!
//! draw(bounds, state, window, app) consumes state even on callback error.
//! If drawing is skipped, the element protocol drops the state using the
//! App allocator. Use a deinit() method for other allocation strategies.
const std = @import("std");
const Allocator = std.mem.Allocator;
const e = @import("element.zig");
const common = @import("element/common.zig");
const invoke = @import("entity.zig").invoke;
const App = @import("app.zig").App;
const g = @import("geometry.zig");
const Bounds = g.Bounds(g.Pixels);
const s = @import("style.zig");
const Decoration = @import("window/state.zig").Decoration;
const GlobalId = ?*const e.GlobalElementId;

fn Stored(comptime C: type) type {
    return if (@typeInfo(C) == .@"fn") *const C else C;
}

fn Receiver(comptime C: type) type {
    return if (@typeInfo(C) == .pointer) C else *C;
}

fn receiver(value: anytype) Receiver(std.meta.Child(@TypeOf(value))) {
    return if (@typeInfo(@TypeOf(value.*)) == .pointer) value.* else value;
}

fn State(comptime W: type, comptime C: type) type {
    return common.Payload(@TypeOf(invoke(@as(Receiver(Stored(C)), undefined), .{
        @as(Bounds, undefined), @as(*W, undefined), @as(*App, undefined),
    })));
}

/// Construct a one-shot pair of callbacks, consuming both even on failure.
pub fn canvas(comptime W: type, allocator: Allocator, prepare: anytype, draw: anytype) !Canvas(W, State(W, @TypeOf(prepare))) {
    return .init(allocator, prepare, draw);
}

/// Low-level drawing without defining an entire element type.
pub fn Canvas(comptime W: type, comptime T: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = s.Style;
        pub const PrepaintState = ?T;

        const Callbacks = struct {
            prepare: *const fn (*Callbacks, Bounds, *W, *App) anyerror!T,
            draw: *const fn (*Callbacks, Bounds, T, *W, *App) anyerror!void,
        };
        callbacks: e.ElementBox(Callbacks),
        refinement: s.StyleRefinement = .{},

        pub fn init(allocator: Allocator, prepare: anytype, draw: anytype) !Self {
            // Both captures share a single arena allocation. Move each one
            // out before entry so failure or recursive entry cannot retry it.
            const Pair = struct {
                callbacks: Callbacks = .{ .prepare = runPrepare, .draw = runDraw },
                allocator: Allocator,
                first: ?Stored(@TypeOf(prepare)),
                second: ?Stored(@TypeOf(draw)),

                fn project(pair: *@This()) *Callbacks {
                    return &pair.callbacks;
                }
                pub fn deinit(pair: *@This()) void {
                    common.drop(pair.allocator, &pair.first);
                    common.drop(pair.allocator, &pair.second);
                }
                fn runPrepare(raw: *Callbacks, bounds: Bounds, window: *W, cx: *App) anyerror!T {
                    const pair: *@This() = @alignCast(@fieldParentPtr("callbacks", raw));
                    var callback = pair.first orelse return error.CanvasAlreadyPrepainted;
                    pair.first = null;
                    defer common.drop(pair.allocator, &callback);
                    return invoke(receiver(&callback), .{ bounds, window, cx });
                }
                fn runDraw(raw: *Callbacks, bounds: Bounds, state: T, window: *W, cx: *App) anyerror!void {
                    const pair: *@This() = @alignCast(@fieldParentPtr("callbacks", raw));
                    var callback = pair.second orelse {
                        var orphan = state;
                        common.drop(cx.allocator, &orphan);
                        return error.CanvasAlreadyPainted;
                    };
                    pair.second = null;
                    defer common.drop(pair.allocator, &callback);
                    return invoke(receiver(&callback), .{ bounds, state, window, cx });
                }
            };
            var pair = Pair{ .allocator = allocator, .first = prepare, .second = draw };
            errdefer pair.deinit();
            var storage = try e.ElementBox(Pair).init(allocator, pair);
            return .{ .callbacks = storage.map(Callbacks, Pair.project) };
        }

        pub fn deinit(self: *Self) void {
            self.callbacks.deinit();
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
        pub const bg = StyleMethods.bg;
        pub const border = StyleMethods.border;
        pub const border1 = StyleMethods.border1;
        pub const borderColor = StyleMethods.borderColor;

        pub fn requestLayout(self: *Self, _: GlobalId, _: Inspector, window: *W, cx: *App) anyerror!UI.LayoutRequest(s.Style) {
            var result: UI.LayoutRequest(s.Style) = undefined;
            self.refinement.resolveInto(&result.state);
            result.layout_id = if (W == Window)
                try window.requestLayoutRef(&result.state, &.{}, cx)
            else
                try common.unwrap(window.requestLayout(result.state, &.{}, cx));
            return result;
        }

        // The built-in renderer never reads the layout or text fields
        // after this leaf's request. Snapshot the decoration now: an erased
        // element can still be edited by downcast between passes.
        pub const ErasedLayoutOps = if (W == Window) struct {
            pub const Request = ?Decoration;

            pub fn requestLayout(self: *Self, _: GlobalId, _: Inspector, window: *W, _: *App) anyerror!UI.LayoutRequest(Request) {
                const projected = @import("layout.zig").LayoutStyle.fromRefinement(&self.refinement);
                // An ancestor may enable DebugBelow after layout.
                const decoration = if (@import("builtin").mode == .debug or Decoration.hasPaint(&self.refinement))
                    Decoration.fromRefinement(&self.refinement)
                else
                    null;
                return .{ .layout_id = try window.requestProjectedLayout(&projected, &.{}), .state = decoration };
            }

            pub fn prepaint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, _: *Request, window: *W, cx: *App) anyerror!PrepaintState {
                return self.prepareImpl(bounds, window, cx);
            }

            pub fn paint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, resolved: *Request, prepared: *PrepaintState, window: *W, cx: *App) anyerror!void {
                return self.paintImpl(bounds, resolved, prepared, window, cx);
            }
        } else void;

        pub fn prepaint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, _: *s.Style, window: *W, cx: *App) anyerror!PrepaintState {
            return self.prepareImpl(bounds, window, cx);
        }

        fn prepareImpl(self: *Self, bounds: Bounds, window: *W, cx: *App) anyerror!PrepaintState {
            const callbacks = try self.callbacks.tryGetMut();
            const state = try callbacks.prepare(callbacks, bounds, window, cx);
            return state;
        }

        pub fn paint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, resolved: *s.Style, prepared: *PrepaintState, window: *W, cx: *App) anyerror!void {
            return self.paintImpl(bounds, resolved, prepared, window, cx);
        }

        fn finish(bounds: Bounds, resolved: anytype, window: *W, cx: *App) anyerror!void {
            if (@TypeOf(resolved) == *?Decoration) return resolved.*.?.finish(window, bounds);
            return common.unwrap(window.finishStyle(bounds, resolved, cx));
        }

        fn paintImpl(self: *Self, bounds: Bounds, resolved: anytype, prepared: *PrepaintState, window: *W, cx: *App) anyerror!void {
            const callbacks = try self.callbacks.tryGetMut();
            var state = prepared.* orelse return error.MissingCanvasState;
            prepared.* = null;
            const compact = @TypeOf(resolved) == *?Decoration;
            if (compact and resolved.* == null) return callbacks.draw(callbacks, bounds, state, window, cx);
            const start = if (compact) resolved.*.?.paint(window, bounds) else common.unwrap(window.paintStyle(bounds, resolved, cx));
            start catch |err| {
                common.drop(cx.allocator, &state);
                return err;
            };
            {
                errdefer finish(bounds, resolved, window, cx) catch {};
                try callbacks.draw(callbacks, bounds, state, window, cx);
            }
            try finish(bounds, resolved, window, cx);
        }
    };
}

const t = std.testing;
const Fixture = @import("element_primitives/testing.zig").Fixture;
const win = @import("window.zig");
const Window = win.Window;
const px = g.px;
const color = @import("color.zig");

test "canvas styles surround the draw callback with one-shot prepaint data" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(120), px(80)), 1.5);
    defer fixture.deinit();
    const Body = struct {
        fn prepare(bounds: Bounds, window: *Window, _: *App) !Bounds {
            try t.expectEqual(Window.DrawPhase.prepaint, window.phase);
            try t.expectEqual(g.size(px(120), px(80)), bounds.size);
            return bounds.inset(px(4));
        }
        fn draw(bounds: Bounds, inner: Bounds, window: *Window, _: *App) !void {
            try t.expectEqual(Window.DrawPhase.paint, window.phase);
            try t.expectEqual(bounds.inset(px(4)), inner);
            try window.paintQuad(win.fill(inner, color.red()));
        }
    };
    const element = (try canvas(Window, t.allocator, Body.prepare, Body.draw)).sizeFull().bg(color.blue()).border1().borderColor(color.black());
    const scene = try fixture.window.draw(element);
    const quads = scene.quads.items;
    try t.expect(quads.len >= 3);
    try t.expectEqual(color.blue(), quads[0].background.solid);
    try t.expectEqual(color.red(), quads[1].background.solid);
    try t.expectEqual(color.black(), quads[quads.len - 1].border_color);
    try t.expectEqual(g.size(px(112), px(72)).scale(1.5), quads[1].bounds.size);
}

test "canvas nullable prepaint state and one-shot errors preserve ownership" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(120), px(80)), 1);
    defer fixture.deinit();
    const Body = struct {
        fn prepare(_: Bounds, _: *Window, _: *App) ?u32 {
            return null;
        }
        fn draw(_: Bounds, value: ?u32, _: *Window, _: *App) !void {
            try t.expectEqual(null, value);
            return error.PaintFailed;
        }
    };
    var element = try canvas(Window, t.allocator, &Body.prepare, Body.draw);
    defer element.deinit();
    var resolved = s.Style{ .debug_below = true };
    var state = try element.prepaint(null, null, .{}, &resolved, fixture.window, &fixture.app);
    try t.expect(state != null and state.? == null);
    try t.expectError(error.CanvasAlreadyPrepainted, element.prepaint(null, null, .{}, &resolved, fixture.window, &fixture.app));
    fixture.window.phase = .paint;
    defer fixture.window.phase = .idle;
    try t.expectError(error.PaintFailed, element.paint(null, null, .{}, &resolved, &state, fixture.window, &fixture.app));
    try t.expect(fixture.window.state.balanced());
    try t.expectError(error.MissingCanvasState, element.paint(null, null, .{}, &resolved, &state, fixture.window, &fixture.app));
}

test "canvas frame arena and heap both release all captures on cancellation and failure" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(120), px(80)), 1);
    defer fixture.deinit();
    const Counts = struct { prep: usize = 0, draw: usize = 0, state: usize = 0 };
    const Owned = struct {
        counts: *Counts,
        pub fn deinit(self: *@This()) void {
            self.counts.state += 1;
        }
    };
    const Prepare = struct {
        counts: *Counts,
        fail: bool,
        pub fn call(self: *@This(), _: Bounds, _: *Window, _: *App) !Owned {
            if (self.fail) return error.PrepareFailed;
            return .{ .counts = self.counts };
        }
        pub fn deinit(self: *@This()) void {
            self.counts.prep += 1;
        }
    };
    const Draw = struct {
        counts: *Counts,
        pub fn call(self: *@This(), _: Bounds, value: Owned, _: *Window, _: *App) !void {
            var owned = value;
            defer owned.deinit();
            try t.expectEqual(1, self.counts.prep);
            return error.DrawFailed;
        }
        pub fn deinit(self: *@This()) void {
            self.counts.draw += 1;
        }
    };
    const Builder = struct {
        counts: *Counts,
        fail: bool,
        pub fn call(self: *@This(), _: *Window, cx: *App) !Canvas(Window, Owned) {
            return canvas(Window, cx.allocator, Prepare{ .counts = self.counts, .fail = self.fail }, Draw{ .counts = self.counts });
        }
    };
    var counts: Counts = .{};
    var builder = Builder{ .counts = &counts, .fail = true };
    var unused = try builder.call(fixture.window, &fixture.app);
    unused.deinit();
    try t.expectEqual(Counts{ .prep = 1, .draw = 1 }, counts);
    counts = .{};
    try t.expectError(error.PrepareFailed, fixture.window.render(&builder));
    try t.expectEqual(Counts{ .prep = 1, .draw = 1 }, counts);
    counts = .{};
    builder.fail = false;
    try t.expectError(error.DrawFailed, fixture.window.render(&builder));
    try t.expectEqual(Counts{ .prep = 1, .draw = 1, .state = 1 }, counts);
    counts = .{};
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, canvas(Window, failing.allocator(), Prepare{ .counts = &counts, .fail = false }, Draw{ .counts = &counts }));
    try t.expectEqual(Counts{ .prep = 1, .draw = 1 }, counts);
}

test "canvas skips paint on sibling failure and drops prepared state at frame end" {
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(120), px(80)), 1);
    defer fixture.deinit();
    const Payload = struct {
        drops: *usize,
        pub fn deinit(self: *@This(), _: Allocator) void {
            self.drops.* += 1;
        }
    };
    const Prepare = struct {
        drops: *usize,
        pub fn call(self: *@This(), _: Bounds, _: *Window, _: *App) Payload {
            return .{ .drops = self.drops };
        }
        fn draw(_: Bounds, _: Payload, _: *Window, _: *App) void {
            unreachable;
        }
        fn fail(_: Bounds, _: *Window, _: *App) !void {
            return error.SiblingFailed;
        }
        fn skip(_: Bounds, _: void, _: *Window, _: *App) void {
            unreachable;
        }
    };
    const Build = struct {
        drops: *usize,
        pub fn call(self: *@This(), _: *Window, cx: *App) !@import("div.zig").Div(Window) {
            var parent = try @import("div.zig").div(Window, cx.allocator);
            errdefer parent.deinit();
            parent = parent.child(try canvas(Window, cx.allocator, Prepare{ .drops = self.drops }, Prepare.draw));
            return parent.child(try canvas(Window, cx.allocator, Prepare.fail, Prepare.skip));
        }
    };
    var drops: usize = 0;
    var builder = Build{ .drops = &drops };
    try t.expectError(error.SiblingFailed, fixture.window.render(&builder));
    try t.expectEqual(1, drops);
    _ = try fixture.window.draw(Window.E.Empty{});
    try t.expectEqual(1, drops);
}

test "erased canvas retains its request-time decorations through downcast edits" {
    const C = Canvas(Window, void);
    const UI = e.Elements(Window);
    const Erased = @import("element/draw.zig").Drawable(UI, C, true);
    try t.expect(@FieldType(UI.Drawable(C), "request") == ?s.Style);
    try t.expect(@sizeOf(@FieldType(Erased, "request")) < @sizeOf(s.Style) / 2);
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(120), px(80)), 1);
    defer fixture.deinit();
    const Body = struct {
        target: *?*C,
        pub fn call(self: *@This(), _: Bounds, _: *Window, _: *App) void {
            self.target.*.?.refinement = .{ .background = .from(color.green()) };
        }
        fn draw(bounds: Bounds, _: void, window: *Window, _: *App) !void {
            try window.paintQuad(win.fill(bounds.inset(px(2)), color.red()));
        }
    };
    var target: ?*C = null;
    const leaf = (try canvas(Window, t.allocator, Body{ .target = &target }, Body.draw))
        .sizeFull().bg(color.blue()).border1().borderColor(color.black());
    var erased = try UI.intoAny(leaf);
    target = (try erased.downcastMut(C)).?;
    const scene = try fixture.window.draw(erased);
    const quads = scene.quads.items;
    // Background, callback, then four disjoint strips for the solid border.
    try t.expectEqual(6, quads.len);
    try t.expectEqual(color.blue(), quads[0].background.solid);
    try t.expectEqual(color.red(), quads[1].background.solid);
    for (quads[2..], [_][4]f32{ .{ 0, 0, 120, 1 }, .{ 0, 79, 120, 1 }, .{ 0, 1, 1, 78 }, .{ 119, 1, 1, 78 } }) |quad, edge| {
        try t.expectEqual(color.black(), quad.border_color);
        try t.expectEqual(color.black(), quad.background.solid);
        const rect = Bounds.init(.init(px(edge[0]), px(edge[1])), .init(px(edge[2]), px(edge[3])));
        try t.expectEqual(rect.scale(1), quad.content_mask.bounds);
    }
}
