//! Fetch is promise-based. send returns an owned stream with pollHeaders
//! and pollRead. sendAsync buffers into a scheduler.Task(http.Response).
const std = @import("std");
const A = std.mem.Allocator;
const h = @import("host.zig");
const q = @import("pending.zig");
const s = @import("../scheduler.zig");
const exe = @import("../executor.zig");
const http = @import("../http_client.zig");
const Str = []const u8;
const capacity = 8;
pub const FetchCredentials = enum(u32) { omit, same_origin, include };
pub const FetchHttpClient = struct {
    hub: *q.Hub,
    executor: exe.ForegroundExecutor,
    credentials: FetchCredentials = .same_origin,
    agent: ?Str = null,
    pub fn withCredentials(self: FetchHttpClient, c: FetchCredentials) FetchHttpClient {
        var result = self;
        result.credentials = c;
        return result;
    }
    /// The browser controls the wire User-Agent. This string is metadata.
    pub fn withUserAgent(self: FetchHttpClient, agent: Str) !FetchHttpClient {
        for (agent) |byte| if ((byte < 32 and byte != 9) or byte == 127) return error.InvalidUserAgent;
        var result = self;
        result.agent = agent;
        return result;
    }
    pub fn userAgent(self: FetchHttpClient) ?Str {
        return self.agent;
    }
    pub fn proxy(_: FetchHttpClient) ?*const http.Url {
        return null;
    }
    /// Create an application HTTP client for App.setHttpClient or
    /// ApplicationOptions.http_client. It borrows the platform and owns
    /// a copy of the user agent. Use openStream for nonblocking access.
    pub fn httpClient(self: FetchHttpClient) !http.HttpClient {
        const a = self.hub.a;
        var client = self;
        if (self.agent) |agent| client.agent = try a.dupe(u8, agent);
        errdefer if (client.agent) |agent| a.free(agent);
        return http.HttpClient.initOwned(a, Transport{ .a = a, .client = client });
    }

    const Transport = struct {
        a: A,
        client: FetchHttpClient,
        pub fn openStream(self: *Transport, request: http.Request) !http.ResponseStream {
            return .init(try self.client.send(request));
        }
        pub fn userAgent(self: *const Transport) ?Str {
            return self.client.userAgent();
        }
        pub fn deinit(self: *Transport) void {
            if (self.client.agent) |agent| self.a.free(agent);
        }
    };

    /// Consumes request even on error. The client borrows its platform.
    pub fn send(self: FetchHttpClient, request: http.Request) !*Stream {
        var req = request;
        defer req.deinit();
        // Fetch uses text headers. Validate before starting a browser job
        // so no opaque byte can be replaced during JavaScript decoding.
        var fields = req.headers.iter();
        while (fields.next()) |field| {
            for (field.value) |byte| if (byte >= 0x80) return error.InvalidHeaderValue;
        }
        const a = self.hub.a;
        const stream = try a.create(Stream);
        stream.* = .{ .a = a, .headers = .init(a), .pending = .{ .context = stream, .deliver = Stream.deliver } };
        errdefer stream.deinit();
        const id = try self.hub.add(&stream.pending);
        const timeout: f64 = if (req.request_timeout) |t| @floatFromInt(@min(9007199254740991, @max(0, @divTrunc(t.duration.nanoseconds, 1_000_000)))) else -1;
        const manual = req.redirect_policy != null and req.redirect_policy.? == .no_follow;
        const host = self.hub.host;
        if (host.call(.fetch_init, .{ .id = id, .flags = @backingInt(self.credentials) | (@as(u32, @intFromBool(manual)) << 2), .x = timeout, .text = req.uri, .data = @tagName(req.method) }) == 0) return error.InvalidRequest;
        var headers = req.headers.iter();
        while (headers.next()) |kv| if (host.call(.fetch_header, .{ .id = id, .text = kv.name, .data = kv.value }) == 0) return error.InvalidHeader;
        const bytes = try req.body.readToEnd(a, std.math.maxInt(usize));
        defer a.free(bytes);
        if (host.call(.fetch_start, .{ .id = id, .data = bytes }) == 0) return error.FetchFailed;
        return stream;
    }
    pub fn sendAsync(self: FetchHttpClient, request: http.Request) !s.Task(http.Response) {
        const stream = try self.send(request);
        errdefer stream.deinit();
        if (!@import("threads.zig").onMain()) {
            const background = self.executor.backgroundExecutor();
            defer background.deinit();
            return background.spawn(Collect{ .stream = stream });
        }
        return self.executor.spawn(Collect{ .stream = stream });
    }
};
pub const Stream = struct {
    a: A,
    pending: q.Pending,
    status: ?http.StatusCode = null,
    headers: http.Headers,
    chunks: [capacity][]u8 = undefined,
    read_index: usize = 0,
    used: usize = 0,
    offset: usize = 0,
    done: bool = false,
    fn deliver(raw: *anyopaque, op: h.Event, packet: h.Packet) !bool {
        const self: *Stream = @ptrCast(@alignCast(raw));
        switch (op) {
            .headers => {
                if (packet.flags < 100 or packet.flags > 599 or self.status != null) return error.InvalidStatus;
                self.status = @fromBackingInt(@as(u10, @intCast(packet.flags)));
                var it = std.mem.tokenizeScalar(u8, packet.text, '\n');
                while (it.next()) |field| {
                    const i = std.mem.findScalar(u8, field, ':') orelse continue;
                    try self.headers.append(field[0..i], field[i + 1 ..]);
                }
            },
            .chunk => {
                if (self.used == capacity or self.done) return error.UnexpectedResponseChunk;
                if (packet.data.len != 0) {
                    self.chunks[(self.read_index + self.used) % capacity] = try self.a.dupe(u8, packet.data);
                    self.used += 1;
                }
            },
            .fetch_end => {
                self.done = true;
                if (packet.flags == 2) return error.Timeout;
                if (packet.flags != 0 or self.status == null) return error.FetchFailed;
            },
            else => return error.UnexpectedResponse,
        }
        return self.used < capacity;
    }
    pub fn pollHeaders(self: *Stream, w: s.Waker) s.Poll(http.StatusCode) {
        const owner = self.pending.owner;
        if (owner) |hub| hub.lock();
        defer if (owner) |hub| hub.unlock();
        if (self.status) |status| return .{ .ready = status };
        if (self.pending.failed) |err| return .{ .failed = err };
        self.pending.wait(w);
        return .pending;
    }
    pub fn header(self: *const Stream, name: Str) ?Str {
        // The document completes the header block under the hub lock
        // before pollHeaders succeeds. It never mutates the block again.
        return self.headers.get(name);
    }

    pub fn pollRead(self: *Stream, w: s.Waker, out: []u8) s.Poll(usize) {
        if (out.len == 0) return .{ .ready = 0 };
        const owner = self.pending.owner;
        if (owner) |hub| hub.lock();
        defer if (owner) |hub| hub.unlock();
        if (self.used == 0) {
            if (self.pending.failed) |err| return .{ .failed = err };
            if (self.done) return .{ .ready = 0 };
            self.pending.wait(w);
            return .pending;
        }
        const chunk = self.chunks[self.read_index];
        const n = @min(out.len, chunk.len - self.offset);
        @memcpy(out[0..n], chunk[self.offset..][0..n]);
        self.offset += n;
        if (self.offset == chunk.len) {
            self.a.free(chunk);
            self.offset = 0;
            self.read_index = (self.read_index + 1) % capacity;
            self.used -= 1;
            if (self.used == capacity - 1) if (self.pending.owner) |hub| hub.host.send(.fetch_resume, .{ .id = self.pending.id });
        }
        return .{ .ready = n };
    }
    pub fn deinit(self: *Stream) void {
        const owner = self.pending.owner;
        self.pending.deinit();
        // Removal is a barrier against an in-progress document callback.
        if (!self.done) if (owner) |hub| hub.host.send(.fetch_cancel, .{ .id = self.pending.id });
        for (0..self.used) |i| self.a.free(self.chunks[(self.read_index + i) % capacity]);
        self.headers.deinit();
        self.a.destroy(self);
    }
};
const Collect = struct {
    pub const Output = http.Response;
    stream: *Stream,
    bytes: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *Collect) void {
        self.bytes.deinit(self.stream.a);
        self.stream.deinit();
    }
    pub fn poll(self: *Collect, w: s.Waker) s.Poll(Output) {
        const stream = self.stream;
        const code = switch (stream.pollHeaders(w)) {
            .failed => |err| return .{ .failed = err },
            .pending => return .pending,
            .cancelled => return .cancelled,
            .ready => |v| v,
        };
        var chunk: [8192]u8 = undefined;
        while (true) switch (stream.pollRead(w, &chunk)) {
            .failed => |err| return .{ .failed = err },
            .pending => return .pending,
            .cancelled => return .cancelled,
            .ready => |n| {
                if (n == 0) break;
                self.bytes.appendSlice(stream.a, chunk[0..n]) catch |err| return .{ .failed = err };
            },
        };
        const body = self.bytes.toOwnedSlice(stream.a) catch |err| return .{ .failed = err };
        const result = http.Response{ .status = code, .headers = stream.headers, .body = .fromOwnedBytes(stream.a, body) };
        stream.headers = .init(stream.a);
        return .{ .ready = result };
    }
};
test "web: bounded streaming reads honor chunk offsets, backpressure, end and late callbacks" {
    const t = std.testing;
    var hub = q.Hub{ .a = t.allocator, .host = .{} };
    defer hub.deinit();
    const stream = try t.allocator.create(Stream);
    stream.* = .{ .a = t.allocator, .headers = .init(t.allocator), .pending = .{ .context = stream, .deliver = Stream.deliver } };
    const id = try hub.add(&stream.pending);
    try t.expect(stream.pollHeaders(.noop) == .pending);
    try t.expect(hub.complete(.headers, .{ .id = id, .flags = 200, .text = "X-Header:value" }));
    try t.expectEqualStrings("value", stream.headers.get("x-header").?);
    for (0..capacity) |i| try t.expectEqual(i + 1 < capacity, hub.complete(.chunk, .{ .id = id, .data = "abc" }));
    var data: [2]u8 = undefined;
    for (0..capacity) |_| {
        try t.expectEqual(2, stream.pollRead(.noop, &data).ready);
        try t.expectEqualStrings("ab", &data);
        try t.expectEqual(1, stream.pollRead(.noop, &data).ready);
        try t.expectEqual('c', data[0]);
    }
    try t.expect(stream.pollRead(.noop, &data) == .pending);
    _ = hub.complete(.fetch_end, .{ .id = id });
    try t.expectEqual(0, stream.pollRead(.noop, &data).ready);
    stream.deinit();
    try t.expect(!hub.complete(.chunk, .{ .id = id, .data = "late" }));
}
