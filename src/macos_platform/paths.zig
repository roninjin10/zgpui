//! File dialogs, URLs, workspace actions and restart. Apache-2.0 Zig rewrite
//! of crates/gpui_platform_macos/src/platform.rs at 8033604e.
const std = @import("std");
const Allocator = std.mem.Allocator;
const n = @import("native.zig");
const send = n.send;
const Id = n.Id;
const t = @import("../platform_types.zig");
const executor = @import("../executor.zig");
const async_native = @import("completion.zig");
const Reply = async_native.Reply;
const Block = async_native.Block;
const testing = std.testing;

pub fn absoluteUrls(a: Allocator, urls: ?Id) ![][]const u8 {
    var values: std.ArrayList([]const u8) = .empty;
    errdefer values.deinit(a);
    if (urls) |array| {
        const count = send(usize, array, "count", .{});
        try values.ensureTotalCapacity(a, count);
        for (0..count) |i| {
            const url = send(Id, array, "objectAtIndex:", .{i});
            const str = n.get(url, "absoluteString") orelse continue;
            values.appendAssumeCapacity(n.utf8(str));
        }
    }
    return values.toOwnedSlice(a);
}

fn directoryUrl(a: Allocator, path: []const u8) !?Id {
    if (std.mem.findScalar(u8, path, 0) != null) return null;
    const bytes = try a.dupeSentinel(u8, path, 0);
    defer a.free(bytes);
    return send(?Id, n.class("NSURL"), "fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:", .{ bytes.ptr, n.boolean(true), n.nil });
}

fn filePath(url: ?Id) ?[]const u8 {
    const obj = url orelse return null;
    if (!n.objc.flag(obj, "isFileURL", .{})) return null;
    const path = send(?[*:0]const u8, obj, "fileSystemRepresentation", .{}) orelse return null;
    return std.mem.span(path);
}

/// On Sequoia the save panel may append a prefix of the existing extension.
/// Apply the upstream workaround only to names with exactly two dots.
fn correctedPath(path: []const u8, major: isize) []const u8 {
    if (major < 15) return path;
    const file = std.Io.Dir.path.basename(path);
    var it = std.mem.splitScalar(u8, file, '.');
    _ = it.next();
    const second = it.next() orelse return path;
    const third = it.next() orelse return path;
    if (it.next() != null or !std.mem.startsWith(u8, second, third)) return path;
    return path[0 .. path.len - third.len - 1];
}

fn readFiles(comptime p: type, a: Allocator, urls: ?Id) !p.Paths {
    var paths: std.ArrayList(p.Path) = .empty;
    errdefer {
        for (paths.items) |*path| path.deinit();
        paths.deinit(a);
    }
    if (urls) |array| {
        const count = send(usize, array, "count", .{});
        try paths.ensureTotalCapacity(a, count);
        for (0..count) |i| {
            const path = filePath(send(?Id, array, "objectAtIndex:", .{i})) orelse continue;
            paths.appendAssumeCapacity(try .init(a, path));
        }
    }
    return .{ .allocator = a, .items = try paths.toOwnedSlice(a) };
}

/// The main queue owns the copied options until AppKit takes over. No
/// completion ever reaches back into MacPlatform or a caller's stack.
pub fn Panel(comptime p: type, comptime save: bool) type {
    return struct {
        const Self = @This();
        const Task = if (save) p.NewPathTask else p.PathsTask;
        const R = Reply(Task.Output);
        const Handler = Block(R, .panel, done);
        sender: *R,
        options: t.PathPromptOptions,
        suggested: ?[]u8,

        pub fn start(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, options: t.PathPromptOptions, suggested: ?[]const u8) Task {
            return schedule(a, io, fg, options, suggested) catch |err| .ready(.{ .failure = err });
        }

        fn schedule(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, options: t.PathPromptOptions, suggested: ?[]const u8) !Task {
            const ctx = try a.create(Self);
            errdefer a.destroy(ctx);
            var copy = try options.clone(a);
            errdefer copy.deinit(a);
            const name = if (suggested) |s| try a.dupe(u8, s) else null;
            errdefer if (name) |s| a.free(s);
            const pair = try R.init(a, io, fg);
            ctx.* = .{ .sender = pair.sender, .options = copy, .suggested = name };
            n.dispatchMain(ctx, begin);
            return pair.task;
        }

        fn begin(raw: ?Id) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            const a = self.sender.allocator;
            defer a.destroy(self);
            defer self.sender.release();
            defer self.options.deinit(a);
            defer if (self.suggested) |s| a.free(s);
            const pool = n.Pool.init();
            defer pool.deinit();
            self.present(a) catch |err| self.sender.complete(.{ .failure = err });
        }

        fn present(self: *Self, a: Allocator) !void {
            const raw = if (save) n.get(n.class("NSSavePanel"), "savePanel") else n.get(n.class("NSOpenPanel"), "openPanel");
            try self.configure(a, raw);
        }

        fn configure(self: *Self, a: Allocator, raw: ?Id) !void {
            // AppKit has returned nil here even on SDKs declaring nonnull.
            const panel = raw orelse return if (save) error.SaveDialogUnavailable else error.OpenDialogUnavailable;
            const options = self.options;
            const url = if (options.starting_directory) |path| try directoryUrl(a, path) else null;
            if (save or url != null) send(void, panel, "setDirectoryURL:", .{url});
            if (save) {
                if (self.suggested) |name| send(void, panel, "setNameFieldStringValue:", .{try n.string(name)});
            } else {
                send(void, panel, "setCanChooseDirectories:", .{n.boolean(options.directories)});
                send(void, panel, "setCanChooseFiles:", .{n.boolean(options.files)});
                send(void, panel, "setAllowsMultipleSelection:", .{n.boolean(options.multiple)});
                send(void, panel, "setCanCreateDirectories:", .{n.boolean(true)});
                send(void, panel, "setResolvesAliases:", .{n.boolean(false)});
                if (options.prompt) |prompt| send(void, panel, "setPrompt:", .{try n.string(prompt.asStr())});
            }
            const block = Handler{ .state = self.sender, .object = panel };
            send(void, panel, "beginWithCompletionHandler:", .{&block});
        }

        fn done(sender: *R, panel: Id, response: isize) void {
            if (response != 1) return sender.complete(.{ .success = null });
            const selection = n.get(panel, if (save) "URL" else "URLs");
            sender.complete(accepted(sender.allocator, selection, if (save) n.osVersion().major else 0) catch |err| .{ .failure = err });
        }

        fn accepted(a: Allocator, selection: ?Id, major: isize) !Task.Output {
            if (save) {
                const path = filePath(selection) orelse return .{ .success = null };
                return .{ .success = try p.Path.init(a, correctedPath(path, major)) };
            }
            return .{ .success = try readFiles(p, a, selection) };
        }
    };
}

fn bundle() !Id {
    return n.get(n.class("NSBundle"), "mainBundle") orelse error.MissingBundle;
}

pub fn appPath(a: Allocator) ![]u8 {
    const pool = n.Pool.init();
    defer pool.deinit();
    const path = n.get(try bundle(), "bundlePath") orelse return error.MissingBundlePath;
    return a.dupe(u8, n.utf8(path));
}

pub fn auxiliary(a: Allocator, name: []const u8) ![]u8 {
    const pool = n.Pool.init();
    defer pool.deinit();
    const url = send(?Id, try bundle(), "URLForAuxiliaryExecutable:", .{try n.string(name)}) orelse return error.ResourceNotFound;
    return a.dupe(u8, filePath(url) orelse return error.NotFileUrl);
}

pub fn openUrl(url: []const u8) !void {
    const pool = n.Pool.init();
    defer pool.deinit();
    const value = send(?Id, n.class("NSURL"), "URLWithString:", .{try n.string(url)}) orelse return error.InvalidUrl;
    if (!n.objc.flag(n.workspace(), "openURL:", .{value})) return error.OpenUrlFailed;
}

pub fn addRecent(path: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(path)) return;
    const pool = n.Pool.init();
    defer pool.deinit();
    const url = send(Id, n.class("NSURL"), "fileURLWithPath:", .{try n.string(path)});
    const controller = send(Id, n.class("NSDocumentController"), "sharedDocumentController", .{});
    send(void, controller, "noteNewRecentDocumentURL:", .{url});
}

const Registration = Reply(anyerror!void);
fn registered(sender: *Registration, err: ?Id) void {
    if (err) |failure| {
        std.log.warn("URL scheme registration failed ({s})", .{n.utf8(n.get(failure, "localizedDescription"))});
        sender.complete(error.RegistrationFailed);
    } else sender.complete({});
}

pub fn registerScheme(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, scheme: []const u8) !executor.Task(anyerror!void) {
    const pool = n.Pool.init();
    defer pool.deinit();
    if (n.osVersion().major < 12) return error.RequiresMonterey;
    const identifier = n.get(try bundle(), "bundleIdentifier") orelse return error.NotBundled;
    const workspace = n.workspace();
    const app = send(?Id, workspace, "URLForApplicationWithBundleIdentifier:", .{identifier}) orelse return error.AppNotInstalled;
    const name = try n.string(scheme);
    const pair = try Registration.init(a, io, fg);
    defer pair.sender.release();
    const block = Block(Registration, .registration, registered){ .state = pair.sender };
    send(void, workspace, "setDefaultApplicationAtURL:toOpenURLsWithScheme:completionHandler:", .{ app, name, &block });
    return pair.task;
}

pub const WorkspaceAction = enum { reveal, open };
const Work = struct {
    pub const Output = void;
    allocator: Allocator,
    io: std.Io,
    path: []u8,
    action: WorkspaceAction,

    pub fn run(self: *Work) void {
        self.perform() catch |err| std.log.warn("workspace operation failed ({s})", .{@errorName(err)});
    }
    fn perform(self: *Work) !void {
        switch (self.action) {
            .reveal => {
                const pool = n.Pool.init();
                defer pool.deinit();
                const path = try n.string(if (std.unicode.utf8ValidateSlice(self.path)) self.path else "");
                _ = n.objc.flag(n.workspace(), "selectFile:inFileViewerRootedAtPath:", .{ path, try n.string("") });
            },
            .open => {
                var child = try std.process.spawn(self.io, .{ .argv = &.{ "/usr/bin/open", "--", self.path } });
                _ = try child.wait(self.io);
            },
        }
    }
    pub fn deinit(self: *Work) void {
        self.allocator.free(self.path);
    }
};

pub fn perform(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, action: WorkspaceAction, path: []const u8) !void {
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    const copy = try a.dupe(u8, path);
    errdefer a.free(copy);
    var task = try bg.spawnBlocking(Work{ .allocator = a, .io = io, .path = copy, .action = action });
    task.detach();
}

const script =
    \\while kill -0 "$0" 2>/dev/null; do sleep 0.1; done
    \\app_path="$1"
    \\shift
    \\if (( $# )); then
    \\    exec /usr/bin/open "$app_path" --args "$@"
    \\else
    \\    exec /usr/bin/open "$app_path"
    \\fi
;
extern fn getpid() c_int;

fn restartArgs(a: Allocator, pid: []const u8, binary: []const u8, args: []const []const u8) ![][]const u8 {
    const prefix = [_][]const u8{ "/bin/bash", "-c", script, pid, binary };
    const argv = try a.alloc([]const u8, args.len + prefix.len);
    errdefer a.free(argv);
    @memcpy(argv[0..prefix.len], &prefix);
    @memcpy(argv[prefix.len..], args);
    for (argv) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
    return argv;
}

/// The helper has a separate process group and reopens only after this
/// process exits. No path or user argument is interpolated into shell code.
pub fn restart(a: Allocator, io: std.Io, binary: ?[]const u8, arguments: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = binary orelse blk: {
        const dir = appPath(alloc) catch "";
        if (std.mem.eql(u8, std.Io.Dir.path.extension(dir), ".app")) break :blk dir;
        break :blk try std.process.executablePathAlloc(io, alloc);
    };
    var buf: [24]u8 = undefined;
    const pid = try std.fmt.bufPrint(&buf, "{d}", .{getpid()});
    const argv = try restartArgs(alloc, pid, path, arguments);
    _ = try std.process.spawn(io, .{ .argv = argv, .pgid = 0 });
}

test "Sequoia workaround is version and filename scoped" {
    for ([_][2][]const u8{
        .{ "/z.x/a.sql.s", "/z.x/a.sql" }, .{ "a.txtx.txt", "a.txtx" },
        .{ "foo.sql.x", "foo.sql.x" },     .{ "q.r.sql.s", "q.r.sql.s" },
        .{ "a.sql.", "a.sql" },            .{ ".foo.f", ".foo" },
        .{ "a.s.sql", "a.s.sql" },         .{ "a.sql", "a.sql" },
        .{ "/", "/" },                     .{ "/tmp/\xff.x.x", "/tmp/\xff.x" },
    }) |pair| {
        try testing.expectEqualStrings(pair[0], correctedPath(pair[0], 14));
        try testing.expectEqualStrings(pair[1], correctedPath(pair[0], 15));
        try testing.expectEqualStrings(pair[1], correctedPath(pair[0], 26));
    }
}

test "synthetic NSURL arrays preserve order, UTF-8, file URL filtering and nil" {
    const pool = n.Pool.init();
    defer pool.deinit();
    const a = testing.allocator;
    const remote = send(Id, n.class("NSURL"), "URLWithString:", .{try n.string("gpui://synthetic/a%20b")});
    const file = send(Id, n.class("NSURL"), "URLWithString:", .{try n.string("file:///synthetic/a%20b")});
    const array = try n.objc.array(&.{ remote, file });
    const values = try absoluteUrls(a, array);
    defer a.free(values);
    try testing.expectEqualStrings("gpui://synthetic/a%20b", values[0]);
    try testing.expectEqualStrings("file:///synthetic/a%20b", values[1]);
    try testing.expect(filePath(remote) == null and filePath(null) == null);
    try testing.expectEqualStrings("/synthetic/a b", filePath(file).?);
    try testing.expect(try directoryUrl(a, "a\x00b") == null);
    const empty = try absoluteUrls(a, null);
    defer a.free(empty);
    try testing.expectEqual(0, empty.len);
}

test "restart keeps arguments literal and rejects NUL before spawning" {
    const a = testing.allocator;
    const args = try restartArgs(a, "472", "/A B.app", &.{ "$(false)", "--foo", "" });
    defer a.free(args);
    try testing.expectEqualStrings("472", args[3]);
    try testing.expectEqualStrings("/A B.app", args[4]);
    try testing.expectEqualStrings("$(false)", args[5]);
    try testing.expectEqualStrings("", args[7]);
    try testing.expectError(error.InvalidArgument, restartArgs(a, "1", "a\x00b", &.{}));
}

/// Test against the portable module's actual Path, Paths and Outcome owners.
pub fn IntegrationTests(comptime p: type) type {
    return struct {
        const Open = Panel(p, false);
        const Save = Panel(p, true);

        fn selection(a: Allocator, array: Id, url: Id) !void {
            var open = try Open.accepted(a, array, 0);
            defer open.deinit();
            var saved = try Save.accepted(a, url, 15);
            defer saved.deinit();
            try testing.expectEqual(2, open.success.?.items.len);
            try testing.expectEqualStrings("/synthetic/a.sql.s", open.success.?.items[0].bytes);
            try testing.expectEqualStrings("/synthetic/second", open.success.?.items[1].bytes);
            try testing.expectEqualStrings("/synthetic/a.sql", saved.success.?.bytes);
        }

        test "dialog result paths own arbitrary bytes and unwind partial lists" {
            const pool = n.Pool.init();
            defer pool.deinit();
            const file = send(Id, n.class("NSURL"), "URLWithString:", .{try n.string("file:///synthetic/a.sql.s")});
            const other = send(Id, n.class("NSURL"), "URLWithString:", .{try n.string("file:///synthetic/second")});
            const remote = send(Id, n.class("NSURL"), "URLWithString:", .{try n.string("gpui://ignored/")});
            const array = try n.objc.array(&.{ file, remote, other });
            try testing.checkAllAllocationFailures(testing.allocator, selection, .{ array, file });
            var result = try Save.accepted(testing.allocator, remote, 15);
            defer result.deinit();
            try testing.expect(result.success == null);
            var empty = try Open.accepted(testing.allocator, null, 15);
            defer empty.deinit();
            try testing.expectEqual(0, empty.success.?.items.len);
        }

        test "nil panels, cancelled panels and scheduling failures are distinct" {
            const scheduler = @import("../scheduler.zig");
            const a = testing.allocator;
            var rt = try scheduler.TestRuntime.init(a, testing.io, .{});
            defer rt.deinit();
            const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
            defer fg.deinit();
            const options: t.PathPromptOptions = .{ .directories = true, .files = true, .multiple = true };
            inline for (.{ Open, Save }) |Type| {
                var pair = try Type.R.init(a, testing.io, fg);
                defer pair.task.deinit();
                var panel = Type{ .sender = pair.sender, .options = options, .suggested = null };
                try testing.expectError(if (Type == Open) error.OpenDialogUnavailable else error.SaveDialogUnavailable, panel.configure(a, null));
                Type.done(pair.sender, n.class("NSObject"), 0);
                pair.sender.release();
                try rt.scheduler().run();
                var result = pair.task.poll(.noop).ready;
                defer result.deinit();
                try testing.expect(result.success == null);
                var failure = Type.start(testing.failing_allocator, testing.io, fg, options, null);
                defer failure.deinit();
                try testing.expectEqual(error.OutOfMemory, failure.poll(.noop).ready.failure);
            }
        }
    };
}
