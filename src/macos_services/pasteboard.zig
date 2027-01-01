//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/pasteboard.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Property lists and binary payloads stay borrowed only inside the current
//! autorelease pool. Reads return independent Zig owners.

const std = @import("std");
const clipboard = @import("../clipboard.zig");
const objc = @import("objc.zig");
const Id = objc.Id;
const send = objc.send;
const Allocator = std.mem.Allocator;
const Item = clipboard.ClipboardItem;
const Entry = clipboard.ClipboardEntry;
const String = clipboard.ClipboardString;
const Image = clipboard.Image;
const Format = clipboard.ImageFormat;
const Preferences = clipboard.ClipboardImagePreferences;
const testing = std.testing;

extern const NSFilenamesPboardType: Id;
extern const NSPasteboardTypeString: Id;
extern const NSPasteboardNameFind: Id;

const image_types = [_]struct { format: Format, identifier: []const u8 }{
    .{ .format = .PNG, .identifier = "public.png" },
    .{ .format = .JPEG, .identifier = "public.jpeg" },
    .{ .format = .WEBP, .identifier = "org.webmproject.webp" },
    .{ .format = .GIF, .identifier = "com.compuserve.gif" },
    .{ .format = .SVG, .identifier = "public.svg-image" },
    .{ .format = .BMP, .identifier = "com.microsoft.bmp" },
    .{ .format = .TIFF, .identifier = "public.tiff" },
    .{ .format = .ICO, .identifier = "com.microsoft.ico" },
    .{ .format = .PNM, .identifier = "public.pbm" },
};
const private_prefix = "dev.gpui.image.";

fn privateFormat(allocator: Allocator, encoded: []const u8) !?Format {
    if (encoded.len % 2 != 0) return null;
    const bytes = try allocator.alloc(u8, encoded.len / 2);
    defer allocator.free(bytes);
    const mime = std.fmt.hexToBytes(bytes, encoded) catch return null;
    if (!std.unicode.utf8ValidateSlice(mime)) return null;
    return Format.fromMimeType(allocator, mime);
}

fn imageFormatForType(allocator: Allocator, kind: Id) !?Format {
    const identifier = objc.utf8(kind) orelse return null;
    for (image_types) |mapping| {
        if (std.mem.eql(u8, identifier, mapping.identifier)) return mapping.format;
    }
    if (std.mem.startsWith(u8, identifier, private_prefix))
        return privateFormat(allocator, identifier[private_prefix.len..]);
    const uti = send(?Id, objc.class("UTType"), "typeWithIdentifier:", .{kind}) orelse return null;
    const mime = send(?Id, uti, "preferredMIMEType", .{}) orelse return null;
    return Format.fromMimeType(allocator, objc.utf8(mime) orelse return null);
}

fn pasteboardTypeForImage(allocator: Allocator, format: *const Format) !Id {
    for (image_types) |mapping| {
        if (format.eql(mapping.format)) return objc.string(mapping.identifier);
    }
    const mime = format.mimeType();
    if (send(?Id, objc.class("UTType"), "typeWithMIMEType:", .{try objc.string(mime)})) |uti| {
        if (!objc.flag(uti, "isDynamic", .{})) {
            const identifier = send(Id, uti, "identifier", .{});
            if (try imageFormatForType(allocator, identifier)) |decoded| {
                var owned = decoded;
                defer owned.deinit();
                if (owned.eql(format.*)) return identifier;
            }
        }
    }
    const identifier = try std.fmt.allocPrint(allocator, private_prefix ++ "{x}", .{mime});
    defer allocator.free(identifier);
    return objc.string(identifier);
}

fn data(bytes: []const u8) !Id {
    return send(?Id, objc.class("NSData"), "dataWithBytes:length:", .{ bytes.ptr, bytes.len }) orelse error.NativeAllocationFailed;
}

fn dataBytes(value: Id) ?[]const u8 {
    const length = send(usize, value, "length", .{});
    if (length == 0) return "";
    const ptr = send(?[*]const u8, value, "bytes", .{}) orelse return null;
    return ptr[0..length];
}

fn validatedMetadata(text: []const u8, hash: ?[]const u8, metadata: ?[]const u8) ?[]const u8 {
    const raw = hash orelse return null;
    if (raw.len != 8 or std.mem.readInt(u64, raw[0..8], .big) != String.textHash(text)) return null;
    const bytes = metadata orelse return null;
    return if (std.unicode.utf8ValidateSlice(bytes)) bytes else null;
}

fn decodeString(allocator: Allocator, bytes: []const u8, hash: ?[]const u8, metadata: ?[]const u8) !String {
    const replacement = if (std.unicode.utf8ValidateSlice(bytes)) null else try std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf8(bytes)});
    defer if (replacement) |owned| allocator.free(owned);
    const text = replacement orelse bytes;
    return String.initWithOptions(allocator, text, .{ .metadata = validatedMetadata(text, hash, metadata) });
}

const Candidate = struct {
    format: Format,
    rank: usize,
    kind: Id,

    fn lessThan(_: void, a: Candidate, b: Candidate) bool {
        return a.rank < b.rank;
    }
};

fn selectImage(allocator: Allocator, source: anytype, candidates: []Candidate) !?Item {
    // Stable sort preserves the pasteboard's order for unlisted formats.
    std.mem.sort(Candidate, candidates, {}, Candidate.lessThan);
    for (candidates) |candidate| {
        const bytes = source.dataForType(candidate.kind) orelse continue;
        if (bytes.len == 0) continue;
        var image = try Image.fromBytes(allocator, candidate.format, bytes);
        defer image.deinit();
        return try Item.newImage(allocator, &image);
    }
    return null;
}

/// Staging keeps the old contents intact on invalid paths and allocation failures.
const WritePlan = struct {
    paths: std.ArrayList([]const u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    has_text: bool = false,
    metadata: ?[]const u8 = null,
    image: ?*const Image = null,

    fn init(allocator: Allocator, entries: []const Entry) !WritePlan {
        if (entries.len == 1 and entries[0] == .image) return .{ .image = &entries[0].image };
        var plan: WritePlan = .{};
        errdefer plan.deinit(allocator);
        for (entries) |*entry| switch (entry.*) {
            .external_paths => |*files| {
                for (files.paths()) |path| {
                    if (std.mem.findScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidPath;
                    try plan.paths.append(allocator, path);
                }
            },
            .string => |*string| {
                plan.has_text = true;
                try plan.text.appendSlice(allocator, string.text());
                if (plan.metadata == null) {
                    if (string.metadata) |*raw| plan.metadata = raw.asStr();
                }
            },
            .image => {},
        };
        return plan;
    }

    fn deinit(self: *WritePlan, allocator: Allocator) void {
        self.paths.deinit(allocator);
        self.text.deinit(allocator);
    }
};

/// Retains the board and private type names across autorelease pools.
/// Serialize access on the platform thread. Only test fixtures release globally.
pub const Pasteboard = struct {
    inner: Id,
    text_hash_type: Id,
    metadata_type: Id,

    pub fn general() ?Pasteboard {
        const pool = objc.Pool.init();
        defer pool.deinit();
        return init(send(?Id, objc.class("NSPasteboard"), "generalPasteboard", .{}) orelse return null) catch null;
    }

    pub fn find() ?Pasteboard {
        const pool = objc.Pool.init();
        defer pool.deinit();
        return init(send(?Id, objc.class("NSPasteboard"), "pasteboardWithName:", .{NSPasteboardNameFind}) orelse return null) catch null;
    }

    fn init(board: Id) !Pasteboard {
        const hash_type = try objc.string("dev.gpui.text-hash");
        const metadata_type = try objc.string("dev.gpui.metadata");
        return .{
            .inner = objc.retain(board),
            .text_hash_type = objc.retain(hash_type),
            .metadata_type = objc.retain(metadata_type),
        };
    }

    pub fn deinit(self: *Pasteboard) void {
        objc.release(self.metadata_type);
        objc.release(self.text_hash_type);
        objc.release(self.inner);
        self.* = undefined;
    }

    fn dataForType(self: *const Pasteboard, kind: Id) ?[]const u8 {
        const value = send(?Id, self.inner, "dataForType:", .{kind}) orelse return null;
        return dataBytes(value);
    }

    fn fileList(self: *const Pasteboard) ?Id {
        return send(?Id, self.inner, "propertyListForType:", .{NSFilenamesPboardType});
    }

    fn types(self: *const Pasteboard) !?Id {
        return send(?Id, self.inner, "types", .{});
    }

    /// Decode an NSFilenamesPboardType property list for clipboard or drag input.
    /// The caller owns the resulting paths. Ignore malformed entries individually.
    pub fn readPaths(allocator: Allocator, files: ?Id) !?clipboard.ExternalPaths {
        const list = files orelse return null;
        if (!objc.flag(list, "isKindOfClass:", .{objc.class("NSArray")})) return null;
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(allocator);
        for (0..send(usize, list, "count", .{})) |index| {
            const file = send(Id, list, "objectAtIndex:", .{index});
            if (!objc.flag(file, "isKindOfClass:", .{objc.class("NSString")})) continue;
            // The legacy file list uses NUL-terminated UTF8String paths.
            const path = send(?[*:0]const u8, file, "UTF8String", .{}) orelse continue;
            try names.append(allocator, std.mem.span(path));
        }
        if (names.items.len == 0) return null;
        return try clipboard.ExternalPaths.init(allocator, names.items);
    }

    fn readString(source: anytype, allocator: Allocator, available: Id) !?String {
        const kind = try objc.string("public.utf8-plain-text");
        if (!objc.flag(available, "containsObject:", .{kind})) return null;
        const bytes = source.dataForType(kind) orelse return null;
        const hash = source.dataForType(source.text_hash_type);
        const metadata = if (hash != null and hash.?.len == 8) source.dataForType(source.metadata_type) else null;
        return try decodeString(allocator, bytes, hash, metadata);
    }

    fn readImage(source: anytype, allocator: Allocator, available: Id, preferences: *const Preferences) !?Item {
        var candidates: std.ArrayList(Candidate) = .empty;
        defer {
            for (candidates.items) |*candidate| candidate.format.deinit();
            candidates.deinit(allocator);
        }
        for (0..send(usize, available, "count", .{})) |index| {
            const kind = send(Id, available, "objectAtIndex:", .{index});
            var format = try imageFormatForType(allocator, kind) orelse continue;
            errdefer format.deinit();
            try candidates.append(allocator, .{ .format = format, .kind = kind, .rank = preferences.rank(format) });
        }
        return selectImage(allocator, source, candidates.items);
    }

    /// A non-null item belongs to the caller, including paths and binary data.
    pub fn read(self: *const Pasteboard, allocator: Allocator, preferences: *const Preferences) !?Item {
        const pool = objc.Pool.init();
        defer pool.deinit();
        return readFrom(self, allocator, preferences);
    }

    fn readFrom(source: anytype, allocator: Allocator, preferences: *const Preferences) !?Item {
        var paths = try readPaths(allocator, source.fileList());
        defer if (paths) |*files| files.deinit();
        const available = try source.types();
        var text = if (available) |list| try readString(source, allocator, list) else null;
        defer if (text) |*value| value.deinit();
        var entries: [2]Entry = undefined;
        var count: usize = 0;
        if (paths) |files| {
            entries[count] = .{ .external_paths = files };
            count += 1;
        }
        if (text) |string| {
            entries[count] = .{ .string = string };
            count += 1;
        }
        if (count != 0) return try Item.init(allocator, entries[0..count]);
        return readImage(source, allocator, available orelse return null, preferences);
    }

    fn clear(self: *const Pasteboard) void {
        _ = send(isize, self.inner, "clearContents", .{});
    }

    fn setFiles(self: *const Pasteboard, list: Id) !void {
        if (!objc.flag(self.inner, "setPropertyList:forType:", .{ list, NSFilenamesPboardType }))
            return error.PasteboardWriteFailed;
    }

    fn setData(self: *const Pasteboard, value: Id, kind: Id) !void {
        if (!objc.flag(self.inner, "setData:forType:", .{ value, kind })) return error.PasteboardWriteFailed;
    }

    /// Borrows the item. Reject invalid filenames before clearing anything.
    /// AppKit can reject subsequent writes if another process takes ownership.
    pub fn write(self: *const Pasteboard, allocator: Allocator, item: *const Item) !void {
        const pool = objc.Pool.init();
        defer pool.deinit();
        return writeTo(self, allocator, item);
    }

    fn writeTo(target: anytype, allocator: Allocator, item: *const Item) !void {
        var plan = try WritePlan.init(allocator, item.entries());
        defer plan.deinit(allocator);
        if (plan.image) |image| {
            const kind = try pasteboardTypeForImage(allocator, image.formatRef());
            const bytes = try data(image.bytes());
            target.clear();
            return target.setData(bytes, kind);
        }

        const filenames = if (plan.paths.items.len != 0) blk: {
            const names = try allocator.alloc(Id, plan.paths.items.len);
            defer allocator.free(names);
            for (names, plan.paths.items) |*out, path| out.* = try objc.string(path);
            break :blk try objc.array(names);
        } else null;
        const text = if (plan.has_text) try data(plan.text.items) else null;
        var hash: [8]u8 = undefined;
        if (plan.metadata != null) std.mem.writeInt(u64, &hash, String.textHash(plan.text.items), .big);
        const digest = if (plan.metadata != null) try data(&hash) else null;
        const metadata = if (plan.metadata) |bytes| try data(bytes) else null;
        target.clear();
        // AppKit may reject a representation independently. As in GPUI,
        // still offer the remaining representations, including the text
        // fallback for files. Report the failure to the direct Zig caller.
        var rejected = false;
        if (filenames) |list| target.setFiles(list) catch {
            rejected = true;
        };
        for ([_]?Id{ text, digest, metadata }, [_]Id{ NSPasteboardTypeString, target.text_hash_type, target.metadata_type }) |value, kind| {
            if (value) |bytes| target.setData(bytes, kind) catch {
                rejected = true;
            };
        }
        if (rejected) return error.PasteboardWriteFailed;
    }
};

/// Platform adapter for clipboard.zig. Find always uses default image ranking.
pub const Clipboards = struct {
    allocator: Allocator,
    standard: ?Pasteboard,
    find: ?Pasteboard,
    preferences: Preferences = .{},

    pub fn init(allocator: Allocator) Clipboards {
        return .{ .allocator = allocator, .standard = Pasteboard.general(), .find = Pasteboard.find() };
    }

    pub fn deinit(self: *Clipboards) void {
        if (self.standard) |*board| board.deinit();
        if (self.find) |*board| board.deinit();
        self.preferences.deinit();
        self.* = undefined;
    }

    pub fn setClipboardImagePreferences(self: *Clipboards, preferences: Preferences) void {
        const copy = preferences.clone();
        self.preferences.deinit();
        self.preferences = copy;
    }

    fn get(self: *const Clipboards, kind: clipboard.ClipboardKind) ?*const Pasteboard {
        return switch (kind) {
            .standard => if (self.standard) |*board| board else null,
            .find => if (self.find) |*board| board else null,
        };
    }

    pub fn readClipboard(self: *const Clipboards, kind: clipboard.ClipboardKind) ?Item {
        const board = self.get(kind) orelse return null;
        return board.read(self.allocator, if (kind == .standard) &self.preferences else &.{}) catch |err| {
            std.log.warn("Could not read pasteboard ({s})", .{@errorName(err)});
            return null;
        };
    }

    /// Moves the item even if the board is unavailable.
    pub fn writeClipboard(self: *const Clipboards, kind: clipboard.ClipboardKind, item: Item) void {
        var owned = item;
        defer owned.deinit();
        const board = self.get(kind) orelse return;
        board.write(self.allocator, &owned) catch |err| {
            if (err != error.InvalidPath) std.log.warn("Could not write pasteboard ({s})", .{@errorName(err)});
        };
    }
};

test "pasteboard metadata requires the exact big-endian hash and valid UTF-8" {
    var hash: [8]u8 = undefined;
    std.mem.writeInt(u64, &hash, String.textHash("a\x00�b�"), .big);
    var decoded = try decodeString(testing.allocator, "a\x00\xe1\x80b\xff", &hash, "α\x00β");
    defer decoded.deinit();
    try testing.expectEqualStrings("a\x00�b�", decoded.text());
    try testing.expectEqualStrings("α\x00β", decoded.metadata.?.asStr());
    try testing.expect(validatedMetadata(decoded.text(), &hash, "\xff") == null);
    try testing.expect(validatedMetadata(decoded.text(), hash[0..7], "") == null);
    try testing.expect(validatedMetadata(decoded.text(), &hash, null) == null);
    try testing.expect(validatedMetadata("replacement", &hash, "stale") == null);
    try testing.expectEqualStrings("", validatedMetadata(decoded.text(), &hash, "").?);
}

/// The only native board created in tests. There is no system board fallback.
const Fixture = struct {
    board: Pasteboard,

    fn init() !Fixture {
        const pool = objc.Pool.init();
        defer pool.deinit();
        const raw = send(?Id, objc.class("NSPasteboard"), "pasteboardWithUniqueName", .{}) orelse return error.SkipZigTest;
        errdefer send(void, raw, "releaseGlobally", .{});
        return .{ .board = try Pasteboard.init(raw) };
    }

    fn deinit(self: *Fixture) void {
        const pool = objc.Pool.init();
        defer pool.deinit();
        send(void, self.board.inner, "releaseGlobally", .{});
        self.board.deinit();
    }

    fn expectItem(self: *Fixture, expected: *const Item) !void {
        var actual = try self.board.read(testing.allocator, &.{}) orelse return error.MissingItem;
        defer actual.deinit();
        try testing.expect(expected.eql(actual));
    }
};

test "private pasteboard replaces metadata and retains names across pools" {
    const a = testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const board = &fixture.board;
    try testing.expect(try board.read(a, &.{}) == null);
    const text = "héllo\x00世界 🦀";
    var original = try Item.newStringWithMetadata(a, text, "[3,4]");
    defer original.deinit();
    try board.write(a, &original);
    try fixture.expectItem(&original);
    {
        const pool = objc.Pool.init();
        defer pool.deinit();
        var hash: [8]u8 = undefined;
        std.mem.writeInt(u64, &hash, String.textHash(text), .big);
        try testing.expectEqualSlices(u8, &hash, board.dataForType(board.text_hash_type).?);
        try board.setData(try data("other app"), NSPasteboardTypeString);
        var other = try Item.newString(a, "other app");
        defer other.deinit();
        try fixture.expectItem(&other);
    }
    try board.write(a, &original);
    for ([_][]const u8{ text, "", "replacement" }) |plain| {
        var next = try Item.newString(a, plain);
        defer next.deinit();
        try board.write(a, &next);
        try fixture.expectItem(&next);
    }
    try board.write(a, &.{});
    try testing.expect(try board.read(a, &.{}) == null);
}

test "private pasteboard preserves ordered files and text and rejects invalid paths atomically" {
    const a = testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const names = [_][]const u8{ "/one file.txt", "/資料/two.txt" };
    var files = try clipboard.ExternalPaths.init(a, &names);
    defer files.deinit();
    var text = try String.init(a, "/one file.txt\n/資料/two.txt");
    defer text.deinit();
    var item = try Item.init(a, &.{ .{ .external_paths = files }, .{ .string = text } });
    defer item.deinit();
    try fixture.board.write(a, &item);
    try fixture.expectItem(&item);
    for ([_][]const u8{ "/file-\xff", "/file-\x00ignored" }) |invalid| {
        var bad = try Item.newFiles(a, &.{ "/valid", invalid });
        defer bad.deinit();
        try testing.expectError(error.InvalidPath, fixture.board.write(a, &bad));
        try fixture.expectItem(&item);
    }

    const pool = objc.Pool.init();
    defer pool.deinit();
    const list = try objc.array(&.{ try objc.string(names[0]), try data("ignore non-string"), try objc.string(names[1]) });
    // AppKit standardizes each filename asynchronously and requires all
    // entries to be strings. Exercise malformed input at the reader boundary.
    var parsed = (try Pasteboard.readPaths(a, list)) orelse return error.MissingPaths;
    defer parsed.deinit();
    try testing.expectEqual(names.len, parsed.paths().len);
    for (names, parsed.paths()) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "private pasteboard ranks images, handles arbitrary binary data and prefers plain text" {
    const a = testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const pool = objc.Pool.init();
    defer pool.deinit();
    const board = &fixture.board;
    var pref = try Preferences.init(a, &.{.TIFF});
    defer pref.deinit();
    const png = try objc.string("public.png");
    const tiff = try objc.string("public.tiff");
    _ = send(isize, board.inner, "declareTypes:owner:", .{ try objc.array(&.{ png, tiff }), objc.nil });
    try board.setData(try data("\x00\xffpng"), png);
    for ([_]?[]const u8{ null, "", "\xff\x00tiff" }) |value| {
        if (value) |bytes| try board.setData(try data(bytes), tiff);
        var result = try board.read(a, &pref) orelse return error.MissingImage;
        defer result.deinit();
        const image = &result.entries()[0].image;
        const preferred = value != null and value.?.len != 0;
        try testing.expect(image.formatRef().eql(if (preferred) .TIFF else .PNG));
        try testing.expectEqualSlices(u8, if (preferred) value.? else "\x00\xffpng", image.bytes());
    }
    _ = send(isize, board.inner, "addTypes:owner:", .{ try objc.array(&.{NSPasteboardTypeString}), objc.nil });
    try board.setData(try data("preferred"), NSPasteboardTypeString);
    var result = try board.read(a, &pref) orelse return error.MissingItem;
    defer result.deinit();
    try testing.expectEqualStrings("preferred", result.entries()[0].string.text());
    for ([_][]const u8{ "image/png", "image/heic", "image/x-gpui-test-raster+binary" }) |mime| {
        var format = (try Format.init(a, mime)).?;
        defer format.deinit();
        var image = try Image.init(a, format, "\x00\xff\x01\x02");
        defer image.deinit();
        var item = try Item.newImage(a, &image);
        defer item.deinit();
        try board.write(a, &item);
        try fixture.expectItem(&item);
        if (std.mem.eql(u8, mime, "image/heic"))
            try testing.expectEqualSlices(u8, image.bytes(), board.dataForType(try objc.string("public.heic")).?);
        if (std.mem.startsWith(u8, mime, "image/x-"))
            try testing.expect(std.mem.startsWith(u8, objc.utf8(try pasteboardTypeForImage(a, &format)).?, private_prefix));
    }
}

test "pasteboard synthetic Foundation values preserve UTF-8, type identifiers and binary buffers across pools" {
    const pool = objc.Pool.init();
    defer pool.deinit();
    const a = testing.allocator;
    const sample = "à\x00資料🦀";
    const string = try objc.string(sample);
    try testing.expectEqualStrings(sample, objc.utf8(string).?);
    const array = try objc.array(&.{string});
    try testing.expectEqual(@as(usize, 1), send(usize, array, "count", .{}));
    try testing.expect(objc.flag(array, "containsObject:", .{string}));
    const bytes = try data("\x00\xff");
    try testing.expectEqualSlices(u8, "\x00\xff", send([*]const u8, bytes, "bytes", .{})[0..2]);
    for (image_types) |mapping| {
        const kind = try pasteboardTypeForImage(a, &mapping.format);
        try testing.expectEqualStrings(mapping.identifier, objc.utf8(kind).?);
        var result = (try imageFormatForType(a, kind)).?;
        defer result.deinit();
        try testing.expect(mapping.format.eql(result));
    }
}

test "pasteboard private image MIME rejects malformed identifiers and round trips randomized subtypes" {
    const a = testing.allocator;
    for ([_][]const u8{ "", "0", "zz", "ff", "746578742f706c61696e", "696d6167652f782fff", "696d6167652f783bff" }) |bad| {
        try testing.expect(try privateFormat(a, bad) == null);
    }
    var prng = std.Random.DefaultPrng.init(0xa97c11);
    const r = prng.random();
    for (0..200) |_| {
        var buf: [127]u8 = undefined;
        const subtype = buf[0..r.intRangeAtMost(usize, 1, 127)];
        for (subtype) |*byte| byte.* = r.intRangeAtMost(u8, 'a', 'z');
        const mime = try std.fmt.allocPrint(a, "image/{s}", .{subtype});
        defer a.free(mime);
        const encoded = try std.fmt.allocPrint(a, "{x}", .{mime});
        defer a.free(encoded);
        var decoded = (try privateFormat(a, encoded)).?;
        defer decoded.deinit();
        try testing.expectEqualStrings(mime, decoded.mimeType());
    }
}

fn exerciseWritePlan(a: Allocator) !void {
    var files = try clipboard.ExternalPaths.init(a, &.{ "/a", "/space here" });
    defer files.deinit();
    var suffix = try clipboard.ExternalPaths.init(a, &.{"/b"});
    defer suffix.deinit();
    var first = try String.init(a, "line 1\x00");
    defer first.deinit();
    var second = try String.initWithOptions(a, "afternoon", .{ .metadata = "first metadata to keep across a move" });
    defer second.deinit();
    var third = try String.initWithOptions(a, " 世界", .{ .metadata = "discarded" });
    defer third.deinit();
    var image = try Image.init(a, .PNG, "\xff\x00");
    defer image.deinit();
    const entries = [_]Entry{
        .{ .image = image },   .{ .string = first }, .{ .external_paths = files },
        .{ .string = second }, .{ .string = third }, .{ .external_paths = suffix },
    };
    var plan = try WritePlan.init(a, &entries);
    defer plan.deinit(a);
    try testing.expect(plan.image == null and plan.has_text);
    try testing.expectEqualStrings("line 1\x00afternoon 世界", plan.text.items);
    try testing.expectEqualStrings(second.metadata.?.asStr(), plan.metadata.?);
    try testing.expectEqual(@as(usize, 3), plan.paths.items.len);
    try testing.expectEqualStrings("/b", plan.paths.items[2]);
    var single = try WritePlan.init(a, entries[0..1]);
    defer single.deinit(a);
    try testing.expect(single.image.?.eql(image));
    var empty = try WritePlan.init(a, &.{.{ .string = .{} }});
    defer empty.deinit(a);
    try testing.expect(empty.has_text and empty.text.items.len == 0);
    var recovered = try decodeString(a, "a very long invalid string \xf0\x80", null, null);
    defer recovered.deinit();
    try testing.expectEqualStrings("a very long invalid string ��", recovered.text());
}

test "pasteboard mixed item staging validates every path, joins strings and unwinds allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseWritePlan, .{});
    for ([_][]const u8{ "/bad\x00suffix", "/bad\xff" }) |path| {
        var files = try clipboard.ExternalPaths.init(testing.allocator, &.{ "/ok", path });
        defer files.deinit();
        try testing.expectError(error.InvalidPath, WritePlan.init(testing.allocator, &.{.{ .external_paths = files }}));
    }
}

test "pasteboard image candidates skip missing and empty data and preserve equal ranks" {
    const Source = struct {
        fn dataForType(_: @This(), kind: Id) ?[]const u8 {
            const bytes: *const ?[]const u8 = @ptrCast(@alignCast(kind));
            return bytes.*;
        }
    };
    var values = [_]?[]const u8{ "earlier\x00\xff", "later", "", null };
    var candidates: [values.len]Candidate = undefined;
    for (&candidates, &values, 0..) |*candidate, *bytes, i| {
        candidate.* = .{ .kind = bytes, .rank = if (i < 2) 2 else 0, .format = image_types[i].format };
    }
    var item = (try selectImage(testing.allocator, Source{}, &candidates)).?;
    defer item.deinit();
    try testing.expect(item.entries()[0].image.formatRef().eql(.PNG));
    try testing.expectEqualSlices(u8, values[0].?, item.entries()[0].image.bytes());
    values[3] = "now available";
    var better = (try selectImage(testing.allocator, Source{}, &candidates)).?;
    defer better.deinit();
    try testing.expect(better.entries()[0].image.formatRef().eql(.GIF));
    values = @splat(null);
    try testing.expect(try selectImage(testing.allocator, Source{}, &candidates) == null);
}

// Pool-local Foundation values only. Exercise the complete representation
// conversion even on hosts with no pasteboard server. No NSPasteboard object
// is created by these tests.
const SyntheticData = struct {
    text_hash_type: Id,
    metadata_type: Id,
    files: ?Id = null,
    reject_files: bool = false,
    kinds: [8]Id = undefined,
    values: [8]Id = undefined,
    len: usize = 0,

    fn init() !SyntheticData {
        return .{ .text_hash_type = try objc.string("dev.gpui.text-hash"), .metadata_type = try objc.string("dev.gpui.metadata") };
    }

    fn clear(self: *SyntheticData) void {
        self.files = null;
        self.len = 0;
    }

    fn fileList(self: *SyntheticData) ?Id {
        return self.files;
    }

    fn setFiles(self: *SyntheticData, list: Id) !void {
        if (self.reject_files) return error.PasteboardWriteFailed;
        self.files = list;
    }

    fn types(self: *SyntheticData) !?Id {
        return try objc.array(self.kinds[0..self.len]);
    }

    fn index(self: *SyntheticData, kind: Id) ?usize {
        for (self.kinds[0..self.len], 0..) |name, i| {
            if (objc.flag(name, "isEqualToString:", .{kind})) return i;
        }
        return null;
    }

    fn dataForType(self: *SyntheticData, kind: Id) ?[]const u8 {
        return dataBytes(self.values[self.index(kind) orelse return null]);
    }

    fn setData(self: *SyntheticData, value: Id, kind: Id) !void {
        const i = self.index(kind) orelse self.len;
        if (i == self.len) self.len += 1;
        self.kinds[i] = kind;
        self.values[i] = value;
    }
};

fn exerciseRepresentations(a: Allocator) !void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    var source = try SyntheticData.init();
    try testing.expect(try Pasteboard.readFrom(&source, a, &.{}) == null);
    const paths = [_][]const u8{ "/a b", "/資料.txt" };
    var files = try clipboard.ExternalPaths.init(a, &paths);
    defer files.deinit();
    var text = try String.initWithOptions(a, "a\x00 very long piece of UTF-8 text 資料", .{ .metadata = "a very long piece of metadata \x00" });
    defer text.deinit();
    var mixed = try Item.init(a, &.{ .{ .external_paths = files }, .{ .string = text } });
    defer mixed.deinit();
    try Pasteboard.writeTo(&source, a, &mixed);
    try source.setData(try data("ignored image"), try objc.string("public.png"));
    var actual = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer actual.deinit();
    try testing.expect(mixed.eql(actual));

    // A malformed list or non-string member must never be sent UTF8String.
    source.files = try objc.array(&.{ try objc.string(paths[0]), try data("not a path"), try objc.string(paths[1]) });
    var filtered = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer filtered.deinit();
    try testing.expect(mixed.eql(filtered));
    source.files = try objc.string("not an array");
    try source.setData(try data("new text"), NSPasteboardTypeString);
    var replacement = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer replacement.deinit();
    try testing.expectEqual(@as(usize, 1), replacement.entries().len);
    try testing.expectEqualStrings("new text", replacement.entries()[0].string.text());
    try testing.expect(replacement.metadata() == null);

    var image = try Image.fromBytes(a, .PNG, "\xff\x00png\x00");
    defer image.deinit();
    var picture = try Item.newImage(a, &image);
    defer picture.deinit();
    try Pasteboard.writeTo(&source, a, &picture);
    var result = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer result.deinit();
    try testing.expect(picture.eql(result));
    const tiff = try objc.string("public.tiff");
    var pref = try Preferences.init(a, &.{.TIFF});
    defer pref.deinit();
    try source.setData(try data(""), tiff);
    var fallback = (try Pasteboard.readFrom(&source, a, &pref)).?;
    defer fallback.deinit();
    try testing.expect(picture.eql(fallback));
    try source.setData(try data("tiff"), tiff);
    var preferred = (try Pasteboard.readFrom(&source, a, &pref)).?;
    defer preferred.deinit();
    try testing.expectEqualSlices(u8, "tiff", preferred.entries()[0].image.bytes());
    try testing.expect(preferred.entries()[0].image.formatRef().eql(.TIFF));
    var only_files = try Item.newFiles(a, &paths);
    defer only_files.deinit();
    try Pasteboard.writeTo(&source, a, &only_files);
    var paths_result = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer paths_result.deinit();
    try testing.expect(only_files.eql(paths_result));
    var empty = try Item.newString(a, "");
    defer empty.deinit();
    try Pasteboard.writeTo(&source, a, &empty);
    var empty_result = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer empty_result.deinit();
    try testing.expect(empty_result.eql(empty));
}

test "pasteboard synthetic property list, text and binary conversions unwind every allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseRepresentations, .{});
}

test "pasteboard invalid path and staging allocation failure leave previous contents intact" {
    const a = testing.allocator;
    const pool = objc.Pool.init();
    defer pool.deinit();
    var source = try SyntheticData.init();
    var previous = try Item.newStringWithMetadata(a, "previous", "metadata");
    defer previous.deinit();
    try Pasteboard.writeTo(&source, a, &previous);
    for ([_][]const u8{ "/file\x00other", "/file\xff" }) |bad| {
        var item = try Item.newFiles(a, &.{ "/valid", bad });
        defer item.deinit();
        try testing.expectError(error.InvalidPath, Pasteboard.writeTo(&source, a, &item));
    }
    try testing.expectError(error.OutOfMemory, Pasteboard.writeTo(&source, testing.failing_allocator, &previous));
    var untouched = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer untouched.deinit();
    try testing.expect(previous.eql(untouched));
    try Pasteboard.writeTo(&source, a, &.{});
    try testing.expect(try Pasteboard.readFrom(&source, a, &.{}) == null);
    source.reject_files = true;
    var files = try clipboard.ExternalPaths.init(a, &.{"/file"});
    defer files.deinit();
    var mixed = try Item.init(a, &.{ .{ .external_paths = files }, previous.entries()[0] });
    defer mixed.deinit();
    try testing.expectError(error.PasteboardWriteFailed, Pasteboard.writeTo(&source, a, &mixed));
    var fallback = (try Pasteboard.readFrom(&source, a, &.{})).?;
    defer fallback.deinit();
    try testing.expect(previous.eql(fallback));
}
