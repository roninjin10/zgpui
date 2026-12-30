# Verifying input and scrolling

Use Zig 0.17.1 and Python 3.9 or newer. The Lean checks use the stock Lean 4.35.0 distribution from [leanprover/lean4](https://github.com/leanprover/lean4/releases/tag/v4.35.0). Set `LEAN` to its executable if it is outside PATH. The [workflow](../../.github/workflows/verify.yml) checks the downloaded archive digest. Normal library builds need none of the proof tooling.

| Command | What it checks |
| --- | --- |
| `zig build test` | Unit, integration, dashboard input, deterministic scroll and Smith corpus tests |
| `zig build verify-lean -Doptimize=ReleaseSafe` | Lean kernel checks, production hit stacks and correspondence |
| `zig build verify-fuzz -Doptimize=ReleaseSafe` | 512 production list traces with seed 200111698 |
| `zig build verify` | All three checks in the selected build mode |
| `zig build verify-run -Doptimize=ReleaseSafe -- campaign 6719815 100000` | 12,800,000 list operations with the shipping tree fan-out |
| `zig build verify-run -- replay 2406190302870000141100241481040c00210c10284204000003810000800b0e06080414000b100000` | One exact scroll trace |

## Hit-test contract

[HitTest.lean](HitTest.lean) proves the equivalence of two scans and an independent reachability specification by induction on arbitrary lists of hitboxes. A covered full blocker ends both traversals. A covered scroll-only blocker stays hovered, then cuts off hover behind it while allowing scroll. The theorems cover the hovered prefix, output bounds, repeated IDs, direct hover queries, capture, keyboard input and absent pointers. The input starts **after** geometric containment.

[hits.py](hits.py) checks the Lean version, rejects added proof assumptions, runs Lean with warnings treated as errors and checks every vector against [the verifier](../../src/verify_main.zig). The executable enumerates all 9,331 stacks through depth five with distinct IDs. It runs real clipped and geometric misses, checks the native-view cutoff, direct record queries, capture and clearing, and compares the emitted IDs and hover count with Lean. The bounded comparison connects the proofs to current Zig code. It gives no general proof of Zig compilation, floating-point geometry, resource lifetimes or the traversal of cached record trees.

For changes to pinned files, review the transition order in `HitTest.update`, `Frame.hitTest` and the frame record visitor against the model. Check the direct per-ID query and the decoding order. Update the proofs and vectors where necessary, then update [the reviewed source hashes](hits.sha256) with SHA-256 over the source bytes. Run `python3 -B tools/verify/test_hits.py` for completeness and mismatch controls.

## Stateful list testing

[scroll.zig](../../src/verification/scroll.zig) compares the production list and its persistent tree with an independent flat array using integer quarter-pixels. Operations edit, measure, invalidate, resize, navigate, scroll, drag, follow and reset state through shared handles. The checks include retained snapshots, invalid ranges, anchor offsets, scrollbar extent, bounds, visibility and end detection. The fixture supplies measurements. The [dashboard tests](../../src/bench_workloads/real/dashboard_table.zig) exercise public input, layout, hit testing and scene generation separately in a virtual window. Native GPU rendering is covered by the visual workflow.

A trace starts with seven bits of row count and one bit of bottom alignment. Each subsequent four-byte word has an action in the low nibble and action-specific modifiers and operands. Partial words are zero-padded. There are at most 128 steps per trace. Replay accepts raw hex without the length word used by Zig's Smith corpus. Keep the first failing prefix, seed and build mode. Remove complete action words only when the same assertion still fails. Check the independent model against the upstream behavior before changing production code. Add the reduced trace to the fixed tests and the Smith corpus.

Scheduled and manually dispatched checks use the workflow run ID as the seed. The executable checks that a campaign exercised all 16 action codes. The test build uses smaller tree nodes to force splits earlier. A successful finite campaign gives no guarantee about all possible sequences.
