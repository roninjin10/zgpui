"""Build the WASI fixture and check actual WebGPU canvas pixels in Chrome.

Usage: python3 src/wgpu/browser_test.py /path/to/chrome
Requires Zig 0.17.1, Python 3.9+, and a sandboxed Chrome with WebGPU.
"""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

HERE = Path(__file__).resolve().parent
PAGE = b"""<!doctype html><canvas></canvas><script type="module">
import {createImports} from "./web.mjs";
async function run() {
    const canvas = document.querySelector("canvas");
    let wasm;
    const host = createImports({getMemory:()=>wasm.exports.memory, getCanvas:()=>canvas});
    const device = await host.prepare(1);
    device.pushErrorScope("validation");
    const binary = await (await fetch("/fixture.wasm")).arrayBuffer();
    const module = await WebAssembly.compile(binary);
    const wasi = {};
    // This fixture has no filesystem or stdio requirements. ENOSYS for
    // unused WASI imports, no access to host files or environment.
    for (const i of WebAssembly.Module.imports(module)) {
        if (i.module === "wasi_snapshot_preview1") wasi[i.name] = () => 52;
    }
    wasm = await WebAssembly.instantiate(module, {env:host.imports, wasi_snapshot_preview1:wasi});
    const error = wasm.exports.renderFixture();
    if (error) throw Error("fixture error " + error);
    // Snapshot within this task before browser presentation transfers the
    // current texture away from the GPUCanvasContext.
    const copy = document.createElement("canvas");
    copy.width = canvas.width;
    copy.height = canvas.height;
    const context = copy.getContext("2d");
    context.drawImage(canvas, 0, 0);
    const pixels = context.getImageData(0,0,31,21).data;
    const validation = await device.popErrorScope();
    if (validation) throw Error(validation.message);
    await device.queue.onSubmittedWorkDone();
    for (let i=0; i<31*21; ++i) {
        const pixel=pixels.slice(i*4, i*4+4);
        const expected=i%31<23?"255,0,0,255":i%31<27?"0,255,0,255":"0,0,0,255";
        if(pixel.join()!==expected) throw Error("pixel "+i+" expected "+expected+" got "+pixel.join());
    }
    wasm.exports.closeFixture();
    if (host.liveHandles()) throw Error("leaked GPU handles: " + host.liveHandles());
    return "PASS 651 canvas pixels, validation clean, zero live handles";
}
run().catch(e=>"FAIL "+e.message+" "+e.stack).then(body=>fetch("/result",{method:"POST",body}));
</script>"""


def main(chrome):
    with tempfile.TemporaryDirectory(prefix="gpui-wgpu-", dir=Path.cwd()) as temp:
        folder = Path(temp)
        binary = folder / "fixture.wasm"
        subprocess.run([
            "zig", "build-exe", "-j2", "-fno-entry", "-rdynamic", "-target", "wasm32-wasi",
            "-OReleaseSmall", "-fsingle-threaded", "--dep", "wgpu",
            "-Mroot=" + str(HERE / "browser_test.zig"),
            "-Mwgpu=" + str(HERE.parent / "wgpu.zig"), "-femit-bin=" + str(binary),
        ], check=True)
        files = {
            "/": ("text/html", PAGE),
            "/web.mjs": ("text/javascript", (HERE / "web.mjs").read_bytes()),
            "/fixture.wasm": ("application/wasm", binary.read_bytes()),
        }
        done = threading.Event()
        results = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path not in files:
                    self.send_error(404)
                    return
                mime, body = files[self.path]
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                if self.path != "/result" or self.headers.get("Origin") != origin:
                    self.send_error(403)
                    return
                results.append(self.rfile.read(min(8192, int(self.headers["Content-Length"]))).decode())
                self.send_response(204)
                self.end_headers()
                done.set()

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            origin = "http://127.0.0.1:" + str(server.server_port)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            with subprocess.Popen([
                chrome, "--headless", "--no-first-run", "--no-default-browser-check",
                "--disable-background-networking", "--disable-extensions",
                "--user-data-dir=" + str(folder / "profile"), origin + "/",
            ]) as process:
                try:
                    if not done.wait(60):
                        raise SystemExit("Timed out waiting for canvas validation")
                finally:
                    server.shutdown()
                    process.terminate()
                    process.wait(timeout=15)
            print(results[0])
            if not results[0].startswith("PASS "):
                raise SystemExit(1)


if __name__ == "__main__":
    main(sys.argv[1])
