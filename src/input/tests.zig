//! Inline tests for the Apache-2.0 Zig rewrite of crates/gpui/src/input.rs
//! and crates/gpui/src/platform.rs, with shortcut and cursor cases from
//! crates/gpui/src/key_dispatch.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const Allocator = std.mem.Allocator;
const a = testing.allocator;
const input = @import("../input.zig");
const entity = @import("../entity.zig");
const geometry = @import("../geometry.zig");
const keys = @import("../keymap.zig");
const Action = @import("../action.zig").Action;
const Keystroke = @import("../keystroke.zig").Keystroke;
const px = geometry.px;
const Range = input.UTF16Range;
const Selection = input.UTF16Selection;
const Bounds = input.Bounds;
const Point = input.Point;
const Configuration = input.TextInputConfiguration;
const Change = input.TextInputStateChange;
const Handler = input.InputHandler(Window, App, Item);
const Platform = input.PlatformInputHandler(Handler, AsyncContext, u32);
const State = input.TextInputState(Platform);
const element_bounds = Bounds.init(.init(px(50), px(70)), .init(px(250), px(140)));

const Item = struct {
    drops: *usize,
    plain: ?[]const u8 = null,
    rich: u32 = 0,

    pub fn text(self: *const Item) ?[]const u8 {
        return self.plain;
    }

    pub fn deinit(self: *Item) void {
        self.drops.* += 1;
        self.* = undefined;
    }
};

const Window = struct {
    focus: ?u32 = null,
    pending: bool = false,
    stack: []const keys.KeyContext = &.{},
    updates: usize = 0,
    closed: bool = false,
    context_drops: usize = 0,

    pub fn isFocused(self: *Window, id: u32) bool {
        return self.focus == id;
    }

    pub fn hasPendingKeystrokes(self: *Window) bool {
        return self.pending;
    }

    pub fn contextStack(self: *Window) []const keys.KeyContext {
        return self.stack;
    }
};

const App = struct {
    entities: entity.EntityMap,
    keymap: keys.Keymap = .init(a),
    cursor_hide_mode: enum {
        never,
        on_typing,
        on_typing_and_action,

        pub fn hidesOnTyping(self: @This()) bool {
            return self != .never;
        }
    } = .on_typing_and_action,
    platform: struct {
        hides: usize = 0,

        pub fn hideCursorUntilMouseMoves(self: *@This()) void {
            self.hides += 1;
        }
    } = .{},
    entity_updates: usize = 0,
    last_id: ?entity.EntityId = null,

    fn init() !App {
        return .{ .entities = try .init(a, testing.io) };
    }

    fn deinit(self: *App) void {
        self.keymap.deinit();
        self.entities.deinit();
    }

    const Context = struct { app: *App, id: entity.EntityId };

    pub fn updateEntity(self: *App, handle: anytype, callback: anytype) @TypeOf(callback.call(@as(*@TypeOf(handle.*).Value, undefined), @as(*Context, undefined))) {
        var lease = self.entities.lease(handle);
        defer self.entities.endLease(&lease);
        self.entity_updates += 1;
        var cx: Context = .{ .app = self, .id = handle.entityId() };
        return callback.call(lease.getMut(), &cx);
    }
};

const AsyncContext = struct {
    window: *Window,
    app: *App,

    pub fn update(self: *AsyncContext, callback: anytype) error{WindowClosed}!void {
        self.window.updates += 1;
        if (self.window.closed) return error.WindowClosed;
        callback.call(self.window, self.app);
    }

    pub fn deinit(self: *AsyncContext) void {
        self.window.context_drops += 1;
    }
};

const Record = struct {
    selection: ?Selection = .{ .range = .init(2, 5), .reversed = true },
    marked: ?Range = null,
    ignore_disabled: bool = false,
    queried: ?Range = null,
    replacement: ?Range = null,
    new_selection: ?Range = null,
    bytes: [64]u8 = undefined,
    len: usize = 0,
    replaces: usize = 0,
    compositions: usize = 0,
    unmarks: usize = 0,
    rich: ?u32 = null,
    element: ?Bounds = null,
    point: ?Point = null,
    accepts: bool = true,
    accept_queries: usize = 0,
    config: Configuration = .{},
    fail_edit: bool = false,
    hides_at_edit: usize = 0,
    handler_drops: usize = 0,

    fn edit(self: *Record, range: ?Range, text: []const u8, app: *App) !void {
        if (self.fail_edit) return error.OutOfMemory;
        self.hides_at_edit = app.platform.hides;
        self.replacement = range;
        self.len = text.len;
        @memcpy(self.bytes[0..text.len], text);
    }

    fn contents(self: *Record) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn currentApp(cx: anytype) *App {
    if (@TypeOf(cx) == *App) return cx;
    std.debug.assert(cx.app.entities.active_leases == 1);
    cx.app.last_id = cx.id;
    return cx.app;
}

fn rect(x: usize, y: f32) Bounds {
    return .init(.init(.from(x), px(y)), .init(px(1), px(14)));
}

// Exactly the required direct handler methods. The generic receiver also lets
// the entity fixtures reuse the same recording logic with a typed Context.
const Basic = struct {
    record: *Record,

    pub fn selectedTextRange(self: anytype, ignore: bool, _: *Window, cx: anytype) ?Selection {
        _ = currentApp(cx);
        self.record.ignore_disabled = ignore;
        return self.record.selection;
    }

    pub fn markedTextRange(self: anytype, _: *Window, cx: anytype) ?Range {
        _ = currentApp(cx);
        return self.record.marked;
    }

    pub fn textForRange(self: anytype, allocator: Allocator, range: Range, adjusted: *?Range, _: *Window, cx: anytype) Allocator.Error!?[]u8 {
        _ = currentApp(cx);
        self.record.queried = range;
        if (range.start > 4) return null;
        const text = try allocator.dupe(u8, "🌱界");
        adjusted.* = .init(1, 4);
        return text;
    }

    pub fn replaceTextInRange(self: anytype, range: ?Range, text: []const u8, _: *Window, cx: anytype) Allocator.Error!void {
        try self.record.edit(range, text, currentApp(cx));
        self.record.replaces += 1;
        self.record.marked = null;
    }

    pub fn replaceAndMarkTextInRange(self: anytype, range: ?Range, text: []const u8, selected: ?Range, _: *Window, cx: anytype) Allocator.Error!void {
        try self.record.edit(range, text, currentApp(cx));
        self.record.compositions += 1;
        self.record.new_selection = selected;
        self.record.marked = range;
    }

    pub fn unmarkText(self: anytype, _: *Window, cx: anytype) void {
        _ = currentApp(cx);
        self.record.unmarks += 1;
        self.record.marked = null;
    }

    pub fn boundsForRange(self: anytype, range: Range, _: *Window, cx: anytype) ?Bounds {
        _ = currentApp(cx);
        self.record.queried = range;
        if (range.start > 20) return null;
        return rect(range.start, if (range.start < 4) 10 else 24);
    }

    pub fn characterIndexForPoint(self: anytype, point: Point, _: *Window, cx: anytype) ?usize {
        _ = currentApp(cx);
        self.record.point = point;
        return if (point.x.value < 0) null else 9;
    }
};

const DefaultView = struct {
    record: *Record,
    pub const selectedTextRange = Basic.selectedTextRange;
    pub const markedTextRange = Basic.markedTextRange;
    pub const textForRange = Basic.textForRange;
    pub const replaceTextInRange = Basic.replaceTextInRange;
    pub const replaceAndMarkTextInRange = Basic.replaceAndMarkTextInRange;
    pub const unmarkText = Basic.unmarkText;
    pub const characterIndexForPoint = Basic.characterIndexForPoint;

    pub fn boundsForRange(self: anytype, range: Range, bounds: Bounds, window: *Window, cx: *App.Context) ?Bounds {
        self.record.element = bounds;
        return Basic.boundsForRange(self, range, window, cx);
    }
};

const View = struct {
    record: *Record,
    pub const selectedTextRange = Basic.selectedTextRange;
    pub const textForRange = Basic.textForRange;
    pub const replaceTextInRange = Basic.replaceTextInRange;
    pub const replaceAndMarkTextInRange = Basic.replaceAndMarkTextInRange;
    pub const unmarkText = Basic.unmarkText;
    pub const characterIndexForPoint = Basic.characterIndexForPoint;
    pub const boundsForRange = DefaultView.boundsForRange;

    pub fn markedTextRange(self: *const View, window: *Window, cx: *App.Context) ?Range {
        return Basic.markedTextRange(self, window, cx);
    }

    pub fn paste(self: *View, item: Item, _: *Window, cx: *App.Context) void {
        _ = currentApp(cx);
        var owned = item;
        defer owned.deinit();
        self.record.rich = owned.rich;
    }

    pub fn selectionBoundsForRange(self: *View, allocator: Allocator, range: Range, bounds: Bounds, _: *Window, cx: *App.Context) ![]Bounds {
        _ = currentApp(cx);
        self.record.queried = range;
        self.record.element = bounds;
        return allocator.dupe(Bounds, &.{ rect(2, 10), rect(4, 24) });
    }

    pub fn setSelectedTextRange(self: *View, range: Range, _: *Window, cx: *App.Context) void {
        _ = currentApp(cx);
        self.record.selection = .{ .range = range };
    }

    pub fn textLengthUtf16(_: *View, _: *Window, cx: *App.Context) ?usize {
        _ = currentApp(cx);
        return 17;
    }

    pub fn acceptsTextInput(self: *const View, _: *Window, cx: *App.Context) bool {
        _ = currentApp(cx);
        self.record.accept_queries += 1;
        return self.record.accepts;
    }

    pub fn textInputConfiguration(self: *View, _: *Window, cx: *App.Context) Configuration {
        _ = currentApp(cx);
        return self.record.config;
    }

    pub fn textInputEditableRange(_: *View, _: *Window, cx: *App.Context) ?Range {
        _ = currentApp(cx);
        return .init(1, 13);
    }

    pub fn deinit(self: *View) void {
        self.record.handler_drops += 1;
    }
};

fn wrap(window: *Window, app: *App, value: anytype) !Platform {
    return .init(.{ .window = window, .app = app }, try Handler.init(a, value));
}

fn forView(window: *Window, app: *App, handle: anytype) !Platform {
    var element = input.ElementInputHandler(@TypeOf(handle.*).Value).init(element_bounds, try handle.clone());
    errdefer element.deinit();
    return wrap(window, app, element);
}

test "input direct defaults, ownership of text and default paste on success, absence and failure" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{};
    var platform = try wrap(&window, &app, Basic{ .record = &record });
    defer platform.deinit();
    try equal(null, platform.focusId());
    try expect(platform.applePressAndHoldEnabled());
    try expect(platform.acceptsTextInput(&window, &app));
    try expect(platform.queryAcceptsTextInput());
    try expect(!platform.queryAcceptsFocusedTextInput());
    try expect(!platform.queryPrefersImeForPrintableKeys());
    try expect(!platform.queryPrefersImeForKeystroke(&.{ .key = "a" }));
    try equal(null, platform.textLengthUtf16());
    try equal(null, platform.textInputEditableRange());
    try equal(null, platform.elementBounds());
    try equal(Configuration{}, platform.textInputConfiguration(&window, &app));
    const fragments = try platform.selectionBoundsForRange(a, .init(1, 4));
    defer a.free(fragments);
    try equal(0, fragments.len);
    const previous = record.selection;
    platform.setSelectedTextRange(.caret(1));
    try equal(previous, platform.selectedTextRange(false));
    try expect(!record.ignore_disabled);

    var adjusted: ?Range = null;
    const bytes = (try platform.textForRange(a, .init(2, 4), &adjusted)).?;
    defer a.free(bytes);
    try testing.expectEqualStrings("🌱界", bytes);
    try equal(Range.init(1, 4), adjusted.?);
    try equal(null, try platform.textForRange(a, .caret(9), &adjusted));
    try equal(Range.init(1, 4), adjusted.?);

    var drops: usize = 0;
    try platform.paste(.{ .drops = &drops, .plain = "paste 🌱" });
    try equal(1, drops);
    try equal(null, record.replacement);
    try testing.expectEqualStrings("paste 🌱", record.contents());
    try platform.paste(.{ .drops = &drops, .rich = 10 });
    try equal(2, drops);
    try equal(1, record.replaces);
    try platform.paste(.{ .drops = &drops, .plain = "" });
    try equal(3, drops);
    try equal(2, record.replaces);
    try equal(0, record.len);
    record.fail_edit = true;
    try testing.expectError(error.OutOfMemory, platform.paste(.{ .drops = &drops, .plain = "oom" }));
    try equal(4, drops);
    try equal(0, app.platform.hides);
}

test "input entity defaults use one update per operation, stored bounds and a strong handle" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{};
    var view = try app.entities.create(DefaultView, .{ .record = &record });
    defer view.deinit();
    var weak = view.downgrade();
    defer weak.deinit();
    var platform = try forView(&window, &app, &view);
    view.deinit();
    try expect(weak.isUpgradable());
    try equal(element_bounds, platform.elementBounds().?);
    try equal(0, app.entity_updates);
    try expect(platform.applePressAndHoldEnabled());
    try expect(platform.queryAcceptsTextInput());
    try expect(platform.queryPrefersImeForPrintableKeys());
    try equal(null, platform.textInputEditableRange());
    try equal(null, platform.textLengthUtf16());
    try equal(Configuration{}, platform.textInputConfiguration(&window, &app));
    const fragments = try platform.selectionBoundsForRange(a, .init(2, 4));
    defer a.free(fragments);
    try equal(0, fragments.len);
    platform.setSelectedTextRange(.caret(8));
    try equal(Range.init(2, 5), record.selection.?.range);
    try equal(7, app.entity_updates);
    var drops: usize = 0;
    try platform.paste(.{ .drops = &drops, .plain = "item" });
    try equal(8, app.entity_updates);
    try equal(1, drops);
    try testing.expectEqualStrings("item", record.contents());
    try platform.paste(.{ .drops = &drops });
    try equal(2, drops);
    try equal(1, record.replaces);
    try equal(9, app.entity_updates);
    platform.deinit();
    try expect(!weak.isUpgradable());
    try equal(1, window.context_drops);
}

test "input entity forwards native ranges, geometry, configuration and rich paste through a live Context" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{ .focus = 8 };
    var record: Record = .{
        .marked = .init(1, 6),
        .config = .{ .autocorrect = true, .autocapitalize = .sentences, .suggestions = true, .input_action = .send },
    };
    var view = try app.entities.create(View, .{ .record = &record });
    defer view.deinit();
    var platform = (try forView(&window, &app, &view)).withFocus(8);
    defer platform.deinit();
    try equal(8, platform.focusId().?);
    try expect(platform.queryAcceptsFocusedTextInput());
    try equal(view.entityId(), app.last_id.?);
    try equal(record.selection, platform.selectedTextRange(true));
    try expect(record.ignore_disabled);
    try equal(record.marked, platform.markedTextRange());
    try equal(17, platform.textLengthUtf16().?);
    try equal(Range.init(1, 13), platform.textInputEditableRange().?);
    try equal(record.config, platform.textInputConfiguration(&window, &app));
    var adjusted: ?Range = null;
    const text = (try platform.textForRange(a, .init(2, 4), &adjusted)).?;
    defer a.free(text);
    try equal(Range.init(2, 4), record.queried.?);
    try equal(Range.init(1, 4), adjusted.?);
    try testing.expectEqualStrings("🌱界", text);

    const range = Range.init(3, 7);
    try equal(rect(3, 10), platform.boundsForRange(range).?);
    try equal(range, record.queried.?);
    try equal(element_bounds, record.element.?);
    record.element = null;
    const fragments = try platform.selectionBoundsForRange(a, .init(2, 17));
    defer a.free(fragments);
    try equal(element_bounds, record.element.?);
    try equal(Range.init(2, 17), record.queried.?);
    try testing.expectEqualSlices(Bounds, &.{ rect(2, 10), rect(4, 24) }, fragments);
    try equal(null, platform.boundsForRange(.caret(21)));
    const point = Point.init(px(4.5), px(-18));
    try equal(9, platform.characterIndexForPoint(point).?);
    try equal(point, record.point.?);
    try equal(null, platform.characterIndexForPoint(.init(px(-1), px(4))));
    platform.setSelectedTextRange(range);
    try equal(Selection{ .range = range }, platform.selectedTextRange(false).?);
    try expect(!record.ignore_disabled);

    try platform.replaceAndMarkTextInRange(range, "に🌱", .init(1, 3));
    try equal(range, record.replacement.?);
    try equal(Range.init(1, 3), record.new_selection.?);
    try testing.expectEqualStrings("に🌱", record.contents());
    try equal(range, platform.markedTextRange().?);
    platform.unmarkText();
    try equal(null, platform.markedTextRange());
    try equal(1, record.unmarks);
    try platform.replaceTextInRange(.init(0, 2), "你");
    try equal(Range.init(0, 2), record.replacement.?);
    try testing.expectEqualStrings("你", record.contents());
    var drops: usize = 0;
    try platform.paste(.{ .drops = &drops, .plain = "ignored", .rich = 42 });
    try equal(42, record.rich.?);
    try equal(1, drops);
    try equal(1, record.replaces);
    record.accepts = false;
    try expect(!platform.queryAcceptsTextInput());
    try expect(!platform.queryAcceptsFocusedTextInput());
    try expect(!platform.queryPrefersImeForPrintableKeys());
    try equal(0, app.entities.active_leases);
    // Both results remain owned and stable after further entity updates.
    try testing.expectEqualStrings("🌱界", text);
    try equal(rect(4, 24), fragments[1]);
}

test "input cursor hiding precedes nonempty typing only and direct updates never reenter the window" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{};
    var platform = try wrap(&window, &app, Basic{ .record = &record });
    defer platform.deinit();

    try platform.replaceAndMarkTextInRange(null, "", null);
    try platform.replaceTextInRange(null, "");
    try equal(0, app.platform.hides);
    try equal(1, record.compositions);
    try equal(1, record.replaces);
    try equal(null, record.new_selection);
    try platform.replaceAndMarkTextInRange(null, "ni", .caret(2));
    try equal(1, record.hides_at_edit);
    try equal(null, record.replacement);
    try equal(Range.caret(2), record.new_selection.?);
    try platform.commitTextOnPointerPress("ni");
    try equal(1, record.hides_at_edit);
    try equal(null, record.replacement);
    try testing.expectEqualStrings("ni", record.contents());
    app.cursor_hide_mode = .on_typing;
    try platform.replaceTextInRange(.init(0, 2), "你");
    try equal(2, record.hides_at_edit);
    app.cursor_hide_mode = .never;
    try platform.replaceAndMarkTextInRange(.caret(4), "a", null);
    try platform.replaceTextInRange(null, "b");
    try equal(2, app.platform.hides);
    try equal(3, record.compositions);
    try equal(4, record.replaces);

    app.cursor_hide_mode = .on_typing;
    window.closed = true;
    const before = window.updates;
    platform.unmarkTextDuringUpdate(&window, &app);
    try platform.dispatchInput("replay", &window, &app);
    try equal(1, record.unmarks);
    try equal(null, record.replacement);
    try testing.expectEqualStrings("replay", record.contents());
    try equal(2, app.platform.hides);
    try equal(before, window.updates);
    try expect(platform.applePressAndHoldEnabled());
    try equal(before, window.updates);
}

test "input unavailable window preserves fallbacks, suppresses mutations and drops the undelivered clipboard" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{ .closed = true, .focus = 19 };
    var record: Record = .{ .accepts = false, .marked = .init(1, 4) };
    var view = try app.entities.create(View, .{ .record = &record });
    defer view.deinit();
    var platform = (try forView(&window, &app, &view)).withFocus(19);
    defer platform.deinit();

    try equal(null, platform.selectedTextRange(true));
    try equal(null, platform.markedTextRange());
    var adjusted: ?Range = .caret(42);
    try equal(null, try platform.textForRange(a, .caret(1), &adjusted));
    try equal(Range.caret(42), adjusted.?);
    try platform.replaceTextInRange(null, "x");
    try platform.replaceAndMarkTextInRange(.caret(3), "z", .caret(1));
    try platform.commitTextOnPointerPress("y");
    platform.unmarkText();
    var drops: usize = 0;
    try platform.paste(.{ .drops = &drops, .rich = 1 });
    try equal(1, drops);
    try equal(null, record.rich);
    try equal(null, platform.boundsForRange(.caret(2)));
    const fragments = try platform.selectionBoundsForRange(a, .init(1, 5));
    defer a.free(fragments);
    try equal(0, fragments.len);
    try equal(null, platform.imeCandidateBounds());
    try equal(null, platform.characterIndexForPoint(.{}));
    platform.setSelectedTextRange(.caret(0));
    try equal(null, platform.elementBounds());
    try equal(null, platform.textLengthUtf16());
    try equal(null, platform.textInputEditableRange());
    try expect(platform.queryAcceptsTextInput());
    try expect(!platform.queryAcceptsFocusedTextInput());
    try expect(!platform.queryPrefersImeForPrintableKeys());
    try expect(!platform.queryPrefersImeForKeystroke(&.{ .key = "x" }));
    try equal(0, app.platform.hides);
    try equal(0, app.entity_updates);
    try equal(0, record.replaces);
    try equal(0, record.compositions);
    try equal(0, record.unmarks);
    try equal(Range.init(2, 5), record.selection.?.range);

    // Direct queries still use the supplied update, even when the context is closed.
    try expect(!platform.acceptsTextInput(&window, &app));
    try equal(rect(4, 24), platform.selectedBounds(&window, &app).?);
    try expect(record.ignore_disabled);
    try expect(app.entity_updates > 0);
}

test "input candidate geometry uses independent native updates, shared direct updates and absent selection" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{ .marked = .init(1, 7) };
    var platform = try wrap(&window, &app, Basic{ .record = &record });
    defer platform.deinit();
    try equal(rect(4, 24), platform.imeCandidateBounds().?);
    // marked, selected, end (5), 4, 3, then line start (4).
    try equal(6, window.updates);
    try expect(record.ignore_disabled);
    try equal(rect(4, 24), platform.selectedBounds(&window, &app).?);
    try equal(6, window.updates);
    record.marked = null;
    try equal(rect(2, 10), platform.imeCandidateBounds().?);
    record.selection.?.reversed = false;
    try equal(rect(5, 24), platform.imeCandidateBounds().?);
    record.selection = null;
    try equal(null, platform.imeCandidateBounds());
    try equal(null, platform.selectedBounds(&window, &app));
    try equal(14, window.updates);
}

test "input shortcut routing uses complete context matches, pending chords and live focus" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{ .focus = 7, .stack = &.{try keys.KeyContext.parse(temp, "Terminal")} };
    var record: Record = .{};
    var view = try app.entities.create(View, .{ .record = &record });
    defer view.deinit();
    var platform = (try forView(&window, &app, &view)).withFocus(7);
    defer platform.deinit();

    const action = Action.unit("test::Handle");
    try app.keymap.addBindings(&.{
        try keys.KeyBinding.init(temp, "alt-z", action, "Terminal"),
        try keys.KeyBinding.init(temp, "alt-shift-l", action, "Terminal"),
        try keys.KeyBinding.init(temp, "alt-o x", action, "Terminal"),
        try keys.KeyBinding.init(temp, "alt-a", action, "Editor"),
        try keys.KeyBinding.init(temp, "j", action, "Terminal"),
    });
    for ([_][]const u8{ "alt-z->Ω", "alt-shift-l->Ò", "alt-o->ø", "alt-a->å", "j->j" }, [_]bool{ false, false, true, true, false }) |source, ime| {
        const key = try Keystroke.parse(temp, source);
        try equal(ime, platform.queryPrefersImeForKeystroke(&key));
    }
    try expect(platform.queryPrefersImeForPrintableKeys());
    const key = try Keystroke.parse(temp, "alt-q->œ");
    try expect(platform.queryPrefersImeForKeystroke(&key));
    const before = record.accept_queries;
    window.pending = true;
    try expect(!platform.queryPrefersImeForPrintableKeys());
    try expect(!platform.queryPrefersImeForKeystroke(&key));
    try equal(before, record.accept_queries);
    window.pending = false;
    window.focus = null;
    try expect(!platform.queryAcceptsFocusedTextInput());
    try equal(before, record.accept_queries);
    try expect(!platform.queryPrefersImeForKeystroke(&key));
    try expect(platform.queryPrefersImeForPrintableKeys());
    window.focus = 10;
    try expect(!platform.queryPrefersImeForKeystroke(&key));
    try expect(!platform.queryAcceptsFocusedTextInput());
    try expect(platform.queryAcceptsTextInput());
    window.focus = 7;
    try expect(platform.queryAcceptsFocusedTextInput());
    record.accepts = false;
    try expect(!platform.queryPrefersImeForKeystroke(&key));
    try expect(!platform.queryPrefersImeForPrintableKeys());
}

const Backend = struct {
    handler: ?Platform = null,
    configurations: [10]Configuration = undefined,
    config_count: usize = 0,
    changes: [16]Change = undefined,
    change_count: usize = 0,
    ime_bounds: ?Bounds = null,
    shows: usize = 0,
    hides: usize = 0,
    palettes: usize = 0,

    fn deinit(self: *Backend) void {
        if (self.handler) |*installed| installed.deinit();
    }

    pub fn setInputHandler(self: *Backend, handler: Platform) void {
        std.debug.assert(self.handler == null);
        self.handler = handler;
    }

    pub fn takeInputHandler(self: *Backend) ?Platform {
        const installed = self.handler;
        self.handler = null;
        return installed;
    }

    pub fn setTextInputConfiguration(self: *Backend, config: Configuration) void {
        self.configurations[self.config_count] = config;
        self.config_count += 1;
    }

    pub fn textInputStateChanged(self: *Backend, change: Change) void {
        self.changes[self.change_count] = change;
        self.change_count += 1;
    }

    pub fn showSoftKeyboard(self: *Backend) void {
        self.shows += 1;
    }

    pub fn hideSoftKeyboard(self: *Backend) void {
        self.hides += 1;
    }

    pub fn showCharacterPalette(self: *Backend) void {
        self.palettes += 1;
    }

    pub fn updateImePosition(self: *Backend, bounds: Bounds) void {
        std.debug.assert(self.handler == null);
        self.ime_bounds = bounds;
    }

    fn draw(self: *Backend, state: *State, window: *Window, app: *App, id: u32, view: *const entity.Entity(View)) !void {
        if (self.takeInputHandler()) |old| {
            var previous = old;
            previous.deinit();
        }
        const painted = State.handleInput(id, try forView(window, app, view), window);
        state.finishFrame(painted, window, app, self);
    }
};

test "input text configuration and focus state are forwarded only on change" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    const custom: Configuration = .{ .autocorrect = true, .input_action = .send };
    var record: Record = .{ .config = custom };
    var view = try app.entities.create(View, .{ .record = &record });
    defer view.deinit();
    var backend: Backend = .{};
    defer backend.deinit();
    const platform = input.TextInputWindow(Backend).init(&backend);
    var state: State = .{};

    try backend.draw(&state, &window, &app, 1, &view);
    try equal(null, backend.handler);
    try equal(1, window.context_drops);
    try equal(0, backend.change_count);
    try equal(1, backend.config_count);
    try equal(Configuration{}, backend.configurations[0]);
    State.updateImePosition(&window, &app, &backend);
    try equal(null, backend.ime_bounds);
    window.focus = 1;
    try backend.draw(&state, &window, &app, 1, &view);
    try equal(custom, backend.configurations[1]);
    try equal(2, backend.config_count);
    try equal(Change.focus_gained, backend.changes[0]);
    try equal(1, backend.change_count);
    try equal(1, backend.handler.?.focusId().?);
    State.updateImePosition(&window, &app, &backend);
    try equal(rect(2, 10), backend.ime_bounds.?);
    record.selection = null;
    backend.ime_bounds = null;
    State.updateImePosition(&window, &app, &backend);
    try equal(null, backend.ime_bounds);
    try equal(1, backend.handler.?.focusId().?);

    platform.showSoftKeyboard();
    platform.hideSoftKeyboard();
    platform.showCharacterPalette();
    try backend.draw(&state, &window, &app, 1, &view);
    try equal(1, window.focus.?);
    try equal(1, backend.shows);
    try equal(1, backend.hides);
    try equal(1, backend.palettes);
    try equal(2, backend.config_count);
    try equal(1, backend.change_count);
    record.config.suggestions = true;
    try backend.draw(&state, &window, &app, 1, &view);
    try equal(record.config, backend.configurations[2]);
    try equal(3, backend.config_count);
    try equal(1, backend.change_count);
    window.focus = null;
    try backend.draw(&state, &window, &app, 1, &view);
    try equal(4, backend.config_count);
    try equal(Configuration{}, backend.configurations[3]);
    try testing.expectEqualSlices(Change, &.{ .focus_gained, .focus_lost }, backend.changes[0..backend.change_count]);
    try equal(null, backend.handler);
    try equal(5, window.context_drops);
}

test "input notifications require focused registration and track field changes before and after paint" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{ .focus = 1 };
    var record: Record = .{};
    var view = try app.entities.create(View, .{ .record = &record });
    defer view.deinit();
    var state: State = .{};
    var backend: Backend = .{};
    defer backend.deinit();

    state.notifyTextInputChanged(1, &window, &backend);
    state.notifyTextSelectionChanged(1, &window, &backend);
    try equal(0, backend.change_count);
    try backend.draw(&state, &window, &app, 1, &view);
    state.notifyTextInputChanged(1, &window, &backend);
    state.notifyTextSelectionChanged(1, &window, &backend);
    try expect(backend.handler.?.queryAcceptsFocusedTextInput());
    try equal(1, backend.handler.?.focusId().?);
    window.focus = 2;
    try expect(!backend.handler.?.queryAcceptsFocusedTextInput());
    state.notifyTextSelectionChanged(1, &window, &backend);
    state.notifyTextInputChanged(2, &window, &backend);
    try backend.draw(&state, &window, &app, 2, &view);
    state.notifyTextInputChanged(1, &window, &backend);
    try testing.expectEqualSlices(Change, &.{ .focus_gained, .content_changed, .selection_changed }, backend.changes[0..backend.change_count]);
    try equal(2, backend.handler.?.focusId().?);
    try expect(backend.handler.?.queryAcceptsFocusedTextInput());
    try backend.draw(&state, &window, &app, 2, &view);
    state.notifyTextSelectionChanged(2, &window, &backend);

    record.accepts = false;
    record.config.input_action = .search;
    try backend.draw(&state, &window, &app, 2, &view);
    try equal(2, backend.handler.?.focusId().?);
    try equal(null, state.focused_text_input);
    try equal(record.config, state.last_text_input_configuration.?);
    state.notifyTextInputChanged(2, &window, &backend);
    state.notifyTextSelectionChanged(2, &window, &backend);
    window.focus = 3;
    try backend.draw(&state, &window, &app, 2, &view);
    state.notifyTextInputChanged(3, &window, &backend);
    try testing.expectEqualSlices(Change, &.{ .focus_gained, .content_changed, .selection_changed, .selection_changed, .focus_lost }, backend.changes[0..backend.change_count]);
    try equal(Configuration{}, state.last_text_input_configuration.?);
}

test "input configuration enums, equality and defaults" {
    const defaults: Configuration = .{};
    try expect(!defaults.autocorrect and !defaults.suggestions);
    try equal(input.Autocapitalize.none, defaults.autocapitalize);
    try equal(input.TextInputAction.unspecified, defaults.input_action);
    try expect(defaults.eql(.{}));
    try expect(!defaults.eql(.{ .autocorrect = true }));
    try expect(!defaults.eql(.{ .suggestions = true }));
    for ([_]input.Autocapitalize{ .none, .words, .sentences, .characters }) |mode| {
        try equal(mode == .none, defaults.eql(.{ .autocapitalize = mode }));
    }
    for ([_]input.TextInputAction{ .unspecified, .enter, .done, .go, .next, .previous, .search, .send }) |action| {
        try equal(action == .unspecified, defaults.eql(.{ .input_action = action }));
    }
}

const Hook = struct {
    drops: *usize,

    pub fn deinit(self: *Hook) void {
        self.drops.* += 1;
    }
};

test "input optional platform hooks, keyboard insets, viewport snapshot and callback ownership" {
    const Empty = struct {
        pub fn contentSize(_: *@This()) geometry.Size(geometry.Pixels) {
            return element_bounds.size;
        }
    };
    var empty: Empty = .{};
    const defaults = input.TextInputWindow(Empty).init(&empty);
    defaults.setTextInputConfiguration(.{ .suggestions = true });
    defaults.textInputStateChanged(.selection_changed);
    defaults.showSoftKeyboard();
    defaults.hideSoftKeyboard();
    try expect(defaults.insets().eql(.{}));
    try equal(geometry.Edges(geometry.Pixels){}, defaults.insets().effective());
    try equal(Bounds.init(.{}, element_bounds.size), defaults.visualViewportBounds());
    try expect(!defaults.prepareFrame());
    var drops: usize = 0;
    defaults.onInsetsChanged(Hook{ .drops = &drops });
    defaults.onVisualViewportChanged(Hook{ .drops = &drops });
    try equal(2, drops);

    const Mobile = struct {
        calls: usize = 0,

        pub fn insets(_: *@This()) input.WindowInsets {
            return .{
                .safe_area = .{ .top = px(12), .right = px(1), .bottom = px(18), .left = px(4) },
                .ime = .{ .top = px(5), .right = px(3), .bottom = px(220), .left = px(4) },
                .corner_radii = .all(px(11)),
            };
        }

        pub fn visualViewportBounds(_: *@This()) Bounds {
            return element_bounds;
        }

        pub fn prepareFrame(_: *@This()) bool {
            return true;
        }

        pub fn onInsetsChanged(self: *@This(), callback: Hook) void {
            var owned = callback;
            defer owned.deinit();
            self.calls += 1;
        }

        pub fn onVisualViewportChanged(self: *@This(), callback: Hook) void {
            var owned = callback;
            defer owned.deinit();
            self.calls += 1;
        }
    };
    var mobile: Mobile = .{};
    const platform = input.TextInputWindow(Mobile).init(&mobile);
    const insets = platform.insets();
    try expect(insets.eql(platform.insets()));
    try expect(!insets.eql(.{}));
    try equal(geometry.Edges(geometry.Pixels){ .top = px(12), .right = px(3), .bottom = px(220), .left = px(4) }, insets.effective());
    try equal(px(11), insets.corner_radii.top_left);
    try expect(platform.prepareFrame());
    try equal(element_bounds, platform.visualViewportBounds());
    platform.onInsetsChanged(Hook{ .drops = &drops });
    platform.onVisualViewportChanged(Hook{ .drops = &drops });
    try equal(2, mobile.calls);
    try equal(4, drops);
}

const Probe = struct {
    heights: [32]?f32 = @splat(null),
    calls: [34]usize = undefined,
    count: usize = 0,

    pub fn call(self: *Probe, range: Range) ?Bounds {
        std.debug.assert(range.start == range.end);
        self.calls[self.count] = range.start;
        self.count += 1;
        return rect(range.start, self.heights[range.start] orelse return null);
    }

    fn checkCalls(self: *Probe, expected: []const usize) !void {
        try testing.expectEqualSlices(usize, expected, self.calls[0..self.count]);
        self.count = 0;
    }
};

test "input candidate probes respect strict pixel tolerance, missing geometry and degenerate ranges" {
    const compute = Platform.computeImeCandidateBounds;
    var probe: Probe = .{};
    const reversed: Selection = .{ .range = .init(2, 6), .reversed = true };
    const marked = Range.init(1, 8);
    probe.heights[1] = -5;
    probe.heights[2] = -1;
    probe.heights[3] = -0.1;
    probe.heights[4] = null;
    probe.heights[5] = 0.1;
    probe.heights[6] = 0;
    try equal(rect(2, -1), compute(null, reversed, &probe).?);
    try probe.checkCalls(&.{2});
    try equal(rect(6, 0), compute(null, .{ .range = reversed.range }, &probe).?);
    try probe.checkCalls(&.{6});
    try equal(rect(3, -0.1), compute(marked, reversed, &probe).?);
    try probe.checkCalls(&.{ 6, 5, 4, 3, 2, 3 });
    // A break beside a missing rectangle must not invent a substitute bound.
    probe.heights[3] = -0.10001;
    try equal(null, compute(marked, reversed, &probe));
    try probe.checkCalls(&.{ 6, 5, 4, 3, 4 });
    probe.heights[6] = null;
    try equal(rect(1, -5), compute(marked, reversed, &probe).?);
    try probe.checkCalls(&.{ 6, 1 });
    probe.heights[6] = 0;
    try equal(rect(6, 0), compute(.caret(6), reversed, &probe).?);
    try probe.checkCalls(&.{ 6, 6 });
    try equal(null, compute(.init(7, 9), reversed, &probe));
    try probe.checkCalls(&.{ 6, 7 });
    probe.heights = @splat(9.25);
    try equal(rect(0, 9.25), compute(.init(0, 1), reversed, &probe).?);
    try probe.checkCalls(&.{ 6, 5, 4, 3, 2, 1, 0, 0 });
    try equal(rect(0, 9.25), compute(.caret(0), .{ .range = .caret(0) }, &probe).?);
    try probe.checkCalls(&.{ 0, 0 });

    const limit = std.math.maxInt(usize);
    const Boundary = struct {
        fn get(range: Range) ?Bounds {
            std.debug.assert(range.start == range.end);
            return if (range.start == limit) rect(5, 20) else rect(4, 1);
        }
    };
    try equal(rect(5, 20), compute(.init(limit - 1, limit), .{ .range = .caret(limit) }, Boundary.get).?);
}

test "input randomized IME candidate bounds agree with a forward scan over sparse visual lines" {
    var rng = std.Random.DefaultPrng.init(0x9f37_f0ab_5652_4041 ^ @as(u64, testing.random_seed));
    const random = rng.random();
    for (0..5000) |_| {
        var probe: Probe = .{};
        for (&probe.heights) |*y| {
            if (random.uintLessThan(u8, 4) != 0) {
                const line: f32 = @floatFromInt(random.intRangeAtMost(i8, -2, 2));
                const jitter: f32 = @floatFromInt(random.intRangeAtMost(i8, -4, 4));
                y.* = 14 * line + 0.01 * jitter;
            }
        }
        const n = probe.heights.len;
        const head = random.uintLessThan(usize, n);
        const tail = random.uintLessThan(usize, n);
        const selection: Selection = .{ .range = .init(@min(head, tail), @max(head, tail)), .reversed = head < tail };
        const marked: ?Range = if (random.boolean()) .init(random.uintLessThan(usize, n), random.uintLessThan(usize, n)) else null;
        var index = head;
        if (marked) |range| {
            index = range.start;
            const caret = selection.range.end;
            if (probe.heights[caret]) |caret_y| {
                // The last preceding visible position on a different line
                // determines the anchor. Marked.end is immaterial.
                for (probe.heights[0..caret], 0..) |maybe_y, i| {
                    if (i < range.start) continue;
                    const y = maybe_y orelse continue;
                    if (@abs(y - caret_y) > 0.1) index = i + 1;
                }
            }
        }
        const expected: ?Bounds = if (probe.heights[index]) |y| rect(index, y) else null;
        try equal(expected, input.computeImeCandidateBounds(marked, selection, &probe));
        try equal(index, probe.calls[probe.count - 1]);
        if (marked == null) try equal(1, probe.count);
    }
}

const Custom = struct {
    record: *Record,
    owned: []u8,

    pub const selectedTextRange = Basic.selectedTextRange;
    pub const markedTextRange = Basic.markedTextRange;
    pub const textForRange = Basic.textForRange;
    pub const replaceTextInRange = Basic.replaceTextInRange;
    pub const replaceAndMarkTextInRange = Basic.replaceAndMarkTextInRange;
    pub const unmarkText = Basic.unmarkText;
    pub const boundsForRange = Basic.boundsForRange;
    pub const characterIndexForPoint = Basic.characterIndexForPoint;

    pub fn acceptsTextInput(self: *Custom, _: *Window, _: *App) bool {
        return self.record.accepts;
    }

    pub fn prefersImeForPrintableKeys(_: *Custom, _: *Window, _: *App) bool {
        return true;
    }

    pub fn applePressAndHoldEnabled(_: *Custom) bool {
        return false;
    }

    pub fn deinit(self: *Custom, allocator: Allocator) void {
        self.record.handler_drops += 1;
        allocator.free(self.owned);
    }
};

test "input direct handler can opt out of press-and-hold and prefer IME independently of acceptance" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{ .accepts = false };
    var failing = testing.FailingAllocator.init(a, .{});
    const allocator = failing.allocator();
    var custom: Custom = .{ .record = &record, .owned = try allocator.dupe(u8, "owned") };
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, Handler.init(allocator, custom));
    try equal(0, record.handler_drops);
    try testing.expectEqualStrings("owned", custom.owned);
    failing.fail_index = std.math.maxInt(usize);
    const box = Handler.init(allocator, custom) catch |err| {
        custom.deinit(allocator);
        return err;
    };
    {
        var platform = Platform.init(.{ .window = &window, .app = &app }, box);
        defer platform.deinit();
        try expect(!platform.applePressAndHoldEnabled());
        try equal(0, window.updates);
        try expect(!platform.queryAcceptsTextInput());
        try expect(platform.queryPrefersImeForPrintableKeys());
        // An unregistered handler has no stale field identity to reject.
        try expect(platform.queryPrefersImeForKeystroke(&.{ .key = "j" }));
        var binding = try keys.KeyBinding.init(a, "j", Action.unit("test::Action"), null);
        defer binding.deinit(a);
        try app.keymap.addBindings(&.{binding});
        failing.fail_index = failing.alloc_index;
        try expect(!platform.queryPrefersImeForKeystroke(&.{ .key = "j" }));
        try expect(failing.has_induced_failure);
        failing.fail_index = std.math.maxInt(usize);
        try expect(!platform.queryPrefersImeForKeystroke(&.{ .key = "j" }));
    }
    try equal(1, record.handler_drops);
    try equal(1, window.context_drops);
}

fn allocationScenario(allocator: Allocator) !void {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{};
    var view = try app.entities.create(View, .{ .record = &record });
    defer view.deinit();
    var element = input.ElementInputHandler(View).init(element_bounds, try view.clone());
    const handler = Handler.init(allocator, element) catch |err| {
        element.deinit();
        return err;
    };
    var platform = Platform.init(.{ .window = &window, .app = &app }, handler);
    defer platform.deinit();
    var adjusted: ?Range = null;
    const text = (try platform.textForRange(allocator, .init(2, 4), &adjusted)).?;
    defer allocator.free(text);
    const fragments = try platform.selectionBoundsForRange(allocator, .init(1, 4));
    defer allocator.free(fragments);
    try testing.expectEqualStrings("🌱界", text);
    try equal(2, fragments.len);
}

test "input all allocation failures release boxes, entity ownership, text and fragments" {
    try testing.checkAllAllocationFailures(a, allocationScenario, .{});
}

test "input edit failures propagate without stranding a lease or double releasing a paste" {
    var app = try App.init();
    defer app.deinit();
    var window: Window = .{};
    var record: Record = .{ .fail_edit = true };
    var view = try app.entities.create(DefaultView, .{ .record = &record });
    defer view.deinit();
    var platform = try forView(&window, &app, &view);
    defer platform.deinit();
    var drops: usize = 0;
    try testing.expectError(error.OutOfMemory, platform.paste(.{ .drops = &drops, .plain = "paste" }));
    try equal(1, drops);
    try testing.expectError(error.OutOfMemory, platform.replaceTextInRange(null, "x"));
    try testing.expectError(error.OutOfMemory, platform.replaceAndMarkTextInRange(null, "x", null));
    try testing.expectError(error.OutOfMemory, platform.commitTextOnPointerPress("x"));
    try testing.expectError(error.OutOfMemory, platform.dispatchInput("x", &window, &app));
    try equal(0, app.entities.active_leases);
    try equal(0, record.replaces);
    try equal(0, record.compositions);
    record.fail_edit = false;
    try platform.replaceTextInRange(null, "retry");
    try testing.expectEqualStrings("retry", record.contents());
}

test "input rejected entity update releases clipboard before invoking the view" {
    const RefusingApp = struct {
        pub fn updateEntity(_: *@This(), _: *const entity.Entity(View), _: anytype) Allocator.Error!void {
            return error.OutOfMemory;
        }
    };
    var app = try App.init();
    defer app.deinit();
    var record: Record = .{};
    var element = input.ElementInputHandler(View).init(element_bounds, try app.entities.create(View, .{ .record = &record }));
    defer element.deinit();
    var window: Window = .{};
    var refusing: RefusingApp = .{};
    var drops: usize = 0;
    try testing.expectError(error.OutOfMemory, element.paste(Item{ .drops = &drops, .rich = 7 }, &window, &refusing));
    try equal(null, record.rich);
    try equal(1, drops);
}

test "an actual entity receives owned clipboard text and rejects overlapping platform borrows" {
    const app_types = @import("../app.zig");
    const ClipboardItem = @import("../clipboard.zig").ClipboardItem;
    const Field = struct {
        bytes: []const u8 = &.{},
        const Self = @This();
        const Cx = app_types.Context(Self);
        pub fn deinit(self: *Self) void {
            a.free(self.bytes);
        }
        pub fn selectedTextRange(_: *Self, _: bool, _: *Window, _: *Cx) ?Selection {
            return .{ .range = .init(0, 0) };
        }
        pub fn markedTextRange(_: *Self, _: *Window, _: *Cx) ?Range {
            return null;
        }
        pub fn textForRange(self: *Self, allocator: Allocator, _: Range, _: *?Range, _: *Window, _: *Cx) Allocator.Error!?[]u8 {
            return try allocator.dupe(u8, self.bytes);
        }
        pub fn replaceTextInRange(self: *Self, _: ?Range, text: []const u8, _: *Window, cx: *Cx) Allocator.Error!void {
            const copy = try a.dupe(u8, text);
            a.free(self.bytes);
            self.bytes = copy;
            cx.notify();
        }
        pub fn replaceAndMarkTextInRange(self: *Self, range: ?Range, text: []const u8, _: ?Range, win: *Window, cx: *Cx) Allocator.Error!void {
            return self.replaceTextInRange(range, text, win, cx);
        }
        pub fn unmarkText(_: *Self, _: *Window, _: *Cx) void {}
        pub fn boundsForRange(_: *Self, _: Range, bounds: Bounds, _: *Window, _: *Cx) ?Bounds {
            return bounds;
        }
        pub fn characterIndexForPoint(_: *Self, _: Point, _: *Window, _: *Cx) ?usize {
            return 0;
        }
    };
    const RealHandler = input.InputHandler(Window, app_types.App, ClipboardItem);
    var window: Window = .{};
    var app = try app_types.App.init(a, testing.io);
    defer app.deinit();
    var field = try app.create(Field{});
    defer field.deinit();
    const element = input.ElementInputHandler(Field).init(element_bounds, try field.clone());
    var handler = try RealHandler.init(a, element);
    defer handler.deinit();
    try handler.paste(try ClipboardItem.newStringWithHtml(a, "你好🌱", "<b>rich</b>"), &window, &app);
    try app.checkEffects();
    try testing.expectEqualStrings("你好🌱", field.read(&app).bytes);
    {
        var lease = try field.asMut(&app);
        defer lease.deinit();
        try expect(handler.selectedTextRange(false, &window, &app) == null);
        try handler.paste(try ClipboardItem.newString(a, "rejected"), &window, &app);
    }
    try testing.expectError(error.AlreadyLeased, app.checkEffects());
    try testing.expectEqualStrings("你好🌱", field.read(&app).bytes);
}
