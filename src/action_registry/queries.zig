//! Zig rewrite under Apache-2.0 of the registry queries in
//! crates/gpui/src/action.rs and crates/gpui/src/app.rs.
const std = @import("std");
const core = @import("../action.zig");
const Registry = core.ActionRegistry;
const TypeId = *const core.Definition;
const Action = core.Action;
const Allocator = std.mem.Allocator;
const String = []const u8;
const eql = std.mem.eql;

/// The data supplied by register_action!, with static names and a concrete
/// identity usable directly by the dispatch tree. No registry is retained.
pub const ActionData = struct {
    name: String,
    type_id: TypeId,
    build: @FieldType(core.Definition, "build"),
    json_schema: @FieldType(core.Definition, "schema"),
    deprecated_aliases: []const String,
    deprecation_message: ?String,
    documentation: ?String,

    pub fn fromDefinition(id: TypeId) ActionData {
        return .{
            .name = id.name,
            .type_id = id,
            .build = id.build,
            .json_schema = id.schema,
            .deprecated_aliases = id.aliases,
            .deprecation_message = id.deprecation_message,
            .documentation = documentationFor(id),
        };
    }
};

/// GPUI's dyn Action debug representation intentionally omits payload data.
pub fn debugAction(command: Action) DebugAction {
    return .{ .name = command.name() };
}

const DebugAction = struct {
    name: String,

    pub fn format(self: DebugAction, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("dyn Action {{ name: {f} }}", .{std.json.fmt(self.name, .{})});
    }
};

/// Borrow an App or an ActionRegistry. No cached indices can go stale when
/// the App subsequently registers another type.
pub fn inspect(source: anytype) View {
    const T = std.meta.Child(@TypeOf(source));
    return .{ .registry = if (T == Registry) source else &source.actions };
}

/// An optional diagnostic for a failed build. name borrows the spelling
/// supplied by the caller, including when that spelling was an old alias.
pub const BuildFailure = struct {
    name: String,
    cause: core.ActionBuildError,

    pub fn format(self: BuildFailure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.cause) {
            error.NotFound => try writer.print("Didn't find an action named \"{s}\"", .{self.name}),
            error.BuildError => try writer.print("Error while building action \"{s}\": invalid or unsupported JSON parameters", .{self.name}),
            error.OutOfMemory => try writer.print("Error while building action \"{s}\": out of memory", .{self.name}),
        }
    }
};

/// Borrowed live registry. Invalidate iterators before mutating the registry.
/// Action values returned here use the registry allocator unless indicated.
pub const View = struct {
    registry: *const Registry,

    pub fn allActionNames(self: View) []const String {
        return self.registry.allActionNames();
    }

    /// The concrete definition is GPUI's TypeId. An unregistered same-name
    /// action must never acquire the registered type's identity.
    pub fn tryResolveAction(self: View, id: TypeId) ?String {
        return if (self.registry.lookup(id.name) == id) id.name else null;
    }

    /// Resolve both aliases and preferred names to an exact type match.
    pub fn matchesName(self: View, command: Action, name: String) bool {
        return self.registry.lookup(name) == command.definition;
    }

    pub fn buildActionType(self: View, id: TypeId) core.ActionBuildError!Action {
        _ = self.tryResolveAction(id) orelse return error.NotFound;
        return id.build(self.registry.allocator, "{}");
    }

    /// Report the requested name along with the error, without allocating
    /// even if the original failure was OutOfMemory.
    pub fn buildAction(self: View, name: String, params: ?String, failure: *?BuildFailure) core.ActionBuildError!Action {
        failure.* = null;
        return self.registry.buildAction(name, params) catch |err| {
            failure.* = .{ .name = name, .cause = err };
            return err;
        };
    }

    /// Iterate the actual installed action types once, skipping alias names.
    pub fn registeredActions(self: View) RegisteredActions {
        return .{ .source = .{ .registry = self.registry } };
    }

    pub fn deprecatedAliases(self: View) Metadata {
        return .{ .registry = self.registry, .kind = .aliases };
    }

    pub fn deprecationMessages(self: View) Metadata {
        return .{ .registry = self.registry, .kind = .messages };
    }

    pub fn documentation(self: View) Metadata {
        return .{ .registry = self.registry, .kind = .documentation };
    }

    /// Unknown names return NotFound. Registered actions without a schema
    /// return null. Free a non-null result with the registry allocator.
    pub fn actionSchemaByName(self: View, name: String) core.ActionBuildError!?[]u8 {
        return self.registry.actionSchemaByName(name);
    }

    /// Includes aliases and entries with no schema in registration order.
    /// The result remains valid after the registry has been destroyed.
    pub fn actionSchemas(self: View, allocator: Allocator) Allocator.Error!ActionSchemas {
        const names = self.allActionNames();
        const items = try allocator.alloc(ActionSchemas.Entry, names.len);
        var initialized: usize = 0;
        errdefer {
            for (items[0..initialized]) |item| if (item.schema) |bytes| allocator.free(bytes);
            allocator.free(items);
        }
        for (names, self.registry.entries.values(), items) |name, id, *item| {
            item.* = .{ .name = name, .schema = if (id.schema) |generate| try generate(allocator) else null };
            initialized += 1;
        }
        return .{ .allocator = allocator, .items = items };
    }
};

/// Allocation-free iterator over either a static inventory or a live registry.
pub const RegisteredActions = struct {
    source: union(enum) { registry: *const Registry, definitions: []const TypeId },
    index: usize = 0,

    pub fn next(self: *RegisteredActions) ?ActionData {
        const entries = switch (self.source) {
            .definitions => |defs| {
                if (self.index == defs.len) return null;
                defer self.index += 1;
                return .fromDefinition(defs[self.index]);
            },
            .registry => |registry| &registry.entries,
        };
        while (self.index < entries.count()) {
            const i = self.index;
            self.index += 1;
            const id = entries.values()[i];
            if (eql(u8, entries.keys()[i], id.name)) return .fromDefinition(id);
        }
        return null;
    }
};

/// Read-only projection of the registry. Alias keys appear only in the alias
/// map. Documentation and deprecation messages use canonical keys exclusively.
pub const Metadata = struct {
    registry: *const Registry,
    kind: enum { aliases, messages, documentation },

    pub const Entry = struct { key: String, value: String };

    fn project(self: Metadata, name: String, id: TypeId) ?String {
        const canonical = eql(u8, name, id.name);
        return switch (self.kind) {
            .aliases => if (canonical) null else id.name,
            .messages => if (canonical) id.deprecation_message else null,
            .documentation => if (canonical) documentationFor(id) else null,
        };
    }

    pub fn get(self: Metadata, name: String) ?String {
        return self.project(name, self.registry.lookup(name) orelse return null);
    }

    pub fn count(self: Metadata) usize {
        var it = self.iterator();
        var total: usize = 0;
        while (it.next() != null) total += 1;
        return total;
    }

    pub fn iterator(self: Metadata) Iterator {
        return .{ .map = self };
    }

    pub const Iterator = struct {
        map: Metadata,
        index: usize = 0,

        pub fn next(self: *Iterator) ?Entry {
            const entries = &self.map.registry.entries;
            while (self.index < entries.count()) {
                const i = self.index;
                self.index += 1;
                const name = entries.keys()[i];
                const value = self.map.project(name, entries.values()[i]) orelse continue;
                return .{ .key = name, .value = value };
            }
            return null;
        }
    };
};

// The built-ins predate reflected metadata in action.zig. Preserve their
// original docs without replacing their special identities or mutating globals.
fn documentationFor(id: TypeId) ?String {
    if (id.documentation) |text| return text;
    if (id == core.definitionFor(core.NoAction)) return
    \\Action with special handling which unbinds the keybinding this is associated with,
    \\if it is the highest precedence match.
    ;
    if (id == core.definitionFor(core.Unbind)) return
    \\Action with special handling which unbinds later bindings for the same keystrokes when they
    \\dispatch the named action, regardless of that action's context.
    \\
    \\In keymap JSON this is written as:
    \\
    \\`["gpui::Unbind", "editor::NewLine"]`
    ;
    return null;
}

/// Owned JSON bytes paired with static action names.
pub const ActionSchemas = struct {
    allocator: Allocator,
    items: []Entry,

    pub const Entry = struct { name: String, schema: ?[]u8 };

    pub fn deinit(self: *ActionSchemas) void {
        for (self.items) |item| if (item.schema) |bytes| self.allocator.free(bytes);
        self.allocator.free(self.items);
        self.* = undefined;
    }
};
