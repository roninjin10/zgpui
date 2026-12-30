# Build an interactive Zig application

Start with a counter you can click, add a Home shortcut to reset it, then test the shortcut without opening a desktop window. The same counter shows how to schedule a view update for a later turn of the event loop.

## Run the counter in your own project

Use Zig 0.17.1. Follow the [desktop setup](../README.md#start-a-desktop-application) in a new project through the two lines that import the `zgpui` module in `build.zig`. Stop before copying Hello World. The commands below run in your **project directory**. They assume one installed version in Zig’s default `zig-pkg` directory.

Copy the [counter](../examples/testing.zig), [application runner](../examples/runner.zig), and [shared helpers](../examples/view_example/support.zig) so you can change them without editing the package.

```sh
mkdir -p src/view_example
cp zig-pkg/zgpui-*/examples/testing.zig src/counter.zig
cp zig-pkg/zgpui-*/examples/runner.zig src/
cp zig-pkg/zgpui-*/examples/view_example/support.zig src/view_example/
```

Replace the generated `src/main.zig` with this entry point.

```zig
const std = @import("std");
const runner = @import("runner.zig");
const counter = @import("counter.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    try runner.run(counter, init, args[1..]);
}

test {
    _ = counter;
}
```

```sh
zig build run -j1 -- --headless
zig build test -j1 --summary all
```

The first command opens a virtual window, sends Up and Down, clicks both step buttons, and checks the count after each input. It exits when the checks pass. The `test` block brings the counter’s tests into the generated executable’s test suite.

To use a desktop window, replace `--headless` with `--window`. Try ↑, ↓, **+** and **−**. **Load** sets the count to 100. **Reload** adds 50.

## Follow one update

1. The [runner](../examples/runner.zig#L28-L65) creates the platform application and calls [`launch`](../examples/testing.zig#L167-L181). This registers key bindings and passes `Counter.make` to `cx.openWindow`.
2. [`Counter.make`](../examples/testing.zig#L17-L40) creates an `Entity(Counter)`, gives its focus handle to the window, and returns the entity. The window owns the root. The count lives on the entity across frames.
3. [`render`](../examples/testing.zig#L130-L151) builds a new `Div` tree from the current count. The root tracks the same focus handle and gives the focused subtree the key context `"Counter"`. Up maps to `Increment` in that context.
4. The key handler and the **+** button both call [`increment`](../examples/testing.zig#L48-L55). It changes `self.count` and calls `cx.notify()`. GPUI can then redraw the view with the new value.

## Add a reset shortcut

Make these edits in `src/counter.zig`. For a parameterless action, use `gpui.UnitAction` where Rust GPUI uses `actions!`. Declare it beside `Increment` and `Decrement`.

```zig
const Reset = gpui.UnitAction("counter::Reset");
```

Inside `Counter`, beside `increment`, add the handler.

```zig
fn reset(self: *Counter, _: *const Reset, _: *Window, cx: *Cx) !void {
    self.count = 0;
    cx.notify();
}
```

Add this line inside `bindKeys` to map the Home key to the action.

```zig
try ui.bind(cx, "home", Reset, "Counter");
```

In `Counter.render`, insert the following line immediately before the existing `Increment` listener in the root’s builder chain.

```zig
.onAction(Reset, ui.listen(cx.handle, Reset, reset))
```

At the end of the [focus dispatch test](../examples/testing.zig#L203-L228), **after** the click loop, the counter reads 150. Send Home and check the new count before the test’s closing brace.

```zig
try visual.simulateKeystrokes("home");
try t.expectEqual(0, try cx.readWindow(h, Counter.read));
```

Run `zig build test -j1 --summary all` again. The test sends the key through the rendered window, so it checks the binding, focus path and handler together. If Home does nothing, check that `trackFocus` uses the handle passed to `w.focus` and that both key context strings match exactly.

## Port a Rust view and manage its lifetime

Rust’s `Entity<T>` becomes `gpui.Entity(T)`. A view supplies a `pub fn render` method. In the counter, `Cx` is `gpui.Context(Counter)`, `cx.app` gives access to application services, and `w` is the current window. See the [Rust API guide](rust-api.md) for other translations.

- **Update state.** Borrow a value briefly with `read`. Use `update` for mutations and the context passed into that callback. Keep the context and borrowed pointers inside the callback. The [entity example](../examples/entities.zig#L24-L41) groups two edits into one notification. Use `cx.emit` for a typed event. The [event test](../examples/testing.zig#L183-L201) shows when subscribers see it.
- **Keep an owner.** Copying an entity handle by assignment leaves the reference count unchanged. Use `try handle.clone()` for another strong entity reference and `deinit()` once per owner. A [retained div callback](../src/div/callback.zig#L1-L24) takes ownership when passed by value. If you pass a pointer, its target must outlive the listener. The example’s [`ui.listen` helper](../examples/view_example/support.zig#L23-L47) plays the role of Rust’s `cx.listener`. It stores a weak handle and upgrades it for each dispatch.
- **Handle errors and teardown.** Use `try` to propagate failures. In `Counter.make`, `errdefer` releases the entity if focusing fails. On success the window takes ownership. `Counter.deinit` releases its subscription and focus handle. The runner checks callback errors with `application.check()` and uses `defer application.deinit()` so cleanup runs even on errors.

## Schedule work

[`Counter.schedule`](../examples/testing.zig#L57-L90) calls `cx.app.spawn(work)`. Its foreground job stores an `AsyncApp` and a `WeakEntity(Counter)`. The job updates the counter on a later scheduler turn. It treats a released entity or a shutting-down app as normal completion and propagates other errors.

Keep a [task handle](../src/scheduler/core.zig#L604-L638) when you need its result or want to cancel it. Calling `deinit()` requests cancellation of unfinished work. The buttons call `detach()` to let work continue after the handler returns. For slow computation or blocking I/O, use the background executor. The [two-peer test](../examples/testing.zig#L358-L445) queues data in the background and applies it in a foreground entity update.

## Go beyond buttons

| Goal | Where to start |
|---|---|
| Edit text | [`TextInput`](../examples/input.zig#L315-L348) installs an `ElementInputHandler` during paint. Keep platform UTF-16 ranges separate from UTF-8 byte offsets and [move by grapheme](../examples/input.zig#L38-L60). |
| Draw custom content | [Painting](../examples/painting.zig#L193-L251) records points on drag. A `gpui.canvas` paint callback draws paths. The surrounding div handles pointer events, including release outside the drawing area. |
| Support assistive technology | [Accessibility](../examples/a11y.zig#L58-L101) gives a counter a stable ID, a spin-button role, a label, numeric state and increment/decrement handlers. The [counter test](../examples/testing.zig#L245-L277) activates accessibility, clicks through the tree and checks the resulting state. |
| Test asynchronous UI | Use [`TestAppContext` and `VisualTestContext`](../examples/testing.zig#L203-L243) to drive a virtual window. Call `runUntilParked()` to drain runnable work and `runUntilParkedWithFrame()` when assertions need a fresh frame. |
