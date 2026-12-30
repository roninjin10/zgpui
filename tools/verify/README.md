# Verifying input, draw order, text shaping, reflow and scrolling

Use Zig 0.17.1 and Python 3.9 or newer. The Lean checks use the stock Lean 4.35.0 distribution from [leanprover/lean4](https://github.com/leanprover/lean4/releases/tag/v4.35.0). Set `LEAN` to its executable if it is outside PATH. The [workflow](../../.github/workflows/verify.yml) checks the downloaded archive digest. Normal library builds need none of the proof tooling.

| Command | What it checks |
| --- | --- |
| `zig build test` | Unit, integration, dashboard input, deterministic scroll and Smith corpus tests |
| `zig build verify-lean -Doptimize=ReleaseSafe` | Lean proofs and compiled checks for hit testing, keyboard dispatch, draw order, text, atlas state and sprite runs |
| `zig build verify-fuzz -Doptimize=ReleaseSafe` | 512 traces each for production lists, the atlas, scene orders and keyboard dispatch with seed 200111698 |
| `zig build verify` | All three checks in the selected build mode |
| `zig build verify-run -Doptimize=ReleaseSafe -- campaign 6719815 100000` | 12,800,000 operations each on the list with its shipping tree fan-out, both atlas backends, scene orders and dispatch |
| `zig build verify-run -- dispatch-replay 00000705070607040a030301` | Register and deliver keys, replace a listener, recycle a slot during release, then retire and restore two slots |
| `zig build verify-run -- scene-replay 00190d0d0d811e101c8d` | Shorten a frame, move a mask, restore hidden slots and change the ordering inputs |
| `zig build verify-run -- atlas-replay 0c151617b515b656b777f1` | Rebuild retired SVG keys with short and long paths, empty results and builder errors |
| `zig build verify-run -- replay 2406190302870000141100241481040c00210c10284204000003810000800b0e06080414000b100000` | One exact scroll trace |

## Hit-test contract

[HitTest.lean](HitTest.lean) proves the equivalence of two scans and an independent reachability specification by induction on arbitrary lists of hitboxes. A covered full blocker ends both traversals. A covered scroll-only blocker stays hovered, then cuts off hover behind it while allowing scroll. The theorems cover the hovered prefix, output bounds, repeated IDs, direct hover queries, capture, keyboard input and absent pointers. The input starts **after** geometric containment.

[hits.py](hits.py) checks the Lean version, rejects added proof assumptions, runs Lean with warnings treated as errors and checks every vector against [the verifier](../../src/verify_main.zig). The executable enumerates all 9,331 stacks through depth five with distinct IDs. It runs real clipped and geometric misses, checks the native-view cutoff, direct record queries, capture and clearing, and compares the emitted IDs and hover count with Lean. The bounded comparison connects the proofs to current Zig code. It gives no general proof of Zig compilation, floating-point geometry, resource lifetimes or the traversal of cached record trees.

For changes to pinned files, review the transition order in `HitTest.update`, `Frame.hitTest` and the frame record visitor against the model. Check the direct per-ID query and the decoding order. Update the proofs and vectors where necessary, then update [the reviewed source hashes](hits.sha256) with SHA-256 over the source bytes. Run `python3 -B tools/verify/test_hits.py` for completeness and mismatch controls.

## Scene draw order

[BoundsTree.lean](BoundsTree.lean) proves that the wrapped bucket search visits every possible origin cell for an intersecting local rectangle. The proof covers signed coordinates, the 32-cell period, queries wider than the directory and hash collisions. It also proves selection of the highest intersecting key over sorted pages and pruned branches, both search orders with a fallback tree, removal of covered entries, and the effect of the search floor on draw-order assignment and overflow.

The model assumes monotone conversion of encoded corners to cells, valid cell links and key ceilings, sorted lanes, and that each discarded rectangle is covered by a retained rectangle with at least its key. The proof does not establish those invariants for machine code. [The Zig tests](../../src/bounds_tree.zig) inspect index storage, compare against flat paint history, inject allocation failures, and exercise 65,536 signed corner inputs at both cell widths.

The Lean program also computes expected orders using a linear scan of all earlier rectangles, independent of the index. It sends 16 frames of 256 insertions to the verifier's `orders` command. The command calls the production `BoundsTree.insert` and checks every order, input sequence number and frame length. Quarter-pixel positions and extents keep all additions exact. When changing these files, check the assumptions against the code before updating their entries in [the source manifest](hits.sha256).

The verifier checks each frame on the [scene order cache](../../src/scene/orders.zig). It replays prefixes of 1, 7, 8, 9, 63, 64, 65 and 255 draws before extending each one, then repeats the complete frame. The 128 extensions force the production index to restore the verified keys before it assigns a new order. Separate unit tests change positions, sharing limits and kinds, cross the promotion threshold, exceed the cache capacity and force allocation failure partway through restoration.

The `restore_prefix` theorem starts with an exact prefix whose orders have already been assigned. It proves that partitioning its final keys into two bands without repeating the searches preserves the maximum for any query after any suffix, including failure on overflow. The Zig implementation checks raw bounds and masks before reusing direct draws. Once the index is promoted it resumes ordinary insertion to preserve the covering-leaf optimization.

The cache builds a `SceneIndex` for the first 1,024 draws. It groups every eight consecutive entries in each band into a block and every eight blocks into a group. Its lanes are unsorted. `block_prune` proves that a covering envelope and a key ceiling allow a miss or a dominated group to be skipped. `bands_order` proves the order-one sharing floor and the cutoff for the lower band of order-one shadows and quads. `copy_bands` proves that moving the final keys into the spatial tree preserves the maximum for every query when retained entries come from the source and every omitted entry is covered by one with at least its key.

Zig tests compare both indexes before and after the transition, including arbitrary floating-point bit patterns. Another test forces an allocation failure during migration and retries with the original bands intact. The proofs assume the envelopes, keys and coverage conditions. These compiled checks cover a finite set of executions.

The `repeat_shareable` theorem applies to a successful draw with a sharing limit equal to its kind. An immediate duplicate gets the same order and cannot affect a later query. The verifier inserts 153 such duplicates in the spatial tree alone and checks the remaining orders against the original Lean stream. For those same inputs it checks reuse of the unclipped bounds with the original mask. A different mask must miss, including when only the sign of zero changes. The conversion of floating-point bounds to clipped corners is tested separately.

## Metal sprite runs

[SpriteRuns.lean](SpriteRuns.lean) proves that the OR of four rectangle XORs is zero exactly when all four 128-bit pairs match. It also proves by induction that skipping groups of four exact matches before resuming scalar validation gives the same end as inspecting every tile in order. The proof assumes live, correctly indexed dense entries and a single texture page. It does not prove page selection, memory safety or GPU execution.

The Lean program emits the start and exclusive end of each maximal visible run in all 29,524 sequences of zero to nine exact, cropped or invalid tiles. The `sprites` command uses the [production iterator](../../src/metal/pass.zig) with a real [atlas layout](../../src/metal/atlas.zig) and valid sprites outside the selected range. It exercises retired IDs, missing IDs and rectangles extending beyond the allocation. The verifier rejects repeated, omitted or reordered inputs. A negative control changes the end of a nine-tile run. These CPU checks run without a Metal device.

Review the lifetime and indexing rules in [the rectangle allocator](../../src/atlas/allocator.zig) and the comparisons in `Layout.acceptsFour`, `Layout.accepts` and `SpriteRuns.next` before changing the reviewed hashes.

## Fixed-pitch text

[FixedLatin.lean](FixedLatin.lean) models decoded Apple Advanced Typography ligature transitions. It proves that the two byte masks reject exactly the forbidden adjacent pairs. For any admitted string, every inspected machine starting in either initial state consumes each letter and the terminal marker in at most two transitions apiece, resets and performs no substitution.

The `fixed-latin` command encodes 272 pairs of transition matrices from Lean as synthetic AAT tables. It checks the [production decoder, inspection and input scan](../../src/apple_text/fixed_latin.zig) without a platform font dependency. For each of the 259 approved pairs, it compares all 84 nonempty strings of one to three characters over a four-letter alphabet. The other 13 pairs must fail inspection.

The proof starts with decoded transitions. Font parsing, canonical composition and glyph metrics remain outside it. Native tests independently compare long paragraphs, offsets and line breaks with Core Text. Review the correspondence between `inspect`, `collect` and the Lean transition rules before changing their entries in `hits.sha256`.

## Monotone row search

[Reflow.lean](Reflow.lean) proves two results for any starting index through the end of a run, any hint, and any boolean width comparison that stays true after its first match on that suffix. First, validating a hint or using a saturating exponential search followed by bisection gives the same index as a linear scan. Second, advancing past continuations from that index agrees with one linear scan for the first overflowing cluster start. Both return the length if there is no match. The proof allows any cluster mask. Its numeric cap models the largest machine index and must accommodate the run length.

Lean emits two expected indices from separate linear scans. For lengths zero through five it covers every threshold, starting index, hint through length plus one, and cluster mask. Another 4,096 vectors extend through length 257 and include repeated coordinates. The verifier's `reflow` command calls the [production search](../../src/line_layout/overflow.zig) with both an all-start plan and the supplied mask. It runs each of the 15,370 vectors twice, using signed quarter-pixel origins and a second case where rounding distinguishes subtraction from adding the width to the origin.

The proof assumes monotonicity. It does not establish properties of floating-point arithmetic, the run order flag, grapheme segmentation or subsequent row break choices. The [line layout tests](../../src/line_layout.zig) separately compare complete wraps with sequential wrapping. Review the search, its caller and the comparison order when updating their hashes in [the manifest](hits.sha256).

## Caret and byte positions

The caret theorem in [Reflow.lean](Reflow.lean) proves that checking a candidate partition against its neighbours and falling back to bisection finds the same cut as a linear scan. It covers arbitrary estimates, duplicate positions and the end sentinel under a monotone predicate. It makes no assumption about the accuracy of a row length or a floating-point estimate.

For a nonempty fragment, the bracket and nearest-stop proofs extend this result to contiguous clusters. For any nondecreasing integer positions through the terminal advance and a query at or before that advance, the two surrounding cluster boundaries include a closest legal stop. Comparing their distances and choosing the left one on a tie minimizes the distance over all legal stops. Index zero and the terminal advance are always legal.

The verifier interprets all 15,370 suffixes as repeated byte offsets and as quarter-pixel advances. It checks the production byte lookup, rightmost hit and closest caret against the linear cut. A separate linear walk emits the expected stop for each complete row with repeated cluster labels, including empty rows and queries past the end. Zig compares both the byte position and the inside/outside result. Together with the two overflow cases these give 61,480 comparisons at the row level. The [row tests](../../src/line_layout/tests.zig) exercise both wrap affinities, tied positions, changing advances, mixed directions and non-finite queries. Rendering and floating-point rounding have bounded checks.

## Signed glyph placement

[GlyphGrid.lean](GlyphGrid.lean) proves that rounding a signed integer number of sixteenths to the nearest quarter pixel minimizes distance, with ties toward zero. It proves that the resulting step has a unique representation as a whole pixel and a shift in 0 through 3. Taking the two low bits of its 32-bit representation gives that same shift for negative steps.

The verifier checks the production `Baseline.axisX` at all 16,385 sixteenth-pixel coordinates from −512 through 512. It rejects duplicate, missing and reordered rows. The proof is over integers. Separate Zig tests compare raw floating-point inputs, including signed zeros, infinities and NaNs, against the previous fractional calculation.

## Atlas lookup hints

[Atlas.lean](Atlas.lean) proves that a zero bucket count excludes any key in the bucket after arbitrary insertion, removal and reset sequences. Once a counter saturates it stays at 255 until reset. The model assumes that inserts and removals are recorded in the correct bucket, with removals restricted to present keys.

The same file proves that an issued ID above the highest retired ID is live, assuming strictly increasing IDs without wraparound and retirement recorded on removal and reset. The proof permits gaps between issued IDs. This rule applies only to an original tile from the same backend. A lower ID still requires a liveness check.

The Zig verifier replays 2,564 transitions from Lean through two configurations of the production cache. Both use headless storage. One enables the cursor and retirement checks used by Metal. The traces use 254, 255, 256 and 511 colliding keys, alternating removals from the two ends, repeated hits, duplicate removals, reuse of an empty bucket and device loss. After every step the verifier compares both counter tables, key counts and live texture counts with the expected state. It also checks the highest retired ID in the second configuration. Pixel upload and GPU lifetime are tested separately.

## Stateful scene testing

The [scene model](../../src/verification/scene.zig) starts with 16 overlapping draws. Each edit replays the next frame through the same production order cache. A flat scan recomputes every visible order from scratch in signed integer quarter-pixels. It clips independently and compares each previous draw's kind against the current sharing limit. The test also checks for cache hits on invisible draws and compares the final cursor with the visible count.

Each of up to 128 bytes represents one frame. Its low three bits select repeat, resize, move, change kind, change limit, move clip, toggle raw input or copy a neighbor. For resize, the upper five bits give the new length modulo 17. Other edits use bits 3–6 as the slot and the high bit for direction. Edits to hidden slots persist when the frame grows. Reproduce a failure with the printed `scene-replay` command. Remove bytes to minimize it, then save the failing input in the Smith corpus. This campaign targets repeated frame edits. Separate tests in `bounds_tree.zig` cover large scenes and promotion.

## Stateful atlas testing

The [atlas model](../../src/verification/atlas.zig) stores up to 32 live tiles in a flat array. Operations check builder invocation, tile identity, immutable SVG keys, cache presence and the number of live textures. The model also checks every key at the end of the trace. Each byte selects a key with its low five bits and an operation with the remaining three bits. In order these are insert, replace, empty builder, failing builder, remove, independent eviction, lookup and group removal or device loss. The maximum length is 128 bytes.

The verifier uses a separate random stream so the same seed still yields the previous list traces. It checks each trace against both cache configurations. The Smith corpus includes repeated hits followed by independent eviction for image, SVG and glyph keys. To reproduce a failure use the printed `atlas-replay` command. Reduce a trace by removing whole bytes and add it to the Smith corpus with the four-byte length prefix.

## Keyboard dispatch

[Dispatch.lean](Dispatch.lean) models a pool of issued slots with an ordered free list. It proves that recursive retirement is idempotent, immediate reuse of a live slot increments only its generation and every finite stream preserves uniqueness from a duplicate-free list. The model assumes successful allocation, completion of retirement before callback entry and no generation wrap. It does not prove the Zig storage or callback implementation.

The verifier runs all 9,331 sequences of up to five events on two slots. It compares free-list order and both generation counters after each sequence. The six events are retirement of either slot, allocation, recursive retirement of either slot and retirement of the second slot with reuse from its listener destructor. A deliberately duplicated free index checks the comparison itself.

[dispatch.zig](../../src/verification/dispatch.zig) starts with eight live roots. After every byte it compares the production free list with a separate stack of reusable indices. It checks slot generations, live links, listener counts, capture and bubble delivery counts and release counts. A release callback can retire the same slot recursively, replace a listener during paint cleanup or reuse a retired index before cleanup returns. A final sweep checks that every listener was released.

The low three bits of each byte select register, clear paint, retire, allocate, recursive retirement, replacement, immediate reuse or delivery. The next three bits select the slot. Allocation takes the most recently retired slot. Operations on a retired slot check that an additional retirement does nothing. The campaign accepts up to 128 bytes per trace and uses a separate random stream so seeds still replay the earlier list, atlas and scene inputs.

## Stateful list testing

[scroll.zig](../../src/verification/scroll.zig) compares the production list and its persistent tree with an independent flat array using integer quarter-pixels. Operations edit, measure, invalidate, resize, navigate, scroll, drag, follow and reset state through shared handles. The checks include retained snapshots, invalid ranges, anchor offsets, scrollbar extent, bounds, visibility and end detection. The fixture supplies measurements. The [dashboard tests](../../src/bench_workloads/real/dashboard_table.zig) exercise public input, layout, hit testing and scene generation separately in a virtual window. Native GPU rendering is covered by the visual workflow.

A trace starts with seven bits of row count and one bit of bottom alignment. Each subsequent four-byte word has an action in the low nibble and action-specific modifiers and operands. Partial words are zero-padded. There are at most 128 steps per trace. Replay accepts raw hex without the length word used by Zig's Smith corpus. Keep the first failing prefix, seed and build mode. Remove complete action words only when the same assertion still fails. Check the independent model against the upstream behavior before changing production code. Add the reduced trace to the fixed tests and the Smith corpus.

Scheduled and manually dispatched checks use the workflow run ID as the seed. The executable checks that a campaign included all 16 list opcodes and all eight opcodes for each of the atlas, scene and dispatch models. The test build uses smaller tree nodes to force splits earlier. A successful finite campaign gives no guarantee about all possible sequences.
