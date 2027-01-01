# Public method, function and constant checks

Use Python 3.9 or newer, Git, Zig 0.17.1 and a local checkout of [zed-industries/gpui at 5a09cf5](https://github.com/zed-industries/gpui/tree/e7aeb804605e8b220d0213e47617e23a5c258b3b). Run the following commands from the package root.

```sh
python3 -m unittest discover -s tools/methods
python3 tools/methods/check.py --checkout ../upstream
zig build consumer-test -j2
```

The Python check compares two files against the pinned Rust source. [The coverage report](coverage.md) lists the checked owners and separates omitted, unresolved and hidden names. [The Zig fixture](../../examples/consumer_methods_generated.zig) gives a migration route for each detected public method, free function and constant. Both files come from committed Git objects, so local edits to the upstream checkout cannot change the reference. The committed fixture lets downstream Zig tests run offline without Python, Git or Rust.

## How the checks work

`catalog.py` finds the named types, traits and re-exports in `crates/gpui/src/gpui.rs`. It follows public modules recursively, including the prelude, colors, the randomized element tree and the two nested profiler modules. It resolves owners by source crate to separate homonyms such as GPUI’s `Action` and AccessKit’s `AccessibleAction`. It reads `gpui`, `gpui_scheduler`, `gpui_shared_string`, `gpui_util`, `refineable` and `bench_metrics`. Aliases for the same owner share one inventory. Conditional definitions with matching receivers count once, as do multiple generic specializations of the same method.

`check.py` maps these names to public Zig APIs. The default mapping uses the owner name and a camelCase method name. Explicit routes cover adapters, receiver types, alternative names, typed data fields and platform-specific methods. Geometry methods with several concrete length types get a check for each specialization. The initial spring builder uses `SpringAnimation(void)` and a targeted spring uses `SpringAnimation(f32)`.

[The downstream consumer](../../examples/consumer_methods.zig) uses the package import, standard library and the public editor example. It rejects missing and private declarations, constants, non-function placeholders and functions returning a type. A method must take its designated receiver by value, pointer or const pointer, or expose a generic first parameter. The consumer checks both an adapter and a concrete builder where both are public. For example, `Element.id` reads an identity through the trait adapter, while `InteractiveElement.id` sets the identity on a builder. `AppContext` uses seven providers. The primary-selection checks run on desktop Linux, FreeBSD and illumos. Find-pasteboard checks run on macOS.

## Functions, constants and generated types

`facade.py` reads exported free-function names and their visibility from the pin. It translates constants directly from the Rust expressions, including durations, window sizes, bucket arrays and the keystroke diagnostic. [The consumer checks](../../examples/consumer_methods_facade.zig) compare both the Zig type and the value. The shared profiler registry is checked by address. Its public handle and other doc-hidden helpers are accounted for separately.

Free-function signatures describe the supported Zig calling convention. The consumer checks parameter count, parameter types, return types and error-union payloads for concrete results. A `null` in the fixture represents an argument or result whose type depends on a generic instantiation. Representative calls exercise element builders, callback storage, a scheduler future, typed test results, the font fallback helper, reflection and Apple surface ownership. The native `blockOn` call needs a non-Wasm target. The CoreVideo surface call needs an Apple target.

The generated-type table in the report traces the source declaration or generator for each previously unresolved owner. It includes the nested `Unbind` tuple struct and the scheduler's re-export of `web_time::Instant`. The checks tie refinements to their concrete base types, compare cursor iteration with the Rust variant order, validate both special actions and exercise named and unnamed flag iteration. The four flag declarations use the exact names and wire bits in `platform.rs` and its two submodules. `fromName` accepts GPUI's uppercase spelling. `iterNames` exposes unconsumed bits through `remaining`. `iter` yields any unknown bits together as a final value.

## How callers migrate

| Rust API | Zig route |
| --- | --- |
| Constructors, reserved words and builders | Static `new` usually maps to `init`. Entity creation still uses `new`. `defer` maps to `deferCallback`. Field conflicts use names such as `withInset`, `isCapture` and `controlKey`. |
| Application builders | Supply the platform to `Application.init` or pass typed `ApplicationOptions` to `initWithOptions`. Shared and unshared assets both use `asset_source`. |
| Window handles | Construct a typed handle with its ID. Use `entity` for the root, `downcast` plus `AppContext.readWindow` for an erased read, or `ScopedWindowContext.newWindowEntity` to create an entity in that window. `WindowContext.fromAsync` retains an async handle's context. |
| View, scene and line extensions | Use `Views(Window).cached` for cached entities, `reportSceneStats` for a scene, and `paintLayout` or `paintLayoutBackground` for a bare line layout. |
| Geometry and text | `Bounds.union` uses `unite`. `centered` and `maximized` are free functions. `FontMetrics` conversions use the `Px` suffix. `Rems.fromPixels` reads the window's rem size. |
| Image ownership | The `image_source` functions take the image explicitly. `image_codec.fromLegacyFrames` imports borrowed BGRA frames, skipping empty ones. `frameFromRgba` converts owned pixels. `RenderImage.fromOwnedLegacyFrames` takes ownership on success. `delay` returns fractional milliseconds. |
| Actions | `Action` is already erased. Use `cast` to recover the payload. Metadata, build and schema functions are typed fields on `ActionData`. |
| Data, callbacks and variants | Key bindings, display keystrokes, pending-input timing, keyboard layouts, missing glyphs and menu variants use typed fields. Pending-input duration uses nanoseconds. Randomized tree configuration getters correspond to typed fields. Uniform-list decorations use a callback's `call` method. |
| Free functions | Use `Inventory(.{...}).generateListOfAllRegisteredActions()` with the installed action set. Supply allocators and `std.Io` to adapters that own data or block. `observe` accepts the entity handle and its backing `*App`. |
| Easing and profiler APIs | `easeOutQuint` is itself callable. `bounce` and `pulsatingBetween` expose `sample`. The doc-hidden `updateRunningTask` accepts the profiler timestamp, obtained from a scheduler `SpawnTime` through its `instant` field. |
| Module re-exports | The Rust `test` module maps to `testing`. Both `profiler.hang` and `profiler.journal` have root aliases. The generated `styled_reflection` table exposes `methods` and `findMethod` and the result can be invoked directly. |

## Scope and limitations

The report counts distinct, directly written public method names on each exported owner. It includes externally enabled test-support, inspector and platform branches. The scanner targets the pinned rustfmt layout with direct methods in top-level inherent impls and named traits, plus the specific nested feature modules in `sections`. It excludes private members, `pub(crate)`, `#[doc(hidden)]`, `#[cfg(test)]` and unexported owners. A trait method is counted on its trait once, even when many types implement it.

This is a source inventory. It does not follow deref forwarding, interpret arbitrary inline modules, parse external dependency sources or evaluate every cfg combination. A type in the report without a detected method can still expose generated operations, trait implementations or data fields. The generator recognizes a fixed set of source forms at the pin. It records the named macro routes described above and reads the two relevant derive implementations. It does not execute Rust macros. Facade spelling has separate coverage.

Zig reflection alone cannot prove behavior, all argument types, lifetimes or the validity of every generic instantiation. It exposes an `anytype` parameter as a null type. The downstream tests make actual calls for element conversion, binding ownership, window and focus lifetimes, closed-window errors, frame conversion, geometry, a typed spring, fallible tasks, generated colors, fluent tree configuration, profiler event loss and `Style.paint` in a headless window. Run target-specific native tests to validate platform behavior.

## Updating the fixture

Review the source providers, block layout, re-exports, feature gates and unresolved owners whenever the Rust pin changes. Add any required method routes in `check.py` and function signatures or generator handling in `facade.py`. A missing inventory, conflicting receiver or stale explicit mapping fails the Python check. A missing Zig function fails the consumer build. Keep an unresolved method visible until the package exposes a valid route.

Regenerate both files, review the diff and repeat the checks above.

```sh
python3 tools/methods/check.py --checkout ../upstream --write
git diff -- examples/consumer_methods_generated.zig tools/methods/coverage.md
```
