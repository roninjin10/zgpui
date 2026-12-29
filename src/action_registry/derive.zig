//! Zig rewrite under Apache-2.0 of crates/gpui_macros/src/derive_action.rs
//! and the actions! declaration in crates/gpui/src/action.rs.
const std = @import("std");
const core = @import("../action.zig");
const payload = @import("payload.zig");
const unicode = @import("../keymap/unicode.zig");
const String = []const u8;
const Allocator = std.mem.Allocator;

/// Typed attributes reject unknown and repeated arguments at the call site.
/// Zig does not reflect doc comments, so supply the lines in documentation.
pub const Options = struct {
    namespace: ?String = null,
    name: ?String = null,
    no_json: bool = false,
    no_register: bool = false,
    deprecated_aliases: []const String = &.{},
    deprecated: ?String = null,
    documentation: ?String = null,
    /// Like Serde's deny_unknown_fields, also reflected in the object schema.
    deny_unknown_fields: bool = false,
};

fn trim(comptime text: String) String {
    var it = (std.unicode.Utf8View.init(text) catch @compileError("action documentation must be UTF-8")).iterator();
    var start: ?usize = null;
    var end: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        const cp = std.unicode.utf8Decode(bytes) catch unreachable;
        if (!unicode.isWhitespace(cp)) {
            if (start == null) start = it.i - bytes.len;
            end = it.i;
        }
    }
    return text[start orelse 0 .. end];
}

fn docs(comptime source: ?String) ?String {
    @setEvalBranchQuota(1_000_000);
    var lines = std.mem.splitScalar(u8, source orelse return null, '\n');
    var result: String = "";
    while (lines.next()) |line| result = result ++ trim(line) ++ "\n";
    return trim(result);
}

fn validateNamespace(comptime ns: String) void {
    var it = (std.unicode.Utf8View.init(ns) catch @compileError("action namespace must be UTF-8")).iterator();
    if (ns.len == 0 or std.ascii.isDigit(ns[0]))
        @compileError("action namespace must be a single nonempty identifier");
    while (it.nextCodepoint()) |cp| {
        if (cp != '_' and !unicode.isAlphanumeric(cp))
            @compileError("action namespace must be a single nonempty identifier");
    }
}

fn qualified(comptime fallback: String, comptime options: Options) String {
    const name = options.name orelse fallback;
    if (name.len == 0 or std.mem.find(u8, name, "::") != null)
        @compileError("action name must be nonempty and must not contain ::, specify namespace separately");
    if (!std.unicode.utf8ValidateSlice(name)) @compileError("action name must be UTF-8");
    const ns = options.namespace orelse return name;
    validateNamespace(ns);
    return ns ++ "::" ++ name;
}

/// For a native action without a payload wrapper, declare
/// pub const action_name = actionName(@This(), "editor", null).
pub fn actionName(comptime T: type, comptime namespace: ?String, comptime name: ?String) String {
    const path = @typeName(T);
    const basename = if (std.mem.findScalarLast(u8, path, '.')) |index| path[index + 1 ..] else path;
    return qualified(basename, .{ .namespace = namespace, .name = name });
}

fn unit(comptime full_name: String, comptime options: Options, comptime Identity: type) type {
    // Preserve identity with existing Action.unit("namespace::Name") calls
    // for ordinary unit groups. Decorated types carry additional declarations.
    if (Identity == void and !options.no_json and !options.no_register and
        options.deprecated_aliases.len == 0 and options.deprecated == null and options.documentation == null)
        return core.UnitAction(full_name);
    return struct {
        pub const action_name = full_name;
        pub const deprecated_aliases = options.deprecated_aliases;
        pub const deprecation_message = options.deprecated;
        pub const documentation = docs(options.documentation);
        pub const no_json = options.no_json;
        pub const no_register = options.no_register;
        pub const Payload = Identity;
    };
}

/// Generate a concrete action whose JSON is the payload itself, with no
/// extra "value" field. Wrap programmatic data with .{ .value = data }.
/// Empty structs are allocation-free unit actions. Payloads can implement
/// fromActionJson, actionJsonSchema, cloneForAction and eql as in action.zig.
pub fn deriveAction(comptime T: type, comptime options: Options) type {
    const full_name = actionName(T, options.namespace, options.name);
    if (T == void or (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".field_names.len == 0))
        return unit(full_name, options, T);
    return struct {
        pub const Payload = T;
        pub const action_name = full_name;
        pub const deprecated_aliases = options.deprecated_aliases;
        pub const deprecation_message = options.deprecated;
        pub const documentation = docs(options.documentation);
        pub const no_json = options.no_json;
        pub const no_register = options.no_register;

        value: T,

        pub fn fromActionJson(arena: Allocator, input: std.json.Value) core.ActionBuildError!@This() {
            if (no_json) return error.BuildError;
            return .{ .value = try payload.decode(T, arena, input, options.deny_unknown_fields) };
        }

        pub fn actionJsonSchema(allocator: Allocator) Allocator.Error![]u8 {
            return payload.schema(T, allocator, options.deny_unknown_fields);
        }
    };
}

fn groupOptions(comptime item: anytype) Options {
    var options: Options = .{};
    for (std.meta.fieldNames(@TypeOf(item))) |field| {
        if (!@hasField(Options, field)) @compileError("unknown action attribute " ++ field);
        if (std.mem.eql(u8, field, "deprecated_aliases")) {
            // An anonymous group's &.{ "old", "older" } is a pointer to a
            // heterogeneous tuple until the individual strings are coerced.
            const input = item.deprecated_aliases;
            const aliases = if (@typeInfo(@TypeOf(input)) == .pointer and
                @typeInfo(@TypeOf(input)).pointer.size == .one) input.* else input;
            var names: [aliases.len]String = undefined;
            for (0..aliases.len) |i| names[i] = aliases[i];
            const frozen = names;
            options.deprecated_aliases = &frozen;
        } else @field(options, field) = @field(item, field);
    }
    return options;
}

fn groupType(comptime namespace: ?String, comptime declarations: anytype) type {
    @setEvalBranchQuota(1_000_000);
    const info = @typeInfo(@TypeOf(declarations)).@"struct";
    const n = info.field_names.len;
    var names: [n][:0]const u8 = undefined;
    var attrs: [n]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_names, 0..) |field, i| {
        const item = @field(declarations, field);
        const name = if (info.is_tuple) @tagName(item) else field;
        var options: Options = if (info.is_tuple) .{} else groupOptions(item);
        if (namespace != null and options.namespace != null) @compileError("action group already specifies the namespace");
        if (namespace != null) options.namespace = namespace;
        // Renaming changes the public string, not the nominal declaration.
        const Identity = if (options.name != null) core.UnitAction(name) else void;
        const T = unit(qualified(name, options), options, Identity);
        names[i] = name;
        attrs[i] = .{ .@"comptime" = true, .default_value_ptr = &T };
    }
    return @Struct(.auto, null, &names, &@splat(type), &attrs);
}

/// Return a namespace of types. Use null for an unqualified group.
/// actions("editor", .{ .Undo, .Redo }) or, for per-action attributes,
/// actions(null, .{ .Quit = .{ .documentation = "Exit." } }).
pub fn actions(comptime namespace: ?String, comptime declarations: anytype) groupType(namespace, declarations) {
    return .{};
}
