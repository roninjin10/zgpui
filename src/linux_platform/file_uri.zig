//! Local file URLs follow GPUI's Url::parse(...).to_file_path() on Unix.
//! Use the input buffer as scratch space. X11 borrows the result during
//! dispatch, portal replies use an arena and Wayland retains an owned copy.
const std = @import("std");

fn decode(bytes: []u8) ?[]u8 {
    var read: usize = 0;
    var len: usize = 0;
    while (read < bytes.len) : (read += 1) {
        var byte = bytes[read];
        if (byte == '%' and read + 2 < bytes.len and std.ascii.isHex(bytes[read + 1]) and std.ascii.isHex(bytes[read + 2])) {
            byte = std.fmt.parseInt(u8, bytes[read + 1 ..][0..2], 16) catch unreachable;
            read += 2;
        }
        if (byte == 0) return null;
        bytes[len] = byte;
        len += 1;
    }
    return bytes[0..len];
}

fn dots(segment: []const u8) usize {
    var rest = segment;
    var count: usize = 0;
    while (rest.len > 0 and count < 2) : (count += 1) {
        if (rest[0] == '.') {
            rest = rest[1..];
        } else if (std.ascii.startsWithIgnoreCase(rest, "%2e")) {
            rest = rest[3..];
        } else return 0;
    }
    return if (rest.len == 0) count else 0;
}

fn drive(segment: []const u8) bool {
    return segment.len == 2 and std.ascii.isAlphabetic(segment[0]) and segment[1] == ':';
}

pub fn filePath(line: []u8) ?[]const u8 {
    // Strip URL whitespace before parsing. Encoded whitespace is filename data.
    const input = std.mem.trim(u8, line, " \t\r\n");
    var len: usize = 0;
    for (input) |byte| {
        if (byte == '?' or byte == '#') break;
        if (byte == '\r' or byte == '\n' or byte == '\t') continue;
        line[len] = if (byte == '\\') '/' else byte;
        len += 1;
    }
    if (!std.ascii.startsWithIgnoreCase(line[0..len], "file:")) return null;
    var path = line[5..len];
    if (std.mem.startsWith(u8, path, "//")) {
        path = path[2..];
        const end = std.mem.findScalar(u8, path, '/') orelse path.len;
        if (!drive(path[0..end])) {
            const host = decode(path[0..end]) orelse return null;
            if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;
            path = path[end..];
        }
    }

    // Resolve URL segments before decoding. A percent-encoded slash belongs
    // to its segment during normalization, even though Unix sees a separator.
    if (path.len > 0 and path[0] == '/') path = path[1..];
    var segments = std.mem.splitScalar(u8, path, '/');
    len = 0;
    while (segments.next()) |segment| {
        const depth = dots(segment);
        if (depth == 2 and len != 0 and !drive(line[1..len])) {
            len = std.mem.findScalarLast(u8, line[0..len], '/') orelse unreachable;
        }
        if (depth != 0 and segments.index != null) continue;
        line[len] = '/';
        len += 1;
        if (depth == 0) {
            @memmove(line[len..][0..segment.len], segment);
            len += segment.len;
        }
    }
    var result = line[0..len];
    while (result.len > 1 and result[1] == '/') result = result[1..];
    if (drive(result[1..])) {
        line[len] = '/';
        result = line[len - 3 .. len + 1];
    }
    return decode(result);
}

test "Linux file drop paths resolve URL segments before decoding bytes" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "file:///a%2fb/../c", "/c" },
        .{ "file:///x/%+1", "/x/%+1" },
        .{ "file:///dir/.%2E/猫%20name#fragment", "/猫 name" },
        .{ "file:///one/%2e/two/..", "/one/" },
        .{ "file:///../../foo%FF", "/foo\xff" },
        .{ "file://%6cocalhost///x?query", "/x" },
        .{ "file:/a\\b/%5C", "/a/b/\\" },
        .{ " FILE:///foo\tbar%09x ", "/foobar\tx" },
        .{ "file:///a//b/", "/a//b/" },
        .{ "file:///C:/../x", "/C:/x" },
        .{ "file://C:/folder", "/C:/folder" },
        .{ "file:relative", "/relative" },
        .{ "file://localhost", "/" },
        .{ "file:///a/%00", null },
        .{ "file://host/path", null },
        .{ "file://user@localhost/path", null },
        .{ "https://localhost/x", null },
        .{ "relative", null },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        @memcpy(buf[0..case[0].len], case[0]);
        const actual = filePath(buf[0..case[0].len]);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, actual orelse return error.MissingPath) else try std.testing.expect(actual == null);
    }
}
