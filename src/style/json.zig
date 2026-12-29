//! Helpers for preserving GPUI's serde field spellings while presenting
//! idiomatic Zig names. The wire names follow declaration order.
const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const records = @import("../geometry/json.zig");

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
                if (value == @field(std.meta.Tag(Wire), tag)) return @unionInit(T, key, @field(value, tag));
            }
            unreachable;
        }

        pub fn stringify(self: T, out: *json.Stringify) !void {
            inline for (keys, tags) |key, tag| {
                if (self == @field(std.meta.Tag(T), key)) return out.write(@unionInit(Wire, tag, @field(self, key)));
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
    inline for (info.field_names, info.field_types, 0..) |field, F, i| {
        if (i != 0) result = result ++ ",";
        result = result ++ "\"" ++ field ++ "\":" ++ fieldSchema(F);
    }
    return result ++ "}}";
}
