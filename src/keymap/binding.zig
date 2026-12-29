//! Keybinding construction and partial chord matching.
const std = @import("std");
const unicode = @import("unicode.zig");
const Action = @import("../action.zig").Action;
const keyboard = @import("../keystroke.zig");
const Keystroke = keyboard.Keystroke;
const KeybindingKeystroke = keyboard.KeybindingKeystroke;
const Predicate = @import("context.zig").KeyBindingContextPredicate;
const Allocator = std.mem.Allocator;
const String = []const u8;

/// Index into caller-owned metadata, with smaller values representing
/// stronger sources during NoAction suppression.
pub const KeyBindingMetaIndex = u32;

pub const KeyBinding = struct {
    action: Action,
    keystrokes: []KeybindingKeystroke,
    context_predicate: ?Predicate = null,
    meta: ?KeyBindingMetaIndex = null,
    /// JSON input used to construct the action, retained for keymap editors.
    action_input: ?String = null,

    pub const LoadOptions = struct {
        os: ?keyboard.OperatingSystem = null,
        mapper: keyboard.PlatformKeyboardMapper = .{},
        use_key_equivalents: bool = false,
        context_predicate: ?Predicate = null,
        action_input: ?String = null,
    };

    /// Explicit modifiers only. Copies the action and parses a context expression.
    pub fn init(allocator: Allocator, source: String, action: Action, context: ?String) !KeyBinding {
        var result = try load(allocator, source, action, .{});
        errdefer result.deinit(allocator);
        if (context) |text| result.context_predicate = try Predicate.parse(allocator, text);
        return result;
    }

    /// Parse a chord, mapping each stroke through the supplied layout. All
    /// borrowed inputs can be released immediately after this call.
    pub fn load(allocator: Allocator, source: String, action: Action, options: LoadOptions) !KeyBinding {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidKeystroke;
        var strokes: std.ArrayList(KeybindingKeystroke) = .empty;
        errdefer {
            for (strokes.items) |*stroke| stroke.deinit(allocator);
            strokes.deinit(allocator);
        }
        var rest = source;
        while (rest.len != 0) {
            _ = unicode.consumeWhile(&rest, unicode.isWhitespace);
            if (rest.len == 0) break;
            const token = unicode.consumeWhile(&rest, isNonWhitespace);
            var stroke = if (options.os) |os| try Keystroke.parseWithOs(allocator, token, os) else try Keystroke.parse(allocator, token);
            defer stroke.deinit(allocator);
            try strokes.ensureUnusedCapacity(allocator, 1);
            strokes.appendAssumeCapacity(try KeybindingKeystroke.newWithMapper(allocator, stroke, options.use_key_equivalents, options.mapper));
        }

        var result: KeyBinding = .{
            .action = try action.clone(allocator),
            .keystrokes = &.{},
        };
        errdefer result.deinit(allocator);
        if (options.context_predicate) |p| result.context_predicate = try p.clone(allocator);
        if (options.action_input) |input| result.action_input = try allocator.dupe(u8, input);
        result.keystrokes = try strokes.toOwnedSlice(allocator);
        return result;
    }

    fn isNonWhitespace(cp: u21) bool {
        return !unicode.isWhitespace(cp);
    }

    pub fn clone(self: *const KeyBinding, allocator: Allocator) !KeyBinding {
        var result: KeyBinding = .{
            .action = try self.action.clone(allocator),
            .keystrokes = &.{},
            .meta = self.meta,
        };
        errdefer result.deinit(allocator);
        if (self.context_predicate) |p| result.context_predicate = try p.clone(allocator);
        if (self.action_input) |s| result.action_input = try allocator.dupe(u8, s);
        const strokes = try allocator.alloc(KeybindingKeystroke, self.keystrokes.len);
        var initialized: usize = 0;
        errdefer {
            for (strokes[0..initialized]) |*stroke| stroke.deinit(allocator);
            allocator.free(strokes);
        }
        for (strokes, self.keystrokes) |*dest, src| {
            dest.* = try src.clone(allocator);
            initialized += 1;
        }
        result.keystrokes = strokes;
        return result;
    }

    pub fn deinit(self: *KeyBinding, allocator: Allocator) void {
        self.action.deinit(allocator);
        for (self.keystrokes) |*stroke| stroke.deinit(allocator);
        allocator.free(self.keystrokes);
        if (self.context_predicate) |*predicate| predicate.deinit(allocator);
        if (self.action_input) |input| allocator.free(input);
        self.* = undefined;
    }

    /// Return the same owned value with metadata set. Ownership moves to the result.
    pub fn withMeta(self: KeyBinding, meta: KeyBindingMetaIndex) KeyBinding {
        var result = self;
        result.setMeta(meta);
        return result;
    }

    pub fn setMeta(self: *KeyBinding, meta: KeyBindingMetaIndex) void {
        self.meta = meta;
    }

    /// null means no match, true means a proper prefix and false a full match.
    pub fn matchKeystrokes(self: *const KeyBinding, typed: []const Keystroke) ?bool {
        return self.matchSequence(typed);
    }

    /// Also accepts a slice of KeybindingKeystroke or custom asKeystroke values.
    pub fn matchSequence(self: *const KeyBinding, typed: anytype) ?bool {
        if (typed.len > self.keystrokes.len) return null;
        for (self.keystrokes[0..typed.len], typed) |target, event| {
            if (!keyboard.asKeystroke(event).shouldMatch(target)) return null;
        }
        return self.keystrokes.len > typed.len;
    }

    pub fn sameKeystrokes(self: *const KeyBinding, other: *const KeyBinding) bool {
        if (self.keystrokes.len != other.keystrokes.len) return false;
        for (self.keystrokes, other.keystrokes) |a, b| if (!a.eql(b)) return false;
        return true;
    }
};

const testing = std.testing;
const alloc = testing.allocator;
test "typed characters match physical keys and consume exactly their composing modifiers" {
    const cases = [_]struct { String, String, bool }{
        .{ "alt-s->ß", "ß", true },
        .{ "ctrl-alt-q->@", "@", true },
        .{ "ctrl-alt-q->@", "ctrl-@", false },
        .{ "ctrl-alt-q->@", "ctrl-alt-q", true },
        .{ "ctrl-;->ö", "ctrl-ö", true },
        .{ "ctrl-;->ö", "ö", false },
        .{ "ctrl-;->ö", "ctrl-;", true },
        .{ "cmd-;->ö", "cmd-ö", true },
        .{ "cmd-;->ö", "ö", false },
        .{ "alt-a->a", "a", false },
        .{ "shift-2->@", "@", true },
    };
    for (cases) |case| {
        var stroke = try Keystroke.parse(alloc, case[0]);
        defer stroke.deinit(alloc);
        var binding = try KeyBinding.init(alloc, case[1], .unit("test::Example"), null);
        defer binding.deinit(alloc);
        try testing.expectEqual(@as(?bool, if (case[2]) false else null), binding.matchKeystrokes(&.{stroke}));
        try testing.expectEqual(true, binding.matchKeystrokes(&.{}));
        try testing.expectEqual(null, binding.matchKeystrokes(&.{ stroke, stroke }));
    }
}

test "dynamic keyboard layout maps display keys and retains independent metadata" {
    const Mapper = struct {
        fn map(_: ?*const anyopaque, gpa: Allocator, stroke: Keystroke, enabled: bool) Allocator.Error!KeybindingKeystroke {
            if (enabled and std.mem.eql(u8, stroke.key, "@")) return .init(gpa, stroke, .controlShift(), "2");
            return .fromKeystroke(gpa, stroke);
        }
    };
    const layout: keyboard.PlatformKeyboardLayout = .{ .id = "us", .name = "US", .mapper = .{ .map_fn = Mapper.map } };
    var pred = try Predicate.parse(alloc, "Editor");
    defer pred.deinit(alloc);
    var binding = (try KeyBinding.load(alloc, "secondary-@\u{a0}a", .unit("test::Layout"), .{
        .os = .windows,
        .mapper = layout.mapper,
        .use_key_equivalents = true,
        .context_predicate = pred,
        .action_input = "{}",
    })).withMeta(2);
    defer binding.deinit(alloc);
    var copy = try binding.clone(alloc);
    defer copy.deinit(alloc);
    try testing.expect(copy.sameKeystrokes(&binding));
    try testing.expect(copy.context_predicate.?.eql(pred));
    try testing.expectEqualStrings("{}", copy.action_input.?);
    try testing.expectEqual(2, copy.meta.?);
    try testing.expectEqual(2, copy.keystrokes.len);
    try testing.expectFmt("ctrl-shift-2", "{f}", .{copy.keystrokes[0].display(.windows)});
    try testing.expectEqual(false, copy.matchKeystrokes(&.{ .{ .key = "@", .modifiers = .controlKey() }, .{ .key = "a" } }));
    try testing.expectError(error.InvalidKeystroke, KeyBinding.init(alloc, "x ctrl-z-", .unit("test::Layout"), null));
    try testing.expectError(error.UnexpectedEnd, KeyBinding.init(alloc, "x", .unit("test::Layout"), "Editor &&"));
}
