"""Check Lean proofs and compare the executable specification to production Zig."""
import hashlib
from itertools import product
import os
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
LEAN = "eb6cafb7290e8bd5f2937522d8d804f58f02bafc"
CASES = sum(6 ** n for n in range(6))
SMALL_REFLOW = sum((n + 1) ** 2 * (n + 2) * 2 ** n for n in range(6))
REFLOW_CASES = SMALL_REFLOW + 4096


def compare(expected, actual):
    for name, rows in (("Lean", expected), ("Zig", actual)):
        if len(rows) != CASES + 1 or rows[0] != "length,pattern,ids,hover":
            raise ValueError(f"Malformed {name} trace, got {len(rows)} lines")
    index = 1
    for size in range(6):
        for pattern in range(6 ** size):
            row = expected[index]
            if not row.startswith(f"{size},{pattern},"):
                raise ValueError(f"Missing vector {size},{pattern}")
            if actual[index] != row:
                raise ValueError(f"Hit test mismatch at row {index}, expected {row}, got {actual[index]}")
            index += 1


def small_reflow():
    for n in range(6):
        for start, hint, gate, mask in product(range(n + 1), range(n + 2), range(n + 1), range(2 ** n)):
            yield n, start, hint, 1, gate, mask


def check_reflow(rows):
    """Check coverage before passing the independent linear results to Zig."""
    if len(rows) != REFLOW_CASES:
        raise ValueError(f"Expected {REFLOW_CASES} reflow vectors, got {len(rows)}")
    small = small_reflow()
    for i, row in enumerate(rows):
        index, n, start, hint, stride, gate, mask, first, cluster, nearest = map(int, row.split(","))
        if index != i or not (0 <= start <= first <= cluster <= n and 0 <= nearest <= n):
            raise ValueError(f"Invalid reflow vector {i}")
        if nearest not in (0, n) and not mask & (1 << (nearest % 8)):
            raise ValueError(f"Nearest caret points to a continuation in row {i}")
        if i < SMALL_REFLOW:
            if (n, start, hint, stride, gate, mask) != next(small):
                raise ValueError(f"Missing exhaustive reflow vector {i}")
        elif n != 6 + (i - SMALL_REFLOW) % 252:
            raise ValueError(f"Invalid long reflow length at {i}")


def check_grid(binary, grid):
    def verify(data, expected=None):
        result = subprocess.run([binary, "grid"], input=data, text=True, timeout=60,
                                stderr=subprocess.PIPE)
        if expected is None:
            if result.returncode:
                raise ValueError(f"Glyph grid comparison failed: {result.stderr}")
        elif result.returncode <= 0 or f"error: {expected}" not in result.stderr:
            raise ValueError(f"Expected {expected} from a mutated glyph grid, got {result.stderr}")

    verify(grid)
    lines = grid.splitlines(keepends=True)
    if len(lines) != 16385 or lines[8192] != "0,0,0\n":
        raise ValueError("Invalid glyph grid size or origin")
    verify("".join(lines[:-1]), "IncompleteGridTrace")
    verify(lines[0] + grid, "InvalidGridTrace")
    for shift, expected in ((1, "GridMismatch"), (4, "InvalidGridTrace")):
        lines[8192] = f"0,0,{shift}\n"
        verify("".join(lines), expected)


def check(binary):
    for line in (HERE / "hits.sha256").read_text().splitlines():
        digest, path = line.split("  ")
        if hashlib.sha256((ROOT / path).read_bytes()).hexdigest() != digest:
            raise ValueError(f"{path} changed. Review proof correspondence before updating hits.sha256")
    lean = os.environ.get("LEAN", "lean")
    version = subprocess.check_output([lean, "--version"], text=True)
    if LEAN not in version or "version 4.35.0," not in version:
        raise ValueError(f"Expected Lean 4.35.0 at {LEAN}, got {version}")
    def vectors(source):
        if re.search(r"\b(sorry|admit|axiom|unsafe|native_decide)\b", source.read_text()):
            raise ValueError(f"{source.name} contains a forbidden escape or additional assumption")
        return subprocess.check_output([lean, "-DwarningAsError=true", "--run", source],
                                       text=True, timeout=120)

    spec = vectors(HERE / "HitTest.lean").splitlines()
    actual = subprocess.check_output([binary, "hits"], text=True, timeout=60).splitlines()
    compare(spec, actual)
    print(f"Lean 4.35.0 and Zig agree on all {CASES} hit stacks")
    dispatch = vectors(HERE / "Dispatch.lean")
    subprocess.run([binary, "dispatch"], input=dispatch, text=True, timeout=60, check=True)
    # Recursive retirement of slot zero must leave exactly one free slot.
    rows = dispatch.splitlines()
    rows[rows.index("1,3,1,0,0")] = "1,3,10,0,0"
    mutant = subprocess.run([binary, "dispatch"], input="\n".join(rows) + "\n", text=True,
                            timeout=60, stderr=subprocess.PIPE)
    if mutant.returncode <= 0 or "error: DispatchStateMismatch" not in mutant.stderr:
        raise ValueError("The compiled verifier failed to reject a duplicate free slot")
    print(f"Lean 4.35.0 and Zig agree on all {CASES} dispatch sequences")
    orders = vectors(HERE / "BoundsTree.lean")
    subprocess.run([binary, "orders"], input=orders, text=True, timeout=60, check=True)
    print("Lean 4.35.0 and Zig agree on 4096 draw orders across 16 frames with 128 prefix rebuilds and 153 duplicate and masked replay checks")
    latin = vectors(HERE / "FixedLatin.lean")
    subprocess.run([binary, "fixed-latin"], input=latin, text=True, timeout=60, check=True)
    print("Lean 4.35.0 and Zig agree on 272 AAT table pairs and their permitted strings")
    reflow = vectors(HERE / "Reflow.lean")
    check_reflow(reflow.splitlines())
    subprocess.run([binary, "reflow"], input=reflow, text=True, timeout=60, check=True)
    # Corrupt one legal stop on a long row. Exercise the compiled nearest
    # caret comparison itself, including its single-fragment shortcut.
    for i, line in enumerate(reflow.splitlines()):
        data = line.split(",")
        if int(data[1]) >= 16 and int(data[9]) not in (0, int(data[1])):
            data[9] = "0"
            rows = reflow.splitlines()[:i] + [",".join(data)]
            mutant = subprocess.run([binary, "reflow"], input="\n".join(rows) + "\n", text=True,
                                    timeout=60, stderr=subprocess.PIPE)
            if mutant.returncode <= 0 or "error: ClusterCaretMismatch" not in mutant.stderr:
                raise ValueError("The compiled verifier failed to reject a changed caret")
            break
    else:
        raise ValueError("Missing interior cluster caret on a long row")
    print(f"Lean 4.35.0 and Zig agree on {REFLOW_CASES} reflow searches in both coordinate modes, three caret queries per suffix and the nearest cluster on each row")
    grid = vectors(HERE / "GlyphGrid.lean")
    check_grid(binary, grid)
    print("Lean 4.35.0 and Zig agree on 16385 signed glyph placements")
    atlas = vectors(HERE / "Atlas.lean")
    subprocess.run([binary, "atlas"], input=atlas, text=True, timeout=60, check=True)
    # Removing tile 4 after tile 508 must leave the high-water mark at 508.
    # A backend tracking just the most recent retirement would report 4.
    rows = atlas.splitlines()
    rows[rows.index("2,1,251,251,508")] = "2,1,251,251,4"
    mutant = subprocess.run([binary, "atlas"], input="\n".join(rows) + "\n", text=True,
                            timeout=60, stderr=subprocess.PIPE)
    if mutant.returncode <= 0 or "error: AtlasRetirementMismatch" not in mutant.stderr:
        raise ValueError("The compiled verifier failed to reject a decreasing retirement bound")
    print("Lean 4.35.0 and Zig agree on 2564 atlas transitions per backend, including saturation and retirement")
    sprites = vectors(HERE / "SpriteRuns.lean")
    subprocess.run([binary, "sprites"], input=sprites, text=True, timeout=60, check=True)
    # A run of nine full tiles consumes two consecutive groups. Flip the
    # exclusive end on just that vector to check the comparison itself.
    rows = sprites.splitlines()
    index = rows.index("9,9841,2,1024")
    rows[index] = "9,9841,2,512"
    mutant = subprocess.run([binary, "sprites"], input="\n".join(rows) + "\n", text=True,
                            timeout=60, stderr=subprocess.PIPE)
    if mutant.returncode <= 0 or "error: SpriteRangeMismatch" not in mutant.stderr:
        raise ValueError("The compiled verifier failed to reject a shortened sprite run")
    print("Lean 4.35.0 and Zig agree on 29524 sprite patterns through length nine")


if __name__ == "__main__":
    check(sys.argv[1])
