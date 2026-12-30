//! Interactive labels retain layout and press state independently of the
//! frame arena so pointer-record replay remains safe across redraws.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("../geometry.zig");
const input = @import("../interactive.zig");
const p = @import("../window_pointer.zig");
const element = @import("../element.zig");
const Callback = @import("../div/callback.zig").Callback;
const entity = @import("../entity.zig");
const App = @import("../app.zig").App;
const Phase = @import("../key_dispatch.zig").DispatchPhase;
const div = @import("../div.zig");
const api = @import("../text.zig");
const accessibility = @import("../a11y.zig");
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const GlobalId = element.GlobalElementId;
const ByteRange = api.ByteRange;
const Move = input.MouseMoveEvent;
const Indices = struct {
    allocator: Allocator,
    refs: usize = 1,
    down: ?usize = null,
    hovered: ?usize = null,

    fn retain(self: *Indices) *Indices {
        self.refs += 1;
        return self;
    }

    fn release(self: *Indices) void {
        self.refs -= 1;
        if (self.refs == 0) self.allocator.destroy(self);
    }
};

pub fn InteractiveTextState(comptime W: type) type {
    return struct {
        indices: ?*Indices = null,
        tooltip: ?div.Tooltip(W) = null,

        fn get(self: *@This(), a: Allocator) !*Indices {
            if (self.indices) |state| return state;
            const state = try a.create(Indices);
            state.* = .{ .allocator = a };
            self.indices = state;
            return state;
        }
        pub fn deinit(self: *@This()) void {
            if (self.tooltip) |*tip| tip.deinit();
            if (self.indices) |indices| indices.release();
            self.* = .{};
        }
    };
}

fn contains(range: ByteRange, index: usize) bool {
    return range.start <= index and index < range.end;
}

fn inside(layout: api.TextLayout, position: Point) ?usize {
    return switch (layout.indexForPosition(position)) {
        .inside => |index| index,
        .outside => null,
    };
}

/// Typed text interaction for an Elements(W) window. The window supplies
/// element_states, pointer, interactions and currentView(). Its address and
/// the App address must remain stable until their pointer records expire.
/// Listener arguments are (range_index, window, cx) for clicks, (optional
/// byte_index, mouse_move, window, cx) for hover and (byte_index, window, cx)
/// returning ?AnyTooltip for tooltips. Functions, function pointers and
/// objects exposing call() can be infallible or return an error union.
/// Pointers borrow their target. Each builder consumes the previous element
/// and value callbacks even on failure.
pub fn InteractiveText(comptime W: type) type {
    const UI = element.Elements(W);
    const Methods = element.WindowMethods(W);
    const State = InteractiveTextState(W);
    const Click = Callback(struct { usize, *W, *App }, void);
    const Hover = Callback(struct { ?usize, Move, *W, *App }, void);
    const TooltipBuilder = Callback(struct { usize, *W, *App }, ?p.AnyTooltip);
    const Inspector = UI.InspectorElementId;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = void;
        pub const PrepaintState = p.Hitbox;

        identity: element.ElementId,
        styled: api.StyledText,
        ranges: []ByteRange = &.{},
        click_listener: ?Click = null,
        hover_listener: ?Hover = null,
        tooltip_builder: ?TooltipBuilder = null,

        pub fn init(identity: anytype, styled: api.StyledText) Self {
            return .{ .identity = .from(identity), .styled = styled };
        }

        pub fn deinit(self: *Self) void {
            const a = self.styled.allocator;
            a.free(self.ranges);
            if (self.click_listener) |*listener| listener.deinit();
            if (self.hover_listener) |*listener| listener.deinit();
            if (self.tooltip_builder) |*builder| builder.deinit();
            self.styled.deinit();
            self.* = undefined;
        }

        /// Ranges may overlap. Each range containing both ends of a primary
        /// button press receives its own click, in the original input order.
        pub fn onClick(self: Self, ranges: []const ByteRange, callback: anytype) !Self {
            var result = self;
            errdefer result.deinit();
            const a = result.styled.allocator;
            var listener = try Click.init(a, callback);
            errdefer listener.deinit();
            const bytes = result.styled.asStr();
            for (ranges) |range| {
                if (range.start > range.end or !api.isBoundary(bytes, range.start) or !api.isBoundary(bytes, range.end)) return error.InvalidTextRange;
            }
            const copy = try a.dupe(ByteRange, ranges);
            a.free(result.ranges);
            if (result.click_listener) |*old| old.deinit();
            result.ranges = copy;
            result.click_listener = listener;
            return result;
        }

        pub fn onHover(self: Self, callback: anytype) !Self {
            var result = self;
            errdefer result.deinit();
            const a = result.styled.allocator;
            const listener = try Hover.init(a, callback);
            if (result.hover_listener) |*old| old.deinit();
            result.hover_listener = listener;
            return result;
        }

        pub fn tooltip(self: Self, builder: anytype) !Self {
            var result = self;
            errdefer result.deinit();
            const a = result.styled.allocator;
            const listener = try TooltipBuilder.init(a, builder);
            if (result.tooltip_builder) |*old| old.deinit();
            result.tooltip_builder = listener;
            return result;
        }

        pub fn id(self: *const Self) ?element.ElementId {
            return self.identity;
        }
        pub fn a11yRole(_: *const Self) ?accessibility.Role {
            return .label;
        }
        pub fn writeA11yInfo(self: *const Self, node: *accessibility.Node) void {
            node.value = self.styled.asStr();
        }

        pub fn requestLayout(self: *Self, _: ?*const GlobalId, inspector: ?*const Inspector, window: *W, cx: *App) !UI.LayoutRequest(void) {
            return self.styled.requestLayout(null, inspector, window, cx);
        }

        const Prepare = struct {
            element_ptr: *Self,
            rect: Bounds,

            pub fn call(self: *@This(), state: ?*State, window: *W) !p.Hitbox {
                if (state) |s| {
                    if (self.element_ptr.tooltip_builder != null) {
                        if (s.tooltip == null) s.tooltip = try .init(self.element_ptr.styled.allocator);
                        _ = try s.tooltip.?.prepaint(window, self.rect.intersect(window.pointer.content_mask.bounds));
                    } else if (s.tooltip) |*tip| {
                        tip.deinit();
                        s.tooltip = null;
                    }
                }
                try self.element_ptr.styled.layout().prepaint(self.rect, api.inheritedAlignment(window));
                return window.pointer.insertHitbox(self.rect, .normal);
            }
        };

        pub fn prepaint(self: *Self, global: ?*const GlobalId, _: ?*const Inspector, rect: Bounds, _: *void, window: *W, _: *App) !p.Hitbox {
            var prepare = Prepare{ .element_ptr = self, .rect = rect };
            return Methods.withOptionalStateMut(window, State, global, &prepare);
        }

        /// State lives beyond the frame. The captured press belongs to this
        /// specific mouse-up dispatch, so stopping propagation cancels it.
        const Capture = struct {
            allocator: Allocator,
            window: *W,
            cx: *App,
            view: entity.EntityId,
            layout: api.TextLayout,
            indices: *Indices,
            hitbox: p.Hitbox,
            ranges: []ByteRange,
            click: ?Click,
            hover: ?Hover,
            captured: ?usize = null,

            fn cast(ctx: ?*anyopaque) *@This() {
                return @ptrCast(@alignCast(ctx.?));
            }

            fn release(ctx: ?*anyopaque) void {
                const self = cast(ctx);
                if (self.click) |*listener| listener.deinit();
                if (self.hover) |*listener| listener.deinit();
                self.allocator.free(self.ranges);
                self.indices.release();
                self.layout.deinit();
                self.allocator.destroy(self);
            }

            fn dispatch(ctx: ?*anyopaque, event: input.MouseEvent, phase: Phase, _: ?p.Hitbox, pointer: *p.WindowPointer) void {
                const self = cast(ctx);
                self.handle(event, phase, pointer) catch |err| self.window.interactions.report(err);
            }

            fn handle(self: *@This(), event: input.MouseEvent, phase: Phase, pointer: *p.WindowPointer) !void {
                const indices = self.indices;
                switch (event) {
                    .mouse_down => |down| {
                        if (self.click == null or phase != .bubble or down.button != .left or !self.hitbox.isHovered(pointer)) return;
                        const index = inside(self.layout, down.position) orelse return;
                        indices.down = index;
                        pointer.refresh();
                    },
                    .mouse_up => |up| {
                        const click = self.click orelse return;
                        if (up.button != .left) return;
                        if (phase == .capture) {
                            self.captured = indices.down;
                            indices.down = null;
                            if (self.captured != null) pointer.refresh();
                            return;
                        }
                        const start = self.captured orelse return;
                        self.captured = null;
                        if (!self.hitbox.isHovered(pointer)) return;
                        const end = inside(self.layout, up.position) orelse return;
                        for (self.ranges, 0..) |range, i| {
                            if (contains(range, start) and contains(range, end)) try click.call(.{ i, self.window, self.cx });
                        }
                    },
                    .mouse_move => |movement| {
                        if (phase != .bubble) return;
                        const index = if (self.hitbox.isHovered(pointer)) inside(self.layout, movement.position) else null;
                        if (index == indices.hovered) return;
                        indices.hovered = index;
                        defer self.cx.notify(self.view);
                        if (self.hover) |callback| try callback.call(.{ index, movement.*, self.window, self.cx });
                    },
                    else => {},
                }
            }
        };

        const TipBuilder = struct {
            listener: TooltipBuilder,
            layout: api.TextLayout,
            indices: *Indices,

            pub fn deinit(self: *@This()) void {
                self.listener.deinit();
                self.layout.deinit();
                self.indices.release();
            }
            pub fn isHovered(self: *@This(), _: *W, position: Point) bool {
                return self.indices.down == null and inside(self.layout, position) != null;
            }
            pub fn call(self: *@This(), window: *W, cx: *App) !?div.TooltipContent {
                const index = inside(self.layout, window.pointer.mousePosition()) orelse return null;
                const view = try self.listener.call(.{ index, window, cx }) orelse return null;
                return .{ .view = view, .hoverable = false };
            }
        };

        const Paint = struct {
            element_ptr: *Self,
            hitbox: p.Hitbox,
            cx: *App,

            pub fn call(self: *@This(), slot: *?State, window: *W) !void {
                if (slot.* == null) slot.* = .{};
                const state = &slot.*.?;
                const item = self.element_ptr;
                const a = item.styled.allocator;
                const indices = try state.get(a);
                const layout = item.styled.layout();
                if (item.click_listener != null) {
                    if (inside(layout, window.pointer.mousePosition())) |index| {
                        for (item.ranges) |range| {
                            if (contains(range, index)) {
                                try window.pointer.setCursorStyle(.pointing_hand, self.hitbox);
                                break;
                            }
                        }
                    }
                }
                {
                    const capture = try a.create(Capture);
                    capture.* = .{
                        .allocator = a,
                        .window = window,
                        .cx = self.cx,
                        .view = window.currentView(),
                        .layout = layout.clone(),
                        .indices = indices.retain(),
                        .hitbox = self.hitbox,
                        .ranges = item.ranges,
                        .click = item.click_listener,
                        .hover = item.hover_listener,
                    };
                    errdefer {
                        capture.layout.deinit();
                        capture.indices.release();
                        a.destroy(capture);
                    }
                    try window.pointer.onMouseEvent(.{ .context = capture, .call = Capture.dispatch, .release = Capture.release });
                    item.click_listener = null;
                    item.hover_listener = null;
                    item.ranges = &.{};
                }
                if (item.tooltip_builder) |builder| {
                    var tip = TipBuilder{ .listener = builder, .layout = layout.clone(), .indices = indices.retain() };
                    errdefer {
                        tip.layout.deinit();
                        tip.indices.release();
                    }
                    const tooltip_state = if (state.tooltip) |*v| v else return error.NotPrepainted;
                    try tooltip_state.register(window, self.cx, self.hitbox, tip, .{});
                    item.tooltip_builder = null;
                }
                try layout.paint(window);
            }
        };

        pub fn paint(self: *Self, global: ?*const GlobalId, _: ?*const Inspector, _: Bounds, _: *void, hitbox: *p.Hitbox, window: *W, cx: *App) !void {
            var capture = Paint{ .element_ptr = self, .hitbox = hitbox.*, .cx = cx };
            try Methods.withElementStateMut(window, State, global orelse return error.MissingElementId, &capture);
        }
    };
}
