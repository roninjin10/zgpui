//! Zig rewrite under Apache-2.0 of graphical session values in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! detect accepts the application's std.process.Environ.Map. applyTo takes
//! a child process environment map and never mutates the process environment.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const OperatingSystem = @import("../keystroke.zig").OperatingSystem;
const SharedString = @import("../shared_string.zig").SharedString;
const Flags = @import("flags.zig").Flags;
const testing = std.testing;

/// Portable representation of the modes advertised by Unix backends.
pub const WindowingModes = packed struct(u8) {
    wayland: bool = false,
    x11: bool = false,
    headless: bool = false,
    _reserved: u5 = 0,

    const Ops = Flags(WindowingModes, u8, 7);
    pub const empty = Ops.empty;
    pub const all = Ops.all;
    pub const bits = Ops.bits;
    pub const fromBits = Ops.fromBits;
    pub const fromBitsTruncate = Ops.fromBitsTruncate;
    pub const fromBitsRetain = Ops.fromBitsRetain;
    pub const fromName = Ops.fromName;
    pub const iter = Ops.iter;
    pub const iterNames = Ops.iterNames;
    pub const Iterator = Ops.Iterator;
    pub const NameIterator = Ops.NameIterator;
    pub const isEmpty = Ops.isEmpty;
    pub const isAll = Ops.isAll;
    pub const containsUnknownBits = Ops.containsUnknownBits;
    pub const contains = Ops.contains;
    pub const intersects = Ops.intersects;
    pub const bitOr = Ops.bitOr;
    pub const bitAnd = Ops.bitAnd;
    pub const bitXor = Ops.bitXor;
    pub const difference = Ops.difference;
    pub const complement = Ops.complement;
    pub const insert = Ops.insert;
    pub const remove = Ops.remove;
    pub const toggle = Ops.toggle;
    pub const set = Ops.set;
    pub const eql = Ops.eql;
};

pub const native_os: OperatingSystem = switch (builtin.os.tag) {
    .macos => .mac,
    .ios => .ios,
    .windows => .windows,
    .linux => if (builtin.abi.isAndroid()) .android else .linux,
    .freebsd => .freebsd,
    .illumos => .illumos,
    else => .unknown,
};

/// The native build's session. Cross-target tools can select a different
/// representation explicitly without changing the process environment.
pub const GraphicalEnvironment = GraphicalEnvironmentFor(native_os);
pub const WindowingRequest = WindowingRequestFor(native_os);

pub fn GraphicalEnvironmentFor(comptime os: OperatingSystem) type {
    return switch (os) {
        .linux, .freebsd, .illumos => UnixEnvironment,
        .windows => WindowsEnvironment,
        else => EmptyEnvironment,
    };
}

pub fn WindowingRequestFor(comptime os: OperatingSystem) type {
    return union(enum) {
        const Self = @This();
        headless,
        windowed: GraphicalEnvironmentFor(os),

        pub fn clone(self: *const Self, allocator: Allocator) Allocator.Error!Self {
            return switch (self.*) {
                .headless => .headless,
                .windowed => |*env| .{ .windowed = try env.clone(allocator) },
            };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            if (self.* == .windowed) self.windowed.deinit(allocator);
            self.* = .headless;
        }
    };
}

/// Raw Unix environment values can be non-UTF-8. Struct literals borrow
/// slices. detect and clone copy all slices and require deinit. An assigned
/// activation_token is moved into the resulting owner.
const UnixEnvironment = struct {
    wayland_display: ?[]const u8 = null,
    x11_display: ?[]const u8 = null,
    xdg_runtime_dir: ?[]const u8 = null,
    current_desktop: ?[]const u8 = null,
    activation_token: ?SharedString = null,

    const display_fields = .{ "wayland_display", "x11_display", "xdg_runtime_dir" };
    const display_keys = .{ "WAYLAND_DISPLAY", "DISPLAY", "XDG_RUNTIME_DIR" };

    /// Read exactly four names. The platform separately consumes its
    /// activation token at startup, so detection never forwards that token.
    pub fn detect(allocator: Allocator, environ: *const Map) Allocator.Error!UnixEnvironment {
        var value: UnixEnvironment = .{ .current_desktop = environ.get("XDG_CURRENT_DESKTOP") };
        inline for (display_fields, display_keys) |field, key| @field(value, field) = environ.get(key);
        return value.clone(allocator);
    }

    pub fn clone(self: *const UnixEnvironment, allocator: Allocator) Allocator.Error!UnixEnvironment {
        var result: UnixEnvironment = .{};
        errdefer result.deinit(allocator);
        inline for (display_fields ++ .{"current_desktop"}) |field| {
            if (@field(self, field)) |s| @field(result, field) = try allocator.dupe(u8, s);
        }
        if (self.activation_token) |token| result.activation_token = token.clone();
        return result;
    }

    pub fn deinit(self: *UnixEnvironment, allocator: Allocator) void {
        inline for (display_fields ++ .{"current_desktop"}) |field| {
            if (@field(self, field)) |s| allocator.free(s);
        }
        if (self.activation_token) |*token| token.deinit();
        self.* = .{};
    }

    /// Returns the complete colon-separated list as a borrowed UTF-8 view.
    pub fn desktopEnvironment(self: *const UnixEnvironment) ?[]const u8 {
        const desktop = self.current_desktop orelse return null;
        if (desktop.len == 0 or !std.unicode.utf8ValidateSlice(desktop)) return null;
        return desktop;
    }

    /// Set or remove only variables used to locate the display server.
    /// Build the replacement first so a failed allocation cannot mix two
    /// graphical sessions. Both desktop and activation token are untouched.
    pub fn applyTo(self: *const UnixEnvironment, command: *Map) Allocator.Error!void {
        var result = try command.clone(command.allocator);
        errdefer result.deinit();
        inline for (display_fields, display_keys) |field, key| {
            if (@field(self, field)) |value| {
                try result.put(key, value);
            } else {
                _ = result.swapRemove(key);
            }
        }
        command.deinit();
        command.* = result;
    }
};

const WindowsEnvironment = struct {
    /// Null selects this process's own session.
    session_id: ?u32 = null,

    const Native = struct {
        extern "kernel32" fn ProcessIdToSessionId(process: u32, session: *u32) callconv(.winapi) i32;

        fn currentSession() ?u32 {
            var session: u32 = undefined;
            if (ProcessIdToSessionId(std.os.windows.GetCurrentProcessId(), &session) == 0) return null;
            return session;
        }
    };

    pub fn detect(_: Allocator, _: *const Map) Allocator.Error!WindowsEnvironment {
        if (builtin.os.tag != .windows) return .{};
        return detectWith(Native.currentSession);
    }

    /// A remote or simulated host can provide its own fallible lookup.
    pub fn detectWith(currentSession: anytype) WindowsEnvironment {
        return .{ .session_id = currentSession() };
    }

    pub fn clone(self: WindowsEnvironment, _: Allocator) Allocator.Error!WindowsEnvironment {
        return self;
    }

    pub fn deinit(self: *WindowsEnvironment, _: Allocator) void {
        self.* = .{};
    }

    pub fn desktopEnvironment(_: WindowsEnvironment) ?[]const u8 {
        return null;
    }

    /// Child processes inherit their Windows session.
    pub fn applyTo(_: WindowsEnvironment, _: *Map) Allocator.Error!void {}
};

/// Other targets have no graphical session fields or environment overrides.
const EmptyEnvironment = struct {
    pub fn detect(_: Allocator, _: *const Map) Allocator.Error!EmptyEnvironment {
        return .{};
    }

    pub fn clone(_: EmptyEnvironment, _: Allocator) Allocator.Error!EmptyEnvironment {
        return .{};
    }

    pub fn deinit(_: *EmptyEnvironment, _: Allocator) void {}

    pub fn desktopEnvironment(_: EmptyEnvironment) ?[]const u8 {
        return null;
    }

    pub fn applyTo(_: EmptyEnvironment, _: *Map) Allocator.Error!void {}
};

test "desktop discovery validates only the desktop name and never consumes activation" {
    const a = testing.allocator;
    var map: Map = .init(a);
    defer map.deinit();
    try map.put("WAYLAND_DISPLAY", "\xffsocket");
    try map.put("DISPLAY", "");
    try map.put("XDG_CURRENT_DESKTOP", "ubuntu:GNOME");
    try map.put("XDG_ACTIVATION_TOKEN", "parent");
    var session = try GraphicalEnvironmentFor(.freebsd).detect(a, &map);
    defer session.deinit(a);
    try testing.expect(session.activation_token == null);
    try testing.expectEqualStrings("", session.x11_display.?);
    try map.put("XDG_CURRENT_DESKTOP", "child:desktop");
    try map.put("XDG_RUNTIME_DIR", "/stale");
    try map.put("WAYLAND_DISPLAY", "stale");
    session.activation_token = try .init(a, "custom activation token for a new window");
    try session.applyTo(&map);
    try testing.expectEqualStrings("\xffsocket", map.get("WAYLAND_DISPLAY").?);
    try testing.expectEqualStrings("", map.get("DISPLAY").?);
    try testing.expect(!map.contains("XDG_RUNTIME_DIR"));
    try testing.expectEqualStrings("child:desktop", map.get("XDG_CURRENT_DESKTOP").?);
    try testing.expectEqualStrings("parent", map.get("XDG_ACTIVATION_TOKEN").?);
    try testing.expectEqualStrings("ubuntu:GNOME", session.desktopEnvironment().?);
    for ([_][]const u8{ "", "\xff" }) |invalid| {
        const env = UnixEnvironment{ .current_desktop = invalid };
        try testing.expect(env.desktopEnvironment() == null);
    }
}

fn exerciseEnvironment(a: Allocator) !void {
    var map: Map = .init(a);
    defer map.deinit();
    try map.put("DISPLAY", "old");
    try map.put("XDG_CURRENT_DESKTOP", "untouched");
    const Request = WindowingRequestFor(.illumos);
    const request: Request = .{ .windowed = .{
        .wayland_display = "wayland-1",
        .x11_display = ":1.0",
        .current_desktop = "GNOME",
        .xdg_runtime_dir = "/new",
    } };
    var owned = try request.clone(a);
    defer owned.deinit(a);
    owned.windowed.applyTo(&map) catch |err| {
        try testing.expectEqualStrings("old", map.get("DISPLAY").?);
        try testing.expectEqual(2, map.count());
        return err;
    };
    try testing.expectEqualStrings("/new", map.get("XDG_RUNTIME_DIR").?);
    try testing.expectEqualStrings(":1.0", map.get("DISPLAY").?);
    try UnixEnvironment.applyTo(&.{}, &map);
    try testing.expectEqual(1, map.count());
}

test "graphical session changes are atomic through all allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseEnvironment, .{});
}

test "windowing masks and non-Unix session behavior" {
    const modes = WindowingModes{ .wayland = true, .headless = true };
    try testing.expectEqual(5, modes.bits());
    try testing.expect(modes.bitOr(.{ .x11 = true }).contains(.{ .headless = true, .x11 = true }));
    try testing.expect(WindowingModes.fromBits(8) == null);
    const Session = struct {
        fn available() ?u32 {
            return 42;
        }
        fn unavailable() ?u32 {
            return null;
        }
    };
    try testing.expectEqual(42, WindowsEnvironment.detectWith(Session.available).session_id.?);
    try testing.expect(WindowsEnvironment.detectWith(Session.unavailable).session_id == null);
    const a = testing.allocator;
    var map = Map.init(a);
    defer map.deinit();
    try map.put("DISPLAY", "unchanged");
    inline for (.{ OperatingSystem.mac, OperatingSystem.windows, OperatingSystem.ios, OperatingSystem.android }) |os| {
        var request = WindowingRequestFor(os){ .windowed = try .detect(a, &map) };
        defer request.deinit(a);
        var copy = try request.clone(a);
        defer copy.deinit(a);
        try copy.windowed.applyTo(&map);
        try testing.expect(copy.windowed.desktopEnvironment() == null);
        try testing.expectEqualStrings("unchanged", map.get("DISPLAY").?);
    }
    var headless: WindowingRequest = .headless;
    headless.deinit(a);
}
