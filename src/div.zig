//! GPUI Div and shared interaction APIs. Zig rewrite of elements/div.rs and
//! elements/interactivity.rs at 8033604e6b36262fd4548998ff5d0091d824ff37
//! from zed-industries/gpui under Apache-2.0.
//!
//! Build with try div(Window, allocator), then use fluent methods by value.
//! Each builder consumes its receiver. A parent takes ownership of children.
//! Before transfer, deinit the result if abandoning it. Borrowed text,
//! selectors and group names must survive the frame. Retained event handlers
//! take owned values or borrowed pointers. A callback value's deinit runs
//! after its final registration is dropped, including failed construction.
//!
//! Assign .id(...) to enable cross-frame state for click, hover listeners,
//! drag initiation, tooltips, active styles, and implicit focus or scrolling.
//! Div.check() and requestLayout surface deferred errors from fluent calls.
//! InteractionContext.checkCallbacks() surfaces errors during input dispatch.
//! Poll tooltip deadlines with the same clock as WindowPointer.Hooks.now_ns.
//! Tooltip builders may return an owned AnyView, Entity(T), TooltipContent
//! or window_pointer.AnyTooltip, optionally null. Drag constructors return
//! an owned Entity(T), AnyView or DragVisual. A retained view is cloned into
//! each frame and measured against AvailableSpace.minSize(). WindowPointer
//! must be embedded as W.pointer in every host presenting a retained view.
//!
//! Div uses Elements(W). Window provides pointer: window_pointer.WindowPointer,
//! interactions: InteractionContext(W), element_states: ElementStates, plus
//! the following hooks in addition to those required by Elements:
//!   pushTextStyle(?*const TextStyleRefinement) !void, popTextStyle() void
//!   pushContentMask(?ContentMask(Pixels)) !void, popContentMask() void
//!   pushElementOffset(Point(Pixels)) !void, popElementOffset() void
//!   pushElementOpacity(?f32) !void, popElementOpacity() void
//!   elementOffset() Point(Pixels), elementPadding() Edges(Pixels)
//!   pixelSnapPoint(Point(Pixels)) Point(Pixels)
//!   remSize() Pixels, lineHeight() Pixels, currentView() EntityId
//!   focusHandle(*App) !FocusHandle, setFocusHandle(*const FocusHandle, *App) !void
//!   focus(*const FocusHandle, *App) !void, focusedId() ?FocusId
//!   pushElementTabGroup(?isize, ?*const FocusHandle) !void, popElementTabGroup() void
//!   paintStyle(Bounds(Pixels), *const Style, *App) !void
//!   finishStyle(Bounds(Pixels), *const Style, *App) !void
//! Optional image caches use W.ImageCache and pushImageCache/popImageCache.
//! ScrollAnchor.scrollTo requires onNextFrame(callback) !void.
const scroll = @import("div/scroll.zig");
pub const ScrollHandle = scroll.ScrollHandle;
pub const ScrollAnchor = scroll.ScrollAnchor;
pub const ScrollSettings = scroll.ScrollSettings;
pub const UniformChildBounds = scroll.UniformChildBounds;
pub const LogicalPosition = scroll.LogicalPosition;
pub const RowRange = scroll.RowRange;

const tips = @import("div/tooltip.zig");
pub const Tooltip = tips.Tooltip;
pub const TooltipOptions = tips.TooltipOptions;
pub const TooltipContent = tips.TooltipContent;
pub const TooltipStatus = tips.Status;
pub const default_tooltip_show_delay_ns = tips.default_tooltip_show_delay_ns;
const contexts = @import("div/context.zig");
pub const InteractionContext = contexts.InteractionContext;
pub const Group = contexts.Group;
pub const GroupHitbox = contexts.GroupHitbox;

const events = @import("div/events.zig");
pub const DragMoveEvent = events.DragMoveEvent;
pub const DragVisual = events.DragVisual;
pub const ElementHoverState = events.ElementHoverState;
pub const ElementClickedState = events.ElementClickedState;
pub const HoverListenerMode = events.HoverListenerMode;

const interaction = @import("div/interaction.zig");
pub const Interactivity = interaction.Interactivity;
pub const InteractiveElementState = interaction.InteractiveElementState;
pub const DivInspectorState = interaction.DivInspectorState;

pub const Div = @import("div/element.zig").Div;
pub const DivFrameState = @import("div/element.zig").DivFrameState;
pub const InteractiveElement = @import("div/builders.zig").InteractiveElement;
/// Fluent stateful methods share their receiver's regular Zig type. The
/// identifier and its frame state are managed by the element protocol.
pub const StatefulInteractiveElement = InteractiveElement;
pub fn Stateful(comptime E: type) type {
    return E;
}

/// Create a div. Use divAt(W, allocator, @src()) for the precise caller location.
pub fn div(comptime W: type, allocator: @import("std").mem.Allocator) !Div(W) {
    return divAt(W, allocator, @src());
}

/// Record a caller-supplied location, including for anonymous siblings.
pub fn divAt(comptime W: type, allocator: @import("std").mem.Allocator, location: @import("std").lang.SourceLocation) !Div(W) {
    return if (@import("inspector.zig").enabled) .initAt(allocator, location) else .init(allocator);
}

test {
    _ = scroll;
    _ = tips;
    _ = contexts;
    _ = events;
    _ = interaction;
    _ = @import("div/element.zig");
    _ = @import("div/tests.zig");
    _ = @import("div/integration.zig");
}
