#!/usr/bin/env python3
"""Run Linux and FreeBSD native tests under a temporary X server and compositor."""
import argparse
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SOCKET = "wayland-zgpui-ci"
MARKER = "ZGPUI_LINUX_NATIVE_PASS"
FREEBSD = sys.platform.startswith("freebsd")
LIBS = (["-lc", "-lpthread", "-L/usr/local/lib"] if FREEBSD else ["-lc", "-ldl"]) + (
    "-lX11 -lX11-xcb -lxcb -lxcb-dri3 -lXi -lXext -lXcursor "
    "-lXrandr -lxkbcommon -lxkbcommon-x11 -lwayland-client -lwayland-cursor"
).split()


def clean_environment(tmp, library):
    """Pass no session sockets, bus addresses, tokens or driver overrides."""
    manifests = Path("/usr/local/share/vulkan/icd.d" if FREEBSD else "/usr/share/vulkan/icd.d")
    machine = platform.machine()
    names = {"amd64": "x86_64", "arm64": "aarch64"}
    for suffix in ["." + machine, "." + names.get(machine, machine), ""]:
        icd = manifests / ("lvp_icd" + suffix + ".json")
        if icd.is_file():
            break
    else:
        raise RuntimeError("Install the Mesa lavapipe Vulkan ICD")
    for name in ["runtime", "home", "config", "cache", "data"]:
        (tmp / name).mkdir(mode=0o700)
    return {
        "PATH": "/usr/local/bin:/usr/bin:/bin" if FREEBSD else "/usr/bin:/bin",
        "HOME": str(tmp / "home"),
        "XDG_RUNTIME_DIR": str(tmp / "runtime"),
        "XDG_CONFIG_HOME": str(tmp / "config"),
        "XDG_CACHE_HOME": str(tmp / "cache"),
        "XDG_DATA_HOME": str(tmp / "data"),
        "LANG": "C.UTF-8",
        "TMPDIR": str(tmp),
        "ZGPUI_NATIVE_SANDBOX": str(tmp),
        "ZGPUI_WGPU_LIBRARY": str(library),
        "LIBGL_ALWAYS_SOFTWARE": "1",
        "GALLIUM_DRIVER": "llvmpipe",
        "VK_ICD_FILENAMES": str(icd),
        "VK_DRIVER_FILES": str(icd),
    }


def build(binary, env):
    zig = shutil.which("zig")
    if zig is None:
        raise RuntimeError("Zig 0.17.1 is required on PATH")
    subprocess.run(
        [
            str(Path(zig).resolve()), "test", "-j2", "--test-filter", "linux native",
            "--test-no-exec", "-femit-bin=" + str(binary), *LIBS,
            "--dep", "zafi", "-Mroot=src/linux_native.zig", "--dep", "zafi_options",
            "-Mzafi=vendor/zafi/src/root.zig",
            "-Mzafi_options=src/linux_native/zafi_options.zig",
        ],
        check=True,
        env=env,
        cwd=ROOT,
    )


def in_xvfb():
    tmp = Path(os.environ["ZGPUI_NATIVE_SANDBOX"])
    if (
        not tmp.is_absolute()
        or not tmp.name.startswith("zgpui-linux-")
        or os.environ["XAUTHORITY"] != str(tmp / "authority")
        or os.environ["HOME"] != str(tmp / "home")
        or os.environ["XDG_RUNTIME_DIR"] != str(tmp / "runtime")
        or not re.fullmatch(r":[0-9]+", os.environ["DISPLAY"])
        or any(k in os.environ for k in ("DBUS_SESSION_BUS_ADDRESS", "WAYLAND_SOCKET", "WAYLAND_DISPLAY"))
    ):
        raise RuntimeError("Expected a private xvfb-run session")
    log = tmp / "weston.log"
    # A nested X11 backend supplies wl_seat even on a runner without inputs.
    weston = subprocess.Popen(
        [
            "weston", "--no-config", "--backend=x11-backend.so", "--shell=kiosk-shell.so",
            "--width=800", "--height=600", "--idle-time=0", "--socket=" + SOCKET,
            "--log=" + str(log),
        ],
        cwd=tmp,
    )
    try:
        deadline = time.monotonic() + 15
        while not (tmp / "runtime" / SOCKET).is_socket():
            if weston.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("Weston failed to start")
            time.sleep(0.05)
        result = subprocess.run(
            [str(tmp / "integration")],
            env={**os.environ, "WAYLAND_DISPLAY": SOCKET},
            cwd=tmp,
            timeout=120,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        print(result.stdout, end="", flush=True)
        result.check_returncode()
        if MARKER not in result.stdout:
            raise RuntimeError("The native rendering assertions did not run")
    except BaseException:
        if log.is_file():
            print(log.read_text(errors="replace"), file=sys.stderr)
        raise
    finally:
        weston.terminate()
        try:
            weston.wait(timeout=5)
        except subprocess.TimeoutExpired:
            weston.kill()
            weston.wait()


def main():
    if sys.platform != "linux" and not FREEBSD:
        raise SystemExit("This fixture requires Linux or FreeBSD")
    if sys.argv[1:] == ["--in-xvfb"]:
        return in_xvfb()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path, help="Verified wgpu-native v29.0.1.1 shared library")
    args = parser.parse_args()
    if not args.library.is_absolute() or not args.library.is_file():
        parser.error("Provide the absolute path to libwgpu_native.so")
    with tempfile.TemporaryDirectory(prefix="zgpui-linux-") as directory:
        tmp = Path(directory).resolve()
        env = clean_environment(tmp, args.library)
        build(tmp / "integration", env)
        authority = tmp / "authority"
        authority.touch(mode=0o600)
        subprocess.run(
            [
                "xvfb-run", "-a", "-f", str(authority), "-e", "/dev/stderr",
                "-s", "-screen 0 1280x800x24 -nolisten tcp -noreset",
                sys.executable, "-I", str(Path(__file__).resolve()), "--in-xvfb",
            ],
            cwd=tmp,
            env=env,
            check=True,
        )


if __name__ == "__main__":
    main()
