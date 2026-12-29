"""Sandboxed headless browser verification, launched by zig build web-test."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
DEFAULT = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def main(binary, browser=None):
    browser = browser or shutil.which("chromium") or shutil.which("google-chrome") or DEFAULT
    files = {
        "/?test": ("text/html; charset=utf-8", (HERE / "index.html").read_bytes()),
        "/hello_web.wasm": ("application/wasm", Path(binary).read_bytes()),
        "/wgpu.mjs": ("text/javascript", (HERE.parent / "src/wgpu/web.mjs").read_bytes()),
        "/payload": ("text/plain", "hello, GPUI 🌐".encode()),
        "/slow": ("text/plain", b"delayed"),
    }
    for module in ["events", "host", "webgl", "check"]:
        files["/" + module + ".mjs"] = ("text/javascript", (HERE / (module + ".mjs")).read_bytes())
    for style in ["Regular", "Bold"]:
        font = HERE.parent / "src/apple_text/fixtures" / f"GpuiTestFallback-{style}.ttf"
        files["/font/" + style] = ("font/ttf", font.read_bytes())
    done = threading.Event()
    results = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path not in files:
                return self.send_error(404)
            if self.path == "/slow":
                time.sleep(.4)
            mime, body = files[self.path]
            try:
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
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
                "--user-data-dir=" + profile, origin + "/?test",
            ]) as proc:
                try:
                    if not done.wait(45):
                        raise SystemExit("Timed out waiting for GPUI browser test")
                finally:
                    server.shutdown()
                    proc.terminate()
                    proc.wait(timeout=15)
    print(results[0])
    if not results[0].startswith("PASS "):
        raise SystemExit(1)


if __name__ == "__main__":
    main(*sys.argv[1:])
