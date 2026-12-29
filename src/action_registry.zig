//! Zig rewrite under Apache-2.0 of crates/gpui/src/action.rs and
//! crates/gpui_macros/src/{derive_action,register_action}.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Compose the inventory at comptime and install it once per application.
//! All paths use action.zig's concrete types, type tokens and owning Action.
//!
//!     const Editor = actions("editor", .{ .MoveUp, .MoveDown });
//!     const Select = deriveAction(struct { count: u32 = 1 }, .{
//!         .namespace = "editor", .name = "Select",
//!         .deprecated_aliases = &.{"editor::SelectNext"},
//!     });
//!     const Commands = Inventory(.{ Editor, Select });
//!     try Commands.install(&app.actions);
//!     try app.onAction(Editor.MoveUp, onMoveUp);
//!     const command = try app.buildAction("editor::Select", null);
//!     defer command.deinit(app.allocator);
//!     const count = command.cast(Select).?.value.count;
//!
//! Use inspect(&app.actions) for schema, type and metadata queries, including
//! actions registered separately. Application handlers need no adapter.

const std = @import("std");
const core = @import("action.zig");
const derive = @import("action_registry/derive.zig");
const queries = @import("action_registry/queries.zig");
const Allocator = std.mem.Allocator;

pub const Action = core.Action;
pub const ActionRegistry = core.ActionRegistry;
pub const ActionBuildError = core.ActionBuildError;
pub const NoAction = core.NoAction;
pub const Unbind = core.Unbind;
pub const Definition = core.Definition;
pub const TypeId = *const Definition;
pub const definitionFor = core.definitionFor;
pub const Options = derive.Options;
pub const actions = derive.actions;
pub const deriveAction = derive.deriveAction;
pub const actionName = derive.actionName;
pub const View = queries.View;
pub const Metadata = queries.Metadata;
pub const ActionSchemas = queries.ActionSchemas;
pub const inspect = queries.inspect;
pub const BuildFailure = queries.BuildFailure;
pub const ActionData = queries.ActionData;
pub const RegisteredActions = queries.RegisteredActions;
pub const debugAction = queries.debugAction;

/// Include with `test { _ = action_registry.AppTests(App); }` in a target
/// that has the same native libraries and module imports as GPUI.
pub const AppTests = @import("action_registry/app_tests.zig").AppTests;

pub const RegistrationError = Allocator.Error || error{ DuplicateAction, InvalidName };

/// An explicit register_action! entry. This also permits opting a particular
/// no_register type into an inventory, independent of its automatic entry.
pub fn registerAction(comptime T: type) Registration {
    return .{ .action_type = T };
}

const Registration = struct { action_type: type };

// Walk once to size the flat array and once to populate it. Avoid building
// an intermediate tuple for every prefix of a large application's inventory.
fn collect(comptime declarations: anytype, comptime output: ?[]type) usize {
    var n: usize = 0;
    for (std.meta.fieldNames(@TypeOf(declarations))) |field| {
        const item = @field(declarations, field);
        if (@TypeOf(item) == Registration) {
            if (output) |types| types[n] = item.action_type;
            n += 1;
        } else if (@TypeOf(item) == type) {
            if (@hasDecl(item, "inventory_types")) {
                if (output) |types| @memcpy(types[n..][0..item.inventory_types.len], &item.inventory_types);
                n += item.inventory_types.len;
            } else if (!@hasDecl(item, "no_register") or !item.no_register) {
                if (output) |types| types[n] = item;
                n += 1;
            }
        } else {
            n += collect(item, if (output) |types| types[n..] else null);
        }
    }
    return n;
}

/// A deterministic replacement for link-time inventory. Entries may be
/// groups, concrete action types, nested inventories, or registerAction(T).
/// Plain struct, enum and tagged-union actions follow action.zig's protocol.
/// Registration order is declaration order with each alias before its name.
pub fn Inventory(comptime declarations: anytype) type {
    return struct {
        /// The two built-ins are installed exactly once by ActionRegistry.init.
        pub const inventory_types = blk: {
            @setEvalBranchQuota(1_000_000);
            var flat: [collect(declarations, null)]type = undefined;
            _ = collect(declarations, &flat);
            break :blk flat;
        };
        pub const types = [_]type{ NoAction, Unbind } ++ inventory_types;

        /// Concrete type IDs in the same order as types, including built-ins.
        pub const definitions = blk: {
            @setEvalBranchQuota(1_000_000);
            var defs: [types.len]TypeId = undefined;
            for (types, 0..) |T, i| defs[i] = core.definitionFor(T);
            break :blk defs;
        };

        /// Static identities and builders, one per declaration, for offline
        /// inspection. Aliases are metadata, never additional action types.
        pub fn generateListOfAllRegisteredActions() RegisteredActions {
            return .{ .source = .{ .definitions = &definitions } };
        }

        /// Create a standalone registry. The caller owns it and calls deinit.
        pub fn init(allocator: Allocator) RegistrationError!ActionRegistry {
            var result = try ActionRegistry.init(allocator);
            errdefer result.deinit();
            try install(&result);
            return result;
        }

        /// Append the entire inventory or restore the original set and order.
        /// As with register, a mutation may invalidate borrowed name slices.
        pub fn install(registry: *ActionRegistry) RegistrationError!void {
            @setEvalBranchQuota(1_000_000);
            const before = registry.entries.count();
            errdefer registry.entries.shrinkRetainingCapacity(before);
            inline for (inventory_types) |T| try registry.register(T);
        }
    };
}

/// Compare a borrowed typed value without allocating, using the very same
/// partial equality hook as the keymap. An identically named type is distinct.
pub fn matches(command: Action, value: anytype) bool {
    const T = @TypeOf(value);
    if (T == Action) return command.eql(value);
    if (T == Unbind) return command.eql(Action.unbind(value.target));
    return command.eql(.{ .definition = definitionFor(T), .data = .{ .ptr = &value } });
}

test {
    _ = @import("action_registry/tests.zig");
}
