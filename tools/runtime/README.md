# Public runtime comparison

Use Zig 0.17.1, Rust 1.100.0, Python 3.9 or later and a clean checkout of GPUI at `17109f07a5a7f75b484de73404341b40497c957a`.

```sh
zig build runtime-trace
python3 tools/runtime/compare.py --checkout ../gpui
```

The [Zig client](../../examples/runtime_trace.zig) imports the public package. The [Rust client](runtime_trace.rs) builds with the reference checkout's Cargo.lock and test-support features. The script temporarily adds a new binary source under gpui_visual_tests, refuses to overwrite an existing file and removes its source on exit. The clients use deterministic test windows and the same inputs.

Both clients start by constructing 32 keymaps with 36 bindings each. An identical sequence of choices combines three commands, targeted unbinding, disabled bindings, four source priorities and nine context predicates. For each map they query six context depths and ten input sequences. The 1,920 shortcut records include pending state, dispatch order and longer chords available to complete the sequence. Another 192 records list the shortcuts displayed for Alpha. Each binding appears as an action initial, a metadata index (9 for absent) and the number of strokes.

Each client performs 129 batches of zero to eight writes. Each write queues duplicate notifications around a typed event. The trace records delivery order, the state observed from each callback, deferred work, a final batch after cancelling the event subscription and the state at release. Twelve input sequences exercise resizing, display scale changes, mouse motion, Unicode scalar input, whitespace in shortcut sequences, modified Tab, click delivery, keyboard modality, hover and a close request.

An accessibility session exposes a panel, a button, a numeric control and a switch. It resizes the window and alternates display scales across eight frames, clicking the button seven times. Both consumers check node identity across frames. They compare role, label, order, device bounds, advertised click, focus and increment actions, numeric values and toggle state. The comparison also requires the expected counter and toggle sequences, so two inactive controls cannot pass by agreeing with one another.

A nested scroll view receives five precise wheel events. The child reports the new offset before the parent listener runs. It stops propagation on the second event. The fourth event tests bubbling at the scroll limit and the fifth reverses direction.

A 100-pixel button sits inside a 50-pixel clipping container. Clicks land outside the button, in its clipped half and in its visible half. Outside mouse-down checks the full button bounds. Outside mouse-up follows the visible hit area. The last click focuses the button. Enter activation stops both key-up listeners, while Space reaches the button and then the parent.

The script compares all output bytes, checks for missing sections and retains both traces in `target/runtime`. Whitespace typed into a window is significant. The Linux visual job uploads the traces with the desktop captures.
