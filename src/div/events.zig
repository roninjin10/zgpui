//! Paint installs reference-counted listener bundles, separate from the
//! element arena. Both pointer snapshots and keyboard records may survive a
//! redraw or run a callback that publishes a new frame.
//! Zig rewrite of crates/gpui/src/elements/interactivity.rs under Apache-2.0.
const std = @import("std");
const Allocator = std.mem.Allocator;
const input = @import("../interactive.zig");
const g = @import("../geometry.zig");
const App = @import("../app.zig").App;
const entity = @import("../entity.zig");
const focus = @import("../focus.zig");
const key = @import("../key_dispatch.zig");
const KeyContext = @import("../keymap.zig").KeyContext;
const action = @import("../action.zig");
const styles = @import("../style.zig");
const p = @import("../window_pointer.zig");
const scroll = @import("scroll.zig");
const context = @import("context.zig");
const cb = @import("callback.zig");
const Callback = cb.Callback;
const common = @import("../element/common.zig");
const invoke = entity.invoke;
const Phase = key.DispatchPhase;
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const Pointer = p.WindowPointer;
const Patch = styles.StyleRefinement;

pub const HoverListenerMode = enum {
    input_modality_aware,
    input_modality_independent,
    pub const default: HoverListenerMode = .input_modality_aware;

    pub fn isHovered(self: HoverListenerMode, box: p.Hitbox, pointer: *Pointer) bool {
        return switch (self) {
            .input_modality_aware => box.isHovered(pointer),
            .input_modality_independent => box.id.isHoveredIgnoringLastInput(pointer),
        };
    }
};

pub const ElementClickedState = struct {
    group: bool = false,
    element: bool = false,
    pub fn isClicked(self: ElementClickedState) bool {
        return self.group or self.element;
    }
};
// Permit on then off during scrolling, but stop a hover rule that moves
// its own hitbox from triggering layout forever under a resting pointer.
const HoverBudget = struct {
    round: usize = 0,
    changes: u8 = 0,

    fn allow(self: *HoverBudget, round: usize) bool {
        if (self.round != round) self.* = .{ .round = round };
        if (self.changes == 2) return false;
        self.changes += 1;
        return true;
    }
};

pub const ElementHoverState = struct { group: bool = false, element: bool = false };

/// Kept across redraws when an identified element participates in events.
pub const Persistent = struct {
    allocator: Allocator,
    refs: usize = 1,
    clicked: ElementClickedState = .{},
    hover: ElementHoverState = .{},
    element_round: HoverBudget = .{},
    group_round: HoverBudget = .{},
    was_hovered: bool = false,
    clicks: p.ClickState = .{},

    pub fn init(a: Allocator) !*Persistent {
        const self = try a.create(Persistent);
        self.* = .{ .allocator = a };
        return self;
    }
    pub fn retain(self: *Persistent) *Persistent {
        self.refs += 1;
        return self;
    }
    pub fn release(self: *Persistent) void {
        self.refs -= 1;
        if (self.refs == 0) self.allocator.destroy(self);
    }
    pub fn cancelMouse(self: *Persistent) void {
        self.clicked = .{};
        self.clicks.pending_mouse_down = null;
    }
};

pub fn DragMoveEvent(comptime T: type) type {
    return struct {
        event: input.MouseMoveEvent,
        bounds: Bounds,
        value: p.DragValue,
        pub fn drag(self: @This(), _: *App) *const T {
            return self.value.get(T).?;
        }
        pub fn draggedItem(self: @This()) p.DragValue {
            return self.value;
        }
    };
}

/// A drag view renders independently of the frame that started it.
pub const DragVisual = struct {
    view: ?p.DragView = null,
    prepaint: ?*const fn (p.DragValue, Point, *Pointer) void = null,
    paint: ?*const fn (p.DragValue, Point, *Pointer) void = null,
};

pub const Filter = enum { inside, outside, anywhere, scroll, exit, drag };

pub fn Bindings(comptime W: type) type {
    return struct {
        const Self = @This();
        const Mouse = struct {
            tag: std.meta.Tag(input.MouseEvent),
            phase: Phase,
            button: ?input.MouseButton,
            filter: Filter,
            listener: Callback(struct { input.MouseEvent, p.Hitbox, *W, *App }, void),
            pub fn deinit(self: *@This()) void {
                self.listener.deinit();
            }
        };
        const Keyboard = struct {
            tag: std.meta.Tag(input.KeyEvent),
            phase: Phase,
            listener: Callback(struct { input.KeyEvent, *W, *App }, void),
            pub fn deinit(self: *@This()) void {
                self.listener.deinit();
            }
        };
        const Action = struct {
            definition: *const action.Definition,
            phase: Phase,
            parent: *Self,
            release_storage: *const fn (*@This()) void,
            listener: Callback(struct { *const action.Action, *W, *App }, void),
            boxed: ?action.Action = null,
            pub fn deinit(self: *@This()) void {
                self.listener.deinit();
                if (self.boxed) |boxed| boxed.deinit(self.parent.allocator);
                self.release_storage(self);
            }
            fn onEvent(raw: ?*anyopaque, value: action.Action, phase: Phase, propagation: *key.Propagation) void {
                const item: *@This() = @ptrCast(@alignCast(raw.?));
                if (item.phase != phase) {
                    if (item.phase == .capture) propagation.propagate();
                    return;
                }
                const self = item.parent;
                const pointer = &self.window.pointer;
                const outer = self.cx.active_propagation;
                defer self.cx.active_propagation = outer;
                self.cx.active_propagation = &pointer.propagating;
                pointer.propagating = propagation.active;
                const actual = if (item.boxed) |*v| v else &value;
                const profile = comptime std.meta.hasFn(W, "beginActionProfile");
                const started = profile and self.window.beginActionProfile(value);
                defer if (profile and started) self.window.endActionProfile();
                item.listener.call(.{ actual, self.window, self.cx }) catch |err| self.window.interactions.report(err);
                propagation.active = pointer.propagating;
            }
            fn releaseAction(raw: ?*anyopaque) void {
                const item: *@This() = @ptrCast(@alignCast(raw.?));
                item.parent.release();
            }
        };
        const Click = Callback(struct { *const input.ClickEvent, *W, *App }, void);
        const Hover = Callback(struct { bool, *W, *App }, void);
        const Drop = struct {
            token: entity.TypeId,
            listener: Callback(struct { p.DragValue, *W, *App }, void),
            pub fn deinit(self: *@This()) void {
                self.listener.deinit();
            }
        };
        const Drag = struct {
            value: p.DragValue,
            render: Callback(struct { p.DragValue, Point, *W, *App }, DragVisual),
            external: ?Callback(struct { p.DragValue, *W, *App }, ?input.ExternalDragPayload) = null,
            used: bool = false,
            pub fn deinit(self: *@This()) void {
                self.value.deinit();
                self.render.deinit();
                if (self.external) |*listener| listener.deinit();
            }
        };
        pub const DragStyle = struct {
            token: entity.TypeId,
            build: Callback(struct { p.DragValue, *W, *App }, Patch),
            pub fn deinit(self: *@This()) void {
                self.build.deinit();
            }
        };
        const Predicate = Callback(struct { p.DragValue, *W, *App }, bool);

        allocator: Allocator,
        refs: usize = 1,
        release_storage: ?*const fn (*Self) void = null,
        // Bindings stay at a stable address even after the frame is gone.
        // The first mouse and click registrations need no separate lists.
        first_mouse: [1]Mouse = undefined,
        mouse: std.ArrayList(Mouse) = .empty,
        keys: std.ArrayList(Keyboard) = .empty,
        actions: std.ArrayList(*Action) = .empty,
        first_click: [1]Click = undefined,
        clicks: std.ArrayList(Click) = .empty,
        aux_clicks: std.ArrayList(Click) = .empty,
        drops: std.ArrayList(Drop) = .empty,
        drag_styles: std.ArrayList(DragStyle) = .empty,
        drag: ?Drag = null,
        can_drop: ?Predicate = null,
        hover: ?Hover = null,
        hover_mode: HoverListenerMode = .default,
        key_context: ?KeyContext = null,

        // Installed at paint. No pointers into the frame arena.
        window: *W = undefined,
        cx: *App = undefined,
        current_view: entity.EntityId = undefined,
        focus_handle: ?focus.FocusHandle = null,
        hover_group: ?context.GroupHitbox = null,
        active_group: ?context.GroupHitbox = null,
        style_hover: ElementHoverState = .{},
        layout_hover: ElementHoverState = .{},
        hover_style: bool = false,
        cursor: ?styles.CursorStyle = null,
        active: ?*Persistent = null,
        scroll_handle: ?scroll.ScrollHandle = null,
        settings: scroll.ScrollSettings = undefined,
        hitbox: ?p.Hitbox = null,
        focused: bool = false,

        pub fn init(a: Allocator) !*Self {
            const self = try a.create(Self);
            self.* = .{ .allocator = a };
            return self;
        }

        fn retain(self: *Self) *Self {
            self.refs += 1;
            return self;
        }
        pub fn release(self: *Self) void {
            self.refs -= 1;
            if (self.refs != 0) return;
            const a = self.allocator;
            if (self.mouse.items.ptr == &self.first_mouse) self.first_mouse[0].deinit() else cb.clear(a, &self.mouse);
            cb.clear(a, &self.keys);
            for (self.actions.items) |item| item.deinit();
            self.actions.deinit(a);
            if (self.clicks.items.ptr == &self.first_click) self.first_click[0].deinit() else cb.clear(a, &self.clicks);
            inline for (.{ "aux_clicks", "drops", "drag_styles" }) |name| cb.clear(a, &@field(self, name));
            inline for (.{ "drag", "can_drop", "hover", "key_context", "focus_handle", "hover_group", "active_group", "scroll_handle" }) |name| common.drop(a, &@field(self, name));
            if (self.active) |state| state.release();
            if (self.release_storage) |release_storage| release_storage(self) else a.destroy(self);
        }
        fn cast(raw: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(raw.?));
        }
        fn releaseCallback(raw: ?*anyopaque) void {
            cast(raw).release();
        }

        pub fn hasMouse(self: *const Self) bool {
            return self.mouse.items.len != 0 or self.hover != null or self.hasClicks() or self.drops.items.len != 0 or self.drag_styles.items.len != 0;
        }
        fn hasClicks(self: *const Self) bool {
            return self.clicks.items.len != 0 or self.aux_clicks.items.len != 0 or self.drag != null;
        }

        fn MouseMap(comptime tag: std.meta.Tag(input.MouseEvent)) type {
            return struct {
                fn run(f: anytype, args: anytype) anyerror!void {
                    return invoke(f, .{ @field(args[0], @tagName(tag)), args[2], args[3] });
                }
            };
        }

        // Construction of the bundle and its first listener is atomic.
        // Additional listeners use the same spill path as an empty bundle.
        pub fn initMouse(a: Allocator, comptime tag: std.meta.Tag(input.MouseEvent), phase: Phase, button: ?input.MouseButton, filter: Filter, listener: anytype) !*Self {
            const pair = try @FieldType(Mouse, "listener").initBeside(Self, a, listener, MouseMap(tag).run);
            const result = pair.owner;
            result.* = .{ .allocator = a, .release_storage = pair.release_owner };
            result.mouse = .initBuffer(&result.first_mouse);
            result.mouse.appendAssumeCapacity(.{
                .tag = tag,
                .phase = phase,
                .button = button,
                .filter = filter,
                .listener = pair.callback,
            });
            return result;
        }

        pub fn initClick(a: Allocator, listener: anytype) !*Self {
            const pair = try Click.initBeside(Self, a, listener, invoke);
            const result = pair.owner;
            result.* = .{ .allocator = a, .release_storage = pair.release_owner };
            result.clicks = .initBuffer(&result.first_click);
            result.clicks.appendAssumeCapacity(pair.callback);
            return result;
        }

        pub fn addMouse(self: *Self, comptime tag: std.meta.Tag(input.MouseEvent), phase: Phase, button: ?input.MouseButton, filter: Filter, listener: anytype) !void {
            try self.appendListener(Mouse, &self.mouse, &self.first_mouse, .{
                .tag = tag,
                .phase = phase,
                .button = button,
                .filter = filter,
                .listener = try .initMapped(self.allocator, listener, MouseMap(tag).run),
            });
        }

        pub fn addDragMove(self: *Self, comptime T: type, listener: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!void {
                    var value = (args[2].pointer.activeDragValue() orelse return).clone();
                    defer value.deinit();
                    if (!value.is(T)) return;
                    const moved = DragMoveEvent(T){ .event = args[0].mouse_move.*, .bounds = args[1].bounds, .value = value };
                    return invoke(f, .{ &moved, args[2], args[3] });
                }
            };
            try self.appendListener(Mouse, &self.mouse, &self.first_mouse, .{
                .tag = .mouse_move,
                .phase = .capture,
                .button = null,
                .filter = .drag,
                .listener = try .initMapped(self.allocator, listener, Map.run),
            });
        }

        pub fn addKey(self: *Self, comptime tag: std.meta.Tag(input.KeyEvent), phase: Phase, listener: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!void {
                    return invoke(f, .{ @field(args[0], @tagName(tag)), args[1], args[2] });
                }
            };
            try cb.append(self.allocator, &self.keys, .{ .tag = tag, .phase = phase, .listener = try .initMapped(self.allocator, listener, Map.run) });
        }

        pub fn addAction(self: *Self, comptime T: type, phase: Phase, listener: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!void {
                    return invoke(f, .{ args[0].cast(T).?, args[1], args[2] });
                }
            };
            try self.appendAction(action.definitionFor(T), phase, null, listener, Map.run);
        }

        pub fn addBoxedAction(self: *Self, boxed: action.Action, listener: anytype) !void {
            try self.appendAction(boxed.definition, .bubble, boxed, listener, invoke);
        }

        fn appendAction(self: *Self, definition: *const action.Definition, phase: Phase, boxed: ?action.Action, listener: anytype, comptime map: anytype) !void {
            // The dispatch tree retains the context address until teardown,
            // including across later registrations. Keep it beside its
            // callback so growing the pointer list cannot move either one.
            const pair = try @FieldType(Action, "listener").initBeside(Action, self.allocator, listener, map);
            const item = pair.owner;
            item.* = .{ .definition = definition, .phase = phase, .parent = self, .release_storage = pair.release_owner, .listener = pair.callback };
            errdefer item.deinit();
            if (boxed) |value| item.boxed = try value.clone(self.allocator);
            try self.actions.append(self.allocator, item);
        }

        pub fn setKeyContext(self: *Self, value: anytype) !void {
            const owned = if (@TypeOf(value) == KeyContext) try value.clone(self.allocator) else try KeyContext.parse(self.allocator, value);
            cb.replace(self.allocator, &self.key_context, owned);
        }

        fn appendListener(self: *Self, comptime T: type, list: *std.ArrayList(T), first: *[1]T, value: T) !void {
            var owned = value;
            errdefer owned.deinit();
            if (list.capacity == 0) {
                list.* = .initBuffer(first);
                list.appendAssumeCapacity(owned);
            } else if (list.items.ptr == first) {
                // Reserve both slots before transferring the first listener.
                var heap = try std.ArrayList(T).initCapacity(self.allocator, 2);
                heap.appendAssumeCapacity(first[0]);
                heap.appendAssumeCapacity(owned);
                list.* = heap;
            } else try list.append(self.allocator, owned);
        }
        pub fn addClick(self: *Self, aux: bool, listener: anytype) !void {
            if (aux) return cb.append(self.allocator, &self.aux_clicks, try Click.init(self.allocator, listener));
            try self.appendListener(Click, &self.clicks, &self.first_click, try Click.init(self.allocator, listener));
        }
        pub fn setHover(self: *Self, listener: anytype) !void {
            cb.replace(self.allocator, &self.hover, try Hover.init(self.allocator, listener));
        }
        pub fn setCanDrop(self: *Self, listener: anytype) !void {
            cb.replace(self.allocator, &self.can_drop, try Predicate.init(self.allocator, listener));
        }
        pub fn addDrop(self: *Self, comptime T: type, listener: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!void {
                    return invoke(f, .{ args[0].get(T).?, args[1], args[2] });
                }
            };
            try cb.append(self.allocator, &self.drops, .{ .token = .of(T), .listener = try .initMapped(self.allocator, listener, Map.run) });
        }
        pub fn addDragStyle(self: *Self, comptime T: type, listener: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!Patch {
                    return invoke(f, .{ Patch{}, args[0].get(T).?, args[1], args[2] });
                }
            };
            try cb.append(self.allocator, &self.drag_styles, .{ .token = .of(T), .build = try .initMapped(self.allocator, listener, Map.run) });
        }

        pub fn setDrag(self: *Self, value: anytype, listener: anytype) !void {
            const T = @TypeOf(value);
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!DragVisual {
                    const result = try common.unwrap(invoke(f, .{ args[0].get(T).?, args[1], args[2], args[3] }));
                    if (@TypeOf(result) == DragVisual) return result;
                    return .{ .view = try @import("overlay.zig").drag(W, result, args[3]) };
                }
            };
            var owned = value;
            errdefer common.drop(self.allocator, &owned);
            var render = try @FieldType(Drag, "render").initMapped(self.allocator, listener, Map.run);
            errdefer render.deinit();
            if (self.drag != null) return error.DuplicateDrag;
            const payload = try p.DragValue.init(self.allocator, owned);
            self.drag = .{ .value = payload, .render = render };
        }

        pub fn setExternal(self: *Self, comptime T: type, resolver: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!?input.ExternalDragPayload {
                    return invoke(f, .{ args[0].get(T).?, args[1], args[2] });
                }
            };
            var callback = try Callback(struct { p.DragValue, *W, *App }, ?input.ExternalDragPayload).initMapped(self.allocator, resolver, Map.run);
            errdefer callback.deinit();
            const drag = if (self.drag) |*d| d else return error.MissingDrag;
            if (!drag.value.is(T)) return error.DragTypeMismatch;
            if (drag.external != null) return error.DuplicateExternalPayload;
            drag.external = callback;
        }

        fn external(raw: ?*anyopaque, value: p.DragValue, pointer: *Pointer) anyerror!?input.ExternalDragPayload {
            const self = cast(raw);
            // The shared drag can outlive its source window.
            const current: *W = @alignCast(@fieldParentPtr("pointer", pointer));
            return self.drag.?.external.?.call(.{ value, current, self.cx });
        }

        fn startDrag(raw: ?*anyopaque, offset: Point, _: *Pointer) ?p.AnyDrag {
            const self = cast(raw);
            const drag = &self.drag.?;
            if (drag.used) return null;
            drag.used = true;
            self.active.?.clicked = .{};
            const visual = drag.render.call(.{ drag.value, offset, self.window, self.cx }) catch |err| {
                self.window.interactions.report(err);
                return null;
            };
            var result = p.AnyDrag{ .value = drag.value.clone(), .view = visual.view, .prepaint = visual.prepaint, .paint = visual.paint };
            if (drag.external != null) {
                result.external_payload_context = self.retain();
                result.external_payload_release = releaseCallback;
                result.external_payload_with_context = external;
            }
            return result;
        }

        fn click(raw: ?*anyopaque, event: input.ClickEvent, _: *Pointer) void {
            cast(raw).clickAll(event, false);
        }
        fn auxClick(raw: ?*anyopaque, event: input.ClickEvent, _: *Pointer) void {
            cast(raw).clickAll(event, true);
        }
        fn clickAll(self: *Self, event: input.ClickEvent, aux: bool) void {
            // A callback may append to its own binding. Freeze the count for
            // this dispatch, but reload each entry from the current storage.
            const listeners = if (aux) &self.aux_clicks else &self.clicks;
            const count = listeners.items.len;
            for (0..count) |i| {
                const listener = listeners.items[i];
                listener.call(.{ &event, self.window, self.cx }) catch |err| self.window.interactions.report(err);
            }
        }

        fn clickState(self: *Self, state: *Persistent) *p.ClickState {
            const clicks = &state.clicks;
            clicks.context = self;
            clicks.on_click = if (self.clicks.items.len != 0) click else null;
            clicks.on_aux_click = if (self.aux_clicks.items.len != 0) auxClick else null;
            clicks.on_drag = if (self.drag != null) startDrag else null;
            clicks.drag_cursor_style = self.cursor;
            return clicks;
        }

        fn doDrop(self: *Self, pointer: *Pointer) void {
            const value = pointer.activeDragValue() orelse return;
            for (self.drops.items) |item| {
                if (!item.token.eql(value.header.type_id)) continue;
                const Apply = struct {
                    binding: *Self,
                    listener: Drop,
                    pub fn call(action_ctx: *@This(), dropped: p.DragValue, ptr: *Pointer) void {
                        const binding = action_ctx.binding;
                        const w = binding.window;
                        if (binding.can_drop) |test_drop| {
                            const yes = test_drop.call(.{ dropped, w, binding.cx }) catch |err| {
                                w.interactions.report(err);
                                return;
                            };
                            if (!yes) return;
                        }
                        action_ctx.listener.listener.call(.{ dropped, w, binding.cx }) catch |err| w.interactions.report(err);
                        ptr.refresh();
                        ptr.stopPropagation();
                    }
                };
                var request = Apply{ .binding = self, .listener = item };
                _ = pointer.dragState().dispatchDragDrop(pointer, &request);
                break;
            }
        }

        fn updateHover(self: *Self, state: *Persistent, over: bool) void {
            if (state.was_hovered == over) return;
            state.was_hovered = over;
            self.hover.?.call(.{ over, self.window, self.cx }) catch |err| self.window.interactions.report(err);
        }

        fn hoverAtPaint(self: *Self, box: p.Hitbox) !void {
            const state = self.active orelse return;
            if (self.hover == null or state.clicks.pending_mouse_down != null) return;
            const pointer = &self.window.pointer;
            const hovered = !pointer.hasActiveDrag() and self.hover_mode.isHovered(box, pointer);
            if (hovered == state.was_hovered) return;
            const Update = struct {
                binding: *Self,
                over: bool,
                pub fn call(update: *@This(), _: *App) void {
                    update.binding.updateHover(update.binding.active.?, update.over);
                }
                pub fn deinit(update: *@This()) void {
                    update.binding.release();
                }
            };
            const update = Update{ .binding = self.retain(), .over = hovered };
            errdefer self.release();
            try self.cx.deferCallback(update);
        }

        fn reconcileStyle(raw: ?*anyopaque, box: ?p.Hitbox, pointer: *Pointer) bool {
            const self = cast(raw);
            const enabled = !pointer.hasActiveDrag() and !pointer.lastInputWasTouch();
            const hovered = enabled and self.hover_style and box != null and box.?.isHovered(pointer);
            const group = enabled and self.hover_group != null and self.hover_group.?.isHovered(pointer);
            var changed = false;
            var settled = true;
            inline for (.{ "element", "group" }) |part| {
                const element = comptime std.mem.eql(u8, part, "element");
                const present = if (element) self.hover_style else self.hover_group != null;
                const current = if (element) hovered else group;
                const stale = @field(self.style_hover, part) != current;
                changed = changed or stale;
                @field(self.style_hover, part) = current;
                if (self.active) |state| {
                    const layout = &@field(state.hover, part);
                    if (present and layout.* != current) {
                        const budget = if (element) &state.element_round else &state.group_round;
                        if (!stale and !@field(self.layout_hover, part)) {
                            layout.* = current;
                        } else if (budget.allow(pointer.hover_round)) {
                            layout.* = current;
                            changed = true;
                        } else settled = false;
                    }
                }
            }
            if (changed) {
                self.cx.notify(self.current_view);
                // Normal notifications during publication only invalidate the
                // cache. A changed hit target also needs a frame to lay out
                // inherited text styles under the stationary pointer.
                if (@hasDecl(W, "markViewDirty") and self.window.phase == .publishing)
                    self.window.markViewDirty(self.current_view) catch |err| self.window.interactions.report(err);
            }
            return settled and !changed;
        }

        fn mouseEvent(raw: ?*anyopaque, event: input.MouseEvent, phase: Phase, box: ?p.Hitbox, pointer: *Pointer) void {
            const self = cast(raw);
            const count = self.mouse.items.len;
            const hovered = if (box) |hit| hit.isHovered(pointer) else false;
            const hit = box orelse return;
            if (phase == .bubble and event == .scroll and hit.shouldHandleScroll(pointer)) {
                if (self.scroll_handle) |handle| {
                    const now = std.Io.Timestamp{ .nanoseconds = pointer.hooks.now_ns(pointer.hooks.context) };
                    if (handle.applyScroll(event.scroll.*, self.settings, now)) {
                        // GPUI updates the offset before dispatching user
                        // listeners. Only a listener can consume the event.
                        self.cx.notify(self.current_view);
                    }
                }
            }
            if (self.active) |state| {
                if (phase == .bubble and event == .mouse_down and !pointer.defaultPrevented()) {
                    const group = if (self.active_group) |active_group| active_group.isHovered(pointer) else false;
                    if (hovered or group) {
                        state.clicked = .{ .element = hovered, .group = group };
                        pointer.refresh();
                    }
                }
                if (phase == .capture and event == .mouse_up and state.clicked.isClicked()) {
                    state.clicked = .{};
                    pointer.refresh();
                }
                if (phase == .bubble and self.hover != null) switch (event) {
                    .mouse_move => self.updateHover(state, state.clicks.pending_mouse_down == null and !pointer.hasActiveDrag() and self.hover_mode.isHovered(hit, pointer)),
                    .mouse_exited => self.updateHover(state, false),
                    else => {},
                };
                if (self.hasClicks()) self.clickState(state).handleMouseEvent(event, phase, hit, pointer);
                if (!pointer.isPropagating()) return;
            }
            if (phase == .bubble and event == .mouse_up and hovered and self.drops.items.len != 0) {
                self.doDrop(pointer);
                if (!pointer.isPropagating()) return;
            }
            for (0..count) |i| {
                const item = self.mouse.items[if (phase == .capture) i else count - i - 1];
                if (item.tag != std.meta.activeTag(event) or item.phase != phase) continue;
                if (item.button) |button| {
                    const received = switch (event) {
                        .mouse_up => |up| up.button,
                        .mouse_down => |down| down.button,
                        else => continue,
                    };
                    if (!button.eql(received)) continue;
                }
                const invoke_event = switch (item.filter) {
                    .inside => hovered,
                    // Mouse-down-out checks layout bounds even where clipped.
                    // Mouse-up-out uses the current hover chain.
                    .outside => if (event == .mouse_down) !pointer.prompt_active and !hit.bounds.contains(pointer.mousePosition()) else !hovered,
                    .anywhere, .drag => true,
                    .scroll => hit.shouldHandleScroll(pointer),
                    .exit => event.file_drop.* == .exited and hit.id.isHoveredIgnoringLastInput(pointer),
                };
                if (!invoke_event) continue;
                item.listener.call(.{ event, hit, self.window, self.cx }) catch |err| self.window.interactions.report(err);
                if (event == .back_gesture) {
                    pointer.preventDefault();
                    pointer.stopPropagation();
                }
                if (!pointer.isPropagating()) return;
            }
            if (phase == .bubble and event == .mouse_down and hovered and !pointer.defaultPrevented()) {
                if (self.focus_handle) |*handle| {
                    common.unwrap(self.window.focus(handle, self.cx)) catch |err| self.window.interactions.report(err);
                    pointer.preventDefault();
                }
            }
        }

        fn keyEvent(raw: ?*anyopaque, event: input.KeyEvent, phase: Phase, propagation: *key.Propagation) void {
            if (event == .modifiers_changed) return;
            dispatchKey(cast(raw), event, phase, propagation);
        }

        fn dispatchKey(self: *Self, event: input.KeyEvent, phase: Phase, propagation: *key.Propagation) void {
            const count = self.keys.items.len;
            const pointer = &self.window.pointer;
            const outer = self.cx.active_propagation;
            defer self.cx.active_propagation = outer;
            self.cx.active_propagation = &pointer.propagating;
            pointer.propagating = propagation.active;
            defer propagation.active = pointer.propagating;
            if (phase == .bubble and self.focused and self.hasClicks() and !pointer.keyboard.?.default_prevented) {
                if (self.active) |state| self.clickState(state).handleKeyEvent(event, pointer.keyboard.?.focus.focusGeneration(), self.hitbox.?, pointer);
                if (!pointer.isPropagating()) return;
            }
            for (0..count) |i| {
                const item = self.keys.items[i];
                if (item.tag != std.meta.activeTag(event) or item.phase != phase) continue;
                item.listener.call(.{ event, self.window, self.cx }) catch |err| self.window.interactions.report(err);
                if (!pointer.propagating) return;
            }
        }

        fn modifiers(raw: ?*anyopaque, event: *const input.ModifiersChangedEvent, phase: Phase, propagation: *key.Propagation) void {
            if (phase == .bubble) dispatchKey(cast(raw), .{ .modifiers_changed = event }, phase, propagation);
        }

        /// The bundle has a separate reference per successful registration.
        /// If a later registration fails, every retained callback stays valid.
        pub fn install(self: *Self, window: *W, cx: *App, hitbox: ?p.Hitbox) !void {
            self.window = window;
            self.cx = cx;
            self.current_view = window.currentView();
            self.hitbox = hitbox;
            const pointer = &window.pointer;
            self.focused = if (self.focus_handle) |handle| window.focusedId() == handle.id else false;
            const enabled = !pointer.hasActiveDrag() and !pointer.lastInputWasTouch();
            self.style_hover = .{
                .element = enabled and self.hover_style and hitbox != null and hitbox.?.isHovered(pointer),
                .group = if (self.hover_group) |group| enabled and group.isHovered(pointer) else false,
            };
            const mouse_listener = p.MouseListener{ .context = self, .call = mouseEvent, .reconcile = if (self.hover_style or self.hover_group != null) reconcileStyle else null, .release = releaseCallback };
            if (hitbox) |box| {
                try self.hoverAtPaint(box);
                try pointer.onElementMouseEvent(box, mouse_listener);
                _ = self.retain();
            } else if (self.hover_group != null) {
                try pointer.onMouseEvent(mouse_listener);
                _ = self.retain();
            }
            const keyboard = pointer.keyboard orelse return;
            if (self.key_context) |ctx| try keyboard.tree.setKeyContext(ctx);
            var wants_keys = self.focused and self.hasClicks();
            var wants_mods = false;
            for (self.keys.items) |item| {
                if (item.tag == .modifiers_changed) wants_mods = true else wants_keys = true;
            }
            if (wants_keys) {
                try keyboard.tree.onKeyEvent(.{ .context = self, .call = keyEvent, .release = releaseCallback });
                _ = self.retain();
            }
            if (wants_mods) {
                try keyboard.tree.onModifiersChanged(.{ .context = self, .call = modifiers, .release = releaseCallback });
                _ = self.retain();
            }
            for (self.actions.items) |item| {
                try keyboard.tree.onAction(item.definition, .{ .context = item, .call = Action.onEvent, .release = Action.releaseAction });
                _ = self.retain();
            }
        }
    };
}
