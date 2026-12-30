//! Helpers for preserving GPUI's serde field spellings while presenting
//! idiomatic Zig names. The wire names follow declaration order.
const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const records = @import("../geometry/json.zig");

/// The two debug flags are the last properties of StyleRefinement.
/// Rust excludes them from both the wire format and schema in release.
pub fn fieldCount(comptime T: type) usize {
    const names = @typeInfo(T).@"struct".field_names;
    if (@import("builtin").mode == .debug or !@hasField(T, "debug_below")) return names.len;
    if (!std.mem.eql(u8, names[names.len - 2], "debug") or !std.mem.eql(u8, names[names.len - 1], "debug_below"))
        @compileError("review the style wire fields after moving debug flags");
    return names.len - 2;
}

pub const String = records.Scalar([]const u8);

fn wireType(comptime T: type) type {
    if (T == []const u8) return String;
    return switch (@typeInfo(T)) {
        .int, .float => records.Scalar(T),
        .optional => |opt| ?wireType(opt.child),
        else => T,
    };
}

/// Use required fields for concrete records and empty defaults for sparse
/// patches. Leave nested codecs in charge of enums, lengths and paint data.
pub fn Record(comptime T: type, comptime sparse: bool) type {
    const fields = @typeInfo(T).@"struct";
    const n = fieldCount(T);
    const names = fields.field_names[0..n];
    const Wire = blk: {
        var types: [n]type = undefined;
        var attrs: [n]std.lang.Type.Struct.FieldAttributes = @splat(.{});
        for (names, 0..) |name, i| {
            const F = wireType(@FieldType(T, name));
            types[i] = F;
            if (sparse) {
                const empty: F = if (@typeInfo(F) == .optional) null else .{};
                attrs[i].default_value_ptr = &empty;
            }
        }
        break :blk @Struct(.auto, null, names, &types, &attrs);
    };
    return struct {
        fn decode(wire: Wire) T {
            var result: T = if (sparse) .{} else undefined;
            inline for (names) |name| {
                const F = @FieldType(T, name);
                const data = @field(wire, name);
                @field(result, name) = if (F == @TypeOf(data))
                    data
                else if (@typeInfo(F) == .optional)
                    if (data) |payload| payload.value else null
                else
                    data.value;
            }
            return result;
        }

        pub fn parse(a: Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!T {
            var opts = options;
            opts.ignore_unknown_fields = true;
            return decode(try json.innerParse(Wire, a, source, opts));
        }

        pub fn fromValue(a: Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!T {
            var opts = options;
            opts.ignore_unknown_fields = true;
            return decode(try json.innerParseFromValue(Wire, a, source, opts));
        }
    };
}

pub fn Enum(comptime T: type, comptime names: []const []const u8) type {
    if (names.len != @typeInfo(T).@"enum".field_names.len) @compileError("incorrect number of enum names");
    return struct {
        pub const schema = blk: {
            var result: []const u8 = "{\"type\":\"string\",\"enum\":[";
            for (names, 0..) |name, i| result = result ++ (if (i == 0) "" else ",") ++ "\"" ++ name ++ "\"";
            break :blk result ++ "]}";
        };

        fn decode(name: []const u8) !T {
            for (names, 0..) |item, i| if (std.mem.eql(u8, item, name)) return @fromBackingInt(@intCast(i));
            return error.InvalidEnumTag;
        }

        pub fn stringify(self: T, out: *json.Stringify) !void {
            try out.write(names[@backingInt(self)]);
        }

        pub fn parse(allocator: Allocator, source: anytype, options: json.ParseOptions) !T {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            return decode(try json.innerParse([]const u8, allocator, source, options));
        }

        pub fn fromValue(_: Allocator, source: json.Value, _: json.ParseOptions) !T {
            if (source != .string) return error.UnexpectedToken;
            return decode(source.string);
        }
    };
}

/// Externally tagged data variants. Payloads refer to the source or the
/// std.json arena, just as the containing style does.
pub fn Tagged(comptime T: type, comptime Wire: type) type {
    return struct {
        const keys = @typeInfo(T).@"union".field_names;
        const tags = @typeInfo(Wire).@"union".field_names;

        pub const schema = blk: {
            var result: []const u8 = "{\"oneOf\":[";
            for (tags, @typeInfo(Wire).@"union".field_types, 0..) |tag, Payload, i| {
                if (i != 0) result = result ++ ",";
                result = result ++ "{\"type\":\"object\",\"additionalProperties\":false,\"required\":[\"" ++ tag ++ "\"],\"properties\":{\"" ++ tag ++ "\":" ++ fieldSchema(Payload) ++ "}}";
            }
            break :blk result ++ "]}";
        };

        fn decode(value: Wire) T {
            inline for (keys, tags) |key, tag| {
                if (value == @field(std.meta.Tag(Wire), tag)) {
                    const payload = @field(value, tag);
                    return @unionInit(T, key, if (@TypeOf(payload) == String) payload.value else payload);
                }
            }
            unreachable;
        }

        pub fn stringify(self: T, out: *json.Stringify) !void {
            inline for (keys, tags) |key, tag| {
                if (self == @field(std.meta.Tag(T), key)) {
                    const payload = @field(self, key);
                    return out.write(@unionInit(Wire, tag, if (@FieldType(Wire, tag) == String) String{ .value = payload } else payload));
                }
            }
            unreachable;
        }

        pub fn parse(allocator: Allocator, source: anytype, options: json.ParseOptions) !T {
            return decode(try json.innerParse(Wire, allocator, source, options));
        }

        pub fn fromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !T {
            return decode(try json.innerParseFromValue(Wire, allocator, source, options));
        }
    };
}

fn fieldSchema(comptime T: type) []const u8 {
    if (T == []const u8) return "{\"type\":\"string\"}";
    return switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .slice) "{\"type\":\"array\",\"items\":" ++ fieldSchema(p.child) ++ "}" else "{}",
        .optional => |p| "{\"anyOf\":[" ++ fieldSchema(p.child) ++ ",{\"type\":\"null\"}]}",
        else => records.schema(T),
    };
}

pub fn patchSchema(comptime T: type) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var result: []const u8 = "{\"type\":\"object\",\"properties\":{";
    const info = @typeInfo(T).@"struct";
    const count = fieldCount(T);
    inline for (info.field_names[0..count], info.field_types[0..count], 0..) |field, F, i| {
        if (i != 0) result = result ++ ",";
        result = result ++ "\"" ++ field ++ "\":" ++ fieldSchema(F);
    }
    return result ++ "}}";
}
