//! Retain a single view handle across frames. Each presentation clones the
//! handle and creates a new drawable in the destination window's arena.
//! A platform pointer belongs to its enclosing W, including in a second
//! window presenting a drag that started elsewhere in the same application.
const std = @import("std");
const App = @import("../app.zig").App;
const e = @import("../element.zig");
const common = @import("../element/common.zig");
const g = @import("../geometry.zig");
const p = @import("../window_pointer.zig");
const Size = g.Size(g.Pixels);
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);

pub fn tooltip(comptime W: type, value: anytype, cx: *App) !p.AnyTooltip {
    const V = View(W, @TypeOf(value));
    const view = try V.create(value, cx);
    return .{ .context = view, .mouse_position = .{}, .layout = V.measureTooltip, .prepaint = V.prepaintTooltip, .paint = V.paintTooltip, .check_visible_and_update = V.visibleTooltip, .release = V.releaseTooltip };
}

pub fn drag(comptime W: type, value: anytype, cx: *App) !p.DragView {
    const V = View(W, @TypeOf(value));
    return .{ .context = try V.create(value, cx), .prepaint = V.prepaintDrag, .release = V.release };
}

fn View(comptime W: type, comptime T: type) type {
    const E = e.Elements(W);
    if (!std.meta.hasFn(T, "clone")) @compileError("GPUI overlay builders return an owned Entity(T), AnyView, or a cloneable view");
    return struct {
        const Self = @This();
        view: T,
        app: *App,
        element: ?E.AnyElement = null,
        prepared: bool = false,

        fn create(value: T, cx: *App) !*Self {
            var owned = value;
            errdefer common.drop(cx.allocator, &owned);
            const self = try cx.allocator.create(Self);
            self.* = .{ .view = owned, .app = cx };
            return self;
        }
        fn cast(raw: *anyopaque) *Self {
            return @ptrCast(@alignCast(raw));
        }
        fn window(pointer: *p.WindowPointer) *W {
            return @alignCast(@fieldParentPtr("pointer", pointer));
        }
        fn clear(self: *Self) void {
            if (self.element) |*item| item.deinit();
            self.element = null;
            self.prepared = false;
        }
        fn release(raw: *anyopaque) void {
            const self = cast(raw);
            const a = self.app.allocator;
            self.clear();
            common.drop(a, &self.view);
            a.destroy(self);
        }
        fn drawable(self: *Self) !E.AnyElement {
            const clone = try common.unwrap(self.view.clone());
            // A minimal Elements(W) host can render an erased view directly
            // before opting into cached view replay.
            if (comptime !std.meta.hasFn(W, "prepaintView") and std.meta.hasFn(T, "entityId") and std.meta.hasFn(T, "render"))
                return E.intoAny(E.Component(T).init(clone));
            return E.intoAnyElement(clone);
        }
        fn measureTooltip(raw: ?*anyopaque, pointer: *p.WindowPointer) Size {
            const self = cast(raw.?);
            const w = window(pointer);
            self.clear();
            var body = self.drawable() catch |err| {
                w.interactions.report(err);
                return .{};
            };
            const size = body.layoutAsRoot(W.AvailableSpace.minSize(), w, self.app) catch |err| {
                body.deinit();
                w.interactions.report(err);
                return .{};
            };
            self.element = body;
            return size;
        }
        fn visibleTooltip(raw: ?*anyopaque, _: Bounds, _: *p.WindowPointer) bool {
            return cast(raw.?).element != null;
        }
        fn prepaintTooltip(raw: ?*anyopaque, rect: Bounds, pointer: *p.WindowPointer) void {
            const self = cast(raw.?);
            const w = window(pointer);
            const body = if (self.element) |*item| item else return;
            var focused = body.prepaintAt(rect.origin, w, self.app) catch |err| {
                self.clear();
                w.interactions.report(err);
                return;
            };
            if (focused) |*handle| handle.deinit();
            self.prepared = true;
        }
        fn paintTooltip(raw: ?*anyopaque, _: Bounds, pointer: *p.WindowPointer) void {
            const self = cast(raw.?);
            if (!self.prepared) return;
            const w = window(pointer);
            var body = self.element.?;
            self.element = null;
            self.prepared = false;
            defer body.deinit();
            body.paint(w, self.app) catch |err| w.interactions.report(err);
        }
        fn releaseTooltip(raw: ?*anyopaque) void {
            release(raw.?);
        }

        const Layer = struct {
            app: *App,
            refs: usize = 1,
            body: E.AnyElement,

            fn layer(raw: *anyopaque) *@This() {
                return @ptrCast(@alignCast(raw));
            }
            fn retain(raw: *anyopaque) void {
                layer(raw).refs += 1;
            }
            fn drop(raw: *anyopaque) void {
                const self = layer(raw);
                self.refs -= 1;
                if (self.refs == 0) {
                    self.body.deinit();
                    self.app.allocator.destroy(self);
                }
            }
            fn paint(raw: *anyopaque, pointer: *p.WindowPointer) void {
                const self = layer(raw);
                const w = window(pointer);
                self.body.paint(w, self.app) catch |err| w.interactions.report(err);
            }
        };
        fn prepare(self: *Self, offset: Point, w: *W) !p.DragLayer {
            const next = try self.app.allocator.create(Layer);
            errdefer self.app.allocator.destroy(next);
            var body = try self.drawable();
            errdefer body.deinit();
            var focused = try body.prepaintAsRoot(offset, W.AvailableSpace.minSize(), w, self.app);
            if (focused) |*handle| handle.deinit();
            next.* = .{ .app = self.app, .body = body };
            return .{ .context = next, .retain = Layer.retain, .release = Layer.drop, .paint = Layer.paint };
        }
        fn prepaintDrag(raw: *anyopaque, offset: Point, pointer: *p.WindowPointer) ?p.DragLayer {
            const w = window(pointer);
            return cast(raw).prepare(offset, w) catch |err| {
                w.interactions.report(err);
                return null;
            };
        }
    };
}
