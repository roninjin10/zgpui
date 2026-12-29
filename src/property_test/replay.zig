//! Failure persistence for crates/gpui_macros/src/property_test.rs.
//! Zig rewrite under Apache-2.0 of zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const seeds = @import("../seeds.zig");

/// Both seeds are necessary. Setting SEED also changes whether generation
/// consumes a scheduler draw. A token bypasses that decision entirely.
pub const Replay = struct {
    scheduler_seed: u64,
    input_seed: u64,

    pub fn format(self: Replay, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("v1-{d}-{d}", .{ self.scheduler_seed, self.input_seed });
    }

    pub fn parse(token: []const u8) !Replay {
        var parts = std.mem.splitScalar(u8, token, '-');
        if (!std.mem.eql(u8, parts.first(), "v1")) return error.InvalidReplay;
        const scheduler = parts.next() orelse return error.InvalidReplay;
        const input = parts.next() orelse return error.InvalidReplay;
        if (parts.next() != null) return error.InvalidReplay;
        const pair = seeds.Environment.parse(scheduler, input) catch return error.InvalidReplay;
        return .{ .scheduler_seed = pair.seed.?, .input_seed = pair.iterations.? };
    }
};

/// One line per regression, keyed by the caller's full test name. Compatible
/// with blank lines, # comments and CRLF. Only failures create the file.
/// The directory and path are borrowed. Writers take an exclusive file lock
/// while checking for duplicates and appending. Never hold it during tests.
pub const RegressionFile = struct {
    directory: ?Io.Dir = null,
    path: []const u8 = "proptest-regressions.txt",

    fn read(a: Allocator, io: Io, file: Io.File) ![]u8 {
        const len = try file.length(io);
        if (len > 16 * 1024 * 1024) return error.RegressionFileTooLarge;
        const bytes = try a.alloc(u8, @intCast(len));
        errdefer a.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != len) return error.UnexpectedEndOfFile;
        return bytes;
    }

    fn parseLine(line: []const u8, name: []const u8) !?Replay {
        if (line.len == 0 or line[0] == '#') return null;
        const separator = std.mem.findScalar(u8, line, ' ') orelse return error.InvalidReplay;
        if (!std.mem.eql(u8, line[separator + 1 ..], name)) return null;
        return try Replay.parse(line[0..separator]);
    }

    /// The caller frees the returned slice with a.free.
    pub fn load(self: RegressionFile, a: Allocator, io: Io, name: []const u8) ![]Replay {
        const dir = self.directory orelse Io.Dir.cwd();
        const file = dir.openFile(io, self.path, .{ .lock = .shared, .allow_directory = false }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer file.close(io);
        const bytes = try read(a, io, file);
        defer a.free(bytes);
        var tokens: std.ArrayList(Replay) = .empty;
        errdefer tokens.deinit(a);
        var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (lines.next()) |line| {
            if (try parseLine(line, name)) |token| try tokens.append(a, token);
        }
        return tokens.toOwnedSlice(a);
    }

    pub fn save(self: RegressionFile, a: Allocator, io: Io, name: []const u8, replay: Replay) !void {
        if (name.len == 0 or std.mem.findAny(u8, name, "\r\n") != null) return error.InvalidTestName;
        const dir = self.directory orelse Io.Dir.cwd();
        const file = try dir.createFile(io, self.path, .{ .read = true, .truncate = false, .lock = .exclusive });
        defer file.close(io);
        const bytes = try read(a, io, file);
        defer a.free(bytes);
        var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (lines.next()) |line| {
            if (try parseLine(line, name)) |token| {
                if (std.meta.eql(token, replay)) return;
            }
        }
        const prefix: []const u8 = if (bytes.len == 0) "# GPUI regression cases. Keep these to replay failures before generated inputs.\n" else if (bytes[bytes.len - 1] == '\n') "" else "\n";
        const record = try std.fmt.allocPrint(a, "{s}{f} {s}\n", .{ prefix, replay, name });
        defer a.free(record);
        try file.writePositionalAll(io, record, bytes.len);
    }
};
