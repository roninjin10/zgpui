# Focus, actions and text input

If a shortcut does nothing, check three things in order. Which element has focus? Which bindings match the path to that element? Which handler consumes the action?

Run these checks from the zgpui checkout with Zig 0.17.1.

```sh
zig build tab_stop -j1 -- --headless
zig build focus_visible -j1 -- --headless
zig build actions keymap -j1
zig build input -j1 -- --headless
```

## Find the target

A window has at most one focused handle. [Create a handle](../examples/input.zig#L361-L372) once with `try app.focusHandle()`, store it on the view and attach it during render with [`.trackFocus(&self.focus_handle)`](../examples/input.zig#L335-L349). Use `try w.focus(&handle, app)` for initial focus and `w.blur()` to clear it. Each owner releases its handle with `deinit()`. A parent can keep a clone to focus a child later.

To port Rust’s `Focusable` trait, implement [`focusHandle`](../examples/testing.zig#L38-L40) and return a clone. From a view update, [`try cx.focusView(&child, w)`](../src/window_context/tests.zig#L955-L971) focuses another entity. [`try cx.focusSelf(w)`](../src/window_context/listeners.zig#L205-L227) defers looking up the current view until its [update lease](runtime.md) ends.

Keyboard actions travel along the rendered path between the window root and the focused element. Siblings are outside that path. If several elements track the same handle, [the last registration](../src/key_dispatch.zig#L550-L553) selects the target. If the handle has no node in the published frame, dispatch [starts at the root](../src/window_keyboard.zig#L421-L428).

| Question | [Window query](../src/window/public/focus.zig#L69-L93) |
|---|---|
| Is this the focused handle now? | `w.isFocused(handle.id)` |
| Did the last frame include it? | `w.isFocusRendered(&handle)` |
| Is focus on this control or a descendant? | `w.containsFocused(&handle)` |
| Is this control on or below the focused element? | `w.withinFocused(&handle)` |

Use [`w.onFocus` and `w.onBlur`](../src/window/public/focus.zig#L169-L193) for that exact handle. Use `onFocusLost` when the rendered focus path disappears. Listen with `onFocusIn` and `onFocusOut` for entry to and exit from a subtree. Moving between its children stays inside. Keep each returned subscription and cancel it with `deinit()` during teardown.

### Make Tab work

[Bind Tab and Shift-Tab](../examples/tab_stop.zig#L10-L22) to actions and call `w.focusNext()` and `w.focusPrev()` in the handlers. The example [focuses the root](../examples/tab_stop.zig#L94-L121) at startup so it can receive the first action. [`tabIndex` orders stops](../examples/tab_stop.zig#L142-L194) with ties in render order. `tabStop(false)` skips a stop. `tabGroup()` lets a group occupy one position while ordering the children inside it.

Use `.focus(style)` for any focused control and `.focusVisible(style)` for a keyboard focus indicator. The [focus test](../examples/focus_visible.zig#L85-L132) checks the painted border after Tab and again after a pointer click.

## Match a binding

A binding maps a keystroke or chord to an action. Its optional predicate tests key contexts along the focus path. In [`keymap.zig`](../examples/keymap.zig#L5-L24), the element context is `Editor mode=full`.

```zig
var binding = try gpui.KeyBinding.init(a, "ctrl-k ctrl-c", .unit("editor::Comment"), "Editor && mode == full");
defer binding.deinit(a);
```

The example checks that Ctrl-K leaves a pending chord and the following Ctrl-C completes it, printing `editor::Comment`. In an app, [`bindKeys`](../examples/view_example/support.zig#L9-L15) copies the binding. On the element, set [`.keyContext`](../examples/testing.zig#L130-L151), track focus and register an action handler.

For overlapping bindings, the [deepest match wins](../src/keymap.zig#L265-L273). A [`null` predicate](../src/keymap.zig#L46-L49) counts as matching at the deepest level, so an unrestricted binding can tie a local one. At equal depth the later registration wins. A [later complete binding](../src/keymap.zig#L345-L355) can also override an older chord prefix.

## Handle or forward an action

Use `gpui.UnitAction` for commands without data. For a payload, [`actions.zig`](../examples/actions.zig#L4-L19) declares a type, registers it, builds a command from JSON and checks the cast. It prints `editor::SelectNext replace_newest=true`.

```zig
const SelectNext = struct {
    pub const action_name = "editor::SelectNext";
    replace_newest: bool,
};
```

For application-wide name lookup, [install the types in `app.actions`](../src/action_registry/app_tests.zig#L14-L56). Keep the action alive while borrowing its payload. Release the action with `deinit(allocator)`. Use [`no_json`](../src/action.zig#L607-L622) for a command available only from code.

The [counter](../examples/testing.zig#L130-L151) handles Up and Down with `.onAction`. Its [listener](../examples/view_example/support.zig#L23-L47) upgrades a weak view handle for each call. The built-in [`cx.listener`](../src/window_context/listeners.zig#L170-L199) follows the same ownership rule. Handlers receive the action by pointer. In a typed view handler use `cx.app` for propagation.

| [Phase](../src/key_dispatch.zig#L693-L718) | Direction | Default and override |
|---|---|---|
| `.captureAction` | Root to target | Continue. Call `cx.app.stopPropagation()` to intercept. |
| `.onAction` | Target to root | Stop. Call `cx.app.propagate()` to pass it on. |

An [app-level `onAction`](../examples/set_menus.zig#L69-L76) can handle a command that reaches the end of bubbling. When key bindings have priority, the [keyboard dispatcher](../src/window_keyboard.zig#L617-L636) tries the next matching binding if the action still propagates.

### Isolate a broken shortcut

1. Send the action directly. [`try w.dispatchActionIn(&handle, action)`](../src/window/public/listeners.zig#L169-L189) dispatches synchronously without moving focus. An unmounted handle has no route, even to global handlers. [`try w.dispatchAction(action)`](../src/window_keyboard.zig#L687-L717) instead queues a clone with the current focus ID. Both bypass binding lookup.
2. Send the keystroke through [`visual.simulateKeystrokes`](../examples/testing.zig#L203-L221). If only direct dispatch works, check the current focus, predicate, competing bindings and any pending chord.
3. For literal text use [`simulateInput`](../src/test_context/input.zig#L78-L112). It sends individual Unicode scalars, including spaces. Test input method composition through the installed input handler.

## Keep text editing and selection in sync

Use `TextInputConfiguration` to set autocorrection, capitalization, suggestions and the action key for the focused editor. By default assistance is off. iOS and web apply all four fields. Wayland sends capitalization, spellcheck and completion hints to the input method, which can ignore them. It waits for ongoing composition to finish before changing hints. Disabling text input takes effect immediately.

Custom platform windows must implement `setTextInputConfiguration`. If the platform has no equivalent, use an explicit no-op as in the headless, X11, Windows and macOS backends.

The [editor](../examples/input.zig#L315-L349) installs `ElementInputHandler(TextInput)` during paint with its bounds and an owned entity clone. If boxing fails, it releases the adapter. [`w.handleInput`](../src/window.zig#L913-L930) takes ownership and releases unfocused registrations.

The platform counts UTF-16 units. The editor stores UTF-8 byte ranges and [moves by grapheme](../examples/input.zig#L27-L59). In `e🙂漢` the emoji spans units 1–3 and bytes 1–5, with exclusive ends. [Composition](../examples/input.zig#L232-L247) replaces the explicit range, otherwise the marked text, otherwise the selection. The new selection is relative to the inserted text.

Notify the platform of [selection or content changes](../examples/input.zig#L110-L126) and call `cx.notify()` to redraw. The [headless check](../examples/input.zig#L492-L540) asks for the composition caret before the next paint and checks the same bounds afterward. This catches stale layout even when the final frame looks correct.
