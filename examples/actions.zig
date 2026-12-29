const std = @import("std");
const gpui = @import("zgpui");

const SelectNext = struct {
    pub const action_name = "editor::SelectNext";
    replace_newest: bool,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var registry = try gpui.ActionRegistry.init(allocator);
    defer registry.deinit();
    try registry.register(SelectNext);
    const action = try registry.buildAction("editor::SelectNext", "{\"replace_newest\":true}");
    defer action.deinit(allocator);
    const select = action.cast(SelectNext) orelse return error.UnexpectedAction;
    if (!select.replace_newest) return error.UnexpectedPayload;
    std.debug.print("{s} replace_newest={}\n", .{ action.name(), select.replace_newest });
}
