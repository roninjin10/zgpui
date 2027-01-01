# Changelog

## Unreleased

- [GPUI e7aeb804](https://github.com/zed-industries/gpui/commit/e7aeb804605e8b220d0213e47617e23a5c258b3b) adds `RenderImage.fromRgba` for owned straight RGBA8 pixels.

- Wayland, X11 and Linux file dialogs now resolve local file URLs consistently, including escaped dot segments and malformed percent escapes. Wayland preserves literal backslashes in dragged filenames.

- [GPUI aa8d29b8](https://github.com/zed-industries/gpui/commit/aa8d29b82113de65e4460696637b1679405d89bb) keeps the five longest cooperative polls and actions in profiler reports. Poll rankings exclude queue time, and task locations now show source line numbers.

- [GPUI 42cd2bb4](https://github.com/zed-industries/gpui/commit/42cd2bb47c603cdcc5c2c90ee6d6a86cfab55612) lets Windows quit while foreground tasks keep yielding. The event loop repeats quit requests consumed by modal dialogs and resumes pending shutdown work.

- [GPUI 8a0c8c42](https://github.com/zed-industries/gpui/commit/8a0c8c4296a9b58729b9fa4b2e1d485615d8672e) limits foreground work during Windows moves and resizes. The UI checks its 10 ms budget between tasks and recovers failed wake posts before waiting for messages.

- [GPUI 382e75c6](https://github.com/zed-industries/gpui/commit/382e75c69b01a2f2b61de72a81195227dd617765) paces Windows frames on slower monitors using each display’s vertical blank or refresh interval. Moving a window preserves pending frame requests. The intervening upstream commit only changes website tests.

- Cancelling Wayland text composition now clears the marked text without reporting a document deletion. An empty preedit leaves an ordinary selection intact and lets the next frame apply updated input hints.
- Linux pipe reads now share one timeout across all chunks. Wayland sends regular-file clipboard writes to the blocking pool even on filesystems that accept them for polling.

- [GPUI 83aa0dee](https://github.com/zed-industries/gpui/commit/83aa0deeee72712eb20a3a063d6817a65fffef11) requires a text configuration method on every platform window. Custom backends must implement `setTextInputConfiguration`. An explicit no-op is sufficient for unsupported platforms. Wayland sends assistance hints after the frame and defers hint changes during composition.

- Advance the comparison target to [GPUI 5a09cf57](https://github.com/zed-industries/gpui/commit/5a09cf57d011855eba165537805d8cb2b07238e4). The six changes since `17109f07` cover the following behaviors.
  - Wayland clipboard reads share a four-second deadline across formats. Clipboard and file-drop transfers accept up to 512 MiB each. Asynchronous reads and writes to regular files use the blocking pool.
  - AppKit inserts printable Control+Option text after shortcut dispatch. Dragging a mixed list keeps valid file paths.
  - A Windows regression test checks that two minimize messages leave the frame callback available after restore.
  - Linux text metrics measure H and x when the font omits their heights. Draw-order insertion uses the unique containing subtree when one exists.

- Web text fields now give AltGr input priority over conflicting shortcuts. Mac and iOS hardware keyboards keep Option shortcuts first.

- Shortcut completion reuses the typed prefix and context matches across all candidate chords. A single-stroke shortcut that blocks every continuation now stops the search early.

- Compact keybinding selectors such as `Pane>Editor` now match their spaced equivalents. A standalone `>` remains valid as a Vim operator value.

- Deliver the first missing-glyph batch without allocating queue storage. Repeated flushes no longer release the same sink twice.

- Hand-built keybinding predicates using `not_equal` now check the same context stack as parsed `!=` expressions, including inside descendant selectors.

- Use `Menu.role(.window)` and `Menu.role(.services)` for localized macOS menus. Key sequences now respect context depth and reachable actions.
- Upload premultiplied color sprites and deliver missing-glyph reports after releasing font backend locks.

- Tab and Shift-Tab now visit a shared focus handle once, using the last registered index, group and enabled state. Cached subtrees still replay every registration. This backports [GPUI #906](https://github.com/zed-industries/gpui/pull/906).

- Advance the Rust comparison target to [17109f07](https://github.com/zed-industries/gpui/commit/17109f07a5a7f75b484de73404341b40497c957a). Hosts can drive local tasks with `ForegroundSession` or `scheduler.LocalSession`. See [session ownership](docs/runtime.md#driving-local-tasks) for notification and shutdown rules.
- Reconcile hover styles after input and drawing, including cached listeners and identified elements that move beneath a resting pointer.

- Apply simulated resize and bounds requests on the next foreground turn. In tests, drive the scheduler before reading back geometry. Use `simulateSystemAppearanceChange` to test system changes under an application override.
- Cancel queued and parked foreground tasks when their test app closes, even with a shared scheduler. Dropping an entity guard during an app borrow now schedules it on the foreground executor. Embedded handles without an executor drain guards when the outermost borrow ends.
- Isolate repeated cached views with the new `ElementId.view_copy` variant. Preserve UTF-16 input offsets across carriage returns in the browser. Cap timer delays and blocking timeouts at 30 years.
- Run randomized verification daily. Scheduler flags accept any nonempty value except `0` and case-insensitive `false`. Forbidden parking reports pending tasks and spawn locations.

- Reuse space on the last GPU atlas shelf when both insertion and a later free fit in existing storage. Metal uploads now use the reserved page directly. Tile placement, retirement, and the fallback for fragmented shelves are unchanged.

- Preserve typed and boxed actions during listener growth. A click, mouse or key callback can register more handlers without invalidating the remaining listeners in its dispatch phase.

- Keep styles and layouts alive through nested platform shaping. Recursive requests for an in-progress base line in the same font generation now return `error.LayoutInProgress`. A nested font change leaves the old result owned by its caller and outside the new cache.

- Reuse exact clipping and draw order for unchanged geometry and refresh the mask after the last dependent draw changes. Verify caret selection across repeated glyph positions and clusters with Lean and the production Zig implementation.

- Reduce the size of the frame journal. A retained animation now allocates one payload and the journal owns it until removal. Code inspecting `FrameRecord.paint_operations.items` directly should use `item.clone()` to obtain an independent `PaintOperation` and call `deinit()` on that clone. The public `PaintOperation` type is unchanged.

- Reuse empty Metal heaps for packed glyph and color pages on Apple Silicon Macs. The atlas can hold one purgeable backing allocation per format while idle, about 5 MiB total before driver alignment. A retained buffer or texture keeps its own live allocation. Reset releases both cached heaps.

- Preserve accessibility text passed to interactive builders through layout, including labels formatted in temporary buffers. Short labels use the existing element box.

- Skip fully clipped text and quad work, reuse spilled child storage during layout and avoid redundant layout eviction. Keep fractional edge pixels, typed layout ownership and custom inspector behavior.

- Return application launch errors after requesting platform shutdown. A nested macOS headless launch loop can no longer lose a quit or end a subsequent session.

- Match GPUI’s clipped mouse-down-out bounds and stop key-up delivery when a keyboard click consumes the event.

- Measure iOS Simulator launch provisioning and app checks separately. Enforce the app deadline from the first status or launch acknowledgement and require both to succeed.
- Select one benchmark by full label with `--exact`. Paired runs disable the inspector for both release builds and preserve each sample’s iteration count.
- Let automatic overflow scrolling update its offset before the element and ancestor scroll listeners run. A user listener can still stop propagation.
- Reject non-ASCII browser request headers before submission and send the last value of a repeated field. Native HTTP header collections keep their original ordering.
- Apply browser titlebar options on startup and request fullscreen without assuming the browser grants it.
- Probe both texture usages for native WebGPU color atlases. Prefer BGRA8, fall back to RGBA8 and skip devices that cannot use either format.
- Read and clear the shared AppKit appearance override even when rendering to virtual macOS windows.
- Fix repeated crops of one image in WebGL2 and stop animation requests when a browser device is lost during resize, transparency changes or draw. A restored WebGL context requests a fresh frame.
- Skip paint setup on anonymous containers that draw only their children. Preserve inherited text, visibility, clipping, listener handling and debug scopes.
- Preserve the Windows exit code and pending quit request when allocation failure forces synchronous window cleanup.
- A task installed by an output destructor or join waiter now survives cleanup of the previous task.
- Keep offscreen cached animations moving through their final frame and retain unaffected sibling views.
- Copy runtime labels into menu snapshots. Decline commands aimed at a stale native window while keeping app commands available when no window is active.
- Keep one application owner through observer delivery and default-global reads. Release detached callback captures when an entity constructor fails.
- Reuse storage for a single released label per window. Outstanding layouts and measurement keys keep their original ownership through window shutdown.
- Avoid per-row iteration for single-style labels while preserving mixed direction glyphs, partial decoration runs and clipping.
- Reduce retained layout node storage from 488 to 304 bytes on 64-bit Apple builds. Preserve unit tags, pixel equality and grid cache invalidation.
- Store each global element ID in one allocation and keep the first click listener inside its binding bundle.
- Expose item selection and inherited list metadata through UI Automation. Correct macOS label and value reporting and AT-SPI roles, states and image geometry.
- Use fractional font weights for primary face selection on Linux and match Core Text trait weights to the pinned font-kit version.
- Embed GPUI’s PerMonitorV2 DPI and Common Controls v6 manifest on Windows. Set the `windows-manifest` dependency option to `false` if the application supplies its own.
- Shrink `ElementBox`, including the style and ARIA fields on `Interactivity`. Heap values now store the allocator and destructor in an owner shared by projections. The `map` API is unchanged. Use the box accessors for the underlying value.
- Keep text editors valid through nested repaints and prevent Wayland composition from moving to a different window. Backends use typed handler slots internally.
- Report missing glyphs for browser-registered fonts and honor disabled, emoji and CJK fallback policies.
- Connect browser Fetch to `App.setHttpClient` and `img`. Image loads can yield while waiting for headers or body chunks.
- Match the pinned Core Text backend’s rounding for advances and glyph and font bounds.
- Preserve HarfBuzz byte offsets for caret placement and hit testing inside Indic graphemes on Linux.
- Retain mutable byte keys in the asset cache. Loaders may request other assets or replace the cache. A cycle returns `error.RecursiveAssetLoad`.
- Keep image notifications consistent when a listener closes or adds windows. Respect request cancellation, release failed animation subscriptions and show the fallback for invalid raster scales.
- Correct cleanup when a `Div` allocates children from a temporary allocator separate from its interaction state.

- Store the first two children of a `Div` alongside its interaction state. Small containers avoid extra allocations. Large element arenas can use more memory. The internal `items` and `interaction_box` types changed. Build children with `child`, `children` or `extend` and use the listener and image cache setters.
- Skip empty paint and stack operations and avoid measuring child bounds twice for containers without scrolling, inspector data or prepaint listeners.

- Enable native headless text shaping and rasterization on illumos with `.illumos_text = true`.
- Keep missing-glyph callbacks active when an older text system using the same backend closes. Custom backends that share reporting clients should implement `removeMissingGlyphSink`.
- Reduce work when draining entity and focus handles, reusing layout nodes and shaping highlighted labels.

- Build static Linux musl applications with virtual windows and no desktop libraries.
- Reduce style copies during layout and painting and batch large Core Text runs.

- Add platform entry points for background jobs, visual tests, text, offscreen rendering, Unix display modes and browser setup. Add headless illumos builds and an OmniOS guest check.
- Cover 2,265 public method mappings, 81 free functions and 17 constants and add guides for runtime ownership, keyboard input, accessibility and platform services.

- Build a searchable API reference with `zig build docs`. Check method availability from a downstream module and follow a counter application from creation to keyboard tests.
- Add `Rems.fromPixels`, `WindowId.asU64`, `Style.paint` and seeded `Hsla` strategies.
- Match JPEG chroma interpolation and WebP alpha blending to the pinned Rust decoders.
- Reuse recent glyph and line layouts after comparing the complete key.

- Match GPUI’s cached measurements when a parent changes height. Use `.measurement_cache = .include_parent_height` for height-sensitive measurement reuse.
- Restore keyboard focus after closing prompts and popovers, and use the current text for editor hit testing between frames.

- Stage outer layers in their final scene buffers. Reduce repeated shaping, style and keyboard routing work when a window redraws.

- Decode multipart and compressed OpenEXR files, Group 4 TIFFs and floating-point TIFF predictors. Preserve CMYK, alpha and planar samples in JPEG-compressed TIFFs.
- Cancel deferred AppKit operations and Quick Look requests when their window closes, including before the main queue runs.

- Add instructions for starting a desktop application and verify the packaged sources from an independent Zig project.
- Add opt-in browser workers with shared WebAssembly memory, priority scheduling, dedicated tasks, Fetch streaming and cooperative shutdown.
- Align GPU atlas placement with GPUI and check tile origins across 131,072 operations.
- Compare runtime event traces to Rust. Verify hidden AppKit and Win32 application windows, accessibility actions and teardown. Revoke Win32 frame wakers during close.

- Receive Dioxus development notifications over WebSocket, dispatch typed replacements between updates and interrupt stalled connections at teardown.
- Expose borrowed native handles. Check browser shutdown and asynchronous cleanup on both browser renderers.
- Preserve half-unit glyph outlines in SVG text. Enforce the Rust comparison on Linux, Windows and macOS and run native FreeBSD checks in a disposable guest.

- Expose window listeners, focus and view operations. Keep the current root available during dispatch. Drain Win32 timers before destroying the dispatcher and propagate deferred presentation on desktop platforms.
- Match script fallback, word breaks, baseline rounding and automatic hinting on Linux. Add path coverage and mask handling for SVG sprites.
- Use browser font metadata and contextual shaping for installed fonts, render scene effects on WebGL2, and restore textures when the browser restores a context.
- Package a UIKit simulator example and exercise scene startup, touch, rendering and text input.

- Correct power and redraw decisions across updates, observer and scheduler lifetimes, GPU error handling and SVG text fallback across spans. Release stale glyph waits when a full queue closes.
- Port the benchmark workloads, add a native CLI and compare calibrated wall times against the pinned Rust library on the same host.
- Add asynchronous window creation, app diagnostic snapshots and safe provider replacement. Rebuild WebGPU pipelines transactionally and honor the acquired texture size.
- Add typed focus and window subscriptions, entity tasks, shared drags and opt-in live replacement of cached views and components. Use integer Radiance image conversion for Windows builds.
- Match the Rust scene catalog, track repeated child paints in cached views and preserve whole-em advances on Linux. Align style parsing and borrowed font lifetimes with style refinement. Add application action metadata, glyph delivery and ordered window refresh.
- Add deterministic property tests with typed app contexts, shrinking and replay. Preserve SVG and checksum inputs on Windows and support axis queries on borrowed coordinates.
- Expose the prelude, typed contexts, action inventories, consuming element conversions, timeout futures and geometry protocols. Compare geometry and derived refinements against the original Rust modules.
- Restore focus cleanup when the last handle is dropped, release successful task values on cancellation and prevent adjacent scratch blocks from corrupting layout. Add editable browser text, context shaping, composition handling and browser tests.
- Add a shared runner for the 47 examples, the 27-scene visual suite, image comparison tools and benchmark contexts. Add in-window and custom prompts, FreeBSD support and focused Rust layout comparisons. Integrate native view adapters, cancel outstanding Apple work at shutdown and defer system image format discovery until first use.
- Integrate window and test contexts, event propagation, native views, system tabs, interactive inspection, frame profiling and Linux AT-SPI2. Drain final entity releases in bounded batches without heap allocation.
- Expose window services, display and appearance observers, close vetoes and keystroke dispatch. Fix stale hover styles after layout changes and add seeded render comparisons. Avoid Linux debug relocations for dynamically loaded WebGPU and isolate POSIX test code on Windows.
- Run X11, Wayland and browser hosts, wire application lifecycle, embedded handles, display and restart events, bound quit futures and release macOS idle observers on teardown.
- Connect Win32, UIKit, WebGPU, portable raster codecs and App platform services. Add Vulkan CI coverage and a pinned backend ownership test.
- Added a native macOS application factory, headless event-loop example, window-aware actions, shortcut timeouts, menu validation, Apple credential storage and Windows desktop services.
- Added animated images, SVG icons and offline rasterization. Application options now accept custom asset, file, HTTP and decoder providers.
- Connected editor composition and accessibility to native macOS windows. Added AppKit platform services, DirectWrite and Linux font backends, and Direct3D 11 rendering.
- Host entity-backed windows on a Platform, deliver frames and asynchronous accessibility requests, and integrate animation, drawing elements, asset caching and deterministic platform tests.
- Connect the window lifecycle to layout, entity reads, view caches, input, accessibility and paint. Add Div, text, both virtual lists, Apple dispatch and a rendered Hello World example.
- Add native ImageIO decoding, platform and headless interfaces, retained frame replay, view caching, and sprite painting.
- Add the native Metal renderer, Core Text and OpenType backend, macOS pasteboard, Quick Look, and system notification services.
- Integrate window pointer dispatch, application focus handles, platform executors, macOS keyboard events and Apple display services.
- Add text shaping and caches, HTTP and file providers, and window painting with clipped borders, shadows, paths and decorations.
- Port element lifecycles, accessibility updates, scene batching, native view routing, and owned asset and image buffers.
- Added flex, grid, and block layout with retained measurements, pixel snapping and the scene bounds tree.
- Added window options, display and menu models, clipboard items, text input adapters, chord timers and keyboard dispatch.
- Added application transactions, typed events, entity and global observers, main-thread handles, action routing, and task and frame profiling.
- Fixed grapheme conformance tests on Windows checkouts with CRLF line endings.
- Added native and deterministic task scheduling, Unicode wrapping, truncation, glyph placement, hit testing and line caches.
- Added font descriptors, OpenType feature and color table parsing, Unicode grapheme segmentation, style resolution, and 3,215 fluent helpers.
- Added vector path construction and binning, texture atlas allocation and reclamation, and per-window image caching.
- Added focus lifetimes and navigation, dispatch trees, capture and bubble listeners, and replay of pending shortcuts.
- Added typed keyboard, pointer, file-drop and touch events, gesture recognition, scroll physics, and persistent sum trees.
- Added shared strings and URIs, reference-counted immutable data, and generated partial updates with cascades.
- Added generational entities, weak handles, reserved slots, scoped leases, and access tracking.
- Added cancellable subscriptions with deferred activation, scoped arena storage, and priority queues.
- Added keyboard layout mapping, context predicates, key chords, action lookup, and Unicode-aware keystrokes.
- Added color conversion, palettes, gradients, analytic spring animations, and a pinned Rust comparison.
- Added typed geometry, unit conversion, refinement cascades, easing, affine matrices, and timed SVG transforms.
- Added typed actions, explicit registration, aliases, schema generation, keymap JSON decoding, and the NoAction and Unbind markers.
- Recorded the reference tree, public facade, example entry points, and visual scenes.
