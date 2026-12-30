"""Check the signed simulator app on an isolated, temporary iPhone."""
import json
from pathlib import Path
import subprocess
import time
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "zig-out/ios/ZGPUIIosExample.app"
PIXELS = APP.parent / "pixels"
BUNDLE = "org.zgpui.ios-example"


def simctl(*args, timeout=120):
    print("simctl", args[0], flush=True)
    return subprocess.check_output(
        ["xcrun", "simctl", *args], text=True, timeout=timeout,
    ).strip()


def device_pair():
    inventory = json.loads(simctl("list", "-j"))
    runtimes = sorted(
        (r for r in inventory["runtimes"] if r["isAvailable"]
         and ".SimRuntime.iOS-" in r["identifier"]),
        key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True,
    )
    for runtime in runtimes:
        # Use an installed pairing, never boot or alter an existing device.
        key = runtime["identifier"]
        for device in inventory["devices"].get(key, []):
            device_type = device.get("deviceTypeIdentifier", "")
            if device["isAvailable"] and ".SimDeviceType.iPhone-" in device_type:
                return key, device_type
        supported = runtime.get("supportedDeviceTypes", [])
        for kind in reversed(supported):
            if ".SimDeviceType.iPhone-" in kind["identifier"]:
                return key, kind["identifier"]
    raise SystemExit("Install an iOS Simulator runtime with an available iPhone in Xcode.")


def verify(udid):
    simctl("boot", udid)
    print(simctl("bootstatus", udid, "-b", timeout=420), flush=True)
    # The first install may block while a new runtime prepares its app
    # database, even after bootstatus reports completion. Keep a separate
    # deadline for provisioning so the app launch checks stay strict.
    simctl("install", udid, str(APP), timeout=300)
    # On newly provisioned iOS 26 runtimes the application database can
    # still be indexing long after bootstatus and install have returned.
    container = Path(simctl("get_app_container", udid, BUNDLE, "data", timeout=240))
    if not container.is_absolute() or not container.is_dir():
        raise RuntimeError("Simulator returned an invalid app container")
    status = container / "Documents/zgpui.txt"
    launch(udid, status, "--verify")
    check_pixels(udid)
    # A fresh process also exercises the restored scene configuration.
    simctl("terminate", udid, BUNDLE)
    launch(udid, status, "--verify-input")


def launch(udid, status, mode):
    status.unlink(missing_ok=True)
    args = ["xcrun", "simctl", "launch", udid, BUNDLE, mode]
    print("simctl launch", mode, flush=True)
    # On a newly created simulator the first launch can spend minutes
    # provisioning services before the host enters main. The host writes
    # "starting" before calling Zig. Observe that signal even if simctl
    # has not returned yet, and never reset the app clock on progress.
    start = time.monotonic()
    command_limit = 300 if mode == "--verify" else 120
    app_start = None
    acknowledged = False
    previous = None
    with subprocess.Popen(args) as process:
        try:
            while True:
                code = process.poll()
                elapsed = time.monotonic() - start
                if not acknowledged and elapsed >= command_limit:
                    raise TimeoutError(f"simctl launch exceeded {command_limit}s at {previous}")
                if app_start is not None and elapsed - app_start >= 75 and previous != "passed":
                    raise TimeoutError(f"iOS application stalled at {previous}")
                if code is not None and not acknowledged:
                    if code != 0:
                        raise subprocess.CalledProcessError(code, args)
                    print(f"simctl launch returned after {elapsed:.1f}s", flush=True)
                    acknowledged = True
                state = status.read_text() if status.is_file() else "waiting"
                if state != previous:
                    print(f"Simulator check {state} after {elapsed:.1f}s", flush=True)
                    previous = state
                if app_start is None and (acknowledged or state != "waiting"):
                    app_start = elapsed
                if state == "passed":
                    if acknowledged:
                        return
                elif state not in {"waiting", "starting", "scene", "uikit", "editor", "edited", "refocused"}:
                    raise RuntimeError("iOS application reported " + state)
                time.sleep(0.2)
        finally:
            if process.poll() is None:
                process.kill()


def check_pixels(udid):
    # A frame callback proves the scene exists. Check independently that
    # the actual display contains the app background, button and text.
    screenshot = APP.parent / "simulator.png"
    screenshot.unlink(missing_ok=True)
    simctl("io", udid, "screenshot", "--type=png", str(screenshot))
    subprocess.run([str(PIXELS), str(screenshot)], check=True, timeout=30)


def main():
    if not APP.is_dir() or not PIXELS.is_file():
        raise SystemExit("Run bash examples/ios/build-simulator.sh first.")
    runtime, kind = device_pair()
    print("Using", runtime, kind, flush=True)
    udid = simctl("create", "zgpui-" + uuid4().hex, kind, runtime)
    try:
        verify(udid)
    except BaseException:
        subprocess.run([
            "xcrun", "simctl", "spawn", udid, "log", "show", "--last", "2m",
            "--style", "compact", "--predicate", 'process == "zgpui_ios_example"',
        ], timeout=45, check=False)
        raise
    finally:
        try:
            subprocess.run(["xcrun", "simctl", "shutdown", udid], timeout=90, check=False)
        finally:
            simctl("delete", udid, timeout=90)


if __name__ == "__main__":
    main()
