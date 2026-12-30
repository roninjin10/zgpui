"""Check the signed simulator app on an isolated, temporary iPhone."""
import json
from pathlib import Path
import subprocess
import tempfile
import time
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "zig-out/ios/ZGPUIIosExample.app"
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
    simctl("install", udid, str(APP))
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
    print(mode, simctl("launch", udid, BUNDLE, mode), flush=True)
    start = time.monotonic()
    previous = None
    while time.monotonic() - start < 75:
        state = status.read_text() if status.is_file() else "waiting"
        if state != previous:
            print("Simulator check", state, flush=True)
            previous = state
        if state == "passed":
            break
        if state not in {"waiting", "starting", "scene", "uikit", "editor", "edited", "refocused"}:
            raise SystemExit("iOS application reported " + state)
        time.sleep(0.2)
    else:
        raise SystemExit(f"iOS application stalled at {previous}")


def check_pixels(udid):
    # A frame callback proves the scene exists. Check independently that
    # the actual display contains the app background, button and text.
    with tempfile.TemporaryDirectory() as tmp:
        check = Path(tmp) / "pixels"
        subprocess.run([
            "xcrun", "--sdk", "macosx", "clang", "-fobjc-arc",
            "-framework", "Foundation", "-framework", "ImageIO",
            "-framework", "CoreGraphics", str(ROOT / "examples/ios/pixels.m"),
            "-o", str(check),
        ], check=True, timeout=60)
        screenshot = APP.parent / "simulator.png"
        simctl("io", udid, "screenshot", "--type=png", str(screenshot))
        subprocess.run([str(check), str(screenshot)], check=True, timeout=30)


def main():
    if not APP.is_dir():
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
