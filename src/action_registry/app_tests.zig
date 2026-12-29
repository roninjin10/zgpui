//! App integration tests for the Apache-2.0 Zig rewrite of
//! crates/gpui/src/app/actions.rs and crates/gpui/src/action.rs.
//! Import this test module from a target with the regular GPUI dependencies.
const std = @import("std");
const testing = std.testing;
const ar = @import("../action_registry.zig");
const KeyBinding = @import("../keymap.zig").KeyBinding;
const Keystroke = @import("../keystroke.zig").Keystroke;
const DispatchTree = @import("../key_dispatch.zig").DispatchTree;

/// Exercise registry integration in the application's own dependency graph.
pub fn AppTests(comptime App: type) type {
    return struct {
        test "action registry App installs typed handlers and dispatches a cloned keymap action" {
            const a = testing.allocator;
            const Editor = ar.actions("editor", .{ .Undo, .Redo });
            const Paste = ar.deriveAction([]const u8, .{
                .namespace = "editor",
                .name = "Paste",
                .deprecated_aliases = &.{"editor::Insert"},
                .documentation = "Paste text.",
            });
            const Local = ar.deriveAction(u8, .{ .name = "Local", .no_register = true, .no_json = true });
            const Commands = ar.Inventory(.{ Editor, Paste, Local });
            var app = try App.init(a, testing.io);
            defer app.deinit();
            // The dispatch tree retains the address of the App's original registry.
            var tree = DispatchTree.init(a, &app.keymap, &app.actions);
            defer tree.deinit();
            tree.global_action = app.globalActionListener();
            try Commands.install(&app.actions);
            try testing.expectEqualStrings("Paste text.", ar.inspect(&app).documentation().get("editor::Paste").?);
            try testing.expectError(error.NotFound, app.buildAction("Local", null));
            try testing.expectError(error.DuplicateAction, Commands.install(&app.actions));
            try testing.expectEqual(ar.definitionFor(Paste), tree.action_registry.lookup("editor::Insert").?);

            var received: usize = 0;
            const Handler = struct {
                count: *usize,

                pub fn call(self: *@This(), paste: *const Paste, _: *App) !void {
                    try testing.expectEqualStrings("cloned", paste.value);
                    self.count.* += 1;
                }
            };
            {
                var json = "\"cloned\"".*;
                const paste = try app.buildAction("editor::Insert", &json);
                defer paste.deinit(a);
                @memset(&json, 0);
                try testing.expect(!app.isActionAvailable(paste));
                try app.onAction(Paste, Handler{ .count = &received });
                try testing.expect(app.isActionAvailable(paste));
                var binding = try KeyBinding.init(a, "ctrl-v", paste, null);
                defer binding.deinit(a);
                try app.bindKeys(&.{binding});
            }

            var stroke = try Keystroke.parse(a, "ctrl-v");
            defer stroke.deinit(a);
            const hits = try app.keymap.bindingsForInput(a, &.{stroke}, &.{});
            defer hits.deinit(a);
            try testing.expectEqual(1, hits.bindings.len);
            const bound = hits.bindings[0].action;
            try testing.expect(ar.matches(bound, Paste{ .value = "cloned" }));
            try testing.expect(!ar.matches(bound, Paste{ .value = "other" }));
            app.dispatchAction(bound);
            try testing.expect(!try tree.dispatchAction(null, bound));
            try app.checkEffects();
            try testing.expectEqual(2, received);

            var second = try App.init(a, testing.io);
            defer second.deinit();
            try testing.expectError(error.NotFound, second.buildAction("editor::Paste", null));
            try testing.expect(!second.hasGlobalActionListener(bound));
        }

        test "action registry no_register leaves typed App dispatch available" {
            const Local = ar.deriveAction(u32, .{ .name = "Local", .no_register = true, .no_json = true });
            const Handler = struct {
                result: *u32,
                pub fn call(self: *@This(), local: *const Local, _: *App) void {
                    self.result.* = local.value;
                }
            };
            var app = try App.init(testing.allocator, testing.io);
            defer app.deinit();
            try ar.Inventory(.{Local}).install(&app.actions);
            const local = try ar.Action.init(testing.allocator, Local{ .value = 73 });
            defer local.deinit(testing.allocator);
            var result: u32 = 0;
            try app.onAction(Local, Handler{ .result = &result });
            try testing.expect(app.isActionAvailable(local));
            try testing.expect(ar.inspect(&app).tryResolveAction(local.definition) == null);
            try testing.expectError(error.NotFound, app.buildAction("Local", "73"));
            app.dispatchAction(local);
            try app.checkEffects();
            try testing.expectEqual(73, result);
        }
    };
}
