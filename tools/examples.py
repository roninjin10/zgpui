#!/usr/bin/env python3
"""Run every pinned GPUI example in a fresh native process with virtual windows."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "zig-out/bin" /
                        ("gallery.exe" if os.name == "nt" else "gallery"))
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    # crates/gpui/Cargo.toml names the nested view_example_main.rs target view_example.
    paths = json.loads((ROOT / "reference.json").read_text())["examples"]
    expected = sorted(Path(path).parts[1].removesuffix(".rs") for path in paths)
    actual = subprocess.check_output([binary, "--list"], cwd=ROOT, text=True,
                                     timeout=args.timeout).splitlines()
    if expected != actual:
        raise SystemExit(f"catalog differs from reference.json\nexpected {expected}\nactual {actual}")
    failed = []
    for name in actual:
        print(name, flush=True)
        try:
            result = subprocess.run([binary, name, "--headless"], cwd=ROOT,
                                    timeout=args.timeout, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, errors="replace")
        except subprocess.TimeoutExpired:
            print(f"{name} exceeded {args.timeout:g} seconds", file=sys.stderr)
            failed.append(name)
            continue
        if result.returncode or any(marker in result.stderr for marker in
                                    ("[gpa] (err)", "[default] (err)", "memory address 0x", "leaked:")):
            failed.append(name)
            print(f"{name} exited {result.returncode}\n{result.stdout}{result.stderr}", file=sys.stderr)
    if failed:
        raise SystemExit("failed examples: " + ", ".join(failed))
    print(f"Ran all {len(actual)} examples")


if __name__ == "__main__":
    main()
