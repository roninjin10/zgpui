//! Keyboard events, shortcut notation and keyboard layout adapters.
//!
//! Struct literals borrow string slices. parse, clone, withSimulatedIme and
//! mapping functions return owned values. Release them with deinit using
//! the same allocator. display borrows its receiver.
const std = @import("std");
const unicode = @import("keymap/unicode.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const String = []const u8;

/// The host OS can differ from the build target, e.g. a browser on a Mac.
pub const OperatingSystem = enum { mac, windows, linux, freebsd, illumos, ios, android, unknown };
pub const PlatformTarget = enum { native, web };
pub const PlatformInfo = struct {
    os: OperatingSystem,
    target: PlatformTarget,

    pub fn isMac(self: PlatformInfo) bool {
        return self.os == .mac;
    }
};

pub const Capslock = struct { on: bool = false };

/// Keyboard modifier state. Platform means Command, Super or Windows.
pub const Modifiers = packed struct(u5) {
    control: bool = false,
    alt: bool = false,
    shift: bool = false,
    platform: bool = false,
    function: bool = false,

    pub fn none() Modifiers {
        return .{};
    }
    pub fn command() Modifiers {
        return .{ .platform = true };
    }
    pub fn windows() Modifiers {
        return command();
    }
    pub fn superKey() Modifiers {
        return command();
    }
    pub fn controlKey() Modifiers {
        return .{ .control = true };
    }
    pub fn altKey() Modifiers {
        return .{ .alt = true };
    }
    pub fn shiftKey() Modifiers {
        return .{ .shift = true };
    }
    pub fn functionKey() Modifiers {
        return .{ .function = true };
    }
    pub fn commandShift() Modifiers {
        return .{ .platform = true, .shift = true };
    }
    pub fn controlShift() Modifiers {
        return .{ .control = true, .shift = true };
    }

    pub fn bits(self: Modifiers) u5 {
        return @bitCast(self);
    }
    pub fn eql(self: Modifiers, other: Modifiers) bool {
        return self.bits() == other.bits();
    }
    pub fn modified(self: Modifiers) bool {
        return self.bits() != 0;
    }
    pub fn numberOfModifiers(self: Modifiers) u8 {
        return @popCount(self.bits());
    }
    pub fn isSubsetOf(self: Modifiers, other: Modifiers) bool {
        return self.bitAnd(other).eql(self);
    }

    pub fn secondaryKey(os: OperatingSystem) Modifiers {
        return if (os == .mac) command() else controlKey();
    }

    pub fn secondary(self: Modifiers, os: OperatingSystem) bool {
        return secondaryKey(os).isSubsetOf(self);
    }

    pub fn bitAnd(self: Modifiers, other: Modifiers) Modifiers {
        return @bitCast(self.bits() & other.bits());
    }
    pub fn bitOr(self: Modifiers, other: Modifiers) Modifiers {
        return @bitCast(self.bits() | other.bits());
    }
    pub fn bitXor(self: Modifiers, other: Modifiers) Modifiers {
        return @bitCast(self.bits() ^ other.bits());
    }
};

pub const keystroke_parse_expected_message =
    "Expected a sequence of modifiers (`ctrl`, `alt`, `shift`, `fn`, `cmd`, `super`, or `win`) followed by a key, separated by `-`.";

pub const InvalidKeystrokeError = struct {
    keystroke: String,

    pub fn format(self: InvalidKeystrokeError, w: *Writer) Writer.Error!void {
        try w.print("Invalid keystroke \"{s}\". {s}", .{ self.keystroke, keystroke_parse_expected_message });
    }
};

fn same(a: String, b: String) bool {
    return std.mem.eql(u8, a, b);
}

/// Accept a keystroke, a binding, or a type with an asKeystroke method.
/// The result borrows all strings from the argument, even through pointers.
pub fn AsKeystroke(comptime T: type) type {
    return struct {
        pub fn get(value: T) Keystroke {
            if (comptime @typeInfo(T) == .pointer) {
                if (@typeInfo(T).pointer.size != .one) @compileError("expected a single keystroke or a reference to one");
                if (comptime @typeInfo(@typeInfo(T).pointer.child) == .pointer) return asKeystroke(value.*);
            }
            return value.asKeystroke();
        }
    };
}

pub fn asKeystroke(value: anytype) Keystroke {
    return AsKeystroke(@TypeOf(value)).get(value);
}

pub const Keystroke = struct {
    modifiers: Modifiers = .{},
    /// Physical key, or its ASCII equivalent on non-Latin layouts.
    key: String = "",
    /// Character actually typed, including composition and AltGr.
    key_char: ?String = null,

    pub fn clone(self: Keystroke, allocator: Allocator) !Keystroke {
        const key = try allocator.dupe(u8, self.key);
        errdefer allocator.free(key);
        return .{ .modifiers = self.modifiers, .key = key, .key_char = if (self.key_char) |s| try allocator.dupe(u8, s) else null };
    }

    pub fn deinit(self: *Keystroke, allocator: Allocator) void {
        allocator.free(self.key);
        if (self.key_char) |s| allocator.free(s);
        self.* = undefined;
    }

    pub fn eql(self: Keystroke, other: Keystroke) bool {
        if (!self.modifiers.eql(other.modifiers) or !same(self.key, other.key)) return false;
        if (self.key_char) |s| return same(s, other.key_char orelse return false);
        return other.key_char == null;
    }

    pub fn asKeystroke(self: Keystroke) Keystroke {
        return self;
    }

    /// A produced character consumes Shift, Alt and the Ctrl used by AltGr.
    /// Ordinary Control and platform shortcuts still require their modifiers.
    pub fn shouldMatch(self: Keystroke, target: KeybindingKeystroke) bool {
        const inner = target.inner;
        if (self.key_char) |s| {
            if (!same(s, self.key) and same(inner.key, s)) {
                const remaining: Modifiers = .{
                    .control = self.modifiers.control and !self.modifiers.alt,
                    .platform = self.modifiers.platform,
                };
                if (remaining.eql(inner.modifiers)) return true;
            }
        }
        return self.modifiers.eql(inner.modifiers) and same(self.key, inner.key);
    }

    /// Parse explicit modifiers. A trailing ->text simulates an IME result.
    pub fn parse(allocator: Allocator, source: String) !Keystroke {
        return parseInternal(allocator, source, null);
    }

    /// Resolve the secondary modifier against the host OS.
    pub fn parseWithOs(allocator: Allocator, source: String, os: OperatingSystem) !Keystroke {
        return parseInternal(allocator, source, os);
    }

    fn parseInternal(allocator: Allocator, source: String, os: ?OperatingSystem) !Keystroke {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidKeystroke;
        const equal = std.ascii.eqlIgnoreCase;
        var modifiers: Modifiers = .{};
        var key: ?String = null;
        var key_char: ?String = null;
        var lowercase = false;
        var components = std.mem.splitScalar(u8, source, '-');
        while (components.next()) |part| {
            if (equal(part, "ctrl")) {
                modifiers.control = true;
            } else if (equal(part, "alt")) {
                modifiers.alt = true;
            } else if (equal(part, "shift")) {
                modifiers.shift = true;
            } else if (equal(part, "fn")) {
                modifiers.function = true;
            } else if (equal(part, "secondary")) {
                modifiers = modifiers.bitOr(Modifiers.secondaryKey(os orelse return error.InvalidKeystroke));
            } else if (equal(part, "cmd") or equal(part, "super") or equal(part, "win")) {
                modifiers.platform = true;
            } else if (components.next()) |next| {
                if (part.len == 0 and next.len == 0 and source[source.len - 1] == '-') {
                    key = "-";
                    break;
                }
                if (next.len <= 1 or next[0] != '>') return error.InvalidKeystroke;
                key = part;
                key_char = next[1..];
            } else {
                if (part.len == 1 and std.ascii.isUpper(part[0])) modifiers.shift = true;
                lowercase = true;
                key = part;
            }
        }
        // A shortcut may designate a modifier itself as the key.
        if (key == null) {
            inline for (.{ "shift", "control", "alt", "platform", "function" }) |name| {
                if (key == null and @field(modifiers, name)) {
                    @field(modifiers, name) = false;
                    key = name;
                }
            }
        }
        const label = key orelse return error.InvalidKeystroke;
        const owned = if (lowercase) try std.ascii.allocLowerString(allocator, label) else try allocator.dupe(u8, label);
        errdefer allocator.free(owned);
        return .{ .key = owned, .key_char = if (key_char) |s| try allocator.dupe(u8, s) else null, .modifiers = modifiers };
    }

    pub fn unparse(self: Keystroke, allocator: Allocator, os: OperatingSystem) ![]u8 {
        return self.display(os).unparse(allocator);
    }

    pub fn display(self: Keystroke, os: OperatingSystem) KeystrokeDisplay {
        return .{ .modifiers = self.modifiers, .key = self.key, .os = os };
    }

    pub fn isImeInProgress(self: Keystroke) bool {
        return self.key_char == null and self.modifiers.isSubsetOf(Modifiers.shiftKey()) and isPrintableKey(self.key);
    }

    /// Make an independent copy and simulate the character that an IME would send.
    pub fn withSimulatedIme(self: Keystroke, allocator: Allocator) !Keystroke {
        var copy = try self.clone(allocator);
        errdefer copy.deinit(allocator);
        if (self.key_char != null or !self.modifiers.isSubsetOf(Modifiers.shiftKey()) or self.key.len == 0) return copy;
        if (!isPrintableKey(self.key) and !same(self.key, "tab") and !same(self.key, "enter")) return copy;
        const character = if (same(self.key, "space")) " " else if (same(self.key, "tab")) "\t" else if (same(self.key, "enter")) "\n" else self.key;
        copy.key_char = if (self.modifiers.shift) try unicode.allocUpperString(allocator, character) else try allocator.dupe(u8, character);
        return copy;
    }

    pub fn isModifierKey(self: Keystroke) bool {
        for ([_]String{ "shift", "control", "alt", "platform", "function" }) |name| {
            if (same(self.key, name)) return true;
        }
        return false;
    }
};

fn isPrintableKey(key: String) bool {
    if ((key.len == 2 or key.len == 3) and key[0] == 'f' and key[1] >= '1' and key[1] <= '9') {
        if (key.len == 2) return false;
        if (std.ascii.isDigit(key[2]) and (key[1] < '3' or (key[1] == '3' and key[2] <= '5'))) return false;
    }
    for ([_]String{ "tab", "enter", "backspace", "delete", "left", "right", "up", "down", "pageup", "pagedown", "insert", "home", "end", "back", "forward", "escape" }) |name| {
        if (same(key, name)) return false;
    }
    return true;
}

/// A binding may display a different key from the event it matches.
/// For example Windows displays Ctrl+Shift+2 for Ctrl+@ on a US layout.
pub const KeybindingKeystroke = struct {
    inner: Keystroke,
    display_modifiers: Modifiers,
    display_key: String,

    /// Make an owned binding with an explicit display label.
    pub fn init(allocator: Allocator, stroke: Keystroke, modifiers: Modifiers, key: String) !KeybindingKeystroke {
        const label = try allocator.dupe(u8, key);
        errdefer allocator.free(label);
        return .{ .inner = try stroke.clone(allocator), .display_key = label, .display_modifiers = modifiers };
    }

    pub fn fromKeystroke(allocator: Allocator, stroke: Keystroke) !KeybindingKeystroke {
        return init(allocator, stroke, stroke.modifiers, stroke.key);
    }

    pub fn newWithMapper(allocator: Allocator, stroke: Keystroke, use_equivalents: bool, mapper: PlatformKeyboardMapper) !KeybindingKeystroke {
        return mapper.mapKeyEquivalent(allocator, stroke, use_equivalents);
    }

    pub fn clone(self: KeybindingKeystroke, allocator: Allocator) !KeybindingKeystroke {
        return init(allocator, self.inner, self.display_modifiers, self.display_key);
    }

    pub fn deinit(self: *KeybindingKeystroke, allocator: Allocator) void {
        self.inner.deinit(allocator);
        allocator.free(self.display_key);
        self.* = undefined;
    }

    pub fn eql(self: KeybindingKeystroke, other: KeybindingKeystroke) bool {
        return self.inner.eql(other.inner) and self.display_modifiers.eql(other.display_modifiers) and same(self.display_key, other.display_key);
    }

    pub fn asKeystroke(self: KeybindingKeystroke) Keystroke {
        return self.inner;
    }

    pub fn setModifiers(self: *KeybindingKeystroke, modifiers: Modifiers) void {
        self.display_modifiers = modifiers;
        self.inner.modifiers = modifiers;
    }

    pub fn setKey(self: *KeybindingKeystroke, allocator: Allocator, key: String) !void {
        const label = try allocator.dupe(u8, key);
        errdefer allocator.free(label);
        const new = try allocator.dupe(u8, key);
        allocator.free(self.display_key);
        allocator.free(self.inner.key);
        self.display_key = label;
        self.inner.key = new;
    }

    pub fn removeKeyChar(self: *KeybindingKeystroke, allocator: Allocator) void {
        if (self.inner.key_char) |s| allocator.free(s);
        self.inner.key_char = null;
    }

    pub fn display(self: KeybindingKeystroke, os: OperatingSystem) KeystrokeDisplay {
        return .{ .modifiers = self.display_modifiers, .key = self.display_key, .os = os };
    }

    pub fn unparse(self: KeybindingKeystroke, allocator: Allocator, os: OperatingSystem) ![]u8 {
        return self.display(os).unparse(allocator);
    }
};

/// Formats shortcuts using the conventions of the host OS.
pub const KeystrokeDisplay = struct {
    modifiers: Modifiers,
    key: String,
    os: OperatingSystem,

    pub fn format(self: KeystrokeDisplay, w: *Writer) Writer.Error!void {
        const mac = self.os == .mac;
        if (self.modifiers.control) try w.writeAll(if (mac) "^" else "ctrl-");
        if (self.modifiers.alt) try w.writeAll(if (mac) "⌥" else "alt-");
        if (self.modifiers.platform) try w.writeAll(switch (self.os) {
            .mac => "⌘",
            .windows => "⊞",
            .linux, .freebsd, .illumos => "❖",
            .android, .ios, .unknown => "cmd-",
        });
        if (self.modifiers.shift) try w.writeAll(if (mac) "⇧" else "shift-");
        if (self.key.len == 1) return w.writeByte(std.ascii.toUpper(self.key[0]));
        if (mac) {
            const symbols = [_][2]String{
                .{ "backspace", "⌫" },
                .{ "up", "↑" },
                .{ "down", "↓" },
                .{ "left", "←" },
                .{ "right", "→" },
                .{ "tab", "⇥" },
                .{ "escape", "⎋" },
                .{ "shift", "⇧" },
                .{ "control", "⌃" },
                .{ "alt", "⌥" },
                .{ "platform", "⌘" },
            };
            for (symbols) |pair| if (same(self.key, pair[0])) return w.writeAll(pair[1]);
        }
        try w.writeAll(self.key);
    }

    /// Return an owned serialization, independent of the display glyphs.
    pub fn unparse(self: KeystrokeDisplay, allocator: Allocator) ![]u8 {
        const m = self.modifiers;
        const platform: String = switch (self.os) {
            .windows => "win-",
            .mac, .ios => "cmd-",
            else => "super-",
        };
        return std.mem.concat(allocator, u8, &.{
            if (m.function) "fn-" else "", if (m.control) "ctrl-" else "",
            if (m.alt) "alt-" else "",     if (m.platform) platform else "",
            if (m.shift) "shift-" else "", self.key,
        });
    }
};

pub const KeyEquivalents = std.AutoHashMapUnmanaged(u21, u21);

/// A mapper borrows backend data. The callback borrows the input stroke and
/// returns a binding owned by the caller. No callback gives identity mapping.
pub const PlatformKeyboardMapper = struct {
    context: ?*const anyopaque = null,
    map_fn: ?*const fn (?*const anyopaque, Allocator, Keystroke, bool) Allocator.Error!KeybindingKeystroke = null,
    equivalents: ?*const KeyEquivalents = null,

    pub fn getKeyEquivalents(self: PlatformKeyboardMapper) ?*const KeyEquivalents {
        return self.equivalents;
    }

    pub fn mapKeyEquivalent(self: PlatformKeyboardMapper, allocator: Allocator, stroke: Keystroke, use_equivalents: bool) !KeybindingKeystroke {
        if (self.map_fn) |map| return map(self.context, allocator, stroke, use_equivalents);
        return KeybindingKeystroke.fromKeystroke(allocator, stroke);
    }
};

pub const DummyKeyboardMapper = PlatformKeyboardMapper;

/// Layout snapshot. The platform retains referenced strings and mapper data
/// for as long as this layout is in use.
pub const PlatformKeyboardLayout = struct {
    id: String,
    name: String,
    mapper: PlatformKeyboardMapper = .{},
};

const testing = std.testing;
const alloc = testing.allocator;
test "dash keys, modifier keys, aliases and malformed strokes" {
    const cases = [_]struct { String, String, Modifiers }{
        .{ "-", "-", .{} },                        .{ "ctrl--", "-", .controlKey() }, .{ "ctrl-shift--", "-", .controlShift() },
        .{ "ctrl-shift", "shift", .controlKey() }, .{ "win", "platform", .{} },       .{ "fn", "function", .{} },
        .{ "alt", "alt", .{} },                    .{ "CTRL", "control", .{} },       .{ "ctrl-TAB", "tab", .controlKey() },
        .{ "SuPeR-X", "x", .commandShift() },      .{ "Fn-a", "a", .functionKey() },
    };
    for (cases) |case| {
        var stroke = try Keystroke.parse(alloc, case[0]);
        defer stroke.deinit(alloc);
        try testing.expectEqualStrings(case[1], stroke.key);
        try testing.expect(stroke.modifiers.eql(case[2]));
    }
    for ([_]String{ "a-", "ctrl-k-", "ctrl-k--", "enter-", "secondary-x", "meta-a", "a->", "\xff" }) |source| {
        try testing.expectError(error.InvalidKeystroke, Keystroke.parse(alloc, source));
    }
}

test "OS specific modifier resolution, serialization, display and mapping" {
    const cases = [_]struct { OperatingSystem, String, String }{
        .{ .mac, "fn-ctrl-alt-cmd-shift-a", "^⌥⌘⇧A" },
        .{ .windows, "fn-ctrl-alt-win-shift-a", "ctrl-alt-⊞shift-A" },
        .{ .linux, "fn-ctrl-alt-super-shift-a", "ctrl-alt-❖shift-A" },
        .{ .freebsd, "fn-ctrl-alt-super-shift-a", "ctrl-alt-❖shift-A" },
        .{ .illumos, "fn-ctrl-alt-super-shift-a", "ctrl-alt-❖shift-A" },
        .{ .android, "fn-ctrl-alt-super-shift-a", "ctrl-alt-cmd-shift-A" },
        .{ .unknown, "fn-ctrl-alt-super-shift-a", "ctrl-alt-cmd-shift-A" },
        .{ .ios, "fn-ctrl-alt-cmd-shift-a", "ctrl-alt-cmd-shift-A" },
    };
    for (cases) |case| {
        const os = case[0];
        var secondary = try Keystroke.parseWithOs(alloc, "secondary-a", os);
        defer secondary.deinit(alloc);
        try testing.expect(secondary.modifiers.secondary(os));
        try testing.expectEqual(os == .mac, secondary.modifiers.platform);
        var stroke = try Keystroke.parse(alloc, "shift-ctrl-fn-alt-cmd-a");
        defer stroke.deinit(alloc);
        try testing.expectEqual(5, stroke.modifiers.numberOfModifiers());
        const serialized = try stroke.unparse(alloc, os);
        defer alloc.free(serialized);
        try testing.expectEqualStrings(case[1], serialized);
        try testing.expectFmt(case[2], "{f}", .{stroke.display(os)});
    }
    var binding = try KeybindingKeystroke.init(alloc, .{ .key = "@", .modifiers = .controlKey(), .key_char = "@" }, .controlShift(), "2");
    defer binding.deinit(alloc);
    try testing.expectFmt("ctrl-shift-2", "{f}", .{binding.display(.windows)});
    try testing.expectEqualStrings("@", binding.inner.key);
    try binding.setKey(alloc, "escape");
    binding.setModifiers(.command());
    binding.removeKeyChar(alloc);
    try testing.expect(binding.inner.key_char == null);
    try testing.expectFmt("⌘⎋", "{f}", .{binding.display(.mac)});
}

test "IME simulation respects special keys, existing composition and Unicode case" {
    const cases = [_]struct { String, ?String }{
        .{ "space", " " },   .{ "tab", "\t" },    .{ "enter", "\n" }, .{ "shift-tab", "\t" }, .{ "ctrl-tab", null }, .{ "X", "X" },    .{ "x", "x" },
        .{ "shift-ß", "SS" },
        .{ "alt-s->ß", "ß" },
        .{ "ctrl-a", null }, .{ "alt-q", null },  .{ "fn-1", null },  .{ "cmd-x", null },     .{ "f1", null },       .{ "f35", null }, .{ "f36", "f36" },
        .{ "escape", null }, .{ "pageup", null }, .{ "", null },
    };
    for (cases) |case| {
        var stroke = try Keystroke.parse(alloc, case[0]);
        defer stroke.deinit(alloc);
        if (same(stroke.key, "tab") or same(stroke.key, "enter")) try testing.expect(!stroke.isImeInProgress());
        var copy = try stroke.withSimulatedIme(alloc);
        defer copy.deinit(alloc);
        if (case[1]) |expected| {
            try testing.expectEqualStrings(expected, copy.key_char.?);
        } else try testing.expect(copy.key_char == null);
    }
}

test "all modifier combinations, secondary, caps lock and JSON defaults" {
    for (0..32) |v| {
        const bits: u5 = @intCast(v);
        const m: Modifiers = @bitCast(bits);
        try testing.expectEqual(v != 0, m.modified());
        try testing.expectEqual(@popCount(bits), m.numberOfModifiers());
        try testing.expect(m.bitXor(m).eql(.none()));
        try testing.expect(m.bitOr(.command()).secondary(.mac));
        try testing.expect(m.bitOr(.controlKey()).secondary(.linux));
        for (0..32) |other| {
            const n: Modifiers = @bitCast(@as(u5, @intCast(other)));
            try testing.expectEqual((v & other) == v, m.isSubsetOf(n));
            try testing.expectEqual(v | other, m.bitOr(n).bits());
            try testing.expectEqual(v ^ other, m.bitXor(n).bits());
        }
    }
    const parsed = try std.json.parseFromSlice(Modifiers, alloc, "{\"alt\":true}", .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.eql(.altKey()));
    const caps = try std.json.parseFromSlice(Capslock, alloc, "{}", .{});
    defer caps.deinit();
    try testing.expect(!caps.value.on);
    const stroke = try std.json.parseFromSlice(Keystroke, alloc, "{\"key\":\"s\",\"modifiers\":{\"alt\":true},\"key_char\":\"ß\"}", .{});
    defer stroke.deinit();
    try testing.expect(stroke.value.eql(.{ .key = "s", .modifiers = .altKey(), .key_char = "ß" }));
    try testing.expectFmt("Invalid keystroke \"x-\". " ++ keystroke_parse_expected_message, "{f}", .{InvalidKeystrokeError{ .keystroke = "x-" }});
}

// Generated independently by running the same matrix through GPUI's Rust
// platform/keystroke.rs at 8033604e6b36. Use UTF-8 with 0xff between strings
// and a single 0xfe for a rejected keystroke.
test "2480 parsing, display and simulated IME cases agree with GPUI" {
    const systems = [_]OperatingSystem{ .mac, .windows, .linux, .freebsd, .illumos, .ios, .android, .unknown };
    const prefixes = [_]String{ "", "CTRL-", "cmd-alt-", "sHIft-", "fn-win-", "ctrl-alt-", "secondary-", "alt-super-shift-", "meta-", "ctrl-ctrl-" };
    const labels = [_]String{ "a", "A", "a-", "-", "--", "x->ß", "A->A", "s->", "space", "Ë", "ß", "ω", "や", "tab", "Escape", "left", "PageUp", "f1", "f09", "f35", "f36", "fn", "cmd", "ctrl", "alt", "shift", "shift-alt", "ctrl-cmd-shift", "x-y", "2->@", "" };
    var hash = std.hash.Fnv1a_64.init();
    var scratch: [1024]u8 = undefined;
    for (systems) |os| for (prefixes) |prefix| for (labels) |label| {
        var storage = std.heap.FixedBufferAllocator.init(&scratch);
        const a = storage.allocator();
        const source = try std.mem.concat(a, u8, &.{ prefix, label });
        const k = Keystroke.parseWithOs(a, source, os) catch |err| switch (err) {
            error.InvalidKeystroke => {
                hash.update(&.{0xfe});
                continue;
            },
            else => return err,
        };
        hash.update(try k.unparse(a, os));
        hash.update(&.{0xff});
        hash.update(try std.fmt.allocPrint(a, "{f}", .{k.display(os)}));
        hash.update(&.{ 0xff, @intFromBool(k.isImeInProgress()), @intFromBool(k.isModifierKey()) });
        hash.update((try k.withSimulatedIme(a)).key_char orelse "");
        hash.update(&.{0xff});
    };
    try testing.expectEqual(@as(u64, 0x9302efef94530e1e), hash.final());
}

test "AsKeystroke borrows the physical keystroke through nested references" {
    const event = Keystroke{ .key = "2", .modifiers = .{ .shift = true }, .key_char = "@" };
    const binding = KeybindingKeystroke{ .inner = event, .display_key = "@", .display_modifiers = .{} };
    const ptr = &binding;
    const Wrapper = struct {
        original: Keystroke,
        pub fn asKeystroke(self: *const @This()) Keystroke {
            return self.original;
        }
    };
    const wrapped = Wrapper{ .original = event };
    inline for (.{ event, binding, ptr, &ptr, &wrapped }) |value| {
        const stroke = asKeystroke(value);
        try std.testing.expect(event.eql(stroke));
        try std.testing.expect(event.key.ptr == stroke.key.ptr);
    }
}
