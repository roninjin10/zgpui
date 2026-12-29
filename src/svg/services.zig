//! Application-owned SVG providers and the external asset loader.
const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("../app.zig").App;
const assets = @import("../assets.zig");
const cache = @import("../asset_cache.zig");
const fs = @import("../file_system.zig");
const text = @import("../text_system.zig");
const render = @import("../svg_renderer.zig");
const SharedString = @import("../shared_string.zig").SharedString;

pub const SvgServices = struct {
    renderer: render.SvgRenderer,
    file_system: ?fs.FileSystem,
    workers: *Workers,
    // In a headless App without an executor or asset cache, loading is
    // synchronous. Cache the same successful documents and failures.
    local: *std.StringHashMapUnmanaged(SvgAsset.Output),

    /// Retain source and file system, borrowing text until shutdown. All
    /// providers and the app allocator must support background work.
    pub fn register(cx: *App, source: assets.AssetSource, file_system: ?fs.FileSystem, system: *text.TextSystem) !void {
        const a = cx.allocator;
        const workers = try a.create(Workers);
        workers.* = .{ .allocator = a, .io = cx.io };
        errdefer workers.release();
        const local = try a.create(std.StringHashMapUnmanaged(SvgAsset.Output));
        local.* = .empty;
        errdefer a.destroy(local);
        var renderer = render.SvgRenderer.init(a, source, system);
        errdefer renderer.deinit();
        var files = if (file_system) |provider| provider.clone() else null;
        errdefer if (files) |*provider| provider.deinit();
        try cx.setGlobal(SvgServices{ .renderer = renderer, .file_system = files, .workers = workers, .local = local });
    }

    /// Owned adapter for image_loader.Services.svg_renderer. Its lifetime
    /// gate also covers image-cache jobs already submitted at shutdown.
    pub fn imageRenderer(self: *const SvgServices) !@import("../image_loader.zig").SvgRenderer {
        const Adapter = struct {
            workers: *Workers,
            renderer: render.SvgRenderer,

            pub fn deinit(adapter: *@This()) void {
                adapter.workers.release();
                adapter.renderer.deinit();
            }

            pub fn renderSingleFrame(adapter: *const @This(), bytes: []const u8, scale: f32) !assets.RenderImage {
                if (!adapter.workers.enter()) return error.Cancelled;
                defer adapter.workers.leave();
                return adapter.renderer.renderSingleFrame(bytes, scale);
            }

            pub fn renderPath(adapter: *const @This(), bytes: []const u8, path: []const u8, files: fs.FileSystem, scale: f32) !assets.RenderImage {
                if (!adapter.workers.enter()) return error.Cancelled;
                defer adapter.workers.leave();
                return adapter.renderer.renderPath(bytes, path, files, scale);
            }
        };
        var adapter: Adapter = .{ .workers = self.workers.retain(), .renderer = self.renderer.clone() };
        errdefer adapter.deinit();
        return .initOwned(self.renderer.allocator, adapter);
    }

    /// Call before releasing a borrowed TextSystem or backend. A queued
    /// worker may still be dropped later, but it cannot enter the providers.
    pub fn shutdown(self: *const SvgServices) void {
        self.workers.close();
    }

    pub fn deinit(self: *SvgServices) void {
        self.shutdown();
        self.workers.release();
        const a = self.renderer.allocator;
        var it = self.local.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.local.deinit(a);
        a.destroy(self.local);
        if (self.file_system) |*files| files.deinit();
        self.renderer.deinit();
        self.* = undefined;
    }

    pub fn useExternal(self: *const SvgServices, name: *const SharedString, window: anytype, cx: *App) !?SvgAsset.Output {
        if (self.file_system == null or self.workers.closed.load(.acquire)) return null;
        if (cx.hasGlobal(cache.AssetCache)) return cache.useAsset(SvgAsset, name, window, cx);
        if (self.local.getPtr(name.asStr())) |cached| return cached.clone();
        const a = self.renderer.allocator;
        const key = try a.dupe(u8, name.asStr());
        errdefer a.free(key);
        var value = SvgAsset.read(&self.renderer, self.file_system.?, name.asStr()) catch |err| SvgAsset.Output{ .err = err };
        errdefer value.deinit();
        try self.local.put(a, key, value);
        return value.clone();
    }
};

/// Workers keep this small gate alive after App teardown. The last
/// completed reader signals shutdown, independent of UI task publication.
const Workers = struct {
    allocator: Allocator,
    io: std.Io,
    refs: std.atomic.Value(usize) = .init(1),
    closed: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    idle: std.Io.Condition = .init,
    active: usize = 0,

    fn retain(self: *Workers) *Workers {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    fn release(self: *Workers) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }

    fn enter(self: *Workers) bool {
        if (self.closed.load(.acquire)) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed.load(.acquire)) return false;
        self.active += 1;
        return true;
    }

    fn leave(self: *Workers) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.active -= 1;
        if (self.active == 0) self.idle.broadcast(self.io);
    }

    fn close(self: *Workers) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed.store(true, .release);
        while (self.active > 0) self.idle.waitUncancelable(self.io, &self.mutex);
    }
};

pub const SvgAsset = struct {
    pub const Source = SharedString;
    pub const Output = union(enum) {
        ok: struct { atlas_path: SharedString, document: render.ParsedSvg },
        err: anyerror,

        pub fn clone(self: *const Output) Output {
            return switch (self.*) {
                .ok => |*v| .{ .ok = .{ .atlas_path = v.atlas_path.clone(), .document = v.document.clone() } },
                .err => |err| .{ .err = err },
            };
        }
        pub fn deinit(self: *Output) void {
            if (self.* == .ok) {
                self.ok.document.deinit();
                self.ok.atlas_path.deinit();
            }
            self.* = undefined;
        }
    };

    pub const Future = struct {
        pub const Output = SvgAsset.Output;
        pub const blocking = true;
        workers: *Workers,
        renderer: render.SvgRenderer,
        file_system: fs.FileSystem,
        path: SharedString,

        pub fn deinit(self: *Future) void {
            self.workers.release();
            self.renderer.deinit();
            self.file_system.deinit();
            self.path.deinit();
        }

        pub fn run(self: *Future, cancellation: *const cache.Cancellation) SvgAsset.Output {
            if (cancellation.isCancelled() or !self.workers.enter()) return .{ .err = error.Cancelled };
            defer self.workers.leave();
            var provider = CheckedFiles{ .target = self.file_system, .cancellation = cancellation };
            return SvgAsset.read(&self.renderer, .init(&provider), self.path.asStr()) catch |err| .{ .err = err };
        }

        const CheckedFiles = struct {
            target: fs.FileSystem,
            cancellation: *const cache.Cancellation,
            pub fn read(self: *CheckedFiles, a: Allocator, path: []const u8, limit: fs.ReadLimit) ![]u8 {
                if (self.cancellation.isCancelled()) return error.Cancelled;
                const bytes = try self.target.read(a, path, limit);
                errdefer a.free(bytes);
                if (self.cancellation.isCancelled()) return error.Cancelled;
                return bytes;
            }
        };
    };

    pub fn load(source: *const Source, cx: *App) !Future {
        const services = cx.tryGlobal(SvgServices) orelse return error.MissingSvgServices;
        const files = services.file_system orelse return error.MissingFileSystem;
        return .{
            .workers = services.workers.retain(),
            .renderer = services.renderer.clone(),
            .file_system = files.clone(),
            .path = source.clone(),
        };
    }

    fn read(renderer: *const render.SvgRenderer, files: fs.FileSystem, source: []const u8) !Output {
        var document = try renderer.loadSvg(source, files);
        errdefer document.deinit();
        const a = renderer.allocator;
        const key = try std.mem.concat(a, u8, &.{ "__external_svg__", source });
        errdefer a.free(key);
        return .{ .ok = .{ .atlas_path = try .fromOwnedSlice(a, key), .document = document } };
    }
};
