//! Native client for the development WebSocket in GPUI hot_reload.rs.
//! Zig rewrite under Apache-2.0, revision 8033604e6b36. The CLI supplies
//! a numeric address. No redirects, origin credentials or proxies.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Target = @import("../hot_reload.zig").Target;

pub const Endpoint = struct {
    address: Io.net.IpAddress,
    target: Target,
    /// The development host can supply its own code anchor when required
    /// by the local compiler. Typed Zig replacements need no address.
    reference: u64 = 0,

    pub fn fromEnvironment(env: *const std.process.Environ.Map, process_id: u32) ?Endpoint {
        const ip = env.get("DIOXUS_DEVSERVER_IP") orelse return null;
        const port = std.fmt.parseInt(u16, env.get("DIOXUS_DEVSERVER_PORT") orelse return null, 10) catch return null;
        const address = if (ip.len >= 2 and ip[0] == '[' and ip[ip.len - 1] == ']') ip[1 .. ip.len - 1] else ip;
        return .{
            .address = Io.net.IpAddress.parse(address, port) catch return null,
            .target = .{
                .build_id = std.fmt.parseInt(u64, env.get("DIOXUS_BUILD_ID") orelse "0", 10) catch 0,
                .process_id = process_id,
            },
        };
    }
};

pub fn receive(a: Allocator, io: Io, endpoint: Endpoint, sink: anytype) !void {
    const connection = try endpoint.address.connect(io, .{ .mode = .stream });
    defer connection.close(io);
    try sink.opened(connection);
    defer sink.closed();
    var input: [8192]u8 = undefined;
    var output: [1024]u8 = undefined;
    var rx = connection.reader(io, &input);
    var tx = connection.writer(io, &output);
    try handshake(io, endpoint, &rx.interface, &tx.interface);
    try frames(a, io, &rx.interface, &tx.interface, sink);
}

fn hasToken(list: []const u8, token: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, list, ',');
    while (parts.next()) |v| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, v, " \t"), token)) return true;
    return false;
}

fn handshake(io: Io, ep: Endpoint, r: *Io.Reader, w: *Io.Writer) !void {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &nonce);
    try w.print("GET /_dioxus?aslr_reference={d}&build_id={d}&pid={d} HTTP/1.1\r\nHost: {f}\r\n" ++
        "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n\r\n", .{ ep.reference, ep.target.build_id, ep.target.process_id, ep.address, key });
    try w.flush();

    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(&key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var expected: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&expected, &digest);
    const status = (try r.takeDelimiter('\n')) orelse return error.InvalidResponse;
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 101 ") or !std.mem.endsWith(u8, status, "\r")) return error.UpgradeRejected;
    var upgrade = false;
    var connection = false;
    var accept = false;
    var budget: usize = 16384;
    while (true) {
        const line = (try r.takeDelimiter('\n')) orelse return error.InvalidResponse;
        if (std.mem.eql(u8, line, "\r")) break;
        if (line.len >= budget or !std.mem.endsWith(u8, line, "\r")) return error.InvalidResponse;
        budget -= line.len + 1;
        const i = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidResponse;
        const name = line[0..i];
        const value = std.mem.trim(u8, line[i + 1 .. line.len - 1], " \t");
        if (std.ascii.eqlIgnoreCase(name, "upgrade")) upgrade = hasToken(value, "websocket");
        if (std.ascii.eqlIgnoreCase(name, "connection")) connection = connection or hasToken(value, "upgrade");
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
            if (accept or !std.mem.eql(u8, value, &expected)) return error.InvalidResponse;
            accept = true;
        }
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-extensions") or
            std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) return error.InvalidResponse;
    }
    if (!upgrade or !connection or !accept) return error.InvalidResponse;
}

fn reply(io: Io, writer: *Io.Writer, opcode: u8, payload: []u8) !void {
    var mask: [4]u8 = undefined;
    io.random(&mask);
    try writer.writeByte(0x80 | opcode);
    try writer.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    try writer.writeAll(&mask);
    for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    try writer.writeAll(payload);
    try writer.flush();
}

const max_bytes = 16 * 1024 * 1024;

fn frames(a: Allocator, io: Io, r: *Io.Reader, w: *Io.Writer, sink: anytype) !void {
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(a);
    var opcode: u8 = 0;
    var size: usize = 0;
    while (true) {
        const header = try r.takeByte();
        const length = try r.takeByte();
        if (header & 0x70 != 0 or length & 0x80 != 0) return error.InvalidFrame;
        const final = header & 0x80 != 0;
        const op = header & 15;
        if (op >= 8) {
            if (!final or length > 125) return error.InvalidControl;
            var buf: [125]u8 = undefined;
            const payload = buf[0..length];
            try r.readSliceAll(payload);
            switch (op) {
                8 => {
                    if (length == 1 or (length > 2 and !std.unicode.utf8ValidateSlice(payload[2..]))) return error.InvalidControl;
                    try reply(io, w, 8, payload);
                    return;
                },
                9 => try reply(io, w, 10, payload),
                10 => {},
                else => return error.InvalidControl,
            }
            continue;
        }
        if (op > 2 or (op == 0) == (opcode == 0)) return error.InvalidFragment;
        if (op != 0) opcode = op;
        const count: u64 = switch (length) {
            126 => try r.takeInt(u16, .big),
            127 => try r.takeInt(u64, .big),
            else => length,
        };
        if ((length == 126 and count < 126) or (length == 127 and count <= 65535)) return error.InvalidFrame;
        if (count > max_bytes - size) return error.MessageTooLarge;
        size += @intCast(count);
        if (opcode == 1) {
            const start = message.items.len;
            try message.resize(a, size);
            try r.readSliceAll(message.items[start..]);
        } else try r.discardAll(@intCast(count));
        if (!final) continue;
        if (opcode == 1) {
            if (!std.unicode.utf8ValidateSlice(message.items)) return error.InvalidText;
            try sink.text(message.items);
        }
        opcode = 0;
        size = 0;
        message.clearRetainingCapacity();
    }
}

test "hot reload WebSocket handles fragmentation, ping, pong, binary and close" {
    const t = std.testing;
    const Sink = struct {
        count: usize = 0,
        pub fn text(self: *@This(), message: []const u8) !void {
            try t.expectEqualStrings("A⚙", message);
            self.count += 1;
        }
    };
    var sink: Sink = .{};
    var r = Io.Reader.fixed("\x01\x02A\xe2\x89\x01x\x8a\x00\x80\x02\x9a\x99\x82\x01*\x88\x00");
    var buffer: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buffer);
    try frames(t.allocator, t.io, &r, &w, &sink);
    try t.expectEqual(1, sink.count);
    try t.expectEqualSlices(u8, &.{ 0x8a, 0x81 }, buffer[0..2]);
    try t.expectEqual('x', buffer[2] ^ buffer[6]);
    try t.expectEqualSlices(u8, &.{ 0x88, 0x80 }, buffer[7..9]);
    inline for (.{
        .{ "\x80\x00", error.InvalidFragment },                                 .{ "\x01\x00\x81\x00", error.InvalidFragment },
        .{ "\xc1\x00", error.InvalidFrame },                                    .{ "\x81\x80", error.InvalidFrame },
        .{ "\x81\x01\xff", error.InvalidText },                                 .{ "\x09\x00", error.InvalidControl },
        .{ "\x81\x7e\x00\x7d", error.InvalidFrame },                            .{ "\x88\x01*", error.InvalidControl },
        .{ "\x81\x7f\x00\x00\x00\x00\x01\x00\x00\x01", error.MessageTooLarge },
    }) |case| {
        var invalid = Io.Reader.fixed(case[0]);
        try t.expectError(case[1], frames(t.allocator, t.io, &invalid, &w, &sink));
    }
}
