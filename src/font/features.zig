//! OpenType settings and fallback families. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/text_system/{font_features,font_fallbacks}.rs.
//! Constructors borrow immutable slices. clone copies all storage. JSON
//! parsing uses the std.json arena and preserves feature order and repeats.
const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const Writer = std.Io.Writer;
const testing = std.testing;
const log = std.log.scoped(.gpui_font);
// GPUI reports rejected settings as errors. Zig's test runner treats any
// error-level log as a failed test, including the deliberately invalid fixtures.
const reportInvalidSetting = if (@import("builtin").is_test) log.warn else log.err;

/// Format the offending input when parse returns error.InvalidFontFeatureTag.
pub const InvalidFontFeatureTag = struct {
    input: []const u8,

    pub fn format(self: InvalidFontFeatureTag, writer: *Writer) Writer.Error!void {
        try writer.print("\"{f}\" is not an OpenType feature tag of four ASCII letters or digits", .{std.zig.fmtString(self.input)});
    }
};

/// Construct through init, parse, or expectValid to enforce the ASCII invariant.
pub const FontFeatureTag = struct {
    bytes: [4]u8,

    pub const CALT = expectValid("calt".*);

    pub fn init(bytes: [4]u8) ?FontFeatureTag {
        for (bytes) |byte| if (!std.ascii.isAlphanumeric(byte)) return null;
        return .{ .bytes = bytes };
    }

    pub fn expectValid(comptime bytes: [4]u8) FontFeatureTag {
        return comptime init(bytes) orelse @compileError("an OpenType feature tag is four ASCII letters or digits");
    }

    pub fn parse(input: []const u8) error{InvalidFontFeatureTag}!FontFeatureTag {
        if (input.len != 4) return error.InvalidFontFeatureTag;
        return init(input[0..4].*) orelse error.InvalidFontFeatureTag;
    }

    pub fn toBytes(self: FontFeatureTag) [4]u8 {
        return self.bytes;
    }

    pub fn asStr(self: *const FontFeatureTag) []const u8 {
        return &self.bytes;
    }

    pub fn eql(self: FontFeatureTag, other: FontFeatureTag) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }

    pub fn cmp(self: FontFeatureTag, other: FontFeatureTag) std.math.Order {
        return std.mem.order(u8, &self.bytes, &other.bytes);
    }

    pub fn hash(self: FontFeatureTag) u64 {
        return std.hash.Wyhash.hash(0, &self.bytes);
    }

    pub fn format(self: FontFeatureTag, writer: *Writer) Writer.Error!void {
        try writer.writeAll(&self.bytes);
    }
};

pub const FontFeature = struct {
    tag: FontFeatureTag,
    value: u32,
};

/// A shared empty slice makes the default style allocation-free.
pub const FontFeatures = struct {
    items: []const FontFeature = &.{},

    pub const json_schema =
        \\{"type":"object","patternProperties":{"[0-9a-zA-Z]{4}$":{"type":["boolean","integer"],"minimum":0,"multipleOf":1}},"additionalProperties":false}
    ;

    pub fn init(features: []const FontFeature) FontFeatures {
        return .{ .items = features };
    }

    pub fn clone(self: FontFeatures, allocator: Allocator) Allocator.Error!FontFeatures {
        return .init(try allocator.dupe(FontFeature, self.items));
    }

    pub fn deinit(self: *FontFeatures, allocator: Allocator) void {
        allocator.free(self.items);
        self.* = .{};
    }

    /// Disable contextual alternates, as used by programming fonts.
    pub fn disableLigatures() FontFeatures {
        return .init(&.{.{ .tag = .CALT, .value = 0 }});
    }

    pub fn tagValueList(self: FontFeatures) []const FontFeature {
        return self.items;
    }

    /// The first calt value wins. Only 1 is enabled.
    pub fn isCaltEnabled(self: FontFeatures) ?bool {
        for (self.items) |feature| {
            if (feature.tag.eql(.CALT)) return feature.value == 1;
        }
        return null;
    }

    pub fn eql(self: FontFeatures, other: FontFeatures) bool {
        if (self.items.len != other.items.len) return false;
        for (self.items, other.items) |a, b| {
            if (!a.tag.eql(b.tag) or a.value != b.value) return false;
        }
        return true;
    }

    pub fn hash(self: FontFeatures) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (self.items) |feature| {
            hasher.update(&feature.tag.bytes);
            hasher.update(std.mem.asBytes(&feature.value));
        }
        return hasher.final();
    }

    pub fn format(self: FontFeatures, writer: *Writer) Writer.Error!void {
        try writer.writeAll("FontFeatures");
        for (self.items, 0..) |feature, i| {
            try writer.writeAll(if (i == 0) " { " else ", ");
            try writer.print("{f}: {d}", .{ feature.tag, feature.value });
        }
        if (self.items.len != 0) try writer.writeAll(" }");
    }

    pub fn jsonStringify(self: FontFeatures, out: *json.Stringify) json.Stringify.Error!void {
        try out.beginObject();
        for (self.items) |feature| {
            try out.objectField(&feature.tag.bytes);
            try out.write(feature.value);
        }
        try out.endObject();
    }

    fn numberValue(bytes: []const u8) !?u32 {
        // serde_json::Number::as_u64 rejects fractional, negative and exponent
        // forms, including -0. The subsequent u64 to u32 cast keeps low bits.
        if (bytes.len != 0 and std.ascii.isDigit(bytes[0])) {
            if (std.fmt.parseInt(u64, bytes, 10)) |int| return @truncate(int) else |_| {}
        }
        // Out-of-range JSON numbers fail decoding before tag validation.
        const number = std.fmt.parseFloat(f64, bytes) catch return error.InvalidNumber;
        if (!std.math.isFinite(number)) return error.InvalidNumber;
        return null;
    }

    fn append(list: *std.ArrayList(FontFeature), allocator: Allocator, key: []const u8, value: json.Value) !void {
        const number: ?u32 = switch (value) {
            .null => null,
            .bool => |v| @intFromBool(v),
            .integer => |v| if (v < 0) null else @truncate(@as(u64, @intCast(v))),
            .number_string => |v| try numberValue(v),
            .float => |v| if (std.math.isFinite(v)) null else return error.InvalidNumber,
            else => return error.UnexpectedToken,
        };
        const tag = FontFeatureTag.parse(key) catch {
            reportInvalidSetting("Incorrect font feature tag: {f}", .{InvalidFontFeatureTag{ .input = key }});
            return;
        };
        if (value == .null) return;
        try list.append(allocator, .{ .tag = tag, .value = number orelse {
            reportInvalidSetting("Incorrect font feature value {f} for feature tag {f}", .{ json.fmt(value, .{}), tag });
            return;
        } });
    }

    /// Parse tokens directly because a JSON object map would lose duplicate tags.
    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!FontFeatures {
        if (try source.next() != .object_begin) return error.UnexpectedToken;
        var list: std.ArrayList(FontFeature) = .empty;
        errdefer list.deinit(allocator);
        while (true) {
            // A streaming reader may reuse its key buffer while reading the value.
            const key_alloc: json.AllocWhen = if (@TypeOf(source.*) == json.Scanner) .alloc_if_needed else .alloc_always;
            const key_token = try source.nextAllocMax(allocator, key_alloc, options.max_value_len.?);
            defer if (key_token == .allocated_string) allocator.free(key_token.allocated_string);
            const key = switch (key_token) {
                .object_end => break,
                inline .string, .allocated_string => |s| s,
                else => return error.UnexpectedToken,
            };
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
            defer switch (token) {
                inline .allocated_number, .allocated_string => |bytes| allocator.free(bytes),
                else => {},
            };
            const value: json.Value = switch (token) {
                .null => .null,
                .true, .false => .{ .bool = token == .true },
                inline .number, .allocated_number => |s| .{ .number_string = s },
                else => return error.UnexpectedToken,
            };
            try append(&list, allocator, key, value);
        }
        return .init(try list.toOwnedSlice(allocator));
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, _: json.ParseOptions) json.ParseFromValueError!FontFeatures {
        if (source != .object) return error.UnexpectedToken;
        var list: std.ArrayList(FontFeature) = .empty;
        errdefer list.deinit(allocator);
        var it = source.object.iterator();
        while (it.next()) |entry| try append(&list, allocator, entry.key_ptr.*, entry.value_ptr.*);
        return .init(try list.toOwnedSlice(allocator));
    }
};

/// Ordered fallback families. An empty list and absent Font.fallbacks are distinct.
pub const FontFallbacks = struct {
    families: []const []const u8 = &.{},

    pub const json_schema =
        \\{"type":"array","items":{"type":"string"}}
    ;

    pub fn fromFonts(fonts: []const []const u8) FontFallbacks {
        return .{ .families = fonts };
    }

    pub fn fallbackList(self: FontFallbacks) []const []const u8 {
        return self.families;
    }

    pub fn clone(self: FontFallbacks, allocator: Allocator) Allocator.Error!FontFallbacks {
        const families = try allocator.alloc([]const u8, self.families.len);
        errdefer allocator.free(families);
        for (self.families, 0..) |family, i| {
            families[i] = allocator.dupe(u8, family) catch |err| {
                for (families[0..i]) |copy| allocator.free(copy);
                return err;
            };
        }
        return .fromFonts(families);
    }

    pub fn deinit(self: *FontFallbacks, allocator: Allocator) void {
        for (self.families) |family| allocator.free(family);
        allocator.free(self.families);
        self.* = .{};
    }

    pub fn eql(self: FontFallbacks, other: FontFallbacks) bool {
        if (self.families.len != other.families.len) return false;
        for (self.families, other.families) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }

    pub fn hash(self: FontFallbacks) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (self.families) |family| {
            std.hash.autoHash(&hasher, family.len);
            hasher.update(family);
        }
        return hasher.final();
    }

    pub fn jsonStringify(self: FontFallbacks, out: *json.Stringify) json.Stringify.Error!void {
        try out.write(self.families);
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!FontFallbacks {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(allocator);
        while (try source.peekNextTokenType() == .string) {
            try list.append(allocator, try json.innerParse([]const u8, allocator, source, options));
        }
        if (try source.next() != .array_end) return error.UnexpectedToken;
        return .fromFonts(try list.toOwnedSlice(allocator));
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!FontFallbacks {
        if (source != .array) return error.UnexpectedToken;
        for (source.array.items) |item| if (item != .string) return error.UnexpectedToken;
        return .fromFonts(try json.innerParseFromValue([]const []const u8, allocator, source, options));
    }
};

test "feature tags accept exactly four ASCII letters or digits" {
    const tag = try FontFeatureTag.parse("ss01");
    try testing.expect(tag.eql(.expectValid("ss01".*)));
    try testing.expectEqualStrings("ss01", tag.asStr());
    try testing.expectEqualStrings("ss01", &tag.toBytes());
    try testing.expectEqual(.gt, tag.cmp(.CALT));
    try testing.expectEqual(tag.hash(), FontFeatureTag.init("ss01".*).?.hash());
    for ([_][]const u8{ "", "cal", "calt ", "cal-", "caltt", "caé" }) |invalid| {
        try testing.expectError(error.InvalidFontFeatureTag, FontFeatureTag.parse(invalid));
    }
    try testing.expectEqual(null, (FontFeatures{}).isCaltEnabled());
    try testing.expectEqual(false, FontFeatures.disableLigatures().isCaltEnabled().?);
}

test "feature settings preserve order, repetitions, coercion, and u64 truncation" {
    // Invalid tags and values below intentionally trigger diagnostics.
    const previous_level = std.testing.log_level;
    defer std.testing.log_level = previous_level;
    std.testing.log_level = .err;
    const input =
        \\{"calt":false,"cal-":true,"ss01":2,"calt":true,"ss02":null,"ss03":-1,"ss04":1.25,"ss05":1e0,"ss06":4294967297,"ss07":18446744073709551615,"ss08":18446744073709551616}
    ;
    const a = testing.allocator;
    const parsed = try json.parseFromSlice(FontFeatures, a, input, .{});
    defer parsed.deinit();
    try testing.expectEqual(5, parsed.value.tagValueList().len);
    try testing.expectEqual(false, parsed.value.isCaltEnabled().?);
    const output = try json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(output);
    try testing.expectEqualStrings(
        \\{"calt":0,"ss01":2,"calt":1,"ss06":1,"ss07":4294967295}
    , output);
    try testing.expectError(error.UnexpectedToken, json.parseFromSlice(FontFeatures, a,
        \\{"cal-":"yes"}
    , .{}));
    try testing.expectError(error.UnexpectedToken, json.parseFromSlice(FontFeatures, a, "[]", .{}));
}

test "fallbacks and features decode from JSON values and streams" {
    const Config = struct { features: FontFeatures, fallbacks: FontFallbacks };
    const input =
        \\{"features":{"calt":1,"ss01":0},"fallbacks":["Helvetica","漢字","Arial","Arial"]}
    ;
    const a = testing.allocator;
    const streamed = try json.parseFromSlice(Config, a, input, .{});
    defer streamed.deinit();
    const value = try json.parseFromSlice(json.Value, a, input, .{});
    defer value.deinit();
    const parsed = try json.parseFromValue(Config, a, value.value, .{});
    defer parsed.deinit();
    try testing.expect(streamed.value.features.eql(parsed.value.features));
    try testing.expect(streamed.value.fallbacks.eql(parsed.value.fallbacks));
    try testing.expectEqualStrings("漢字", parsed.value.fallbacks.fallbackList()[1]);
    try testing.expect(parsed.value.features.isCaltEnabled().?);
    const output = try json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(output);
    try testing.expectEqualStrings(input, output);
    try testing.expectError(error.UnexpectedToken, json.parseFromSlice(FontFallbacks, a, "[[65]]", .{}));
}

test "streamed keys survive reader refills, escaped tags and long numbers" {
    const a = testing.allocator;
    const input =
        \\{"calt":4294967297,"ss0\u0031":3,"kern":false}
    ;
    var reader: std.Io.Reader = .fixed(input);
    var buffer: [8]u8 = undefined;
    var limited = reader.limited(.limited(input.len), &buffer);
    var source = json.Reader.init(a, &limited.interface);
    defer source.deinit();
    const parsed = try json.parseFromTokenSource(FontFeatures, a, &source, .{});
    defer parsed.deinit();
    try testing.expectEqual(3, parsed.value.items.len);
    try testing.expect(parsed.value.isCaltEnabled().?);
    try testing.expect(parsed.value.items[1].tag.eql(.expectValid("ss01".*)));
    try testing.expectEqual(3, parsed.value.items[1].value);
    try testing.expectError(error.InvalidNumber, json.parseFromSlice(FontFeatures, a,
        \\{"calt":1e999}
    , .{}));
}
