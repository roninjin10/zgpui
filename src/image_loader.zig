//! Zig rewrite under Apache-2.0 of crates/gpui/src/assets/image_loader.rs
//! in zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Register Services via App.setGlobal. A load takes an independent snapshot
//! of the providers on the UI thread. The executor runs provider calls on
//! blocking workers or polls a streaming HTTP transport cooperatively.
//! HTTP transports enforce the request-wide deadline.
//! Only path-backed SVGs receive a base path and a FileSystem. All providers
//! and their allocators must support concurrent use until the final release.

const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("app.zig").App;
const assets = @import("assets.zig");
const cache = @import("asset_cache.zig");
const Capture = @import("asset_cache/capture.zig").Capture;
const Cancellation = cache.Cancellation;
const scheduler = @import("scheduler.zig");
const http = @import("http_client.zig");
const fs = @import("file_system.zig");
const SharedString = @import("shared_string.zig").SharedString;
const SharedUri = @import("shared_uri.zig").SharedUri;
const RenderImage = assets.RenderImage;
const t = std.testing;

pub const Resource = cache.Resource;
pub const max_remote_image_bytes: u64 = 32 * 1024 * 1024;
pub const max_local_image_bytes: u64 = 128 * 1024 * 1024;
pub const max_error_body_bytes: usize = 1024;
pub const remote_image_timeout: std.Io.Duration = .fromSeconds(60);
pub const ImgResourceLoader = cache.AssetLogger(ImageAssetLoader);
pub const LoggedMemoryImageLoader = cache.AssetLogger(MemoryImageLoader);

/// The application supplies both renderSingleFrame(bytes, scale) and
/// renderPath(bytes, path, file_system, scale). The latter prepares external
/// SVG references and renders the prepared document at the supplied scale.
/// Both return an owned RenderImage or an error.
pub const SvgRenderer = struct {
    capture: Capture,
    single: *const fn (Capture, []const u8, f32) anyerror!RenderImage,
    local: *const fn (Capture, []const u8, []const u8, fs.FileSystem, f32) anyerror!RenderImage,

    pub fn init(provider: anytype) SvgRenderer {
        return bind(@TypeOf(provider.*), .{ .ptr = provider });
    }
    pub fn initOwned(a: Allocator, provider: anytype) !SvgRenderer {
        return bind(@TypeOf(provider), try .initOwned(a, provider));
    }
    fn bind(comptime T: type, capture: Capture) SvgRenderer {
        const Adapter = struct {
            fn single(c: Capture, bytes: []const u8, scale: f32) anyerror!RenderImage {
                return c.get(T).renderSingleFrame(bytes, scale);
            }
            fn local(c: Capture, bytes: []const u8, path: []const u8, files: fs.FileSystem, scale: f32) anyerror!RenderImage {
                return c.get(T).renderPath(bytes, path, files, scale);
            }
        };
        return .{ .capture = capture, .single = Adapter.single, .local = Adapter.local };
    }
    pub fn clone(self: SvgRenderer) SvgRenderer {
        var result = self;
        result.capture = self.capture.clone();
        return result;
    }
    pub fn deinit(self: *SvgRenderer) void {
        self.capture.deinit();
    }
    pub fn renderSingleFrame(self: SvgRenderer, bytes: []const u8, scale: f32) !RenderImage {
        return self.single(self.capture, bytes, scale);
    }
    pub fn renderPath(self: SvgRenderer, bytes: []const u8, path: []const u8, files: fs.FileSystem, scale: f32) !RenderImage {
        return self.local(self.capture, bytes, path, files, scale);
    }
};

/// App-owned providers. Missing transport, filesystem or SVG hooks fail only
/// loads that need them. The default decoder has GPUI's no-raster behavior.
pub const Services = struct {
    http_client: ?http.HttpClient = null,
    file_system: ?fs.FileSystem = null,
    asset_source: assets.AssetSource = .empty,
    decoder: assets.ImageDecoder = .init(&assets.DefaultImageDecoder{}),
    svg_renderer: ?SvgRenderer = null,
    log: *const fn (*const ImageCacheError) void = logError,

    fn logError(err: *const ImageCacheError) void {
        std.log.err("Failed to load asset: {f}", .{err.*});
    }
    pub fn clone(self: *const Services) Services {
        return .{
            .http_client = if (self.http_client) |v| v.clone() else null,
            .file_system = if (self.file_system) |v| v.clone() else null,
            .asset_source = self.asset_source.clone(),
            .decoder = self.decoder.clone(),
            .svg_renderer = if (self.svg_renderer) |v| v.clone() else null,
            .log = self.log,
        };
    }
    pub fn deinit(self: *Services) void {
        if (self.http_client) |*v| v.deinit();
        if (self.file_system) |*v| v.deinit();
        self.asset_source.deinit();
        self.decoder.deinit();
        if (self.svg_renderer) |*v| v.deinit();
    }
    pub fn renderSingleFrame(self: *const Services, bytes: []const u8, scale: f32) !RenderImage {
        const svg = self.svg_renderer orelse return error.SvgRendererUnavailable;
        return svg.renderSingleFrame(bytes, scale);
    }
};

/// Owned diagnostic. Asset stores the missing embedded name. Other preserves
/// the underlying error and, for remote failures, the operation and URI.
pub const ImageCacheError = union(enum) {
    other: struct {
        cause: anyerror,
        operation: enum { load, build_request, send_request, size_limit } = .load,
        uri: ?SharedUri = null,
        limit: u64 = 0,
    },
    io: anyerror,
    bad_status: struct { uri: SharedUri, status: http.StatusCode, body: SharedString },
    asset: SharedString,
    image: anyerror,
    usvg: anyerror,

    pub fn clone(self: *const ImageCacheError) ImageCacheError {
        var result = self.*;
        switch (self.*) {
            .other => |*v| if (v.uri) |*uri| {
                result.other.uri = uri.clone();
            },
            .bad_status => |*v| {
                result.bad_status.uri = v.uri.clone();
                result.bad_status.body = v.body.clone();
            },
            .asset => |*v| result.asset = v.clone(),
            else => {},
        }
        return result;
    }
    pub fn deinit(self: *ImageCacheError) void {
        switch (self.*) {
            .other => |*v| if (v.uri) |*uri| uri.deinit(),
            .bad_status => |*v| {
                v.uri.deinit();
                v.body.deinit();
            },
            .asset => |*v| v.deinit(),
            else => {},
        }
    }
    pub fn format(self: ImageCacheError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .other => |v| switch (v.operation) {
                .load => try w.print("error: {t}", .{v.cause}),
                .build_request => try w.print("error: building image request for {f}: {t}", .{ v.uri.?, v.cause }),
                .send_request => try w.print("error: loading image asset from {f}: {t}", .{ v.uri.?, v.cause }),
                .size_limit => try w.print("error: image at {f} exceeds the limit of {d} bytes", .{ v.uri.?, v.limit }),
            },
            .io => |e| try w.print("IO error: {t}", .{e}),
            .bad_status => |v| try w.print("unexpected http status for {f}: {d} {s}, body: {f}", .{
                v.uri, @backingInt(v.status), v.status.phrase() orelse "<unknown status code>", v.body,
            }),
            .asset => |name| try w.print("asset error: Embedded resource not found: {f}", .{name}),
            .image => |e| try w.print("image error: {t}", .{e}),
            .usvg => |e| try w.print("svg error: {t}", .{e}),
        }
    }
};

pub const ImageResult = union(enum) {
    ok: RenderImage,
    err: ImageCacheError,

    pub fn failure(cause: anyerror) ImageResult {
        return .{ .err = .{ .other = .{ .cause = cause } } };
    }
    pub fn clone(self: *const ImageResult) ImageResult {
        return switch (self.*) {
            .ok => |*v| .{ .ok = v.clone() },
            .err => |*v| .{ .err = v.clone() },
        };
    }
    pub fn deinit(self: *ImageResult) void {
        switch (self.*) {
            inline else => |*v| v.deinit(),
        }
    }
};

pub const RemoteResult = union(enum) {
    ok: []u8,
    err: ImageCacheError,

    fn tooLarge(uri: *const SharedUri, limit: u64) RemoteResult {
        return .{ .err = .{ .other = .{ .cause = error.ImageTooLarge, .operation = .size_limit, .uri = uri.clone(), .limit = limit } } };
    }
    pub fn deinit(self: *RemoteResult, a: Allocator) void {
        switch (self.*) {
            .ok => |v| a.free(v),
            .err => |*v| v.deinit(),
        }
    }
};

fn whitespace(c: u21) bool {
    return switch (c) {
        9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

// Replace each maximal ill-formed subpart, including an incomplete final
// sequence at the read cap, as String::from_utf8_lossy does.
fn firstLine(a: Allocator, raw: []const u8) !SharedString {
    var buffer: [3 * max_error_body_bytes]u8 = undefined;
    var len: usize = 0;
    var keep: usize = 0;
    var i: usize = 0;
    while (i < raw.len and raw[i] != '\n') {
        const c = raw[i];
        const width: usize = if (c < 128) 1 else if (c >= 0xc2 and c <= 0xf4)
            (std.unicode.utf8ByteSequenceLength(c) catch unreachable)
        else
            0;
        var n: usize = 1;
        while (n < width and i + n < raw.len) : (n += 1) {
            const b = raw[i + n];
            if (b < 0x80 or b > 0xbf) break;
            if (n == 1 and ((c == 0xe0 and b < 0xa0) or (c == 0xed and b >= 0xa0) or
                (c == 0xf0 and b < 0x90) or (c == 0xf4 and b >= 0x90))) break;
        }
        const bytes = if (n == width) raw[i..][0..n] else "�";
        @memcpy(buffer[len..][0..bytes.len], bytes);
        len += bytes.len;
        if (!whitespace(std.unicode.utf8Decode(bytes) catch unreachable)) keep = len;
        i += n;
    }
    return SharedString.init(a, buffer[0..keep]);
}

fn cancelled(token: ?*const Cancellation) bool {
    return if (token) |v| v.isCancelled() else false;
}

fn badStatus(a: Allocator, uri: *const SharedUri, status: http.StatusCode, raw: []const u8) RemoteResult {
    const line = firstLine(a, raw) catch |e| return .{ .err = .{ .other = .{ .cause = e } } };
    return .{ .err = .{ .bad_status = .{ .uri = uri.clone(), .status = status, .body = line } } };
}

fn exceedsLimit(value: ?[]const u8, limit: u64) bool {
    const header = value orelse return false;
    const digits = if (std.mem.startsWith(u8, header, "+")) header[1..] else header;
    if (std.mem.findNone(u8, digits, "0123456789") != null) return false;
    return (std.fmt.parseInt(u64, digits, 10) catch return false) > limit;
}

fn remoteRequest(a: Allocator, uri: *const SharedUri) !http.Request {
    return http.Request.get(a, uri.asStr()).followRedirects(.follow_all).timeout(remote_image_timeout).body(.empty());
}

/// Keeps partial data across wakeups. Dropping an unfinished stream cancels
/// the producer, including an oversized response rejected from headers.
const RemoteRead = struct {
    stream: ?http.ResponseStream = null,
    status: ?http.StatusCode = null,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *RemoteRead, a: Allocator) void {
        if (self.stream) |*stream| stream.deinit();
        self.bytes.deinit(a);
    }

    fn poll(self: *RemoteRead, a: Allocator, client: http.HttpClient, uri: *const SharedUri, limit: u64, w: scheduler.Waker, token: *const Cancellation) scheduler.Poll(RemoteResult) {
        if (token.isCancelled()) return .cancelled;
        if (self.stream == null) {
            const req = remoteRequest(a, uri) catch |e|
                return .{ .ready = .{ .err = .{ .other = .{ .cause = e, .operation = .build_request, .uri = uri.clone() } } } };
            self.stream = client.openStream(req) catch |e|
                return .{ .ready = .{ .err = .{ .other = .{ .cause = e, .operation = .send_request, .uri = uri.clone() } } } };
        }
        const stream = self.stream.?;
        if (self.status == null) {
            self.status = switch (stream.pollHeaders(w)) {
                .ready => |status| status,
                .failed => |e| return .{ .ready = .{ .err = .{ .other = .{ .cause = e, .operation = .send_request, .uri = uri.clone() } } } },
                .pending => return .pending,
                .cancelled => return .cancelled,
            };
            if (self.status.?.class() == .success and exceedsLimit(stream.header("content-length"), limit)) return .{ .ready = .tooLarge(uri, limit) };
        }
        const success = self.status.?.class() == .success;
        var buf: [http.Frame.capacity]u8 = undefined;
        // Yield periodically even for a provider that is always readable.
        for (0..32) |_| {
            if (token.isCancelled()) return .cancelled;
            const left = if (success) limit - self.bytes.items.len else max_error_body_bytes - self.bytes.items.len;
            const capacity = @min(buf.len, left +| @as(u64, @intFromBool(success)));
            const n = if (capacity == 0) 0 else switch (stream.pollRead(w, buf[0..capacity])) {
                .ready => |count| count,
                .failed => |e| return .{ .ready = .{ .err = .{ .io = e } } },
                .pending => return .pending,
                .cancelled => return .cancelled,
            };
            if (n > capacity) return .{ .ready = .{ .err = .{ .io = error.InvalidReadLength } } };
            if (n > left) return .{ .ready = .tooLarge(uri, limit) };
            if (n == 0) {
                if (!success) return .{ .ready = badStatus(a, uri, self.status.?, self.bytes.items) };
                const bytes = self.bytes.toOwnedSlice(a) catch |e| return .{ .ready = .{ .err = .{ .other = .{ .cause = e } } } };
                return .{ .ready = .{ .ok = bytes } };
            }
            self.bytes.appendSlice(a, buf[0..n]) catch |e| return .{ .ready = .{ .err = .{ .other = .{ .cause = e } } } };
        }
        w.wakeByRef();
        return .pending;
    }
};

/// Synchronous worker entry point. Never reads more than one byte past an
/// inclusive success limit, or more than 1 KiB for a failure response.
pub fn fetchRemoteImage(a: Allocator, client: http.HttpClient, uri: *const SharedUri, limit: u64, token: ?*const Cancellation) RemoteResult {
    if (cancelled(token)) return .{ .err = .{ .io = error.Canceled } };
    const req = remoteRequest(a, uri) catch |e|
        return .{ .err = .{ .other = .{ .cause = e, .operation = .build_request, .uri = uri.clone() } } };
    var response = client.send(req) catch |e|
        return .{ .err = .{ .other = .{ .cause = e, .operation = .send_request, .uri = uri.clone() } } };
    defer response.deinit();
    if (cancelled(token)) return .{ .err = .{ .io = error.Canceled } };
    if (!response.isSuccess()) {
        var raw: [max_error_body_bytes]u8 = undefined;
        var len: usize = 0;
        while (len < raw.len) {
            if (cancelled(token)) return .{ .err = .{ .io = error.Canceled } };
            const n = response.body.read(raw[len..]) catch |e| return .{ .err = .{ .io = e } };
            if (n == 0) break;
            len += n;
        }
        return badStatus(a, uri, response.status, raw[0..len]);
    }
    if (exceedsLimit(response.headers.get("content-length"), limit)) return .tooLarge(uri, limit);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    var buf: [http.Frame.capacity]u8 = undefined;
    while (true) {
        if (cancelled(token)) return .{ .err = .{ .io = error.Canceled } };
        const left = limit - body.items.len;
        const n = response.body.read(buf[0..@min(buf.len, left +| 1)]) catch |e| return .{ .err = .{ .io = e } };
        if (n > left) return .tooLarge(uri, limit);
        if (n == 0) break;
        body.appendSlice(a, buf[0..n]) catch |e| return .{ .err = .{ .other = .{ .cause = e } } };
    }
    return .{ .ok = body.toOwnedSlice(a) catch |e| return .{ .err = .{ .other = .{ .cause = e } } } };
}

fn decodeResource(services: *const Services, resource: *const Resource, bytes: []const u8, token: *const Cancellation) ImageResult {
    if (token.isCancelled()) return .failure(error.Canceled);
    if (services.decoder.decode(bytes, null, .{}) catch |e| return .failure(e)) |image| return .{ .ok = image };
    if (token.isCancelled()) return .failure(error.Canceled);
    const svg = services.svg_renderer orelse return .failure(error.SvgRendererUnavailable);
    const rendered = if (resource.* == .path)
        svg.renderPath(bytes, resource.bytes(), services.file_system.?, 1.0)
    else
        svg.renderSingleFrame(bytes, 1.0);
    return .{ .ok = rendered catch |e| return .{ .err = .{ .usvg = e } } };
}

fn loadResource(a: Allocator, services: *const Services, resource: *const Resource, token: *const Cancellation) ImageResult {
    switch (resource.*) {
        .path => |path| {
            const files = services.file_system orelse return .{ .err = .{ .io = error.FileSystemUnavailable } };
            const data = files.read(a, path.asRef(), .{ .bytes = max_local_image_bytes }) catch |e| return .{ .err = .{ .io = e } };
            defer a.free(data);
            if (data.len > max_local_image_bytes) return .{ .err = .{ .io = error.FileTooLarge } };
            return decodeResource(services, resource, data, token);
        },
        .uri => |*uri| {
            const client = services.http_client orelse return .failure(error.HttpClientUnavailable);
            const remote = fetchRemoteImage(a, client, uri, max_remote_image_bytes, token);
            if (remote == .err) return .{ .err = remote.err };
            defer a.free(remote.ok);
            return decodeResource(services, resource, remote.ok, token);
        },
        .embedded => |*name| {
            var data = (services.asset_source.load(name.asStr()) catch null) orelse return .{ .err = .{ .asset = name.clone() } };
            defer data.deinit();
            return decodeResource(services, resource, data.asRef(), token);
        },
    }
}

fn Loader(comptime S: type) type {
    return struct {
        pub const Source = S;
        pub const Output = ImageResult;
        pub const Future = struct {
            pub const Output = ImageResult;
            pub const blocking = true;
            pub const pollable = S == Resource;
            allocator: Allocator,
            services: Services,
            source: S,
            remote: if (pollable) RemoteRead else void = if (pollable) .{} else {},

            pub fn wantsPolling(self: *const @This()) bool {
                return self.source == .uri and self.services.http_client != null and self.services.http_client.?.supportsStreaming();
            }
            pub fn pollWithCancellation(self: *@This(), w: scheduler.Waker, token: *const Cancellation) scheduler.Poll(ImageResult) {
                const remote = switch (self.remote.poll(self.allocator, self.services.http_client.?, &self.source.uri, max_remote_image_bytes, w, token)) {
                    .ready => |result| result,
                    .failed => |e| return .{ .failed = e },
                    .cancelled => return .cancelled,
                    .pending => return .pending,
                };
                if (remote == .err) return .{ .ready = .{ .err = remote.err } };
                defer self.allocator.free(remote.ok);
                return .{ .ready = decodeResource(&self.services, &self.source, remote.ok, token) };
            }

            pub fn run(self: *@This(), token: *const Cancellation) ImageResult {
                if (token.isCancelled()) return .failure(error.Canceled);
                if (S == Resource) return loadResource(self.allocator, &self.services, &self.source, token);
                const image = self.source.toImageDataWith(&self.services, &self.services.decoder) catch |e| return .failure(e);
                return .{ .ok = image };
            }
            pub fn logFailure(self: *@This(), result: *const ImageResult) void {
                if (result.* == .err) self.services.log(&result.err);
            }
            pub fn deinit(self: *@This()) void {
                if (pollable) self.remote.deinit(self.allocator);
                self.source.deinit();
                self.services.deinit();
            }
        };
        pub fn load(source: *const S, cx: *App) !Future {
            const services = cx.tryGlobal(Services) orelse return error.ImageServicesNotInstalled;
            return .{ .allocator = cx.allocator, .services = services.clone(), .source = source.clone() };
        }
    };
}

/// Sniffs bytes, then falls back to SVG only when no raster format matched.
pub const ImageAssetLoader = Loader(Resource);
/// Honors the encoded image's declared type, including explicit SVG.
pub const MemoryImageLoader = Loader(assets.Image);

const Harness = @import("asset_cache/testing.zig").Harness;
const test_uri = SharedUri.newStatic("https://assets.invalid/image.png");

const ResponseProbe = struct {
    bytes: []const u8,
    status: u16 = 200,
    length: ?[]const u8 = null,
    chunk: usize = 17,
    read_cap: usize = std.math.maxInt(usize),
    pos: usize = 0,
    attempts: usize = 0,
    cancel_on_send: ?*Cancellation = null,
    fail: ?anyerror = null,

    pub fn send(self: *@This(), req: *http.Request) !http.Response {
        self.attempts += 1;
        if (self.cancel_on_send) |token| token.cancelled.store(true, .release);
        try t.expectEqual(http.Method.GET, req.method);
        try t.expectEqualStrings(test_uri.asStr(), req.uri);
        try t.expect(req.redirect_policy.? == .follow_all);
        try t.expectEqual(remote_image_timeout, req.request_timeout.?.duration);
        try t.expect(req.body.isEmpty());
        var builder = http.Response.builder(req.allocator).status(self.status);
        if (self.length) |length| builder = builder.header("cOnTeNt-LeNgTh", length);
        return builder.body(.fromReader(self));
    }
    pub fn read(self: *@This(), bytes: []u8) !usize {
        if (self.fail) |e| return e;
        if (self.pos >= self.read_cap) @panic("read past cap");
        const n = @min(bytes.len, self.chunk, self.bytes.len - self.pos);
        @memcpy(bytes[0..n], self.bytes[self.pos..][0..n]);
        self.pos += n;
        if (self.pos > self.read_cap) @panic("oversized read");
        return n;
    }
    fn fetch(self: *@This(), limit: u64) RemoteResult {
        return fetchRemoteImage(t.allocator, .init(self), &test_uri, limit, null);
    }
};

test "image loader cancellation avoids transport and discards response headers on return" {
    var token = Cancellation{ .allocator = t.allocator };
    var probe = ResponseProbe{ .bytes = "hello", .length = "5", .read_cap = 0 };
    token.cancelled.store(true, .release);
    var early = fetchRemoteImage(t.allocator, .init(&probe), &test_uri, 4, &token);
    defer early.deinit(t.allocator);
    try t.expectEqual(0, probe.attempts);
    try t.expectEqual(error.Canceled, early.err.io);
    token.cancelled.store(false, .release);
    probe.cancel_on_send = &token;
    var late = fetchRemoteImage(t.allocator, .init(&probe), &test_uri, 4, &token);
    defer late.deinit(t.allocator);
    try t.expectEqual(1, probe.attempts);
    try t.expect(late.err == .io);
    try t.expectEqual(error.Canceled, late.err.io);
}

test "image loader remote response cap, header, deadline and randomized short reads" {
    var random = std.Random.DefaultPrng.init(13576);
    const rng = random.random();
    var bytes: [1030]u8 = undefined;
    rng.bytes(&bytes);
    for (0..150) |i| {
        const cap = rng.uintLessThan(usize, bytes.len);
        const length = switch (i % 3) {
            0 => cap,
            1 => cap + 1,
            else => rng.uintLessThan(usize, bytes.len),
        };
        var probe = ResponseProbe{
            .bytes = bytes[0..length],
            .chunk = rng.intRangeAtMost(usize, 1, 200),
            .read_cap = cap + 1,
            .length = switch (i % 4) {
                0 => null,
                1 => "0",
                2 => "99_999",
                else => "18446744073709551616",
            },
        };
        var result = probe.fetch(cap);
        defer result.deinit(t.allocator);
        try t.expectEqual(@min(cap + 1, length), probe.pos);
        if (length > cap) {
            try t.expectEqual(error.ImageTooLarge, result.err.other.cause);
            try t.expectEqual(cap, result.err.other.limit);
        } else try t.expectEqualSlices(u8, probe.bytes, result.ok);
    }
    for ([_][]const u8{ "1025", "+1025" }) |header| {
        var probe = ResponseProbe{ .bytes = "", .length = header, .read_cap = 0 };
        var result = probe.fetch(1024);
        defer result.deinit(t.allocator);
        try t.expectFmt("error: image at https://assets.invalid/image.png exceeds the limit of 1024 bytes", "{f}", .{result.err});
    }
}

test "image loader bad statuses own bounded lossy first line, read and request errors" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "not found \r\nmore", "not found" }, .{ "\n", "" }, .{ "", "" },
        .{ " bad\xff\xe2\x82!\u{2003}", " bad��!" },
        .{ "\xed\xa0\x80", "���" },
        .{ @as([1022]u8, @splat('z')) ++ "\xe2\x82\xab", @as([1022]u8, @splat('z')) ++ "�" },
    };
    for (cases) |case| {
        var probe = ResponseProbe{ .bytes = case[0], .status = 404, .length = "99999999", .read_cap = 1024 };
        var result = probe.fetch(0);
        var copy = result.err.clone();
        defer copy.deinit();
        result.deinit(t.allocator);
        try t.expectEqual(http.StatusCode.not_found, copy.bad_status.status);
        try t.expect(copy.bad_status.uri.eql(test_uri));
        try t.expectEqualStrings(case[1], copy.bad_status.body.asStr());
    }
    var probe = ResponseProbe{ .bytes = "", .fail = error.TimedOut };
    var result = probe.fetch(1);
    try t.expectEqual(error.TimedOut, result.err.io);
    result.deinit(t.allocator);
    var invalid = fetchRemoteImage(t.allocator, .init(&probe), &.newStatic("http://["), 1, null);
    defer invalid.deinit(t.allocator);
    try t.expect(invalid.err.other.operation == .build_request);
    try t.expectEqual(1, probe.attempts);
}

const Providers = struct {
    calls: usize = 0,
    local: usize = 0,
    single: usize = 0,
    decoded: usize = 0,
    declared: usize = 0,

    pub fn read(self: *@This(), a: Allocator, path: []const u8, limit: fs.ReadLimit) ![]u8 {
        self.calls += 1;
        try t.expectEqual(max_local_image_bytes, limit.bytes);
        if (std.mem.eql(u8, path, "/synthetic/file.svg")) return a.dupe(u8, "<svg/>");
        return error.AccessDenied;
    }
    pub fn load(_: *const @This(), name: []const u8) !?assets.AssetBytes {
        if (std.mem.eql(u8, name, "raster")) return .fromBorrowed("raster");
        if (std.mem.eql(u8, name, "rejected")) return .fromBorrowed("rejected");
        if (std.mem.eql(u8, name, "denied")) return error.AccessDenied;
        return null;
    }
    pub fn list(_: *const @This(), _: []const u8) !assets.AssetList {
        return .fromBorrowed(&.{});
    }
    pub fn decode(self: *const @This(), data: []const u8, format: ?*const assets.ImageFormat, limits: assets.ImageDecodeLimits) !?RenderImage {
        @constCast(self).decoded += 1;
        try t.expectEqual(512 * 1024 * 1024, limits.max_image_bytes);
        try t.expectEqual(128 * 1024 * 1024, limits.max_frame_bytes);
        if (format) |declared| {
            try t.expect(declared.eql(assets.ImageFormat.PNG));
            @constCast(self).declared += 1;
        }
        if (std.mem.eql(u8, data, "rejected")) return error.Rejected;
        if (!std.mem.eql(u8, data, "raster")) return null;
        return try RenderImage.forTest(t.allocator, 1, if (format == null) 2 else 3, 1);
    }
    pub fn renderPath(self: *const @This(), data: []const u8, path: []const u8, files: fs.FileSystem, scale: f32) !RenderImage {
        try t.expectEqualStrings("/synthetic/file.svg", path);
        try t.expectEqualStrings("<svg/>", data);
        try t.expectEqual(@intFromPtr(self), @intFromPtr(files.context));
        try t.expectEqual(1.0, scale);
        @constCast(self).local += 1;
        return RenderImage.forTest(t.allocator, 1, 4, 1);
    }
    pub fn renderSingleFrame(self: *const @This(), data: []const u8, scale: f32) !RenderImage {
        try t.expectEqual(1.0, scale);
        try t.expect(std.mem.startsWith(u8, data, "<svg"));
        @constCast(self).single += 1;
        return RenderImage.forTest(t.allocator, 1, 5, 1);
    }
};

test "image loader asynchronous provider snapshots, isolated SVG fallback and declared types" {
    var providers: Providers = .{};
    var remote: ResponseProbe = .{ .bytes = "<svg><image href='local.png'/></svg>" };
    var h = try Harness.init();
    defer h.deinit();
    try h.cx.setGlobal(Services{
        .http_client = .init(&remote),
        .file_system = .init(&providers),
        .decoder = .init(&providers),
        .asset_source = .init(&providers),
        .svg_renderer = .init(&providers),
    });
    var path = try Resource.fromPath(t.allocator, "/synthetic/file.svg");
    defer path.deinit();
    var bad = try Resource.fromPath(t.allocator, "/synthetic/error");
    defer bad.deinit();
    const keys = [_]Resource{ .{ .uri = test_uri }, path, .{ .embedded = .newStatic("raster") }, .{ .embedded = .newStatic("rejected") }, .{ .embedded = .newStatic("denied") }, bad };
    for (&keys) |*key| try t.expect(try cache.fetchAsset(ImageAssetLoader, key, h.cx) == null);
    var png = try assets.Image.fromBytes(t.allocator, assets.ImageFormat.PNG, "raster");
    defer png.deinit();
    var svg = try assets.Image.fromBytes(t.allocator, assets.ImageFormat.SVG, "<svg/>");
    defer svg.deinit();
    for ([_]*assets.Image{ &png, &svg }) |key| try t.expect(try cache.fetchAsset(MemoryImageLoader, key, h.cx) == null);
    try t.expectEqual(0, providers.calls);
    try t.expectEqual(0, remote.attempts);
    try h.cx.setGlobal(Services{});
    try h.queue.run();
    for (&keys, 0..) |*key, i| {
        var result = (try cache.fetchAsset(ImageAssetLoader, key, h.cx)).?;
        defer result.deinit();
        switch (i) {
            0...2 => try t.expectEqual(([_]i32{ 5, 4, 2 })[i], result.ok.size(0).width.value),
            3 => try t.expectEqual(error.Rejected, result.err.other.cause),
            4 => try t.expect(result.err.asset.eqlStr("denied")),
            5 => try t.expectEqual(error.AccessDenied, result.err.io),
            else => unreachable,
        }
    }
    for ([_]*assets.Image{ &png, &svg }, [_]i32{ 3, 5 }) |key, width| {
        var result = (try cache.fetchAsset(MemoryImageLoader, key, h.cx)).?;
        defer result.deinit();
        try t.expectEqual(width, result.ok.size(0).width.value);
    }
    try t.expectEqual(1, remote.attempts);
    try t.expectEqual(2, providers.calls);
    try t.expectEqual(2, providers.single);
    try t.expectEqual(1, providers.local);
    try t.expectEqual(1, providers.declared);
    try t.expectEqual(5, providers.decoded);
}

test "image loader running read survives App shutdown but cancellation suppresses decode and releases provider" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Gate = struct {
        entered: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        releases: std.atomic.Value(usize) = .init(0),
        pub fn decode(_: *const @This(), _: []const u8, _: ?*const assets.ImageFormat, _: assets.ImageDecodeLimits) !?RenderImage {
            @panic("cancelled file read must not reach decoder");
        }
    };
    const Delayed = struct {
        gate: *Gate,
        pub fn read(self: *@This(), a: Allocator, path: []const u8, _: fs.ReadLimit) ![]u8 {
            self.gate.entered.set(t.io);
            self.gate.proceed.waitUncancelable(t.io);
            std.debug.assert(std.mem.eql(u8, path, "/synthetic/a-long-file-name-held-by-the-worker"));
            return a.dupe(u8, "synthetic");
        }
        pub fn deinit(self: *@This()) void {
            _ = self.gate.releases.fetchAdd(1, .release);
        }
    };
    var gate: Gate = .{};
    var h = try Harness.init();
    const queue = h.queue.clone();
    defer queue.deinit();
    defer {
        gate.proceed.set(t.io);
        h.deinit();
        queue.joinBlocking();
    }
    queue.allowBlockingThreads();
    var services = Services{ .decoder = .init(&gate), .file_system = try .initOwned(t.allocator, Delayed{ .gate = &gate }) };
    h.cx.setGlobal(services) catch |err| {
        services.deinit();
        return err;
    };
    {
        var key = try Resource.fromPath(t.allocator, "/synthetic/a-long-file-name-held-by-the-worker");
        defer key.deinit();
        _ = try cache.fetchAsset(ImgResourceLoader, &key, h.cx);
        try gate.entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        try cache.removeAsset(ImgResourceLoader, &key, h.cx);
    }
    h.deinit();
    try t.expectEqual(0, gate.releases.load(.acquire));
    gate.proceed.set(t.io);
    queue.joinBlocking();
    try t.expectEqual(1, gate.releases.load(.acquire));
}

const StreamingProbe = struct {
    response: ResponseProbe,
    drops: usize = 0,
    waiting: bool = true,
    stall: bool = false,
    fail_headers: bool = false,

    pub fn openStream(self: *@This(), req: http.Request) !http.ResponseStream {
        var owned = req;
        defer owned.deinit();
        try t.expectEqual(http.Method.GET, req.method);
        try t.expectEqualStrings(test_uri.asStr(), req.uri);
        try t.expect(req.redirect_policy.? == .follow_all);
        try t.expectEqual(remote_image_timeout, req.request_timeout.?.duration);
        self.response.attempts += 1;
        return .init(self);
    }

    pub fn pollHeaders(self: *@This(), waker: scheduler.Waker) scheduler.Poll(http.StatusCode) {
        if (self.fail_headers) return .{ .failed = error.Timeout };
        if (self.waiting) {
            self.waiting = false;
            waker.wakeByRef();
            return .pending;
        }
        return .{ .ready = @fromBackingInt(@as(u10, @intCast(self.response.status))) };
    }

    pub fn header(self: *const @This(), name: []const u8) ?[]const u8 {
        return if (std.ascii.eqlIgnoreCase(name, "content-length")) self.response.length else null;
    }

    pub fn pollRead(self: *@This(), waker: scheduler.Waker, out: []u8) scheduler.Poll(usize) {
        if (self.stall) return .pending;
        if (self.waiting) {
            self.waiting = false;
            waker.wakeByRef();
            return .pending;
        }
        self.waiting = true;
        return .{ .ready = self.response.read(out) catch |e| return .{ .failed = e } };
    }

    pub fn deinit(self: *@This()) void {
        self.drops += 1;
    }

    fn fetch(self: *@This(), limit: u64) !RemoteResult {
        var state = RemoteRead{};
        defer state.deinit(t.allocator);
        const cancel = Cancellation{ .allocator = t.allocator };
        for (0..3000) |_| {
            switch (state.poll(t.allocator, .init(self), &test_uri, limit, .noop, &cancel)) {
                .pending => continue,
                .ready => |result| return result,
                else => return error.UnexpectedPoll,
            }
        }
        return error.NeverReady;
    }
};

test "streaming images preserve short reads, limits, status diagnostics and failure phase" {
    const body = "bad request  \n" ++ @as([1100]u8, @splat('z'));
    const cases = [_]ResponseProbe{
        .{ .bytes = "raster", .chunk = 1 },
        .{ .bytes = "raster!", .length = "0", .chunk = 2 },
        .{ .bytes = "raster", .length = "+7", .read_cap = 0 },
        .{ .bytes = body, .status = 403, .length = "8000", .read_cap = 1024 },
        .{ .bytes = "", .fail = error.Timeout },
        .{ .bytes = "" },
    };
    for (cases, 0..) |item, i| {
        var probe = StreamingProbe{ .response = item, .fail_headers = i == 5 };
        var result = try probe.fetch(6);
        defer result.deinit(t.allocator);
        try t.expectEqual(1, probe.response.attempts);
        try t.expectEqual(1, probe.drops);
        switch (i) {
            0 => try t.expectEqualStrings("raster", result.ok),
            1, 2 => {
                try t.expectEqual(error.ImageTooLarge, result.err.other.cause);
                try t.expectEqual(@as(usize, if (i == 1) 7 else 0), probe.response.pos);
            },
            3 => {
                try t.expectEqual(1024, probe.response.pos);
                try t.expectEqualStrings("bad request", result.err.bad_status.body.asStr());
                try t.expectEqual(http.StatusCode.forbidden, result.err.bad_status.status);
            },
            4 => try t.expectEqual(error.Timeout, result.err.io),
            5 => {
                try t.expectEqual(error.Timeout, result.err.other.cause);
                try t.expect(result.err.other.operation == .send_request);
            },
            else => unreachable,
        }
    }
}

test "cached URI images poll across wakeups and release an evicted pending response" {
    for ([_]bool{ false, true }) |stall| {
        var providers: Providers = .{};
        var probe = StreamingProbe{ .response = .{ .bytes = "raster", .chunk = 1 }, .stall = stall };
        var h = try Harness.init();
        defer h.deinit();
        try h.cx.setGlobal(Services{ .http_client = .init(&probe), .decoder = .init(&providers) });
        const key = Resource{ .uri = test_uri };
        try t.expect(try cache.fetchAsset(ImgResourceLoader, &key, h.cx) == null);
        try h.cx.setGlobal(Services{});
        try h.queue.run();
        try t.expectEqual(1, probe.response.attempts);
        if (stall) {
            try t.expectEqual(0, probe.drops);
            try cache.removeAsset(ImgResourceLoader, &key, h.cx);
            try h.queue.run();
            try t.expectEqual(0, providers.decoded);
        } else {
            var result = (try cache.fetchAsset(ImgResourceLoader, &key, h.cx)).?;
            defer result.deinit();
            try t.expect(result == .ok);
            try t.expectEqual(1, providers.decoded);
        }
        try t.expectEqual(1, probe.drops);
    }
}
