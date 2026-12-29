//! Tooltip ownership and deadlines are tied to the element, independently
//! of the current pointer record. Only the frame overlay holds a view after
//! owner removal. No timers retain disappeared owners.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Timestamp = std.Io.Timestamp;
const App = @import("../app.zig").App;
const input = @import("../interactive.zig");
const p = @import("../window_pointer.zig");
const g = @import("../geometry.zig");
const Phase = @import("../key_dispatch.zig").DispatchPhase;
const entity = @import("../entity.zig");
const common = @import("../element/common.zig");
const Rect = g.Bounds(g.Pixels);

pub const default_tooltip_show_delay_ns: u64 = 500 * std.time.ns_per_ms;
const hide_delay_ns: u64 = 500 * std.time.ns_per_ms;

pub const TooltipOptions = struct {
    show_delay_ns: u64 = default_tooltip_show_delay_ns,
};

pub const TooltipContent = struct {
    view: p.AnyTooltip,
    hoverable: bool = false,
    pub fn deinit(self: *TooltipContent) void {
        if (self.view.release) |release| release(self.view.context);
    }
};

/// Adapt a tip descriptor or a retained view. Optional values can decline
/// presentation, for example when the pointer is over a non-link text run.
pub fn contentFor(comptime W: type, result: anytype, cx: *App, hoverable: bool) !?TooltipContent {
    const T = @TypeOf(result);
    if (T == @TypeOf(null)) return null;
    const value = if (@typeInfo(T) == .optional) result orelse return null else result;
    if (@TypeOf(value) == TooltipContent) return value;
    const view = if (@TypeOf(value) == p.AnyTooltip) value else try @import("overlay.zig").tooltip(W, value, cx);
    return .{ .view = view, .hoverable = hoverable };
}

pub const Status = enum { hidden, waiting_for_show, visible, waiting_for_hide };

fn currentTime(pointer: *const p.WindowPointer) Timestamp {
    return .{ .nanoseconds = pointer.hooks.now_ns(pointer.hooks.context) };
}

/// A sorted intrusive queue. Poll on the window's UI thread using the
/// monotonic time base supplied to WindowPointer.Hooks.now_ns.
pub fn Timers(comptime W: type) type {
    return struct {
        const Self = @This();
        const State = Tooltip(W).State;
        head: ?*State = null,

        pub fn deinit(self: *Self) void {
            while (self.head) |state| state.clear();
        }

        pub fn next(self: *const Self) ?Timestamp {
            return if (self.head) |head| head.deadline else null;
        }

        pub fn poll(self: *Self, window: *W, cx: *App, now: Timestamp) !void {
            while (self.head) |state| {
                if (state.deadline.nanoseconds > now.nanoseconds) break;
                state.cancel();
                state.retain();
                defer state.release();
                switch (state.status) {
                    .waiting_for_show => {
                        state.status = .hidden;
                        if (state.hovered(window, true)) _ = try state.show(window, cx, false);
                    },
                    .waiting_for_hide => {
                        state.clear();
                        window.pointer.refresh();
                    },
                    else => unreachable,
                }
            }
        }
    };
}

/// Store one instance in per-element state. Register a fresh builder during
/// paint and supply up-to-date clipped bounds during prepaint. Registration
/// takes ownership on success and calls deinit() on an owned builder object.
pub fn Tooltip(comptime W: type) type {
    return struct {
        const Self = @This();
        state: *State,

        const Builder = struct {
            context: *anyopaque,
            build: *const fn (*anyopaque, *W, *App) anyerror!?TooltipContent,
            hovered: *const fn (*anyopaque, *W, g.Point(g.Pixels)) bool,
            destroy: *const fn (*anyopaque, Allocator) void,
        };

        fn Concrete(comptime T: type, comptime function: anytype) type {
            const value_type = if (@typeInfo(T) == .@"fn") void else T;
            const C = if (@typeInfo(T) == .pointer) @typeInfo(T).pointer.child else T;
            return struct {
                value: value_type,
                refs: usize = 1,
                allocator: Allocator,
                const Box = @This();
                fn cast(raw: *anyopaque) *Box {
                    return @ptrCast(@alignCast(raw));
                }
                fn build(raw: *anyopaque, w: *W, cx: *App) anyerror!?TooltipContent {
                    // The builder can synchronously redraw or remove its owner.
                    // Keep its captures alive until the invocation returns.
                    const box = cast(raw);
                    box.refs += 1;
                    defer destroy(raw, box.allocator);
                    const f = switch (@typeInfo(T)) {
                        .@"fn" => function,
                        .pointer => cast(raw).value,
                        else => &cast(raw).value,
                    };
                    const output = try common.unwrap(entity.invoke(f, .{ w, cx }));
                    return contentFor(W, output, cx, false);
                }
                fn hovered(raw: *anyopaque, w: *W, position: g.Point(g.Pixels)) bool {
                    if (comptime std.meta.hasFn(C, "isHovered")) {
                        const box = cast(raw);
                        box.refs += 1;
                        defer destroy(raw, box.allocator);
                        return box.value.isHovered(w, position);
                    }
                    return true;
                }
                fn destroy(raw: *anyopaque, a: Allocator) void {
                    const box = cast(raw);
                    box.refs -= 1;
                    if (box.refs != 0) return;
                    common.drop(a, &box.value);
                    a.destroy(box);
                }
            };
        }

        const State = struct {
            allocator: Allocator,
            refs: usize = 1,
            alive: bool = true,
            status: Status = .hidden,
            long_press: bool = false,
            previous: ?*State = null,
            next: ?*State = null,
            timers: ?*Timers(W) = null,
            deadline: Timestamp = undefined,
            clipped: Rect = .{},
            hitbox: ?p.Hitbox = null,
            tooltip_id: ?p.TooltipId = null,
            overlay: ?*Overlay = null,
            builder: ?Builder = null,
            options: TooltipOptions = .{},
            window: *W = undefined,
            cx: *App = undefined,
            view_id: entity.EntityId = undefined,

            fn retain(self: *State) void {
                self.refs = std.math.add(usize, self.refs, 1) catch @panic("tooltip reference overflow");
            }
            fn release(self: *State) void {
                self.refs -= 1;
                if (self.refs == 0) self.allocator.destroy(self);
            }

            fn cancel(self: *State) void {
                const timers = self.timers orelse return;
                if (self.previous) |prev| prev.next = self.next else timers.head = self.next;
                if (self.next) |next| next.previous = self.previous;
                self.next = null;
                self.previous = null;
                self.timers = null;
            }

            fn schedule(self: *State, target_status: Status, delay_ns: u64) void {
                self.cancel();
                const pointer = &self.window.pointer;
                const timers = &self.window.interactions.tooltips;
                self.status = target_status;
                self.deadline = .{ .nanoseconds = currentTime(pointer).nanoseconds + delay_ns };
                self.timers = timers;
                var link = &timers.head;
                while (link.*) |other| {
                    if (other.deadline.nanoseconds > self.deadline.nanoseconds) break;
                    self.previous = other;
                    link = &other.next;
                }
                self.next = link.*;
                if (self.next) |next| next.previous = self;
                link.* = self;
                if (pointer.hooks.request_next_frame) |request| request(pointer.hooks.context);
            }

            fn clear(self: *State) void {
                self.cancel();
                self.status = .hidden;
                self.long_press = false;
                if (self.overlay) |view| {
                    self.overlay = null;
                    view.release();
                }
            }

            fn hovered(self: *State, window: *W, during_prepaint: bool) bool {
                if (!self.alive) return false;
                const source = self.hitbox orelse return false;
                const builder = self.builder orelse return false;
                const pointer = &window.pointer;
                const pos = pointer.mousePosition();
                if (during_prepaint) {
                    if (pointer.lastInputWasKeyboard() or !self.clipped.contains(pos)) return false;
                } else if (!source.isHovered(pointer)) return false;
                return builder.hovered(builder.context, window, pos);
            }

            fn show(self: *State, window: *W, cx: *App, long_press: bool) !bool {
                const builder = self.builder orelse return false;
                self.clear();
                var content = (try builder.build(builder.context, window, cx)) orelse {
                    window.pointer.refresh();
                    return false;
                };
                errdefer content.deinit();
                if (!self.alive) {
                    content.deinit();
                    return false;
                }
                const overlay = try self.allocator.create(Overlay);
                self.retain();
                overlay.* = .{ .state = self, .content = content, .position = window.pointer.mousePosition() };
                self.overlay = overlay;
                self.status = .visible;
                self.long_press = long_press;
                window.pointer.refresh();
                return true;
            }

            fn onMouse(raw: ?*anyopaque, event: input.MouseEvent, phase: Phase, _: ?p.Hitbox, pointer: *p.WindowPointer) void {
                const self: *State = @ptrCast(@alignCast(raw.?));
                if (!self.alive) return;
                const over_tip = if (self.tooltip_id) |id| id.isHovered(pointer) else false;
                switch (event) {
                    .mouse_move => switch (self.status) {
                        .hidden => if (phase == .bubble and self.hovered(self.window, false)) {
                            self.schedule(.waiting_for_show, self.options.show_delay_ns);
                        },
                        .waiting_for_show => if (!self.hovered(self.window, false)) {
                            self.clear();
                        },
                        .visible => if (phase == .capture and !self.hovered(self.window, false) and (!self.overlay.?.content.hoverable or !over_tip)) {
                            self.cx.notify(self.view_id);
                        },
                        .waiting_for_hide => if (phase == .capture and (self.hovered(self.window, false) or over_tip)) {
                            self.cx.notify(self.view_id);
                        },
                    },
                    .mouse_down, .scroll => {
                        if (event == .scroll and self.status == .waiting_for_show) {
                            self.clear();
                        } else if (!over_tip and self.status == .visible and !self.overlay.?.content.hoverable) {
                            self.clear();
                            pointer.refresh();
                        }
                    },
                    .long_press => |press| {
                        if (phase != .bubble) return;
                        switch (press.phase) {
                            .started => if (!pointer.defaultPrevented() and self.hovered(self.window, false)) {
                                const shown = self.show(self.window, self.cx, true) catch |err| {
                                    self.window.interactions.report(err);
                                    return;
                                };
                                if (shown) {
                                    pointer.preventDefault();
                                    pointer.stopPropagation();
                                }
                            },
                            .ended, .cancelled => if (self.long_press) {
                                self.clear();
                                pointer.refresh();
                                pointer.stopPropagation();
                            },
                            .moved => {},
                        }
                    },
                    else => {},
                }
            }
            fn releaseMouse(raw: ?*anyopaque) void {
                const self: *State = @ptrCast(@alignCast(raw.?));
                self.release();
            }
        };

        // A pointer frame can outlive the owning element. Retain the concrete
        // view until both the frame and owner have released it.
        const Overlay = struct {
            refs: usize = 1,
            state: *State,
            content: TooltipContent,
            position: g.Point(g.Pixels),

            fn release(self: *Overlay) void {
                self.refs -= 1;
                if (self.refs != 0) return;
                const a = self.state.allocator;
                self.content.deinit();
                self.state.release();
                a.destroy(self);
            }
            fn cast(raw: ?*anyopaque) *Overlay {
                return @ptrCast(@alignCast(raw.?));
            }
            fn drop(raw: ?*anyopaque) void {
                cast(raw).release();
            }
            fn layout(raw: ?*anyopaque, pointer: *p.WindowPointer) g.Size(g.Pixels) {
                const tip = cast(raw).content.view;
                return if (tip.layout) |measure| measure(tip.context, pointer) else tip.size;
            }
            fn paint(raw: ?*anyopaque, rect: Rect, pointer: *p.WindowPointer) void {
                const tip = cast(raw).content.view;
                if (tip.paint) |callback| callback(tip.context, rect, pointer);
            }
            fn prepaint(raw: ?*anyopaque, rect: Rect, pointer: *p.WindowPointer) void {
                const tip = cast(raw).content.view;
                if (tip.prepaint) |callback| callback(tip.context, rect, pointer);
            }
            fn visible(raw: ?*anyopaque, rect: Rect, pointer: *p.WindowPointer) bool {
                const self = cast(raw);
                const state = self.state;
                if (!state.alive or state.overlay != self) return false;
                if (state.long_press) return true;
                const view = self.content.view;
                if (!view.check_visible_and_update(view.context, rect, pointer)) {
                    state.clear();
                    return false;
                }
                const over = state.hovered(state.window, true) or (self.content.hoverable and rect.contains(pointer.mousePosition()));
                if (over) {
                    state.cancel();
                    state.status = .visible;
                } else if (!self.content.hoverable) {
                    state.clear();
                    pointer.refresh();
                    return false;
                } else if (state.status != .waiting_for_hide) {
                    state.schedule(.waiting_for_hide, hide_delay_ns);
                }
                return true;
            }
        };

        pub fn init(a: Allocator) !Self {
            const state = try a.create(State);
            state.* = .{ .allocator = a };
            return .{ .state = state };
        }

        pub fn deinit(self: *Self) void {
            const state = self.state;
            state.alive = false;
            state.clear();
            if (state.builder) |builder| builder.destroy(builder.context, state.allocator);
            state.builder = null;
            state.release();
            self.* = undefined;
        }

        pub fn status(self: Self) Status {
            return self.state.status;
        }

        pub fn prepaint(self: *Self, window: *W, clipped: Rect) !?p.TooltipId {
            const state = self.state;
            state.clipped = clipped;
            state.tooltip_id = null;
            const overlay = state.overlay orelse return null;
            overlay.refs += 1;
            errdefer overlay.release();
            state.tooltip_id = try window.pointer.setTooltip(.{
                .context = overlay,
                .mouse_position = overlay.position,
                .layout = Overlay.layout,
                .check_visible_and_update = Overlay.visible,
                .prepaint = Overlay.prepaint,
                .paint = Overlay.paint,
                .release = Overlay.drop,
            });
            return state.tooltip_id;
        }

        pub fn register(self: *Self, window: *W, cx: *App, hitbox: p.Hitbox, builder: anytype, options: TooltipOptions) !void {
            const T = @TypeOf(builder);
            const function = @typeInfo(T) == .@"fn";
            const Box = Concrete(T, if (function) builder else {});
            const state = self.state;
            const a = state.allocator;
            const box = try a.create(Box);
            errdefer a.destroy(box);
            box.* = .{ .value = if (function) {} else builder, .allocator = a };
            try window.pointer.onMouseEvent(.{ .context = state, .call = State.onMouse, .release = State.releaseMouse });
            state.retain();
            if (state.builder) |old| old.destroy(old.context, a);
            state.builder = .{ .context = box, .build = Box.build, .hovered = Box.hovered, .destroy = Box.destroy };
            state.window = window;
            state.cx = cx;
            state.hitbox = hitbox;
            state.options = options;
            state.view_id = window.currentView();
        }
    };
}
