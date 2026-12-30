//! Reusable GPUI interactive builders. Define interactivity(self: *Self)
//! *Interactivity(W) and re-export the desired methods on a custom element.
//! Builders consume the previous value. Allocation failures are reported by
//! Interactivity.check() and by requestLayout() before any child is drawn.
const std = @import("std");
const e = @import("../element.zig");
const input = @import("../interactive.zig");
const a = @import("../a11y.zig");
const focus_types = @import("../focus.zig");
const p = @import("../window_pointer.zig");
const action = @import("../action.zig");
const scroll = @import("scroll.zig");
const events = @import("events.zig");
const cb = @import("callback.zig");
const common = @import("../element/common.zig");

pub fn InteractiveElement(comptime W: type, comptime Self: type) type {
    const Bindings = events.Bindings(W);
    return struct {
        fn bind(self: Self, comptime method: []const u8, args: anytype) Self {
            var result = self;
            const i = result.interactivity();
            // Preserve custom listener factories. For ordinary GPUI
            // interactivity the bundle is still private at its first bind.
            if (comptime @TypeOf(i) == *@import("interaction.zig").Interactivity(W)) {
                if (comptime std.mem.eql(u8, method, "addMouse")) {
                    if (i.bindings == null) {
                        i.bindings = @call(.auto, Bindings.initMouse, .{i.allocator} ++ args) catch |err| {
                            i.fail(err);
                            return result;
                        };
                        return result;
                    }
                } else if (comptime std.mem.eql(u8, method, "addClick")) {
                    if (!args[0] and i.bindings == null) {
                        i.bindings = Bindings.initClick(i.allocator, args[1]) catch |err| {
                            i.fail(err);
                            return result;
                        };
                        return result;
                    }
                }
            }
            const handlers = i.listeners() catch |err| {
                // Storage was not allocated, so consume object listeners here.
                inline for (args, 0..) |arg, index| {
                    const T = @TypeOf(arg);
                    const borrowed = comptime index == 0 and (std.mem.eql(u8, method, "setKeyContext") or std.mem.eql(u8, method, "addBoxedAction"));
                    if (comptime std.meta.hasFn(T, "deinit") and !borrowed) {
                        var owned = arg;
                        common.drop(i.allocator, &owned);
                    }
                }
                i.fail(err);
                return result;
            };
            @call(.auto, @field(Bindings, method), .{handlers} ++ args) catch |err| i.fail(err);
            return result;
        }

        pub fn id(self: Self, value: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.element_id = e.ElementId.from(value);
            return result;
        }

        pub fn group(self: Self, name: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.group_name = name;
            return result;
        }

        pub fn trackFocus(self: Self, handle: *const focus_types.FocusHandle) Self {
            var result = self;
            const i = result.interactivity();
            i.focusable = true;
            cb.replace(i.allocator, &i.tracked_focus_handle, handle.clone());
            return result;
        }

        pub fn focusable(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.focusable = true;
            return result;
        }

        pub fn tabStop(self: Self, value: bool) Self {
            var result = self;
            const i = result.interactivity();
            i.tab_stop = value;
            return result;
        }

        pub fn tabIndex(self: Self, value: isize) Self {
            var result = self;
            const i = result.interactivity();
            i.focusable = true;
            i.tab_index = value;
            i.tab_stop = true;
            return result;
        }

        pub fn tabGroup(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.tab_group = true;
            if (i.tab_index == null) i.tab_index = 0;
            return result;
        }

        pub fn keyContext(self: Self, value: anytype) Self {
            return bind(self, "setKeyContext", .{value});
        }

        pub fn debugSelector(self: Self, selector: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.debug_selector = if (@typeInfo(@TypeOf(selector)) == .@"fn") selector() else selector;
            return result;
        }

        pub fn hover(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setConditional("hover_style", builder) catch |err| i.fail(err);
            return result;
        }

        pub fn active(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setConditional("active_style", builder) catch |err| i.fail(err);
            return result;
        }

        pub fn focus(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setConditional("focus_style", builder) catch |err| i.fail(err);
            return result;
        }

        pub fn inFocus(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setConditional("in_focus_style", builder) catch |err| i.fail(err);
            return result;
        }

        pub fn focusVisible(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setConditional("focus_visible_style", builder) catch |err| i.fail(err);
            return result;
        }

        pub fn groupHover(self: Self, name: []const u8, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setGroupStyle("group_hover_style", name, builder) catch |err| i.fail(err);
            return result;
        }

        pub fn groupActive(self: Self, name: []const u8, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setGroupStyle("group_active_style", name, builder) catch |err| i.fail(err);
            return result;
        }

        pub fn onMouseDown(self: Self, button: input.MouseButton, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_down, .bubble, button, .inside, listener });
        }

        pub fn captureAnyMouseDown(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_down, .capture, null, .inside, listener });
        }

        pub fn onAnyMouseDown(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_down, .bubble, null, .inside, listener });
        }

        pub fn onMousePressure(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_pressure, .bubble, null, .inside, listener });
        }

        pub fn captureMousePressure(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_pressure, .capture, null, .inside, listener });
        }

        pub fn onMouseUp(self: Self, button: input.MouseButton, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_up, .bubble, button, .inside, listener });
        }

        pub fn captureAnyMouseUp(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_up, .capture, null, .inside, listener });
        }

        pub fn onAnyMouseUp(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_up, .bubble, null, .inside, listener });
        }

        pub fn onMouseDownOut(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_down, .capture, null, .outside, listener });
        }

        pub fn onMouseUpOut(self: Self, button: input.MouseButton, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_up, .capture, button, .outside, listener });
        }

        pub fn onMouseMove(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_move, .bubble, null, .inside, listener });
        }

        pub fn onMouseExit(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .mouse_exited, .bubble, null, .inside, listener });
        }

        pub fn onFileDropExit(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .file_drop, .bubble, null, .exit, listener });
        }

        pub fn onScroll(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .scroll, .bubble, null, .scroll, listener });
        }

        pub fn onPinch(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .pinch, .bubble, null, .inside, listener });
        }

        pub fn onBackGesture(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .back_gesture, .bubble, null, .inside, listener });
        }

        pub fn capturePinch(self: Self, listener: anytype) Self {
            return bind(self, "addMouse", .{ .pinch, .capture, null, .anywhere, listener });
        }

        pub fn onScrollWheel(self: Self, listener: anytype) Self {
            return onScroll(self, listener);
        }

        pub fn onKeyDown(self: Self, listener: anytype) Self {
            return bind(self, "addKey", .{ .key_down, .bubble, listener });
        }

        pub fn captureKeyDown(self: Self, listener: anytype) Self {
            return bind(self, "addKey", .{ .key_down, .capture, listener });
        }

        pub fn onKeyUp(self: Self, listener: anytype) Self {
            return bind(self, "addKey", .{ .key_up, .bubble, listener });
        }

        pub fn captureKeyUp(self: Self, listener: anytype) Self {
            return bind(self, "addKey", .{ .key_up, .capture, listener });
        }

        pub fn onModifiersChanged(self: Self, listener: anytype) Self {
            return bind(self, "addKey", .{ .modifiers_changed, .bubble, listener });
        }

        pub fn onAction(self: Self, comptime T: type, listener: anytype) Self {
            return bind(self, "addAction", .{ T, .bubble, listener });
        }

        pub fn captureAction(self: Self, comptime T: type, listener: anytype) Self {
            return bind(self, "addAction", .{ T, .capture, listener });
        }

        pub fn onDragMove(self: Self, comptime T: type, listener: anytype) Self {
            return bind(self, "addDragMove", .{ T, listener });
        }

        pub fn onDrop(self: Self, comptime T: type, listener: anytype) Self {
            return bind(self, "addDrop", .{ T, listener });
        }

        pub fn dragOver(self: Self, comptime T: type, listener: anytype) Self {
            return bind(self, "addDragStyle", .{ T, listener });
        }

        pub fn externalDragPayload(self: Self, comptime T: type, listener: anytype) Self {
            return bind(self, "setExternal", .{ T, listener });
        }

        pub fn onBoxedAction(self: Self, value: action.Action, listener: anytype) Self {
            return bind(self, "addBoxedAction", .{ value, listener });
        }

        pub fn onDrag(self: Self, value: anytype, listener: anytype) Self {
            return bind(self, "setDrag", .{ value, listener });
        }

        pub fn groupDragOver(self: Self, comptime T: type, name: []const u8, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setGroupDragStyle(T, name, builder) catch |err| i.fail(err);
            return result;
        }

        pub fn onClick(self: Self, listener: anytype) Self {
            return bind(self, "addClick", .{ false, listener });
        }

        pub fn onAuxClick(self: Self, listener: anytype) Self {
            return bind(self, "addClick", .{ true, listener });
        }

        pub fn onHover(self: Self, listener: anytype) Self {
            return bind(self, "setHover", .{listener});
        }

        pub fn canDrop(self: Self, listener: anytype) Self {
            return bind(self, "setCanDrop", .{listener});
        }

        pub fn hoverListenerMode(self: Self, mode: events.HoverListenerMode) Self {
            var result = self;
            const i = result.interactivity();
            i.hover_listener_mode = mode;
            return result;
        }

        pub fn occlude(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.hitbox_behavior = .block_mouse;
            return result;
        }

        pub fn blockMouseExceptScroll(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.hitbox_behavior = .block_mouse_except_scroll;
            return result;
        }

        pub fn windowControlArea(self: Self, area: p.WindowControlArea) Self {
            var result = self;
            const i = result.interactivity();
            i.window_control = area;
            return result;
        }

        pub fn role(self: Self, value: a.Role) Self {
            var result = self;
            const i = result.interactivity();
            i.override_role = value;
            return result;
        }

        pub fn accessibilityId(self: Self, value: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("author_id", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaLabel(self: Self, value: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("label", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaDescription(self: Self, value: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("description", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaKeyshortcuts(self: Self, value: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("keyshortcuts", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaSelected(self: Self, value: bool) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("selected", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaDisabled(self: Self, value: bool) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("disabled", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaExpanded(self: Self, value: bool) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("expanded", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaToggled(self: Self, value: a.Toggled) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("toggled", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaNumericValue(self: Self, value: f64) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("numeric_value", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaNumericValueStep(self: Self, value: f64) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("numeric_value_step", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaMinNumericValue(self: Self, value: f64) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("min_numeric_value", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaMaxNumericValue(self: Self, value: f64) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("max_numeric_value", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaValue(self: Self, value: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("value", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaPlaceholder(self: Self, value: []const u8) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("placeholder", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaOrientation(self: Self, value: a.Orientation) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("orientation", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaLevel(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("level", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaPositionInSet(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("position_in_set", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaSizeOfSet(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("size_of_set", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaRowIndex(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("row_index", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaColumnIndex(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("column_index", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaRowCount(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("row_count", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaColumnCount(self: Self, value: usize) Self {
            var result = self;
            const i = result.interactivity();
            i.setAria("column_count", value) catch |err| i.fail(err);
            return result;
        }

        pub fn ariaActiveDescendant(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.report_active_descendant_focus = true;
            return result;
        }

        pub fn a11ySyntheticChildren(self: Self, listener: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setSynthetic(listener) catch |err| i.fail(err);
            return result;
        }

        pub fn onA11yAction(self: Self, kind: a.Action, listener: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.addA11yAction(kind, listener) catch |err| i.fail(err);
            return result;
        }

        pub fn overflowScroll(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.base_style.overflow.x = .scroll;
            i.base_style.overflow.y = .scroll;
            return result;
        }

        pub fn overflowXScroll(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.base_style.overflow.x = .scroll;
            return result;
        }

        pub fn overflowYScroll(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.base_style.overflow.y = .scroll;
            return result;
        }

        pub fn restrictScrollToAxis(self: Self) Self {
            var result = self;
            const i = result.interactivity();
            i.base_style.restrict_scroll_to_axis = true;
            return result;
        }

        pub fn trackScroll(self: Self, handle: scroll.ScrollHandle) Self {
            var result = self;
            const i = result.interactivity();
            cb.replace(i.allocator, &i.tracked_scroll_handle, handle.clone());
            return result;
        }

        pub fn anchorScroll(self: Self, anchor: ?scroll.ScrollAnchor) Self {
            var result = self;
            const i = result.interactivity();
            cb.replace(i.allocator, &i.scroll_anchor, if (anchor) |value| value.clone() else null);
            return result;
        }

        pub fn tooltip(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setTooltip(false, builder) catch |err| i.fail(err);
            return result;
        }

        pub fn hoverableTooltip(self: Self, builder: anytype) Self {
            var result = self;
            const i = result.interactivity();
            i.setTooltip(true, builder) catch |err| i.fail(err);
            return result;
        }

        pub fn tooltipShowDelay(self: Self, ns: u64) Self {
            var result = self;
            const i = result.interactivity();
            i.tooltip_options.show_delay_ns = ns;
            return result;
        }
    };
}
