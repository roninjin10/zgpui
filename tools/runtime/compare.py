"""Run independent consumers and compare every byte, including spaces in keys."""
import argparse
import difflib
from fractions import Fraction
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
REVISION = "e7aeb804605e8b220d0213e47617e23a5c258b3b"


def run(args, directory, destination):
    with destination.open("wb") as stream:
        subprocess.run(args, cwd=directory, stdout=stream, check=True)
    return destination.read_bytes().split(b"\n")


def check_shortcuts(lines):
    # Both clients could accidentally repeat a policy or omit the same inputs.
    # Check the actual case/depth/input matrix independently of byte equality.
    policies = (b"deeper_or_later", b"deepest_then_latest")
    base = ("ctrl-k", "ctrl-k ctrl-c", "ctrl-k ctrl-x", "ctrl-k ctrl-c x",
            "x", "x x", "shift-tab", "", "ctrl-k x", "tab")
    composed = ("alt-s", "ß", "alt-s a", "ß a", "ß a b", "ctrl-alt-q x", "@ x",
                "", "@", "alt-s->ß", "alt-s->ß a", "alt-s->ß a b", "ctrl-alt-q->@", "ctrl-alt-q->@ x")
    suffixes = []
    for index in range(2):
        for policy in policies:
            for n in range(3):
                candidate = "B9:k alt-s;" if index == 0 and n < 2 else "A9:k alt-s x;"
                suffixes.append(b"suffix " + policy + f" {index} {n} {index} [{candidate}]".encode())
    if [line for line in lines if line.startswith(b"suffix ")] != suffixes:
        raise SystemExit("Unexpected Option-S completion or visible action")
    records = iter(line for line in lines if line.startswith((b"shortcut ", b"visible ")))
    differences = set()
    for case in range(64):
        first = {}
        for policy in policies:
            for depth in range(6):
                prefix = policy + f" {case} {depth} ".encode()
                inputs = base if case < 32 else composed
                for keys in (None, *inputs):
                    kind = b"visible" if keys is None else b"shortcut"
                    label = kind + b" " + prefix
                    if keys is not None:
                        label += f"[{keys}] ".encode()
                    row = next(records, b"")
                    if not row.startswith(label) or not row.endswith(b"]"):
                        raise SystemExit(f"Missing or malformed shortcut observation {label!r}")
                    result = row[len(label):]
                    if policy == policies[0]:
                        first[depth, keys] = result
                    elif result != first[depth, keys]:
                        differences.add(kind)
    if next(records, None) is not None or differences != {b"visible", b"shortcut"}:
        raise SystemExit("Unexpected shortcut records or missing policy differences")


def check_images(lines):
    icons = [line for line in lines if line.startswith(b"ico ")]
    expected = [f"ico {i} {0x01020300 + (i if i < 256 else 0)}".encode() for i in range(512)]
    if icons != expected:
        raise SystemExit("Unexpected ICO mask, row order or embedded alpha")
    pairs = [0xFFFFFFFF000000FF, 0x232323FF0A0A0AFF, 0x0A2023FF030201FF]
    expected_pnm = [f"pnm {i} {v}".encode() for i, v in enumerate(pairs * 2 + ["invalid"] * 3)]
    if [line for line in lines if line.startswith(b"pnm ")] != expected_pnm:
        raise SystemExit("Unexpected plain or binary PNM pixels or sample validation")
    pam = iter(line for line in lines if line.startswith(b"pam "))
    for maximum in (1, 14, 28, 127, 255, 256, 352, 386, 1023, 65535):
        for x in range(34):
            row = next(pam, b"").split()
            if len(row) != 4 or row[1:3] != [str(maximum).encode(), str(x).encode()]:
                raise SystemExit(f"Missing PAM sample {maximum} {x}")
            b, g, r, a = int(row[3]).to_bytes(4, "big")
            if not (r == g == b and a == 255 and (x < 32 or r == 255)):
                raise SystemExit(f"Unexpected PAM channels {row!r}")
    if next(pam, None) is not None:
        raise SystemExit("Extra PAM observations")

    tga = iter(line for line in lines if line.startswith(b"tga "))
    for kind in (2, 3):
        for x in range(256):
            if kind == 2:
                channel = round((x % 32) * 255 / 31)
                pixel = bytes([channel, 255 - channel, channel, 255])
            else:
                pixel = bytes([255 - x] * 3 + [x])
            expected = f"tga {kind} {x} {int.from_bytes(pixel, 'big')}".encode()
            if next(tga, None) != expected:
                raise SystemExit(f"Expected TGA sample {expected!r}")
    if next(tga, None) is not None:
        raise SystemExit("Extra TGA observations")

    records = iter(line for line in lines if line.startswith(b"image "))
    for label, count in (("still", 1), ("legacy", 1), ("gif", 4), ("animation", 256)):
        for index in range(count + 1):
            extent = int(index < count)
            if not extent:
                pixel, ns = 0, 100_000_000
            elif label == "still":
                pixel, ns = 0x0020FF80, 0
            elif label == "legacy":
                pixel, ns = 0xFF200080, 17_000_000
            elif label == "gif":
                # Blue, out-of-range index over blue, local green, global blue.
                pixel = 0x00FF00FF if index == 2 else 0xFF0000FF
                ns = 130_000_000 if index == 0 else 0
            else:
                pixel = int.from_bytes(bytes([255 - index, 47, index, index]), "big")
                ns = index ** 3 * 245_123_457 + 1
            # Bound the denominator so the entire millisecond ratio fits u32.
            limit = min(2**32 - 1, 2**32 // (ns // 1_000_000 + 1))
            delay = Fraction(ns, 1_000_000).limit_denominator(limit)
            expected = (f"image {label} {index} {extent} {extent} {pixel} {ns} "
                        f"{delay.numerator} {delay.denominator}").encode()
            actual = next(records, None)
            if actual != expected:
                raise SystemExit(f"Expected {expected!r}, got {actual!r}")
    if next(records, None) is not None:
        raise SystemExit("Extra image observations")


def compare(checkout, output):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=checkout, text=True).strip()

    if git("rev-parse", "HEAD") != REVISION or git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit(f"Expected unmodified GPUI {REVISION}")
    output.mkdir(exist_ok=True, parents=True)
    # Reuse the same Cargo.lock and compiled crates as the visual workflow.
    # This path is exclusively created and removed even on a compiler failure.
    source = checkout / "crates/gpui_visual_tests/src/bin/zgpui_runtime_trace.rs"
    fixture = Path(__file__).with_name("runtime_trace.rs").read_bytes()
    stream = source.open("xb")
    try:
        with stream:
            stream.write(fixture)
        rust = run(["cargo", "+1.100.0", "run", "--locked", "-p", "gpui_visual_tests",
                    "--features", "test-support,gpui/image", "--bin", "zgpui_runtime_trace"],
                   checkout, output / "rust.txt")
    finally:
        source.unlink()
    zig = run(["zig", "build", "runtime-trace", "-j2"], ROOT, output / "zig.txt")
    if rust != zig:
        lines = difflib.unified_diff([repr(x) for x in rust], [repr(x) for x in zig],
                                     fromfile="Rust", tofile="Zig", lineterm="")
        for _, line in zip(range(80), lines):
            print(line, file=sys.stderr)
        raise SystemExit("Runtime traces differ")
    if (rust.count(b"deferred") != 129 or sum(line.startswith(b"window ") for line in rust) != 36
            or sum(line.startswith(b"release ") for line in rust) != 1
            or sum(line.startswith(b"key ") for line in rust) != 108
            or rust[-1]):
        raise SystemExit("Incomplete runtime trace")
    check_images(rust)
    check_shortcuts(rust)
    controls = [line.split() for line in rust if line.startswith(b"control ")]
    counts = [int(row[-2]) for row in controls if row[2] == b"SpinButton"]
    switches = [int(row[-1]) for row in controls if row[2] == b"Switch"]
    if (len(controls) != 32 or counts != list(range(8)) or switches != [0, 1] * 4
            or sum(line.startswith(b"controls close ") for line in rust) != 1):
        raise SystemExit("Incomplete accessibility or pointer dispatch trace")
    scroll = [line for line in rust if line.startswith(b"scroll ")]
    if scroll != [
        b"scroll child 1 -10", b"scroll parent", b"scroll child 2 -30",
        b"scroll child 3 -120", b"scroll parent", b"scroll child 4 -120", b"scroll parent",
        b"scroll child 5 -105", b"scroll parent",
        b"scroll close 0",
    ]:
        raise SystemExit("Unexpected overflow scroll offsets or propagation order")
    button = [line for line in rust if line.startswith((b"clip ", b"activate "))]
    if button != [
        b"clip down-out 125", b"clip up-out 125", b"clip up-out 75", b"clip down 25",
        b"activate click enter", b"activate click space", b"activate child space",
        b"activate parent space", b"clip close 0",
    ]:
        raise SystemExit("Unexpected clipped mouse bounds or keyboard click propagation")
    print(f"{len(rust)-1} public runtime observations matched GPUI {REVISION[:12]}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=ROOT / "target/runtime")
    options = parser.parse_args()
    compare(options.checkout.resolve(), options.out.resolve())
