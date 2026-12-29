//! Action registration, typed payloads, and keymap JSON.
//! Rewritten in Zig from GPUI's action.rs and gpui_macros/derive_action.rs.
//! Types are explicitly registered at application startup. Definitions are
//! immutable, so separate applications can use different sets of commands.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const testing = std.testing;

pub const ActionBuildError = error{ NotFound, BuildError, OutOfMemory };

/// Declare a distinct zero-sized action type for a fully qualified name.
pub fn UnitAction(comptime full_name: []const u8) type {
    return struct {
        pub const action_name = full_name;
    };
}

pub const NoAction = UnitAction("gpui::NoAction");

/// Suppress only the named command, independent of its context.
pub const Unbind = struct {
    pub const action_name = "gpui::Unbind";
    target: []const u8,
};

pub fn isNoAction(action: Action) bool {
    return action.isNoAction();
}

pub fn isUnbind(action: Action) bool {
    return action.unbindTarget() != null;
}

/// A type-erased command. Use clone to retain a copy and deinit to release
/// each owned instance. A unit action needs no allocation.
pub const Action = struct {
    definition: *const Definition,
    data: union { ptr: *const anyopaque, unbind: Unbind },
    state: Arena.State = .init,

    pub fn unit(comptime full_name: []const u8) Action {
        return empty(UnitAction(full_name));
    }

    fn empty(comptime T: type) Action {
        return .{ .definition = definitionFor(T), .data = .{ .ptr = &T{} } };
    }

    pub fn noAction() Action {
        return empty(NoAction);
    }

    /// The target is borrowed until cloned, for example by KeyBinding.init.
    pub fn unbind(target: []const u8) Action {
        return .{ .definition = definitionFor(Unbind), .data = .{ .unbind = .{ .target = target } } };
    }

    /// Deep copy a payload, including slices, into an action's own storage.
    pub fn init(allocator: Allocator, value: anytype) Allocator.Error!Action {
        const T = @TypeOf(value);
        if (comptime isUnit(T)) return empty(T);
        var arena = Arena.init(allocator);
        errdefer arena.deinit();
        const owned = try copyValue(arena.allocator(), value);
        return store(T, &arena, owned);
    }

    fn store(comptime T: type, arena: *Arena, owned: T) Allocator.Error!Action {
        if (T == Unbind) {
            var result = unbind(owned.target);
            result.state = arena.state;
            return result;
        }
        const data = try arena.allocator().create(T);
        data.* = owned;
        return .{ .definition = definitionFor(T), .data = .{ .ptr = data }, .state = arena.state };
    }

    pub fn name(self: Action) []const u8 {
        return self.definition.name;
    }

    pub fn isNoAction(self: Action) bool {
        return self.definition == definitionFor(NoAction);
    }

    pub fn unbindTarget(self: Action) ?[]const u8 {
        return if (self.definition == definitionFor(Unbind)) self.data.unbind.target else null;
    }

    pub fn cast(self: *const Action, comptime T: type) ?*const T {
        if (self.definition != definitionFor(T)) return null;
        if (T == Unbind) return &self.data.unbind;
        return @ptrCast(@alignCast(self.data.ptr));
    }

    pub fn clone(self: Action, allocator: Allocator) Allocator.Error!Action {
        return self.definition.clone(allocator, self);
    }

    pub fn eql(self: Action, other: Action) bool {
        return self.definition == other.definition and self.definition.equal(self, other);
    }

    pub fn deinit(self: Action, allocator: Allocator) void {
        self.state.promote(allocator).deinit();
    }
};

fn isUnit(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".field_names.len == 0;
}

/// Static registration data. Define action_name, and optionally
/// deprecated_aliases, deprecation_message, documentation, and no_json on T.
pub const Definition = struct {
    name: []const u8,
    aliases: []const []const u8,
    deprecation_message: ?[]const u8,
    documentation: ?[]const u8,
    build: *const fn (Allocator, []const u8) ActionBuildError!Action,
    clone: *const fn (Allocator, Action) Allocator.Error!Action,
    equal: *const fn (Action, Action) bool,
    schema: ?*const fn (Allocator) Allocator.Error![]u8,
};

/// A unique address per concrete type, including types with identical names.
pub fn definitionFor(comptime T: type) *const Definition {
    const no_json = @hasDecl(T, "no_json") and T.no_json;
    const Impl = struct {
        var definition: Definition = .{
            .name = T.action_name,
            .aliases = if (@hasDecl(T, "deprecated_aliases")) T.deprecated_aliases else &.{},
            .deprecation_message = if (@hasDecl(T, "deprecation_message")) T.deprecation_message else null,
            .documentation = if (@hasDecl(T, "documentation")) T.documentation else null,
            .clone = clone,
            .equal = equal,
            .build = build,
            .schema = if (no_json or isUnit(T)) null else schema,
        };

        fn clone(gpa: Allocator, action: Action) Allocator.Error!Action {
            return Action.init(gpa, action.cast(T).?.*);
        }

        fn equal(a: Action, b: Action) bool {
            return equalValue(a.cast(T).?.*, b.cast(T).?.*);
        }

        fn build(gpa: Allocator, json: []const u8) ActionBuildError!Action {
            if (no_json) return error.BuildError;
            if (comptime isUnit(T)) {
                // GPUI ignores the parameters of a unit action, but accepts
                // only JSON values at this boundary.
                if (!try std.json.validate(gpa, json)) return error.BuildError;
                return Action.empty(T);
            }
            var arena = Arena.init(gpa);
            errdefer arena.deinit();
            const allocator = arena.allocator();
            const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{
                .allocate = .alloc_always,
                .duplicate_field_behavior = .use_last,
                .parse_numbers = false,
            }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BuildError;
            const data: T = if (T == Unbind)
                .{ .target = try decode([]const u8, allocator, value) }
            else if (@hasDecl(T, "fromActionJson"))
                try T.fromActionJson(allocator, value)
            else
                try decode(T, allocator, value);
            return Action.store(T, &arena, data);
        }

        fn schema(gpa: Allocator) Allocator.Error![]u8 {
            if (@hasDecl(T, "actionJsonSchema")) return T.actionJsonSchema(gpa);
            var buf = std.Io.Writer.Allocating.init(gpa);
            defer buf.deinit();
            var stream: std.json.Stringify = .{ .writer = &buf.writer };
            writeSchema(if (T == Unbind) []const u8 else T, &stream) catch return error.OutOfMemory;
            return buf.toOwnedSlice();
        }
    };
    return &Impl.definition;
}

/// Explicit registration replaces Rust's link-time inventory. Names and
/// metadata have static lifetime. Entry order includes aliases before the
/// preferred name, as used by GPUI's keymap schema generator.
pub const ActionRegistry = struct {
    allocator: Allocator,
    entries: std.StringArrayHashMapUnmanaged(*const Definition) = .empty,

    pub fn init(allocator: Allocator) !ActionRegistry {
        var self: ActionRegistry = .{ .allocator = allocator };
        errdefer self.deinit();
        try self.register(NoAction);
        try self.register(Unbind);
        return self;
    }

    pub fn deinit(self: *ActionRegistry) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// An error leaves the registry unchanged, even when only an alias collides.
    pub fn register(self: *ActionRegistry, comptime T: type) !void {
        const def = definitionFor(T);
        if (def.name.len == 0) return error.InvalidName;
        if (self.entries.contains(def.name)) return error.DuplicateAction;
        for (def.aliases, 0..) |alias, index| {
            if (alias.len == 0) return error.InvalidName;
            if (self.entries.contains(alias) or std.mem.eql(u8, alias, def.name)) return error.DuplicateAction;
            for (def.aliases[0..index]) |prior| {
                if (std.mem.eql(u8, alias, prior)) return error.DuplicateAction;
            }
        }
        try self.entries.ensureUnusedCapacity(self.allocator, def.aliases.len + 1);
        for (def.aliases) |alias| self.entries.putAssumeCapacityNoClobber(alias, def);
        self.entries.putAssumeCapacityNoClobber(def.name, def);
    }

    pub fn allActionNames(self: *const ActionRegistry) []const []const u8 {
        return self.entries.keys();
    }

    pub fn lookup(self: *const ActionRegistry, name: []const u8) ?*const Definition {
        return self.entries.get(name);
    }

    pub fn deprecatedAlias(self: *const ActionRegistry, name: []const u8) ?[]const u8 {
        const def = self.lookup(name) orelse return null;
        return if (std.mem.eql(u8, name, def.name)) null else def.name;
    }

    /// Creates an owning action, independent of the input buffer and registry.
    /// Pass null to supply the default empty object.
    pub fn buildAction(self: *const ActionRegistry, name: []const u8, params: ?[]const u8) ActionBuildError!Action {
        const def = self.lookup(name) orelse return error.NotFound;
        return def.build(self.allocator, params orelse "{}");
    }

    pub fn buildActionType(self: *const ActionRegistry, comptime T: type) ActionBuildError!Action {
        const def = self.lookup(T.action_name) orelse return error.NotFound;
        if (def != definitionFor(T)) return error.NotFound;
        return def.build(self.allocator, "{}");
    }

    /// Caller frees the schema with the registry allocator. A registered
    /// action with no schema returns null, an unknown name returns NotFound.
    pub fn actionSchemaByName(self: *const ActionRegistry, name: []const u8) !?[]u8 {
        const def = self.lookup(name) orelse return error.NotFound;
        const generate = def.schema orelse return null;
        return try generate(self.allocator);
    }
};

fn copyValue(allocator: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    if (std.meta.hasFn(T, "cloneForAction")) return value.cloneForAction(allocator);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice or p.sentinel_ptr != null)
                @compileError("action payload with non-slice pointers must implement cloneForAction");
            if (p.child == u8) return allocator.dupe(u8, value);
            const result = try allocator.alloc(p.child, value.len);
            for (result, value) |*target, item| target.* = try copyValue(allocator, item);
            return result;
        },
        .optional => return if (value) |item| try copyValue(allocator, item) else null,
        .array => {
            var result: T = undefined;
            for (&result, value) |*target, item| target.* = try copyValue(allocator, item);
            return result;
        },
        .@"union" => return switch (value) {
            inline else => |item, tag| @unionInit(T, @tagName(tag), try copyValue(allocator, item)),
        },
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names) |name| @field(result, name) = try copyValue(allocator, @field(value, name));
            return result;
        },
        else => return value,
    }
}

fn equalValue(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (std.meta.hasFn(T, "eql")) return a.eql(b);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |field|
                if (!equalValue(@field(a, field), @field(b, field))) return false;
            return true;
        },
        .optional => {
            const item = a orelse return b == null;
            return equalValue(item, b orelse return false);
        },
        .pointer, .array => {
            if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size != .slice) return a == b;
            if (a.len != b.len) return false;
            for (a, b) |left, right| if (!equalValue(left, right)) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |item, tag| equalValue(item, @field(b, @tagName(tag))),
            };
        },
        else => return std.meta.eql(a, b),
    }
}

// Unlike Zig's general JSON parser, Serde does not turn "42" into an
// integer or 1 into an enum variant. Unknown object fields are ignored.
fn decode(comptime T: type, allocator: Allocator, input: std.json.Value) ActionBuildError!T {
    switch (@typeInfo(T)) {
        .bool => return if (input == .bool) input.bool else error.BuildError,
        .int => {
            if (input != .number_string or !std.json.isNumberFormattedLikeAnInteger(input.number_string)) return error.BuildError;
            return std.fmt.parseInt(T, input.number_string, 10) catch error.BuildError;
        },
        .float => {
            if (input != .number_string) return error.BuildError;
            const value = std.fmt.parseFloat(T, input.number_string) catch return error.BuildError;
            if (!std.math.isFinite(value)) return error.BuildError;
            return value;
        },
        .@"enum" => {
            if (input != .string) return error.BuildError;
            return std.meta.stringToEnum(T, input.string) orelse error.BuildError;
        },
        .optional => |opt| return if (input == .null) null else try decode(opt.child, allocator, input),
        .pointer => |p| {
            if (p.size != .slice or p.sentinel_ptr != null) @compileError("use fromActionJson for " ++ @typeName(T));
            if (p.child == u8) {
                if (input != .string) return error.BuildError;
                return if (T == []const u8) input.string else try allocator.dupe(u8, input.string);
            }
            if (input != .array) return error.BuildError;
            const items = try allocator.alloc(p.child, input.array.items.len);
            for (items, input.array.items) |*target, element| target.* = try decode(p.child, allocator, element);
            return items;
        },
        .array => |arr| {
            if (input != .array or input.array.items.len != arr.len) return error.BuildError;
            var result: T = undefined;
            for (&result, input.array.items) |*out, item| out.* = try decode(arr.child, allocator, item);
            return result;
        },
        .@"struct" => |info| {
            if (input != .object) return error.BuildError;
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                @field(result, name) = if (input.object.get(name)) |v|
                    try decode(Field, allocator, v)
                else if (attrs.defaultValue(Field)) |v|
                    v
                else if (@typeInfo(Field) == .optional)
                    null
                else
                    return error.BuildError;
            }
            return result;
        },
        .@"union" => |info| {
            if (input == .string) {
                inline for (info.field_names, info.field_types) |name, Field| {
                    if (Field == void and std.mem.eql(u8, input.string, name)) return @unionInit(T, name, {});
                }
            }
            if (input != .object or input.object.count() != 1) return error.BuildError;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (Field != void) {
                    if (input.object.get(name)) |item| return @unionInit(T, name, try decode(Field, allocator, item));
                }
            }
            return error.BuildError;
        },
        else => @compileError("use fromActionJson for " ++ @typeName(T)),
    }
}

const Json = std.json.Stringify;

fn writeSchema(comptime T: type, out: *Json) Json.Error!void {
    try out.beginObject();
    switch (@typeInfo(T)) {
        .bool => try schemaType(out, "boolean"),
        .int => {
            try schemaType(out, "integer");
            try out.objectField("minimum");
            try out.write(std.math.minInt(T));
            try out.objectField("maximum");
            try out.write(std.math.maxInt(T));
        },
        .float => try schemaType(out, "number"),
        .@"enum" => |info| {
            try schemaType(out, "string");
            try out.objectField("enum");
            try out.write(info.field_names);
        },
        .optional => |opt| {
            try out.objectField("anyOf");
            try out.beginArray();
            try writeSchema(opt.child, out);
            try out.write(.{ .type = "null" });
            try out.endArray();
        },
        inline .pointer, .array => |info| {
            if (@typeInfo(T) == .pointer and info.child == u8) {
                try schemaType(out, "string");
            } else {
                try schemaType(out, "array");
                try out.objectField("items");
                try writeSchema(info.child, out);
                if (@typeInfo(T) == .array) {
                    try out.objectField("minItems");
                    try out.write(info.len);
                    try out.objectField("maxItems");
                    try out.write(info.len);
                }
            }
        },
        .@"struct" => |info| {
            try schemaType(out, "object");
            try out.objectField("properties");
            try out.beginObject();
            inline for (info.field_names, info.field_types) |name, Field| {
                try out.objectField(name);
                try writeSchema(Field, out);
            }
            try out.endObject();
            try out.objectField("required");
            try out.beginArray();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (@typeInfo(Field) != .optional and attrs.defaultValue(Field) == null) try out.write(name);
            }
            try out.endArray();
        },
        .@"union" => |info| {
            try out.objectField("oneOf");
            try out.beginArray();
            inline for (info.field_names, info.field_types) |name, Field| {
                if (Field == void) {
                    try out.write(.{ .@"const" = name });
                } else {
                    try out.beginObject();
                    try schemaType(out, "object");
                    try out.objectField("required");
                    try out.write([_][]const u8{name});
                    try out.objectField("properties");
                    try out.beginObject();
                    try out.objectField(name);
                    try writeSchema(Field, out);
                    try out.endObject();
                    try out.objectField("additionalProperties");
                    try out.write(false);
                    try out.endObject();
                }
            }
            try out.endArray();
        },
        else => @compileError("use actionJsonSchema for " ++ @typeName(T)),
    }
    try out.endObject();
}

fn schemaType(out: *Json, name: []const u8) Json.Error!void {
    try out.objectField("type");
    try out.write(name);
}

test "unit actions match by concrete type, unbind survives a borrowed target" {
    const gpa = testing.allocator;
    const a = Action.unit("pane::New");
    try testing.expect(a.eql(Action.unit("pane::New")));
    try testing.expect(!a.eql(Action.unit("editor::New")));
    try testing.expect(!a.eql(try Action.init(gpa, struct {
        pub const action_name = "pane::New";
    }{})));
    try testing.expect(isNoAction(Action.noAction()));
    var text = "editor::New".*;
    const owned = try Action.unbind(&text).clone(gpa);
    defer owned.deinit(gpa);
    text[0] = 'x';
    try testing.expect(isUnbind(owned));
    try testing.expectEqualStrings("editor::New", owned.unbindTarget().?);
}

const Select = struct {
    pub const action_name = "editor::SelectNext";
    pub const deprecated_aliases: []const []const u8 = &.{"editor::Next"};
    pub const documentation = "Select the next match.";
    pub const deprecation_message = "Use FindNext instead.";
    replace_newest: bool,
    query: ?[]const u8,
    count: u16 = 1,
    modes: []const enum { one, many } = &.{},
};

test "registry order, aliases, conflicts, metadata and schema" {
    const gpa = testing.allocator;
    var registry = try ActionRegistry.init(gpa);
    defer registry.deinit();
    try registry.register(Select);
    try testing.expectError(error.DuplicateAction, registry.register(Select));
    try testing.expectError(error.DuplicateAction, registry.register(struct {
        pub const action_name = "foo";
        pub const deprecated_aliases: []const []const u8 = &.{ "bar", "editor::Next" };
    }));
    try testing.expect(registry.lookup("bar") == null);
    try testing.expectEqual(@as(usize, 4), registry.allActionNames().len);
    try testing.expectEqualStrings("editor::Next", registry.allActionNames()[2]);
    try testing.expectEqualStrings(Select.action_name, registry.deprecatedAlias("editor::Next").?);
    try testing.expectEqualStrings(Select.documentation, registry.lookup(Select.action_name).?.documentation.?);
    const schema = (try registry.actionSchemaByName("editor::Next")).?;
    defer gpa.free(schema);
    try testing.expect(try std.json.validate(gpa, schema));
    try testing.expect(std.mem.find(u8, schema, "\"required\":[\"replace_newest\"]") != null);
    try testing.expect(try registry.actionSchemaByName("gpui::NoAction") == null);
    try testing.expectError(error.NotFound, registry.actionSchemaByName("foo"));
}

test "serde semantics, defaults, builtins and invalid parameters" {
    const gpa = testing.allocator;
    var reg = try ActionRegistry.init(gpa);
    defer reg.deinit();
    try reg.register(Select);
    const built = try reg.buildAction("editor::Next", "{\"replace_newest\":true,\"extra\":null}");
    defer built.deinit(gpa);
    const value = built.cast(Select).?;
    try testing.expect(value.replace_newest and value.count == 1 and value.query == null);
    try testing.expect(built.cast(NoAction) == null);
    const unbound = try reg.buildAction("gpui::Unbind", "\"editor::SelectNext\"");
    defer unbound.deinit(gpa);
    try testing.expect(unbound.eql(Action.unbind(Select.action_name)));
    try testing.expect((try reg.buildActionType(NoAction)).isNoAction());
    try testing.expectError(error.BuildError, reg.buildActionType(Select));
    try testing.expectError(error.NotFound, reg.buildAction("missing", null));
    try testing.expectError(error.BuildError, reg.buildAction("gpui::NoAction", "{"));
    try testing.expectError(error.BuildError, reg.buildAction("gpui::Unbind", "{}"));
    for ([_][]const u8{ "null", "[]", "{", "{\"replace_newest\":true,\"count\":-1}", "{\"replace_newest\":0}", "{\"replace_newest\":false,\"count\":\"2\"}" }) |bad|
        try testing.expectError(error.BuildError, reg.buildAction(Select.action_name, bad));
}

fn exerciseAllocations(gpa: Allocator) !void {
    var reg = try ActionRegistry.init(gpa);
    defer reg.deinit();
    try reg.register(Select);
    const schema = (try reg.actionSchemaByName(Select.action_name)).?;
    defer gpa.free(schema);
    const original = try reg.buildAction("editor::Next", "{\"replace_newest\":false,\"query\":\"é\",\"modes\":[\"many\"]}");
    defer original.deinit(gpa);
    const copy = try original.clone(gpa);
    defer copy.deinit(gpa);
    try testing.expect(original.eql(copy));
    try testing.expect(original.cast(Select).?.query.?.ptr != copy.cast(Select).?.query.?.ptr);
}

test "action ownership and registration on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAllocations, .{});
}

test "JSON payloads retain nested strings, arrays, variants and typed bounds" {
    const Navigate = struct {
        pub const action_name = "browser::Navigate";
        const Destination = union(enum) { origin, row: u32 };
        destination: Destination,
        ratio: f32,
        history: []const []const u8,
        coordinates: [2]i32,
    };
    const allocator = testing.allocator;
    var reg = try ActionRegistry.init(allocator);
    defer reg.deinit();
    try reg.register(Navigate);
    var input =
        \\{"destination":{"row":3},"ratio":2.5,"history":["a","b"],"coordinates":[-1,1]}
    .*;
    const original = try reg.buildAction(Navigate.action_name, &input);
    defer original.deinit(allocator);
    @memset(&input, ' ');
    const copy = try original.clone(allocator);
    defer copy.deinit(allocator);
    try testing.expect(original.eql(copy));
    const nav = copy.cast(Navigate).?;
    try testing.expectEqualStrings("b", nav.history[1]);
    try testing.expect(nav.destination.row == 3 and nav.coordinates[0] == -1 and nav.ratio == 2.5);
    const schema = (try reg.actionSchemaByName(Navigate.action_name)).?;
    defer allocator.free(schema);
    try testing.expect(try std.json.validate(allocator, schema));
    const invalid = [_][]const u8{
        "{\"destination\":{\"row\":4294967296},\"ratio\":1,\"history\":[],\"coordinates\":[0,0]}",
        "{\"destination\":\"origin\",\"ratio\":1,\"history\":[],\"coordinates\":[0]}",
        "{\"destination\":\"bad\",\"ratio\":1,\"history\":[],\"coordinates\":[0,0]}",
    };
    for (invalid) |json| try testing.expectError(error.BuildError, reg.buildAction(Navigate.action_name, json));
}

test "no_json actions are type dispatchable but cannot be built from a keymap" {
    const Local = struct {
        pub const action_name = "inspector::Jump";
        pub const no_json = true;
        id: u32,
    };
    const gpa = testing.allocator;
    var reg = try ActionRegistry.init(gpa);
    defer reg.deinit();
    try reg.register(Local);
    try testing.expectError(error.BuildError, reg.buildAction(Local.action_name, "{\"id\":1}"));
    try testing.expect(try reg.actionSchemaByName(Local.action_name) == null);
    const action = try Action.init(gpa, Local{ .id = 17 });
    defer action.deinit(gpa);
    try testing.expectEqual(@as(u32, 17), action.cast(Local).?.id);
}
