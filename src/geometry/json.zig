//! JSON support shared by geometry records. Zig defaults keep construction
//! terse. When reading serialized data, require the same fields as serde.
const std = @import("std");
const json = std.json;

/// std.json normally accepts numeric strings, integral floats for integer
/// fields, and byte arrays as strings. GPUI's serde types are stricter.
pub fn Scalar(comptime T: type) type {
    return struct {
        const Self = @This();
        value: T,

        pub const json_schema = if (T == []const u8) "{\"type\":\"string\"}" else schema(T);

        pub fn jsonStringify(self: Self, out: *json.Stringify) json.Stringify.Error!void {
            try out.write(self.value);
        }

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!Self {
            const expected: json.TokenType = if (T == []const u8) .string else .number;
            if (try source.peekNextTokenType() != expected) return error.UnexpectedToken;
            if (@typeInfo(T) == .int)
                return jsonParseFromValue(a, try json.innerParse(json.Value, a, source, options), options);
            return .{ .value = try json.innerParse(T, a, source, options) };
        }

        pub fn jsonParseFromValue(a: std.mem.Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!Self {
            if (T == []const u8) {
                if (source != .string) return error.UnexpectedToken;
            } else switch (source) {
                .integer => {},
                .float => if (@typeInfo(T) == .int) return error.UnexpectedToken,
                .number_string => |digits| {
                    if (@typeInfo(T) == .int and std.mem.findAny(u8, digits, ".eE") != null) return error.InvalidNumber;
                },
                else => return error.UnexpectedToken,
            }
            return .{ .value = try json.innerParseFromValue(T, a, source, options) };
        }
    };
}

pub fn Record(comptime T: type) type {
    return struct {
        const fields = @typeInfo(T).@"struct";
        const Required = @Struct(.auto, null, fields.field_names, fields.field_types, &@splat(.{}));

        fn convert(record: Required) T {
            var result: T = undefined;
            inline for (fields.field_names) |field| @field(result, field) = @field(record, field);
            return result;
        }

        pub fn parse(allocator: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!T {
            return convert(try json.innerParse(Required, allocator, source, options));
        }

        pub fn parseFromValue(allocator: std.mem.Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!T {
            return convert(try json.innerParseFromValue(Required, allocator, source, options));
        }
    };
}

/// A self-contained JSON Schema. Geometry's field names are fixed ASCII
/// identifiers. Refinement fields may be absent or explicitly null.
pub fn schema(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .float => "{\"type\":\"number\"}",
        .int => std.fmt.comptimePrint(
            "{{\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}}}",
            .{ std.math.minInt(T), std.math.maxInt(T) },
        ),
        .bool => "{\"type\":\"boolean\"}",
        .optional => |info| "{\"anyOf\":[" ++ schema(info.child) ++ ",{\"type\":\"null\"}]}",
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "json_schema")) T.json_schema else "{}",
        else => "{}",
    };
}

pub fn recordSchema(comptime T: type) []const u8 {
    const fields = @typeInfo(T).@"struct";
    comptime var properties: []const u8 = "";
    comptime var required: []const u8 = "";
    inline for (fields.field_names, fields.field_types) |key, Field| {
        properties = properties ++ (if (properties.len > 0) "," else "") ++ "\"" ++ key ++ "\":" ++ schema(Field);
        if (@typeInfo(Field) != .optional) {
            required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ key ++ "\"";
        }
    }
    return "{\"type\":\"object\",\"properties\":{" ++ properties ++ "},\"required\":[" ++ required ++ "]}";
}
