# Using Rust GPUI interfaces from Zig

The package root is `@import("zgpui")`. Import `gpui.prelude` for the smaller set of common protocols. Struct and enum names normally keep their Rust spellings, functions and methods use lower camel case, and fields and enum values use snake case. Zig replaces implicit ownership and Rust trait bounds with explicit moves, clones, borrows and compile-time checks. See the [consumer tests](../examples/consumer.zig) and [example gallery](../examples/gallery.zig).

## Language and tooling differences

The pinned [Rust facade](https://github.com/zed-industries/gpui/blob/aa8d29b82113de65e4460696637b1679405d89bb/crates/gpui/src/gpui.rs) re-exports macros, private derive dependencies and several third-party crates. The table records every entry without a spelling match in Zig. The last column identifies the downstream test exercising each adaptation. `python3 tools/reference.py --require-mapping` checks the table against the raw inventory. Run `zig build consumer-test` to compile every export and run those tests.

| Rust entry | Zig interface | Consumer test |
|---|---|---|
| `action::MacroActionBuilder` | `gpui.registerAction(T)` in an explicit `gpui.Inventory` | action registration and JSON construction |
| `action::MacroActionData` | `gpui.ActionData` includes type identity, builder, schema, aliases and documentation | action registration and JSON construction |
| `action::generate_list_of_all_registered_actions` | `Commands.generateListOfAllRegisteredActions()` for an inventory, or `gpui.action_registry.inspect(&registry).registeredActions()` for a live registry | action registration and JSON construction |
| `anyhow::Result` | Zig error unions such as `!gpui.Action`, with `try`, `catch` and `errdefer` | action registration and JSON construction |
| `elements::__hash_text_macro_location_unstable_do_not_use` | `gpui.ElementId.textSource(@src())` or `gpui.text(@src(), content)` | stable text identity at one source location |
| `gpui_macros::border_style_methods` | `gpui.styled(patch).border1()` and edge-specific builders | style generators preserve independent fields |
| `gpui_macros::box_shadow_style_methods` | `gpui.styled(patch).shadowSm()` and the other presets | style generators preserve independent fields |
| `gpui_macros::cursor_style_methods` | `gpui.styled(patch).cursorPointer()` and the other cursor builders | style generators preserve independent fields |
| `gpui_macros::margin_style_methods` | `gpui.styled(patch).m4()` and per-axis or edge builders | style generators preserve independent fields |
| `gpui_macros::overflow_style_methods` | `gpui.styled(patch).overflowHidden()` and per-axis builders | style generators preserve independent fields |
| `gpui_macros::padding_style_methods` | `gpui.styled(patch).px4()` and per-axis or edge builders | style generators preserve independent fields |
| `gpui_macros::position_style_methods` | `gpui.styled(patch).absolute()` and inset builders | style generators preserve independent fields |
| `gpui_macros::test` | `gpui.gpuiTest` inside a Zig test, with injected contexts and seed control | seeded application and property tests |
| `gpui_macros::visibility_style_methods` | `gpui.styled(patch).invisible()` and `visible()` | style generators preserve independent fields |
| `mod private` | Rust-only hidden dependencies for macro expansion. The Zig package resolves its dependencies internally. | package exports and prelude resolve across the module boundary |
| `mod test` | `gpui.testing`, `gpui.TestAppContext` and `gpui.VisualTestContext` | seeded application and property tests |
| `proptest` | `gpui.propertyTest` with `gpui.property_test` generators, shrinking and Zig replay tokens | seeded application and property tests |
| `subsecond` | `gpui.hot_reload` accepts typed view and component replacements from a development host | development host validates target and revision |

### Ownership and callbacks

An `Entity(T)` owns a strong reference. Use `try handle.clone()` to keep a second owner and call `deinit()` once per owner. A borrowed pointer returned by `read` is for the current read. Perform mutations in `update`. A callback that receives a window already holds that window, so use `try window.root(T)` to get an owned entity. Using the external window handle to enter the same window can return `error.WindowBusy`. Test contexts, typed listeners and task handles follow the same explicit lifetime conventions. See [the input editor](../examples/input.zig).

### Development tools

The built-in development host API checks build ID, process ID and monotonically increasing revision before updating the render table. The host must supply Zig functions compiled with compatible type layouts and keep the code loaded. The [native WebSocket client](../src/hot_reload/development.zig) receives Dioxus development notifications. A Zig host resolves replacement functions in `Host.prepare`. Rust Subsecond machine code has an incompatible ABI. Rust property-test replay files are also incompatible with Zig replay tokens. These differences matter when migrating tooling.

Rust's `HasWindowHandle` and `HasDisplayHandle` correspond to the borrowed `Window.nativeWindowHandle` and `Window.nativeDisplayHandle`. Use `Window.windowHandle` for the GPUI root. Zig spells `defer` as `deferCallback`. For the deprecated `simulate_next_frame`, use `runNextFrameCallbacks`. For `Entity.cached`, use `Window.Views.cached`. The [context adapter](../src/app_context.zig) supplies shared context operations such as `readApp`, `backgroundSpawn` and `updateWindow`.

A spelling match can still hide a signature or behavior difference. This inventory does not measure method coverage, visual fidelity or backend support. The [verification commands](../README.md#parity-target) and platform workflows check those separately.
