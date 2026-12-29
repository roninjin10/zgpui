//! Common context, rendering, styling and testing protocols.
//! Import as `const ui = @import("zgpui").prelude;`. Protocols in Zig are
//! explicit adapters, so use `ui.IntoElement(Window, T)` for a concrete type.
//! This module mirrors crates/gpui/src/prelude.rs at 8033604e6b36.
const gpui = @import("root.zig");

pub const AppContext = gpui.AppContext;
pub const BorrowAppContext = gpui.BorrowAppContext;
pub const Context = gpui.Context;
pub const Element = gpui.Element;
pub const GlobalContext = gpui.GlobalContext;
pub const InteractiveElement = gpui.InteractiveElement;
pub const IntoElement = gpui.IntoElement;
pub const ParentElement = gpui.ParentElement;
pub const Refineable = gpui.Refineable;
pub const Render = gpui.Render;
pub const RenderOnce = gpui.RenderOnce;
pub const StatefulInteractiveElement = gpui.StatefulInteractiveElement;
pub const Styled = gpui.Styled;
pub const StyledImage = gpui.StyledImage;
pub const TaskExt = gpui.TaskExt;
pub const VisualContext = gpui.VisualContext;
pub const WindowContext = gpui.WindowContext;
pub const FluentBuilder = gpui.FluentBuilder;
pub const TestBackgroundExecutorExt = gpui.TestBackgroundExecutorExt;
pub const TestForegroundExecutorExt = gpui.TestForegroundExecutorExt;
pub const TestEntityExt = gpui.TestEntityExt;

test "all public prelude adapters are visible through the main package" {
    inline for (@typeInfo(@This()).@"struct".decl_names) |name| {
        _ = @field(@This(), name);
    }
}
