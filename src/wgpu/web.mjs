// WebGPU host for the scalar imports in web.zig. The renderer passes only
// fixed-width words and UTF-8 strings. No Zig or C struct offsets are assumed.
const formats = new Map([
    [1, "r8unorm"], [22, "rgba8unorm"], [27, "bgra8unorm"],
    [42, "rgba32uint"], [48, "depth32float"],
]);
const blend = new Map([
    [2, "one"], [5, "src-alpha"], [6, "one-minus-src-alpha"],
    [14, "src1"], [15, "one-minus-src1"],
]);

/**
 * Merge imports into the application's env namespace. Await prepare(id)
 * before calling WebRenderer.init with the same id. A preparation is consumed
 * once. Call discard(id) if the window closes before Zig claims the device.
 */
export function createImports({ getMemory, getCanvas, gpu = globalThis.navigator?.gpu }) {
    const objects = new Map();
    const pending = new Map();
    const states = new WeakMap();
    const decoder = new TextDecoder();
    const encoder = new TextEncoder();
    let nextId = 0;
    function retain(object) {
        do { nextId = (nextId + 1) >>> 0; } while (!nextId || objects.has(nextId));
        objects.set(nextId, object);
        return nextId;
    }
    function get(id) {
        const object = objects.get(id >>> 0);
        if (!object) throw new Error("Invalid WebGPU handle " + id);
        return object;
    }
    const release = id => { objects.delete(id >>> 0); };
    const bytes = (ptr, n) => new Uint8Array(getMemory().buffer, ptr >>> 0, n >>> 0);
    const words = (ptr, n) => new Uint32Array(getMemory().buffer, ptr >>> 0, n >>> 0);
    const text = (ptr, n) => {
        const src = bytes(ptr, n);
        return decoder.decode(src.buffer instanceof ArrayBuffer ? src : src.slice());
    };
    const write = (ptr, n, value) => {
        const out = bytes(ptr, n);
        // encodeInto cannot write directly into shared Wasm memory.
        const dst = out.buffer instanceof ArrayBuffer ? out : new Uint8Array(n);
        const {written} = encoder.encodeInto(value, dst);
        if (dst !== out) out.set(dst.subarray(0, written));
        return written;
    };

    async function prepare(id) {
        if (!gpu) throw new Error("WebGPU is unavailable");
        id >>>= 0;
        if (pending.has(id)) throw new Error("Canvas already prepared");
        const canvas = getCanvas(id);
        if (!canvas) throw new Error("Missing WebGPU canvas");
        const token = {};
        pending.set(id, token);
        let device;
        try {
            const adapter = await gpu.requestAdapter();
            if (!adapter) throw new Error("WebGPU adapter unavailable");
            const dual = adapter.features.has("dual-source-blending");
            const requiredFeatures = dual ? ["dual-source-blending"] : [];
            device = await adapter.requestDevice({requiredFeatures});
            if (pending.get(id) !== token) throw new Error("Canvas closed during preparation");
            const context = canvas.getContext("webgpu");
            if (!context) throw new Error("WebGPU canvas context unavailable");
            const state = { lost: false, error: "" };
            states.set(device, state);
            device.lost.then(() => { state.lost = true; });
            device.addEventListener("uncapturederror", event => {
                state.error = event.error.message || "Uncaptured WebGPU error";
            });
            Object.assign(token, {adapter, device, context});
            return device;
        } catch (error) {
            if (pending.get(id) === token) pending.delete(id);
            device?.destroy();
            throw error;
        }
    }
    function discard(id) {
        const token = pending.get(id >>> 0);
        pending.delete(id >>> 0);
        token?.device?.destroy();
    }
    const imports = {
        zgpuTransient() { return Number(globalThis.GPUTextureUsage?.TRANSIENT_ATTACHMENT === 32); },
        zgpuClaim(id, out) {
            const token = pending.get(id >>> 0);
            if (!token?.device) return 0;
            pending.delete(id >>> 0);
            const {adapter, device, context} = token;
            words(out, 5).set([gpu, adapter, device, device.queue, context].map(retain));
            return 1;
        },
        zgpuStatus(id, ptr, cap) {
            const state = states.get(get(id));
            if (state.lost) return -1;
            if (!state.error) return 0;
            const n = write(ptr, cap, state.error);
            state.error = "";
            return n;
        },
        zgpuInfo(id, ptr, cap) {
            const info = get(id).info;
            const name = info?.description || [info?.vendor, info?.architecture].filter(Boolean).join(" ");
            return write(ptr, cap, name || "WebGPU");
        },
        zgpuLimits(id, out) {
            const l = get(id).limits;
            words(out, 6).set([l.maxTextureDimension2D, l.maxStorageBuffersPerShaderStage,
                l.minUniformBufferOffsetAlignment, l.minStorageBufferOffsetAlignment,
                Math.min(l.maxStorageBufferBindingSize, 0xffffffff),
                Math.min(l.maxBufferSize, 0xffffffff)]);
        },
        zgpuFormat() { return gpu.getPreferredCanvasFormat() === "bgra8unorm" ? 27 : 22; },
        wgpuDeviceHasFeature(id, feature) {
            return Number(feature === 17 && get(id).features.has("dual-source-blending"));
        },
        zgpuBuffer(id, usage, size) {
            return retain(get(id).createBuffer({size: size >>> 0, usage}));
        },
        zgpuTexture(id, usage, width, height, format) {
            return retain(get(id).createTexture({size: [width, height], format: formats.get(format), usage}));
        },
        zgpuView(id, format) {
            return retain(get(id).createView(format ? {format: formats.get(format)} : {}));
        },
        zgpuSampler(id, mag, min) {
            return retain(get(id).createSampler({
                magFilter: mag === 2 ? "linear" : "nearest",
                minFilter: min === 2 ? "linear" : "nearest",
            }));
        },
        zgpuShader(id, ptr, n) { return retain(get(id).createShaderModule({code: text(ptr, n)})); },
        zgpuLayout(id, ptr, count) {
            const data = words(ptr, count * 5);
            const entries = [];
            for (let i = 0; i < data.length; i += 5) {
                const [binding, visibility, buffer, sampler, texture] = data.subarray(i, i + 5);
                const entry = {binding, visibility};
                if (buffer) entry.buffer = {type: buffer === 2 ? "uniform" : "read-only-storage"};
                else if (sampler) entry.sampler = {type: "filtering"};
                else entry.texture = {sampleType: texture === 6 ? "uint" : "float"};
                entries.push(entry);
            }
            return retain(get(id).createBindGroupLayout({entries}));
        },
        zgpuGroup(id, layout, ptr, count) {
            const data = words(ptr, count * 5);
            const entries = [];
            for (let i = 0; i < data.length; i += 5) {
                const [binding, buffer, offset, size, other] = data.subarray(i, i + 5);
                const resource = buffer ? {buffer: get(buffer), offset, size} : get(other);
                entries.push({binding, resource});
            }
            return retain(get(id).createBindGroup({layout: get(layout), entries}));
        },
        zgpuPipelineLayout(id, ptr, count) {
            const bindGroupLayouts = Array.from(words(ptr, count), get);
            return retain(get(id).createPipelineLayout({bindGroupLayouts}));
        },
        zgpuPipeline(id, layout, shader, vs, vsLen, fs, fsLen, format, writeMask,
                     src, dst, alphaSrc, alphaDst, depthWrite) {
            const module = get(shader);
            const target = {format: formats.get(format), writeMask};
            if (src) target.blend = {
                color: {srcFactor: blend.get(src), dstFactor: blend.get(dst)},
                alpha: {srcFactor: blend.get(alphaSrc), dstFactor: blend.get(alphaDst)},
            };
            return retain(get(id).createRenderPipeline({
                layout: get(layout),
                vertex: {module, entryPoint: text(vs, vsLen)},
                fragment: {module, entryPoint: text(fs, fsLen), targets: [target]},
                primitive: {topology: "triangle-strip"},
                depthStencil: {format: "depth32float", depthCompare: "greater", depthWriteEnabled: !!depthWrite},
            }));
        },
        wgpuDeviceCreateCommandEncoder(id) { return retain(get(id).createCommandEncoder()); },
        zgpuPass(id, view, depth, r, g, b, a) {
            return retain(get(id).beginRenderPass({
                colorAttachments: [{view: get(view), clearValue: [r, g, b, a], loadOp: "clear", storeOp: "store"}],
                depthStencilAttachment: {view: get(depth), depthClearValue: 0, depthLoadOp: "clear", depthStoreOp: "discard"},
            }));
        },
        wgpuRenderPassEncoderSetPipeline(id, pipeline) { get(id).setPipeline(get(pipeline)); },
        wgpuRenderPassEncoderSetBindGroup(id, index, group) { get(id).setBindGroup(index, get(group)); },
        wgpuRenderPassEncoderSetViewport(id, ...args) { get(id).setViewport(...args); },
        wgpuRenderPassEncoderDraw(id, ...args) { get(id).draw(...args); },
        wgpuRenderPassEncoderEnd(id) { get(id).end(); },
        wgpuCommandEncoderFinish(id) { return retain(get(id).finish()); },
        wgpuQueueSubmit(id, count, commands) { get(id).submit(Array.from(words(commands, count), get)); },
        wgpuQueueWriteBuffer(id, buffer, offset, ptr, size) {
            get(id).writeBuffer(get(buffer), Number(offset), bytes(ptr, size));
        },
        zgpuWriteTexture(id, t, x, y, ptr, size, pitch, width, height) {
            get(id).writeTexture({texture: get(t), origin: [x, y]}, bytes(ptr, size),
                {bytesPerRow: pitch, rowsPerImage: height}, [width, height]);
        },
        zgpuConfigure(id, device, format, alpha, width, height) {
            const context = get(id);
            context.canvas.width = width;
            context.canvas.height = height;
            context.configure({device: get(device), format: formats.get(format),
                alphaMode: alpha === 2 ? "premultiplied" : "opaque"});
        },
        wgpuTextureGetWidth(id) { return get(id).width; },
        wgpuTextureGetHeight(id) { return get(id).height; },
        zgpuAcquire(id) {
            try { return retain(get(id).getCurrentTexture()); }
            catch { return 0; }
        },
        wgpuSurfaceUnconfigure(id) { get(id).unconfigure(); },
        wgpuDeviceRelease(id) {
            get(id).destroy();
            release(id);
        },
    };
    for (const kind of ["Instance", "Adapter", "Surface", "Queue", "Texture", "TextureView",
            "Buffer", "Sampler", "ShaderModule", "RenderPipeline", "PipelineLayout",
            "BindGroupLayout", "BindGroup", "CommandEncoder", "CommandBuffer", "RenderPassEncoder"]) {
        imports["wgpu" + kind + "Release"] = release;
    }
    return {imports, prepare, discard, liveHandles: () => objects.size};
}
