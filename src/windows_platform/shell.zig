//! Zig rewrite under Apache-2.0 of the shell operations in
//! crates/gpui_platform_windows/src/platform.rs and executable lookup in
//! crates/gpui_util/src/lib.rs. Windows paths and arguments use WTF-8.
const std = @import("std");
const p = @import("../platform.zig");
const s = @import("../scheduler.zig");
const exec = @import("../executor.zig");
const w = @import("abi.zig");
const ComApartment = @import("util.zig").ComApartment;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wide = std.unicode.wtf8ToWtf16LeAllocZ;

extern "shell32" fn ShellExecuteW(usize, [*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) isize;
extern "shell32" fn SHParseDisplayName([*:0]const u16, ?*anyopaque, *?*anyopaque, u32, ?*u32) callconv(.winapi) i32;
extern "shell32" fn ILFindLastID(*anyopaque) callconv(.winapi) *anyopaque;
extern "shell32" fn SHOpenFolderAndSelectItems(*anyopaque, u32, *const *anyopaque, u32) callconv(.winapi) i32;
extern "shell32" fn SHAddToRecentDocs(u32, [*:0]const u16) callconv(.winapi) void;
extern "shell32" fn SetCurrentProcessExplicitAppUserModelID([*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, ?[*]u16, ?*[*]u16) callconv(.winapi) u32;

pub fn hasPackageIdentity() bool {
    var length: u32 = 0;
    return w.GetCurrentPackageFullName(&length, null) == 122;
}
pub fn setAppId(a: Allocator, identifier: []const u8) !void {
    const id = try std.unicode.utf8ToUtf16LeAllocZ(a, identifier);
    defer a.free(id);
    if (SetCurrentProcessExplicitAppUserModelID(id.ptr) < 0) return error.SetAppIdentityFailed;
}

pub fn appPath(a: Allocator, io: Io) !p.Path {
    const path = try std.process.executablePathAlloc(io, a);
    defer a.free(path);
    return .init(a, path);
}

fn sibling(a: Allocator, executable: []const u8, name: []const u8) !p.Path {
    if (name.len == 0 or std.mem.findAny(u8, name, "\\/:\x00") != null or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidExecutableName;
    const offset = (std.mem.findLastAny(u8, executable, "\\/") orelse return error.MissingParent) + 1;
    const suffix = if (name.len > 4 and std.ascii.endsWithIgnoreCase(name, ".exe")) "" else ".exe";
    return .{ .allocator = a, .bytes = try std.mem.concat(a, u8, &.{ executable[0..offset], name, suffix }) };
}

pub fn auxiliaryPath(a: Allocator, io: Io, name: []const u8) !p.Path {
    var exe = try appPath(a, io);
    defer exe.deinit();
    return sibling(a, exe.bytes, name);
}

/// Quote each argument independently using the native Windows argv rules.
/// The ASCII delimiters cannot appear inside a multibyte WTF-8 sequence.
pub fn encodeArguments(a: Allocator, arguments: []const []const u8) ![]u8 {
    var encoded: std.ArrayList(u8) = .empty;
    errdefer encoded.deinit(a);
    for (arguments, 0..) |argument, i| {
        if (std.mem.findScalar(u8, argument, 0) != null) return error.EmbeddedNul;
        if (!std.unicode.wtf8ValidateSlice(argument)) return error.InvalidWtf8;
        if (i != 0) try encoded.append(a, ' ');
        try encoded.append(a, '"');
        var slashes: usize = 0;
        for (argument) |byte| {
            if (byte == '\\') {
                slashes += 1;
                continue;
            }
            const n = if (byte == '"') slashes * 2 + 1 else slashes;
            @memset(try encoded.addManyAsSlice(a, n), '\\');
            slashes = 0;
            try encoded.append(a, byte);
        }
        @memset(try encoded.addManyAsSlice(a, slashes * 2), '\\');
        try encoded.append(a, '"');
    }
    return encoded.toOwnedSlice(a);
}

fn open(target: [*:0]const u16) !void {
    if (ShellExecuteW(0, w.wide("open"), target, null, null, 10) <= 32) return error.ShellOpenFailed;
}
fn parse(path: [*:0]const u16) !*anyopaque {
    var pidl: ?*anyopaque = null;
    if (SHParseDisplayName(path, null, &pidl, 0, null) < 0) return error.ShellParseFailed;
    return pidl orelse error.ShellParseFailed;
}
fn reveal(a: Allocator, path: []const u8, target: [*:0]const u16) !void {
    const parent = std.fs.path.dirnameWindows(path) orelse return error.MissingParent;
    const dir = try wide(a, parent);
    defer a.free(dir);
    const folder = try parse(dir.ptr);
    defer w.CoTaskMemFree(folder);
    const file = try parse(target);
    defer w.CoTaskMemFree(file);
    const child = ILFindLastID(file);
    const result = SHOpenFolderAndSelectItems(folder, 1, &child, 0);
    if (result == @as(i32, @bitCast(@as(u32, 0x80070002))) or result == 2) return open(dir.ptr);
    if (result < 0) return error.RevealFailed;
}

fn recent(a: Allocator, path: [*:0]const u16) !void {
    var capacity = GetFullPathNameW(path, 0, null, null);
    while (capacity != 0) {
        const buffer = try a.alloc(u16, capacity);
        defer a.free(buffer);
        const length = GetFullPathNameW(path, capacity, buffer.ptr, null);
        if (length == 0) break;
        if (length < capacity) {
            SHAddToRecentDocs(3, buffer[0..length :0]);
            return;
        }
        capacity = length;
    }
    return error.AbsolutePathFailed;
}

pub const Operation = enum { open, reveal, recent };
const Work = struct {
    pub const Output = void;
    a: Allocator,
    bytes: []u8,
    operation: Operation,

    pub fn deinit(self: *Work) void {
        self.a.free(self.bytes);
    }
    pub fn run(self: *Work) void {
        self.perform() catch |err| std.log.warn("Windows shell operation failed ({s})", .{@errorName(err)});
    }
    fn perform(self: *Work) !void {
        var com = try ComApartment.init(0);
        defer com.deinit();
        const target = try wide(self.a, self.bytes);
        defer self.a.free(target);
        return switch (self.operation) {
            .open => open(target.ptr),
            .reveal => reveal(self.a, self.bytes, target.ptr),
            .recent => recent(self.a, target.ptr),
        };
    }
};

pub fn dispatch(a: Allocator, fg: exec.ForegroundExecutor, operation: Operation, bytes: []const u8) void {
    if (bytes.len == 0 or std.mem.findScalar(u8, bytes, 0) != null) return;
    var job: Work = .{ .a = a, .bytes = a.dupe(u8, bytes) catch return, .operation = operation };
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var task = bg.spawnBlocking(job) catch return job.deinit();
    task.detach();
}

// Use an arena for transient path candidates while looking up PowerShell.
// Prefer native stable, alternate stable and MSIX before preview channels.
const Lookup = struct {
    io: Io,
    arena: Allocator,
    env: *const std.process.Environ.Map,

    fn existing(self: Lookup, base: ?[]const u8, name: []const u8) ?[]const u8 {
        const dir = base orelse return null;
        if (dir.len == 0) return null;
        const path = std.fs.path.join(self.arena, &.{ dir, name }) catch return null;
        const info = Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        return if (info.kind == .file) path else null;
    }
    fn installed(self: Lookup, variable: []const u8, preview: bool) ?[]const u8 {
        const base = self.env.get(variable) orelse return null;
        const root = std.fs.path.join(self.arena, &.{ base, "PowerShell" }) catch return null;
        var dir = Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true }) catch return null;
        defer dir.close(self.io);
        var it = dir.iterate();
        var best: ?[]const u8 = null;
        var maximum: u32 = 0;
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const suffix = "-preview";
            if (std.mem.endsWith(u8, entry.name, suffix) != preview) continue;
            const number = if (preview) entry.name[0 .. entry.name.len - suffix.len] else entry.name;
            const version = std.fmt.parseInt(u32, number, 10) catch continue;
            if (best != null and version <= maximum) continue;
            const path = std.fs.path.join(self.arena, &.{ root, entry.name }) catch continue;
            best = self.existing(path, "pwsh.exe") orelse continue;
            maximum = version;
        }
        return best;
    }
    fn find(self: Lookup) ?[]const u8 {
        const alt = if (@sizeOf(usize) == 8) "ProgramFiles(x86)" else "ProgramW6432";
        const local = self.env.get("LOCALAPPDATA");
        const home = self.env.get("USERPROFILE");
        if (self.installed("ProgramFiles", false) orelse self.installed(alt, false) orelse
            self.existing(local, "Microsoft\\WindowsApps\\pwsh.exe") orelse
            self.installed("ProgramFiles", true) orelse self.existing(local, "Microsoft\\WindowsApps\\pwsh-preview.exe") orelse
            self.installed(alt, true)) |path| return path;
        if (self.env.get("SCOOP")) |scoop| {
            if (self.existing(scoop, "shims\\pwsh.exe")) |path| return path;
        } else if (self.existing(home, "scoop\\shims\\pwsh.exe")) |path| return path;
        if (self.existing(home, ".dotnet\\tools\\pwsh.exe")) |path| return path;
        for ([_][]const u8{ "pwsh.exe", "powershell.exe" }) |name| {
            var it = std.mem.tokenizeScalar(u8, self.env.get("PATH") orelse "", ';');
            while (it.next()) |part| {
                const dir = std.mem.trim(u8, part, "\"");
                if (std.fs.path.isAbsoluteWindows(dir)) {
                    if (self.existing(dir, name)) |path| return path;
                }
            }
        }
        return self.existing(self.env.get("SystemRoot"), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
    }
};

const ForegroundQueue = @import("dispatcher.zig").ForegroundQueue;
const Restart = struct {
    pub const Output = void;
    foreground: *ForegroundQueue,
    a: Allocator,
    io: Io,
    path: p.Path,
    args: []u8,
    const script =
        \\$old = $env:GPUI_RESTART_PID
        \\$exe = $env:GPUI_RESTART_EXECUTABLE
        \\$line = $env:GPUI_RESTART_ARGUMENTS
        \\$env:GPUI_RESTART_PID = $null
        \\$env:GPUI_RESTART_EXECUTABLE = $null
        \\$env:GPUI_RESTART_ARGUMENTS = $null
        \\while (Get-Process -Id $old -ErrorAction SilentlyContinue) { Start-Sleep -Milliseconds 100 }
        \\if ([string]::IsNullOrEmpty($line)) { Start-Process -FilePath $exe }
        \\else { Start-Process -FilePath $exe -ArgumentList $line }
    ;

    fn start(self: *Restart) !void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        const environment: std.process.Environ = .{ .block = .global };
        var env = try environment.createMap(a);
        const lookup: Lookup = .{ .io = self.io, .arena = a, .env = &env };
        const program = lookup.find() orelse return error.PowerShellUnavailable;
        try env.put("GPUI_RESTART_PID", try std.fmt.allocPrint(a, "{d}", .{w.GetCurrentProcessId()}));
        try env.put("GPUI_RESTART_EXECUTABLE", self.path.bytes);
        try env.put("GPUI_RESTART_ARGUMENTS", self.args);
        const child = try std.process.spawn(self.io, .{
            .argv = &.{ program, "-Command", script },
            .environ_map = &env,
            .create_no_window = true,
        });
        // The child waits for our process, so release both handles without waiting.
        _ = w.CloseHandle(@intFromPtr(child.thread_handle));
        _ = w.CloseHandle(@intFromPtr(child.id.?));
        self.foreground.postQuit();
    }
    pub fn poll(self: *Restart, _: s.Waker) s.Poll(void) {
        self.start() catch |err| std.log.warn("Could not restart ({s})", .{@errorName(err)});
        return .{ .ready = {} };
    }
    pub fn deinit(self: *Restart) void {
        self.path.deinit();
        self.a.free(self.args);
    }
};

/// Defer process creation so any synchronous Win32 messages run after the
/// current application borrow ends. A spawn failure leaves this process alive.
pub fn restart(a: Allocator, io: Io, fg: *ForegroundQueue, binary: ?[]const u8, arguments: []const []const u8) !void {
    var path = if (binary) |name| try p.Path.init(a, name) else try appPath(a, io);
    errdefer path.deinit();
    if (path.bytes.len == 0 or std.mem.findScalar(u8, path.bytes, 0) != null) return error.InvalidExecutableName;
    const args = try encodeArguments(a, arguments);
    errdefer a.free(args);
    var task = try fg.executor().spawn(Restart{ .foreground = fg, .a = a, .io = io, .path = path, .args = args });
    task.detach();
}

test "windows.shell executable filename validation and suffix" {
    const a = std.testing.allocator;
    const exe = "C:\\tools\\host.exe";
    for ([_][]const u8{ "", ".", "..", "a/b", "..\\a", "C:f", "a:b", "a\x00b" }) |bad|
        try std.testing.expectError(error.InvalidExecutableName, sibling(a, exe, bad));
    for ([_][]const u8{ "a", "a.ExE", "a.bin", ".exe" }, [_][]const u8{ "a.exe", "a.ExE", "a.bin.exe", ".exe.exe" }) |name, want| {
        var path = try sibling(a, exe, name);
        defer path.deinit();
        try std.testing.expectEqualStrings(want, path.bytes["C:\\tools\\".len..]);
    }
}

test "windows.shell quotes empty, embedded quotes, trailing backslashes and WTF-8" {
    const a = std.testing.allocator;
    const no_args = try encodeArguments(a, &.{});
    defer a.free(no_args);
    try std.testing.expectEqualStrings("", no_args);
    const args = try encodeArguments(a, &.{ "--user-data-dir", "C:\\App Data", "C:\\", "", "a\\\"b", "\xed\xa0\x80" });
    defer a.free(args);
    try std.testing.expectEqualStrings("\"--user-data-dir\" \"C:\\App Data\" \"C:\\\\\" \"\" \"a\\\\\\\"b\" \"\xed\xa0\x80\"", args);
    try std.testing.expectError(error.EmbeddedNul, encodeArguments(a, &.{ "ok", "x\x00y" }));
}

test "windows.shell randomized arguments survive Windows command line parsing" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x8033604e);
    const rng = prng.random();
    const alphabet = "ab \t\\\\\\\"\"\r\n'$;%";
    for (0..256) |_| {
        var storage: [8][48]u8 = undefined;
        var slices: [8][]const u8 = undefined;
        const arguments = slices[0..rng.uintLessThan(usize, slices.len + 1)];
        for (arguments, 0..) |*arg, i| {
            const bytes = storage[i][0..rng.uintLessThan(usize, storage[i].len + 1)];
            for (bytes) |*byte| byte.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
            arg.* = bytes;
        }
        const encoded = try encodeArguments(a, arguments);
        defer a.free(encoded);
        // argv[0] has different quoting rules. The restart process supplies it.
        const line = try std.mem.concat(a, u8, &.{ "host.exe ", encoded });
        defer a.free(line);
        const utf16 = try wide(a, line);
        defer a.free(utf16);
        var parser = try std.process.Args.Iterator.Windows.init(a, utf16);
        defer parser.deinit();
        try std.testing.expectEqualStrings("host.exe", parser.next().?);
        for (arguments) |arg| try std.testing.expectEqualStrings(arg, parser.next() orelse return error.MissingArgument);
        try std.testing.expect(parser.next() == null);
    }
}
