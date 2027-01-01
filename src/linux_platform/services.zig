//! Zig rewrite under Apache-2.0 of the launcher, file chooser and activity
//! guard in crates/gpui_platform_linux/src/linux/platform.rs.
//! D-Bus round trips and process waits run on blocking workers. Each portal
//! request subscribes before sending and verifies both sender and object path.
const std = @import("std");
const builtin = @import("builtin");
const unix = @import("unix.zig");
const p = @import("../platform.zig");
const t = p.types;
const s = @import("../scheduler.zig");
const Common = @import("common.zig").LinuxCommon;
const Environment = @import("display_connection.zig").Environment;
const native = @import("native.zig");
const db = @import("bus.zig");
const portal = @import("xdg_desktop_portal.zig");
const Allocator = std.mem.Allocator;
const request_interface = "org.freedesktop.portal.Request";
const match = "type='signal',sender='org.freedesktop.portal.Desktop',interface='org.freedesktop.portal.Request',member='Response'";

fn requestPath(reply: db.Message) ![:0]const u8 {
    var args = reply.reader();
    return std.mem.span(try args.basic('o', [*:0]const u8));
}
fn closeRequest(bus: *db.Bus, path: [:0]const u8) void {
    const close = bus.method(.{ .name = portal.name, .path = path, .interface = request_interface }, "Close") catch return;
    defer close.deinit();
    bus.send(close) catch {};
}
fn response(common: *Common, bus: *db.Bus, reply: db.Message, deadline: ?s.Instant) !?db.Message {
    const path = try requestPath(reply);
    errdefer closeRequest(bus, path);
    while (!common.closing.load(.acquire)) {
        if (deadline) |end| if (s.Instant.now(common.io, .awake).nanoseconds >= end.nanoseconds) return error.Timeout;
        const msg = try bus.next(100) orelse continue;
        var keep = false;
        defer if (!keep) msg.deinit();
        if (msg.lostOwner(portal.name, reply.sender())) return error.RequestAbandoned;
        if (!msg.signal(request_interface, "Response") or !std.mem.eql(u8, path, msg.path()) or !std.mem.eql(u8, reply.sender(), msg.sender())) continue;
        var args = msg.reader();
        if (try args.basic('u', u32) != 0) return null;
        keep = true;
        return msg;
    }
    return error.RequestAbandoned;
}

/// Returned bytes live in the caller's arena. Remote file authorities and
/// non-file URLs do not represent paths on the local Linux filesystem.
pub fn filePath(arena: Allocator, uri: []const u8) !?[]const u8 {
    // Unlike drag sources, the portal must return an absolute file URL.
    if (!std.ascii.startsWithIgnoreCase(uri, "file:/")) return null;
    return @import("file_uri.zig").filePath(try arena.dupe(u8, uri));
}

pub fn startingDirectory(a: Allocator, io: std.Io, dir: ?[]const u8) !?[:0]u8 {
    const path = dir orelse return null;
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return null;
    const cwd = std.Io.Dir.cwd();
    const handle = cwd.openDir(io, path, .{ .iterate = true }) catch return null;
    defer handle.close(io);
    if (std.fs.path.isAbsolute(path)) return try a.dupeSentinel(u8, path, 0);
    const current = std.process.currentPathAlloc(io, a) catch return null;
    defer a.free(current);
    if (std.mem.eql(u8, path, ".")) return try a.dupeSentinel(u8, current, 0);
    // Retain .. components since they may follow a symbolic link.
    return try std.fs.path.joinZ(a, &.{ current, path });
}

fn Picker(comptime save: bool) type {
    return struct {
        const Self = @This();
        const Value = if (save) ?p.Path else ?p.Paths;
        pub const Output = p.Outcome(Value);
        common: *Common,
        parent: [:0]u8,
        directory: ?[]u8 = null,
        label: ?[:0]u8 = null,
        multiple: bool = false,
        directories: bool = false,

        pub fn deinit(self: *Self) void {
            const a = self.common.allocator;
            a.free(self.parent);
            if (self.directory) |d| a.free(d);
            if (self.label) |l| a.free(l);
        }
        pub fn run(self: *Self) Output {
            return .{ .success = self.choose() catch |err| return .{ .failure = err } };
        }
        fn choose(self: *Self) !Value {
            const a = self.common.allocator;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const temp = arena.allocator();
            const folder: ?[:0]u8 = if (save) try native.string(temp, self.directory.?) else try startingDirectory(temp, self.common.io, self.directory);
            var bus = try db.Bus.init(false);
            defer bus.deinit();
            try bus.subscribe(match);
            try bus.watchOwner(portal.name);
            const method = try bus.method(portal.service("FileChooser"), if (save) "SaveFile" else "OpenFile");
            defer method.deinit();
            var args = method.writer();
            try args.string(self.parent);
            try args.string(if (save) "Save File" else if (self.directories) "Open Folder" else "Open File");
            var opts = try args.open('a', "{sv}");
            try opts.option("modal", .{ .boolean = true });
            if (folder) |f| try opts.option("current_folder", .{ .bytes = f });
            if (self.label) |l| try opts.option(if (save) "current_name" else "accept_label", .{ .text = l });
            if (!save) {
                try opts.option("multiple", .{ .boolean = self.multiple });
                try opts.option("directory", .{ .boolean = self.directories });
            }
            try args.close(&opts);
            const reply = try bus.call(method, 5000);
            defer reply.deinit();
            const answer = try response(self.common, &bus, reply, null) orelse return null;
            defer answer.deinit();
            var r = answer.reader();
            _ = try r.basic('u', u32);
            var dict = try r.child('a');
            while (dict.kind() != 0) {
                var entry = try dict.child('e');
                if (!std.mem.eql(u8, try entry.string(), "uris")) continue;
                var value = try entry.value();
                var uris = try value.child('a');
                var paths: std.ArrayList([]const u8) = .empty;
                while (uris.kind() != 0) {
                    const path = try filePath(temp, try uris.string());
                    if (save) return try p.Path.init(a, path orelse return null);
                    if (path) |bytes| try paths.append(temp, bytes);
                }
                if (save) return null;
                return try p.Paths.init(a, paths.items);
            }
            return error.InvalidBusMessage;
        }
    };
}
pub fn openFiles(common: *Common, parent: ?[]const u8, options: t.PathPromptOptions) !p.PathsTask {
    const a = common.allocator;
    var job = Picker(false){ .common = common, .parent = try native.string(a, parent orelse ""), .directories = options.directories, .multiple = options.multiple };
    errdefer job.deinit();
    if (options.starting_directory) |dir| job.directory = try a.dupe(u8, dir);
    if (options.prompt) |label| job.label = try native.string(a, label.asStr());
    const bg = common.foreground_executor.backgroundExecutor();
    defer bg.deinit();
    return bg.spawnBlocking(job);
}
pub fn saveFile(common: *Common, parent: ?[]const u8, directory: []const u8, name: ?[]const u8) !p.NewPathTask {
    const a = common.allocator;
    var job = Picker(true){ .common = common, .parent = try native.string(a, parent orelse "") };
    errdefer job.deinit();
    job.directory = try a.dupe(u8, directory);
    if (name) |label| job.label = try native.string(a, label);
    const bg = common.foreground_executor.backgroundExecutor();
    defer bg.deinit();
    return bg.spawnBlocking(job);
}

const Inhibition = struct {
    allocator: Allocator,
    background: @import("../executor.zig").BackgroundExecutor,
    bus: db.Bus,
    path: [:0]u8,
    fn release(ptr: *anyopaque) void {
        const self: *Inhibition = @ptrCast(@alignCast(ptr));
        const bg = self.background;
        defer bg.deinit();
        var task = bg.spawnBlocking(Release{ .guard = self }) catch return self.close();
        task.detach();
    }
    const Release = struct {
        guard: ?*Inhibition,
        pub const Output = void;
        pub fn run(self: *Release) void {
            self.deinit();
        }
        pub fn deinit(self: *Release) void {
            const guard = self.guard orelse return;
            self.guard = null;
            guard.close();
        }
    };
    fn close(self: *Inhibition) void {
        closeRequest(&self.bus, self.path);
        self.bus.deinit();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }
};
const Acquire = struct {
    pub const Output = p.Outcome(t.ActivityGuard);
    common: *Common,
    background: @import("../executor.zig").BackgroundExecutor,
    reason: [:0]u8,
    deadline: s.Instant,
    pub fn deinit(self: *Acquire) void {
        self.background.deinit();
        self.common.allocator.free(self.reason);
    }
    pub fn run(self: *Acquire) Output {
        return .{ .success = self.acquire() catch |err| return .{ .failure = err } };
    }
    fn acquire(self: *Acquire) !t.ActivityGuard {
        const a = self.common.allocator;
        const guard = try a.create(Inhibition);
        errdefer a.destroy(guard);
        guard.bus = try db.Bus.init(false);
        const bus = &guard.bus;
        errdefer bus.deinit();
        try bus.subscribe(match);
        try bus.watchOwner(portal.name);
        const method = try bus.method(portal.service("Inhibit"), "Inhibit");
        defer method.deinit();
        var args = method.writer();
        try args.string("");
        try args.basic('u', @as(u32, 4)); // SUSPEND
        var opts = try args.open('a', "{sv}");
        try opts.option("reason", .{ .text = self.reason });
        try args.close(&opts);
        const reply = try bus.call(method, 10000);
        defer reply.deinit();
        const answer = try response(self.common, bus, reply, self.deadline) orelse return error.InhibitionRejected;
        defer answer.deinit();
        const path = try requestPath(reply);
        errdefer closeRequest(bus, path);
        guard.allocator = a;
        guard.path = try a.dupeSentinel(u8, path, 0);
        guard.background = self.background.clone();
        return .init(guard, Inhibition.release);
    }
};

/// A timeout also covers acquisition of the bus connection. Cancelling a
/// started blocking task destroys any late Outcome and releases its guard.
const AwaitGuard = struct {
    pub const Output = Acquire.Output;
    task: p.ActivityTask,
    timer: s.Timer,
    pub fn poll(self: *AwaitGuard, w: s.Waker) s.Poll(Output) {
        switch (self.task.poll(w)) {
            .pending => {},
            .cancelled => return .{ .ready = .{ .failure = error.RequestAbandoned } },
            .failed => |err| return .{ .ready = .{ .failure = err } },
            .ready => |result| return .{ .ready = result },
        }
        return if (self.timer.poll(w) == .ready) .{ .ready = .{ .failure = error.Timeout } } else .pending;
    }
    pub fn deinit(self: *AwaitGuard) void {
        self.task.deinit();
        self.timer.deinit();
    }
};
pub fn inhibit(common: *Common, reason: []const u8) !p.ActivityTask {
    const bg = common.foreground_executor.backgroundExecutor();
    defer bg.deinit();
    const duration = std.Io.Duration.fromSeconds(10);
    var timer = try bg.timer(duration);
    errdefer timer.deinit();
    const reason_copy = try native.string(common.allocator, reason);
    var job = Acquire{ .common = common, .reason = reason_copy, .background = bg.clone(), .deadline = .{ .nanoseconds = bg.now().nanoseconds +| duration.nanoseconds } };
    var task = bg.spawnBlocking(job) catch |err| {
        job.deinit();
        return err;
    };
    errdefer task.deinit();
    return bg.spawn(AwaitGuard{ .task = task, .timer = timer });
}

pub const OpenKind = enum { uri, reveal, system };
extern "c" var environ: [*:null]const ?[*:0]const u8;

fn childEnvironment(a: Allocator, environment: ?Environment, token: ?[]const u8) !?std.process.Environ.Map {
    if (environment == null and token == null) return null;
    if (!unix.desktop or !builtin.link_libc) return error.DynamicLibcRequired;
    const block: std.process.Environ = .{ .block = .{ .slice = std.mem.span(environ) } };
    var map = try block.createMap(a);
    errdefer map.deinit();
    if (environment) |e| try e.applyTo(&map);
    if (token) |value| try map.put("XDG_ACTIVATION_TOKEN", value);
    return map;
}

/// An xdg-open handler can exec the selected application directly. A
/// dispatcher worker must not keep shutdown waiting for that app to exit.
/// Only the PID transfers to the reaper. No allocator, Io or platform
/// references may survive the blocking job.
const Launcher = struct {
    pid: std.posix.pid_t,
    io: std.Io,

    fn status(pid: std.posix.pid_t, flags: u32) !?bool {
        const sys = unix.system;
        var raw: i32 = undefined;
        while (true) {
            const result = sys.waitpid(pid, &raw, @intCast(flags));
            switch (sys.errno(result)) {
                .INTR => continue,
                .SUCCESS => {
                    if (result == 0) return null;
                    const code: u32 = @bitCast(raw);
                    return sys.W.IFEXITED(code) and sys.W.EXITSTATUS(code) == 0;
                },
                .CHILD => return error.NoChild,
                else => return error.WaitFailed,
            }
        }
    }
    fn reap(pid: std.posix.pid_t) void {
        _ = status(pid, 0) catch return;
    }
    fn detach(self: Launcher) void {
        const thread = std.Thread.spawn(.{}, reap, .{self.pid}) catch {
            std.log.warn("could not start desktop launcher reaper", .{});
            return;
        };
        thread.detach();
    }
    fn poll(self: Launcher) !?bool {
        return status(self.pid, unix.system.W.NOHANG);
    }
    fn pause(self: Launcher) !void {
        try self.io.sleep(.fromMilliseconds(50), .awake);
    }
};

fn waitForLauncher(closing: *const std.atomic.Value(bool), launcher: anytype) !bool {
    while (!closing.load(.acquire)) {
        if (try launcher.poll()) |success| return success;
        launcher.pause() catch break;
    }
    launcher.detach();
    return error.Canceled;
}

const Open = struct {
    pub const Output = void;
    common: *Common,
    kind: OpenKind,
    target: [:0]u8,
    environment: ?Environment = null,
    token: ?[:0]u8 = null,
    pub fn deinit(self: *Open) void {
        const a = self.common.allocator;
        a.free(self.target);
        if (self.environment) |*e| e.deinit(a);
        if (self.token) |token| a.free(token);
    }
    pub fn run(self: *Open) void {
        self.launch() catch |err| {
            if (err != error.Canceled) std.log.warn("desktop launcher failed ({t})", .{err});
        };
    }
    fn commands(self: *Open, target: []const u8) !bool {
        var map = try childEnvironment(self.common.allocator, self.environment, self.token);
        defer if (map) |*m| m.deinit();
        const commands_list = [_][]const []const u8{
            &.{ "xdg-open", target }, &.{ "gio", "open", target }, &.{ "gnome-open", target }, &.{ "kde-open", target },
        };
        for (commands_list) |argv| {
            if (self.common.closing.load(.acquire)) return error.Canceled;
            var child = std.process.spawn(self.common.io, .{ .argv = argv, .environ_map = if (map) |*m| m else null }) catch {
                if (self.kind == .system) return false;
                continue;
            };
            // All standard streams are inherited, leaving just the PID.
            const success = if (unix.desktop)
                try waitForLauncher(&self.common.closing, Launcher{ .pid = child.id.?, .io = self.common.io })
            else
                (try child.wait(self.common.io)).success();
            if (success) return true;
            if (self.kind == .system) return false;
        }
        return false;
    }
    fn portalOpen(self: *Open, fd: ?i32) !void {
        var bus = try db.Bus.init(false);
        defer bus.deinit();
        try bus.subscribe(match);
        try bus.watchOwner(portal.name);
        const req = try bus.method(portal.service("OpenURI"), if (fd == null) "OpenURI" else "OpenDirectory");
        defer req.deinit();
        var args = req.writer();
        try args.string("");
        if (fd) |file| try args.basic('h', file) else try args.string(self.target);
        var opts = try args.open('a', "{sv}");
        if (self.token) |token| try opts.option("activation_token", .{ .text = token });
        try args.close(&opts);
        const reply = try bus.call(req, 5000);
        defer reply.deinit();
        // The request is tied to this unique bus name. Closing the private
        // connection at the method reply can cancel OpenDirectory before
        // the portal has handed the descriptor to the file manager.
        if (try response(self.common, &bus, reply, null)) |answer| answer.deinit();
    }
    fn launch(self: *Open) !void {
        switch (self.kind) {
            .system => if (!try self.commands(self.target)) return error.LaunchFailed,
            .uri => if (!try self.commands(self.target)) try self.portalOpen(null),
            .reveal => {
                const io = self.common.io;
                const file = try std.Io.Dir.cwd().openFile(io, self.target, .{ .allow_directory = true });
                defer file.close(io);
                self.portalOpen(file.handle) catch {
                    const path = if ((try file.stat(io)).kind == .directory) self.target else std.fs.path.dirname(self.target) orelse "";
                    if (!try self.commands(path)) return error.LaunchFailed;
                };
            },
        }
    }
};

test "linux launcher hands off a running app on shutdown and reaps completed commands once" {
    const Probe = struct {
        closing: std.atomic.Value(bool) = .init(false),
        result: ?bool = null,
        polls: usize = 0,
        handovers: usize = 0,
        fn poll(self: *@This()) !?bool {
            self.polls += 1;
            return self.result;
        }
        fn pause(self: *@This()) !void {
            self.closing.store(true, .release);
        }
        fn detach(self: *@This()) void {
            self.handovers += 1;
        }
    };
    var running = Probe{};
    try std.testing.expectError(error.Canceled, waitForLauncher(&running.closing, &running));
    try std.testing.expectEqual(1, running.polls);
    try std.testing.expectEqual(1, running.handovers);
    for ([_]bool{ true, false }) |ok| {
        var done = Probe{ .result = ok };
        try std.testing.expectEqual(ok, try waitForLauncher(&done.closing, &done));
        try std.testing.expectEqual(1, done.polls);
        try std.testing.expectEqual(0, done.handovers);
    }
}

/// Display clients with a fresh activation token may call this directly.
pub fn open(common: *Common, kind: OpenKind, target: []const u8, environment: ?Environment, token: ?[]const u8) !void {
    if (kind == .uri) {
        const uri = try std.Uri.parse(target);
        if (uri.scheme.len == 0 or !std.ascii.isAlphabetic(uri.scheme[0])) return error.InvalidUri;
    }
    const a = common.allocator;
    var job = Open{ .common = common, .kind = kind, .target = try native.string(a, target) };
    errdefer job.deinit();
    if (environment) |e| job.environment = try e.clone(a);
    if (token) |value| job.token = try native.string(a, value);
    const bg = common.foreground_executor.backgroundExecutor();
    defer bg.deinit();
    var task = try bg.spawnBlocking(job);
    task.detach();
}

pub fn restart(common: *Common, binary: ?[]const u8, arguments: []const []const u8) !void {
    if (!unix.desktop) return error.Unsupported;
    const script =
        \\while kill -0 "$0" 2>/dev/null; do sleep 0.1; done
        \\app_path="$1"
        \\shift
        \\exec "$app_path" "$@"
    ;
    var pid: [32]u8 = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = binary orelse buf[0..try std.process.executablePath(common.io, &buf)];
    const argv = try common.allocator.alloc([]const u8, 6 + arguments.len);
    defer common.allocator.free(argv);
    argv[0..6].* = .{ "/usr/bin/env", if (builtin.os.tag == .freebsd) "sh" else "bash", "-c", script, try std.fmt.bufPrint(&pid, "{d}", .{unix.system.getpid()}), path };
    @memcpy(argv[6..], arguments);
    for (argv) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.EmbeddedNul;
    // Intentionally orphan the new process group. It waits for this PID.
    _ = try std.process.spawn(common.io, .{ .argv = argv, .pgid = 0 });
}

test "linux portal file URLs preserve opaque path bytes and reject remote authorities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/a b/\xff", (try filePath(a, "file:///a%20b/%FF")).?);
    try std.testing.expectEqualStrings("/a#b", (try filePath(a, "file://localhost/a%23b?query")).?);
    try std.testing.expectEqualStrings("/x/%+1", (try filePath(a, "file:///x/%+1")).?);
    try std.testing.expectEqualStrings("/c", (try filePath(a, "file:///a%2fb/%2E./c#ignored")).?);
    try std.testing.expectEqualStrings("/dir/name", (try filePath(a, "FILE://%6cocalhost/dir/./name")).?);
    try std.testing.expect(try filePath(a, "file:///a%00b") == null);
    for ([_][]const u8{ "https://example.test/a", "file://server/a", "bad", "file:relative" }) |url| try std.testing.expect(try filePath(a, url) == null);
    try std.testing.expect(try startingDirectory(a, std.testing.io, "bad\x00path") == null);
    try std.testing.expect(try startingDirectory(a, std.testing.io, null) == null);
}

test "linux idle guard release and failed acquisition surface through task" {
    const Counter = struct {
        fn release(ptr: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(ptr));
            count.* += 1;
        }
    };
    var releases: usize = 0;
    var awaiter = AwaitGuard{ .task = .ready(.{ .success = .init(&releases, Counter.release) }), .timer = .{} };
    defer awaiter.deinit();
    var outcome = awaiter.poll(.noop).ready;
    var guard = try outcome.take();
    try std.testing.expectEqual(0, releases);
    guard.deinit();
    guard.deinit();
    try std.testing.expectEqual(1, releases);
    awaiter.task = .ready(.{ .failure = error.InhibitionRejected });
    try std.testing.expectEqual(error.InhibitionRejected, awaiter.poll(.noop).ready.failure);
}

test "linux timed-out idle request disposes a late guard, abandoned sender reports failure" {
    const Probe = struct {
        const Self = @This();
        started: std.Io.Event = .unset,
        finish: std.Io.Event = .unset,
        released: std.atomic.Value(usize) = .init(0),
        pub const Work = struct {
            pub const Output = Acquire.Output;
            probe: *Self,
            pub fn run(self: *Work) Output {
                self.probe.started.set(std.testing.io);
                self.probe.finish.waitUncancelable(std.testing.io);
                return .{ .success = .init(self.probe, release) };
            }
        };
        fn release(ptr: *anyopaque) void {
            const probe: *Self = @ptrCast(@alignCast(ptr));
            _ = probe.released.fetchAdd(1, .release);
        }
    };
    const d = try @import("dispatcher.zig").LinuxDispatcher.init(std.testing.allocator, std.testing.io, .{ .workers = 2 });
    defer d.deinit();
    const bg = try @import("../executor.zig").BackgroundExecutor.init(d.dispatcher());
    defer bg.deinit();
    var probe = Probe{};
    const deadline = try s.Timer.init(std.testing.allocator, std.testing.io);
    var waiter = AwaitGuard{ .task = try bg.spawnBlocking(Probe.Work{ .probe = &probe }), .timer = deadline.timer };
    defer probe.finish.set(std.testing.io);
    defer waiter.deinit();
    probe.started.waitUncancelable(std.testing.io);
    try std.testing.expect(waiter.poll(.noop) == .pending);
    deadline.sender.signal();
    try std.testing.expectEqual(error.Timeout, waiter.poll(.noop).ready.failure);
    waiter.task.deinit();
    probe.finish.set(std.testing.io);
    d.pool.runUntilIdle();
    try std.testing.expectEqual(1, probe.released.load(.acquire));
    const Abandoned = struct {
        pub const Output = Acquire.Output;
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(Output) {
            return .cancelled;
        }
    };
    waiter.task = try bg.spawn(Abandoned{});
    d.pool.runUntilIdle();
    try std.testing.expectEqual(error.RequestAbandoned, waiter.poll(.noop).ready.failure);
}

test "linux portal directory hint is an absolute readable local folder" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const actual = (try startingDirectory(a, io, ".")).?;
    defer a.free(actual);
    const expected = try std.process.currentPathAlloc(io, a);
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, actual);
    for ([_][]const u8{ "src/linux_platform.zig", "src/linux_platform.zig/missing", "bad\x00path" }) |name| {
        try std.testing.expect(try startingDirectory(a, io, name) == null);
    }
}
