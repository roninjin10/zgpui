#!/usr/bin/env python3
"""Run an already-built starter once, with a deadline independent of build time."""
import argparse
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def launch(command, *, timeout, env=None):
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError("The launch timeout must be finite and positive")
    with subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL) as child:
        try:
            status = child.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            print(f"Headless launch exceeded {timeout:g} seconds (pid {child.pid})", file=sys.stderr)
            try:
                if sys.platform == "darwin":
                    # Keep the trace in CI output even when the temporary app
                    # and package cache are removed. Sampling is best effort.
                    try:
                        with tempfile.TemporaryDirectory() as tmp:
                            trace = Path(tmp) / "stack.txt"
                            subprocess.run(["/usr/bin/sample", str(child.pid), "1", "5", "-file", trace],
                                           timeout=4, check=False)
                            if trace.exists():
                                stack = trace.read_text(errors="replace").split("Binary Images:")[0]
                                print(stack[:16000], file=sys.stderr)
                    except (OSError, subprocess.TimeoutExpired) as exc:
                        print(f"Could not capture the macOS stack ({exc})", file=sys.stderr)
            finally:
                child.kill()
                child.wait()
            raise
        if status:
            raise subprocess.CalledProcessError(status, command)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--timeout", type=float, default=30)
    args = parser.parse_args()
    try:
        launch([os.fspath(args.executable.resolve(strict=True)), "--headless"], timeout=args.timeout)
    except subprocess.TimeoutExpired:
        return 124
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
