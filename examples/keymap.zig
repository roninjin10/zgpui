//! A chord active only in an editor in full mode.
const std = @import("std");
const gpui = @import("zgpui");

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var binding = try gpui.KeyBinding.init(a, "ctrl-k ctrl-c", .unit("editor::Comment"), "Editor && mode == full");
    defer binding.deinit(a);
    var map = try gpui.Keymap.initWithBindings(a, &.{binding});
    defer map.deinit();
    var context = try gpui.KeyContext.parse(a, "Editor mode=full");
    defer context.deinit(a);
    var prefix = try gpui.Keystroke.parse(a, "ctrl-k");
    defer prefix.deinit(a);
    var suffix = try gpui.Keystroke.parse(a, "ctrl-c");
    defer suffix.deinit(a);

    const partial = try map.bindingsForInput(a, &.{prefix}, &.{context});
    defer partial.deinit(a);
    if (!partial.pending or partial.bindings.len != 0) return error.ExpectedPrefix;
    const matched = try map.bindingsForInput(a, &.{ prefix, suffix }, &.{context});
    defer matched.deinit(a);
    if (matched.pending or matched.bindings.len != 1) return error.ExpectedAction;
    std.debug.print("{s}\n", .{matched.bindings[0].action.name()});
}
