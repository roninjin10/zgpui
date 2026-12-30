# Public method checks

Run these commands from the package root with Python 3.9 or newer, Git, Zig 0.17.1 and a local checkout of [zed-industries/gpui at 8033604](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37).

```sh
python3 -m unittest discover -s tools/methods
python3 tools/methods/check.py --checkout ../upstream
zig build consumer-test -j2
```

The Python check reads the pinned Git objects in `crates/gpui/src` and compares the result with `examples/consumer_methods_generated.zig`. A dirty upstream working tree cannot redefine the reference. The committed fixture lets downstream Zig tests run offline without Python, Git or Rust.

The Zig check in `examples/consumer_methods.zig` uses only the package import and standard library. It rejects missing and private declarations, constants, non-function placeholders and functions returning a type. A method must take its designated receiver by value, pointer or const pointer, or expose a generic first parameter. The checker also tests named adapters and concrete builders where both are public. For instance, `Element.id` reads an identity through the trait adapter, while `InteractiveElement.id` sets the identity on a builder.

## Scope at the pin

The fixture contains 1,227 distinct owner and method pairs. There are 949 inherent methods across 70 types and 278 methods on 25 traits. Conditional definitions with matching receivers count once. Of the 1,227 entries, 25 use explicitly typed data or callback fields and four use target-specific clipboard checks. Other entries require public function declarations.

The owner lists in `check.py` include windows, application and entity contexts, focus, test contexts, keyboard input, actions, text, image caches, lists, scrolling and element protocols. Trait probes use representative receivers. The AppContext probe checks seven providers. Primary-selection functions are checked on desktop Linux, FreeBSD and illumos. Find-pasteboard functions are checked on macOS. Run native CI on the corresponding targets to exercise both groups.

## How callers migrate

| Rust API | Zig route |
| --- | --- |
| Constructors, reserved words and builder names | Static `new` usually maps to `init`. Entity creation still uses `new`. `defer` maps to `deferCallback`. Modifier constructors use a `Key` suffix where a field already has the short name. |
| Application builders | Supply the platform to `Application.init` or pass typed `ApplicationOptions` to `initWithOptions`. Shared and unshared assets both use `asset_source`. |
| Window handles | Construct a typed handle with its ID. Use `entity` for the root, `downcast` plus `AppContext.readWindow` for an erased read, or `ScopedWindowContext.newWindowEntity` to create an entity in that window. `WindowContext.fromAsync` retains an async handle's context. |
| View and line extensions | Use `Views(Window).cached` for cached entities and `paintLayout` or `paintLayoutBackground` for a bare line layout. |
| Image ownership | The `image_source` functions take the image explicitly. `image_codec.fromLegacyFrames` imports borrowed BGRA frames, skipping empty ones. `frameFromRgba` converts owned pixels. The deprecated delay accessor uses native `frameDuration`. |
| Data, callbacks and variants | KeyBinding accessors, missing-glyph data, ActionData metadata, its build and schema functions, and the separator and submenu variants have typed field checks. Uniform-list decorations use a callback's `call` method. |

The consumer tests also make real calls for element conversion, binding ownership, typed and erased window reads, focus and context lifetimes, closed-window errors and frame conversion. A declaration check alone cannot establish behavior, non-receiver argument types, lifetimes, or the validity of every generic instantiation. Zig exposes a generic parameter as a null type during reflection.

## Updating the fixture

The scanner targets the pinned rustfmt layout. It reads direct functions at four spaces in top-level inherent impls and named trait definitions, including test-support and platform-specific code before conditional compilation. Nested modules, trait implementations, deref forwarding, procedural macros, generated style utilities and unlisted owners are outside this inventory. Review the scanner and source headers again when updating the pin.

To extend coverage, add the Rust owner to `INHERENT` or `TRAITS`. Specify any necessary Zig generic arguments or adapter in `TYPES`, `RECEIVERS`, `MOVED`, `FIELDS` or `NAMES`. A missing owner, stale mapping or conflicting receiver fails the check. Keep an unresolved method visible until the package exposes a valid route. Regenerate, inspect the diff, then repeat the checks above.

```sh
python3 tools/methods/check.py --checkout ../upstream --write
git diff -- examples/consumer_methods_generated.zig
```
