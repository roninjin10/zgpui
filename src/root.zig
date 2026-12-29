//! zgpui, a Zig rewrite of GPUI.
const action = @import("action.zig");

pub const Action = action.Action;
pub const ActionBuildError = action.ActionBuildError;
pub const ActionRegistry = action.ActionRegistry;
pub const NoAction = action.NoAction;
pub const Unbind = action.Unbind;
pub const UnitAction = action.UnitAction;
pub const isNoAction = action.isNoAction;
pub const isUnbind = action.isUnbind;

test {
    _ = action;
}
