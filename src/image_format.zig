//! Zig rewrite under Apache-2.0 of crates/gpui/src/image_format.rs and the
//! encoded image in crates/gpui/src/assets/image.rs, zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Formats, preferences and images are immutable handles. Constructors borrow
//! their inputs unless explicitly consuming them. Use clone() for each new
//! owner and deinit() for each owned handle. Allocators must remain alive
//! through final release and support the threads that release the handles.

const std = @import("std");
const Arc = @import("arc_cow.zig").Arc;
const SharedString = @import("shared_string.zig").SharedString;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Canonical MIME type of an encoded image, independent of decoder support.
pub const ImageFormat = struct {
    mime: SharedString,

    pub const PNG = literal("image/png");
    pub const JPEG = literal("image/jpeg");
    pub const WEBP = literal("image/webp");
    pub const GIF = literal("image/gif");
    pub const SVG = literal("image/svg+xml");
    pub const BMP = literal("image/bmp");
    pub const TIFF = literal("image/tiff");
    pub const ICO = literal("image/ico");
    pub const PNM = literal("image/x-portable-anymap");

    // Deprecated spellings retained for compatibility with GPUI 0.4.
    pub const Png = PNG;
    pub const Jpeg = JPEG;
    pub const Webp = WEBP;
    pub const Gif = GIF;
    pub const Svg = SVG;
    pub const Bmp = BMP;
    pub const Tiff = TIFF;
    pub const Ico = ICO;
    pub const Pnm = PNM;

    fn literal(comptime mime: []const u8) ImageFormat {
        return .{ .mime = .newStatic(mime) };
    }

    /// Ignore parameters, trim Unicode whitespace and require a concrete
    /// RFC 6838 restricted name. Invalid media types yield null.
    pub fn fromMimeType(allocator: Allocator, value: []const u8) Allocator.Error!?ImageFormat {
        const essence = trimEssence(std.mem.sliceTo(value, ';')) orelse return null;
        const prefix = "image/";
        if (essence.len <= prefix.len or essence.len > prefix.len + 127 or
            !std.ascii.eqlIgnoreCase(essence[0..prefix.len], prefix)) return null;
        const subtype = essence[prefix.len..];
        if (!std.ascii.isAlphanumeric(subtype[0])) return null;
        for (subtype[1..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$&-^_.+", byte) == null)
                return null;
        }
        var buf: [prefix.len + 127]u8 = undefined;
        const name = std.ascii.lowerString(&buf, essence);
        if (std.mem.eql(u8, name, "image/jpg")) return JPEG;
        if (std.mem.eql(u8, name, "image/tif")) return TIFF;
        if (std.mem.eql(u8, name, "image/x-icon") or std.mem.eql(u8, name, "image/vnd.microsoft.icon")) return ICO;
        for (built_ins) |builtin| if (builtin.mime.eqlStr(name)) return builtin;
        return .{
            .mime = SharedString.init(allocator, name) catch |err| switch (err) {
                error.InvalidUtf8 => unreachable, // Restricted names are ASCII.
                error.OutOfMemory => return error.OutOfMemory,
            },
        };
    }

    pub const init = fromMimeType;

    /// Borrow the canonical MIME type without parameters.
    pub fn mimeType(self: *const ImageFormat) []const u8 {
        return self.mime.asStr();
    }

    /// Legacy extension mapping. Applications can choose a suffix from mimeType().
    pub fn extension(self: *const ImageFormat) []const u8 {
        const extensions = [_][]const u8{ "png", "jpg", "webp", "gif", "svg", "bmp", "tiff", "ico", "pnm" };
        for (built_ins, extensions) |builtin, ext| if (self.eql(builtin)) return ext;
        return "bin";
    }

    /// Iterates the built-in formats in GPUI preference order.
    pub fn iter() ImageFormatIter {
        return .{};
    }

    pub fn clone(self: *const ImageFormat) ImageFormat {
        return .{ .mime = self.mime.clone() };
    }

    pub fn deinit(self: *ImageFormat) void {
        self.mime.deinit();
    }

    pub fn eql(self: *const ImageFormat, other: ImageFormat) bool {
        return self.mime.eql(other.mime);
    }

    pub fn hash(self: *const ImageFormat) u64 {
        return self.mime.hash();
    }

    pub const Context = struct {
        pub fn hash(_: @This(), key: ImageFormat) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: ImageFormat, b: ImageFormat) bool {
            return a.eql(b);
        }
    };
};

fn trimEssence(input: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, input, " \t\r\n\x0b\x0c");
    if (s.len == 0 or (s[0] < 128 and s[s.len - 1] < 128)) return s;
    var it = (std.unicode.Utf8View.init(s) catch return null).iterator();
    var start: ?usize = null;
    var end: usize = 0;
    while (it.i < s.len) {
        const index = it.i;
        switch (it.nextCodepoint().?) {
            9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => continue,
            else => {},
        }
        if (start == null) start = index;
        end = it.i;
    }
    return s[start orelse 0 .. end];
}

const built_ins = [_]ImageFormat{
    ImageFormat.PNG, ImageFormat.JPEG, ImageFormat.WEBP, ImageFormat.GIF,
    ImageFormat.SVG, ImageFormat.BMP,  ImageFormat.TIFF, ImageFormat.ICO,
    ImageFormat.PNM,
};

/// Each result is an independent handle backed by a static MIME string.
pub const ImageFormatIter = struct {
    index: usize = 0,

    pub fn next(self: *ImageFormatIter) ?ImageFormat {
        if (self.index == built_ins.len) return null;
        defer self.index += 1;
        return built_ins[self.index];
    }
};

/// Rank multiple representations of one clipboard image. The default value
/// uses the built-ins directly. Equal ranks preserve the source's order.
pub const ClipboardImagePreferences = struct {
    const Formats = Arc([]const ImageFormat);
    ordered: ?Formats = null,

    pub fn default() ClipboardImagePreferences {
        return .{};
    }

    /// Keep the first occurrence of each preference, then every missing built-in.
    pub fn init(allocator: Allocator, preferred: []const ImageFormat) Allocator.Error!ClipboardImagePreferences {
        if (preferred.len == 0) return .{};
        var ordered: std.ArrayList(ImageFormat) = .empty;
        defer ordered.deinit(allocator);
        // The temporary list borrows. Only the final Arc retains the formats.
        for ([_][]const ImageFormat{ preferred, &built_ins }) |group| {
            for (group) |candidate| {
                for (ordered.items) |seen| {
                    if (seen.eql(candidate)) break;
                } else try ordered.append(allocator, candidate);
            }
        }
        return .{ .ordered = try Formats.init(allocator, ordered.items) };
    }

    pub fn clone(self: *const ClipboardImagePreferences) ClipboardImagePreferences {
        return .{ .ordered = if (self.ordered) |list| list.clone() else null };
    }

    pub fn deinit(self: *ClipboardImagePreferences) void {
        if (self.ordered) |*list| list.deinit();
        self.* = .{};
    }

    pub fn formats(self: *const ClipboardImagePreferences) []const ImageFormat {
        return if (self.ordered) |list| list.asRef() else &built_ins;
    }

    /// Lower ranks win. All unlisted formats are eligible at the last rank.
    pub fn rank(self: *const ClipboardImagePreferences, format: ImageFormat) usize {
        const list = self.formats();
        for (list, 0..) |candidate, index| if (candidate.eql(format)) return index;
        return list.len;
    }
};

/// Encoded bytes and their declared format. Clones share immutable binary
/// storage. The cache ID is opaque and equality also checks the full contents.
pub const Image = struct {
    pub const Bytes = Arc([]const u8);

    image_format: ImageFormat,
    data: ?Bytes,
    cache_id: u64,

    /// An empty PNG needs no allocation.
    pub fn empty() Image {
        return make(ImageFormat.PNG, null);
    }

    /// Copy arbitrary binary data. The caller keeps both inputs.
    pub fn fromBytes(allocator: Allocator, declared: ImageFormat, encoded: []const u8) Allocator.Error!Image {
        return make(declared, if (encoded.len == 0) null else try Bytes.init(allocator, encoded));
    }

    pub const init = fromBytes;

    /// Retain a pre-existing byte allocation without copying its payload.
    pub fn fromSharedBytes(declared: ImageFormat, encoded: Bytes) Image {
        return make(declared, encoded.clone());
    }

    fn make(declared: ImageFormat, data: ?Bytes) Image {
        const encoded = if (data) |owner| owner.asRef() else "";
        return .{
            .image_format = declared.clone(),
            .data = data,
            .cache_id = std.hash.Wyhash.hash(declared.hash(), encoded),
        };
    }

    pub fn clone(self: *const Image) Image {
        return .{
            .image_format = self.image_format.clone(),
            .data = if (self.data) |owner| owner.clone() else null,
            .cache_id = self.cache_id,
        };
    }

    pub fn deinit(self: *Image) void {
        if (self.data) |*owner| owner.deinit();
        self.image_format.deinit();
        self.data = null;
    }

    pub fn id(self: *const Image) u64 {
        return self.cache_id;
    }

    pub const hash = id;

    pub fn eql(self: *const Image, other: Image) bool {
        if (self.id() != other.id() or !self.image_format.eql(other.image_format)) return false;
        const a = self.bytes();
        const b = other.bytes();
        return a.len == b.len and (a.ptr == b.ptr or std.mem.eql(u8, a, b));
    }

    pub const Context = struct {
        pub fn hash(_: @This(), key: Image) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: Image, b: Image) bool {
            return a.eql(b);
        }
    };

    /// Returns an independently owned format. Use formatRef() for a borrow.
    pub fn format(self: *const Image) ImageFormat {
        return self.image_format.clone();
    }

    pub fn formatRef(self: *const Image) *const ImageFormat {
        return &self.image_format;
    }

    /// Borrow the encoded bytes until this image is released.
    pub fn bytes(self: *const Image) []const u8 {
        return if (self.data) |owner| owner.asRef() else "";
    }

    /// Supply the default decoder type at integration time to keep this module
    /// independent of concrete codecs. The default decoder is stateless.
    pub fn toImageData(self: *const Image, svg_renderer: anytype, comptime DefaultImageDecoder: type) !Rendered(@TypeOf(svg_renderer.renderSingleFrame(self.bytes(), 1.0))) {
        var decoder: DefaultImageDecoder = .{};
        return self.toImageDataWith(svg_renderer, &decoder);
    }

    /// Both providers return the same owned render handle. renderSingleFrame
    /// returns !Handle and decode returns !?Handle. Providers carry any
    /// allocator they need. A null raster result means unsupported format.
    pub fn toImageDataWith(self: *const Image, svg_renderer: anytype, decoder: anytype) !Rendered(@TypeOf(svg_renderer.renderSingleFrame(self.bytes(), 1.0))) {
        if (self.image_format.eql(ImageFormat.SVG))
            return svg_renderer.renderSingleFrame(self.bytes(), 1.0);
        return try decoder.decode(self.bytes(), self.formatRef(), .{
            .max_image_bytes = 512 * 1024 * 1024,
            .max_frame_bytes = 128 * 1024 * 1024,
        }) orelse error.UnsupportedImageFormat;
    }

    fn Rendered(comptime Result: type) type {
        return @typeInfo(Result).error_union.payload;
    }
};

test "MIME essence, aliases, restricted names and legacy extensions" {
    const cases = [_]struct { []const u8, ImageFormat, []const u8 }{
        .{ " \r\nImAgE/PNG\t; charset=binary", ImageFormat.Png, "png" },
        .{ "image/JPG", ImageFormat.Jpeg, "jpg" },
        .{ "IMAGE/webp", ImageFormat.Webp, "webp" },
        .{ "image/gif", ImageFormat.Gif, "gif" },
        .{ "\u{3000}\timage/svg+xml\u{a0};charset=utf-8", ImageFormat.Svg, "svg" },
        .{ "image/BMP", ImageFormat.Bmp, "bmp" },
        .{ "image/tif", ImageFormat.Tiff, "tiff" },
        .{ "image/x-icon", ImageFormat.Ico, "ico" },
        .{ "image/vnd.microsoft.ICON", ImageFormat.ICO, "ico" },
        .{ "image/x-portable-anymap", ImageFormat.Pnm, "pnm" },
    };
    for (cases) |case| {
        var parsed = (try ImageFormat.fromMimeType(testing.failing_allocator, case[0])).?;
        defer parsed.deinit();
        try testing.expect(parsed.eql(case[1]));
        try testing.expectEqual(case[1].hash(), parsed.hash());
        try testing.expectEqualStrings(case[2], parsed.extension());
    }
    for ([_][]const u8{
        "",             "image",      "text/plain", "image/*",  "image/",   "image/.bad",      "image/a/b",                           "image/a b",
        "image/a\x00b",
        "image/é",
        "image/\xff",   "image /png", "image/ png", "image/!a", "image/a%", "image/a\u{200b}", "image/" ++ @as([128]u8, @splat('a')),
    }) |bad| try testing.expect(try ImageFormat.fromMimeType(testing.failing_allocator, bad) == null);

    var unknown = (try ImageFormat.fromMimeType(testing.allocator, "IMAGE/vnd.Example+Raster; version=1")).?;
    defer unknown.deinit();
    try testing.expectEqualStrings("image/vnd.example+raster", unknown.mimeType());
    try testing.expectEqualStrings("bin", unknown.extension());
    var longest = (try ImageFormat.fromMimeType(testing.allocator, "image/" ++ @as([127]u8, @splat('X')))).?;
    defer longest.deinit();
    try testing.expectEqualStrings("image/" ++ @as([127]u8, @splat('x')), longest.mimeType());
    for (0..128) |i| {
        var sample = "image/a?z".*;
        sample[7] = @intCast(i);
        var result = try ImageFormat.fromMimeType(testing.allocator, &sample);
        defer if (result) |*fmt| fmt.deinit();
        const valid = switch (i) {
            '0'...'9', 'a'...'z', 'A'...'Z', '!', '#', '$', '&', '-', '^', '_', '.', '+', ';' => true,
            else => false,
        };
        try testing.expectEqual(valid, result != null);
    }
}

test "built-ins, default preferences and unlisted ranks" {
    const expected = [_][]const u8{
        "image/png", "image/jpeg", "image/webp", "image/gif",               "image/svg+xml",
        "image/bmp", "image/tiff", "image/ico",  "image/x-portable-anymap",
    };
    var it = ImageFormat.iter();
    var prefs = try ClipboardImagePreferences.init(testing.failing_allocator, &.{});
    defer prefs.deinit();
    const defaults = ClipboardImagePreferences.default();
    try testing.expectEqual(expected.len, defaults.formats().len);
    for (expected, 0..) |mime, i| {
        var fmt = it.next().?;
        defer fmt.deinit();
        try testing.expectEqualStrings(mime, fmt.mimeType());
        try testing.expect(defaults.formats()[i].eql(fmt));
        try testing.expectEqual(i, prefs.rank(fmt));
    }
    try testing.expect(it.next() == null and it.next() == null);

    var jxl = (try ImageFormat.fromMimeType(testing.allocator, "image/jxl")).?;
    defer jxl.deinit();
    var other = (try ImageFormat.fromMimeType(testing.allocator, "image/other")).?;
    defer other.deinit();
    var ordered = try ClipboardImagePreferences.init(testing.allocator, &.{ jxl, ImageFormat.TIFF, jxl, ImageFormat.TIFF });
    defer ordered.deinit();
    try testing.expectEqual(expected.len + 1, ordered.formats().len);
    try testing.expectEqual(0, ordered.rank(jxl));
    try testing.expectEqual(1, ordered.rank(ImageFormat.TIFF));
    try testing.expectEqual(2, ordered.rank(ImageFormat.PNG));
    try testing.expectEqual(ordered.formats().len, ordered.rank(other));
    try testing.expectEqual(defaults.rank(jxl), defaults.rank(other));
}

test "random preference order retains each first occurrence, then missing built-ins" {
    var prng = std.Random.DefaultPrng.init(0x238fac0);
    const random = prng.random();
    var extra = (try ImageFormat.fromMimeType(testing.allocator, "image/vnd.example.unusual")).?;
    defer extra.deinit();
    const choices = built_ins ++ [_]ImageFormat{extra};
    var input: [50]ImageFormat = undefined;
    for (0..250) |_| {
        const preferred = input[0..random.uintLessThan(usize, input.len)];
        for (preferred) |*slot| slot.* = choices[random.uintLessThan(usize, choices.len)];
        var prefs = try ClipboardImagePreferences.init(testing.allocator, preferred);
        defer prefs.deinit();
        var visited: [choices.len]bool = @splat(false);
        var count: usize = 0;
        for ([_][]const ImageFormat{ preferred, &built_ins }) |sequence| {
            for (sequence) |format| {
                const index = ClipboardImagePreferences.default().rank(format);
                if (visited[index]) continue;
                visited[index] = true;
                try testing.expectEqual(count, prefs.rank(format));
                count += 1;
            }
        }
        try testing.expectEqual(count, prefs.formats().len);
    }
}

test "image identity includes both declared format and binary contents" {
    var empty_image = Image.empty();
    defer empty_image.deinit();
    var png = try Image.init(testing.failing_allocator, ImageFormat.PNG, "");
    defer png.deinit();
    try testing.expect(empty_image.eql(png));
    try testing.expect(png.formatRef().eql(ImageFormat.PNG));
    var input = [_]u8{ 1, 0, 0xff };
    var original = try Image.fromBytes(testing.allocator, ImageFormat.PNG, &input);
    var copy = original.clone();
    defer copy.deinit();
    try testing.expect(original.bytes().ptr == copy.bytes().ptr);
    original.deinit();
    var equal = try Image.init(testing.allocator, ImageFormat.PNG, &input);
    defer equal.deinit();
    var other = try Image.init(testing.allocator, ImageFormat.JPEG, &input);
    defer other.deinit();
    input[2] = 3;
    var changed = try Image.init(testing.allocator, ImageFormat.PNG, &input);
    defer changed.deinit();
    try testing.expect(copy.eql(equal));
    try testing.expectEqual(equal.id(), copy.hash());
    try testing.expect(copy.id() != other.id() and copy.id() != changed.id());
    changed.cache_id = copy.id(); // A collision cannot imply equality.
    try testing.expect(!changed.eql(copy));
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0xff }, copy.bytes());
}

fn exerciseImageOwnership(allocator: Allocator) !void {
    const name = "image/vnd.example.very-long-name";
    var format = (try ImageFormat.fromMimeType(allocator, name)).?;
    defer format.deinit();
    var prefs = try ClipboardImagePreferences.init(allocator, &.{ format, ImageFormat.TIFF, format });
    defer prefs.deinit();
    var saved = prefs.clone();
    defer saved.deinit();
    prefs.deinit();
    var owner = try Image.Bytes.init(allocator, "binary\x00\xff");
    var image = Image.fromSharedBytes(format, owner);
    defer image.deinit();
    const same_storage = image.bytes().ptr == owner.asRef().ptr;
    owner.deinit();
    try testing.expect(same_storage);
    var owned_format = image.format();
    defer owned_format.deinit();
    var second = try Image.fromBytes(allocator, format, image.bytes());
    defer second.deinit();
    format.deinit();
    image.deinit();
    try testing.expectEqualStrings(name, owned_format.mimeType());
    try testing.expectEqual(0, saved.rank(owned_format));
    try testing.expectEqualStrings(name, second.formatRef().mimeType());
    try testing.expectEqualStrings("binary\x00\xff", second.bytes());
}

test "custom formats, preferences and shared bytes survive release and every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseImageOwnership, .{});
}

test "declared SVG bypasses raster decoding, raster uses defaults and provider errors propagate" {
    const Renderer = struct {
        calls: usize = 0,
        fn renderSingleFrame(self: *@This(), bytes: []const u8, scale: f32) !u32 {
            self.calls += 1;
            try testing.expectEqual(@as(f32, 1), scale);
            if (!std.mem.eql(u8, bytes, "<svg/>")) return error.MalformedSvg;
            return 10;
        }
    };
    const Decoder = struct {
        const Limits = struct { max_image_bytes: u64, max_frame_bytes: u64 };
        calls: usize = 0,
        fn decode(self: *@This(), bytes: []const u8, declared: ?*const ImageFormat, limits: Limits) !?u32 {
            self.calls += 1;
            try testing.expectEqual(536870912, limits.max_image_bytes);
            try testing.expectEqual(134217728, limits.max_frame_bytes);
            if (declared.?.eql(ImageFormat.GIF)) return error.CorruptRaster;
            if (!declared.?.eql(ImageFormat.JPEG)) return null;
            try testing.expectEqualStrings("encoded", bytes);
            return 20;
        }
    };
    var renderer: Renderer = .{};
    var decoder: Decoder = .{};
    var svg = try Image.init(testing.allocator, ImageFormat.SVG, "<svg/>");
    defer svg.deinit();
    var invalid_svg = try Image.init(testing.allocator, ImageFormat.SVG, "");
    defer invalid_svg.deinit();
    try testing.expectEqual(10, try svg.toImageDataWith(&renderer, &decoder));
    try testing.expectError(error.MalformedSvg, invalid_svg.toImageDataWith(&renderer, &decoder));
    try testing.expectEqual(0, decoder.calls);
    var jpg = try Image.init(testing.allocator, ImageFormat.JPEG, "encoded");
    defer jpg.deinit();
    try testing.expectEqual(20, try jpg.toImageData(&renderer, Decoder));
    try testing.expectEqual(20, try jpg.toImageDataWith(&renderer, &decoder));
    var broken = try Image.init(testing.allocator, ImageFormat.GIF, "");
    defer broken.deinit();
    try testing.expectError(error.CorruptRaster, broken.toImageDataWith(&renderer, &decoder));
    try testing.expectError(error.UnsupportedImageFormat, Image.empty().toImageDataWith(&renderer, &decoder));
    try testing.expectEqual(3, decoder.calls);
    try testing.expectEqual(2, renderer.calls);
}

test "distinct owned MIME and image handles look up the same hash map keys" {
    var name = (try ImageFormat.init(testing.allocator, "image/vnd.example.long-subtype")).?;
    defer name.deinit();
    var alias = (try ImageFormat.init(testing.allocator, "Image/VND.EXAMPLE.Long-Subtype;version=1")).?;
    defer alias.deinit();
    var formats: std.HashMap(ImageFormat, u32, ImageFormat.Context, 80) = .init(testing.allocator);
    defer formats.deinit();
    try formats.put(name, 10);
    try testing.expectEqual(10, formats.get(alias).?);

    var image = try Image.init(testing.allocator, name, "data");
    defer image.deinit();
    var equal = try Image.init(testing.allocator, alias, "data");
    defer equal.deinit();
    var images: std.HashMap(Image, u32, Image.Context, 80) = .init(testing.allocator);
    defer images.deinit();
    try images.put(image, 11);
    try testing.expectEqual(11, images.get(equal).?);
}

test "binary storage and custom format survive concurrent retain and final release" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const mime = "image/vnd.example.threaded-binary";
    const payload = "encoded\x00\xffimage";
    const Worker = struct {
        fn run(value: Image) void {
            var owned = value;
            defer owned.deinit();
            for (0..1500) |_| {
                var copy = owned.clone();
                defer copy.deinit();
                std.debug.assert(std.mem.eql(u8, copy.bytes(), payload));
                std.debug.assert(std.mem.eql(u8, copy.formatRef().mimeType(), mime));
                std.debug.assert(copy.bytes().ptr == owned.bytes().ptr);
            }
        }
    };
    var format = (try ImageFormat.init(testing.allocator, mime)).?;
    defer format.deinit();
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    var image = try Image.init(testing.allocator, format, payload);
    defer image.deinit();
    format.deinit();
    for (&threads) |*thread| {
        var retained = image.clone();
        errdefer retained.deinit();
        thread.* = try .spawn(.{}, Worker.run, .{retained});
        started += 1;
    }
}
