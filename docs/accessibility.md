# Make controls accessible

Start with the [accessibility example](../examples/a11y.zig). From the checkout root, use Zig 0.17.1 to check the tree in a virtual window, then try the controls on a desktop.

```sh
zig build a11y -j1 -- --headless
zig build a11y -j1 -- --window
```

Click the counter twice. Use Tab and Shift-Tab to move between the counter, **Reset** and the switch. Press Enter on **Reset** and confirm that the count returns to zero. Activate the switch and check that its state changes. The [headless checks](../examples/a11y.zig#L106-L161) also exercise increment and decrement requests and inspect the three tasks in the tree.

## Give a control a name and an identity

The following is a replacement for the [Reset button](../examples/a11y.zig#L80-L82) in `Demo.render`. It gives the button a visible keyboard focus border and keeps the painted label out of the tree. The button already supplies the full accessible name.

```zig
row = row.child((try div(Window, a))
    .id("reset").role(.button).ariaLabel("Reset counter")
    .focusable().tabStop(true)
    .px3().py1().roundedMd().bg(rgb(0x585b70)).cursorPointer()
    .border2().borderColor(rgb(0x585b70))
    .focusVisible(gpui.styled(gpui.StyleRefinement{}).borderColor(gpui.white()).finish())
    .onClick(tabs.listen(cx, reset))
    .child(gpui.Text.newInaccessible("Reset")));
```

Here `gpui` is `@import("zgpui")`, `Window` is `gpui.Window` and `a` is `cx.app.allocator`. The example imports `div` and `rgb` from GPUI. [`tabs.listen`](../examples/tab_stop.zig#L42-L65) is a local helper that keeps a weak reference to the view and calls its method during an update.

- **Identity.** [`id`](../src/div/builders.zig#L40-L45) contributes to the element path. The example’s `root` and `reset` IDs stay fixed when the count changes. Wrappers without IDs contribute no path component. Keep each path unique within a frame. A debug build reports [`DuplicateNodeId`](../src/a11y/tree.zig#L283-L292) if two nodes collide. The optional `accessibilityId` sets an author-provided identifier and does not replace `id`.
- **Role and state.** A div needs an ID and a meaningful [role](../src/div/builders.zig#L328-L346) to contribute a node. A plain wrapper and a div with `.generic_container` stay out of the tree. Use a stable label and report state separately. The [switch](../examples/a11y.zig#L88-L93) uses `.role(.@"switch")` and `.ariaToggled(if (self.enabled) .true else .false)`.
- **Repeated text.** [`gpui.text(@src(), label)`](../src/text.zig#L45-L68) derives its ID from the call site. For siblings created by a loop, use `gpui.Text.init(gpui.ElementId.namedUsize("task", task_id), label)` or give each parent its own ID. Prefer a persistent record key when rows move. The [fixed task list](../examples/a11y.zig#L95-L102) uses the index because the order is fixed. Pass one-based positions to `ariaPositionInSet`. The [tree stores zero-based positions](../src/a11y/types.zig#L476-L484).
- **String lifetime.** A text element borrows a byte slice until layout. If a formatted label lives in a local buffer, give the element an owned `gpui.SharedString` as the [counter does](../examples/a11y.zig#L68-L79).

## Route pointer, keyboard and assistive input

An accessibility request targets a node and carries a [`gpui.AccessibleAction`](../src/a11y.zig#L27-L31). A normal key binding dispatches a typed application action through the focus path. Use the same state change for each input method.

For buttons, `onClick` registers the click behavior used by pointer and accessible activation. For an adjustable control, publish the value and supported changes. These are the builder calls from the [spin button](../examples/a11y.zig#L72-L75).

```zig
.ariaLabel(label).ariaNumericValue(@floatFromInt(self.count)).ariaMinNumericValue(0)
.onA11yAction(.increment, tabs.listen(cx, increment)).onA11yAction(.decrement, tabs.listen(cx, decrement))
```

The [handlers](../examples/a11y.zig#L39-L57) receive optional action data, update the view and call `cx.notify()`. A click uses the same increment handler. Decrement enforces the lower bound. Publishing the minimum alone cannot enforce it.

Some tools request an absolute value. For example, [Windows UI Automation](../src/windows_window/accessibility.zig#L602-L605) reports a numeric range as read-only unless the node advertises `.set_value`. To make the range editable, register a handler for that action too. Check for [`.numeric_value` data](../src/windows_window/accessibility.zig#L667-L672), validate the number against your control’s bounds and update the view.

Make the control focusable and include it in tab order. Keep a focus handle on the view, track it on the root and [bind Tab and Shift-Tab](../examples/a11y.zig#L127-L135) to handlers that call [`focusNext` and `focusPrev`](../examples/a11y.zig#L33-L38). Give keyboard focus a visible style. Check text contrast at larger sizes and check [`cx.app.reduceMotion()`](../src/app.zig#L995-L1003) when animating a state change.

## Expose parts of a custom element

A custom element can add nodes after prepaint, once it knows the bounds of the parts it draws. For example, a chart can provide a text summary as a child. An interactive div accepts a builder callback through `.a11ySyntheticChildren(addSummary)`.

```zig
fn addSummary(builder: *gpui.A11ySubtreeBuilder) !void {
    const id = builder.syntheticNodeId("summary");
    _ = try builder.pushChild(id, .text("Three tasks completed"));
}
```

Use a stable key for each child. [`parentNode()`](../src/a11y/tree.zig#L420-L432) gives access to the parent during construction, for example to set text selection using the IDs of synthetic text runs. A custom element can implement `a11yRole`, `writeA11yInfo` and `a11ySyntheticChildren`. The last hook also receives the prepaint state. See the [element trait test](../src/element_traits/tests.zig#L497-L545) and [text-run and selection test](../src/a11y/tests.zig#L546-L589).

## Inspect desktop roles and values

The GPUI tree is the common input to the native adapters. Verify the result with
the platform’s accessibility tools, including the actual controls in your app.

- On macOS, check the label, title and value separately. A list option or
  static label can expose its text through the value.
- On Windows, check the control pattern and selection container. Radio buttons
  use the SelectionItem pattern. A zero-based list position becomes one-based
  in UI Automation. List items can inherit their set size from a parent.
- On Linux, inspect the AT-SPI role and states together. A switch exposes the
  toggle button role and pressed state. Images expose their description and
  screen or window coordinates through the Image interface.

## Test the tree and the desktop adapter

Run `zig build examples-test -j1` to exercise the example tests. The [counter test](../examples/testing.zig#L245-L277) activates accessibility and drives a click through a virtual window.

```zig
try visual.simulateAccessibilityActivation();
try visual.runUntilParkedWithFrame();
try visual.update(Buttons.clickPlus);
try visual.runUntilParkedWithFrame();
try t.expectEqual(1, try cx.readWindow(h, Counter.read));
```

Inside `Buttons.clickPlus`, inspect `w.a11y.lastA11yTreeUpdate()`, find a button by role and label, check `supportsAction(.click)` and submit a request containing its node ID. The [returned update](../src/a11y.zig#L217-L224) is borrowed until the next capture or teardown. If it is null, check that accessibility was activated and a frame completed. If the tree exists but a control is absent, check its ID and role first.

Test the shipped app with a screen reader on each target. Check the name, value, available actions and focus after each change. The adapters expose different sets of actions.

| Target | Native check |
|---|---|
| macOS | Try VoiceOver. [`zig build appkit-test`](../src/appkit_test.zig#L54) exercises a hidden AppKit window and an accessibility press on a Mac with a display. |
| Windows | Try Narrator. [The native Windows test](../src/windows_platform/runtime_tests.zig#L139) in `zig build test` uses UI Automation to find a control and invoke it. |
| Linux and FreeBSD | Try Orca with the [AT-SPI service](../src/linux_native/README.md#screen-readers) on X11 or Wayland. The [private bus test](../src/linux_accessibility/CI.md) runs on Linux. |
| Web and iOS | These hosts do not currently publish the GPUI tree to browser or UIKit accessibility APIs. A passing virtual tree test covers the control logic only. |

See [platform setup](platforms.md) and the [pinned GPUI accessibility guide](https://github.com/zed-industries/gpui/blob/17109f07a5a7f75b484de73404341b40497c957a/docs/src/app/accessibility.md).
