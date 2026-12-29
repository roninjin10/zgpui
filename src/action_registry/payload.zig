//! Zig rewrite under Apache-2.0 of the Serde and JsonSchema paths in
//! crates/gpui_macros/src/derive_action.rs. The derived action's value
//! is transparent on the wire. Unlike std.json's default conversion, JSON
//! strings are never numbers and enum variants are never integer ordinals.
const std = @import("std");
const Allocator = std.mem.Allocator;
const BuildError = @import("../action.zig").ActionBuildError;
const Value = std.json.Value;
const Json = std.json.Stringify;
const String = []const u8;

/// The arena owns the parsed tree and the result together. Custom builders
/// may retain slices of that tree. All allocations unwind on a failed build.
pub fn decode(comptime T: type, arena: Allocator, input: Value, comptime strict: bool) BuildError!T {
    return decodeValue(T, arena, input, strict, 128);
}

// The std.json tree reader is iterative. Keep the typed walk bounded as
// well, particularly for recursive types such as a slice of child nodes.
fn decodeValue(comptime T: type, arena: Allocator, input: Value, comptime strict: bool, remaining: u8) BuildError!T {
    if (remaining == 0) return error.BuildError;
    if (comptime std.meta.hasFn(T, "fromActionJson")) return T.fromActionJson(arena, input);
    switch (@typeInfo(T)) {
        .bool => return if (input == .bool) input.bool else error.BuildError,
        .int => {
            if (input != .number_string or !std.json.isNumberFormattedLikeAnInteger(input.number_string)) return error.BuildError;
            return std.fmt.parseInt(T, input.number_string, 10) catch error.BuildError;
        },
        .float => {
            if (input != .number_string) return error.BuildError;
            const f = std.fmt.parseFloat(T, input.number_string) catch return error.BuildError;
            return if (std.math.isFinite(f)) f else error.BuildError;
        },
        .@"enum" => {
            if (input != .string) return error.BuildError;
            return std.meta.stringToEnum(T, input.string) orelse error.BuildError;
        },
        .optional => |opt| return if (input == .null) null else try decodeValue(opt.child, arena, input, false, remaining),
        .pointer => |p| {
            if (p.size != .slice or p.sentinel_ptr != null) @compileError("provide fromActionJson for " ++ @typeName(T));
            if (p.child == u8) {
                if (input != .string) return error.BuildError;
                return if (T == []const u8) input.string else try arena.dupe(u8, input.string);
            }
            if (input != .array) return error.BuildError;
            const result = try arena.alloc(p.child, input.array.items.len);
            for (result, input.array.items) |*dest, item| dest.* = try decodeValue(p.child, arena, item, false, remaining - 1);
            return result;
        },
        .array => |arr| {
            if (input != .array or input.array.items.len != arr.len) return error.BuildError;
            var result: T = undefined;
            for (&result, input.array.items) |*dest, item| dest.* = try decodeValue(arr.child, arena, item, false, remaining - 1);
            return result;
        },
        .@"struct" => |info| {
            var result: T = undefined;
            if (info.is_tuple) {
                // Serde newtype structs are transparent. Longer tuples have
                // a fixed length and each position has its own type.
                if (info.field_names.len == 1) return .{try decodeValue(info.field_types[0], arena, input, false, remaining)};
                if (input != .array or input.array.items.len != info.field_names.len) return error.BuildError;
                inline for (info.field_types, 0..) |F, i| result[i] = try decodeValue(F, arena, input.array.items[i], false, remaining - 1);
                return result;
            }
            if (input != .object) return error.BuildError;
            var seen: usize = 0;
            inline for (info.field_names, info.field_types, info.field_attrs) |key, F, attr| {
                if (attr.@"comptime") @compileError("comptime action payload field " ++ key);
                if (input.object.get(key)) |item| {
                    @field(result, key) = try decodeValue(F, arena, item, false, remaining - 1);
                    seen += 1;
                } else if (attr.defaultValue(F)) |default| {
                    @field(result, key) = default;
                } else if (@typeInfo(F) == .optional) {
                    @field(result, key) = null;
                } else return error.BuildError;
            }
            if (strict and seen != input.object.count()) return error.BuildError;
            return result;
        },
        .@"union" => |info| {
            if (input == .object and input.object.count() != 1) return error.BuildError;
            inline for (info.field_names, info.field_types) |tag, F| {
                if (F == void) {
                    if (input == .string and std.mem.eql(u8, input.string, tag)) return @unionInit(T, tag, {});
                } else if (input == .object) {
                    if (input.object.get(tag)) |item| return @unionInit(T, tag, try decodeValue(F, arena, item, false, remaining - 1));
                }
            }
            return error.BuildError;
        },
        else => @compileError("provide fromActionJson for " ++ @typeName(T)),
    }
}

pub fn schema(comptime T: type, allocator: Allocator, comptime strict: bool) Allocator.Error![]u8 {
    if (comptime std.meta.hasFn(T, "actionJsonSchema")) return T.actionJsonSchema(allocator);
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var out: Json = .{ .writer = &output.writer };
    write(T, &out, allocator, strict, &.{}, "#") catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

const Ancestor = struct { Type: type, path: String };

// Encode a JSON pointer segment in a URI fragment. Action and variant field
// names can include spaces, punctuation and non-ASCII bytes.
fn segment(comptime key: String) String {
    const hex = "0123456789ABCDEF";
    var result: String = "";
    for (key) |c| {
        result = result ++ switch (c) {
            '~' => "~0",
            '/' => "~1",
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => &[_]u8{c},
            else => &[_]u8{ '%', hex[c >> 4], hex[c & 15] },
        };
    }
    return result;
}

fn write(comptime T: type, out: *Json, a: Allocator, comptime strict: bool, comptime parents: []const Ancestor, comptime path: String) Json.Error!void {
    if (comptime std.meta.hasFn(T, "actionJsonSchema")) {
        const bytes = T.actionJsonSchema(a) catch return error.WriteFailed;
        defer a.free(bytes);
        return out.print("{s}", .{bytes});
    }
    inline for (parents) |p| if (T == p.Type) return out.write(.{ .@"$ref" = p.path });
    const nested = comptime parents ++ [_]Ancestor{.{ .Type = T, .path = path }};
    switch (@typeInfo(T)) {
        .bool => try out.write(.{ .type = "boolean" }),
        .int => try out.write(.{ .type = "integer", .minimum = std.math.minInt(T), .maximum = std.math.maxInt(T) }),
        .float => try out.write(.{ .type = "number" }),
        .@"enum" => |info| try out.write(.{ .type = "string", .@"enum" = info.field_names }),
        .optional => |opt| {
            try out.beginObject();
            try out.objectField("anyOf");
            try out.beginArray();
            try write(opt.child, out, a, false, nested, path ++ "/anyOf/0");
            try out.write(.{ .type = "null" });
            try out.endArray();
            try out.endObject();
        },
        inline .array, .pointer => |info| {
            if (@typeInfo(T) == .pointer and info.child == u8) return out.write(.{ .type = "string" });
            try begin(out, "array");
            try out.objectField("items");
            try write(info.child, out, a, false, nested, path ++ "/items");
            if (@typeInfo(T) == .array) try fixedLength(out, info.len);
            try out.endObject();
        },
        .@"struct" => |info| {
            if (info.is_tuple) {
                if (info.field_names.len == 1) return write(info.field_types[0], out, a, false, nested, path);
                try begin(out, "array");
                try fixedLength(out, info.field_names.len);
                try out.objectField("prefixItems");
                try out.beginArray();
                inline for (info.field_names, info.field_types) |index, F|
                    try write(F, out, a, false, nested, path ++ "/prefixItems/" ++ index);
                try out.endArray();
                return out.endObject();
            }
            try begin(out, "object");
            try out.objectField("properties");
            try out.beginObject();
            inline for (info.field_names, info.field_types) |name, F| {
                try out.objectField(name);
                try write(F, out, a, false, nested, path ++ "/properties/" ++ segment(name));
            }
            try out.endObject();
            try out.objectField("required");
            try out.beginArray();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                if (@typeInfo(F) != .optional and attrs.default_value_ptr == null) try out.write(name);
            }
            try out.endArray();
            if (strict) try closed(out);
            try out.endObject();
        },
        .@"union" => |info| {
            try out.beginObject();
            try out.objectField("oneOf");
            try out.beginArray();
            inline for (info.field_names, info.field_types, 0..) |name, F, i| {
                if (F == void) {
                    try out.write(.{ .@"const" = name });
                } else {
                    try begin(out, "object");
                    try out.objectField("required");
                    try out.write([_]String{name});
                    try out.objectField("properties");
                    try out.beginObject();
                    try out.objectField(name);
                    try write(F, out, a, false, nested, path ++ "/oneOf/" ++ std.fmt.comptimePrint("{d}", .{i}) ++ "/properties/" ++ segment(name));
                    try out.endObject();
                    try closed(out);
                    try out.endObject();
                }
            }
            try out.endArray();
            try out.endObject();
        },
        else => @compileError("provide actionJsonSchema for " ++ @typeName(T)),
    }
}

fn begin(out: *Json, kind: String) Json.Error!void {
    try out.beginObject();
    try out.objectField("type");
    try out.write(kind);
}

fn fixedLength(out: *Json, n: usize) Json.Error!void {
    try out.objectField("minItems");
    try out.write(n);
    try out.objectField("maxItems");
    try out.write(n);
}

fn closed(out: *Json) Json.Error!void {
    try out.objectField("additionalProperties");
    try out.write(false);
}
