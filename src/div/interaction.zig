//! Common interaction state machine. The closures supplied by each element
//! perform its layout, prepaint or paint inside the appropriate style scopes.
//! Zig rewrite of crates/gpui/src/elements/interactivity.rs under Apache-2.0.
const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("../app.zig").App;
const e = @import("../element.zig");
const common = @import("../element/common.zig");
const unwrap = common.unwrap;
const entity = @import("../entity.zig");
const focus = @import("../focus.zig");
const styles = @import("../style.zig");
const g = @import("../geometry.zig");
const a = @import("../a11y.zig");
const p = @import("../window_pointer.zig");
const events = @import("events.zig");
const cb = @import("callback.zig");
const tips = @import("tooltip.zig");
const scroll = @import("scroll.zig");
const Patch = styles.StyleRefinement;
const Style = styles.Style;
const Decoration = @import("../window/state.zig").Decoration;
const Point = g.Point(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const Size = g.Size(g.Pixels);
const Id = ?*const e.GlobalElementId;

test "div conditional values retain their allocator and die exactly once on clear, errors and heap fallback" {
    const t = std.testing;
    const Payload = struct {
        bytes: []u8,
        drops: *usize,

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            allocator.free(self.bytes);
            self.drops.* += 1;
        }

        fn create(allocator: Allocator, drops: *usize) !e.ElementBox(@This()) {
            var value = @This(){ .bytes = try allocator.alloc(u8, 3), .drops = drops };
            errdefer value.deinit(allocator);
            return e.ElementBox(@This()).init(allocator, value);
        }

        fn exercise(allocator: Allocator) !void {
            var drops: usize = 0;
            var persistent = try create(allocator, &drops);
            defer persistent.deinit();
            try t.expect(persistent == .heap);
            persistent.getMut().bytes[0] = 17;
            for ([_]usize{ 1, 256 }) |chunk_size| {
                var arena = try e.ElementArena.init(allocator, chunk_size);
                defer arena.deinit();
                const before = drops;
                var live = blk: {
                    var frame = e.ElementArenaScope.enter(&arena);
                    defer frame.deinit();
                    var first = try create(allocator, &drops);
                    defer first.deinit();
                    try t.expectEqual(chunk_size == 1, first == .heap);
                    var second = try create(allocator, &drops);
                    second.getMut().bytes[0] = 23;
                    break :blk second;
                };
                if (chunk_size == 1) {
                    try t.expect(live.isValid());
                    try t.expectEqual(23, (try live.tryGet()).bytes[0]);
                    try t.expectEqual(before + 1, drops);
                } else {
                    try t.expect(!live.isValid());
                    try t.expectError(error.InvalidArenaBox, live.tryGet());
                    try t.expectError(error.InvalidArenaBox, live.tryGetMut());
                    try t.expectEqual(before + 2, drops);
                }
                live.deinit();
                try t.expectEqual(before + 2, drops);
                try t.expectEqual(17, persistent.get().bytes[0]);
            }
        }
    };
    try t.expectEqual(3 * @sizeOf(usize), @sizeOf(e.ElementBox(Patch)));
    try t.expectEqual(4 * @sizeOf(usize), @sizeOf(?e.ElementBox(Patch)));
    try t.checkAllAllocationFailures(t.allocator, Payload.exercise, .{});
}

pub const DivInspectorState = struct {
    base_style: Patch,
    bounds: Bounds = .{},
    content_size: Size = .{},
};

pub fn InteractiveElementState(comptime W: type) type {
    return struct {
        focus_handle: ?focus.FocusHandle = null,
        scroll_handle: ?scroll.ScrollHandle = null,
        events: ?*events.Persistent = null,
        active_tooltip: ?tips.Tooltip(W) = null,

        pub fn deinit(self: *@This()) void {
            if (self.focus_handle) |*handle| handle.deinit();
            if (self.scroll_handle) |*handle| handle.deinit();
            if (self.events) |state| state.release();
            if (self.active_tooltip) |*tip| tip.deinit();
        }
    };
}

const GroupStyle = struct {
    name: []const u8,
    patch: e.ElementBox(Patch),
    pub fn deinit(self: *GroupStyle) void {
        self.patch.deinit();
    }
};
const DragStyle = struct {
    token: entity.TypeId,
    group: GroupStyle,
    pub fn deinit(self: *DragStyle) void {
        self.group.deinit();
    }
};

fn condition(allocator: Allocator, builder: anytype) !e.ElementBox(Patch) {
    // Run user code before borrowing the draw arena. The builder may itself
    // construct elements and use the same allocator.
    const patch: Patch = if (@TypeOf(builder) == Patch) builder else try unwrap(entity.invoke(builder, .{Patch{}}));
    return .init(allocator, patch);
}

// A view can format a label in scratch space that disappears before
// prepaint copies the node into the accessibility tree. Keep short labels
// inside the stable element box. Other strings use the element's allocator.
const OwnedAria = struct {
    allocator: Allocator,
    props: a.AriaProperties = .{},
    label: [64]u8 = undefined,

    fn set(self: *OwnedAria, comptime field: []const u8, value: @FieldType(a.AriaProperties, field)) !void {
        const slot = &@field(self.props, field);
        if (comptime @TypeOf(value) != ?[]const u8) {
            slot.* = value;
            return;
        }
        const next: ?[]const u8 = if (value) |s| blk: {
            if (comptime std.mem.eql(u8, field, "label")) {
                if (s.len <= self.label.len) {
                    @memmove(self.label[0..s.len], s);
                    break :blk self.label[0..s.len];
                }
            }
            break :blk try self.allocator.dupe(u8, s);
        } else null;
        if (slot.*) |previous| self.release(previous);
        slot.* = next;
    }

    fn release(self: *OwnedAria, s: []const u8) void {
        if (s.ptr != self.label[0..].ptr) self.allocator.free(s);
    }

    pub fn deinit(self: *OwnedAria) void {
        inline for (@typeInfo(a.AriaProperties).@"struct".field_names) |field| {
            if (comptime @FieldType(a.AriaProperties, field) == ?[]const u8) {
                if (@field(self.props, field)) |s| self.release(s);
            }
        }
    }
};

pub fn Interactivity(comptime W: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    const Bindings = events.Bindings(W);
    const State = InteractiveElementState(W);
    const Methods = e.WindowMethods(W);
    return struct {
        const Self = @This();
        const TooltipBuild = cb.Callback(struct { *W, *App }, ?tips.TooltipContent);
        const Synthetic = cb.Callback(struct { *a.A11ySubtreeBuilder }, void);
        allocator: Allocator,
        element_id: ?e.ElementId = null,
        source_location: ?std.lang.SourceLocation = null,
        debug_selector: ?[]const u8 = null,
        base_style: Patch = .{},
        active: ?bool = null,
        hovered: ?bool = null,
        group_name: ?[]const u8 = null,
        hover_style: ?e.ElementBox(Patch) = null,
        focus_style: ?e.ElementBox(Patch) = null,
        in_focus_style: ?e.ElementBox(Patch) = null,
        focus_visible_style: ?e.ElementBox(Patch) = null,
        active_style: ?e.ElementBox(Patch) = null,
        group_hover_style: ?GroupStyle = null,
        group_active_style: ?GroupStyle = null,
        group_drag_styles: std.ArrayList(DragStyle) = .empty,
        focusable: bool = false,
        tracked_focus_handle: ?focus.FocusHandle = null,
        tab_index: ?isize = null,
        tab_group: bool = false,
        tab_stop: bool = false,
        tracked_scroll_handle: ?scroll.ScrollHandle = null,
        implicit_scroll_handle: bool = false,
        scroll_anchor: ?scroll.ScrollAnchor = null,
        uniform_scroll_max_y: ?g.PrecisePixels = null,
        scroll_max: g.Point(g.PrecisePixels) = .{},
        hover_listener_mode: events.HoverListenerMode = .default,
        window_control: ?p.WindowControlArea = null,
        hitbox_behavior: p.HitboxBehavior = .normal,
        bindings: ?*Bindings = null,
        tooltip_builder: ?TooltipBuild = null,
        tooltip_options: tips.TooltipOptions = .{},
        tooltip_id: ?p.TooltipId = null,
        override_role: ?a.Role = null,
        aria: ?e.ElementBox(OwnedAria) = null,
        report_active_descendant_focus: bool = false,
        synthetic: ?Synthetic = null,
        a11y_listeners: std.ArrayList(a.Registration) = .empty,
        builder_error: ?anyerror = null,

        /// Imperative registrations use the same dispatcher and deferred
        /// errors as Div. Each method mutates and returns this pointer.
        pub fn interactivity(self: *Self) *Self {
            return self;
        }
        const Register = @import("builders.zig").InteractiveElement(W, *Self);
        pub const onMouseDown = Register.onMouseDown;
        pub const captureAnyMouseDown = Register.captureAnyMouseDown;
        pub const onAnyMouseDown = Register.onAnyMouseDown;
        pub const onMousePressure = Register.onMousePressure;
        pub const captureMousePressure = Register.captureMousePressure;
        pub const onMouseUp = Register.onMouseUp;
        pub const captureAnyMouseUp = Register.captureAnyMouseUp;
        pub const onAnyMouseUp = Register.onAnyMouseUp;
        pub const onMouseDownOut = Register.onMouseDownOut;
        pub const onMouseUpOut = Register.onMouseUpOut;
        pub const onMouseMove = Register.onMouseMove;
        pub const onMouseExit = Register.onMouseExit;
        pub const onFileDropExit = Register.onFileDropExit;
        pub const onScroll = Register.onScroll;
        pub const onPinch = Register.onPinch;
        pub const onBackGesture = Register.onBackGesture;
        pub const capturePinch = Register.capturePinch;
        pub const onScrollWheel = Register.onScrollWheel;
        pub const onKeyDown = Register.onKeyDown;
        pub const captureKeyDown = Register.captureKeyDown;
        pub const onKeyUp = Register.onKeyUp;
        pub const captureKeyUp = Register.captureKeyUp;
        pub const onModifiersChanged = Register.onModifiersChanged;
        pub const onAction = Register.onAction;
        pub const captureAction = Register.captureAction;
        pub const onDragMove = Register.onDragMove;
        pub const onDrop = Register.onDrop;
        pub const dragOver = Register.dragOver;
        pub const externalDragPayload = Register.externalDragPayload;
        pub const onBoxedAction = Register.onBoxedAction;
        pub const onDrag = Register.onDrag;
        pub const groupDragOver = Register.groupDragOver;
        pub const onClick = Register.onClick;
        pub const onAuxClick = Register.onAuxClick;
        pub const onHover = Register.onHover;
        pub const canDrop = Register.canDrop;
        pub const hoverListenerMode = Register.hoverListenerMode;
        pub const occludeMouse = Register.occlude;
        pub const blockMouseExceptScroll = Register.blockMouseExceptScroll;
        pub const windowControlArea = Register.windowControlArea;
        pub const tooltip = Register.tooltip;
        pub const hoverableTooltip = Register.hoverableTooltip;
        pub const tooltipShowDelay = Register.tooltipShowDelay;

        pub fn init(allocator: Allocator) Self {
            return initAt(allocator, @src());
        }
        /// Zig's @src() describes its lexical site. Custom interactive
        /// elements can pass their caller's location for inspector navigation.
        pub fn initAt(allocator: Allocator, location: std.lang.SourceLocation) Self {
            return .{
                .allocator = allocator,
                .source_location = if (@import("../inspector.zig").enabled) location else null,
            };
        }
        pub fn boxed(allocator: Allocator) !e.ElementBox(Self) {
            return .initInPlace(allocator, allocator, struct {
                fn initialize(dst: *Self, owner: Allocator) void {
                    dst.* = Self.init(owner);
                }
            }.initialize);
        }
        pub fn sourceLocation(self: *const Self) ?std.lang.SourceLocation {
            return if (@import("../inspector.zig").enabled) self.source_location else null;
        }
        pub fn deinit(self: *Self) void {
            inline for (.{ "hover_style", "focus_style", "in_focus_style", "focus_visible_style", "active_style", "group_hover_style", "group_active_style", "tracked_focus_handle", "tracked_scroll_handle", "scroll_anchor", "tooltip_builder", "aria", "synthetic" }) |name|
                common.drop(self.allocator, &@field(self, name));
            cb.clear(self.allocator, &self.group_drag_styles);
            if (self.bindings) |bindings| bindings.release();
            for (self.a11y_listeners.items) |*item| item.listener.deinit();
            self.a11y_listeners.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn fail(self: *Self, err: anyerror) void {
            if (self.builder_error == null) self.builder_error = err;
        }
        pub fn check(self: *const Self) !void {
            if (self.builder_error) |err| return err;
        }
        pub fn listeners(self: *Self) !*Bindings {
            if (self.bindings == null) self.bindings = try .init(self.allocator);
            return self.bindings.?;
        }
        pub fn setAria(self: *Self, comptime field: []const u8, value: @FieldType(a.AriaProperties, field)) !void {
            if (self.aria == null) self.aria = try .init(self.allocator, .{ .allocator = self.allocator });
            try self.aria.?.getMut().set(field, value);
        }
        pub fn setConditional(self: *Self, comptime name: []const u8, builder: anytype) !void {
            cb.replace(self.allocator, &@field(self, name), try condition(self.allocator, builder));
        }
        pub fn setGroupStyle(self: *Self, comptime name: []const u8, group: []const u8, builder: anytype) !void {
            cb.replace(self.allocator, &@field(self, name), GroupStyle{ .name = group, .patch = try condition(self.allocator, builder) });
        }
        pub fn setGroupDragStyle(self: *Self, comptime T: type, group: []const u8, builder: anytype) !void {
            try cb.append(self.allocator, &self.group_drag_styles, .{ .token = .of(T), .group = .{ .name = group, .patch = try condition(self.allocator, builder) } });
        }
        pub fn setSynthetic(self: *Self, listener: anytype) !void {
            cb.replace(self.allocator, &self.synthetic, try Synthetic.init(self.allocator, listener));
        }
        pub fn setTooltip(self: *Self, comptime hoverable: bool, listener: anytype) !void {
            const Map = struct {
                fn run(f: anytype, args: anytype) anyerror!?tips.TooltipContent {
                    const result = try unwrap(entity.invoke(f, args));
                    return tips.contentFor(W, result, args[1], hoverable);
                }
            };
            cb.replace(self.allocator, &self.tooltip_builder, try TooltipBuild.initMapped(self.allocator, listener, Map.run));
        }
        pub fn addA11yAction(self: *Self, kind: a.Action, listener: anytype) !void {
            const Boxed = struct {
                allocator: Allocator,
                callback: cb.Callback(struct { ?*const a.ActionData, *W, *App }, void),
                fn call(raw: ?*anyopaque, data: ?*const a.ActionData, w: *anyopaque, cx: *anyopaque) void {
                    const handler: *@This() = @ptrCast(@alignCast(raw.?));
                    const window: *W = @ptrCast(@alignCast(w));
                    handler.callback.call(.{ data, window, @ptrCast(@alignCast(cx)) }) catch |err| window.interactions.report(err);
                }
                fn release(raw: ?*anyopaque) void {
                    const handler: *@This() = @ptrCast(@alignCast(raw.?));
                    handler.callback.deinit();
                    handler.allocator.destroy(handler);
                }
            };
            var callback = try @FieldType(Boxed, "callback").init(self.allocator, listener);
            errdefer callback.deinit();
            const box = try self.allocator.create(Boxed);
            errdefer self.allocator.destroy(box);
            box.* = .{ .allocator = self.allocator, .callback = callback };
            try self.a11y_listeners.append(self.allocator, .{ .action = kind, .listener = .{ .context = box, .call = Boxed.call, .release = Boxed.release } });
        }
        pub fn writeA11yInfo(self: *const Self, node: *a.Node) void {
            a.writeInteractiveInfo(node, if (self.aria) |*aria| aria.get().props else null, self.bindings != null and self.bindings.?.clicks.items.len != 0, self.focusable, self.tracked_focus_handle != null, self.a11y_listeners.items);
        }
        pub fn a11ySyntheticChildren(self: *Self, builder: *a.A11ySubtreeBuilder) !void {
            var callback = self.synthetic orelse return;
            self.synthetic = null;
            defer callback.deinit();
            try callback.call(.{builder});
        }
        pub fn updateScrollAnchor(self: *const Self, origin: Point, window: *W) void {
            if (self.scroll_anchor) |anchor| anchor.update(origin, window);
        }

        inline fn needsHitbox(self: *const Self, has_cursor: bool, window: *W, cx: *App) bool {
            return self.hitbox_behavior != .normal or self.window_control != null or has_cursor or self.group_name != null or
                self.tracked_scroll_handle != null or self.tracked_focus_handle != null or self.hover_style != null or self.group_hover_style != null or
                self.active_style != null or self.group_active_style != null or self.group_drag_styles.items.len != 0 or self.tooltip_builder != null or
                (self.bindings != null and self.bindings.?.hasMouse()) or
                (std.meta.hasFn(W, "isInspectorPicking") and window.isInspectorPicking(cx));
        }

        fn initializeState(self: *Self, state: *State, window: *W, cx: *App) !void {
            if (window.pointer.hasActiveDrag()) if (state.events) |persistent| persistent.cancelMouse();
            if (self.focusable and self.tracked_focus_handle == null) {
                if (state.focus_handle == null) state.focus_handle = try unwrap(window.focusHandle(cx));
                var handle = state.focus_handle.?.clone();
                handle.setTabStop(self.tab_stop);
                if (self.tab_index) |index| handle.setTabIndex(index);
                self.tracked_focus_handle = handle;
            }
            if (self.tracked_scroll_handle == null and (self.base_style.overflow.x == .scroll or self.base_style.overflow.y == .scroll)) {
                if (state.scroll_handle == null) state.scroll_handle = try .init(cx.allocator);
                self.tracked_scroll_handle = state.scroll_handle.?.clone();
                self.implicit_scroll_handle = true;
            }
        }

        fn definesGroup(self: *const Self, name: []const u8) bool {
            return std.mem.eql(u8, self.group_name orelse return false, name);
        }

        fn refineDrag(self: *Self, style: *Style, box: p.Hitbox, window: *W, cx: *App) !void {
            const Apply = struct {
                item: *Self,
                patch: *Style,
                win: *W,
                app: *App,
                hit: p.Hitbox,
                failure: ?anyerror = null,
                fn run(context: *@This(), value: p.DragValue, pointer: *p.WindowPointer) !void {
                    const bindings = context.item.bindings;
                    if (bindings) |b| {
                        if (b.can_drop) |predicate| if (!try predicate.call(.{ value, context.win, context.app })) return;
                    }
                    for (context.item.group_drag_styles.items) |*entry| {
                        if (!entry.token.eql(value.header.type_id)) continue;
                        if (context.item.definesGroup(entry.group.name)) {
                            if (context.hit.isHovered(pointer)) context.patch.refineBorrowed(entry.group.patch.get());
                            continue;
                        }
                        const group = try context.win.interactions.groupHitbox(entry.group.name, context.win) orelse continue;
                        if (group.isHovered(pointer)) context.patch.refineBorrowed(entry.group.patch.get());
                    }
                    if (bindings) |b| {
                        for (b.drag_styles.items) |entry| {
                            if (entry.token.eql(value.header.type_id) and context.hit.isHovered(pointer))
                                context.patch.refine(try entry.build.call(.{ value, context.win, context.app }));
                        }
                    }
                }
                pub fn call(context: *@This(), value: p.DragValue, pointer: *p.WindowPointer) void {
                    context.run(value, pointer) catch |err| {
                        context.failure = err;
                    };
                }
            };
            var apply = Apply{ .item = self, .patch = style, .win = window, .app = cx, .hit = box };
            if (window.pointer.dragState().styleDragOver(&window.pointer, &apply)) |cursor| style.mouse_cursor = cursor;
            if (apply.failure) |err| return err;
        }

        const Projection = enum { full, prepaint, paint };

        // Div child traversal only needs the display mode. Give the
        // interaction machinery the fields it consumes in this phase,
        // keeping every other field at its ordinary Style default. All
        // interactive layers are still applied in the same order.
        inline fn resolve(self: *Self, comptime projection: Projection, state: ?*State, hitbox: ?p.Hitbox, window: *W, cx: *App, style: *Style) !void {
            const base = &self.base_style;
            if (projection == .full) {
                base.resolveInto(style);
            } else {
                const defaults = Style{};
                style.* = .{
                    .display = base.display orelse defaults.display,
                    .visibility = base.visibility orelse defaults.visibility,
                    .overflow = defaults.overflow.refined(base.overflow),
                    .opacity = base.opacity,
                    .text = base.text,
                    .mouse_cursor = base.mouse_cursor,
                    .border_widths = defaults.border_widths.refined(base.border_widths),
                    .border_color = base.border_color,
                };
                if (projection == .paint) {
                    style.allow_concurrent_scroll = base.allow_concurrent_scroll orelse defaults.allow_concurrent_scroll;
                    style.restrict_scroll_to_axis = base.restrict_scroll_to_axis orelse defaults.restrict_scroll_to_axis;
                    style.debug = base.debug orelse defaults.debug;
                    style.debug_below = base.debug_below orelse defaults.debug_below;
                    style.background = base.background;
                    style.border_style = base.border_style orelse defaults.border_style;
                    style.corner_radii = defaults.corner_radii.refined(base.corner_radii);
                    style.box_shadow = base.box_shadow orelse defaults.box_shadow;
                }
            }
            // Focus needs a tracked handle, drag needs a hitbox, and active
            // and remembered hover depend on persistent state.
            if (state == null and hitbox == null and self.tracked_focus_handle == null) return;
            try self.applyInteractionStyles(state, hitbox, window, cx, style);
        }

        fn applyInteractionStyles(self: *Self, state: ?*State, hitbox: ?p.Hitbox, window: *W, cx: *App, style: *Style) !void {
            const pointer = &window.pointer;
            const persistent = if (state) |s| s.events else null;
            if (self.tracked_focus_handle) |handle| {
                const focused = window.focusedId() == handle.id;
                if (self.in_focus_style) |*patch| {
                    const within = if (pointer.keyboard) |keyboard| handle.withinFocused(keyboard.focus, keyboard.tree) else focused;
                    if (within) style.refineBorrowed(patch.get());
                }
                if (focused) {
                    if (self.focus_style) |*patch| style.refineBorrowed(patch.get());
                    if (pointer.lastInputWasKeyboard()) if (self.focus_visible_style) |*patch| style.refineBorrowed(patch.get());
                }
            }
            if (!pointer.hasActiveDrag() and !pointer.lastInputWasTouch()) {
                const remembered: events.ElementHoverState = if (persistent != null and !pointer.lastInputWasKeyboard()) persistent.?.hover else .{};
                if (self.group_hover_style) |*group| {
                    const hovered = if (hitbox) |box| blk: {
                        if (self.definesGroup(group.name)) break :blk box.isHovered(pointer);
                        const hit = try window.interactions.groupHitbox(group.name, window) orelse break :blk remembered.group;
                        break :blk hit.isHovered(pointer);
                    } else remembered.group;
                    if (hovered) style.refineBorrowed(group.patch.get());
                }
                if (self.hover_style) |*hover| {
                    if (if (hitbox) |box| box.isHovered(pointer) else remembered.element) style.refineBorrowed(hover.get());
                }
            }
            if (hitbox) |box| try self.refineDrag(style, box, window, cx);
            if (persistent) |data| {
                if (data.clicked.group) if (self.group_active_style) |*group| style.refineBorrowed(group.patch.get());
                if (data.clicked.element) if (self.active_style) |*patch| style.refineBorrowed(patch.get());
            }
        }

        pub fn computeStyle(self: *Self, global_id: Id, hitbox: ?p.Hitbox, window: *W, cx: *App) !Style {
            const Compute = struct {
                item: *Self,
                box: ?p.Hitbox,
                app: *App,
                pub fn call(context: *@This(), state: ?*State, w: *W) !Style {
                    var style: Style = undefined;
                    try context.item.resolve(.full, state, context.box, w, context.app, &style);
                    return style;
                }
            };
            var compute = Compute{ .item = self, .box = hitbox, .app = cx };
            return Methods.withOptionalStateMut(window, State, global_id, &compute);
        }

        pub fn requestLayout(self: *Self, global_id: Id, inspector_id: Inspector, window: *W, cx: *App, callback: anytype) anyerror!W.LayoutId {
            return self.requestLayoutImpl(.value, global_id, inspector_id, window, cx, callback);
        }

        pub inline fn usesBaseLayout(self: *const Self, global_id: Id, inspector_id: Inspector, window: *W) bool {
            return W == @import("../window.zig").Window and global_id == null and inspector_id == null and
                self.tracked_focus_handle == null and window.element_states.phase == .drawing;
        }

        /// As requestLayout, but pass the resolved style as *const Style.
        /// The reference is valid for the duration of the callback only.
        pub fn requestLayoutRef(self: *Self, global_id: Id, inspector_id: Inspector, window: *W, cx: *App, callback: anytype) anyerror!W.LayoutId {
            // With no state, inspector target, focus handle or hitbox the
            // complete layout style is just the base resolved over defaults.
            // Keep the same builder-error precedence as the general path.
            if (self.usesBaseLayout(global_id, inspector_id, window)) {
                try self.check();
                var style: Style = undefined;
                self.base_style.resolveInto(&style);
                return entity.invoke(callback, .{ &style, window, cx });
            }
            return self.requestLayoutImpl(.borrow, global_id, inspector_id, window, cx, callback);
        }

        // Before the hitbox exists drag cannot contribute. Remembered
        // hover and active flags only matter if their layer is present.
        // Leave keyboard, touch, group and focus policy to the full path
        // whenever there is a possible override.
        inline fn baseBeforeHitbox(self: *const Self, state: ?*State) bool {
            if (self.tracked_focus_handle != null) return false;
            const data = (state orelse return true).events orelse return true;
            return !(data.hover.element and self.hover_style != null or
                data.hover.group and self.group_hover_style != null or
                data.clicked.element and self.active_style != null or
                data.clicked.group and self.group_active_style != null);
        }

        /// Built-in elements can project a base refinement directly. Even
        /// on this path, identified elements must initialize and borrow
        /// their persistent state throughout the request.
        pub inline fn requestProjectedLayout(self: *Self, global_id: Id, inspector_id: Inspector, window: *W, cx: *App, callback: anytype) anyerror!W.LayoutId {
            if (W != @import("../window.zig").Window)
                return self.requestLayoutRef(global_id, inspector_id, window, cx, callback);
            if (self.usesBaseLayout(global_id, inspector_id, window)) {
                try self.check();
                return callback.project(&self.base_style, window, cx);
            }
            return self.requestDivLayout(global_id, inspector_id, window, cx, callback);
        }

        pub fn requestDivLayout(self: *Self, global_id: Id, inspector_id: Inspector, window: *W, cx: *App, callback: anytype) anyerror!W.LayoutId {
            return self.requestLayoutImpl(.project, global_id, inspector_id, window, cx, callback);
        }

        const LayoutMode = enum { value, borrow, project };

        noinline fn requestLayoutImpl(self: *Self, comptime mode: LayoutMode, global_id: Id, inspector_id: Inspector, window: *W, cx: *App, callback: anytype) anyerror!W.LayoutId {
            try self.check();
            if (comptime std.meta.hasFn(W, "divInspectorState")) {
                // An anonymous built-in inspector lookup has no target. Don't
                // copy a full refinement into the optional payload for it.
                if (W != @import("../window.zig").Window or inspector_id != null) {
                    if (try window.divInspectorState(inspector_id, self.base_style)) |state| self.base_style = state.base_style;
                }
            }
            const F = @TypeOf(callback);
            const function = @typeInfo(F) == .@"fn";
            const Request = struct {
                item: *Self,
                app: *App,
                body: if (function) void else F,
                pub fn call(context: *@This(), state: ?*State, w: *W) anyerror!W.LayoutId {
                    const item = context.item;
                    if (state) |s| try item.initializeState(s, w, context.app);
                    if (mode == .project and item.baseBeforeHitbox(state))
                        return context.body.project(&item.base_style, w, context.app);
                    var style: Style = undefined;
                    try item.resolve(.full, state, null, w, context.app, &style);
                    return entity.invoke(if (function) callback else context.body, .{ if (mode == .value) style else &style, w, context.app });
                }
            };
            var request = Request{ .item = self, .app = cx, .body = if (function) {} else callback };
            return Methods.withOptionalStateMut(window, State, global_id, &request);
        }

        pub fn prepaint(self: *Self, global_id: Id, inspector_id: Inspector, bounds: Bounds, content_size: Size, window: *W, cx: *App, callback: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(callback, .{ @as(*const Style, undefined), Point{}, @as(?p.Hitbox, null), window, cx }))) {
            const R = common.Payload(@TypeOf(entity.invoke(callback, .{ @as(*const Style, undefined), Point{}, @as(?p.Hitbox, null), window, cx })));
            return self.prepaintImpl(R, false, global_id, inspector_id, bounds, content_size, window, cx, callback);
        }

        /// Div's child pass receives only the resolved display mode.
        pub fn prepaintDisplay(self: *Self, global_id: Id, inspector_id: Inspector, bounds: Bounds, content_size: Size, window: *W, cx: *App, callback: anytype) anyerror!?p.Hitbox {
            // No accessibility focus target or state checkout is possible
            // here. Preserve cursor, mouse, occlusion and inspector picking
            // hitboxes even when the element has no identity. Snapshot the
            // scope flags before invoking a child that can edit this Div.
            const base = &self.base_style;
            if (W == @import("../window.zig").Window and global_id == null and inspector_id == null and
                self.tracked_focus_handle == null and self.tracked_scroll_handle == null and self.group_name == null and
                window.element_states.phase == .drawing)
            {
                return prepaintBase(self, base, bounds, window, cx, callback);
            }
            return self.prepaintImpl(?p.Hitbox, true, global_id, inspector_id, bounds, content_size, window, cx, callback);
        }

        /// A null item is a Div with just its stable style initialized.
        /// It can still request a cursor or a hitbox for inspector picking.
        pub inline fn prepaintBase(item: ?*const Self, base: *const Patch, bounds: Bounds, window: *W, cx: *App, callback: anytype) anyerror!?p.Hitbox {
            const display: styles.Display = if (base.visibility == .hidden) .none else base.display orelse .block;
            const opacity = base.opacity;
            const has_cursor = base.mouse_cursor != null;
            const text = base.text.isSome();
            if (text) try window.pushTextStyle(&base.text);
            defer if (text) window.popTextStyle();
            const mask = if (visibleOverflow(base)) null else base.overflowMask(bounds, window.remSize());
            if (mask != null) try window.pushContentMask(mask);
            defer if (mask != null) window.popContentMask();
            const needs_box = if (item) |ready|
                ready.needsHitbox(has_cursor, window, cx)
            else
                has_cursor or window.isInspectorPicking(cx);
            const box: ?p.Hitbox = if (needs_box)
                try window.pointer.insertHitbox(bounds, if (item) |ready| ready.hitbox_behavior else .normal)
            else
                null;
            if (opacity != null) try window.pushElementOpacity(opacity);
            defer if (opacity != null) window.popElementOpacity();
            return entity.invoke(callback, .{ display, Point{}, box, window, cx });
        }

        inline fn visibleOverflow(base: *const Patch) bool {
            return (base.overflow.x orelse .visible) == .visible and (base.overflow.y orelse .visible) == .visible;
        }

        // Keep the projected Style and state callback off the recursive
        // stack of anonymous containers in both display passes.
        noinline fn prepaintImpl(self: *Self, comptime R: type, comptime display_only: bool, global_id: Id, inspector_id: Inspector, bounds: Bounds, content_size: Size, window: *W, cx: *App, callback: anytype) anyerror!R {
            if (comptime std.meta.hasFn(W, "divInspectorState")) {
                if (try window.divInspectorState(inspector_id, null)) |state| {
                    state.bounds = bounds;
                    state.content_size = content_size;
                }
            }
            if (self.tracked_focus_handle) |*handle| try unwrap(window.setFocusHandle(handle, cx));
            if (@hasDecl(W, "A11y")) try window.a11y.trackFocus(if (global_id) |id| id.hash() else null, if (self.tracked_focus_handle) |handle| handle.id else null, window.focusedId(), self.report_active_descendant_focus);
            const F = @TypeOf(callback);
            const function = @typeInfo(F) == .@"fn";
            const Prepaint = struct {
                item: *Self,
                app: *App,
                body: if (function) void else F,
                rect: Bounds,
                size: Size,
                pub fn call(context: *@This(), state: ?*State, w: *W) anyerror!R {
                    const item = context.item;
                    // A tooltip destructor can edit the element before
                    // the text and clipping scopes have been installed.
                    const base = &item.base_style;
                    const direct = display_only and if (W == @import("../window.zig").Window)
                        item.baseBeforeHitbox(state) and (state == null or state.?.active_tooltip == null)
                    else
                        state == null and item.tracked_focus_handle == null and visibleOverflow(base);
                    var style: Style = undefined;
                    if (!direct) try item.resolve(if (display_only) .prepaint else .full, state, null, w, context.app, &style);
                    const hidden = if (direct) base.visibility == .hidden else style.visibility == .hidden;
                    const display: styles.Display = if (hidden) .none else if (direct) base.display orelse .block else style.display;
                    const opacity = if (direct) base.opacity else style.opacity;
                    const text = if (direct) &base.text else &style.text;
                    const has_cursor = if (direct) base.mouse_cursor != null else style.mouse_cursor != null;
                    const overflow: g.Point(styles.Overflow) = if (direct)
                        .{ .x = base.overflow.x orelse .visible, .y = base.overflow.y orelse .visible }
                    else
                        style.overflow;
                    if (state) |s| {
                        item.active = if (s.events) |data| data.clicked.element else false;
                        if (item.tooltip_builder == null) {
                            if (s.active_tooltip) |*tip| tip.deinit();
                            s.active_tooltip = null;
                        }
                    }
                    const text_patch = if (text.isSome()) text else null;
                    if (text_patch != null) try unwrap(w.pushTextStyle(text_patch));
                    defer if (text_patch != null) w.popTextStyle();
                    const mask = if (!direct)
                        style.overflowMask(context.rect, w.remSize())
                    else if (visibleOverflow(base))
                        null
                    else
                        base.overflowMask(context.rect, w.remSize());
                    if (mask != null) try unwrap(w.pushContentMask(mask));
                    defer if (mask != null) w.popContentMask();
                    const box: ?p.Hitbox = if (item.needsHitbox(has_cursor, w, context.app))
                        try w.pointer.insertHitbox(context.rect, item.hitbox_behavior)
                    else
                        null;
                    if (box) |hit| {
                        if (state) |s| {
                            if (s.events == null) s.events = try events.Persistent.init(context.app.allocator);
                            if (item.tooltip_builder != null) {
                                if (s.active_tooltip == null) s.active_tooltip = try .init(context.app.allocator);
                                item.tooltip_id = try s.active_tooltip.?.prepaint(w, hit.bounds.intersect(hit.content_mask.bounds));
                            }
                        }
                    }
                    var offset = Point{};
                    if (item.tracked_scroll_handle) |handle| {
                        offset = handle.clamp(context.rect, context.size, try unwrap(w.elementPadding()), overflow, item.uniform_scroll_max_y);
                        item.scroll_max = handle.preciseMaxOffset();
                    }
                    const group = item.group_name != null and box != null;
                    if (group) try w.interactions.pushGroup(w, item.group_name.?, box.?, true);
                    defer if (group) w.interactions.popGroup();
                    if (opacity != null) try unwrap(w.pushElementOpacity(opacity));
                    defer if (opacity != null) w.popElementOpacity();
                    return entity.invoke(if (function) callback else context.body, .{ if (display_only) display else &style, offset, box, w, context.app });
                }
            };
            var prepare = Prepaint{ .item = self, .app = cx, .body = if (function) {} else callback, .rect = bounds, .size = content_size };
            return Methods.withOptionalStateMut(window, State, global_id, &prepare);
        }

        const TipBuilder = struct {
            build: TooltipBuild,
            data: *events.Persistent,
            pub fn call(self: *@This(), w: *W, cx: *App) !?tips.TooltipContent {
                return self.build.call(.{ w, cx });
            }
            pub fn isHovered(self: *@This(), _: *W, _: Point) bool {
                return self.data.clicks.pending_mouse_down == null;
            }
            pub fn deinit(self: *@This()) void {
                self.build.deinit();
                self.data.release();
            }
        };

        fn affectsLayout(patch: *const Patch) bool {
            var other = patch.*;
            other.background = null;
            other.border_color = null;
            other.box_shadow = null;
            other.mouse_cursor = null;
            return !other.eql(.{});
        }

        fn needsHandlers(self: *const Self, stateful: bool) bool {
            return self.bindings != null or stateful or self.hover_style != null or self.tracked_focus_handle != null or
                self.tracked_scroll_handle != null or self.group_hover_style != null;
        }

        // Plain anonymous containers do not need to build a resolved paint
        // style. A hitbox or listeners alone cannot change the style, but
        // dragging over a hitbox can run the user's canDrop predicate.
        fn directPaint(self: *const Self, w: *W, has_hitbox: bool) bool {
            if (self.hover_style != null or self.group_hover_style != null or
                self.tracked_focus_handle != null or self.tracked_scroll_handle != null or
                self.tab_group or self.debug_selector != null) return false;
            if (has_hitbox and (self.group_name != null or w.pointer.hasActiveDrag())) return false;
            return canPaintBase(&self.base_style, w);
        }

        pub inline fn canPaintBase(base: *const Patch, w: *W) bool {
            if (base.visibility == .hidden) return false;
            return @import("builtin").mode != .debug or
                (base.debug != true and base.debug_below != true and !@import("../window.zig").DebugBelow.isActive(w));
        }

        // A null style is the direct paint path. Only the unmodified
        // cursor can apply there, and no scroll handle is installed.
        fn install(self: *Self, global_id: Id, state: ?*State, style: ?*const Style, box: ?p.Hitbox, w: *W, cx: *App) !void {
            if (box) |hit| {
                const mouse_cursor = if (style) |resolved| resolved.mouse_cursor else self.base_style.mouse_cursor;
                if (w.pointer.hasActiveDrag()) {
                    if (w.pointer.dragState().activeDragCursorStyle()) |cursor| try w.pointer.setWindowCursorStyle(cursor);
                } else if (mouse_cursor) |cursor| try w.pointer.setCursorStyle(cursor, hit);
                if (self.window_control) |area| try w.pointer.insertWindowControlHitbox(area, hit.id);
            }
            const stateful = state != null and box != null;
            if (self.needsHandlers(stateful)) {
                const handlers = try self.listeners();
                handlers.cursor = self.base_style.mouse_cursor;
                handlers.hover_mode = self.hover_listener_mode;
                handlers.hover_style = self.hover_style != null;
                if (self.hover_style) |*patch| handlers.layout_hover.element = affectsLayout(patch.get());
                if (self.group_hover_style) |*group| handlers.layout_hover.group = affectsLayout(group.patch.get());
                if (self.tracked_focus_handle) |handle| handlers.focus_handle = handle.clone();
                if (self.group_active_style) |group| {
                    if (try w.interactions.groupHitbox(group.name, w)) |bound| handlers.active_group = bound.clone();
                }
                if (stateful) {
                    const active = state.?.events.?;
                    handlers.active = active.retain();
                    if (self.tooltip_builder) |builder| {
                        var provider = TipBuilder{ .build = builder.clone(), .data = active.retain() };
                        errdefer provider.deinit();
                        try state.?.active_tooltip.?.register(w, cx, box.?, provider, self.tooltip_options);
                    }
                }
                if (self.tracked_scroll_handle) |handle| {
                    if (box) |hit| {
                        const resolved = style.?;
                        handlers.scroll_handle = handle.clone();
                        handlers.settings = .{ .overflow = resolved.overflow, .viewport_size = hit.bounds.size, .line_height = w.lineHeight(), .allow_concurrent_scroll = resolved.allow_concurrent_scroll, .restrict_scroll_to_axis = resolved.restrict_scroll_to_axis, .maximum = self.scroll_max };
                    }
                }
                try handlers.install(w, cx, box);
            }
            if (@hasDecl(W, "A11y") and w.a11y.isActive() and global_id != null) {
                for (self.a11y_listeners.items) |*item| {
                    try w.a11y.addActionListener(global_id.?.hash(), item.action, item.listener);
                    item.listener.release = null;
                }
                self.a11y_listeners.clearRetainingCapacity();
            }
        }

        pub fn paint(self: *Self, global_id: Id, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!void {
            return self.paintImpl(false, global_id, inspector_id, bounds, hitbox, window, cx, callback);
        }

        /// A custom host may inspect layout fields in paintStyle or
        /// finishStyle. Only the built-in painter can skip them.
        pub fn paintDisplay(self: *Self, global_id: Id, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!void {
            if (try self.tryPaintBase(global_id, inspector_id, bounds, hitbox, window, cx, callback)) return;
            return self.paintImpl(true, global_id, inspector_id, bounds, hitbox, window, cx, callback);
        }

        /// False means no state was changed and the caller must paint
        /// through the full style path. The callback sees the unmodified
        /// display mode and can snapshot any additional base fields.
        pub inline fn tryPaintBase(self: *Self, global_id: Id, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!bool {
            if (W == @import("../window.zig").Window and global_id == null and
                window.element_states.phase == .drawing and self.directPaint(window, hitbox != null))
            {
                self.hovered = if (hitbox) |hit| hit.isHovered(&window.pointer) else null;
                try paintBase(self, &self.base_style, inspector_id, bounds, hitbox, window, cx, callback);
                return true;
            }
            return false;
        }

        /// A null item has neither handlers nor a hitbox. In that case
        /// children may still promote the Div during their own paint.
        pub inline fn paintBase(item: ?*Self, base: *const Patch, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!void {
            const opacity = base.opacity;
            if (opacity != null) try window.pushElementOpacity(opacity);
            defer if (opacity != null) window.popElementOpacity();
            // An empty ancestor mask already rejects decorations. Still
            // run every callback with its own text and clipping scopes.
            if (Decoration.hasPaint(base) and !window.contentMask().bounds.isEmpty())
                try paintDecorated(item, base, inspector_id, bounds, hitbox, window, cx, callback)
            else
                try paintBaseContents(item, base, inspector_id, bounds, hitbox, window, cx, callback);
        }

        // Keep the border and radii snapshot off the recursive stack of
        // undecorated boxes. Children can edit this element during paint.
        noinline fn paintDecorated(item: ?*Self, base: *const Patch, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!void {
            const decoration = Decoration.fromRefinement(base);
            try decoration.paint(window, bounds);
            {
                errdefer decoration.finish(window, bounds) catch {};
                try paintBaseContents(item, base, inspector_id, bounds, hitbox, window, cx, callback);
            }
            try decoration.finish(window, bounds);
        }

        inline fn paintBaseContents(item: ?*Self, base: *const Patch, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!void {
            const display = base.display orelse .block;
            const text = base.text.isSome();
            if (text) try window.pushTextStyle(&base.text);
            defer if (text) window.popTextStyle();
            const mask = if (visibleOverflow(base)) null else base.overflowMask(bounds, window.remSize());
            if (mask != null) try window.pushContentMask(mask);
            defer if (mask != null) window.popContentMask();
            if (item) |ready| {
                if (hitbox != null or ready.bindings != null) try ready.install(null, null, null, hitbox, window, cx);
            }
            try unwrap(entity.invoke(callback, .{ display, window, cx }));
            if (hitbox) |hit| try window.insertInspectorHitbox(hit.id, inspector_id, cx);
        }

        noinline fn paintImpl(self: *Self, comptime display_only: bool, global_id: Id, inspector_id: Inspector, bounds: Bounds, hitbox: ?p.Hitbox, window: *W, cx: *App, callback: anytype) anyerror!void {
            self.hovered = if (hitbox) |hit| hit.isHovered(&window.pointer) else null;
            const F = @TypeOf(callback);
            const function = @typeInfo(F) == .@"fn";
            const Paint = struct {
                item: *Self,
                app: *App,
                id: Id,
                inspector: Inspector,
                rect: Bounds,
                box: ?p.Hitbox,
                body: if (function) void else F,
                pub fn call(context: *@This(), state: ?*State, w: *W) anyerror!void {
                    const item = context.item;
                    const built_in = display_only and W == @import("../window.zig").Window;
                    var style: Style = undefined;
                    try item.resolve(if (built_in) .paint else .full, state, context.box, w, context.app, &style);
                    if (comptime std.meta.hasFn(W, "recordDebugBounds")) {
                        if (item.debug_selector) |selector| try unwrap(w.recordDebugBounds(selector, context.rect));
                    }
                    if (style.visibility == .hidden) {
                        if (item.group_hover_style) |group| {
                            if (try w.interactions.groupHitbox(group.name, w)) |ref| {
                                const transient = try Bindings.init(item.allocator);
                                defer transient.release();
                                transient.hover_group = ref.clone();
                                try transient.install(w, context.app, null);
                            }
                        }
                        return;
                    }
                    if (style.opacity != null) try unwrap(w.pushElementOpacity(style.opacity));
                    defer if (style.opacity != null) w.popElementOpacity();
                    try unwrap(w.paintStyle(context.rect, &style, context.app));
                    {
                        // Finish even if a child fails so debug depth, clipping
                        // and inherited paint state cannot leak to its siblings.
                        errdefer unwrap(w.finishStyle(context.rect, &style, context.app)) catch {};
                        const text_patch = style.textStyle();
                        if (text_patch != null) try unwrap(w.pushTextStyle(text_patch));
                        defer if (text_patch != null) w.popTextStyle();
                        const mask = style.overflowMask(context.rect, w.remSize());
                        if (mask != null) try unwrap(w.pushContentMask(mask));
                        defer if (mask != null) w.popContentMask();
                        const group_index = if (item.tab_group) item.tab_index else null;
                        const tab_stop = group_index != null or item.tracked_focus_handle != null;
                        if (tab_stop) try unwrap(w.pushElementTabGroup(group_index, if (item.tracked_focus_handle) |*handle| handle else null));
                        defer if (tab_stop) w.popElementTabGroup();
                        const debug = @import("builtin").mode == .debug and style.debug_below;
                        if (debug) w.interactions.debug_depth += 1;
                        defer if (debug) {
                            w.interactions.debug_depth -= 1;
                        };
                        if (context.box) |hit| try @import("debug.zig").paint(W, item, context.id, hit, &style, w, context.app);
                        if (item.group_hover_style) |hover| {
                            if (item.definesGroup(hover.name)) {
                                if (context.box) |box| {
                                    const handlers = try item.listeners();
                                    handlers.hover_group = try @import("context.zig").GroupHitbox.init(item.allocator, box.id);
                                }
                            } else if (try w.interactions.groupHitbox(hover.name, w)) |bound| {
                                const handlers = try item.listeners();
                                handlers.hover_group = bound.clone();
                            }
                        }
                        const group = item.group_name != null and context.box != null;
                        if (group) try w.interactions.pushGroup(w, item.group_name.?, context.box.?, false);
                        defer if (group) w.interactions.popGroup();
                        try item.install(context.id, state, &style, context.box, w, context.app);
                        try unwrap(entity.invoke(if (function) callback else context.body, .{ if (display_only) style.display else &style, w, context.app }));
                        if (comptime std.meta.hasFn(W, "insertInspectorHitbox")) {
                            if (context.box) |hit| try unwrap(w.insertInspectorHitbox(hit.id, context.inspector, context.app));
                        }
                    }
                    try unwrap(w.finishStyle(context.rect, &style, context.app));
                }
            };
            var render = Paint{ .item = self, .app = cx, .id = global_id, .inspector = inspector_id, .rect = bounds, .box = hitbox, .body = if (function) {} else callback };
            try Methods.withOptionalStateMut(window, State, global_id, &render);
        }
    };
}

test "div display traversal preserves mask, cursor, focus, scroll policy and every painter input" {
    const t = std.testing;
    const Window = @import("../window.zig").Window;
    const ts = @import("../text_system.zig");
    const c = @import("../color.zig");
    const eql = @import("../arc_cow.zig").valueEql;
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const window = try Window.create(&app, &system, .{ .viewport = g.size(g.px(160), g.px(60)) });
    defer window.destroy();
    try window.element_states.beginFrame();
    defer window.element_states.endFrame() catch unreachable;
    var item = Interactivity(Window).init(t.allocator);
    defer item.deinit();
    var focus_handle = try app.focusHandle();
    defer focus_handle.deinit();
    item.tracked_focus_handle = focus_handle.clone();
    const shadows = [_]styles.BoxShadow{.init(g.px(2), g.px(0), c.black())};
    item.base_style = .{
        .display = .grid,
        .visibility = .hidden,
        .overflow = .{ .x = .scroll, .y = .hidden },
        .allow_concurrent_scroll = true,
        .restrict_scroll_to_axis = true,
        .size = .{ .width = .from(g.px(72)) },
        .margin = .{ .top = .auto },
        .background = .from(c.blue()),
        .border_widths = .{ .bottom = .from(g.px(1)), .left = .from(g.rems(0.5)) },
        .border_color = c.red(),
        .border_style = .dashed,
        .corner_radii = .{ .top_left = .from(g.px(4)) },
        .box_shadow = &shadows,
        .text = .{ .font_family = "Editor", .line_clamp = 2 },
        .mouse_cursor = .pointing_hand,
        .opacity = 0.5,
        .debug = true,
        .debug_below = true,
    };
    try item.setConditional("focus_style", Patch{
        .display = .flex,
        .visibility = .visible,
        .overflow = .{ .y = .scroll },
        .border_widths = .{ .right = .from(g.px(3)) },
        .corner_radii = .{ .top_right = .from(g.px(5)) },
        .text = .{ .color = c.white() },
        .opacity = 0.75,
    });
    for ([_]bool{ false, true }) |focused| {
        if (focused) try window.focus(&focus_handle, &app);
        const full = try item.computeStyle(null, null, window, &app);
        try t.expectEqual(if (focused) styles.Display.flex else styles.Display.grid, full.display);
        try t.expectEqual(g.Length.from(g.px(72)), full.size.width);
        var prepaint: Style = undefined;
        try item.resolve(.prepaint, null, null, window, &app, &prepaint);
        var paint: Style = undefined;
        try item.resolve(.paint, null, null, window, &app, &paint);
        inline for (.{ "display", "overflow", "opacity", "text", "mouse_cursor", "border_widths", "border_color" }) |field| {
            try t.expect(eql(@field(full, field), @field(prepaint, field)));
            try t.expect(eql(@field(full, field), @field(paint, field)));
        }
        inline for (.{ "visibility", "allow_concurrent_scroll", "restrict_scroll_to_axis", "background", "corner_radii", "border_style", "box_shadow", "debug", "debug_below" }) |field|
            try t.expect(eql(@field(full, field), @field(paint, field)));
    }
}

test "anonymous div paint restores text after child failure and respects visibility and debug scopes" {
    const t = std.testing;
    const Window = @import("../window.zig").Window;
    const ts = @import("../text_system.zig");
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const window = try Window.create(&app, &system, .{ .viewport = .init(g.px(100), g.px(50)) });
    defer window.destroy();
    try window.element_states.beginFrame();
    defer window.element_states.endFrame() catch unreachable;
    const Child = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), display: styles.Display, w: *Window, _: *App) !void {
            self.calls += 1;
            try t.expectEqual(styles.Display.flex, display);
            try t.expectEqualStrings("Nested family", w.textStyle().font_family);
            return error.ChildFailed;
        }
    };
    var child: Child = .{};
    var container = Interactivity(Window).init(t.allocator);
    defer container.deinit();
    const patch = &container.base_style;
    patch.text.font_family = "Nested family";
    patch.display = .flex;
    const initial = window.textStyle();
    try t.expect(container.directPaint(window, false));
    try t.expectError(error.ChildFailed, container.paintDisplay(null, null, .{}, null, window, &app, &child));
    try t.expectEqual(1, child.calls);
    try t.expect(initial.eql(window.textStyle()));
    try t.expectEqual(0, window.text_style_stack.items.len);

    patch.visibility = .hidden;
    try t.expect(!container.directPaint(window, false));
    try container.paintDisplay(null, null, .{}, null, window, &app, &child);
    try t.expectEqual(1, child.calls);
    patch.visibility = null;
    patch.overflow.y = .hidden;
    try t.expect(container.directPaint(window, false));
    try t.expectError(error.ChildFailed, container.paintDisplay(null, null, .{}, null, window, &app, &child));
    try t.expectEqual(2, child.calls);
    try t.expect(window.state.balanced());
    try t.expect(initial.eql(window.textStyle()));
    patch.overflow.y = null;
    if (@import("builtin").mode == .debug) {
        try @import("../window.zig").DebugBelow.enter(window);
        defer @import("../window.zig").DebugBelow.leave(window);
        try t.expect(!container.directPaint(window, false));
    }
}

test "identified Div projects the base only while no remembered layer can override layout" {
    const t = std.testing;
    const W = @import("../window.zig").Window;
    const State = InteractiveElementState(W);
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(.init(g.px(64), g.px(36)), 1);
    defer fixture.deinit();
    const w = fixture.window;
    const cx = &fixture.app;
    try w.element_states.beginFrame();
    defer w.element_states.endFrame() catch unreachable;
    var id = try e.GlobalElementId.init(t.allocator, &.{.from("row")});
    defer id.deinit();
    var item = Interactivity(W).init(t.allocator);
    defer item.deinit();
    item.base_style = .{ .size = .{ .width = .from(g.px(40)) }, .text = .{ .font_family = "Normal" } };
    try item.setConditional("hover_style", Patch{ .size = .{ .width = .from(g.px(45)) } });
    try item.setConditional("active_style", Patch{ .size = .{ .height = .from(g.px(12)) }, .text = .{ .font_family = "Active" } });
    try item.setGroupStyle("group_hover_style", "parent", Patch{ .display = .flex });
    try item.setGroupStyle("group_active_style", "parent", Patch{ .overflow = .{ .x = .hidden } });
    const Probe = struct {
        expected: *const Style,
        item: *Interactivity(W),
        id: *const e.GlobalElementId,
        flags: usize,

        pub fn project(self: *@This(), base: *const Patch, win: *W, app: *App) !W.LayoutId {
            try t.expectEqual(0, self.flags);
            const projected = @import("../layout.zig").LayoutStyle.fromRefinement(base);
            try t.expect(projected.matches(self.expected));
            try t.expect(base.text.eql(self.expected.text));
            try t.expectError(error.StateInUse, self.item.computeStyle(self.id, null, win, app));
            return error.Projected;
        }
        pub fn call(self: *@This(), resolved: *const Style, win: *W, app: *App) !W.LayoutId {
            try t.expect(self.flags != 0);
            try t.expect(resolved.eql(self.expected.*));
            try t.expectError(error.StateInUse, self.item.computeStyle(self.id, null, win, app));
            return error.Resolved;
        }

        const Update = struct {
            flags: usize,
            pub fn call(self: *@This(), state: ?*State, _: *W) !void {
                const s = state.?;
                if (s.events == null) s.events = try events.Persistent.init(t.allocator);
                s.events.?.hover = .{ .element = self.flags & 1 != 0, .group = self.flags & 2 != 0 };
                s.events.?.clicked = .{ .element = self.flags & 4 != 0, .group = self.flags & 8 != 0 };
            }
        };
    };
    for (0..16) |flags| {
        var update = Probe.Update{ .flags = flags };
        try e.WindowMethods(W).withOptionalStateMut(w, State, &id, &update);
        const expected = try item.computeStyle(&id, null, w, cx);
        var probe = Probe{ .expected = &expected, .item = &item, .id = &id, .flags = flags };
        try t.expectError(if (flags == 0) error.Projected else error.Resolved, item.requestProjectedLayout(&id, null, w, cx, &probe));
    }
}
