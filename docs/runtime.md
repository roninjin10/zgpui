# State, views and tasks

The [first application](application.md) keeps its count in a view. To see what survives a redraw, run these programs from the zgpui checkout with Zig 0.17.1.

```sh
zig build entities -j1
zig build view_example -j1 -- --headless
zig build testing -j1 -- --headless
zig build examples-test -j1 --summary all
```

## Choose where state lives

- **Shared model or view.** Keep a `gpui.Entity(T)`. Use `try app.create(value)` for a ready value. It takes ownership on success. Use `try app.new(T, build)` when [construction](../src/app.zig#L1268-L1314) needs the final entity ID or a [subscription to itself](../examples/testing.zig#L23-L37). Clean up any partially constructed value inside the builder on error. If you need the ID before the build, split creation into `reserveEntity` and `insertEntity`.
- **Local control state.** The [editor form](../examples/view_example.zig#L53-L95) calls `w.useState(Editor, @src(), cx.app, notesEditor)` during render and releases the returned handle with `defer`. The window keeps a handle under the current element path and call site. For rows created at one call site, use [`useKeyedState`](../src/element/state.zig#L322-L363) with a stable row ID so that state follows the row when it moves.
- **A single frame.** A view renders through `self: *T` and `*gpui.Context(T)`. A Rust `RenderOnce` component such as [`CursorReadout`](../examples/view_example.zig#L17-L29) receives `self` by value and `*gpui.App`. Its `render` releases the editor clone it received. For custom layout, [`EditorText`](../examples/view_example/example_editor.zig#L271-L331) requests a height, shapes lines in `prepaint` and uses them in `paint`. Its `PrepaintState.deinit` releases those lines.

If a parent owns a child, keep the reverse link weak with `parent.downgrade()` to avoid a reference cycle. [`try weak.upgrade()`](../src/entity.zig#L1307-L1319) returns an owned entity or `null` after release. Deinitialize the weak handle too.

## Use the context of the current update

A handler receives temporary pointers. Keep handles for later work. Inside nested callbacks use the new arguments, even when the outer callback has its own context.

| Operation | What the callback can use |
|---|---|
| `entity.readWith(app, read)` | `*const T` and `*const gpui.App` for a short read. Return a copy of the data you need. |
| `entity.update(app, edit)` | `*T` and `*gpui.Context(T)`. Use `cx.app` for app services. Call `cx.notify()` explicitly when an edit affects rendering or observers. |
| [`windowHandle.update(app, edit)`](../src/application/handles.zig#L112-L129) | `*V` for the root view, `*gpui.Window` and `*gpui.Context(V)`. Use this window directly. Re-entering a busy window fails with `error.WindowBusy`. A closed window returns `error.WindowClosed`. |

For an entity that can move between windows, [`entity.updateIn`](../src/window_context.zig#L407-L432) with a `WindowContext` uses its most recently published window. If that window is missing or busy, expect `error.NoCurrentWindow`.

An update [leases its entity](../src/app.zig#L1321-L1334) until the callback returns. Reading it again through `readWith` or trying another update during the lease returns `error.AlreadyLeased`. Plain [`read`](../src/entity.zig#L715-L734) panics on invalid access. Read the supplied `*T` directly. To replace the entire value, [`write`](../src/entity.zig#L1180-L1186) consumes the replacement even on failure and notifies on success.

## Choose a notification or an event

[`entities.zig`](../examples/entities.zig#L24-L41) prints `count=2 notifications=1`. Each increment calls `cx.notify()`. The observer reads the final value once because duplicate pending notifications for this entity coalesce.

```zig
var watch = Watch{};
var subscription = try app.observe(&counter, &watch);
defer subscription.deinit();
{
    app.startUpdate();
    defer app.finishUpdate();
    try counter.update(&app, Counter.increment);
    try counter.update(&app, Counter.increment);
}
try app.checkEffects();
```

The outermost [`finishUpdate`](../src/app.zig#L1005-L1026) flushes effects even when the callback fails. An error leaves prior mutations in place. `checkEffects` surfaces errors recorded during delivery. The subscription borrows `&watch` here. Cancel it before `watch` leaves scope. [`detach`](../src/subscription.zig#L58-L69) leaves the callback registered, so detached listeners need longer-lived data.

Use `subscribe` and `try cx.emit(event)` when every occurrence matters. The [two-counter example](../examples/ownership_post.zig#L16-L34) registers through the subscriber’s context. Its sender calls both `notify` for observers and `emit` for subscribers. [Each emission](../src/app.zig#L1353-L1364) transfers its payload on success. In the [event test](../examples/testing.zig#L183-L201), the emitter still sees 42 after `emit`. Once the lease ends, its subscriber changes the count to 999.

## Return from asynchronous work

Use an application or test runtime for tasks. A standalone `App.init` like the one in `entities.zig` has no scheduler attached and [`spawn`](../src/app/tasks.zig#L22-L67) returns `error.NoApplication`.

- `cx.spawn(factory)` on an entity supplies a borrowed `*const gpui.WeakEntity(T)` and `*gpui.AsyncApp`. [`cx.spawnIn(w, factory)`](../src/window_context/tests.zig#L435-L459) supplies the weak entity and `*gpui.WindowContext`. Its [`update` callback](../src/window_context.zig#L380-L390) takes the window and app. The [`AsyncWindowContext`](../src/application/handles.zig#L133-L164) obtained separately with `try w.toAsync()` passes a borrowed root view first, then the window and app. Release this separately acquired context with `deinit()`.
- For a Rust async loop, see the [cursor timer](../examples/view_example/support.zig#L91-L128). Its Zig future polls a timer with the supplied waker, returns while pending and updates the weak target when ready. A released target or app shutdown ends the loop. Other errors fail the task. The [editor](../examples/view_example/example_editor.zig#L200-L218) retains the task and cancels it when blinking stops.
- For background computation, send owned inputs or synchronize shared data. The [two-peer test](../examples/testing.zig#L358-L438) protects inboxes with a mutex, keeps them alive through delivery and applies queued changes in foreground updates.

## Test timing and cleanup

Use [`TestAppContext.single`](../examples/testing.zig#L230-L243) for a model. Drain ready jobs with `runUntilParked` and [advance simulated time](../src/test_context/session.zig#L326-L331) with `advanceClock` for timers. For [input](input.md), attach `VisualTestContext` to a headless window. [`runUntilParkedWithFrame`](../src/test_context.zig#L240-L253) drains work, delivers scheduled frames once and drains any work they trigger.

For [repeatable tests](../src/property_test.zig#L16-L35), `gpui.gpuiTest` accepts `SEED` and `ITERATIONS`. Use `gpui.propertyTest` to generate and shrink inputs. Replay a failing case with the printed `GPUI_PROPTEST_REPLAY` token.

To catch new entities that outlive a test, take a [`leakDetectorSnapshot`](../src/test_context/entities_tests.zig#L40-L57), close the view, release any clones, flush effects and call `assertNoNewLeaks` with the snapshot. [Release the snapshot](../src/entity.zig#L118-L142) with `deinit()`. A [weak handle](../src/entity.zig#L1028-L1056) can already fail to upgrade while final cleanup is pending. Call `assertReleased` only after that cleanup.

## Driving local tasks

Use the app's foreground executor for normal UI work. For a host with its own event loop, create a `gpui.ForegroundSession` on the thread that runs the UI. Its `executor()` returns an owned foreground executor. The lower-level `gpui.scheduler.LocalSession` accepts a scheduler and returns a local executor. Release each executor with `deinit()`.

- Use `init(dispatcher, .{ .context = ptr, .notify = notify })` for one notification per turn. Post the supplied dispatch policy to the event loop. Run `turnKind(.normal)` for normal work and `turnKind(.idle)` for idle work. `nextIdleTurn()` reports the earliest timeout.
- Use `withWake(dispatcher, .{ .context = ptr, .wake = wake })` to combine notifications. On wake, call `turn()` until the queue is empty or the host reaches its frame budget. Call `rearmOrWake()` to request another wake if work remains. When both queues have work, three normal turns run for each idle turn. For a threaded host, `dispatcher.runSessionUntilIdle(session)` also handles worker handoffs.

Callbacks can run on producer threads. Keep the callback context alive until all producers have stopped. Run turns and call `close()` on the owner thread. Closing cancels pending work. Call `deinit()` once to close and release the session. In tests, `cx.driver()` and `withDriver` share the existing deterministic scheduler. The previous Zig scheduler accessors remain available.
