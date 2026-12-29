//! GPUI app/actions.rs. A dispatch takes the listener list out of its
//! bucket, so recursive dispatch cannot re-enter in-flight handlers.
const std = @import("std");
const App = @import("../app.zig").App;
const action = @import("../action.zig");
const dispatch = @import("../key_dispatch.zig");
const invoke = @import("../entity.zig").invoke;
const List = std.DoublyLinkedList;
const Allocator = std.mem.Allocator;
const Action = action.Action;

const Entry = struct {
    node: List.Node = .{},
    invoke_fn: *const fn (*Entry, Action, *App) anyerror!void,
    destroy: *const fn (*Entry, Allocator) void,

    fn init(a: Allocator, comptime T: type, callback: anytype) !*Entry {
        const F = @TypeOf(callback);
        const function = @typeInfo(F) == .@"fn";
        const Holder = struct {
            entry: Entry = .{ .invoke_fn = call, .destroy = deinit },
            callback: if (function) void else F,

            fn call(entry: *Entry, command: Action, cx: *App) anyerror!void {
                const state: *@This() = @fieldParentPtr("entry", entry);
                const f = if (function) callback else if (@typeInfo(F) == .pointer) state.callback else &state.callback;
                return invoke(f, .{ command.cast(T).?, cx });
            }

            fn deinit(entry: *Entry, allocator: Allocator) void {
                const state: *@This() = @fieldParentPtr("entry", entry);
                if (!function and std.meta.hasFn(F, "deinit")) {
                    if (@typeInfo(@TypeOf(F.deinit)).@"fn".param_types.len == 2)
                        state.callback.deinit(allocator)
                    else
                        state.callback.deinit();
                }
                allocator.destroy(state);
            }
        };
        const state = try a.create(Holder);
        state.* = .{ .callback = if (function) {} else callback };
        return &state.entry;
    }
};

pub const Listeners = struct {
    handlers: std.AutoHashMapUnmanaged(*const action.Definition, List) = .empty,
    propagation: dispatch.Propagation = .{},

    pub fn deinit(self: *Listeners, a: Allocator) void {
        var lists = self.handlers.valueIterator();
        while (lists.next()) |list| {
            while (list.popFirst()) |node| {
                const entry: *Entry = @fieldParentPtr("node", node);
                entry.destroy(entry, a);
            }
        }
        self.handlers.deinit(a);
    }

    pub fn register(self: *Listeners, a: Allocator, comptime T: type, callback: anytype) !void {
        try self.handlers.ensureUnusedCapacity(a, 1);
        const entry = try Entry.init(a, T, callback);
        const bucket = self.handlers.getOrPutAssumeCapacity(action.definitionFor(T));
        if (!bucket.found_existing) bucket.value_ptr.* = .{};
        bucket.value_ptr.append(&entry.node);
    }

    pub fn has(self: *const Listeners, def: *const action.Definition) bool {
        const list = self.handlers.get(def) orelse return false;
        return list.first != null;
    }

    pub fn run(self: *Listeners, app: *App, command: Action, with_window: bool) void {
        const bucket = self.handlers.getPtr(command.definition) orelse return;
        var batch = bucket.*;
        bucket.* = .{};
        defer {
            // A callback may have registered more action types, reallocating
            // the map, or installed additional handlers for this command.
            const added = self.handlers.getPtr(command.definition).?;
            batch.concatByMoving(added);
            added.* = batch;
        }
        var node = batch.last;
        while (node) |link| : (node = link.prev) {
            const entry: *Entry = @fieldParentPtr("node", link);
            if (with_window) app.stopPropagation();
            entry.invoke_fn(entry, command, app) catch |err| app.recordEffectError(err);
            if (!app.isPropagating()) break;
        }
    }

    pub fn windowPhase(context: ?*anyopaque, command: Action, phase: dispatch.DispatchPhase, propagation: *dispatch.Propagation) void {
        if (phase.isCapture()) return;
        const app: *App = @ptrCast(@alignCast(context.?));
        const previous = app.active_propagation;
        defer app.active_propagation = previous;
        app.active_propagation = &propagation.active;
        app.global_actions.run(app, command, true);
    }
};
