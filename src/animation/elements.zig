//! Element wrappers, animation chains and spring playback. Zig rewrite of
//! crates/gpui/src/elements/animation.rs under Apache-2.0, upstream
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Instant = std.Io.Timestamp;
const App = @import("../app.zig").App;
const elements = @import("../element.zig");
const common = @import("../element/common.zig");
const invoke = @import("../entity.zig").invoke;
const g = @import("../geometry.zig");
const Bounds = g.Bounds(g.Pixels);
const GlobalId = elements.GlobalElementId;
const runtime = @import("runtime.zig");
const timeline = @import("timeline.zig");
const time = @import("time.zig");
const spring = @import("../spring.zig");
const Animation = timeline.Animation;

const Chain = union(enum) {
    single: Animation,
    many: struct { items: []Animation, allocator: Allocator },

    fn init(a: Allocator, values: []const Animation) !Chain {
        switch (values.len) {
            1 => return .{ .single = values[0].clone() },
            else => {
                const items = try a.alloc(Animation, values.len);
                for (items, values) |*item, value| item.* = value.clone();
                return .{ .many = .{ .items = items, .allocator = a } };
            },
        }
    }

    fn slice(self: *const Chain) []const Animation {
        return switch (self.*) {
            .single => |*item| item[0..1],
            .many => |many| many.items,
        };
    }

    pub fn deinit(self: *Chain) void {
        switch (self.*) {
            .single => |*item| item.deinit(),
            .many => |many| {
                for (many.items) |*item| item.deinit();
                many.allocator.free(many.items);
            },
        }
    }
};

// Keep state types independent of the closure, element and chain length.
// They are keyed solely by global element identity and kind of animation.
const AnimationState = struct {
    start: Instant,
    animation_ix: usize = 0,
    mount: runtime.Mount = .{},

    pub fn deinit(self: *AnimationState) void {
        self.mount.deinit();
    }
};

const SpringElementState = struct {
    physics: spring.SpringElementState,
    updated_at: Instant,
    mount: runtime.Mount = .{},

    pub fn deinit(self: *SpringElementState) void {
        self.mount.deinit();
    }
};

fn Stored(comptime F: type) type {
    return if (@typeInfo(F) == .@"fn") *const F else F;
}

pub fn AnimationElement(comptime W: type, comptime E: type, comptime F: type) type {
    return Animated(W, E, Stored(F), Animation);
}

pub fn AnimationsElement(comptime W: type, comptime E: type, comptime F: type) type {
    return Animated(W, E, Stored(F), Chain);
}

pub fn SpringAnimationElement(comptime W: type, comptime E: type, comptime S: type, comptime F: type) type {
    return Animated(W, E, Stored(F), S);
}

/// Consumes element, animation and animator. A pointer animator is borrowed.
/// The animator consumes the original element, including on a fallible return.
pub fn withAnimation(comptime W: type, element: anytype, key: anytype, animation: Animation, animator: anytype) AnimationElement(W, @TypeOf(element), @TypeOf(animator)) {
    return .{ .identity = .from(key), .element = element, .motion = animation, .animator = animator };
}

/// Snapshot the chain, including retained easings. Takes element and animator
/// on success. The callback receives (element, animation_index, eased_delta).
pub fn withAnimations(comptime W: type, a: Allocator, element: anytype, key: anytype, animations: []const Animation, animator: anytype) !AnimationsElement(W, @TypeOf(element), @TypeOf(animator)) {
    return .{ .identity = .from(key), .element = element, .motion = try Chain.init(a, animations), .animator = animator };
}

/// Consumes the element, typed spring target and one-shot animator.
pub fn withSpring(comptime W: type, element: anytype, key: anytype, animation: anytype, animator: anytype) SpringAnimationElement(W, @TypeOf(element), @TypeOf(animation), @TypeOf(animator)) {
    return .{
        .identity = .from(key),
        .element = element,
        .motion = animation,
        .animator = animator,
    };
}

const single = withAnimation;
const chain = withAnimations;
const physical = withSpring;

/// Mixin for an element or component. Re-export these three functions as
/// methods on its type, or use the free functions with an explicit Window.
pub fn AnimationExt(comptime W: type, comptime E: type) type {
    return struct {
        pub fn withAnimation(self: E, key: anytype, animation: Animation, animator: anytype) AnimationElement(W, E, @TypeOf(animator)) {
            return single(W, self, key, animation, animator);
        }
        pub fn withAnimations(self: E, a: Allocator, key: anytype, animations: []const Animation, animator: anytype) !AnimationsElement(W, E, @TypeOf(animator)) {
            return chain(W, a, self, key, animations, animator);
        }
        pub fn withSpring(self: E, key: anytype, animation: anytype, animator: anytype) SpringAnimationElement(W, E, @TypeOf(animation), @TypeOf(animator)) {
            return physical(W, self, key, animation, animator);
        }
    };
}

fn Animated(comptime W: type, comptime E: type, comptime F: type, comptime Motion: type) type {
    const UI = elements.Elements(W);
    const AnyElement = UI.AnyElement;
    const Request = UI.LayoutRequest(AnyElement);
    const Inspector = ?*const UI.InspectorElementId;
    const is_spring = Motion != Animation and Motion != Chain;
    const State = if (is_spring) SpringElementState else AnimationState;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = AnyElement;
        pub const PrepaintState = void;
        pub const child = UI.ParentElement(Self).child;
        pub const children = UI.ParentElement(Self).children;
        identity: elements.ElementId,
        element: ?E,
        motion: Motion,
        animator: F,

        pub fn deinit(self: *Self, a: Allocator) void {
            common.drop(a, &self.element);
            common.drop(a, &self.animator);
            common.drop(a, &self.motion);
            self.* = undefined;
        }

        pub fn id(self: *const Self) ?elements.ElementId {
            return self.identity;
        }

        pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
            return null;
        }

        /// A consumed parent ignores new children and releases their handles.
        pub fn extend(self: *Self, children_to_add: []const AnyElement) !void {
            if (self.element) |*inner| return common.unwrap(inner.extend(children_to_add));
            for (children_to_add) |item| {
                var owned = item;
                owned.deinit();
            }
        }

        pub fn mapElement(self: Self, mapper: anytype) Self {
            var result = self;
            if (self.element) |inner| result.element = invoke(mapper, .{inner});
            return result;
        }

        const Layout = struct {
            wrapper: *Self,
            cx: *App,

            pub fn call(context: *@This(), slot: *?State, window: *W) anyerror!Request {
                const self = context.wrapper;
                const cx = context.cx;
                const clock = try runtime.Runtime.ensure(cx);
                const now = clock.now();
                if (slot.* == null or slot.*.?.mount.runtime == null) {
                    if (is_spring) {
                        slot.* = .{ .physics = .init(self.motion), .updated_at = now };
                    } else slot.* = .{ .start = now };
                    slot.*.?.mount.attach(clock, window);
                }
                const state = &slot.*.?;
                var body = if (is_spring)
                    try self.animateSpring(state, now, clock.options, window)
                else
                    try self.animate(state, now, clock.options, window, cx);
                errdefer body.deinit();
                return .{ .layout_id = try body.requestLayout(window, cx), .state = body };
            }
        };

        fn transform(self: *Self, args: anytype) !AnyElement {
            const element = self.element orelse return error.AnimationAlreadyRendered;
            self.element = null;
            const f = if (@typeInfo(F) == .pointer) self.animator else &self.animator;
            const transformed: E = try common.unwrap(invoke(f, .{element} ++ args));
            return UI.intoAnyElement(transformed);
        }

        fn animate(self: *Self, state: *AnimationState, now: Instant, options: timeline.Options, window: *W, cx: *App) !AnyElement {
            const items = if (Motion == Animation) @as([]const Animation, (&self.motion)[0..1]) else self.motion.slice();
            const last = items.len - 1;
            if (!options.reduce_motion) state.animation_ix = @min(state.animation_ix, last);
            const index = if (options.reduce_motion) last else state.animation_ix;
            const animation = &items[index];
            const frame = animation.frame(state.start, now, options);
            const value = animation.easing.sample(frame.delta);
            if (!std.math.isFinite(value)) return error.NonFiniteAnimatedValue;
            var body = if (Motion == Animation) try self.transform(.{value}) else try self.transform(.{ index, value });
            errdefer body.deinit();
            switch (frame.next) {
                .done => if (animation.oneshot and index < last) {
                    try runtime.requestFrame(window);
                    state.start = now;
                    state.animation_ix += 1;
                    state.mount.cancel();
                },
                .immediate => try runtime.requestFrame(window),
                .at => |deadline| try state.mount.renderAt(deadline, window, cx),
            }
            return body;
        }

        fn animateSpring(self: *Self, state: *SpringElementState, now: Instant, options: timeline.Options, window: *W) !AnyElement {
            const elapsed = time.seconds(time.since(now, state.updated_at));
            state.updated_at = now;
            const done = state.physics.update(self.motion, elapsed, options.reduce_motion);
            var body = try self.transform(.{self.motion.resolve(state.physics.spring.position)});
            errdefer body.deinit();
            if (!done) try runtime.requestFrame(window);
            return body;
        }

        pub fn requestLayout(self: *Self, global: ?*const GlobalId, _: Inspector, window: *W, cx: *App) anyerror!Request {
            if (self.element == null) return error.AnimationAlreadyRendered;
            if (Motion == Chain and self.motion.slice().len == 0) {
                const inner = self.element.?;
                self.element = null;
                var body = try UI.intoAnyElement(inner);
                errdefer body.deinit();
                return .{ .layout_id = try body.requestLayout(window, cx), .state = body };
            }
            var layout = Layout{ .wrapper = self, .cx = cx };
            return window.withElementStateMut(State, global orelse return error.MissingAnimationId, &layout);
        }

        pub fn prepaint(_: *Self, _: ?*const GlobalId, _: Inspector, _: Bounds, body: *AnyElement, window: *W, cx: *App) !void {
            var focused = try body.prepaint(window, cx);
            if (focused) |*handle| handle.deinit();
        }

        pub fn paint(_: *Self, _: ?*const GlobalId, _: Inspector, _: Bounds, body: *AnyElement, _: *void, window: *W, cx: *App) !void {
            try body.paint(window, cx);
        }
    };
}
