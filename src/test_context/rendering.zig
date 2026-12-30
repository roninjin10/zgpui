//! Element test drawing from GPUI's app/test_context.rs and
//! window.rs::draw_element_for_test. Zig rewrite under Apache-2.0.
const std = @import("std");
const Window = @import("../window.zig").Window;
const App = @import("../app.zig").App;
const e = @import("../entity.zig");
const common = @import("../element/common.zig");
const session = @import("session.zig");
const p = @import("../platform.zig");
const Id = ?*const @import("../element.zig").GlobalElementId;
const Inspector = ?*const Window.E.InspectorElementId;
const Space = Window.E.Space;

/// Window can expose this method directly to enable selector recording in
/// every interactive element, including cached and deferred subtrees.
pub fn recordDebugBounds(w: *Window, selector: []const u8, bounds: p.Bounds) !void {
    try w.rendered_frame.recordDebugBounds(selector, bounds);
}

pub fn Painted(comptime Builder: type) type {
    return Window.E.Drawable(session.Return(Builder)).Painted;
}

/// Use the window's normal transactional frame publication, including
/// deferred painting, pointer hits, focus events and failure recovery.
/// A transparent parent isolates the supplied root's layout constraints
/// from the platform viewport and transfers its typed paint states out.
pub fn Draw(comptime Builder: type) type {
    const E = session.Return(Builder);
    const D = Window.E.Drawable(E);
    return struct {
        const Self = @This();
        builder: session.Bound(Builder),
        origin: p.Point,
        space: Space,
        result: ?D.Painted = null,

        const Root = struct {
            pub const RequestLayoutState = void;
            pub const PrepaintState = void;
            job: *Self,
            drawable: D,

            pub fn deinit(self: *@This(), a: std.mem.Allocator) void {
                self.drawable.deinit(a);
            }
            pub fn requestLayout(self: *@This(), _: Id, _: Inspector, w: *Window, cx: *App) !Window.E.LayoutRequest(void) {
                _ = try self.drawable.layoutAsRoot(self.job.space, w, cx);
                return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = {} };
            }
            pub fn prepaint(self: *@This(), _: Id, _: Inspector, _: p.Bounds, _: *void, w: *Window, cx: *App) !void {
                try w.pushAbsoluteElementOffset(self.job.origin);
                defer w.popAbsoluteElementOffset();
                try self.drawable.prepaint(w, cx);
            }
            pub fn paint(self: *@This(), _: Id, _: Inspector, _: p.Bounds, _: *void, _: *void, w: *Window, cx: *App) !void {
                if (comptime std.meta.hasFn(E, "interactivity") and !std.meta.hasFn(Window, "recordDebugBounds")) {
                    const interaction = self.drawable.element.interactivity();
                    if (comptime @hasField(@TypeOf(interaction.*), "debug_selector")) {
                        if (interaction.debug_selector) |selector| try recordDebugBounds(w, selector, self.drawable.bounds);
                    }
                }
                self.job.result = try self.drawable.paint(w, cx);
            }
        };
        const Build = struct {
            job: *Self,
            pub fn call(self: *const @This(), w: *Window, cx: *App) !Root {
                const value = try common.unwrap(e.invoke(self.job.builder, .{ w, cx }));
                return .{ .job = self.job, .drawable = .init(value) };
            }
        };

        pub fn init(origin: p.Point, space: anytype, builder: Builder) Self {
            return .{ .origin = origin, .space = if (@TypeOf(space) == Space) space else Window.AvailableSpace.fromSize(space), .builder = builder };
        }
        pub fn call(self: *Self, w: *Window, _: *App) !D.Painted {
            if (w.phase != .idle) return error.FrameInProgress;
            // A direct caller need not already hold a hosted window lease.
            // Keep it alive until editor publication and callback restoration.
            var lease = @import("../window/public/dispatch.zig").Update.init(w);
            defer lease.deinit();
            if (w.host) |host| {
                if (host.closing) return error.WindowClosed;
                host.input_backend.beginFrame(w);
            }
            // Isolated drawing never consumes a batch of frame callbacks.
            const previous = w.host_delivered_callbacks;
            w.host_delivered_callbacks = true;
            defer w.host_delivered_callbacks = previous;
            errdefer if (self.result) |*result| result.deinit();
            _ = try w.render(&Build{ .job = self });
            if (w.host) |host| host.input_backend.publish(&host.editor);
            return self.result.?;
        }
    };
}
