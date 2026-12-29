//! Zig rewrite under Apache-2.0 of crates/gpui/src/input.rs and the InputHandler
//! trait in crates/gpui/src/platform.rs from zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Entity = @import("../entity.zig").Entity;
const input = @import("../input.zig");
const Range = input.UTF16Range;
const Selection = input.UTF16Selection;
const Configuration = input.TextInputConfiguration;
const Bounds = input.Bounds;
const Point = input.Point;

// Shared defaults for direct handlers and views. Each runs inside the same
// update as an override, including the default paste's call to replace.
const Defaults = struct {
    fn paste(target: anytype, item: anytype, window: anytype, cx: anytype) Allocator.Error!void {
        var owned = item;
        defer owned.deinit();
        if (comptime @typeInfo(@TypeOf(@TypeOf(item).text)).@"fn".param_types.len == 2) {
            const a = if (@hasField(@TypeOf(cx.*), "app")) cx.app.allocator else cx.allocator;
            const text = (try owned.text(a)) orelse return;
            defer a.free(text);
            return target.replaceTextInRange(null, text, window, cx);
        }
        if (owned.text()) |text| return target.replaceTextInRange(null, text, window, cx);
    }

    fn selectionBoundsForRange(_: anytype, _: Allocator, _: Range, _: anytype, _: anytype) []Bounds {
        return &.{};
    }

    fn viewSelectionBoundsForRange(_: anytype, _: Allocator, _: Range, _: Bounds, _: anytype, _: anytype) []Bounds {
        return &.{};
    }

    fn setSelectedTextRange(_: anytype, _: Range, _: anytype, _: anytype) void {}
    fn elementBounds(_: anytype, _: anytype, _: anytype) ?Bounds {
        return null;
    }
    fn textLengthUtf16(_: anytype, _: anytype, _: anytype) ?usize {
        return null;
    }
    fn acceptsTextInput(_: anytype, _: anytype, _: anytype) bool {
        return true;
    }
    fn prefersImeForPrintableKeys(_: anytype, _: anytype, _: anytype) bool {
        return false;
    }
    fn textInputConfiguration(_: anytype, _: anytype, _: anytype) Configuration {
        return .{};
    }
    fn textInputEditableRange(_: anytype, _: anytype, _: anytype) ?Range {
        return null;
    }
};

/// Resolve the view interface at compile time. The eight required methods take
/// *View, their input arguments, *Window and the view's *Context. Both
/// boundsForRange and selectionBoundsForRange take the painted element bounds
/// immediately before *Window.
/// See InputHandler for the other argument and result types. Views can use
/// *const View for markedTextRange and acceptsTextInput.
pub fn EntityInputHandler(comptime View: type) type {
    return Methods(View, true);
}

fn Methods(comptime T: type, comptime view: bool) type {
    for (.{
        "selectedTextRange",
        "markedTextRange",
        "textForRange",
        "replaceTextInRange",
        "replaceAndMarkTextInRange",
        "unmarkText",
        "boundsForRange",
        "characterIndexForPoint",
    }) |name| {
        if (!std.meta.hasFn(T, name)) @compileError(@typeName(T) ++ " must implement " ++ name);
    }
    return struct {
        pub const selectedTextRange = T.selectedTextRange;
        pub const markedTextRange = T.markedTextRange;
        pub const textForRange = T.textForRange;
        pub const replaceTextInRange = T.replaceTextInRange;
        pub const replaceAndMarkTextInRange = T.replaceAndMarkTextInRange;
        pub const unmarkText = T.unmarkText;
        pub const boundsForRange = T.boundsForRange;
        pub const characterIndexForPoint = T.characterIndexForPoint;

        pub const paste = if (@hasDecl(T, "paste")) T.paste else Defaults.paste;
        pub const selectionBoundsForRange = if (@hasDecl(T, "selectionBoundsForRange"))
            T.selectionBoundsForRange
        else if (view)
            Defaults.viewSelectionBoundsForRange
        else
            Defaults.selectionBoundsForRange;
        pub const setSelectedTextRange = if (@hasDecl(T, "setSelectedTextRange")) T.setSelectedTextRange else Defaults.setSelectedTextRange;
        pub const textLengthUtf16 = if (@hasDecl(T, "textLengthUtf16")) T.textLengthUtf16 else Defaults.textLengthUtf16;
        pub const acceptsTextInput = if (@hasDecl(T, "acceptsTextInput")) T.acceptsTextInput else Defaults.acceptsTextInput;
        pub const textInputConfiguration = if (@hasDecl(T, "textInputConfiguration")) T.textInputConfiguration else Defaults.textInputConfiguration;
        pub const textInputEditableRange = if (@hasDecl(T, "textInputEditableRange")) T.textInputEditableRange else Defaults.textInputEditableRange;
    };
}

/// Adapts a strongly held entity and its painted geometry to InputHandler.
/// Every view operation, including reads, enters Entity.update exactly once.
pub fn ElementInputHandler(comptime View: type) type {
    const ViewMethods = EntityInputHandler(View);
    return struct {
        const Self = @This();
        view: Entity(View),
        element_bounds: Bounds,

        /// Takes ownership of view. Pass try view.clone() to retain another handle.
        pub fn init(element_bounds: Bounds, view: Entity(View)) Self {
            return .{ .element_bounds = element_bounds, .view = view };
        }

        pub fn deinit(self: *Self) void {
            self.view.deinit();
            self.* = undefined;
        }

        // A platform text service may query during a conflicting entity
        // update. Return an unavailable response rather than exposing a
        // partially written buffer. Surface the conflict via checkEffects.
        fn access(comptime Result: type, app: anytype, result: anytype) Result {
            if (comptime Result == @TypeOf(result)) return result;
            return result catch |err| {
                if (@typeInfo(Result) == .error_union and err == error.OutOfMemory) return error.OutOfMemory;
                app.recordEffectError(err);
                const Payload = if (@typeInfo(Result) == .error_union) @typeInfo(Result).error_union.payload else Result;
                if (Payload == void) return;
                if (Payload == bool) return false;
                if (Payload == Configuration) return .{};
                if (Payload == []Bounds) return &.{};
                return null;
            };
        }

        fn update(self: *Self, comptime Result: type, comptime method: anytype, args: anytype, window: anytype, app: anytype) Result {
            const Call = struct {
                arguments: @TypeOf(args),
                win: @TypeOf(window),

                pub fn call(cb: @This(), view: *View, cx: anytype) Result {
                    return @call(.auto, method, .{view} ++ cb.arguments ++ .{ cb.win, cx });
                }
            };
            return access(Result, app, self.view.update(app, Call{ .arguments = args, .win = window }));
        }

        pub fn selectedTextRange(self: *Self, ignore_disabled_input: bool, window: anytype, app: anytype) ?Selection {
            return self.update(?Selection, ViewMethods.selectedTextRange, .{ignore_disabled_input}, window, app);
        }

        pub fn markedTextRange(self: *Self, window: anytype, app: anytype) ?Range {
            return self.update(?Range, ViewMethods.markedTextRange, .{}, window, app);
        }

        pub fn textForRange(self: *Self, allocator: Allocator, range: Range, adjusted: *?Range, window: anytype, app: anytype) Allocator.Error!?[]u8 {
            return self.update(Allocator.Error!?[]u8, ViewMethods.textForRange, .{ allocator, range, adjusted }, window, app);
        }

        pub fn replaceTextInRange(self: *Self, range: ?Range, text: []const u8, window: anytype, app: anytype) Allocator.Error!void {
            return self.update(Allocator.Error!void, ViewMethods.replaceTextInRange, .{ range, text }, window, app);
        }

        pub fn replaceAndMarkTextInRange(self: *Self, range: ?Range, text: []const u8, selection: ?Range, window: anytype, app: anytype) Allocator.Error!void {
            return self.update(Allocator.Error!void, ViewMethods.replaceAndMarkTextInRange, .{ range, text, selection }, window, app);
        }

        pub fn unmarkText(self: *Self, window: anytype, app: anytype) void {
            return self.update(void, ViewMethods.unmarkText, .{}, window, app);
        }

        /// Retain ownership until the app has entered the entity update. Even
        /// a rejected update must release the clipboard item's resources.
        pub fn paste(self: *Self, item: anytype, window: anytype, app: anytype) Allocator.Error!void {
            const Call = struct {
                pending: ?@TypeOf(item),
                win: @TypeOf(window),

                pub fn call(cb: *@This(), view: *View, cx: anytype) Allocator.Error!void {
                    const owned = cb.pending.?;
                    cb.pending = null;
                    return ViewMethods.paste(view, owned, cb.win, cx);
                }
            };
            var cb = Call{ .pending = item, .win = window };
            defer if (cb.pending) |*unused| unused.deinit();
            return access(Allocator.Error!void, app, self.view.update(app, &cb));
        }

        pub fn boundsForRange(self: *Self, range: Range, window: anytype, app: anytype) ?Bounds {
            return self.update(?Bounds, ViewMethods.boundsForRange, .{ range, self.element_bounds }, window, app);
        }

        pub fn selectionBoundsForRange(self: *Self, allocator: Allocator, range: Range, window: anytype, app: anytype) Allocator.Error![]Bounds {
            return self.update(Allocator.Error![]Bounds, ViewMethods.selectionBoundsForRange, .{ allocator, range, self.element_bounds }, window, app);
        }

        pub fn characterIndexForPoint(self: *Self, point: Point, window: anytype, app: anytype) ?usize {
            return self.update(?usize, ViewMethods.characterIndexForPoint, .{point}, window, app);
        }

        pub fn setSelectedTextRange(self: *Self, range: Range, window: anytype, app: anytype) void {
            return self.update(void, ViewMethods.setSelectedTextRange, .{range}, window, app);
        }

        pub fn elementBounds(self: *Self, _: anytype, _: anytype) ?Bounds {
            return self.element_bounds;
        }

        pub fn textLengthUtf16(self: *Self, window: anytype, app: anytype) ?usize {
            return self.update(?usize, ViewMethods.textLengthUtf16, .{}, window, app);
        }

        pub fn acceptsTextInput(self: *Self, window: anytype, app: anytype) bool {
            return self.update(bool, ViewMethods.acceptsTextInput, .{}, window, app);
        }

        /// The element adapter ties IME preference directly to acceptance.
        pub fn prefersImeForPrintableKeys(self: *Self, window: anytype, app: anytype) bool {
            return self.acceptsTextInput(window, app);
        }

        pub fn textInputConfiguration(self: *Self, window: anytype, app: anytype) Configuration {
            return self.update(Configuration, ViewMethods.textInputConfiguration, .{}, window, app);
        }

        pub fn textInputEditableRange(self: *Self, window: anytype, app: anytype) ?Range {
            return self.update(?Range, ViewMethods.textInputEditableRange, .{}, window, app);
        }
    };
}

/// An owning, type-erased native text input target. Concrete handlers implement
/// the same methods, substituting their own receiver. Methods returning
/// Allocator.Error!T may also be implemented with an infallible T result.
/// Items provide deinit and either borrowed text() or owned text(allocator).
pub fn InputHandler(comptime WindowType: type, comptime AppType: type, comptime Item: type) type {
    return struct {
        const Self = @This();
        pub const Window = WindowType;
        pub const App = AppType;
        pub const ClipboardItem = Item;

        allocator: Allocator,
        ptr: *anyopaque,
        vtable: *const VTable,

        // Only the receiver is erased. Each slot checks its arguments and result
        // against the concrete method, including generic element methods.
        fn Method(comptime Args: type, comptime Result: type) type {
            return struct {
                call: *const fn (*anyopaque, Args, *Window, *App) Result,

                fn init(comptime T: type, comptime method: anytype) @This() {
                    return .{ .call = struct {
                        fn invoke(raw: *anyopaque, args: Args, window: *Window, app: *App) Result {
                            const target: *T = @ptrCast(@alignCast(raw));
                            return @call(.auto, method, .{target} ++ args ++ .{ window, app });
                        }
                    }.invoke };
                }
            };
        }

        const VTable = struct {
            destroy: *const fn (*anyopaque, Allocator) void,
            apple_press_and_hold_enabled: *const fn (*anyopaque) bool,
            selected_text_range: Method(struct { bool }, ?Selection),
            marked_text_range: Method(NoArgs, ?Range),
            text_for_range: Method(struct { Allocator, Range, *?Range }, Allocator.Error!?[]u8),
            replace_text_in_range: Method(struct { ?Range, []const u8 }, Allocator.Error!void),
            replace_and_mark_text_in_range: Method(struct { ?Range, []const u8, ?Range }, Allocator.Error!void),
            unmark_text: Method(NoArgs, void),
            paste: Method(struct { Item }, Allocator.Error!void),
            bounds_for_range: Method(struct { Range }, ?Bounds),
            selection_bounds_for_range: Method(struct { Allocator, Range }, Allocator.Error![]Bounds),
            character_index_for_point: Method(struct { Point }, ?usize),
            set_selected_text_range: Method(struct { Range }, void),
            element_bounds: Method(NoArgs, ?Bounds),
            text_length_utf16: Method(NoArgs, ?usize),
            accepts_text_input: Method(NoArgs, bool),
            prefers_ime_for_printable_keys: Method(NoArgs, bool),
            text_input_configuration: Method(NoArgs, Configuration),
            text_input_editable_range: Method(NoArgs, ?Range),
        };
        const NoArgs = @TypeOf(.{});

        /// Moves value into a box on success only. An owned handler can expose
        /// deinit() or deinit(allocator) to release its own resources.
        pub fn init(allocator: Allocator, value: anytype) Allocator.Error!Self {
            const T = @TypeOf(value);
            const M = Methods(T, false);
            const Adapter = struct {
                fn destroy(raw: *anyopaque, a: Allocator) void {
                    const target: *T = @ptrCast(@alignCast(raw));
                    if (std.meta.hasFn(T, "deinit")) {
                        if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
                            target.deinit(a)
                        else
                            target.deinit();
                    }
                    a.destroy(target);
                }

                fn applePressAndHold(raw: *anyopaque) bool {
                    const target: *T = @ptrCast(@alignCast(raw));
                    return if (@hasDecl(T, "applePressAndHoldEnabled")) target.applePressAndHoldEnabled() else true;
                }

                const table: VTable = .{
                    .destroy = destroy,
                    .apple_press_and_hold_enabled = applePressAndHold,
                    .selected_text_range = .init(T, M.selectedTextRange),
                    .marked_text_range = .init(T, M.markedTextRange),
                    .text_for_range = .init(T, M.textForRange),
                    .replace_text_in_range = .init(T, M.replaceTextInRange),
                    .replace_and_mark_text_in_range = .init(T, M.replaceAndMarkTextInRange),
                    .unmark_text = .init(T, M.unmarkText),
                    .paste = .init(T, M.paste),
                    .bounds_for_range = .init(T, M.boundsForRange),
                    .selection_bounds_for_range = .init(T, M.selectionBoundsForRange),
                    .character_index_for_point = .init(T, M.characterIndexForPoint),
                    .set_selected_text_range = .init(T, M.setSelectedTextRange),
                    .element_bounds = .init(T, if (@hasDecl(T, "elementBounds")) T.elementBounds else Defaults.elementBounds),
                    .text_length_utf16 = .init(T, M.textLengthUtf16),
                    .accepts_text_input = .init(T, M.acceptsTextInput),
                    .prefers_ime_for_printable_keys = .init(T, if (@hasDecl(T, "prefersImeForPrintableKeys")) T.prefersImeForPrintableKeys else Defaults.prefersImeForPrintableKeys),
                    .text_input_configuration = .init(T, M.textInputConfiguration),
                    .text_input_editable_range = .init(T, M.textInputEditableRange),
                };
            };
            const ptr = try allocator.create(T);
            ptr.* = value;
            return .{ .allocator = allocator, .ptr = ptr, .vtable = &Adapter.table };
        }

        pub fn deinit(self: *Self) void {
            self.vtable.destroy(self.ptr, self.allocator);
            self.* = undefined;
        }

        /// Pass true when querying the caret even if insertion is disabled.
        pub fn selectedTextRange(self: *Self, ignore_disabled_input: bool, window: *Window, app: *App) ?Selection {
            return self.vtable.selected_text_range.call(self.ptr, .{ignore_disabled_input}, window, app);
        }

        /// Document range of the active composition, if any.
        pub fn markedTextRange(self: *Self, window: *Window, app: *App) ?Range {
            return self.vtable.marked_text_range.call(self.ptr, .{}, window, app);
        }

        /// Return owned UTF-8. The editor can write the actual range to adjusted.
        pub fn textForRange(self: *Self, allocator: Allocator, range: Range, adjusted: *?Range, window: *Window, app: *App) Allocator.Error!?[]u8 {
            return self.vtable.text_for_range.call(self.ptr, .{ allocator, range, adjusted }, window, app);
        }

        /// Commit text. Null lets the editor choose the current replacement range.
        pub fn replaceTextInRange(self: *Self, range: ?Range, text: []const u8, window: *Window, app: *App) Allocator.Error!void {
            return self.vtable.replace_text_in_range.call(self.ptr, .{ range, text }, window, app);
        }

        /// Replace and mark composing text with the IME's optional new selection.
        pub fn replaceAndMarkTextInRange(self: *Self, range: ?Range, text: []const u8, selection: ?Range, window: *Window, app: *App) Allocator.Error!void {
            return self.vtable.replace_and_mark_text_in_range.call(self.ptr, .{ range, text, selection }, window, app);
        }

        pub fn unmarkText(self: *Self, window: *Window, app: *App) void {
            self.vtable.unmark_text.call(self.ptr, .{}, window, app);
        }

        /// Consumes the full item. By default only plain text is inserted.
        pub fn paste(self: *Self, item: Item, window: *Window, app: *App) Allocator.Error!void {
            return self.vtable.paste.call(self.ptr, .{item}, window, app);
        }

        /// First rectangle of a range in window coordinates, for IME placement.
        pub fn boundsForRange(self: *Self, range: Range, window: *Window, app: *App) ?Bounds {
            return self.vtable.bounds_for_range.call(self.ptr, .{range}, window, app);
        }

        /// Owned line/run fragments in document order. Empty if unavailable.
        pub fn selectionBoundsForRange(self: *Self, allocator: Allocator, range: Range, window: *Window, app: *App) Allocator.Error![]Bounds {
            return self.vtable.selection_bounds_for_range.call(self.ptr, .{ allocator, range }, window, app);
        }

        pub fn characterIndexForPoint(self: *Self, point: Point, window: *Window, app: *App) ?usize {
            return self.vtable.character_index_for_point.call(self.ptr, .{point}, window, app);
        }

        /// Native selection handles and system commands can move the selection.
        pub fn setSelectedTextRange(self: *Self, range: Range, window: *Window, app: *App) void {
            self.vtable.set_selected_text_range.call(self.ptr, .{range}, window, app);
        }

        pub fn elementBounds(self: *Self, window: *Window, app: *App) ?Bounds {
            return self.vtable.element_bounds.call(self.ptr, .{}, window, app);
        }

        pub fn textLengthUtf16(self: *Self, window: *Window, app: *App) ?usize {
            return self.vtable.text_length_utf16.call(self.ptr, .{}, window, app);
        }

        /// False requests raw repeats. The default allows system press-and-hold.
        pub fn applePressAndHoldEnabled(self: *Self) bool {
            return self.vtable.apple_press_and_hold_enabled(self.ptr);
        }

        pub fn acceptsTextInput(self: *Self, window: *Window, app: *App) bool {
            return self.vtable.accepts_text_input.call(self.ptr, .{}, window, app);
        }

        /// Direct handlers default to raw printable keys before IME dispatch.
        pub fn prefersImeForPrintableKeys(self: *Self, window: *Window, app: *App) bool {
            return self.vtable.prefers_ime_for_printable_keys.call(self.ptr, .{}, window, app);
        }

        pub fn textInputConfiguration(self: *Self, window: *Window, app: *App) Configuration {
            return self.vtable.text_input_configuration.call(self.ptr, .{}, window, app);
        }

        /// Bound the mirrored IME buffer around the selection. Null is unbounded.
        /// If the selection spans a boundary the backend must degrade its context
        /// instead of widening this range.
        pub fn textInputEditableRange(self: *Self, window: *Window, app: *App) ?Range {
            return self.vtable.text_input_editable_range.call(self.ptr, .{}, window, app);
        }
    };
}
