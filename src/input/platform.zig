//! Zig rewrite under Apache-2.0 of PlatformInputHandler and text input cursor
//! handling in zed-industries/gpui crates/gpui/src/platform.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Keystroke = @import("../keystroke.zig").Keystroke;
const input = @import("../input.zig");
const Range = input.UTF16Range;
const Selection = input.UTF16Selection;
const Bounds = input.Bounds;
const Point = input.Point;

fn hideCursorForTextInput(text: []const u8, app: anytype) void {
    if (comptime @hasField(@TypeOf(app.*), "runtime")) {
        if (text.len != 0 and app.cursor_hide_mode.hidesOnTyping()) {
            if (app.runtime) |rt| rt.platform.hideCursorUntilMouseMoves();
        }
    } else if (text.len != 0 and app.cursor_hide_mode.hidesOnTyping()) {
        app.platform.hideCursorUntilMouseMoves();
    }
}

fn Result(comptime method: anytype) type {
    return @typeInfo(@TypeOf(method)).@"fn".return_type.?;
}

/// Native input bridge. AsyncWindowContext.update(callback) synchronously calls
/// callback.call(*Window, *App) once or returns an error without invoking it.
/// The context can expose deinit(). Window supplies isFocused(id),
/// hasPendingKeystrokes() and a borrowed contextStack(). App exposes keymap,
/// cursor_hide_mode.hidesOnTyping() and platform.hideCursorUntilMouseMoves().
/// FocusId is a copyable identity that stays stable across repaints.
pub fn PlatformInputHandler(comptime Handler: type, comptime AsyncWindowContext: type, comptime Id: type) type {
    const Item = Handler.ClipboardItem;
    return struct {
        const Self = @This();
        pub const Window = Handler.Window;
        pub const App = Handler.App;
        pub const FocusId = Id;
        pub const computeImeCandidateBounds = input.computeImeCandidateBounds;

        cx: AsyncWindowContext,
        handler: Handler,
        focus_id: ?Id = null,

        /// Takes ownership of both arguments.
        pub fn init(cx: AsyncWindowContext, handler: Handler) Self {
            return .{ .cx = cx, .handler = handler };
        }

        pub fn deinit(self: *Self) void {
            if (std.meta.hasFn(AsyncWindowContext, "deinit")) self.cx.deinit();
            self.handler.deinit();
            self.* = undefined;
        }

        /// Consumes self and returns the registered handler.
        pub fn withFocus(self: Self, id: Id) Self {
            var registered = self;
            registered.focus_id = id;
            return registered;
        }

        pub fn focusId(self: *const Self) ?Id {
            return self.focus_id;
        }

        // Keep the handler result separate from the window lookup error. Losing
        // the window yields the operation's platform default. A real allocation
        // failure inside a live editor remains visible to the caller.
        fn update(self: *Self, comptime method: anytype, args: anytype, fallback: Result(method)) Result(method) {
            const Call = struct {
                arguments: @TypeOf(args),
                result: Result(method),

                pub fn call(cb: *@This(), window: *Window, app: *App) void {
                    cb.result = @call(.auto, method, cb.arguments ++ .{ window, app });
                }
            };
            var cb = Call{ .arguments = args, .result = fallback };
            self.cx.update(&cb) catch {};
            return cb.result;
        }

        pub fn selectedTextRange(self: *Self, ignore_disabled_input: bool) ?Selection {
            return self.update(Handler.selectedTextRange, .{ &self.handler, ignore_disabled_input }, null);
        }

        pub fn markedTextRange(self: *Self) ?Range {
            return self.update(Handler.markedTextRange, .{&self.handler}, null);
        }

        /// The caller owns the returned UTF-8. Failed updates leave adjusted alone.
        pub fn textForRange(self: *Self, allocator: Allocator, range: Range, adjusted: *?Range) Allocator.Error!?[]u8 {
            return self.update(Handler.textForRange, .{ &self.handler, allocator, range, adjusted }, null);
        }

        pub fn replaceTextInRange(self: *Self, range: ?Range, text: []const u8) Allocator.Error!void {
            return self.update(replace, .{ &self.handler, range, text }, {});
        }

        fn replace(handler: *Handler, range: ?Range, text: []const u8, window: *Window, app: *App) Allocator.Error!void {
            hideCursorForTextInput(text, app);
            return handler.replaceTextInRange(range, text, window, app);
        }

        /// Commit existing composition on pointer press without hiding the pointer.
        pub fn commitTextOnPointerPress(self: *Self, text: []const u8) Allocator.Error!void {
            return self.update(Handler.replaceTextInRange, .{ &self.handler, null, text }, {});
        }

        pub fn replaceAndMarkTextInRange(self: *Self, range: ?Range, text: []const u8, selection: ?Range) Allocator.Error!void {
            return self.update(replaceAndMark, .{ &self.handler, range, text, selection }, {});
        }

        fn replaceAndMark(handler: *Handler, range: ?Range, text: []const u8, selection: ?Range, window: *Window, app: *App) Allocator.Error!void {
            hideCursorForTextInput(text, app);
            return handler.replaceAndMarkTextInRange(range, text, selection, window, app);
        }

        pub fn unmarkText(self: *Self) void {
            self.update(Handler.unmarkText, .{&self.handler}, {});
        }

        /// Drop an undelivered clipboard item if the window has gone away.
        pub fn paste(self: *Self, item: Item) Allocator.Error!void {
            var pending: ?Item = item;
            defer if (pending) |*unconsumed| unconsumed.deinit();
            return self.update(deliverPaste, .{ &self.handler, &pending }, {});
        }

        fn deliverPaste(handler: *Handler, pending: *?Item, window: *Window, app: *App) Allocator.Error!void {
            const item = pending.*.?;
            pending.* = null;
            return handler.paste(item, window, app);
        }

        pub fn boundsForRange(self: *Self, range: Range) ?Bounds {
            return self.update(Handler.boundsForRange, .{ &self.handler, range }, null);
        }

        /// Caller frees the returned fragments with allocator.
        pub fn selectionBoundsForRange(self: *Self, allocator: Allocator, range: Range) Allocator.Error![]Bounds {
            return self.update(Handler.selectionBoundsForRange, .{ &self.handler, allocator, range }, &.{});
        }

        pub fn applePressAndHoldEnabled(self: *Self) bool {
            return self.handler.applePressAndHoldEnabled();
        }

        /// Bypass the async context when the caller is already updating the app.
        pub fn unmarkTextDuringUpdate(self: *Self, window: *Window, app: *App) void {
            self.handler.unmarkText(window, app);
        }

        /// Replay dispatched input directly, without a second cursor-hide request.
        pub fn dispatchInput(self: *Self, text: []const u8, window: *Window, app: *App) Allocator.Error!void {
            return self.handler.replaceTextInRange(null, text, window, app);
        }

        /// Use an existing update for all the geometry queries.
        pub fn selectedBounds(self: *Self, window: *Window, app: *App) ?Bounds {
            const marked = self.handler.markedTextRange(window, app);
            const selection = self.handler.selectedTextRange(true, window, app) orelse return null;
            const Probe = struct {
                handler: *Handler,
                win: *Window,
                cx: *App,

                pub fn call(probe: @This(), range: Range) ?Bounds {
                    return probe.handler.boundsForRange(range, probe.win, probe.cx);
                }
            };
            return computeImeCandidateBounds(marked, selection, Probe{ .handler = &self.handler, .win = window, .cx = app });
        }

        /// Each native query enters the window separately, including each probe.
        pub fn imeCandidateBounds(self: *Self) ?Bounds {
            const marked = self.markedTextRange();
            const selection = self.selectedTextRange(true) orelse return null;
            const Probe = struct {
                owner: *Self,

                pub fn call(probe: @This(), range: Range) ?Bounds {
                    return probe.owner.boundsForRange(range);
                }
            };
            return computeImeCandidateBounds(marked, selection, Probe{ .owner = self });
        }

        pub fn characterIndexForPoint(self: *Self, point: Point) ?usize {
            return self.update(Handler.characterIndexForPoint, .{ &self.handler, point }, null);
        }

        pub fn setSelectedTextRange(self: *Self, range: Range) void {
            self.update(Handler.setSelectedTextRange, .{ &self.handler, range }, {});
        }

        pub fn elementBounds(self: *Self) ?Bounds {
            return self.update(Handler.elementBounds, .{&self.handler}, null);
        }

        pub fn textLengthUtf16(self: *Self) ?usize {
            return self.update(Handler.textLengthUtf16, .{&self.handler}, null);
        }

        pub fn acceptsTextInput(self: *Self, window: *Window, app: *App) bool {
            return self.handler.acceptsTextInput(window, app);
        }

        /// The legacy acceptance query defaults to true if the window is gone.
        pub fn queryAcceptsTextInput(self: *Self) bool {
            return self.update(Handler.acceptsTextInput, .{&self.handler}, true);
        }

        /// Require live focus and registration, even between frames.
        pub fn queryAcceptsFocusedTextInput(self: *Self) bool {
            return self.update(acceptsFocused, .{ self.focus_id, &self.handler }, false);
        }

        fn acceptsFocused(id: ?Id, handler: *Handler, window: *Window, app: *App) bool {
            return window.isFocused(id orelse return false) and handler.acceptsTextInput(window, app);
        }

        /// A pending chord always gets first chance at the next printable key.
        pub fn queryPrefersImeForPrintableKeys(self: *Self) bool {
            return self.update(prefersIme, .{ self, null }, false);
        }

        /// For a specific shortcut candidate, also check live focus and complete
        /// key bindings. A prefix alone does not preempt the IME.
        pub fn queryPrefersImeForKeystroke(self: *Self, key: *const Keystroke) bool {
            return self.update(prefersIme, .{ self, key }, false);
        }

        fn prefersIme(self: *Self, keystroke: ?*const Keystroke, window: *Window, app: *App) bool {
            if (window.hasPendingKeystrokes() or !self.handler.prefersImeForPrintableKeys(window, app)) return false;
            const key = keystroke orelse return true;
            if (self.focus_id) |id| if (!window.isFocused(id)) return false;
            // On lookup failure leave the key for ordinary dispatch.
            const allocator = self.handler.allocator;
            const concrete = comptime @hasField(Window, "keyboard");
            const contexts = if (concrete) window.keyboard.contextStack(allocator) catch return false else window.contextStack();
            defer if (concrete) @TypeOf(window.keyboard).freeContextStack(allocator, contexts);
            const matches = app.keymap.bindingsForInput(allocator, key[0..1], contexts) catch return false;
            defer matches.deinit(allocator);
            return matches.bindings.len == 0;
        }

        pub fn textInputConfiguration(self: *Self, window: *Window, app: *App) input.TextInputConfiguration {
            return self.handler.textInputConfiguration(window, app);
        }

        pub fn textInputEditableRange(self: *Self) ?Range {
            return self.update(Handler.textInputEditableRange, .{&self.handler}, null);
        }
    };
}
