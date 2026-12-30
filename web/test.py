"""Sandboxed headless browser verification, launched by zig build web-test."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import shutil
import struct
import subprocess
import tempfile
import threading
import time
import zlib

HERE = Path(__file__).resolve().parent
DEFAULT = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def stop_browser(proc, timeout=15):
    """Wait for the browser and its profile-writing helpers before cleanup."""
    proc.terminate()
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        raise
    if os.name != "posix":
        return
    # Chrome may exit while its storage process still has open directories.
    # start_new_session confines this wait to the browser we just launched.
    deadline = time.monotonic() + timeout
    while True:
        try:
            os.killpg(proc.pid, 0)
        except ProcessLookupError:
            return
        except PermissionError:
            # A sandboxed helper can still exist but reject signal probes.
            pass
        if time.monotonic() >= deadline:
            raise subprocess.TimeoutExpired("Chrome helpers", timeout)
        time.sleep(0.02)


def badge_png():
    """Opaque orange square for the public URI image loader and GPU atlas."""
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))
    header = struct.pack(">IIBBBBB", 16, 16, 8, 2, 0, 0, 0)
    pixels = (bytes([0]) + bytes([241, 93, 37]) * 16) * 16
    return (bytes.fromhex("89504e470d0a1a0a") + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def main(binary, browser=None, *, threads=None):
    page = "/?test&threads" if threads else "/?test"
    browser = browser or shutil.which("chromium") or shutil.which("google-chrome") or DEFAULT
    files = {
        page: ("text/html; charset=utf-8", (HERE / "index.html").read_bytes()),
        "/hello_web.wasm": ("application/wasm", Path(binary).read_bytes()),
        "/wgpu.mjs": ("text/javascript", (HERE.parent / "src/wgpu/web.mjs").read_bytes()),
        "/badge.png": ("image/png", badge_png()),
        "/payload": ("text/plain", "hello, GPUI 🌐".encode()),
        "/slow": ("text/plain", b"delayed"),
    }
    if threads:
        for path in ["/stalled-body", "/dropped", "/dropped-before-fetch"]:
            files[path] = ("application/octet-stream", b"\x01\x02")
        # Same sequence and stream length as the pinned worker-fetch test.
        files["/stream"] = ("application/octet-stream", bytes(
            value for i in range(32768) for value in (i % 251, i % 239, i % 227)))
        files["/hello_web_threads.wasm"] = ("application/wasm", Path(threads).read_bytes())
    for module in ["events", "host", "worker", "threads", "webgl", "check"]:
        files["/" + module + ".mjs"] = ("text/javascript", (HERE / (module + ".mjs")).read_bytes())
    for style in ["Regular", "Bold"]:
        font = HERE.parent / "src/apple_text/fixtures" / f"GpuiTestFallback-{style}.ttf"
        files["/font/" + style] = ("font/ttf", font.read_bytes())
    fonts = HERE.parent / "src/visual_tests/fonts"
    files["/font/Lilex"] = ("font/ttf", (fonts / "lilex/Lilex-Regular.ttf").read_bytes())
    files["/font/Devanagari"] = ("font/ttf", (fonts / "noto/NotoSansDevanagari-Regular.ttf").read_bytes())
    done = threading.Event()
    results = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path not in files:
                return self.send_error(404)
            if self.path == "/payload" and self.headers.get_all("X-Gpui-Field") != ["last"]:
                return self.send_error(400, "Expected the final case-insensitive header value")
            if self.path == "/slow":
                time.sleep(.4)
            mime, body = files[self.path]
            try:
                self.send_response(200)
                if threads:
                    self.send_header("Cross-Origin-Opener-Policy", "same-origin")
                    self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                if self.path in ["/stalled-body", "/dropped", "/dropped-before-fetch"]:
                    self.wfile.write(body[:1])
                    time.sleep(.4)
                    self.wfile.write(body[1:])
                elif self.path == "/stream":
                    for offset in range(0, len(body), 2047):
                        self.wfile.write(body[offset:offset + 2047])
                        time.sleep(.001)
                else:
                    self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass  # expected for cancelled requests

        def do_POST(self):
            if self.path != "/result" or self.headers.get("Origin") != origin:
                return self.send_error(403)
            size = min(16384, int(self.headers["Content-Length"]))
            results.append(self.rfile.read(size).decode())
            self.send_response(204)
            self.end_headers()
            done.set()

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        origin = "http://127.0.0.1:" + str(server.server_port)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        with tempfile.TemporaryDirectory(prefix="gpui-web-") as profile:
            with subprocess.Popen([
                browser, "--headless", "--no-first-run", "--no-default-browser-check",
                "--use-mock-keychain", "--disable-background-networking", "--disable-extensions", "--window-size=800,600",
                "--user-data-dir=" + profile, origin + page,
            ], start_new_session=os.name == "posix") as proc:
                try:
                    if not done.wait(45):
                        raise SystemExit("Timed out waiting for GPUI browser test")
                    print(results[0], flush=True)
                finally:
                    server.shutdown()
                    stop_browser(proc)
    if not results[0].startswith("PASS "):
        raise SystemExit(1)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("browser", nargs="?")
    parser.add_argument("--threads")
    main(**vars(parser.parse_intermixed_args()))
