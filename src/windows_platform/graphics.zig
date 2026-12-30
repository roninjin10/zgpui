//! Zig rewrite under Apache-2.0 of GPU attachment, recovery and vsync dispatch
//! in crates/gpui_platform_windows/src/platform.rs. Session and registry
//! implementations are supplied by gpui_renderer_d3d11 and WindowsWindow.
const std = @import("std");
const p = @import("../platform.zig");
const w = @import("abi.zig");
const msg = @import("messages.zig");
const Allocator = std.mem.Allocator;
const Appearance = p.types.WindowBackgroundAppearance;

pub const worker_stopped = 0x8003;

/// Shutdown can race with a worker in SendMessageW. Service sent messages
/// while waiting, leaving queued input, quit and paint messages untouched.
pub fn joinPumpingSentMessages(thread: std.Thread) void {
    const handles = [_]usize{@intFromPtr(thread.getHandle())};
    while (true) {
        const status = w.MsgWaitForMultipleObjectsEx(1, &handles, 0xffffffff, 0x40, 4);
        if (status == 0) break;
        var message: w.Message = undefined;
        _ = w.PeekMessageW(&message, 0, 0, 0, 0x00400000);
        if (status != 1) w.Sleep(1);
    }
    thread.join();
}

/// DeviceMonitor keeps a failed reset pending and applies its backoff before
/// each new set of attempts. Keep servicing it through a driver restart.
fn runUntilStopped(registry: anytype, graphics_value: anytype) void {
    while (!registry.worker.isStopped()) {
        registry.runVsync(graphics_value) catch |err| {
            if (registry.worker.isStopped()) return;
            std.log.warn("Direct3D recovery failed ({s}), retrying", .{@errorName(err)});
            continue;
        };
        return;
    }
}

test "Windows vsync retries a failed device reset and stops on shutdown" {
    const Registry = struct {
        worker: struct {
            stopped: bool = false,
            fn isStopped(self: *@This()) bool {
                return self.stopped;
            }
        } = .{},
        attempts: usize = 0,
        fn runVsync(self: *@This(), cancel: bool) !void {
            self.attempts += 1;
            if (cancel) self.worker.stopped = true;
            if (self.attempts == 1) return error.DeviceLost;
        }
    };
    var retry = Registry{};
    runUntilStopped(&retry, false);
    try std.testing.expectEqual(2, retry.attempts);
    var cancel = Registry{};
    runUntilStopped(&cancel, true);
    try std.testing.expectEqual(1, cancel.attempts);
    runUntilStopped(&cancel, false);
    try std.testing.expectEqual(1, cancel.attempts);
}

/// Each attachment has a distinct registry and worker. The UI thread retains
/// stopped workers until they have finished sending recovery messages.
pub fn Attachment(comptime W: type, comptime Text: type, comptime Gpu: type) type {
    return struct {
        const Self = @This();
        const Session = if (Gpu != void) Gpu.D3D11Session else void;
        allocator: Allocator,
        hwnd: usize,
        token: usize,
        registry: W.WindowRegistry,
        session: Session,
        monitor: if (Gpu != void) Gpu.DeviceMonitor else void,
        refs: usize = 1,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        next_retired: ?*Self = null,

        pub fn init(a: Allocator, io: std.Io, hwnd: usize, token: usize, disable_composition: bool) !*Self {
            if (Gpu == void) return error.WindowingRequiresD3D11;
            const self = try a.create(Self);
            errdefer a.destroy(self);
            self.* = .{
                .allocator = a,
                .hwnd = hwnd,
                .token = token,
                .registry = .init(a, io, token),
                .session = try .init(a, disable_composition),
                .monitor = undefined,
            };
            errdefer self.registry.deinit();
            errdefer self.session.deinit();
            self.registry.profile_frames = @import("../profiler.zig").enabled;
            self.monitor = self.session.deviceMonitor(self, recovered);
            errdefer self.monitor.deinit();
            self.thread = try std.Thread.spawn(.{}, run, .{ self, self.graphics() });
            return self;
        }

        pub fn graphics(self: *Self) W.Graphics {
            return .{
                .context = self,
                .direct_composition = self.session.usesDirectComposition(),
                .create = createRenderer,
                .check_device = checkDevice,
            };
        }

        pub fn retire(self: *Self, list: *?*Self) void {
            self.registry.worker.stop();
            self.next_retired = list.*;
            list.* = self;
        }
        pub fn reap(list: *?*Self, wait: bool) void {
            var link = list;
            while (link.*) |item| {
                if (!wait and !item.done.load(.acquire)) {
                    link = &item.next_retired;
                    continue;
                }
                link.* = item.next_retired;
                if (wait) joinPumpingSentMessages(item.thread) else item.thread.join();
                item.release();
            }
        }
        pub fn retain(self: *Self) *Self {
            self.refs += 1;
            return self;
        }
        pub fn release(self: *Self) void {
            self.refs -= 1;
            if (self.refs != 0) return;
            std.debug.assert(self.done.load(.acquire));
            if (Gpu != void) {
                self.monitor.deinit();
                self.session.deinit();
            }
            self.registry.deinit();
            self.allocator.destroy(self);
        }
        fn run(self: *Self, graphics_value: W.Graphics) void {
            defer {
                // Only a non-blocking post follows publication of done.
                self.done.store(true, .release);
                _ = w.PostMessageW(self.hwnd, worker_stopped, self.token, 0);
            }
            @import("dispatcher.zig").setThreadDescription(w.wide("VSyncProvider"));
            runUntilStopped(&self.registry, graphics_value);
        }
        fn checkDevice(raw: *anyopaque) !void {
            const self: *Self = @ptrCast(@alignCast(raw));
            try self.monitor.check();
        }
        fn recovered(self: *Self, snapshot: *const Session) void {
            if (self.registry.worker.isStopped()) return;
            // The monitor lends this snapshot only until synchronous dispatch returns.
            _ = w.SendMessageW(self.hwnd, msg.WM_GPUI_GPU_DEVICE_LOST, self.token, w.param(snapshot));
            w.Sleep(200);
            if (!self.registry.worker.isStopped())
                _ = w.SendMessageW(self.hwnd, msg.WM_GPUI_FORCE_UPDATE_WINDOW, self.token, 0);
        }
        pub fn install(self: *Self, raw: *anyopaque) bool {
            const replacement: *const Session = @ptrCast(@alignCast(raw));
            if (!self.session.sameSession(replacement.*)) return false;
            const next = replacement.clone();
            self.session.deinit();
            self.session = next;
            return true;
        }
        fn createRenderer(raw: *anyopaque, a: Allocator, hwnd: std.os.windows.HWND) !W.Renderer {
            const self: *Self = @ptrCast(@alignCast(raw));
            const font = try Text.systemFontRenderingParams();
            const renderer = try a.create(Renderer);
            errdefer a.destroy(renderer);
            renderer.* = .{ .allocator = a, .renderer = try self.session.createRenderer(hwnd, .{
                .gamma_ratios = font.gamma_ratios,
                .grayscale_enhanced_contrast = font.grayscale_enhanced_contrast,
                .subpixel_enhanced_contrast = font.subpixel_enhanced_contrast,
                .is_bgr = font.is_bgr,
            }) };
            return .{
                .context = renderer,
                .destroy = Renderer.destroy,
                .resize = Renderer.resize,
                .draw = Renderer.draw,
                .recover = Renderer.recover,
                .mark_drawable = Renderer.mark,
                .sprite_atlas = Renderer.atlas,
                .gpu_specs = Renderer.specs,
                .render_to_image = Renderer.image,
            };
        }
        const Renderer = struct {
            allocator: Allocator,
            renderer: Gpu.D3D11Renderer,
            driver_name: [32]u8 = undefined,

            fn from(raw: *anyopaque) *Renderer {
                return @ptrCast(@alignCast(raw));
            }
            fn destroy(raw: *anyopaque) void {
                const self = from(raw);
                self.renderer.deinit();
                self.allocator.destroy(self);
            }
            fn resize(raw: *anyopaque, size: p.DeviceSize) !void {
                const renderer = &from(raw).renderer;
                renderer.tryResize(size) catch |err| {
                    // DXGI requires the old views to be released before
                    // ResizeBuffers, so even a non-removal failure may have
                    // left this renderer without a usable back buffer.
                    if (err != error.InvalidTargetSize) renderer.session.invalidateDevices();
                    return err;
                };
            }
            fn draw(raw: *anyopaque, scene: *const p.Scene, background: Appearance) !void {
                const renderer = &from(raw).renderer;
                if (renderer.skip_draws) return error.RecoveringDevice;
                renderer.draw(scene, background) catch |err| {
                    if (err == error.DeviceLost or err == error.MissingRenderTarget) renderer.session.invalidateDevices();
                    return err;
                };
            }
            fn recover(raw: *anyopaque, session: *anyopaque) !void {
                const replacement: *const Session = @ptrCast(@alignCast(session));
                replacement.recoverRenderer(&from(raw).renderer) catch |err| {
                    if (err != error.DifferentSession) replacement.invalidateDevices();
                    return err;
                };
            }
            fn mark(raw: *anyopaque) void {
                from(raw).renderer.markDrawable();
            }
            fn atlas(raw: *anyopaque) p.PlatformAtlas {
                return from(raw).renderer.spriteAtlas().platform();
            }
            fn specs(raw: *anyopaque, a: Allocator) !?p.GpuSpecs {
                const self = from(raw);
                var value = try self.renderer.gpuSpecs(a);
                return value.intoPlatform(&self.driver_name);
            }
            fn image(raw: *anyopaque, _: Allocator, scene: *const p.Scene, background: Appearance) !p.BgraImage {
                return from(raw).renderer.renderToImage(scene, background);
            }
        };
    };
}
