//! Entity-backed view with caller-supplied props. Zig rewrite under
//! Apache-2.0 of the custom View pattern described in crates/gpui/src/view.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const entity = @import("../entity.zig");
const app = @import("../app.zig");
const elem = @import("../element.zig");
const common = @import("../element/common.zig");

fn Stored(comptime F: type) type {
    return if (@typeInfo(F) == .@"fn") *const F else F;
}

/// Takes ownership of the entity and callback. A pointer callback borrows
/// its target. A callback value can own props and implement deinit. Its
/// call method receives (*T, *Window, *Context(T)) during an entity update.
/// The result must own or independently borrow everything it uses after
/// conversion to AnyElement. The callback is dropped after conversion.
pub fn withView(handle: anytype, callback: anytype) WithView(@TypeOf(handle).Value, @TypeOf(callback)) {
    return .init(handle, callback);
}

/// A consuming View. Parent props can change without notifying the entity,
/// so this adapter deliberately participates in uncached layout.
pub fn WithView(comptime T: type, comptime Callback: type) type {
    const F = Stored(Callback);
    return struct {
        const Self = @This();
        handle: entity.Entity(T),
        callback: F,

        pub fn init(handle: entity.Entity(T), callback: F) Self {
            return .{ .handle = handle, .callback = callback };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            common.drop(allocator, &self.callback);
            self.handle.deinit();
        }

        pub fn entityId(self: *const Self) entity.EntityId {
            return self.handle.entityId();
        }

        pub fn render(self: Self, window: anytype, cx: *app.App) anyerror!elem.AnyElement(@TypeOf(window.*)) {
            const W = @TypeOf(window.*);
            const E = elem.Elements(W);
            const Update = struct {
                callback: *F,
                win: *W,

                pub fn call(update: *@This(), value: *T, context: *app.Context(T)) anyerror!E.AnyElement {
                    const f = if (comptime @typeInfo(F) == .pointer) update.callback.* else update.callback;
                    return E.intoAnyElement(try common.unwrap(entity.invoke(f, .{ value, update.win, context })));
                }
            };
            var owned = self;
            const arena = elem.elementArena() catch |err| {
                owned.deinit(std.heap.page_allocator);
                return err;
            };
            defer owned.deinit(arena.allocator);
            var update = Update{ .win = window, .callback = &owned.callback };
            return cx.updateEntity(&owned.handle, &update);
        }
    };
}
