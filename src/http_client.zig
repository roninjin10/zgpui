//! Zig rewrite under Apache-2.0 of crates/http_client/src/http_client.rs and
//! crates/http_client/src/async_body.rs in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Supply an application transport with HttpClient.init or initOwned.
//! Build requests with Request.get(allocator, uri).followRedirects(...)
//! .timeout(...).body(...), then send or sendAsync. Synchronous transports
//! receive a borrowed request and return an owned Response. A nonblocking
//! transport consumes the request in openStream and returns a ResponseStream.
//! Keep the client alive until the stream is released. As in the source
//! crate, this module does not select a network backend for the application.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const scheduler = @import("scheduler.zig");
const Arc = @import("arc_cow.zig").Arc;
const testing = std.testing;
const body_mod = @import("http_client/async_body.zig");
const url_mod = @import("http_client/url.zig");

pub const http = std.http;
pub const Method = http.Method;
pub const StatusCode = http.Status;
pub const Header = http.Header;
pub const Uri = std.Uri;
pub const Url = url_mod.Url;
pub const Host = url_mod.Host;
pub const Environment = url_mod.Environment;
pub const readProxyFromEnv = url_mod.readProxyFromEnv;
pub const readNoProxyFromEnv = url_mod.readNoProxyFromEnv;
pub const AsyncBody = body_mod.AsyncBody;
pub const Inner = body_mod.Inner;
pub const Frame = body_mod.Frame;
pub const Json = body_mod.Json;
pub const json = body_mod.json;

const message = @import("http_client/message.zig");
pub const CustomHeaders = message.CustomHeaders;
pub const Headers = message.Headers;
pub const RedirectPolicy = message.RedirectPolicy;
pub const RequestTimeout = message.RequestTimeout;
pub const Request = message.Request;
pub const Response = message.Response;
pub const Builder = message.Builder;
pub const ResponseBuilder = message.ResponseBuilder;

test {
    _ = body_mod;
    _ = url_mod;
    _ = message;
}

/// Stable, type-erased storage for providers and handler captures. Values
/// move only on success. Empty captures and borrowed pointers need no drop.
const Context = struct {
    allocator: Allocator,
    ptr: *anyopaque,
    destroy_fn: *const fn (Allocator, *anyopaque) void,

    fn init(allocator: Allocator, value: anytype) !Context {
        const T = @TypeOf(value);
        const ptr = try allocator.create(T);
        ptr.* = value;
        return .{
            .allocator = allocator,
            .ptr = @ptrCast(ptr),
            .destroy_fn = struct {
                fn destroy(gpa: Allocator, raw: *anyopaque) void {
                    const p: *T = @ptrCast(@alignCast(raw));
                    if (comptime std.meta.hasFn(T, "deinit")) p.deinit();
                    gpa.destroy(p);
                }
            }.destroy,
        };
    }

    pub fn deinit(self: *Context) void {
        self.destroy_fn(self.allocator, self.ptr);
    }
};

/// Move-only response from a nonblocking transport. Wait for headers
/// before reading them or polling the body. Dropping the stream cancels
/// outstanding reads. The stream owns its provider independently of the
/// request. The platform itself must outlive pending operations.
pub const ResponseStream = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    const VTable = struct {
        headers: *const fn (*anyopaque, scheduler.Waker) scheduler.Poll(StatusCode),
        header: *const fn (*anyopaque, []const u8) ?[]const u8,
        read: *const fn (*anyopaque, scheduler.Waker, []u8) scheduler.Poll(usize),
        drop: *const fn (*anyopaque) void,
    };

    /// Adopt a stable pointer whose deinit releases its storage.
    pub fn init(stream: anytype) ResponseStream {
        const Provider = @TypeOf(stream);
        const Adapter = struct {
            fn get(raw: *anyopaque) Provider {
                return @ptrCast(@alignCast(raw));
            }
            fn headers(raw: *anyopaque, w: scheduler.Waker) scheduler.Poll(StatusCode) {
                return get(raw).pollHeaders(w);
            }
            fn header(raw: *anyopaque, name: []const u8) ?[]const u8 {
                return get(raw).header(name);
            }
            fn read(raw: *anyopaque, w: scheduler.Waker, out: []u8) scheduler.Poll(usize) {
                return get(raw).pollRead(w, out);
            }
            fn drop(raw: *anyopaque) void {
                get(raw).deinit();
            }
        };
        return .{ .ptr = stream, .vtable = &.{
            .headers = Adapter.headers,
            .header = Adapter.header,
            .read = Adapter.read,
            .drop = Adapter.drop,
        } };
    }
    pub fn pollHeaders(self: ResponseStream, w: scheduler.Waker) scheduler.Poll(StatusCode) {
        return self.vtable.headers(self.ptr, w);
    }
    /// Header bytes remain borrowed until deinit.
    pub fn header(self: ResponseStream, name: []const u8) ?[]const u8 {
        return self.vtable.header(self.ptr, name);
    }
    pub fn pollRead(self: ResponseStream, w: scheduler.Waker, out: []u8) scheduler.Poll(usize) {
        return self.vtable.read(self.ptr, w, out);
    }
    pub fn deinit(self: *ResponseStream) void {
        self.vtable.drop(self.ptr);
        self.* = undefined;
    }
};

/// Application-supplied, thread-safe transport. send and sendAsync move
/// requests, including on error. Implementations borrow *Request during
/// dispatch and own their returned response. Take any fields needed later
/// (for example request.body.take()) before returning.
///
/// As in GPUI, the transport interprets redirect_policy and request_timeout.
/// A fake observes the original request, including these extensions.
pub const HttpClient = struct {
    context: *anyopaque,
    vtable: *const VTable,
    owner: ?Arc(Context) = null,

    const VTable = struct {
        send: *const fn (*anyopaque, *Request) anyerror!Response,
        streaming: *const fn (*anyopaque) bool,
        open: *const fn (*anyopaque, Request) anyerror!ResponseStream,
        userAgent: *const fn (*anyopaque) ?[]const u8,
        proxy: *const fn (*anyopaque) ?*const Url,
        asFake: *const fn (*anyopaque) *FakeHttpClient,
    };

    /// Borrow a provider with send(*Request) !Response, openStream(Request)
    /// !ResponseStream, or both. openStream takes ownership even on error.
    /// Optional userAgent(), proxy() and asFake() supply client metadata.
    /// Keep it alive for every cloned handle and outstanding operation.
    pub fn init(provider: anytype) HttpClient {
        const P = @TypeOf(provider);
        const T = @TypeOf(provider.*);
        const Adapter = struct {
            fn ptr(ctx: *anyopaque) P {
                return @ptrCast(@alignCast(ctx));
            }
            fn send(ctx: *anyopaque, req: *Request) anyerror!Response {
                if (comptime std.meta.hasFn(T, "send")) return ptr(ctx).send(req);
                if (comptime !std.meta.hasFn(T, "openStream")) @compileError("expected send or openStream");
                return error.AsyncTransportRequired;
            }
            fn streaming(ctx: *anyopaque) bool {
                if (comptime std.meta.hasFn(T, "supportsStreaming")) return ptr(ctx).supportsStreaming();
                return std.meta.hasFn(T, "openStream");
            }
            fn open(ctx: *anyopaque, request: Request) anyerror!ResponseStream {
                if (comptime std.meta.hasFn(T, "openStream")) return ptr(ctx).openStream(request);
                var owned = request;
                owned.deinit();
                return error.StreamingUnavailable;
            }
            fn userAgent(ctx: *anyopaque) ?[]const u8 {
                if (comptime std.meta.hasFn(T, "userAgent")) return ptr(ctx).userAgent();
                return null;
            }
            fn proxy(ctx: *anyopaque) ?*const Url {
                if (comptime std.meta.hasFn(T, "proxy")) return ptr(ctx).proxy();
                return null;
            }
            fn asFake(ctx: *anyopaque) *FakeHttpClient {
                if (comptime std.meta.hasFn(T, "asFake")) return ptr(ctx).asFake();
                @panic("called asFake on " ++ @typeName(T));
            }
        };
        return .{
            .context = provider,
            .vtable = &.{ .send = Adapter.send, .streaming = Adapter.streaming, .open = Adapter.open, .userAgent = Adapter.userAgent, .proxy = Adapter.proxy, .asFake = Adapter.asFake },
        };
    }

    /// Moves a provider on success. The final release invokes its deinit().
    pub fn initOwned(allocator: Allocator, value: anytype) !HttpClient {
        const T = @TypeOf(value);
        const ctx = try Context.init(allocator, value);
        const ptr: *T = @ptrCast(@alignCast(ctx.ptr));
        errdefer allocator.destroy(ptr);
        var client = init(ptr);
        client.owner = try Arc(Context).init(allocator, ctx);
        return client;
    }

    pub fn clone(self: HttpClient) HttpClient {
        var result = self;
        if (self.owner) |owner| result.owner = owner.clone();
        return result;
    }

    pub fn deinit(self: *HttpClient) void {
        if (self.owner) |*owner| owner.deinit();
        self.* = undefined;
    }

    pub fn userAgent(self: HttpClient) ?[]const u8 {
        return self.vtable.userAgent(self.context);
    }

    pub fn proxy(self: HttpClient) ?*const Url {
        return self.vtable.proxy(self.context);
    }

    pub fn asFake(self: HttpClient) *FakeHttpClient {
        return self.vtable.asFake(self.context);
    }

    pub fn supportsStreaming(self: HttpClient) bool {
        return self.vtable.streaming(self.context);
    }

    /// Consumes the request even when the backend cannot stream.
    pub fn openStream(self: HttpClient, request: Request) anyerror!ResponseStream {
        return self.vtable.open(self.context, request);
    }

    /// Forward a borrowed request without taking its ownership.
    pub fn dispatch(self: HttpClient, request: *Request) anyerror!Response {
        return self.vtable.send(self.context, request);
    }

    pub fn send(self: HttpClient, request: Request) anyerror!Response {
        var owned = request;
        defer owned.deinit();
        return self.dispatch(&owned);
    }

    fn sendRetained(client: HttpClient, request: Request) anyerror!Response {
        var retained = client;
        defer retained.deinit();
        return retained.send(request);
    }

    /// Schedule with the supplied Io executor. Await or cancel the future
    /// with that same runtime and deinit any successful response.
    pub fn sendAsync(self: HttpClient, io: Io, request: Request) Io.Future(anyerror!Response) {
        return io.async(sendRetained, .{ self.clone(), request });
    }

    pub fn get(self: HttpClient, allocator: Allocator, uri: []const u8, body: AsyncBody, follow_redirects: bool) anyerror!Response {
        const request = try Request.get(allocator, uri).followRedirects(if (follow_redirects) .follow_all else .no_follow).body(body);
        return self.send(request);
    }

    pub fn postJson(self: HttpClient, allocator: Allocator, uri: []const u8, body: AsyncBody) anyerror!Response {
        const request = try Request.post(allocator, uri).header("Content-Type", "application/json").body(body);
        return self.send(request);
    }
};

/// Reports a configured proxy while forwarding requests unchanged. As in
/// upstream, it is the underlying transport that establishes connections.
pub const HttpClientWithProxy = struct {
    client: HttpClient,
    proxy_url: ?Url,

    /// Invalid explicit URLs fall back to the first parseable environment URL.
    /// Pass null for env to disable discovery.
    pub fn init(allocator: Allocator, client: HttpClient, proxy_url: ?[]const u8, env: ?*const Environment) !HttpClientWithProxy {
        var parsed: ?Url = if (proxy_url) |raw| Url.parse(allocator, raw) catch |err| switch (err) {
            error.InvalidUrl => null,
            error.OutOfMemory => return error.OutOfMemory,
        } else null;
        if (parsed == null) {
            if (env) |map| parsed = try readProxyFromEnv(allocator, map);
        }
        return .{ .client = client.clone(), .proxy_url = parsed };
    }

    /// Clone the supplied handles, bypassing environment lookup even for null.
    pub fn initUrl(client: HttpClient, proxy_url: ?Url) HttpClientWithProxy {
        return .{ .client = client.clone(), .proxy_url = if (proxy_url) |url| url.clone() else null };
    }

    pub fn deinit(self: *HttpClientWithProxy) void {
        self.client.deinit();
        if (self.proxy_url) |*url| url.deinit();
        self.* = undefined;
    }

    pub fn httpClient(self: *HttpClientWithProxy) HttpClient {
        return .init(self);
    }

    pub fn proxy(self: *const HttpClientWithProxy) ?*const Url {
        return if (self.proxy_url) |*url| url else null;
    }

    pub fn userAgent(self: *const HttpClientWithProxy) ?[]const u8 {
        return self.client.userAgent();
    }

    pub fn supportsStreaming(self: *const HttpClientWithProxy) bool {
        return self.client.supportsStreaming();
    }

    pub fn openStream(self: *HttpClientWithProxy, request: Request) anyerror!ResponseStream {
        return self.client.openStream(request);
    }

    pub fn send(self: *HttpClientWithProxy, request: *Request) anyerror!Response {
        return self.client.dispatch(request);
    }

    pub fn asFake(self: *HttpClientWithProxy) *FakeHttpClient {
        return self.client.asFake();
    }
};

/// A mutable base URL protected by an Io mutex. Snapshot results are owned
/// by the caller. Request URIs are never implicitly prefixed.
pub const HttpClientWithUrl = struct {
    io: Io,
    allocator: Allocator,
    mutex: Io.Mutex = .init,
    base: []u8,
    client: HttpClientWithProxy,

    pub fn init(allocator: Allocator, io: Io, client: HttpClient, base_url: []const u8, proxy_url: ?[]const u8, env: ?*const Environment) !HttpClientWithUrl {
        var wrapped = try HttpClientWithProxy.init(allocator, client, proxy_url, env);
        errdefer wrapped.deinit();
        return .{ .allocator = allocator, .io = io, .base = try allocator.dupe(u8, base_url), .client = wrapped };
    }

    pub fn initUrl(allocator: Allocator, io: Io, client: HttpClient, base_url: []const u8, proxy_url: ?Url) !HttpClientWithUrl {
        return .{
            .allocator = allocator,
            .io = io,
            .base = try allocator.dupe(u8, base_url),
            .client = .initUrl(client, proxy_url),
        };
    }

    pub fn deinit(self: *HttpClientWithUrl) void {
        self.allocator.free(self.base);
        self.client.deinit();
        self.* = undefined;
    }

    pub fn baseUrl(self: *HttpClientWithUrl, allocator: Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return allocator.dupe(u8, self.base);
    }

    pub fn setBaseUrl(self: *HttpClientWithUrl, base_url: []const u8) !void {
        const replacement = try self.allocator.dupe(u8, base_url);
        self.mutex.lockUncancelable(self.io);
        const old = self.base;
        self.base = replacement;
        self.mutex.unlock(self.io);
        self.allocator.free(old);
    }

    /// Concatenate exactly. Preserve repeated slashes, traversal segments,
    /// query strings and escapes without URL normalization.
    pub fn buildUrl(self: *HttpClientWithUrl, allocator: Allocator, path: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return std.mem.concat(allocator, u8, &.{ self.base, path });
    }

    pub fn httpClient(self: *HttpClientWithUrl) HttpClient {
        return .init(self);
    }

    pub fn userAgent(self: *const HttpClientWithUrl) ?[]const u8 {
        return self.client.userAgent();
    }

    pub fn proxy(self: *const HttpClientWithUrl) ?*const Url {
        return self.client.proxy();
    }

    pub fn supportsStreaming(self: *const HttpClientWithUrl) bool {
        return self.client.supportsStreaming();
    }

    pub fn openStream(self: *HttpClientWithUrl, request: Request) anyerror!ResponseStream {
        return self.client.openStream(request);
    }

    pub fn send(self: *HttpClientWithUrl, request: *Request) anyerror!Response {
        return self.client.send(request);
    }

    pub fn asFake(self: *HttpClientWithUrl) *FakeHttpClient {
        return self.client.asFake();
    }
};

/// Fail closed, without reading the request body or invoking a transport.
pub const BlockedHttpClient = struct {
    pub const denial_message = "BlockedHttpClient disallowed request";

    pub fn init() BlockedHttpClient {
        return .{};
    }

    pub fn httpClient(self: *BlockedHttpClient) HttpClient {
        return .init(self);
    }

    pub fn send(_: *BlockedHttpClient, _: *Request) anyerror!Response {
        return error.PermissionDenied;
    }

    pub fn userAgent(_: *const BlockedHttpClient) ?[]const u8 {
        return null;
    }

    pub fn proxy(_: *const BlockedHttpClient) ?*const Url {
        return null;
    }
};

/// An immutable link in the handler chain. A replacement may call its
/// predecessor, or retain a clone for later use.
pub const FakeHttpHandler = struct {
    node: *Node,

    const Node = struct {
        refs: std.atomic.Value(usize) = .init(1),
        context: Context,
        previous: ?FakeHttpHandler,
        invoke: *const fn (*anyopaque, ?FakeHttpHandler, *Request) anyerror!Response,
    };

    fn init(allocator: Allocator, context: anytype, comptime handler: anytype, comptime replacing: bool, previous: ?FakeHttpHandler) !FakeHttpHandler {
        const T = @TypeOf(context);
        const Adapter = struct {
            fn invoke(raw: *anyopaque, old: ?FakeHttpHandler, request: *Request) anyerror!Response {
                const capture: *T = @ptrCast(@alignCast(raw));
                if (replacing) return handler(capture, old.?, request);
                return handler(capture, request);
            }
        };
        const node = try allocator.create(Node);
        errdefer allocator.destroy(node);
        node.* = .{
            .context = try Context.init(allocator, context),
            .previous = previous,
            .invoke = Adapter.invoke,
        };
        return .{ .node = node };
    }

    pub fn call(self: FakeHttpHandler, request: *Request) anyerror!Response {
        const node = self.node;
        return node.invoke(node.context.ptr, node.previous, request);
    }

    pub fn clone(self: FakeHttpHandler) FakeHttpHandler {
        if (self.node.refs.fetchAdd(1, .monotonic) >= std.math.maxInt(isize))
            @panic("handler reference count overflow");
        return self;
    }

    pub fn deinit(self: *FakeHttpHandler) void {
        var node = self.node;
        self.* = undefined;
        // Release a possibly long replacement chain without recursing.
        while (node.refs.fetchSub(1, .acq_rel) == 1) {
            const old = node.previous;
            const allocator = node.context.allocator;
            node.context.deinit();
            allocator.destroy(node);
            node = (old orelse return).node;
        }
    }
};

/// Deterministic, replaceable application transport for tests. Callbacks may
/// suspend, reenter the client or replace a handler while serving a request.
pub const FakeHttpClient = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    handler: FakeHttpHandler,

    /// Move context into a callback handler(*Context, *Request) !Response.
    /// Context is consumed even on failure and its optional deinit() runs
    /// when the last reference to the handler is released.
    pub fn create(allocator: Allocator, io: Io, context: anytype, comptime handler: anytype) !HttpClientWithUrl {
        var fake: FakeHttpClient = .{
            .allocator = allocator,
            .io = io,
            .handler = FakeHttpHandler.init(allocator, context, handler, false, null) catch |err| {
                var dropped = context;
                if (comptime std.meta.hasFn(@TypeOf(context), "deinit")) dropped.deinit();
                return err;
            },
        };
        var owned = HttpClient.initOwned(allocator, fake) catch |err| {
            fake.deinit();
            return err;
        };
        defer owned.deinit();
        return HttpClientWithUrl.initUrl(allocator, io, owned, "http://test.example", null);
    }

    fn fixed(status: *StatusCode, request: *Request) !Response {
        return .init(request.allocator, status.*, .{});
    }

    pub fn with404Response(allocator: Allocator, io: Io) !HttpClientWithUrl {
        std.log.warn("Using fake HTTP client with 404 response", .{});
        return create(allocator, io, StatusCode.not_found, fixed);
    }

    pub fn with200Response(allocator: Allocator, io: Io) !HttpClientWithUrl {
        std.log.warn("Using fake HTTP client with 200 response", .{});
        return create(allocator, io, StatusCode.ok, fixed);
    }

    pub fn deinit(self: *FakeHttpClient) void {
        self.handler.deinit();
        self.* = undefined;
    }

    /// Install handler(*Context, previous, *Request) !Response. Capture
    /// ownership and the old handler move together only on success.
    pub fn replaceHandler(self: *FakeHttpClient, context: anytype, comptime handler: anytype) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.handler = try FakeHttpHandler.init(self.allocator, context, handler, true, self.handler);
    }

    pub fn send(self: *FakeHttpClient, request: *Request) anyerror!Response {
        self.mutex.lockUncancelable(self.io);
        var snapshot = self.handler.clone();
        self.mutex.unlock(self.io);
        defer snapshot.deinit();
        return snapshot.call(request);
    }

    pub fn userAgent(_: *const FakeHttpClient) ?[]const u8 {
        return @typeName(FakeHttpClient);
    }

    /// Keep callback captures and mutex internals out of diagnostics.
    pub fn format(_: *const FakeHttpClient, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll("FakeHttpClient");
    }

    pub fn proxy(_: *const FakeHttpClient) ?*const Url {
        return null;
    }

    pub fn asFake(self: *FakeHttpClient) *FakeHttpClient {
        return self;
    }
};

test "blocked client refuses valid requests without reading, even if the body is owned" {
    const NeverRead = struct {
        dropped: *bool,

        pub fn read(_: *@This(), _: []u8) !usize {
            @panic("blocked client tried to read a body");
        }

        pub fn deinit(self: *@This()) void {
            self.dropped.* = true;
        }
    };
    var blocked = BlockedHttpClient.init();
    const client = blocked.httpClient();
    try testing.expect(client.userAgent() == null and client.proxy() == null);
    var dropped = false;
    const body = try AsyncBody.fromOwnedReader(testing.allocator, NeverRead{ .dropped = &dropped });
    try testing.expectError(error.PermissionDenied, client.get(testing.allocator, "https://example.org", body, true));
    try testing.expect(dropped);
    try testing.expectError(error.InvalidUri, client.postJson(testing.allocator, "bad uri", .{}));
}

test "fake GET, POST JSON, status, request deadline and sendAsync" {
    const Handler = struct {
        calls: usize = 0,

        fn handle(self: *@This(), request: *Request) !Response {
            self.calls += 1;
            switch (self.calls) {
                1, 2 => {
                    try testing.expectEqual(.GET, request.method);
                    try testing.expectEqualStrings("/relative", request.uri);
                    try testing.expectEqual(self.calls == 1, request.redirect_policy.? == .follow_all);
                    try testing.expectEqual(self.calls == 2, request.redirect_policy.? == .no_follow);
                    try testing.expect(request.request_timeout == null);
                },
                3 => {
                    try testing.expectEqual(.POST, request.method);
                    try testing.expectEqualStrings("application/json", request.headers.get("content-type").?);
                    try testing.expect(request.redirect_policy == null);
                },
                4 => {
                    try testing.expectEqual(@as(u32, 7), request.redirect_policy.?.follow_limit);
                    try testing.expectEqual(std.Io.Duration.fromSeconds(30), request.request_timeout.?.duration);
                    return error.SyntheticTransportError;
                },
                else => unreachable,
            }
            var response = Response.init(request.allocator, .created, request.body.take());
            errdefer response.deinit();
            try response.headers.append("Content-Length", "99999999999999999999999");
            return response;
        }
    };
    const gpa = testing.allocator;
    var wrapped = try FakeHttpClient.create(gpa, testing.io, Handler{}, Handler.handle);
    defer wrapped.deinit();
    const client = wrapped.httpClient();
    try testing.expectEqualStrings(@typeName(FakeHttpClient), client.userAgent().?);
    try testing.expectFmt("FakeHttpClient", "{f}", .{client.asFake()});
    try testing.expect(client.proxy() == null);
    try testing.expect(client.asFake() == wrapped.asFake());
    try testing.expectError(error.InvalidUri, client.get(gpa, "not valid", .{}, false));
    for ([_]bool{ true, false }) |follow| {
        var response = try client.get(gpa, "/relative", try AsyncBody.copyBytes(gpa, "GET body"), follow);
        defer response.deinit();
        try testing.expect(response.isSuccess());
        try testing.expectEqualStrings("GET body", (try response.body.nextFrame()).?.data());
        try testing.expect(response.contentLength() == null);
    }
    var response = try client.postJson(gpa, "/api", try AsyncBody.fromJson(gpa, .{ .foo = 4 }));
    defer response.deinit();
    try testing.expectEqualStrings("{\"foo\":4}", (try response.body.nextFrame()).?.data());
    var future = client.sendAsync(testing.io, try Request.get(gpa, "/image")
        .followRedirects(.{ .follow_limit = 7 }).timeout(.fromSeconds(30)).body(.{}));
    try testing.expectError(error.SyntheticTransportError, future.await(testing.io));
}

test "proxy precedence, cloned URL ownership and literal base concatenation" {
    const gpa = testing.allocator;
    var env: Environment = .init(gpa);
    defer env.deinit();
    try env.put("ALL_PROXY", "http://fallback.example");
    var original = try FakeHttpClient.with200Response(gpa, testing.io);
    defer original.deinit();
    const base = try original.baseUrl(gpa);
    defer gpa.free(base);
    try original.setBaseUrl("https://new.example/");
    const joined = try original.buildUrl(gpa, "/../a%2Fb?q=a+b");
    defer gpa.free(joined);
    try testing.expectEqualStrings("http://test.example", base);
    try testing.expectEqualStrings("https://new.example//../a%2Fb?q=a+b", joined);
    var fallback = try HttpClientWithProxy.init(gpa, original.httpClient(), "???", &env);
    defer fallback.deinit();
    try testing.expectEqualStrings("http://fallback.example/", fallback.httpClient().proxy().?.asStr());
    var explicit = try HttpClientWithUrl.init(gpa, testing.io, original.httpClient(), base, "https://chosen:443", &env);
    defer explicit.deinit();
    try testing.expectEqualStrings("https://chosen/", explicit.httpClient().proxy().?.asStr());
    try testing.expectEqualStrings(original.userAgent().?, explicit.userAgent().?);
    var parsed = try Url.parse(gpa, "http://127.0.0.1:3128");
    var cloned = HttpClientWithProxy.initUrl(explicit.httpClient(), parsed);
    defer cloned.deinit();
    parsed.deinit();
    try testing.expect(cloned.proxy().?.host().? == .ipv4);
    try testing.expectEqual(3128, cloned.proxy().?.uri().port.?);
    var no_proxy = HttpClientWithProxy.initUrl(cloned.httpClient(), null);
    defer no_proxy.deinit();
    try testing.expect(no_proxy.proxy() == null);
    try testing.expect(no_proxy.asFake() == original.asFake());
    var result = try no_proxy.httpClient().get(gpa, "/request", .{}, false);
    defer result.deinit();
    try testing.expectEqual(.ok, result.status);
    try testing.expect(result.body.isEmpty());
}

test "replaceHandler chains old handlers and permits reentrant replacement" {
    const Wrapper = struct {
        fake: *FakeHttpClient,
        visits: *usize,

        fn inner(self: *@This(), old: FakeHttpHandler, req: *Request) !Response {
            self.visits.* += 1;
            if (self.visits.* == 1) try self.fake.replaceHandler({}, outer);
            var response = try old.call(req);
            errdefer response.deinit();
            try testing.expectEqual(.not_found, response.status);
            try testing.expect(!response.isSuccess());
            try response.headers.append("X-Inner", "yes");
            return response;
        }

        fn outer(_: *void, old: FakeHttpHandler, req: *Request) !Response {
            var response = try old.call(req);
            response.status = .accepted;
            return response;
        }
    };
    const gpa = testing.allocator;
    var wrapped = try FakeHttpClient.with404Response(gpa, testing.io);
    defer wrapped.deinit();
    const fake = wrapped.asFake();
    var visits: usize = 0;
    try fake.replaceHandler(Wrapper{ .fake = fake, .visits = &visits }, Wrapper.inner);
    for ([_]StatusCode{ .not_found, .accepted, .accepted }) |status| {
        var response = try wrapped.httpClient().get(gpa, "/", .{}, false);
        defer response.deinit();
        try testing.expectEqual(status, response.status);
        try testing.expectEqualStrings("yes", response.headers.get("x-inner").?);
    }
    try testing.expectEqual(3, visits);
}

fn checkClientAllocations(gpa: Allocator) !void {
    const Capture = struct {
        drops: *usize,

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }

        fn send(_: *@This(), req: *Request) !Response {
            return .init(req.allocator, .ok, req.body.take());
        }

        fn pass(_: *void, old: FakeHttpHandler, req: *Request) !Response {
            return old.call(req);
        }
    };
    var drops: usize = 0;
    defer std.debug.assert(drops == 1);
    var original = try FakeHttpClient.create(gpa, testing.io, Capture{ .drops = &drops }, Capture.send);
    defer original.deinit();
    try original.asFake().replaceHandler({}, Capture.pass);
    var with_proxy = try HttpClientWithUrl.init(gpa, testing.io, original.httpClient(), "https://base", "http://host/a b", null);
    defer with_proxy.deinit();
    try with_proxy.setBaseUrl("https://new");
    const built = try with_proxy.buildUrl(gpa, "/");
    defer gpa.free(built);
    var response = try with_proxy.httpClient().get(gpa, built, try AsyncBody.copyBytes(gpa, "body"), true);
    defer response.deinit();
    try testing.expectEqualStrings("body", (try response.body.nextFrame()).?.data());
}

test "allocation failures release handler chains, captures, wrapper storage and request bodies" {
    try testing.checkAllAllocationFailures(testing.allocator, checkClientAllocations, .{});
}

test "async dispatch retains the provider and transfers the error response body" {
    const Provider = struct {
        drops: *std.atomic.Value(usize),

        pub fn send(_: *@This(), request: *Request) !Response {
            return Response.builder(request.allocator).status(503).header("Retry-After", "20").body(request.body.take());
        }

        pub fn deinit(self: *@This()) void {
            _ = self.drops.fetchAdd(1, .monotonic);
        }
    };
    const gpa = testing.allocator;
    var drops: std.atomic.Value(usize) = .init(0);
    var future = blk: {
        var client = try HttpClient.initOwned(gpa, Provider{ .drops = &drops });
        defer client.deinit();
        const body = try AsyncBody.copyBytes(gpa, "retry later");
        break :blk client.sendAsync(testing.io, try Request.get(gpa, "/some").body(body));
    };
    var response = try future.await(testing.io);
    defer response.deinit();
    try testing.expectEqual(.service_unavailable, response.status);
    try testing.expectEqualStrings("retry later", (try response.body.nextFrame()).?.data());
    try testing.expectEqual(1, drops.load(.acquire));
}

test "failed base URL change and handler installation preserve the previous values" {
    const Capture = struct {
        fn handle(_: *void, req: *Request) !Response {
            return .init(req.allocator, .ok, .{});
        }
        fn replace(_: *void, _: FakeHttpHandler, _: *Request) !Response {
            return error.UnexpectedReplacement;
        }
    };
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var wrapped = try FakeHttpClient.create(failing.allocator(), testing.io, {}, Capture.handle);
    defer wrapped.deinit();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, wrapped.setBaseUrl("https://other"));
    try testing.expectError(error.OutOfMemory, wrapped.asFake().replaceHandler({}, Capture.replace));
    const snapshot = try wrapped.baseUrl(testing.allocator);
    defer testing.allocator.free(snapshot);
    try testing.expectEqualStrings("http://test.example", snapshot);
    var response = try wrapped.httpClient().get(testing.allocator, "/", .{}, true);
    defer response.deinit();
    try testing.expectEqual(.ok, response.status);
}

test "in-flight dispatch keeps its handler snapshot across concurrent replacement" {
    const Gate = struct {
        started: Io.Event = .unset,
        release: Io.Event = .unset,

        fn serve(self: **@This(), request: *Request) !Response {
            self.*.started.set(testing.io);
            try self.*.release.wait(testing.io);
            return .init(request.allocator, .ok, .{});
        }

        fn replacement(_: *void, _: FakeHttpHandler, request: *Request) !Response {
            return .init(request.allocator, .not_found, .{});
        }

        fn run(client: HttpClient) !void {
            var response = try client.get(testing.allocator, "/", .{}, false);
            defer response.deinit();
            try testing.expectEqual(.ok, response.status);
        }
    };
    var gate: Gate = .{};
    var wrapped = try FakeHttpClient.create(testing.allocator, testing.io, &gate, Gate.serve);
    defer wrapped.deinit();
    const client = wrapped.httpClient();
    var pending = try testing.io.concurrent(Gate.run, .{client});
    defer pending.cancel(testing.io) catch {};
    defer gate.release.set(testing.io);
    try gate.started.wait(testing.io);
    try client.asFake().replaceHandler({}, Gate.replacement);
    var now = try client.get(testing.allocator, "/new", .{}, false);
    defer now.deinit();
    try testing.expectEqual(.not_found, now.status);
    gate.release.set(testing.io);
    try pending.await(testing.io);
}
