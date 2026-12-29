//! Zig rewrite under Apache-2.0 of proxy selection and URL handling in
//! crates/http_client/src/http_client.rs, zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Environment access is explicit. Pass the application's environ_map
//! or a test map. No host environment is consulted implicitly.

const std = @import("std");
const Arc = @import("../arc_cow.zig").Arc;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

pub const Uri = std.Uri;
pub const Environment = std.process.Environ.Map;

pub const Host = union(enum) {
    domain: []const u8,
    ipv4: Io.net.Ip4Address,
    ipv6: Io.net.Ip6Address,

    pub fn parse(name: []const u8) error{InvalidHost}!Host {
        if (name.len == 0) return error.InvalidHost;
        if (name[0] == '[') {
            if (name[name.len - 1] != ']') return error.InvalidHost;
            return .{ .ipv6 = Io.net.Ip6Address.parse(name[1 .. name.len - 1], 0) catch return error.InvalidHost };
        }
        for (name) |c| {
            if (c <= 0x20 or c == 0x7f or mem.findScalar(u8, "#/:<>?@[\\]^|", c) != null)
                return error.InvalidHost;
        }
        if (Io.net.Ip4Address.parse(name, 0)) |ip| return .{ .ipv4 = ip } else |_| {}
        return .{ .domain = name };
    }
};

fn checkAuthority(authority: []const u8) !void {
    const host_port = if (mem.findScalarLast(u8, authority, '@')) |i| authority[i + 1 ..] else authority;
    if (host_port.len == 0) return error.InvalidUri;
    const after = if (host_port[0] == '[')
        (mem.findScalar(u8, host_port, ']') orelse return error.InvalidUri) + 1
    else
        mem.findScalar(u8, host_port, ':') orelse host_port.len;
    _ = Host.parse(host_port[0..after]) catch return error.InvalidUri;
    if (after < host_port.len) {
        if (host_port[after] != ':' or after + 1 == host_port.len) return error.InvalidUri;
        const port = host_port[after + 1 ..];
        for (port) |c| if (!std.ascii.isDigit(c)) return error.InvalidUri;
        _ = std.fmt.parseInt(u16, port, 10) catch return error.InvalidUri;
    }
}

// Special URL schemes interpret a numeric final label as an IPv4 address.
// Accept decimal, octal, hexadecimal and abbreviated forms. Invalid numeric
// hosts must not shadow a lower-priority usable proxy.
fn ipv4Number(input: []const u8) !u32 {
    if (input.len == 0) return error.InvalidUrl;
    const hex = input.len >= 2 and input[0] == '0' and std.ascii.toLower(input[1]) == 'x';
    const base: u8 = if (hex) 16 else if (input[0] == '0') 8 else 10;
    var n: u32 = 0;
    for (input[if (hex) @as(usize, 2) else 0..]) |c| {
        const digit = std.fmt.charToDigit(c, base) catch return error.InvalidUrl;
        n = std.math.mul(u32, n, base) catch return error.InvalidUrl;
        n = std.math.add(u32, n, digit) catch return error.InvalidUrl;
    }
    return n;
}

fn numericHost(input: []const u8) error{InvalidUrl}!?[4]u8 {
    const name = if (mem.endsWith(u8, input, ".")) input[0 .. input.len - 1] else input;
    const last = if (mem.findScalarLast(u8, name, '.')) |i| name[i + 1 ..] else name;
    if (last.len == 0) return null;
    if (mem.findNone(u8, last, "0123456789") != null) {
        if (last.len < 2 or !std.ascii.eqlIgnoreCase(last[0..2], "0x") or
            mem.findNone(u8, last[2..], "0123456789abcdefABCDEF") != null) return null;
    }
    var parts = mem.splitScalar(u8, name, '.');
    var remaining: u6 = 32;
    var result: u32 = 0;
    while (parts.next()) |part| {
        const n = try ipv4Number(part);
        if (parts.peek() == null) {
            if (remaining < 32 and n >= (@as(u32, 1) << @intCast(remaining))) return error.InvalidUrl;
            result |= n;
        } else {
            if (remaining == 8 or n > 255) return error.InvalidUrl;
            remaining -= 8;
            result |= n << @intCast(remaining);
        }
    }
    return @bitCast(std.mem.nativeToBig(u32, result));
}

/// Validate before dispatch, including for blocked and fake transports.
/// Accept absolute, origin, asterisk and CONNECT authority request targets.
/// Fragments are never part of the HTTP request target.
pub fn requestTarget(text: []const u8) error{InvalidUri}![]const u8 {
    const target = text[0 .. mem.findScalar(u8, text, '#') orelse text.len];
    if (target.len == 0 or target.len > 65534) return error.InvalidUri;
    for (target) |c| {
        if (c <= 0x20 or c == 0x7f or mem.findScalar(u8, "\"<>\\^`|", c) != null) return error.InvalidUri;
    }
    if (!std.unicode.utf8ValidateSlice(target)) return error.InvalidUri;
    if (target[0] == '/' or mem.eql(u8, target, "*")) return target;
    if (mem.find(u8, target, "://")) |i| {
        const parsed = Uri.parse(target) catch return error.InvalidUri;
        if (parsed.host == null or parsed.scheme.len != i) return error.InvalidUri;
        const rest = target[i + 3 ..];
        const authority = rest[0 .. mem.findAny(u8, rest, "/?") orelse rest.len];
        try checkAuthority(authority);
    } else {
        if (mem.findAny(u8, target, "/?") != null) return error.InvalidUri;
        try checkAuthority(target);
    }
    return target;
}

/// An owned URL. Clones retain the serialized URL and its parsed components.
/// A host returned by host() borrows the same storage.
pub const Url = struct {
    storage: Arc([]const u8),

    pub const ParseError = error{ InvalidUrl, OutOfMemory };

    pub fn parse(allocator: Allocator, input: []const u8) ParseError!Url {
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUrl;
        var text = input;
        while (text.len > 0 and text[0] <= ' ') text = text[1..];
        while (text.len > 0 and text[text.len - 1] <= ' ') text = text[0 .. text.len - 1];
        if (text.len == 0) return error.InvalidUrl;
        const copy = try allocator.alloc(u8, text.len + 2);
        defer allocator.free(copy);
        var len: usize = 0;
        for (text) |c| {
            if (c == '\t' or c == '\r' or c == '\n') continue;
            copy[len] = c;
            len += 1;
        }
        var bytes = copy[0..len];
        const colon = mem.findScalar(u8, bytes, ':') orelse return error.InvalidUrl;
        const scheme = std.ascii.lowerString(bytes[0..colon], bytes[0..colon]);
        const default_port: ?u16 = if (mem.eql(u8, scheme, "http") or mem.eql(u8, scheme, "ws"))
            80
        else if (mem.eql(u8, scheme, "https") or mem.eql(u8, scheme, "wss"))
            443
        else if (mem.eql(u8, scheme, "ftp"))
            21
        else
            null;
        if (default_port != null) {
            const suffix = bytes[colon + 1 ..];
            mem.replaceScalar(u8, suffix[0 .. mem.findAny(u8, suffix, "?#") orelse suffix.len], '\\', '/');
            const stripped = mem.trimStart(u8, suffix, "/");
            const end = colon + 3 + stripped.len;
            @memmove(copy[colon + 3 .. end], stripped);
            @memcpy(copy[colon + 1 ..][0..2], "//");
            bytes = copy[0..end];
        }
        const rest = bytes[colon + 1 ..];
        var parsed = Uri.parse(bytes) catch return error.InvalidUrl;
        if (default_port != null) {
            // Resolving an absolute URI also removes path dot segments.
            var scratch = bytes;
            parsed = Uri.resolveInPlace(.{ .scheme = "" }, bytes.len, &scratch) catch return error.InvalidUrl;
        }
        if (default_port != null and parsed.host == null) return error.InvalidUrl;
        var host_buf: [64]u8 = undefined;
        if (parsed.host) |host_component| {
            const authority = rest[2 .. mem.findAnyPos(u8, rest, 2, "/?#") orelse rest.len];
            checkAuthority(authority) catch return error.InvalidUrl;
            const name = host_component.percent_encoded;
            if (default_port != null) {
                const mutable_name = @constCast(name);
                const decoded = Uri.percentDecodeInPlace(mutable_name);
                if (mem.findScalar(u8, decoded, '%') != null or !std.unicode.utf8ValidateSlice(decoded)) return error.InvalidUrl;
                const checked = Host.parse(decoded) catch return error.InvalidUrl;
                _ = std.ascii.lowerString(decoded, decoded);
                const normalized: []const u8 = if (checked == .ipv6) ipv6: {
                    const addr: Io.net.Ip6Address.Unresolved = .{ .bytes = checked.ipv6.bytes, .interface_name = null };
                    break :ipv6 mem.print(&host_buf, "[{f}]", .{addr}) catch return error.InvalidUrl;
                } else if (try numericHost(decoded)) |ip|
                    mem.print(&host_buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch return error.InvalidUrl
                else
                    decoded;
                parsed.host = .{ .percent_encoded = normalized };
                if (parsed.port == default_port) parsed.port = null;
            }
        } else if (mem.startsWith(u8, rest, "//") and !mem.eql(u8, scheme, "file")) {
            return error.InvalidUrl;
        }
        // Only special schemes synthesize a slash for an empty path.
        var out: Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        if (default_port == null and (parsed.host == null or parsed.path.isEmpty())) {
            out.writer.writeAll(bytes) catch return error.OutOfMemory;
        } else {
            parsed.format(&out.writer) catch return error.OutOfMemory;
        }
        const serialized = out.written();
        if (mem.findScalar(u8, serialized, ' ') != null) {
            const escaped = try mem.replaceOwned(u8, allocator, serialized, " ", "%20");
            defer allocator.free(escaped);
            return .{ .storage = try Arc([]const u8).init(allocator, escaped) };
        }
        return .{ .storage = try Arc([]const u8).init(allocator, serialized) };
    }

    pub fn asStr(self: Url) []const u8 {
        return self.storage.asRef();
    }

    pub fn uri(self: Url) Uri {
        return Uri.parse(self.asStr()) catch unreachable;
    }

    pub fn host(self: Url) ?Host {
        const component = self.uri().host orelse return null;
        return Host.parse(component.percent_encoded) catch null;
    }

    pub fn clone(self: Url) Url {
        return .{ .storage = self.storage.clone() };
    }

    pub fn deinit(self: *Url) void {
        self.storage.deinit();
    }

    pub fn eql(self: Url, other: Url) bool {
        return mem.eql(u8, self.asStr(), other.asStr());
    }
};

/// First successfully parsed value in GPUI's priority order. Invalid values
/// are skipped. Allocation failure must never accidentally disable a proxy.
pub fn readProxyFromEnv(allocator: Allocator, env: *const Environment) Allocator.Error!?Url {
    for ([_][]const u8{ "ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy" }) |name| {
        const raw = env.get(name) orelse continue;
        return Url.parse(allocator, raw) catch |err| switch (err) {
            error.InvalidUrl => continue,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    return null;
}

fn blank(value: []const u8) bool {
    const view = std.unicode.Utf8View.init(value) catch return true;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| {
        switch (c) {
            9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {},
            else => return false,
        }
    }
    return true;
}

/// Return an owned, untrimmed copy of the first nonblank exclusion list.
pub fn readNoProxyFromEnv(allocator: Allocator, env: *const Environment) Allocator.Error!?[]u8 {
    return noProxyFromValues(allocator, env.get("NO_PROXY"), env.get("no_proxy"));
}

fn noProxyFromValues(allocator: Allocator, upper: ?[]const u8, lower: ?[]const u8) Allocator.Error!?[]u8 {
    for ([_]?[]const u8{ upper, lower }) |entry| {
        const raw = entry orelse continue;
        if (!blank(raw)) return try allocator.dupe(u8, raw);
    }
    return null;
}

test "environment uses first parseable proxy, retaining a normalized, independent URL" {
    const gpa = testing.allocator;
    var env: Environment = .init(gpa);
    defer env.deinit();
    try testing.expect(try readProxyFromEnv(gpa, &env) == null);
    try env.put("ALL_PROXY", "");
    try env.put("all_proxy", "  ");
    try env.put("HTTPS_PROXY", "not a URL");
    try env.put("https_proxy", "HTTP://First.Example:80");
    try env.put("HTTP_PROXY", "http://second.example");
    var proxy = (try readProxyFromEnv(gpa, &env)).?;
    defer proxy.deinit();
    try env.put("https_proxy", "invalid");
    try testing.expectEqualStrings("http://first.example/", proxy.asStr());
    try testing.expectEqualStrings("first.example", proxy.host().?.domain);
    try env.put("HTTP_PROXY", "http://bad:99999");
    try testing.expect(try readProxyFromEnv(gpa, &env) == null);
    try env.put("ALL_PROXY", "socks5://[::1]:1080");
    var socks = (try readProxyFromEnv(gpa, &env)).?;
    defer socks.deinit();
    try testing.expect(socks.host().? == .ipv6);
    try testing.expectError(error.OutOfMemory, readProxyFromEnv(testing.failing_allocator, &env));
}

test "no_proxy skips blank and non-UTF8 values and preserves original list" {
    const lower = " localhost, example.org ";
    for ([_][]const u8{ "", "  ", "\t\n", "\u{2003}\u{a0}", "\xff", "::1" }) |upper| {
        const value = (try noProxyFromValues(testing.allocator, upper, lower)).?;
        defer testing.allocator.free(value);
        try testing.expectEqualStrings(if (mem.eql(u8, upper, "::1")) "::1" else lower, value);
    }
}

test "no_proxy follows the host's environment key semantics" {
    var env: Environment = .init(testing.allocator);
    defer env.deinit();
    try env.put("no_proxy", "localhost");
    const original = (try readNoProxyFromEnv(testing.allocator, &env)).?;
    defer testing.allocator.free(original);
    try env.put("NO_PROXY", " ");
    try testing.expectEqualStrings("localhost", original);
    const value = try readNoProxyFromEnv(testing.allocator, &env);
    defer if (value) |v| testing.allocator.free(v);
    // Windows has one case-insensitive slot, so the blank write replaced localhost.
    if (@import("builtin").os.tag == .windows) {
        try testing.expect(value == null);
    } else {
        try testing.expectEqualStrings("localhost", value.?);
    }
    try env.put("NO_PROXY", "");
    try env.put("no_proxy", "");
    try testing.expect(try readNoProxyFromEnv(testing.allocator, &env) == null);
}

test "request targets reject malformed authorities, invalid ports and control bytes" {
    for ([_][]const u8{ "", "bad uri", "http://", "http:///path", "http://@/", "http://x:12_3", "http://x:65536", "http://[::1]extra/", "http://[broken]/", "http://x/a\r\nb", "/bad\x00path", "relative/path" }) |bad| {
        try testing.expectError(error.InvalidUri, requestTarget(bad));
    }
    for ([_][]const u8{ "/", "*", "localhost:8080", "https://[::1]:8443/x?y=z", "/a%20b?x=1", "//origin/path" }) |good| {
        try testing.expectEqualStrings(good, try requestTarget(good));
    }
    try testing.expectEqualStrings("https://host/path", try requestTarget("https://host/path#fragment"));
}

test "special URL spelling, address normalization, dot segments and invalid proxy hosts" {
    for ([_][2][]const u8{
        .{ " http:ExAmPle.org:80 ", "http://example.org/" },
        .{ "http://%65xample.org/a/../b c", "http://example.org/b%20c" },
        .{ "https://[0:0:0:0:0:0:0:1]:443", "https://[::1]/" },
        .{ "http://0x7f.01:8000", "http://127.0.0.1:8000/" },
        .{ "http://2130706433/", "http://127.0.0.1/" },
        .{ "https://user:p%40ss@Proxy.Example:8443?x=2", "https://user:p%40ss@proxy.example:8443/?x=2" },
    }) |example| {
        var url = try Url.parse(testing.allocator, example[0]);
        defer url.deinit();
        try testing.expectEqualStrings(example[1], url.asStr());
        var other = try Url.parse(testing.allocator, url.asStr());
        defer other.deinit();
        try testing.expect(url.eql(other));
    }
    for ([_][]const u8{ "http://999.0.0.1", "http://1.2.3.4.5", "http://host.123", "http://1.256.0.1", "http://09", "http://%20", "http://%23", "http://[::1]x:1" }) |input| {
        try testing.expectError(error.InvalidUrl, Url.parse(testing.allocator, input));
    }
}
