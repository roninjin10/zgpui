//! UIKit responder for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_ios/src/ios/text_input.rs at 8033604e6b36.
//! Keep the responder state in its native ivar. UIKit may retain positions,
//! ranges and the delayed reconciliation target after a window has closed.
const std = @import("std");
const p = @import("../platform.zig");
const input = @import("../input.zig");
const Handler = @import("../window.zig").Window.PlatformInputHandler;
const d = @import("document.zig");
const n = @import("native.zig");
const Id = n.Id;
const Sel = n.Sel;
const Range = d.Range;
const send = n.send;
const method = n.method;
const Allocator = std.mem.Allocator;
extern fn objc_storeWeak(*?Id, ?Id) ?Id;
extern fn objc_loadWeakRetained(*?Id) ?Id;
extern fn objc_destroyWeak(*?Id) void;

const Position = n.Class(d.Position, "GPUITextPosition", "UITextPosition");
const Span = n.Class(d.Span, "GPUITextRange", "UITextRange");
const Selection = n.Class(struct { rect: n.Rect, start: bool, end: bool }, "GPUITextSelectionRect", "UITextSelectionRect");
const State = struct {
    allocator: Allocator,
    responder: d.Responder,
    handler: d.HandlerSlot = .{},
    delegate: ?Id = null,
    marked_style: ?Id = null,
};
const View = n.Class(State, "GPUITextInputView", "UIView");
const state = View.state;

pub fn register() !void {
    try Position.register(struct {
        fn install(_: Id) !void {}
    }.install);
    try Span.register(installRange);
    try Selection.register(installSelection);
    try View.register(installView);
}

fn installRange(cls: Id) !void {
    try method(cls, "start", &rangeStart, "@@:");
    try method(cls, "end", &rangeEnd, "@@:");
    try method(cls, "isEmpty", &isEmpty, "B@:");
}
fn installSelection(cls: Id) !void {
    try method(cls, "rect", &selectionRect, n.Rect.encoding ++ "@:");
    try method(cls, "containsStart", &containsStart, "B@:");
    try method(cls, "containsEnd", &containsEnd, "B@:");
    try method(cls, "isVertical", &isVertical, "B@:");
    try method(cls, "writingDirection", &natural, "q@:");
}
fn installView(cls: Id) !void {
    try n.protocol(cls, "UITextInput");
    try n.protocol(cls, "UIKeyInput");
    try n.protocol(cls, "UITextInputTraits");
    try method(cls, "dealloc", &dealloc, "v@:");
    try method(cls, "canBecomeFirstResponder", &canBecome, "B@:");
    try method(cls, "resignFirstResponder", &resign, "B@:");
    try method(cls, "reconcileTextInput", &reconcile, "v@:");
    try method(cls, "hasText", &hasText, "B@:");
    try method(cls, "insertText:", &insert, "v@:@");
    try method(cls, "deleteBackward", &deleteBackward, "v@:");
    try method(cls, "keyboardType", &keyboardType, "q@:");
    try method(cls, "autocorrectionType", &autocorrect, "q@:");
    try method(cls, "autocapitalizationType", &capitalization, "q@:");
    try method(cls, "spellCheckingType", &suggestions, "q@:");
    try method(cls, "inlinePredictionType", &suggestions, "q@:");
    try method(cls, "returnKeyType", &returnKey, "q@:");
    try method(cls, "textInRange:", &textInRange, "@@:@");
    try method(cls, "replaceRange:withText:", &replace, "v@:@@");
    try method(cls, "selectedTextRange", &selected, "@@:");
    try method(cls, "setSelectedTextRange:", &setSelected, "v@:@");
    try method(cls, "markedTextRange", &marked, "@@:");
    try method(cls, "markedTextStyle", &style, "@@:");
    try method(cls, "setMarkedTextStyle:", &setStyle, "v@:@");
    try method(cls, "setMarkedText:selectedRange:", &setMarked, "v@:@{_NSRange=QQ}");
    try method(cls, "unmarkText", &unmark, "v@:");
    try method(cls, "beginningOfDocument", &beginning, "@@:");
    try method(cls, "endOfDocument", &end, "@@:");
    try method(cls, "textRangeFromPosition:toPosition:", &textRange, "@@:@@");
    try method(cls, "positionFromPosition:offset:", &positionOffset, "@@:@q");
    try method(cls, "positionFromPosition:inDirection:offset:", &positionDirection, "@@:@qq");
    try method(cls, "comparePosition:toPosition:", &compare, "q@:@@");
    try method(cls, "offsetFromPosition:toPosition:", &distance, "q@:@@");
    try method(cls, "inputDelegate", &delegate, "@@:");
    try method(cls, "setInputDelegate:", &setDelegate, "v@:@");
    try method(cls, "tokenizer", &tokenizer, "@@:");
    try method(cls, "positionWithinRange:farthestInDirection:", &farthest, "@@:@q");
    try method(cls, "characterRangeByExtendingPosition:inDirection:", &extending, "@@:@q");
    try method(cls, "baseWritingDirectionForPosition:inDirection:", &baseDirection, "q@:@q");
    try method(cls, "setBaseWritingDirection:forRange:", &setDirection, "v@:q@");
    try method(cls, "firstRectForRange:", &firstRect, n.Rect.encoding ++ "@:@");
    try method(cls, "caretRectForPosition:", &caretRect, n.Rect.encoding ++ "@:@");
    try method(cls, "selectionRectsForRange:", &selectionRects, "@@:@");
    try method(cls, "closestPositionToPoint:", &closest, "@@:{CGPoint=dd}");
    try method(cls, "closestPositionToPoint:withinRange:", &closestWithin, "@@:{CGPoint=dd}@");
    try method(cls, "characterRangeAtPoint:", &characterAt, "@@:{CGPoint=dd}");
    try method(cls, "textInputView", &textInputView, "@@:");
}

pub fn init(a: Allocator) !Id {
    const obj = try n.alloc(View.cls);
    state(obj).* = .{ .allocator = a, .responder = .init() };
    const frame = n.Rect{ .size = .{ .width = 1, .height = 1 } };
    const view = send(?Id, obj, "initWithFrame:", .{frame}) orelse return error.InputViewUnavailable;
    send(void, view, "setAlpha:", .{@as(f64, 0.01)});
    send(void, view, "setUserInteractionEnabled:", .{true});
    return view;
}

pub fn detach(view: Id) void {
    const s = state(view);
    // A delayed selector retains its target and can otherwise publish
    // obsolete selection changes after the editor's window has closed.
    send(void, n.class("NSObject"), "cancelPreviousPerformRequestsWithTarget:selector:object:", .{
        view, n.sel("reconcileTextInput"), n.nil,
    });
    s.responder = .init();
    s.handler.deinit();
    send(void, view, "removeFromSuperview", .{});
}

fn dealloc(view: Id, cmd: Sel) callconv(.c) void {
    const s = state(view);
    s.handler.deinit();
    objc_destroyWeak(&s.delegate);
    if (s.marked_style) |dict| n.release(dict);
    n.super(void, view, "UIView", cmd, .{});
}

pub fn setHandler(view: Id, value: p.AnyInputHandler) void {
    const s = state(view);
    const handler = value.get(Handler);
    s.responder.setField(if (handler) |h| h.focusId() else null);
    s.handler.replace(value);
    refresh(view);
}

pub fn takeHandler(view: Id) ?p.AnyInputHandler {
    const result = state(view).handler.take() orelse return null;
    refresh(view);
    return result;
}

pub fn keyboardVisible(view: Id, visible: bool) void {
    state(view).responder.desired = visible;
    refresh(view);
}

pub fn configure(view: Id, configuration: input.TextInputConfiguration) void {
    if (state(view).responder.configure(configuration)) refresh(view);
}

pub fn changed(view: Id, change: input.TextInputStateChange) void {
    if (state(view).responder.changed(change)) refresh(view);
}

fn refresh(view: Id) void {
    if (!state(view).responder.schedule()) return;
    // Painting takes the handler temporarily. Observe the final handler only
    // after the GPUI window update has returned to the main run loop.
    send(void, view, "performSelector:withObject:afterDelay:", .{ n.sel("reconcileTextInput"), n.nil, @as(f64, 0) });
}

/// Pins the receiver through synchronous application callbacks. Withdrawing a
/// checked-out handler invalidates the borrow without resurrecting it.
const Access = struct {
    view: Id,
    box: d.HandlerSlot.Borrow,
    handler: *Handler,
    previous: bool,
    allocator: Allocator,
    session: u64,

    fn begin(view: Id, edit: bool) ?Access {
        const s = state(view);
        var box = s.handler.borrow() orelse return null;
        const handler = box.value.get(Handler) orelse {
            box.deinit();
            return null;
        };
        var access = Access{
            .view = n.retain(view),
            .box = box,
            .handler = handler,
            .previous = s.responder.native_edit,
            .allocator = s.allocator,
            .session = s.responder.session,
        };
        if (edit) {
            s.responder.native_edit = true;
            if (!d.canEdit(handler) or !access.current()) {
                access.deinit();
                return null;
            }
        }
        return access;
    }
    fn current(self: *const Access) bool {
        const s = state(self.view);
        return s.responder.valid(self.session) and self.box.generation == s.handler.generation;
    }
    fn deinit(self: *Access) void {
        self.box.deinit();
        state(self.view).responder.native_edit = self.previous;
        n.release(self.view);
    }
    fn read(self: *Access, r: Range) ?Id {
        const bytes = (d.read(self.allocator, self.handler, r) catch |err| {
            n.report(err);
            return null;
        }) orelse return null;
        defer self.allocator.free(bytes);
        if (!self.current()) return null;
        return n.string(bytes) catch null;
    }
};

fn canBecome(view: Id, _: Sel) callconv(.c) bool {
    return state(view).responder.canBecome();
}
fn resign(view: Id, cmd: Sel) callconv(.c) bool {
    _ = n.retain(view);
    defer n.release(view);
    const active = send(bool, view, "isFirstResponder", .{});
    const ok = n.super(bool, view, "UIView", cmd, .{});
    state(view).responder.resigned(active, ok);
    return ok;
}
fn reconcile(view: Id, _: Sel) callconv(.c) void {
    const s = state(view);
    const r = &s.responder;
    r.pending = false;
    r.eligible = false;
    if (r.desired) {
        if (Access.begin(view, false)) |a| {
            var access = a;
            defer access.deinit();
            r.eligible = d.eligible(a.handler) and access.current();
        }
    }
    const first = send(bool, view, "isFirstResponder", .{});
    if (r.canBecome()) {
        if (!first) _ = send(bool, view, "becomeFirstResponder", .{});
    } else if (first) {
        const previous = r.reconciling;
        r.reconciling = true;
        defer r.reconciling = previous;
        _ = send(bool, view, "resignFirstResponder", .{});
    }
    if (r.reload) {
        r.reload = false;
        if (send(bool, view, "isFirstResponder", .{})) send(void, view, "reloadInputViews", .{});
    }
    const steps = r.takeChanges().notifications();
    if (steps.len == 0) return;
    const target = objc_loadWeakRetained(&s.delegate) orelse return;
    defer n.release(target);
    for (steps) |step| switch (step) {
        .text_will => send(void, target, "textWillChange:", .{view}),
        .selection_will => send(void, target, "selectionWillChange:", .{view}),
        .selection_did => send(void, target, "selectionDidChange:", .{view}),
        .text_did => send(void, target, "textDidChange:", .{view}),
    };
}

fn position(session: u64, index: usize) ?Id {
    return n.autorelease(Position.new(.{ .offset = index, .session = session }) catch return null);
}
fn span(view: Id, range: Range) ?Id {
    return n.autorelease(Span.new(.{ .range = range, .session = state(view).responder.session }) catch return null);
}
fn offset(view: Id, obj: ?Id) ?usize {
    if (!n.isKind(obj, Position.cls)) return null;
    return Position.state(obj.?).validated(&state(view).responder);
}
fn validated(view: Id, obj: ?Id) ?Range {
    if (!n.isKind(obj, Span.cls)) return null;
    return Span.state(obj.?).validated(&state(view).responder);
}
fn rangeStart(obj: Id, _: Sel) callconv(.c) ?Id {
    return n.autorelease(Position.new(Span.state(obj).endpoint(true)) catch return null);
}
fn rangeEnd(obj: Id, _: Sel) callconv(.c) ?Id {
    return n.autorelease(Position.new(Span.state(obj).endpoint(false)) catch return null);
}
fn isEmpty(obj: Id, _: Sel) callconv(.c) bool {
    const r = Span.state(obj).range;
    return r.start >= r.end;
}
fn selectionRect(obj: Id, _: Sel) callconv(.c) n.Rect {
    return Selection.state(obj).rect;
}
fn containsStart(obj: Id, _: Sel) callconv(.c) bool {
    return Selection.state(obj).start;
}
fn containsEnd(obj: Id, _: Sel) callconv(.c) bool {
    return Selection.state(obj).end;
}
fn isVertical(_: Id, _: Sel) callconv(.c) bool {
    return false;
}
fn natural(_: Id, _: Sel) callconv(.c) isize {
    return -1;
}

fn document(view: Id) ?Range {
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    const region = d.document(access.handler);
    return if (access.current()) region else null;
}
fn hasText(view: Id, _: Sel) callconv(.c) bool {
    const r = document(view) orelse return false;
    return r.start < r.end;
}
fn insert(view: Id, _: Sel, text: ?Id) callconv(.c) void {
    var access = Access.begin(view, true) orelse return;
    defer access.deinit();
    access.handler.replaceTextInRange(null, n.utf8(text orelse return) orelse return) catch |err| n.report(err);
}

/// NSString clusters include surrogate pairs, combining marks and ZWJ emoji.
/// The index check is mandatory because NSString raises on an invalid index.
fn composed(text: Id, i: usize) ?Range {
    const length = send(usize, text, "length", .{});
    if (i >= length) return null;
    const part = send(n.Range, text, "rangeOfComposedCharacterSequenceAtIndex:", .{i});
    return d.checkedRange(part.location, part.length, length);
}
fn composedUtf8(bytes: []const u8, i: usize) ?Range {
    return composed(n.string(bytes) catch return null, i);
}
fn deleteBackward(view: Id, _: Sel) callconv(.c) void {
    var access = Access.begin(view, true) orelse return;
    defer access.deinit();
    const r = (d.deletion(access.allocator, access.handler, composedUtf8) catch |err| return n.report(err)) orelse return;
    if (!access.current()) return;
    access.handler.replaceTextInRange(r, "") catch |err| n.report(err);
}
fn keyboardType(_: Id, _: Sel) callconv(.c) isize {
    return 0;
}
fn autocorrect(view: Id, _: Sel) callconv(.c) isize {
    return if (state(view).responder.configuration.autocorrect) 2 else 1;
}
fn capitalization(view: Id, _: Sel) callconv(.c) isize {
    return switch (state(view).responder.configuration.autocapitalize) {
        .none => 0,
        .words => 1,
        .sentences => 2,
        .characters => 3,
    };
}
fn suggestions(view: Id, _: Sel) callconv(.c) isize {
    return if (state(view).responder.configuration.suggestions) 2 else 1;
}
fn returnKey(view: Id, _: Sel) callconv(.c) isize {
    return d.returnKey(state(view).responder.configuration.input_action);
}
fn textInRange(view: Id, _: Sel, obj: ?Id) callconv(.c) ?Id {
    const r = validated(view, obj) orelse return null;
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    return access.read(r);
}
fn replace(view: Id, _: Sel, obj: ?Id, text: ?Id) callconv(.c) void {
    const r = validated(view, obj) orelse return;
    var access = Access.begin(view, true) orelse return;
    defer access.deinit();
    if (d.allowed(access.handler, r) and access.current()) access.handler.replaceTextInRange(r, n.utf8(text orelse return) orelse return) catch |err| n.report(err);
}
fn selected(view: Id, _: Sel) callconv(.c) ?Id {
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    const selection = access.handler.selectedTextRange(false) orelse return null;
    return if (d.allowed(access.handler, selection.range) and access.current()) span(view, selection.range) else null;
}
fn setSelected(view: Id, _: Sel, obj: ?Id) callconv(.c) void {
    const r = validated(view, obj) orelse return;
    var access = Access.begin(view, true) orelse return;
    defer access.deinit();
    if (d.allowed(access.handler, r) and access.current()) access.handler.setSelectedTextRange(r);
}
fn marked(view: Id, _: Sel) callconv(.c) ?Id {
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    const r = access.handler.markedTextRange() orelse return null;
    return if (d.allowed(access.handler, r) and access.current()) span(view, r) else null;
}
fn style(view: Id, _: Sel) callconv(.c) ?Id {
    return n.autorelease(n.retain(state(view).marked_style orelse return null));
}
fn setStyle(view: Id, _: Sel, dict: ?Id) callconv(.c) void {
    const s = state(view);
    const old = s.marked_style;
    s.marked_style = n.get(dict, "copy");
    if (old) |obj| n.release(obj);
}
fn setMarked(view: Id, _: Sel, text: ?Id, selection: n.Range) callconv(.c) void {
    const bytes = if (text) |str| n.utf8(str) orelse return else "";
    const range = d.checkedRange(selection.location, selection.length, std.unicode.calcUtf16LeLen(bytes) catch return);
    var access = Access.begin(view, true) orelse return;
    defer access.deinit();
    access.handler.replaceAndMarkTextInRange(null, bytes, range) catch |err| n.report(err);
}
fn unmark(view: Id, _: Sel) callconv(.c) void {
    var access = Access.begin(view, true) orelse return;
    defer access.deinit();
    access.handler.unmarkText();
}

fn beginning(view: Id, _: Sel) callconv(.c) ?Id {
    const session = state(view).responder.session;
    return position(session, if (document(view)) |r| r.start else 0);
}
fn end(view: Id, _: Sel) callconv(.c) ?Id {
    const session = state(view).responder.session;
    return position(session, if (document(view)) |r| r.end else 0);
}
fn textRange(view: Id, _: Sel, a: ?Id, b: ?Id) callconv(.c) ?Id {
    const first = offset(view, a) orelse return null;
    const last = offset(view, b) orelse return null;
    return span(view, .init(@min(first, last), @max(first, last)));
}
fn positionOffset(view: Id, _: Sel, pos: ?Id, delta: isize) callconv(.c) ?Id {
    const index = offset(view, pos) orelse return null;
    const session = state(view).responder.session;
    const target = d.checkedOffset(index, delta, document(view) orelse return null) orelse return null;
    return position(session, target);
}
const right = 2;
const left = 3;
const up = 4;
fn positionDirection(view: Id, cmd: Sel, pos: ?Id, direction: isize, count: isize) callconv(.c) ?Id {
    _ = offset(view, pos) orelse return null;
    switch (direction) {
        left => return positionOffset(view, cmd, pos, std.math.negate(count) catch return null),
        right => return positionOffset(view, cmd, pos, count),
        else => {
            _ = n.retain(view);
            defer n.release(view);
            const rect = caretRect(view, cmd, pos);
            _ = offset(view, pos) orelse return null;
            const sign: f64 = if (direction == up) -1 else 1;
            return closest(view, cmd, .{ .x = rect.origin.x, .y = rect.origin.y + rect.size.height * (0.5 + sign * @as(f64, @floatFromInt(count))) });
        },
    }
}
fn compare(view: Id, _: Sel, a: ?Id, b: ?Id) callconv(.c) isize {
    return switch (std.math.order(offset(view, a) orelse return 0, offset(view, b) orelse return 0)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}
fn distance(view: Id, _: Sel, a: ?Id, b: ?Id) callconv(.c) isize {
    const first = std.math.cast(isize, offset(view, a) orelse return 0) orelse return 0;
    const last = std.math.cast(isize, offset(view, b) orelse return 0) orelse return 0;
    return last - first;
}
fn delegate(view: Id, _: Sel) callconv(.c) ?Id {
    return n.autorelease(objc_loadWeakRetained(&state(view).delegate) orelse return null);
}
fn setDelegate(view: Id, _: Sel, obj: ?Id) callconv(.c) void {
    _ = objc_storeWeak(&state(view).delegate, obj);
}
fn tokenizer(view: Id, _: Sel) callconv(.c) ?Id {
    return n.autorelease(n.create(n.class("UITextInputStringTokenizer"), "initWithTextInput:", .{view}) catch return null);
}
fn farthest(view: Id, _: Sel, obj: ?Id, direction: isize) callconv(.c) ?Id {
    const r = validated(view, obj) orelse return null;
    return position(state(view).responder.session, if (direction == left or direction == up) r.start else r.end);
}
fn extending(view: Id, _: Sel, pos: ?Id, direction: isize) callconv(.c) ?Id {
    const index = offset(view, pos) orelse return null;
    return characterRange(view, if (direction == left or direction == up) std.math.sub(usize, index, 1) catch return null else index);
}
fn baseDirection(view: Id, _: Sel, pos: ?Id, _: isize) callconv(.c) isize {
    _ = offset(view, pos);
    return -1;
}
fn setDirection(view: Id, _: Sel, direction: isize, obj: ?Id) callconv(.c) void {
    _ = validated(view, obj) orelse return;
    if (direction != -1) std.log.warn("GPUI input handlers cannot override paragraph writing direction", .{});
}
fn bounds(view: Id, r: Range) ?n.Rect {
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    if (!d.allowed(access.handler, r) or !access.current()) return null;
    const rect = access.handler.boundsForRange(r) orelse return null;
    return if (access.current()) .fromBounds(rect) else null;
}
fn firstRect(view: Id, _: Sel, obj: ?Id) callconv(.c) n.Rect {
    return bounds(view, validated(view, obj) orelse return .{}) orelse .{};
}
fn visibleCaret(rect: n.Rect) n.Rect {
    var result = rect;
    result.size.width = @max(1, rect.size.width);
    return result;
}
fn caretRect(view: Id, _: Sel, pos: ?Id) callconv(.c) n.Rect {
    const r = Range.caret(offset(view, pos) orelse return .{});
    return visibleCaret(bounds(view, r) orelse return .{});
}
fn selectionRects(view: Id, _: Sel, obj: ?Id) callconv(.c) ?Id {
    const empty = n.get(n.class("NSArray"), "array");
    const r = validated(view, obj) orelse return empty;
    var access = Access.begin(view, false) orelse return empty;
    defer access.deinit();
    if (!d.allowed(access.handler, r) or !access.current()) return empty;
    const fragments = access.handler.selectionBoundsForRange(access.allocator, r) catch |err| {
        n.report(err);
        return empty;
    };
    defer access.allocator.free(fragments);
    if (!access.current()) return empty;
    const result = n.get(n.class("NSMutableArray"), "array") orelse return empty;
    for (fragments, 0..) |fragment, i| {
        const item = Selection.new(.{ .rect = .fromBounds(fragment), .start = i == 0, .end = i + 1 == fragments.len }) catch return empty;
        defer n.release(item);
        send(void, result, "addObject:", .{item});
    }
    return result;
}
fn closest(view: Id, _: Sel, point: n.Point) callconv(.c) ?Id {
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    const index = access.handler.characterIndexForPoint(point.logical()) orelse return null;
    return if (d.allowed(access.handler, .caret(index)) and access.current()) position(access.session, index) else null;
}
fn closestWithin(view: Id, cmd: Sel, point: n.Point, obj: ?Id) callconv(.c) ?Id {
    const r = validated(view, obj) orelse return null;
    _ = n.retain(view);
    defer n.release(view);
    const index = offset(view, closest(view, cmd, point)) orelse return null;
    return position(state(view).responder.session, std.math.clamp(index, r.start, r.end));
}
fn characterRange(view: Id, index: usize) ?Id {
    var access = Access.begin(view, false) orelse return null;
    defer access.deinit();
    const region = d.document(access.handler) orelse return null;
    if (index < region.start or index >= region.end) return null;
    const text = access.read(region) orelse return null;
    const cluster = composed(text, index - region.start) orelse return null;
    return span(view, .init(region.start + cluster.start, region.start + cluster.end));
}
fn characterAt(view: Id, cmd: Sel, point: n.Point) callconv(.c) ?Id {
    _ = n.retain(view);
    defer n.release(view);
    const index = offset(view, closest(view, cmd, point)) orelse return null;
    return characterRange(view, index);
}
fn textInputView(view: Id, _: Sel) callconv(.c) Id {
    // The editor uses the Metal view's coordinates, not the one-point proxy.
    return n.get(view, "superview") orelse view;
}

test "ios.text_input visible caret preserves origin, height and nonzero width" {
    var rect = n.Rect{ .origin = .{ .x = 12, .y = 20 }, .size = .{ .height = 30 } };
    const caret = visibleCaret(rect);
    try std.testing.expectEqualDeep(rect.origin, caret.origin);
    try std.testing.expectEqualDeep(n.Size{ .width = 1, .height = 30 }, caret.size);
    rect.size.width = 2;
    try std.testing.expectEqualDeep(rect, visibleCaret(rect));
}
