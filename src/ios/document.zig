//! Editing and responder state for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_ios/src/ios/text_input.rs. The focused GPUI handler
//! is the only document. UIKit positions are absolute UTF-16 code units.
const std = @import("std");
const input = @import("../input.zig");
const p = @import("../platform.zig");
const FocusId = @import("../focus.zig").FocusId;
const testing = std.testing;
const Allocator = std.mem.Allocator;
pub const Range = input.UTF16Range;

/// Native positions and both endpoints of a range retain the identity of the
/// document that created them, even if the responder has moved to a new field.
pub const Position = struct {
    offset: usize,
    session: u64,

    pub fn validated(self: Position, responder: *const Responder) ?usize {
        return if (responder.valid(self.session)) self.offset else null;
    }
};

pub const Span = struct {
    range: Range,
    session: u64,

    pub fn validated(self: Span, responder: *const Responder) ?Range {
        return if (responder.valid(self.session)) self.range else null;
    }
    pub fn endpoint(self: Span, beginning: bool) Position {
        return .{ .offset = if (beginning) self.range.start else self.range.end, .session = self.session };
    }
};

pub fn contains(outer: Range, inner: Range) bool {
    return outer.start <= inner.start and inner.start <= inner.end and inner.end <= outer.end;
}

pub fn checkedRange(location: usize, length: usize, limit: usize) ?Range {
    const end = std.math.add(usize, location, length) catch return null;
    return if (end <= limit) .init(location, end) else null;
}

pub fn checkedOffset(position: usize, delta: isize, limits: Range) ?usize {
    const result = if (delta < 0)
        std.math.sub(usize, position, @abs(delta)) catch return null
    else
        std.math.add(usize, position, @as(usize, @intCast(delta))) catch return null;
    return if (contains(limits, .caret(result))) result else null;
}

pub fn document(handler: anytype) ?Range {
    const r = handler.textInputEditableRange() orelse Range.init(0, handler.textLengthUtf16() orelse return null);
    return if (r.start <= r.end) r else null;
}

pub fn allowed(handler: anytype, r: Range) bool {
    return contains(document(handler) orelse return false, r);
}

pub fn eligible(handler: anytype) bool {
    if (!handler.queryAcceptsFocusedTextInput()) return false;
    const region = document(handler) orelse return false;
    const selected = handler.selectedTextRange(false) orelse return false;
    return contains(region, selected.range);
}

pub fn canEdit(handler: anytype) bool {
    const selected = handler.selectedTextRange(false) orelse return false;
    const marked = handler.markedTextRange();
    if (!allowed(handler, selected.range)) return false;
    if (marked) |r| if (!allowed(handler, r)) return false;
    return handler.queryAcceptsFocusedTextInput();
}

/// UITextInput has no channel for returning adjusted endpoints. Reject a
/// split surrogate or an editor adjustment across the editable boundary.
pub fn read(a: Allocator, handler: anytype, r: Range) !?[]u8 {
    if (!allowed(handler, r)) return null;
    var adjusted: ?Range = null;
    const bytes = try handler.textForRange(a, r, &adjusted) orelse return null;
    if ((adjusted == null or std.meta.eql(adjusted.?, r)) and
        (std.unicode.calcUtf16LeLen(bytes) catch null) == r.end - r.start) return bytes;
    a.free(bytes);
    return null;
}

/// The native callback computes a composed character with NSString. Keeping
/// the editable origin separate preserves offsets in embedded text regions.
pub fn deletion(a: Allocator, handler: anytype, comptime composed: anytype) !?Range {
    const selection = handler.selectedTextRange(false) orelse return null;
    var r = selection.range;
    if (r.start == r.end) {
        const start = (document(handler) orelse return null).start;
        if (r.start <= start) return null;
        const bytes = try read(a, handler, .init(start, r.start)) orelse return null;
        defer a.free(bytes);
        const last = composed(bytes, r.start - start - 1) orelse return null;
        if (!contains(.init(0, r.start - start), last)) return null;
        r.start = start + last.start;
    }
    return if (allowed(handler, r)) r else null;
}

pub fn returnKey(action: input.TextInputAction) isize {
    return switch (action) {
        .unspecified, .enter, .previous => 0,
        .go => 1,
        .next => 4,
        .search => 6,
        .send => 7,
        .done => 9,
    };
}

/// A session never repeats, including A -> B -> A or responder destruction.
/// All access is confined to the main thread. Zero is reserved for nil.
var next_session = std.atomic.Value(u64).init(1);
fn newSession() u64 {
    const id = next_session.fetchAdd(1, .monotonic);
    if (id == 0) @panic("iOS text session identifiers exhausted");
    return id;
}

pub const Changes = struct {
    content: bool = false,
    selection: bool = false,

    pub fn notifications(self: Changes) []const Notification {
        if (self.content) return &.{ .text_will, .selection_will, .selection_did, .text_did };
        return if (self.selection) &.{ .selection_will, .selection_did } else &.{};
    }
    pub const Notification = enum { text_will, selection_will, selection_did, text_did };
};

pub const Responder = struct {
    session: u64,
    field: ?FocusId = null,
    configuration: input.TextInputConfiguration = .{},
    desired: bool = false,
    eligible: bool = false,
    reconciling: bool = false,
    pending: bool = false,
    reload: bool = false,
    changes: Changes = .{},
    native_edit: bool = false,

    pub fn init() Responder {
        return .{ .session = newSession() };
    }
    pub fn valid(self: *const Responder, session: u64) bool {
        return self.session != 0 and self.session == session;
    }
    pub fn canBecome(self: Responder) bool {
        return self.desired and self.eligible;
    }
    pub fn resigned(self: *Responder, was_first: bool, success: bool) void {
        if (was_first and success and !self.reconciling) {
            self.desired = false;
            self.eligible = false;
        }
    }
    pub fn schedule(self: *Responder) bool {
        if (self.pending) return false;
        self.pending = true;
        return true;
    }
    pub fn configure(self: *Responder, value: input.TextInputConfiguration) bool {
        if (self.configuration.eql(value)) return false;
        self.configuration = value;
        self.reload = true;
        return true;
    }
    pub fn setField(self: *Responder, field: ?FocusId) void {
        if (self.field == field) return;
        self.session = newSession();
        // UIKit can query this synchronously before deferred reconciliation.
        // The previous document's eligibility never authorizes a new field.
        self.eligible = false;
        self.field = field;
        if (field != null) _ = self.changed(.focus_gained);
    }
    pub fn changed(self: *Responder, change: input.TextInputStateChange) bool {
        switch (change) {
            .focus_gained => {
                self.changes = .{ .content = true, .selection = true };
                self.desired = true;
            },
            .focus_lost => {
                self.session = newSession();
                self.field = null;
                self.desired = false;
                self.eligible = false;
            },
            .selection_changed, .content_changed => {
                if (self.native_edit) return false;
                self.changes.selection = true;
                if (change == .content_changed) self.changes.content = true;
            },
        }
        return true;
    }
    pub fn takeChanges(self: *Responder) Changes {
        defer self.changes = .{};
        return self.changes;
    }
};

/// A reentrant take of an empty slot still means withdrawal. A frame can
/// publish a replacement before an editor callback unwinds.
pub const HandlerSlot = struct {
    value: ?p.AnyInputHandler = null,
    generation: u64 = 0,

    pub fn take(self: *HandlerSlot) ?p.AnyInputHandler {
        self.generation +%= 1;
        defer self.value = null;
        return self.value;
    }
    pub fn replace(self: *HandlerSlot, value: p.AnyInputHandler) void {
        var old = self.take();
        self.value = value;
        if (old) |*box| box.deinit();
    }
    pub fn deinit(self: *HandlerSlot) void {
        if (self.take()) |box| p.discard(box);
    }
    pub fn borrow(self: *HandlerSlot) ?Borrow {
        const value = self.value orelse return null;
        self.value = null;
        return .{ .slot = self, .value = value, .generation = self.generation };
    }
    pub const Borrow = struct {
        slot: *HandlerSlot,
        value: p.AnyInputHandler,
        generation: u64,
        pub fn deinit(self: *Borrow) void {
            if (self.slot.generation == self.generation) self.slot.value = self.value else self.value.deinit();
        }
    };
};

test "ios.document offset arithmetic matches wide signed reference, including extremes" {
    const limits = Range.init(4, 8);
    try testing.expect(contains(limits, .caret(4)));
    try testing.expect(contains(limits, .caret(8)));
    try testing.expect(!contains(limits, .init(6, 5)));
    try testing.expect(!contains(limits, .init(3, 5)));
    try testing.expect(!contains(limits, .init(7, 9)));
    try testing.expectEqual(Range.init(1, 3), checkedRange(1, 2, 5).?);
    try testing.expectEqual(Range.caret(5), checkedRange(5, 0, 5).?);
    try testing.expectEqual(null, checkedRange(std.math.maxInt(usize), 1, 5));
    try testing.expectEqual(null, checkedRange(4, 2, 5));
    try testing.expectEqual(null, checkedOffset(0, std.math.minInt(isize), limits));
    try testing.expectEqual(null, checkedOffset(4, -1, limits));
    try testing.expectEqual(4, checkedOffset(6, -2, limits).?);
    var random = std.Random.DefaultPrng.init(0xced);
    const r = random.random();
    for (0..2048) |_| {
        const pos = r.int(usize);
        const delta = r.int(isize);
        const sum = @as(i128, pos) + delta;
        const end = r.int(usize);
        const expected: ?usize = if (sum >= 4 and sum <= end) @intCast(sum) else null;
        try testing.expectEqual(expected, checkedOffset(pos, delta, .init(4, end)));
    }
}

test "ios.document responder invalidates stale sessions and preserves native dismissal" {
    var state = Responder.init();
    const first: FocusId = @fromBackingInt(11);
    const second: FocusId = @fromBackingInt(12);
    state.setField(first);
    const session = state.session;
    try testing.expect(state.desired and !state.canBecome());
    try testing.expect(state.schedule());
    try testing.expect(!state.schedule());
    state.pending = false;
    try testing.expectEqualSlices(Changes.Notification, &.{ .text_will, .selection_will, .selection_did, .text_did }, state.takeChanges().notifications());
    state.eligible = true;
    state.resigned(false, true);
    state.resigned(true, false);
    try testing.expect(state.canBecome());
    state.reconciling = true;
    state.resigned(true, true);
    try testing.expect(state.desired);
    state.reconciling = false;
    state.resigned(true, true);
    state.setField(first);
    try testing.expect(!state.desired and !state.eligible);
    try testing.expect(state.valid(session));
    try testing.expectEqual(0, state.takeChanges().notifications().len);
    state.setField(second);
    try testing.expect(state.desired and !state.valid(session));
    state.setField(first);
    try testing.expect(!state.valid(session));
    const returned = state.session;
    _ = state.takeChanges();
    state.native_edit = true;
    try testing.expect(!state.changed(.content_changed));
    state.native_edit = false;
    try testing.expect(state.changed(.selection_changed));
    try testing.expectEqualSlices(Changes.Notification, &.{ .selection_will, .selection_did }, state.takeChanges().notifications());
    try testing.expect(state.valid(returned));
    try testing.expect(state.changed(.focus_lost));
    try testing.expect(!state.valid(returned) and !state.desired and state.field == null);
    try testing.expect(!state.valid(Responder.init().session));
    try testing.expect(state.configure(.{ .suggestions = true, .input_action = .search }));
    try testing.expect(!state.configure(state.configuration));
    try testing.expectEqual(6, returnKey(state.configuration.input_action));
}

test "ios.document handler checkout handles replacement, nested withdrawal and drop" {
    const Item = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var slot = HandlerSlot{};
    defer slot.deinit();
    const item = Item{ .drops = &drops };
    slot.replace(try .init(testing.allocator, item));
    var first = slot.borrow().?;
    try testing.expect(slot.borrow() == null);
    first.deinit();
    first = slot.borrow().?;
    slot.replace(try .init(testing.allocator, item));
    var nested = slot.borrow().?;
    nested.deinit();
    p.discard(slot.take().?);
    first.deinit();
    try testing.expect(slot.value == null);
    try testing.expectEqual(2, drops);
    slot.replace(try .init(testing.allocator, item));
    first = slot.borrow().?;
    try testing.expect(slot.take() == null);
    first.deinit();
    try testing.expectEqual(3, drops);
    try testing.expect(slot.value == null);
}

const Fixture = struct {
    editable: ?Range = .init(10, 13),
    selected: ?input.UTF16Selection = .{ .range = .caret(13) },
    marked: ?Range = null,
    focused: bool = true,
    text: []const u8 = "a😀",
    adjust: ?Range = null,
    reads: usize = 0,
    fn selectedTextRange(self: *Fixture, _: bool) ?input.UTF16Selection {
        return self.selected;
    }
    fn markedTextRange(self: *Fixture) ?Range {
        return self.marked;
    }
    fn queryAcceptsFocusedTextInput(self: *Fixture) bool {
        return self.focused;
    }
    fn textInputEditableRange(self: *Fixture) ?Range {
        return self.editable;
    }
    fn textLengthUtf16(_: *Fixture) ?usize {
        return 100;
    }
    fn textForRange(self: *Fixture, a: Allocator, _: Range, adjusted: *?Range) !?[]u8 {
        self.reads += 1;
        adjusted.* = self.adjust;
        return try a.dupe(u8, self.text);
    }
    fn composed(bytes: []const u8, i: usize) ?Range {
        if (std.mem.eql(u8, bytes, "a😀") and i == 2) return .init(1, 3);
        return null;
    }
};

test "ios.document no reads outside an editable range or adjusted UTF-16 results" {
    const a = testing.allocator;
    var h = Fixture{};
    try testing.expect(eligible(&h) and canEdit(&h));
    try testing.expectEqual(null, try read(a, &h, .init(9, 12)));
    try testing.expectEqual(0, h.reads);
    try testing.expectEqual(Range.init(11, 13), (try deletion(a, &h, Fixture.composed)).?);
    h.selected = .{ .range = .init(10, 12) };
    try testing.expectEqual(Range.init(10, 12), (try deletion(a, &h, Fixture.composed)).?);
    try testing.expectEqual(1, h.reads);
    h.adjust = .init(9, 12);
    try testing.expectEqual(null, try read(a, &h, .init(10, 13)));
    h.adjust = null;
    h.text = "😀";
    try testing.expectEqual(null, try read(a, &h, .init(10, 13)));
    h.text = "\xff";
    try testing.expectEqual(null, try read(a, &h, .init(10, 13)));
    h.marked = .init(9, 11);
    try testing.expect(eligible(&h) and !canEdit(&h));
    h.selected = .{ .range = .caret(9) };
    try testing.expect(!eligible(&h));
    h.editable = null;
    try testing.expect(canEdit(&h));
    h.focused = false;
    try testing.expect(!eligible(&h) and !canEdit(&h));
    h.editable = .init(13, 10);
    try testing.expectEqual(null, document(&h));
}

test "ios.document native eligibility lasts through a repaint but never crosses a field or blur" {
    var state = Responder.init();
    const field: FocusId = @fromBackingInt(5);
    state.setField(field);
    state.eligible = true;
    state.setField(field);
    try testing.expect(state.canBecome());
    state.setField(@as(FocusId, @fromBackingInt(6)));
    try testing.expect(state.desired and !state.canBecome());
    state.eligible = true;
    _ = state.changed(.focus_lost);
    _ = state.changed(.focus_gained);
    try testing.expect(state.desired and !state.canBecome());
}

test "ios.document stale native spans and their endpoints never enter an equally sized replacement document" {
    var view = Responder.init();
    const first: FocusId = @fromBackingInt(1);
    const second: FocusId = @fromBackingInt(2);
    view.setField(first);
    const old = Span{ .session = view.session, .range = .init(10, 13) };
    const old_start = old.endpoint(true);
    try testing.expectEqual(10, old_start.validated(&view).?);
    try testing.expectEqual(13, old.endpoint(false).validated(&view).?);
    var h = Fixture{};
    view.setField(second);
    if (old.validated(&view)) |r| {
        if (try read(testing.allocator, &h, r)) |bytes| testing.allocator.free(bytes);
    }
    try testing.expectEqual(0, h.reads);
    try testing.expectEqual(null, old_start.validated(&view));
    try testing.expectEqual(null, old.endpoint(false).validated(&view));
    const fresh = Span{ .session = view.session, .range = old.range };
    const bytes = (try read(testing.allocator, &h, fresh.validated(&view).?)).?;
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("a😀", bytes);
    try testing.expectEqual(1, h.reads);
    view.setField(first);
    try testing.expectEqual(null, old.validated(&view));
    try testing.expectEqual(null, fresh.validated(&view));
    const returned = Span{ .session = view.session, .range = old.range };
    view.setField(first);
    _ = view.changed(.content_changed);
    try testing.expectEqualDeep(old.range, returned.validated(&view).?);
    _ = view.changed(.focus_lost);
    try testing.expectEqual(null, returned.validated(&view));
    const foreign = Responder.init();
    try testing.expectEqual(null, returned.endpoint(true).validated(&foreign));
}

test "ios.document composed deletion respects nonzero region origins and allocation failure" {
    const Cluster = struct {
        fn last(text: []const u8, index: usize) ?Range {
            const units = std.unicode.calcUtf16LeLen(text) catch return null;
            if (index >= units or units < 2) return null;
            return .init(1, units);
        }
    };
    for ([_][]const u8{ "ae\u{301}", "a😀", "a👨‍👩‍👧‍👦" }) |bytes| {
        const limit = 10 + try std.unicode.calcUtf16LeLen(bytes);
        var h = Fixture{ .text = bytes, .editable = .init(10, limit), .selected = .{ .range = .caret(limit) } };
        try testing.expectEqual(Range.init(11, limit), (try deletion(testing.allocator, &h, Cluster.last)).?);
        try testing.expectError(error.OutOfMemory, deletion(testing.failing_allocator, &h, Cluster.last));
        h.selected = .{ .range = .caret(10) };
        try testing.expectEqual(null, try deletion(testing.failing_allocator, &h, Cluster.last));
    }
}
