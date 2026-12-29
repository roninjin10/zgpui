//! Zig rewrite under Apache-2.0 of the clipboard portions of
//! crates/gpui/src/platform.rs and the ExternalPaths payload from
//! crates/gpui/src/interactive.rs in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Constructors borrow their inputs. Every owner calls deinit(), and clone()
//! gives an independent owner. Retained storage must outlive its last user.
//! HTML is an optional companion to a string, independent of plain text and
//! GPUI metadata. It is never implicitly pasted into a plain-text field.

const std = @import("std");
const builtin = @import("builtin");
const arc = @import("arc_cow.zig");
const SharedString = @import("shared_string.zig").SharedString;
const images = @import("image_format.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const Image = images.Image;
pub const ImageFormat = images.ImageFormat;
pub const ClipboardImagePreferences = images.ClipboardImagePreferences;

/// System clipboards available on this target. Explicit copy and paste use
/// standard, middle-click uses primary, and the macOS find panel uses find.
pub const ClipboardKind = kindFor(builtin.os.tag, builtin.abi);

fn kindFor(comptime os: std.Target.Os.Tag, comptime abi: std.Target.Abi) type {
    if (os == .macos) return enum { standard, find };
    if ((os == .linux and !abi.isAndroid()) or os == .freebsd or os == .illumos)
        return enum { standard, primary };
    return enum { standard };
}

/// A failed asynchronous read, including the platform's reason for denial.
pub const ClipboardReadError = union(enum) {
    unavailable,
    denied: SharedString,
    unsupported_content,

    pub fn initDenied(allocator: Allocator, message: []const u8) SharedString.Error!ClipboardReadError {
        return .{ .denied = try SharedString.init(allocator, message) };
    }

    pub fn clone(self: *const ClipboardReadError) ClipboardReadError {
        return switch (self.*) {
            .denied => |*message| .{ .denied = message.clone() },
            else => self.*,
        };
    }

    pub fn deinit(self: *ClipboardReadError) void {
        if (self.* == .denied) self.denied.deinit();
        self.* = .unavailable;
    }

    pub fn eql(self: *const ClipboardReadError, other: ClipboardReadError) bool {
        return switch (self.*) {
            .denied => |*message| other == .denied and message.eql(other.denied),
            .unavailable => other == .unavailable,
            .unsupported_content => other == .unsupported_content,
        };
    }

    pub fn format(self: *const ClipboardReadError, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.*) {
            .unavailable => try writer.writeAll("the clipboard is unavailable"),
            .denied => |*message| try writer.print("clipboard access was denied: {s}", .{message.asStr()}),
            .unsupported_content => try writer.writeAll("the clipboard contents are unsupported"),
        }
    }
};

/// A successful read may find an empty clipboard. The task owns this result.
pub const ClipboardReadResult = union(enum) {
    success: ?ClipboardItem,
    failure: ClipboardReadError,

    pub fn clone(self: *const ClipboardReadResult) ClipboardReadResult {
        return switch (self.*) {
            .success => |item| .{ .success = arc.cloneValue(item) },
            .failure => |*err| .{ .failure = err.clone() },
        };
    }

    pub fn deinit(self: *ClipboardReadResult) void {
        switch (self.*) {
            .success => |*item| if (item.*) |*value| value.deinit(),
            .failure => |*err| err.deinit(),
        }
        self.* = .{ .success = null };
    }
};

/// Read the selected clipboard and transfer the platform's returned owner
/// to the caller. A synchronous read can return null on async-only platforms.
pub fn readClipboard(platform: anytype, kind: ClipboardKind) ?ClipboardItem {
    return platform.readClipboard(kind);
}

/// Move the complete item to the platform, leaving the source empty.
pub fn writeClipboard(platform: anytype, kind: ClipboardKind, item: *ClipboardItem) void {
    const owned = item.*;
    item.* = .{};
    platform.writeClipboard(kind, owned);
}

/// Prefer a platform's asynchronous read. Otherwise move the synchronous
/// read's optional owned item into Task.ready(ClipboardReadResult).
pub fn readClipboardAsync(comptime Task: type, platform: anytype, kind: ClipboardKind) Task {
    if (comptime std.meta.hasMethod(@TypeOf(platform), "readClipboardAsync"))
        return platform.readClipboardAsync(kind);
    return Task.ready(.{ .success = readClipboard(platform, kind) });
}

/// The platform may retain a clone. Platforms without a preference hook
/// accept the default ordering without any work.
pub fn setClipboardImagePreferences(platform: anytype, preferences: ClipboardImagePreferences) void {
    if (comptime std.meta.hasMethod(@TypeOf(platform), "setClipboardImagePreferences"))
        platform.setClipboardImagePreferences(preferences);
}

/// Deliver a borrowed item to the input handler at the current selection.
/// An override sees every representation and may clone the item for later.
pub fn paste(allocator: Allocator, handler: anytype, item: *const ClipboardItem, window: anytype, cx: anytype) !void {
    if (comptime std.meta.hasMethod(@TypeOf(handler), "paste"))
        return handler.paste(item, window, cx);
    return pasteText(allocator, handler, item, window, cx);
}

/// GPUI's default paste behavior, also available to overriding handlers.
pub fn pasteText(allocator: Allocator, handler: anytype, item: *const ClipboardItem, window: anytype, cx: anytype) !void {
    const plain = try item.text(allocator) orelse return;
    defer allocator.free(plain);
    return handler.replaceTextInRange(null, plain, window, cx);
}

/// Platform input adapters move an event into a synchronous window update.
/// A closed window discards the paste. Preserve allocation and handler errors
/// separately from a failed context update. The callback borrows the event.
pub fn pasteWithContext(allocator: Allocator, handler: anytype, item: *ClipboardItem, context: anytype) !void {
    const Update = struct {
        allocator: Allocator,
        handler: @TypeOf(handler),
        item: ClipboardItem,
        failure: ?anyerror = null,

        pub fn call(self: *@This(), window: anytype, cx: anytype) void {
            paste(self.allocator, self.handler, &self.item, window, cx) catch |err| {
                self.failure = err;
            };
        }
    };
    var update: Update = .{ .allocator = allocator, .handler = handler, .item = item.* };
    item.* = .{};
    defer update.item.deinit();
    context.update(&update) catch {};
    if (update.failure) |err| return err;
}

/// Owned raw path bytes in source order. File names can contain invalid UTF-8
/// on Unix. Only the plain-text fallback performs lossy display conversion.
pub const ExternalPaths = struct {
    const Storage = struct {
        allocator: Allocator,
        contents: []const u8,
        views: []const []const u8,

        pub fn deinit(self: *Storage) void {
            self.allocator.free(self.views);
            self.allocator.free(self.contents);
        }
    };

    storage: ?arc.Arc(Storage) = null,

    /// Copy all names, including empty names, without consulting the filesystem.
    pub fn init(allocator: Allocator, names: []const []const u8) Allocator.Error!ExternalPaths {
        if (names.len == 0) return .{};
        var total: usize = 0;
        for (names) |name| total = std.math.add(usize, total, name.len) catch return error.OutOfMemory;
        const contents = try allocator.alloc(u8, total);
        errdefer allocator.free(contents);
        const views = try allocator.alloc([]const u8, names.len);
        errdefer allocator.free(views);
        var offset: usize = 0;
        for (names, views) |name, *view| {
            const dest = contents[offset..][0..name.len];
            @memcpy(dest, name);
            view.* = dest;
            offset += name.len;
        }
        return .{ .storage = try arc.Arc(Storage).init(allocator, .{
            .allocator = allocator,
            .contents = contents,
            .views = views,
        }) };
    }

    pub fn paths(self: *const ExternalPaths) []const []const u8 {
        return if (self.storage) |owner| owner.asRef().views else &.{};
    }

    /// Borrow a file-drop payload without extending the lifetime of the item.
    pub fn asExternalPaths(self: *const ExternalPaths) @import("interactive.zig").ExternalPaths {
        return .init(self.paths());
    }

    // Zig Windows paths are WTF-8. A lone UTF-16 surrogate displays as one
    // replacement character, while Unix displays each invalid UTF-8 subpart.
    fn writeDisplay(out: *std.Io.Writer.Allocating, path: []const u8, comptime windows: bool) Allocator.Error!void {
        if (windows) {
            const dest = out.writer.writableSliceGreedy(path.len) catch return error.OutOfMemory;
            if (std.unicode.wtf8ToUtf8Lossy(dest, path)) {
                out.writer.advance(path.len);
                return;
            } else |_| {}
        }
        out.writer.print("{f}", .{std.unicode.fmtUtf8(path)}) catch return error.OutOfMemory;
    }

    pub fn clone(self: *const ExternalPaths) ExternalPaths {
        return .{ .storage = if (self.storage) |owner| owner.clone() else null };
    }

    pub fn deinit(self: *ExternalPaths) void {
        if (self.storage) |*owner| owner.deinit();
        self.* = .{};
    }

    pub fn eql(self: *const ExternalPaths, other: ExternalPaths) bool {
        const a = self.paths();
        const b = other.paths();
        if (a.len != b.len) return false;
        if (a.ptr == b.ptr) return true;
        for (a, b) |left, right| if (!pathEql(left, right)) return false;
        return true;
    }

    // PathBuf compares components. Repeated separators and interior "." are
    // insignificant, while a leading relative "." and ".." are significant.
    fn pathEql(a: []const u8, b: []const u8) bool {
        if (std.mem.eql(u8, a, b)) return true;
        var left = std.fs.path.componentIterator(a);
        var right = std.fs.path.componentIterator(b);
        if (!arc.valueEql(left.root(), right.root())) return false;
        var first_relative = left.root() == null;
        while (true) {
            const l = nextComponent(&left, first_relative);
            const r = nextComponent(&right, first_relative);
            if (l == null or r == null) return l == null and r == null;
            if (!std.mem.eql(u8, l.?, r.?)) return false;
            first_relative = false;
        }
    }

    fn nextComponent(it: *std.fs.path.NativeComponentIterator, first_relative: bool) ?[]const u8 {
        while (it.next()) |component| {
            if (first_relative or !std.mem.eql(u8, component.name, ".")) return component.name;
        }
        return null;
    }
};

/// Plain UTF-8 text with optional metadata and a separate rich representation.
pub const ClipboardString = struct {
    content: SharedString = .{},
    metadata: ?SharedString = null,
    html: ?SharedString = null,

    pub fn init(allocator: Allocator, plain: []const u8) SharedString.Error!ClipboardString {
        return .{ .content = try SharedString.init(allocator, plain) };
    }

    pub const fromString = init;

    /// Preserve raw metadata and markup verbatim, including empty strings.
    pub fn initWithOptions(allocator: Allocator, plain: []const u8, options: struct {
        metadata: ?[]const u8 = null,
        html: ?[]const u8 = null,
    }) SharedString.Error!ClipboardString {
        var result = try init(allocator, plain);
        errdefer result.deinit();
        if (options.metadata) |raw| result.metadata = try SharedString.init(allocator, raw);
        if (options.html) |markup| result.html = try SharedString.init(allocator, markup);
        return result;
    }

    pub fn clone(self: *const ClipboardString) ClipboardString {
        return .{
            .content = self.content.clone(),
            .metadata = arc.cloneValue(self.metadata),
            .html = arc.cloneValue(self.html),
        };
    }

    pub fn deinit(self: *ClipboardString) void {
        self.content.deinit();
        arc.deinitValue(&self.metadata);
        arc.deinitValue(&self.html);
        self.* = .{};
    }

    pub fn eql(self: *const ClipboardString, other: ClipboardString) bool {
        return self.content.eql(other.content) and arc.valueEql(self.metadata, other.metadata) and
            arc.valueEql(self.html, other.html);
    }

    pub fn text(self: *const ClipboardString) []const u8 {
        return self.content.asStr();
    }

    /// Move out the text and release both optional representations.
    pub fn intoText(self: *ClipboardString) SharedString {
        const owned = self.content;
        self.content = .{};
        self.deinit();
        return owned;
    }

    /// Return a new handle with replaced metadata. The original stays valid
    /// even if serialization or allocation fails.
    pub fn withJsonMetadata(self: *const ClipboardString, allocator: Allocator, value: anytype) SharedString.Error!ClipboardString {
        const encoded = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(encoded);
        const metadata = try SharedString.init(allocator, encoded);
        return .{ .content = self.content.clone(), .metadata = metadata, .html = arc.cloneValue(self.html) };
    }

    /// Missing, malformed and incompatible JSON yield null. The parsed value
    /// owns all its strings independently of this handle. Call parsed.deinit().
    pub fn metadataJson(self: *const ClipboardString, comptime T: type, allocator: Allocator) Allocator.Error!?std.json.Parsed(T) {
        const raw = if (self.metadata) |*metadata| metadata.asStr() else return null;
        return std.json.parseFromSlice(T, allocator, raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    /// GPUI's native clipboard metadata check uses SeaHash 4.1 of Rust's
    /// str hash input, including the final 0xff separator. Consume that byte
    /// in the last little-endian word without allocating a concatenation.
    pub fn textHash(plain: []const u8) u64 {
        var lanes = [_]u64{ 0x16f11fe89b0d677c, 0xb480a793d8e6c86c, 0x6fe2e5aaf078ebc9, 0x14f994a4c5259381 };
        var lane: u2 = 0;
        var rest = plain;
        while (rest.len >= 8) : (rest = rest[8..]) {
            lanes[lane] = diffuse(lanes[lane] ^ std.mem.readInt(u64, rest[0..8], .little));
            lane +%= 1;
        }
        var tail: [8]u8 = @splat(0);
        @memcpy(tail[0..rest.len], rest);
        tail[rest.len] = 0xff;
        lanes[lane] = diffuse(lanes[lane] ^ std.mem.readInt(u64, &tail, .little));
        return diffuse(lanes[0] ^ lanes[1] ^ lanes[2] ^ lanes[3] ^ (@as(u64, plain.len) +% 1));
    }

    fn diffuse(word: u64) u64 {
        const multiplier = 0x6eed0e9da4d94a4f;
        const x = word *% multiplier;
        return (x ^ ((x >> 32) >> @intCast(x >> 60))) *% multiplier;
    }
};

/// One owned representation. Use from() to retain an existing value, or
/// initialize a union field directly to move an owned handle into the entry.
pub const ClipboardEntry = union(enum) {
    string: ClipboardString,
    image: Image,
    external_paths: ExternalPaths,

    /// Convert a UTF-8 string, SharedString, ClipboardString, Image or file list.
    pub fn from(allocator: Allocator, value: anytype) SharedString.Error!ClipboardEntry {
        const T = @TypeOf(value);
        if (T == ClipboardEntry) return value.clone();
        if (T == ClipboardString) return .{ .string = value.clone() };
        if (T == Image) return .{ .image = value.clone() };
        if (T == @import("interactive.zig").ExternalPaths) return .{ .external_paths = try .init(allocator, value.paths()) };
        if (T == ExternalPaths) return .{ .external_paths = value.clone() };
        if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one and @typeInfo(std.meta.Child(T)) != .array)
            return from(allocator, value.*);
        return .{ .string = .{ .content = try SharedString.from(allocator, value) } };
    }

    pub fn clone(self: *const ClipboardEntry) ClipboardEntry {
        return switch (self.*) {
            inline else => |*value, tag| @unionInit(ClipboardEntry, @tagName(tag), value.clone()),
        };
    }

    pub fn deinit(self: *ClipboardEntry) void {
        switch (self.*) {
            inline else => |*value| value.deinit(),
        }
        self.* = .{ .string = .{} };
    }

    pub fn eql(self: *const ClipboardEntry, other: ClipboardEntry) bool {
        if (std.meta.activeTag(self.*) != std.meta.activeTag(other)) return false;
        return switch (self.*) {
            inline else => |*value, tag| value.eql(@field(other, @tagName(tag))),
        };
    }
};

/// An ordered, immutable collection. Cloning an item shares the entry array.
pub const ClipboardItem = struct {
    const Entries = arc.Arc([]const ClipboardEntry);
    storage: ?Entries = null,

    /// Retain the supplied entries. An empty item is also spelled .{}.
    pub fn init(allocator: Allocator, values: []const ClipboardEntry) Allocator.Error!ClipboardItem {
        if (values.len == 0) return .{};
        return .{ .storage = try Entries.init(allocator, values) };
    }

    /// Convert a single entry or any supported ClipboardEntry input.
    pub fn from(allocator: Allocator, value: anytype) SharedString.Error!ClipboardItem {
        var entry = try ClipboardEntry.from(allocator, value);
        defer entry.deinit();
        return init(allocator, &.{entry});
    }

    pub fn newString(allocator: Allocator, plain: []const u8) SharedString.Error!ClipboardItem {
        return from(allocator, plain);
    }

    pub fn newStringWithMetadata(allocator: Allocator, plain: []const u8, raw: []const u8) SharedString.Error!ClipboardItem {
        var string = try ClipboardString.initWithOptions(allocator, plain, .{ .metadata = raw });
        defer string.deinit();
        return init(allocator, &.{.{ .string = string }});
    }

    pub fn newStringWithJsonMetadata(allocator: Allocator, plain: []const u8, value: anytype) SharedString.Error!ClipboardItem {
        var base = try ClipboardString.init(allocator, plain);
        defer base.deinit();
        var string = try base.withJsonMetadata(allocator, value);
        defer string.deinit();
        return init(allocator, &.{.{ .string = string }});
    }

    /// Include distinct plain text and HTML without overwriting metadata.
    pub fn newStringWithHtml(allocator: Allocator, plain: []const u8, markup: []const u8) SharedString.Error!ClipboardItem {
        var string = try ClipboardString.initWithOptions(allocator, plain, .{ .html = markup });
        defer string.deinit();
        return init(allocator, &.{.{ .string = string }});
    }

    /// HTML-only content has no synthesized plain-text representation.
    pub fn newHtml(allocator: Allocator, markup: []const u8) SharedString.Error!ClipboardItem {
        return newStringWithHtml(allocator, "", markup);
    }

    pub fn newImage(allocator: Allocator, image: *const Image) Allocator.Error!ClipboardItem {
        return init(allocator, &.{.{ .image = image.* }});
    }

    pub fn newFiles(allocator: Allocator, names: []const []const u8) Allocator.Error!ClipboardItem {
        var files = try ExternalPaths.init(allocator, names);
        defer files.deinit();
        return init(allocator, &.{.{ .external_paths = files }});
    }

    pub fn clone(self: *const ClipboardItem) ClipboardItem {
        return .{ .storage = if (self.storage) |owner| owner.clone() else null };
    }

    pub fn deinit(self: *ClipboardItem) void {
        if (self.storage) |*owner| owner.deinit();
        self.* = .{};
    }

    pub fn eql(self: *const ClipboardItem, other: ClipboardItem) bool {
        const a = self.entries();
        const b = other.entries();
        if (a.len != b.len) return false;
        if (a.ptr == b.ptr) return true;
        for (a, b) |*left, right| if (!left.eql(right)) return false;
        return true;
    }

    /// Concatenate all strings without separators. Only if the result is empty
    /// use the display form of every path, also without separators. A non-null
    /// result is an independent buffer owned by the caller.
    pub fn text(self: *const ClipboardItem, allocator: Allocator) Allocator.Error!?[]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        for (self.entries()) |*entry| {
            if (entry.* == .string)
                out.writer.writeAll(entry.string.text()) catch return error.OutOfMemory;
        }
        if (out.written().len == 0) {
            for (self.entries()) |*entry| {
                if (entry.* != .external_paths) continue;
                for (entry.external_paths.paths()) |path| {
                    try ExternalPaths.writeDisplay(&out, path, builtin.os.tag == .windows);
                }
            }
        }
        if (out.written().len == 0) return null;
        return try out.toOwnedSlice();
    }

    /// Concatenate supplied HTML fragments in entry order. An explicitly
    /// empty fragment is distinguishable from absent HTML. Free the result.
    pub fn html(self: *const ClipboardItem, allocator: Allocator) Allocator.Error!?[]u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var present = false;
        for (self.entries()) |*entry| {
            if (entry.* != .string) continue;
            if (entry.string.html) |*markup| {
                present = true;
                try out.appendSlice(allocator, markup.asStr());
            }
        }
        if (!present) return null;
        return try out.toOwnedSlice(allocator);
    }

    /// Metadata is unambiguous only for an item containing exactly one string.
    /// The result is borrowed from the item, including for inline metadata.
    pub fn metadata(self: *const ClipboardItem) ?[]const u8 {
        const list = self.entries();
        if (list.len != 1 or list[0] != .string) return null;
        return if (list[0].string.metadata) |*raw| raw.asStr() else null;
    }

    /// Borrow entries until this handle is released or moved.
    pub fn entries(self: *const ClipboardItem) []const ClipboardEntry {
        return if (self.storage) |owner| owner.asRef() else &.{};
    }

    /// Move the item into an iterator. Release the iterator even on early exit.
    pub fn intoEntries(self: *ClipboardItem) EntryIterator {
        const result: EntryIterator = .{ .item = self.* };
        self.* = .{};
        return result;
    }

    pub const EntryIterator = struct {
        item: ClipboardItem,
        index: usize = 0,

        /// Each yielded entry is owned independently of the iterator.
        pub fn next(self: *EntryIterator) ?ClipboardEntry {
            const list = self.item.entries();
            if (self.index >= list.len) return null;
            const entry = list[self.index].clone();
            self.index += 1;
            if (self.index == list.len) self.deinit();
            return entry;
        }

        pub fn deinit(self: *EntryIterator) void {
            self.item.deinit();
            self.index = 0;
        }
    };
};

const long_text = "long shared text • 多言語 clipboard data";
const long_html = "<strong>long shared text • 多言語 clipboard data</strong>";

fn expectText(item: *const ClipboardItem, expected: ?[]const u8) !void {
    const actual = try item.text(testing.allocator);
    defer if (actual) |bytes| testing.allocator.free(bytes);
    if (expected) |plain| {
        try testing.expectEqualStrings(plain, actual orelse return error.MissingText);
    } else try testing.expect(actual == null);
}

fn expectHtml(item: *const ClipboardItem, expected: ?[]const u8) !void {
    const actual = try item.html(testing.allocator);
    defer if (actual) |bytes| testing.allocator.free(bytes);
    if (expected) |markup| {
        try testing.expectEqualStrings(markup, actual orelse return error.MissingHtml);
    } else try testing.expect(actual == null);
}

test "clipboard kinds follow the target OS" {
    inline for (.{ .linux, .freebsd, .illumos }) |os| {
        const K = kindFor(os, .none);
        try testing.expect(@hasField(K, "primary") and @hasField(K, "standard") and !@hasField(K, "find"));
    }
    try testing.expect(@hasField(kindFor(.macos, .none), "find"));
    try testing.expect(!@hasField(kindFor(.macos, .none), "primary"));
    try testing.expectEqual(1, std.meta.fieldNames(kindFor(.windows, .msvc)).len);
    try testing.expectEqual(1, std.meta.fieldNames(kindFor(.linux, .android)).len);
    try testing.expect(@hasField(ClipboardKind, "standard"));
}

test "clipboard read errors retain the denial reason and display GPUI messages" {
    const unavailable: ClipboardReadError = .unavailable;
    const unsupported: ClipboardReadError = .unsupported_content;
    try testing.expectFmt("the clipboard is unavailable", "{f}", .{unavailable});
    try testing.expectFmt("the clipboard contents are unsupported", "{f}", .{unsupported});
    var denied = try ClipboardReadError.initDenied(testing.allocator, long_text);
    var retained = denied.clone();
    defer retained.deinit();
    try testing.expect(denied.eql(retained) and !denied.eql(unsupported) and !unsupported.eql(unavailable));
    denied.deinit();
    try testing.expectFmt("clipboard access was denied: " ++ long_text, "{f}", .{retained});
    try testing.expectError(error.InvalidUtf8, ClipboardReadError.initDenied(testing.allocator, "\xff"));
}

test "clipboard metadata hash includes the str separator at every block boundary" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "", 0x6b42fbfaa766ab0b },
        .{ "a", 0x1508de3433703bc0 },
        .{ "hello", 0xaf0eb0015d69dbbd },
        .{ "1234567", 0x68e9a30257853e38 },
        .{ "12345678", 0x5cd07769d8c03ff6 },
        .{ "123456789", 0xcb5511a135e6147b },
        .{ "1234567890123456789012345678901", 0x1914520b4711c430 },
        .{ "12345678901234567890123456789012", 0x026e9390d84fb9e9 },
        .{ "123456789012345678901234567890123", 0xce5ceccf2308b65b },
        .{ "é\x00ok", 0x08eff872358e3787 },
    };
    for (cases) |case| try testing.expectEqual(case[1], ClipboardString.textHash(case[0]));
}

test "raw metadata, owned JSON parsing, replacement and consuming text" {
    const Meta = struct { label: []const u8, line: u32 };
    var base = try ClipboardString.initWithOptions(testing.allocator, long_text, .{
        .metadata = "old raw metadata",
        .html = long_html,
    });
    defer base.deinit();
    try testing.expect(try base.metadataJson(Meta, testing.allocator) == null);
    var changed = try base.withJsonMetadata(testing.allocator, .{ .label = long_text, .line = 123, .extra = true });
    try testing.expectEqualStrings("old raw metadata", base.metadata.?.asStr());
    try testing.expect(!changed.eql(base));
    try testing.expectEqualStrings(long_html, changed.html.?.asStr());
    const parsed = (try changed.metadataJson(Meta, testing.allocator)).?;
    defer parsed.deinit();
    var moved = changed.intoText();
    defer moved.deinit();
    try testing.expect(changed.metadata == null and changed.html == null and changed.text().len == 0);
    try testing.expectEqualStrings(long_text, moved.asStr());
    try testing.expectEqualStrings(long_text, parsed.value.label);
    try testing.expectEqual(123, parsed.value.line);

    var encoded = try ClipboardItem.newStringWithJsonMetadata(testing.allocator, "foo", .{ .a = 7, .b = "quoted \"text\"\n" });
    defer encoded.deinit();
    try testing.expectEqualStrings("{\"a\":7,\"b\":\"quoted \\\"text\\\"\\n\"}", encoded.metadata().?);
    var raw = try ClipboardItem.newStringWithMetadata(testing.allocator, "", "");
    defer raw.deinit();
    try testing.expectEqualStrings("", raw.metadata().?);
    try expectText(&raw, null);
    try testing.expect(try raw.entries()[0].string.metadataJson(Meta, testing.allocator) == null);
    for ([_][]const u8{ "[", "null", "true", "{}", "{\"label\":\"x\",\"line\":-1}", "{\"line\":1,\"label\":\"x\"} junk" }) |bad| {
        var string = try ClipboardString.initWithOptions(testing.allocator, "plain", .{ .metadata = bad });
        defer string.deinit();
        try testing.expect(try string.metadataJson(Meta, testing.allocator) == null);
    }
}

test "inline and shared text, markup and metadata validate UTF-8 and remain independent" {
    var item = try ClipboardItem.newStringWithHtml(testing.allocator, "a\x00b", "<b>a</b>");
    defer item.deinit();
    try expectText(&item, "a\x00b");
    try expectHtml(&item, "<b>a</b>");
    try testing.expect(item.metadata() == null);
    var rich_only = try ClipboardItem.newHtml(testing.allocator, long_html);
    defer rich_only.deinit();
    try expectText(&rich_only, null);
    try expectHtml(&rich_only, long_html);
    var explicit_empty = try ClipboardItem.newHtml(testing.allocator, "");
    defer explicit_empty.deinit();
    try expectHtml(&explicit_empty, "");
    var both = try ClipboardItem.init(testing.allocator, &.{ item.entries()[0], rich_only.entries()[0] });
    defer both.deinit();
    try expectText(&both, "a\x00b");
    try expectHtml(&both, "<b>a</b>" ++ long_html);
    try testing.expectError(error.InvalidUtf8, ClipboardItem.newString(testing.allocator, "\xed\xa0\x80"));
    try testing.expectError(error.InvalidUtf8, ClipboardItem.newStringWithMetadata(testing.allocator, long_text, "\xff"));
    try testing.expectError(error.InvalidUtf8, ClipboardString.initWithOptions(testing.allocator, long_text, .{ .metadata = long_text, .html = "\xc0" }));
}

test "file entries preserve bytes, compare as paths and display lossily without separators" {
    var source = "dir/x\xff\xe1\x80".*;
    var files = try ExternalPaths.init(testing.allocator, &.{ &source, "", "/é" });
    var item = try ClipboardItem.from(testing.allocator, &files);
    defer item.deinit();
    @memset(&source, 0);
    files.deinit();
    const names = item.entries()[0].external_paths.paths();
    try testing.expectEqual(3, names.len);
    try testing.expectEqualStrings("dir/x\xff\xe1\x80", names[0]);
    try expectText(&item, "dir/x��/é");
    try testing.expect(item.metadata() == null);
    var same = try ClipboardItem.newFiles(testing.allocator, &.{ "dir/./x\xff\xe1\x80/", "", "/é" });
    defer same.deinit();
    try testing.expect(same.eql(item));
    var different = try ClipboardItem.newFiles(testing.allocator, &.{ "./dir/x\xff\xe1\x80", "", "/é" });
    defer different.deinit();
    try testing.expect(!different.eql(item));
    var no_files = try ClipboardItem.newFiles(testing.allocator, &.{});
    defer no_files.deinit();
    try expectText(&no_files, null);
    var blank = try ClipboardItem.newFiles(testing.allocator, &.{ "", "" });
    defer blank.deinit();
    try expectText(&blank, null);
    try testing.expect(!blank.eql(no_files));
}

test "empty strings fall back to all paths, nonempty strings take precedence, metadata requires one entry" {
    var blank: ClipboardItem = .{};
    defer blank.deinit();
    try expectText(&blank, null);
    try expectHtml(&blank, null);
    try testing.expect(blank.metadata() == null);
    var files = try ExternalPaths.init(testing.allocator, &.{ "one", "two" });
    defer files.deinit();
    var another = try ExternalPaths.init(testing.allocator, &.{"three"});
    defer another.deinit();
    var text = try ClipboardString.initWithOptions(testing.allocator, "line\n", .{ .metadata = "raw" });
    defer text.deinit();
    var empty_string = try ClipboardString.fromString(testing.allocator, "");
    defer empty_string.deinit();
    var end = try ClipboardEntry.from(testing.allocator, "last");
    defer end.deinit();
    const entries = [_]ClipboardEntry{
        .{ .external_paths = files },   .{ .string = empty_string }, .{ .image = Image.empty() },
        .{ .external_paths = another }, .{ .string = text },         end,
    };
    var mixed = try ClipboardItem.init(testing.allocator, &entries);
    defer mixed.deinit();
    var fallback = try ClipboardItem.init(testing.allocator, entries[0..4]);
    defer fallback.deinit();
    var single = try ClipboardItem.from(testing.allocator, text);
    defer single.deinit();
    var pair = try ClipboardItem.init(testing.allocator, entries[4..]);
    defer pair.deinit();
    try expectText(&mixed, "line\nlast");
    try expectText(&fallback, "onetwothree");
    try testing.expect(mixed.metadata() == null and pair.metadata() == null);
    try testing.expectEqualStrings("raw", single.metadata().?);
    try testing.expect(!mixed.eql(fallback) and !mixed.entries()[0].eql(end));
    try testing.expect(try empty_string.metadataJson(u32, testing.failing_allocator) == null);
}

test "image and string conversions, owning iterator and early release" {
    var image = try Image.fromBytes(testing.allocator, ImageFormat.BMP, "binary\x00\xff");
    var item = try ClipboardItem.newImage(testing.allocator, &image);
    defer item.deinit();
    var converted = try ClipboardItem.from(testing.allocator, image);
    defer converted.deinit();
    var from_pointer = try ClipboardEntry.from(testing.allocator, &image);
    defer from_pointer.deinit();
    try testing.expect(from_pointer.image.bytes().ptr == item.entries()[0].image.bytes().ptr);
    image.deinit();
    try testing.expect(converted.eql(item) and item.metadata() == null);
    try expectText(&item, null);

    var shared = try SharedString.init(testing.allocator, long_text);
    var entry = try ClipboardEntry.from(testing.failing_allocator, shared);
    defer entry.deinit();
    shared.deinit();
    var from_entry = try ClipboardItem.from(testing.allocator, entry);
    defer from_entry.deinit();
    try expectText(&from_entry, long_text);
    var group = try ClipboardItem.init(testing.allocator, &.{ entry, from_pointer });
    var retained = group.clone();
    defer retained.deinit();
    var it = group.intoEntries();
    defer it.deinit();
    try testing.expectEqual(0, group.entries().len);
    var first = it.next().?;
    defer first.deinit();
    var second = it.next().?;
    defer second.deinit();
    try testing.expect(it.next() == null and it.next() == null);
    try testing.expect(first.eql(entry) and second.eql(from_pointer));
    var early = retained.intoEntries();
    var saved = early.next().?;
    defer saved.deinit();
    early.deinit();
    try testing.expectEqualStrings(long_text, saved.string.text());
    try testing.expectEqualStrings("binary\x00\xff", second.image.bytes());
}

test "platform reads, writes, ready tasks, async overrides and image preference hooks" {
    const Task = struct {
        result: ClipboardReadResult,
        fn ready(result: ClipboardReadResult) @This() {
            return .{ .result = result };
        }
    };
    const Sync = struct {
        item: ?ClipboardItem = null,
        last: ?ClipboardKind = null,
        pub fn readClipboard(self: *@This(), kind: ClipboardKind) ?ClipboardItem {
            self.last = kind;
            return if (self.item) |*item| item.clone() else null;
        }
        pub fn writeClipboard(self: *@This(), kind: ClipboardKind, item: ClipboardItem) void {
            self.last = kind;
            if (self.item) |*old| old.deinit();
            self.item = item;
        }
    };
    var sync: Sync = .{};
    defer if (sync.item) |*item| item.deinit();
    var empty = readClipboardAsync(Task, &sync, .standard);
    defer empty.result.deinit();
    try testing.expect(empty.result.success == null);
    var input = try ClipboardItem.newString(testing.allocator, long_text);
    defer input.deinit();
    const kind = std.meta.tags(ClipboardKind)[std.meta.tags(ClipboardKind).len - 1];
    writeClipboard(&sync, kind, &input);
    try testing.expect(sync.last.? == kind);
    try testing.expectEqual(0, input.entries().len);
    var ready = readClipboardAsync(Task, &sync, kind);
    defer ready.result.deinit();
    var replacement = try ClipboardItem.newString(testing.allocator, "replacement");
    defer replacement.deinit();
    writeClipboard(&sync, kind, &replacement);
    var copy = readClipboard(&sync, kind).?;
    defer copy.deinit();
    try expectText(&copy, "replacement");
    try expectText(&ready.result.success.?, long_text);
    setClipboardImagePreferences(&sync, .{});

    const Async = struct {
        selected: ?ClipboardKind = null,
        prefs: ClipboardImagePreferences = .{},
        pub fn readClipboardAsync(self: *@This(), selected: ClipboardKind) Task {
            self.selected = selected;
            return .{ .result = .{ .failure = .{ .denied = .newStatic("user declined") } } };
        }
        pub fn setClipboardImagePreferences(self: *@This(), prefs: ClipboardImagePreferences) void {
            self.prefs.deinit();
            self.prefs = prefs.clone();
        }
    };
    var backend: Async = .{};
    defer backend.prefs.deinit();
    var failure = readClipboardAsync(Task, &backend, kind);
    defer failure.result.deinit();
    try testing.expect(backend.selected.? == kind);
    try testing.expect(failure.result.failure.denied.eqlStr("user declined"));
    var prefs = try ClipboardImagePreferences.init(testing.allocator, &.{ImageFormat.GIF});
    setClipboardImagePreferences(&backend, prefs);
    prefs.deinit();
    try testing.expectEqual(0, backend.prefs.rank(ImageFormat.GIF));
}

test "platform paste defaults to plain text at the selection, with a full-item override" {
    const Plain = struct {
        calls: usize = 0,
        pub fn replaceTextInRange(self: *@This(), range: ?usize, text: []const u8, window: usize, cx: usize) !void {
            try testing.expect(range == null);
            try testing.expectEqualStrings("selection", text);
            try testing.expect(window == 9 and cx == 7);
            self.calls += 1;
        }
    };
    const Rich = struct {
        saved: ClipboardItem = .{},
        pub fn paste(self: *@This(), item: *const ClipboardItem, _: usize, _: usize) void {
            self.saved.deinit();
            self.saved = item.clone();
        }
    };
    var plain: Plain = .{};
    var rich: Rich = .{};
    defer rich.saved.deinit();
    var item = try ClipboardItem.newStringWithHtml(testing.allocator, "selection", long_html);
    defer item.deinit();
    try paste(testing.allocator, &plain, &item, 9, 7);
    try paste(testing.failing_allocator, &rich, &item, 9, 7);
    try testing.expectError(error.OutOfMemory, paste(testing.failing_allocator, &plain, &item, 9, 7));
    item.deinit();
    try expectHtml(&rich.saved, long_html);
    var files = try ClipboardItem.newFiles(testing.allocator, &.{ "sel", "ection" });
    defer files.deinit();
    try paste(testing.allocator, &plain, &files, 9, 7);
    var html = try ClipboardItem.newHtml(testing.allocator, long_html);
    defer html.deinit();
    try paste(testing.failing_allocator, &plain, &html, 9, 7);
    try testing.expectEqual(2, plain.calls);
}

fn exerciseClipboardOwnership(allocator: Allocator) !void {
    var source = try ClipboardString.initWithOptions(allocator, long_text, .{ .metadata = long_text, .html = long_html });
    defer source.deinit();
    var replacement = try source.withJsonMetadata(allocator, .{ .value = long_text });
    defer replacement.deinit();
    try testing.expectEqualStrings(long_text, source.metadata.?.asStr());
    const parsed = (try replacement.metadataJson(struct { value: []const u8 }, allocator)).?;
    defer parsed.deinit();
    try testing.expectEqualStrings(long_text, parsed.value.value);
    var files = try ClipboardItem.newFiles(allocator, &.{ long_text, "/\xf0\x80\x80/\xff", "suffix" });
    defer files.deinit();
    const fallback = (try files.text(allocator)).?;
    defer allocator.free(fallback);
    try testing.expectEqualStrings(long_text ++ "/���/�suffix", fallback);
    var image = try Image.init(allocator, ImageFormat.ICO, "\x00abc\xff");
    defer image.deinit();
    var combined = try ClipboardItem.init(allocator, &.{
        .{ .string = replacement }, .{ .image = image }, files.entries()[0], .{ .string = source },
    });
    defer combined.deinit();
    const text = (try combined.text(allocator)).?;
    defer allocator.free(text);
    const html = (try combined.html(allocator)).?;
    defer allocator.free(html);
    try testing.expectEqualStrings(long_text ++ long_text, text);
    try testing.expectEqualStrings(long_html ++ long_html, html);
    var it = combined.intoEntries();
    defer it.deinit();
    var first = it.next().?;
    defer first.deinit();
    var another = try ClipboardItem.from(allocator, first);
    defer another.deinit();
    try testing.expectEqualStrings(replacement.metadata.?.asStr(), another.metadata().?);
    var raw = try ClipboardItem.newStringWithMetadata(allocator, long_text, long_text);
    defer raw.deinit();
    var json = try ClipboardItem.newStringWithJsonMetadata(allocator, long_text, .{ .value = long_text });
    defer json.deinit();
    try testing.expectEqualStrings(json.metadata().?, another.metadata().?);
    var rich = try ClipboardItem.newStringWithHtml(allocator, long_text, long_html);
    defer rich.deinit();
    var failure = try ClipboardReadError.initDenied(allocator, long_text);
    defer failure.deinit();
}

test "allocation failures roll back nested metadata, HTML, files and mixed entries" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseClipboardOwnership, .{});
}

test "random ordered items match an independent text and path concatenation" {
    var prng = std.Random.DefaultPrng.init(0xab342e91);
    const random = prng.random();
    var a = try ClipboardString.initWithOptions(testing.allocator, "a", .{ .metadata = "yes" });
    defer a.deinit();
    var b = try ClipboardString.init(testing.allocator, "β");
    defer b.deinit();
    var files = try ExternalPaths.init(testing.allocator, &.{ "p", "q" });
    defer files.deinit();
    const choices = [_]ClipboardEntry{
        .{ .string = .{} }, .{ .external_paths = files }, .{ .image = Image.empty() }, .{ .string = a }, .{ .string = b },
    };
    var entries: [32]ClipboardEntry = undefined;
    for (0..400) |_| {
        const count = random.uintLessThan(usize, entries.len + 1);
        var string_buf: [64]u8 = undefined;
        var path_buf: [64]u8 = undefined;
        var expected: std.ArrayList(u8) = .initBuffer(&string_buf);
        var fallback: std.ArrayList(u8) = .initBuffer(&path_buf);
        var has_metadata = false;
        for (entries[0..count]) |*entry| {
            const index = random.uintLessThan(usize, choices.len);
            entry.* = choices[index];
            switch (index) {
                1 => fallback.appendSliceAssumeCapacity("pq"),
                3 => {
                    expected.appendSliceAssumeCapacity("a");
                    has_metadata = count == 1;
                },
                4 => expected.appendSliceAssumeCapacity("β"),
                else => {},
            }
        }
        var item = try ClipboardItem.init(testing.allocator, entries[0..count]);
        defer item.deinit();
        const answer = if (expected.items.len > 0) expected.items else fallback.items;
        try expectText(&item, if (answer.len > 0) answer else null);
        try testing.expectEqual(has_metadata, item.metadata() != null);
        var it = item.intoEntries();
        defer it.deinit();
        for (entries[0..count]) |*original| {
            var yielded = it.next().?;
            defer yielded.deinit();
            try testing.expect(original.eql(yielded));
        }
        try testing.expect(it.next() == null);
    }
}

test "platform input updates consume a paste even when its window has closed" {
    const Context = struct {
        closed: bool = false,
        fn update(self: *@This(), callback: anytype) error{WindowClosed}!void {
            if (self.closed) return error.WindowClosed;
            callback.call(10, 11);
        }
    };
    const Handler = struct {
        count: usize = 0,
        pub fn replaceTextInRange(self: *@This(), range: ?usize, text: []const u8, window: usize, cx: usize) !void {
            try testing.expect(range == null and window == 10 and cx == 11);
            try testing.expectEqualStrings(long_text, text);
            self.count += 1;
        }
    };
    var context: Context = .{};
    var handler: Handler = .{};
    var original = try ClipboardItem.newString(testing.allocator, long_text);
    defer original.deinit();
    var event = original.clone();
    defer event.deinit();
    try pasteWithContext(testing.allocator, &handler, &event, &context);
    try testing.expectEqual(0, event.entries().len);
    event = original.clone();
    try testing.expectError(error.OutOfMemory, pasteWithContext(testing.failing_allocator, &handler, &event, &context));
    try testing.expectEqual(0, event.entries().len);
    context.closed = true;
    event = original.clone();
    try pasteWithContext(testing.failing_allocator, &handler, &event, &context);
    try testing.expectEqual(0, event.entries().len);
    try testing.expectEqual(1, handler.count);
}

test "asynchronous read result clones own both success and denial payloads" {
    var ok: ClipboardReadResult = .{ .success = try ClipboardItem.newString(testing.allocator, long_text) };
    var copy = ok.clone();
    defer copy.deinit();
    ok.deinit();
    try expectText(&copy.success.?, long_text);
    var denied: ClipboardReadResult = .{ .failure = try ClipboardReadError.initDenied(testing.allocator, long_text) };
    var failure = denied.clone();
    defer failure.deinit();
    denied.deinit();
    try testing.expect(failure.failure.denied.eqlStr(long_text));
}

test "Windows path display replaces an unpaired surrogate once and Unix preserves UTF-8 subparts" {
    const path = "a\xed\xa0\x80b";
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ExternalPaths.writeDisplay(&out, path, true);
    try testing.expectEqualStrings("a�b", out.written());
    out.clearRetainingCapacity();
    try ExternalPaths.writeDisplay(&out, path, false);
    try testing.expectEqualStrings("a���b", out.written());
    out.clearRetainingCapacity();
    try ExternalPaths.writeDisplay(&out, "a\xffb", true);
    try testing.expectEqualStrings("a�b", out.written());
}

test "clipboard file entries own dropped paths and can lend them to drag events" {
    const paths = @import("interactive.zig").ExternalPaths;
    var path = "report.txt".*;
    var item = try ClipboardItem.from(testing.allocator, paths.init(&.{&path}));
    defer item.deinit();
    path[0] = 'z';
    try testing.expect(item.entries()[0].external_paths.asExternalPaths().eql(.init(&.{"report.txt"})));
}
