//! Text input, native selection and IME composition. Zig rewrite under Apache-2.0
//! of zed-industries/gpui crates/gpui/src/input.rs and the text input portions
//! of crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Bind InputHandler(Window, App, ClipboardItem) once for the application.
//! During paint, move an Entity(View) into ElementInputHandler(View).init,
//! then box the element with InputHandler.init. Direct handlers can be boxed
//! the same way. PlatformInputHandler(Handler, AsyncWindowContext, FocusId)
//! owns the box and the context. Move these owners, never bit-copy to retain.
//! App.updateEntity follows entity.zig and returns the callback's result.
//! AsyncWindowContext.update must enter the window synchronously or return an
//! error without invoking the callback. No callback retains borrowed arguments.
//!
//! Keep TextInputState(PlatformHandler) per window. Before paint, take the
//! previous platform handler back into frame records. Retain each successful
//! handleInput registration there and move the last into finishFrame. This
//! keeps the field identity stable while the adapter changes between frames.
//!
//! All document offsets are UTF-16 code units. Text passed to edits is borrowed
//! UTF-8 for the duration of the call. textForRange and selectionBoundsForRange
//! return caller-owned slices to free with the supplied allocator. Paste takes
//! ownership even on failure. A custom paste method must release or move its item.
//! Editable views should report their length or a bounded editable range, honor
//! native selection changes and batch selection geometry by line or shaped run.
//!
//! After app-driven edits notify the window about content or selection changes.
//! A focused field can have a dismissed keyboard. Request it from a gesture,
//! never unconditionally on repaint.

const std = @import("std");
const geometry = @import("geometry.zig");
const entity = @import("entity.zig");
const handlers = @import("input/handler.zig");
const platform = @import("input/platform.zig");
const frame = @import("input/frame.zig");

pub const EntityInputHandler = handlers.EntityInputHandler;
pub const ElementInputHandler = handlers.ElementInputHandler;
pub const InputHandler = handlers.InputHandler;
pub const PlatformInputHandler = platform.PlatformInputHandler;
pub const TextInputState = frame.TextInputState;
pub const TextInputWindow = frame.TextInputWindow;

pub const Bounds = geometry.Bounds(geometry.Pixels);
pub const Point = geometry.Point(geometry.Pixels);

/// Half-open UTF-16 range. The view decides how to adjust invalid boundaries,
/// including offsets inside a surrogate pair. The adapters preserve both ends.
pub const UTF16Range = struct {
    start: usize,
    end: usize,

    pub fn init(start: usize, end: usize) UTF16Range {
        return .{ .start = start, .end = end };
    }

    pub fn caret(offset: usize) UTF16Range {
        return .init(offset, offset);
    }
};

/// A reversed selection has its head at the lower endpoint.
pub const UTF16Selection = struct {
    range: UTF16Range,
    reversed: bool = false,
};

/// Automatic capitalization applied by software keyboards.
pub const Autocapitalize = enum {
    none,
    words,
    sentences,
    characters,

    pub const default: Autocapitalize = .none;
};

/// Presentation hint for the confirm key. The key still sends ordinary input.
pub const TextInputAction = enum {
    unspecified,
    enter,
    done,
    go,
    next,
    previous,
    search,
    send,

    pub const default: TextInputAction = .unspecified;
};

/// Platform assistance for the focused region. All assistance defaults to off.
/// iOS and web apply every field. Wayland forwards all except input_action as
/// hints to the input method. Desktop macOS, Windows and X11 ignore them.
pub const TextInputConfiguration = struct {
    autocorrect: bool = false,
    autocapitalize: Autocapitalize = .default,
    suggestions: bool = false,
    input_action: TextInputAction = .default,

    pub fn eql(self: TextInputConfiguration, other: TextInputConfiguration) bool {
        return std.meta.eql(self, other);
    }
};

/// Native text services use these events to invalidate cached editor state.
pub const TextInputStateChange = enum {
    focus_gained,
    focus_lost,
    selection_changed,
    content_changed,
};

/// System-reserved regions, including the software keyboard.
pub const WindowInsets = struct {
    safe_area: geometry.Edges(geometry.Pixels) = .{},
    ime: geometry.Edges(geometry.Pixels) = .{},
    corner_radii: geometry.Corners(geometry.Pixels) = .{},

    /// System and keyboard regions may overlap. Avoid the larger inset on each edge.
    pub fn effective(self: WindowInsets) geometry.Edges(geometry.Pixels) {
        return .{
            .top = self.safe_area.top.max(self.ime.top),
            .right = self.safe_area.right.max(self.ime.right),
            .bottom = self.safe_area.bottom.max(self.ime.bottom),
            .left = self.safe_area.left.max(self.ime.left),
        };
    }

    pub fn eql(self: WindowInsets, other: WindowInsets) bool {
        return self.safe_area.eql(other.safe_area) and self.ime.eql(other.ime) and
            self.corner_radii.eql(other.corner_radii);
    }
};

/// Position the candidate panel at the start of the composing part of the
/// current visual line. Outside composition it follows the selection head.
/// The callback is a function or stateful call(range) returning ?Bounds.
pub fn computeImeCandidateBounds(marked_range: ?UTF16Range, selection: UTF16Selection, bounds_for_range: anytype) ?Bounds {
    const marked = marked_range orelse {
        const head = if (selection.reversed) selection.range.start else selection.range.end;
        return entity.invoke(bounds_for_range, .{UTF16Range.caret(head)});
    };

    var line_start = marked.start;
    // During composition the platform uses the end even for reversed selections.
    const caret = selection.range.end;
    if (entity.invoke(bounds_for_range, .{UTF16Range.caret(caret)})) |caret_bounds| {
        var i = caret;
        while (i > marked.start) {
            i -= 1;
            const b = entity.invoke(bounds_for_range, .{UTF16Range.caret(i)}) orelse continue;
            if (b.origin.y.sub(caret_bounds.origin.y).abs().cmp(geometry.px(0.1)) == .gt) {
                line_start = i + 1;
                break;
            }
        }
    }
    return entity.invoke(bounds_for_range, .{UTF16Range.caret(line_start)});
}

test {
    _ = @import("input/tests.zig");
}
