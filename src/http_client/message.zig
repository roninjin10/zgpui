//! Zig rewrite under Apache-2.0 of the request extensions, headers and
//! messages from crates/http_client/src/http_client.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const Arc = @import("../arc_cow.zig").Arc;
const AsyncBody = @import("async_body.zig").AsyncBody;
const requestTarget = @import("url.zig").requestTarget;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const Method = std.http.Method;
const StatusCode = std.http.Status;
const testing = std.testing;

/// A transport receives the complete u32 budget. Zero is a limit, distinct
/// from asking to return a redirect response without following it.
pub const RedirectPolicy = union(enum) {
    no_follow,
    follow_limit: u32,
    follow_all,

    pub const default: RedirectPolicy = .no_follow;

    /// Consume one hop of a transport's local copy. False means return
    /// the original response. A spent budget fails before the next hop.
    pub fn next(self: *RedirectPolicy) error{TooManyHttpRedirects}!bool {
        switch (self.*) {
            .no_follow => return false,
            .follow_all => return true,
            .follow_limit => |*remaining| {
                if (remaining.* == 0) return error.TooManyHttpRedirects;
                remaining.* -= 1;
                return true;
            },
        }
    }

    pub fn eql(self: RedirectPolicy, other: RedirectPolicy) bool {
        return std.meta.eql(self, other);
    }

    pub fn hash(self: RedirectPolicy) u64 {
        var state = std.hash.Wyhash.init(0);
        std.hash.autoHash(&state, self);
        return state.final();
    }
};

/// The transport starts this deadline when it begins work. Queue time is
/// excluded, and the deadline includes reading the complete response body.
pub const RequestTimeout = struct {
    duration: std.Io.Duration,

    /// Call once at dispatch and reuse for all hops and response reads.
    pub fn deadline(self: RequestTimeout, io: std.Io) std.Io.Timeout {
        const now = std.Io.Clock.awake.now(io);
        const end = std.Io.Timestamp.fromNanoseconds(now.nanoseconds +| self.duration.nanoseconds);
        return .{ .deadline = end.withClock(.awake) };
    }

    pub fn eql(self: RequestTimeout, other: RequestTimeout) bool {
        return self.duration.nanoseconds == other.duration.nanoseconds;
    }
};

fn validateHeader(h: Header) !void {
    if (h.name.len == 0 or h.name.len > 65535) return error.InvalidHeaderName;
    for (h.name) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
            return error.InvalidHeaderName;
    }
    for (h.value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return error.InvalidHeaderValue;
}

/// An immutable, ordered batch of prevalidated HTTP headers. Names are
/// case-insensitive and stored lowercase. Values may contain opaque bytes.
/// Cloning retains a single shared allocation owner and never reparses.
pub const CustomHeaders = struct {
    storage: ?Arc(Storage) = null,

    const Storage = struct {
        allocator: Allocator,
        fields: []Header,
        bytes: []u8,

        pub fn deinit(self: *Storage) void {
            self.allocator.free(self.bytes);
            self.allocator.free(self.fields);
        }
    };

    pub fn init(allocator: Allocator, headers: []const Header) !CustomHeaders {
        if (headers.len == 0) return .{};
        var size: usize = 0;
        for (headers) |h| {
            try validateHeader(h);
            size = std.math.add(usize, size, h.name.len) catch return error.OutOfMemory;
            size = std.math.add(usize, size, h.value.len) catch return error.OutOfMemory;
        }
        const fields = try allocator.alloc(Header, headers.len);
        errdefer allocator.free(fields);
        const bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);
        var offset: usize = 0;
        for (headers, fields) |h, *out| {
            const name = std.ascii.lowerString(bytes[offset..][0..h.name.len], h.name);
            offset += name.len;
            const value = bytes[offset..][0..h.value.len];
            @memcpy(value, h.value);
            offset += value.len;
            out.* = .{ .name = name, .value = value };
        }
        return .{ .storage = try Arc(Storage).init(allocator, .{ .allocator = allocator, .fields = fields, .bytes = bytes }) };
    }

    pub fn isEmpty(self: CustomHeaders) bool {
        return self.storage == null;
    }

    /// An exact-size view in insertion order. Duplicates are significant.
    pub fn iter(self: CustomHeaders) []const Header {
        return if (self.storage) |storage| storage.asRef().fields else &.{};
    }

    pub fn eql(self: CustomHeaders, other: CustomHeaders) bool {
        if (self.iter().len != other.iter().len) return false;
        for (self.iter(), other.iter()) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.value, b.value)) return false;
        }
        return true;
    }

    pub fn clone(self: CustomHeaders) CustomHeaders {
        return .{ .storage = if (self.storage) |storage| storage.clone() else null };
    }

    pub fn deinit(self: *CustomHeaders) void {
        if (self.storage) |*storage| storage.deinit();
        self.* = .{};
    }
};

/// An ordered multimap of retained batches. Appending a batch does not copy
/// any header names or values or replace earlier entries with the same name.
pub const Headers = struct {
    allocator: Allocator,
    groups: std.ArrayList(CustomHeaders) = .empty,
    len: usize = 0,

    pub fn init(allocator: Allocator) Headers {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Headers) void {
        for (self.groups.items) |*batch| batch.deinit();
        self.groups.deinit(self.allocator);
        self.* = .init(self.allocator);
    }

    pub fn append(self: *Headers, name: []const u8, value: []const u8) !void {
        var batch = try CustomHeaders.init(self.allocator, &.{.{ .name = name, .value = value }});
        errdefer batch.deinit();
        try self.groups.append(self.allocator, batch);
        self.len += 1;
    }

    pub fn extraHeaders(self: *Headers, batch: CustomHeaders) !void {
        if (batch.isEmpty()) return;
        try self.groups.ensureUnusedCapacity(self.allocator, 1);
        self.groups.appendAssumeCapacity(batch.clone());
        self.len += batch.iter().len;
    }

    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        var it = self.iter();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// A flat std.http header list for transports. Free the list with
    /// allocator.free. Its names and values borrow this Headers instance.
    pub fn toHttp(self: *const Headers, allocator: Allocator) ![]Header {
        const fields = try allocator.alloc(Header, self.len);
        var it = self.iter();
        for (fields) |*field| field.* = it.next().?;
        return fields;
    }

    pub fn iter(self: *const Headers) Iterator {
        return .{ .batches = self.groups.items, .remaining = self.len };
    }

    pub const Iterator = struct {
        batches: []const CustomHeaders,
        remaining: usize,
        index: usize = 0,

        pub fn next(self: *Iterator) ?Header {
            if (self.remaining == 0) return null;
            const batch = self.batches[0].iter();
            const result = batch[self.index];
            self.index += 1;
            self.remaining -= 1;
            if (self.index == batch.len) {
                self.batches = self.batches[1..];
                self.index = 0;
            }
            return result;
        }
    };
};

/// An owned request. A transport can move the body out via body.take().
pub const Request = struct {
    allocator: Allocator,
    method: Method,
    uri: []const u8,
    headers: Headers,
    /// None leaves the transport's own default intact. Explicit no_follow
    /// requests manual redirect handling even on auto-following transports.
    redirect_policy: ?RedirectPolicy,
    request_timeout: ?RequestTimeout,
    body: AsyncBody,

    pub fn builder(allocator: Allocator) Builder {
        return .init(allocator);
    }

    pub fn get(allocator: Allocator, target: []const u8) Builder {
        return builder(allocator).uri(target);
    }

    pub fn post(allocator: Allocator, target: []const u8) Builder {
        return builder(allocator).method(.POST).uri(target);
    }

    /// Borrow a parsed absolute URI for std.http.Client.request. Relative
    /// and authority-form targets need an application-supplied origin.
    pub fn absoluteUri(self: *const Request) !std.Uri {
        const parsed = std.Uri.parse(self.uri) catch return error.InvalidUri;
        if (parsed.host == null) return error.InvalidUri;
        return parsed;
    }

    pub fn deinit(self: *Request) void {
        self.body.deinit();
        self.headers.deinit();
        self.allocator.free(self.uri);
        self.* = undefined;
    }
};

/// Move-only fluent builder. Keep the value returned by each method. The
/// first error is reported by body(), which consumes both inputs even on
/// failure. Abandoned builders must be deinitialized.
pub const Builder = struct {
    allocator: Allocator,
    target: ?[]const u8 = null,
    verb: Method = .GET,
    headers: Headers,
    policy: ?RedirectPolicy = null,
    deadline: ?RequestTimeout = null,
    failure: ?anyerror = null,

    pub fn init(allocator: Allocator) Builder {
        return .{ .allocator = allocator, .headers = .init(allocator) };
    }

    pub fn deinit(self: *Builder) void {
        if (self.target) |s| self.allocator.free(s);
        self.headers.deinit();
        self.* = undefined;
    }

    fn failed(self: Builder, err: anyerror) Builder {
        var out = self;
        if (out.failure == null) out.failure = err;
        return out;
    }

    pub fn uri(self: Builder, target: []const u8) Builder {
        if (self.failure != null) return self;
        const validated = requestTarget(target) catch |err| return self.failed(err);
        const owned = self.allocator.dupe(u8, validated) catch |err| return self.failed(err);
        var out = self;
        if (out.target) |old| out.allocator.free(old);
        out.target = owned;
        return out;
    }

    pub fn method(self: Builder, verb: Method) Builder {
        var out = self;
        out.verb = verb;
        return out;
    }

    pub fn header(self: Builder, name: []const u8, value: []const u8) Builder {
        if (self.failure != null) return self;
        var out = self;
        out.headers.append(name, value) catch |err| return out.failed(err);
        return out;
    }

    pub fn extraHeaders(self: Builder, headers: CustomHeaders) Builder {
        if (self.failure != null) return self;
        var out = self;
        out.headers.extraHeaders(headers) catch |err| return out.failed(err);
        return out;
    }

    pub fn when(self: Builder, condition: bool, then: anytype) Builder {
        return if (condition) then(self) else self;
    }

    pub fn whenSome(self: Builder, option: anytype, then: anytype) Builder {
        return if (option) |value| then(self, value) else self;
    }

    pub fn followRedirects(self: Builder, policy: RedirectPolicy) Builder {
        var out = self;
        out.policy = policy;
        return out;
    }

    pub fn timeout(self: Builder, duration: std.Io.Duration) Builder {
        if (duration.nanoseconds <= 0) return self.failed(error.InvalidTimeout);
        var out = self;
        out.deadline = .{ .duration = duration };
        return out;
    }

    pub fn body(self: Builder, content: AsyncBody) anyerror!Request {
        var out = self;
        var moved = content;
        errdefer {
            out.deinit();
            moved.deinit();
        }
        if (out.failure) |err| return err;
        return .{
            .allocator = out.allocator,
            .method = out.verb,
            .uri = out.target orelse try out.allocator.dupe(u8, "/"),
            .headers = out.headers,
            .redirect_policy = out.policy,
            .request_timeout = out.deadline,
            .body = moved,
        };
    }
};

/// An owned response. Non-success status codes are ordinary responses.
pub const Response = struct {
    status: StatusCode,
    headers: Headers,
    body: AsyncBody,

    pub fn init(allocator: Allocator, status: StatusCode, body: AsyncBody) Response {
        return .{ .status = status, .headers = .init(allocator), .body = body };
    }

    pub fn builder(allocator: Allocator) ResponseBuilder {
        return .{ .headers = .init(allocator) };
    }

    /// Copy header storage before std.http.Client.Response.reader invalidates
    /// it. Attach the transport-owned body afterwards, keeping its connection
    /// alive for the lifetime of that body.
    pub fn fromHttpHead(allocator: Allocator, head: std.http.Client.Response.Head) !Response {
        var result = Response.init(allocator, head.status, .{});
        errdefer result.deinit();
        var fields: std.ArrayList(Header) = .empty;
        defer fields.deinit(allocator);
        var it = head.iterateHeaders();
        while (it.next()) |field| try fields.append(allocator, field);
        var batch = try CustomHeaders.init(allocator, fields.items);
        defer batch.deinit();
        try result.headers.extraHeaders(batch);
        return result;
    }

    pub fn isSuccess(self: *const Response) bool {
        return self.status.class() == .success;
    }

    /// Ignore a missing or malformed Content-Length. Consumers must still
    /// enforce their own limits while reading.
    pub fn contentLength(self: *const Response) ?u64 {
        const value = self.headers.get("content-length") orelse return null;
        for (value) |c| if (!std.ascii.isDigit(c)) return null;
        return std.fmt.parseInt(u64, value, 10) catch null;
    }

    pub fn deinit(self: *Response) void {
        self.body.deinit();
        self.headers.deinit();
        self.* = undefined;
    }
};

/// Fluent response construction for application transports and test fakes.
/// Like Builder, body() consumes its arguments on both success and failure.
pub const ResponseBuilder = struct {
    code: StatusCode = .ok,
    headers: Headers,
    failure: ?anyerror = null,

    pub fn status(self: ResponseBuilder, code: u16) ResponseBuilder {
        var result = self;
        if (self.failure != null) return self;
        if (code < 100 or code > 999) {
            result.failure = error.InvalidStatusCode;
        } else {
            result.code = @fromBackingInt(@intCast(code));
        }
        return result;
    }

    pub fn header(self: ResponseBuilder, name: []const u8, value: []const u8) ResponseBuilder {
        if (self.failure != null) return self;
        var result = self;
        result.headers.append(name, value) catch |err| {
            result.failure = err;
        };
        return result;
    }

    pub fn body(self: ResponseBuilder, content: AsyncBody) anyerror!Response {
        if (self.failure) |err| {
            var out = self;
            out.deinit();
            var moved = content;
            moved.deinit();
            return err;
        }
        return .{ .status = self.code, .headers = self.headers, .body = content };
    }

    pub fn deinit(self: *ResponseBuilder) void {
        self.headers.deinit();
        self.* = undefined;
    }
};

test "custom headers validate once, clone cheaply, compare in order and append duplicates" {
    const gpa = testing.allocator;
    var text = "value".*;
    var batch = try CustomHeaders.init(gpa, &.{
        .{ .name = "X-test", .value = &text },
        .{ .name = "X-Test", .value = "other" },
    });
    defer batch.deinit();
    text[0] = 'b';
    var copy = batch.clone();
    defer copy.deinit();
    try testing.expect(batch.iter().ptr == copy.iter().ptr);
    var same = try CustomHeaders.init(gpa, &.{
        .{ .name = "x-Test", .value = "value" }, .{ .name = "x-test", .value = "other" },
    });
    defer same.deinit();
    try testing.expect(batch.eql(same));
    var reversed = try CustomHeaders.init(gpa, &.{ same.iter()[1], same.iter()[0] });
    defer reversed.deinit();
    try testing.expect(!batch.eql(reversed));
    try testing.expect(!batch.eql(.{}));
    var req = try Builder.init(gpa).header("x-test", "first").extraHeaders(.{}).extraHeaders(copy).body(.{});
    defer req.deinit();
    batch.deinit();
    copy.deinit();
    try testing.expectEqualStrings("first", req.headers.get("X-Test").?);
    var it = req.headers.iter();
    try testing.expectEqual(3, it.remaining);
    for ([_][]const u8{ "first", "value", "other" }) |value| {
        const h = it.next().?;
        try testing.expectEqualStrings("x-test", h.name);
        try testing.expectEqualStrings(value, h.value);
    }
    try testing.expect(it.next() == null);
}

test "fluent conditionals and request extensions preserve full limits and timeout" {
    const Mods = struct {
        fn put(b: Builder) Builder {
            return b.method(.PUT);
        }
        fn append(b: Builder, value: []const u8) Builder {
            return b.header("X-Example", value);
        }
    };
    const gpa = testing.allocator;
    const value: ?[]const u8 = "yes";
    const none: ?[]const u8 = null;
    const policy: RedirectPolicy = .{ .follow_limit = std.math.maxInt(u32) };
    var req = try Request.get(gpa, "/old").uri("/new")
        .when(true, Mods.put).whenSome(value, Mods.append)
        .followRedirects(.follow_all).followRedirects(policy)
        .timeout(.fromSeconds(2)).timeout(.fromSeconds(3)).body(.{});
    defer req.deinit();
    try testing.expectEqual(.PUT, req.method);
    try testing.expectEqualStrings("/new", req.uri);
    try testing.expectEqualStrings("yes", req.headers.get("x-example").?);
    try testing.expect(req.redirect_policy.?.eql(policy));
    try testing.expectEqual(policy.hash(), req.redirect_policy.?.hash());
    try testing.expect(req.request_timeout.?.eql(.{ .duration = .fromSeconds(3) }));
    var default = try Builder.init(gpa).when(false, Mods.put).whenSome(none, Mods.append).body(.{});
    defer default.deinit();
    try testing.expectEqual(.GET, default.method);
    try testing.expectEqualStrings("/", default.uri);
    try testing.expect(default.request_timeout == null and default.redirect_policy == null);
    try testing.expectEqual(0, default.headers.len);
}

test "builder preserves first error and releases headers, URI and moved content" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidUri, Request.get(gpa, "m is").header(":", "v").body(try AsyncBody.copyBytes(gpa, "drop")));
    for ([_][]const u8{ "", "a b", "field:", "\x80", "a\tb" }) |name|
        try testing.expectError(error.InvalidHeaderName, Request.get(gpa, "/").header(name, "v").extraHeaders(.{}).body(.{}));
    for ([_][]const u8{ "\x00", "\x1f", "\r", "a\nb", "\x7f" }) |value|
        try testing.expectError(error.InvalidHeaderValue, Builder.init(gpa).header("x", value).body(.{}));
    var valid = try Builder.init(gpa).header("!#$%&'*+-.^_`|~", "\t\x80").body(.{});
    defer valid.deinit();
    try testing.expectError(error.InvalidTimeout, Builder.init(gpa).timeout(.zero).body(.{}));
    try testing.expectError(error.InvalidTimeout, Builder.init(gpa).timeout(.fromSeconds(-1)).body(.{}));
}

fn exerciseAllocations(gpa: Allocator) !void {
    var batch = try CustomHeaders.init(gpa, &.{.{ .name = "example", .value = "test" }});
    defer batch.deinit();
    const content = try AsyncBody.fromJson(gpa, .{ .message = "hello" });
    var req = try Request.post(gpa, "/p").uri("/q").header("x", "y").extraHeaders(batch).body(content);
    defer req.deinit();
    var response = Response.init(gpa, .ok, req.body.take());
    defer response.deinit();
    try response.headers.append("Content-Length", "17");
    try testing.expectEqual(17, response.contentLength().?);
}

test "every builder allocation has rollback, including moved JSON content" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAllocations, .{});
}

test "transport honors explicit no-follow, zero and bounded budgets, and unlimited hops" {
    var manual = RedirectPolicy.default;
    try testing.expect(!try manual.next());
    var zero: RedirectPolicy = .{ .follow_limit = 0 };
    try testing.expectError(error.TooManyHttpRedirects, zero.next());
    var limited: RedirectPolicy = .{ .follow_limit = 2 };
    try testing.expect(try limited.next());
    try testing.expect(try limited.next());
    try testing.expectError(error.TooManyHttpRedirects, limited.next());
    try testing.expect(limited.eql(zero));
    var all: RedirectPolicy = .follow_all;
    for (0..65537) |_| try testing.expect(try all.next());
}

test "deadline begins on dispatch and is reusable for response reads" {
    const Clock = struct {
        fn now(ctx: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .awake);
            const time: *i96 = @ptrCast(@alignCast(ctx.?));
            return .fromNanoseconds(time.*);
        }
    };
    var vtable = std.Io.failing.vtable.*;
    vtable.now = Clock.now;
    var time: i96 = 5;
    const io: std.Io = .{ .vtable = &vtable, .userdata = &time };
    var request = try Builder.init(testing.allocator).timeout(.fromNanoseconds(100)).body(.{});
    defer request.deinit();
    time = 1200;
    const end = request.request_timeout.?.deadline(io);
    try testing.expectEqual(1300, end.deadline.raw.nanoseconds);
    time += 80;
    try testing.expectEqual(20, end.toDurationFromNow(io).?.raw.nanoseconds);
    time += 20;
    try testing.expectEqual(0, end.toDurationFromNow(io).?.raw.nanoseconds);
    const max: RequestTimeout = .{ .duration = .max };
    try testing.expectEqual(std.math.maxInt(i96), max.deadline(io).deadline.raw.nanoseconds);
}

test "std.http integration preserves duplicate fields after the transport buffer is reused" {
    const gpa = testing.allocator;
    var req = try Request.get(gpa, "https://example.org:8443/a%20b?q=1").header("X-Field", "a").header("x-field", "b").body(.{});
    defer req.deinit();
    const uri = try req.absoluteUri();
    try testing.expectEqual(8443, uri.port.?);
    try testing.expectEqualStrings("/a%20b", uri.path.percent_encoded);
    const fields = try req.headers.toHttp(gpa);
    defer gpa.free(fields);
    try testing.expectEqual(2, fields.len);
    try testing.expectEqualStrings("a", fields[0].value);
    try testing.expectEqualStrings("b", fields[1].value);
    var relative = try Request.get(gpa, "/path").body(.{});
    defer relative.deinit();
    try testing.expectError(error.InvalidUri, relative.absoluteUri());

    var wire = ("HTTP/1.1 307 Temporary Redirect\r\nLocation: ../next\r\n" ++
        "Set-Cookie: a=b\r\nSet-Cookie: c=d\r\nContent-Length: 3\r\n\r\n").*;
    var response = try Response.fromHttpHead(gpa, try std.http.Client.Response.Head.parse(&wire));
    defer response.deinit();
    @memset(&wire, 0);
    try testing.expectEqual(.temporary_redirect, response.status);
    try testing.expectEqual(3, response.contentLength().?);
    try testing.expectEqualStrings("../next", response.headers.get("location").?);
    var it = response.headers.iter();
    _ = it.next();
    try testing.expectEqualStrings("a=b", it.next().?.value);
    try testing.expectEqualStrings("c=d", it.next().?.value);
    var source = std.Io.Reader.fixed("abc");
    response.body = AsyncBody.fromReader(&source);
    try testing.expectEqualStrings("abc", (try response.body.nextFrame()).?.data());
}

test "response builder status and header errors consume owned resources" {
    const gpa = testing.allocator;
    var result = try Response.builder(gpa).status(299).header("Content-Length", "0").body(.fromBytes(""));
    defer result.deinit();
    try testing.expect(result.isSuccess() and !result.body.isEmpty());
    try testing.expectEqual(0, result.contentLength().?);
    for ([_]u16{ 0, 99, 1000, 65535 }) |bad| {
        try testing.expectError(error.InvalidStatusCode, Response.builder(gpa).header("a", "b").status(bad).body(try AsyncBody.copyBytes(gpa, "drop")));
    }
    try testing.expectError(error.InvalidHeaderValue, Response.builder(gpa).header("X", "a\nb").status(42).body(.{}));
}
