//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/destination_list.rs
//! and the argument quoting helper in platform.rs. Menu actions stay on the
//! foreground thread. Only immutable copies of names and paths cross to COM.
const std = @import("std");
const com = @import("com.zig");
const p = @import("../platform.zig");
const ex = @import("../executor.zig");
const Action = @import("../action.zig").Action;
const Allocator = std.mem.Allocator;
const Obj = com.Obj;
const wide = com.wide;
const t = std.testing;

fn empty(a: Allocator) p.JumpList {
    return .{ .allocator = a, .items = &.{} };
}

/// Always quote each path. Double backslash runs before closing quotes,
/// and emit an extra escape before every literal quote. Result is owned WTF-8.
pub fn encodeArguments(a: Allocator, args: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (args, 0..) |arg, i| {
        if (!std.unicode.wtf8ValidateSlice(arg)) return error.InvalidWtf8;
        if (i != 0) try out.append(a, ' ');
        try out.append(a, '"');
        var slashes: usize = 0;
        for (arg) |b| {
            if (b == '\\') {
                slashes += 1;
                continue;
            }
            if (b == 0) return error.PathContainsNul;
            try out.appendNTimes(a, '\\', if (b == '"') slashes * 2 + 1 else slashes);
            slashes = 0;
            try out.append(a, b);
        }
        try out.appendNTimes(a, '\\', slashes * 2);
        try out.append(a, '"');
    }
    return out.toOwnedSlice(a);
}

const Link = struct {
    arguments: []const u8,
    title: []const u8,
    description: []const u8,
    folder_icon: bool,

    fn task(a: Allocator, name: []const u8, index: usize) !Link {
        return .{
            .arguments = try std.fmt.allocPrint(a, "--dock-action {d}", .{index}),
            .title = name,
            .description = if (std.mem.eql(u8, name, "New Window")) "Opens a new window" else name,
            .folder_icon = false,
        };
    }
    fn folder(a: Allocator, paths: p.Paths.Input) !Link {
        const labels = try a.alloc([]const u8, paths.len);
        const descriptions = try a.alloc([]const u8, paths.len);
        for (paths, labels, descriptions) |path, *label, *description| {
            const text = try a.alloc(u8, path.len);
            try std.unicode.wtf8ToUtf8Lossy(text, path);
            var it = PathIterator.init(text);
            var component = it.last();
            while (component != null and std.mem.eql(u8, component.?.name, ".")) component = it.previous();
            const name = if (component) |last| last.name else "";
            label.* = if (name.len == 0 or std.mem.eql(u8, name, "..")) text else name;
            description.* = text;
        }
        return .{
            .arguments = try encodeArguments(a, paths),
            .title = try std.mem.join(a, ", ", labels),
            .description = try std.mem.join(a, "\n", descriptions),
            .folder_icon = true,
        };
    }
};

const PathIterator = std.fs.path.ComponentIterator(.windows, u8);
fn nextComponent(it: *PathIterator, first: bool) ?[]const u8 {
    while (it.next()) |component| {
        if (first or !std.mem.eql(u8, component.name, ".")) return component.name;
    }
    return null;
}
fn pathEql(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var left = PathIterator.init(a);
    var right = PathIterator.init(b);
    const lroot = left.root() orelse "";
    const rroot = right.root() orelse "";
    if (lroot.len != rroot.len) return false;
    for (lroot, rroot, 0..) |x, y, i| {
        if (x == y or ((x == '\\' or x == '/') and (y == '\\' or y == '/'))) continue;
        if (i == 0 and lroot.len >= 2 and lroot[1] == ':' and std.ascii.toUpper(x) == std.ascii.toUpper(y)) continue;
        return false;
    }
    var first = lroot.len == 0;
    while (true) {
        const l = nextComponent(&left, first);
        const r = nextComponent(&right, first);
        if (l == null or r == null) return l == null and r == null;
        if (!std.mem.eql(u8, l.?, r.?)) return false;
        first = false;
    }
}
fn removedContains(removed: p.JumpList, row: p.Paths.Input) bool {
    outer: for (removed.items) |entry| {
        if (row.len != entry.items.len) continue;
        for (row, entry.items) |path, original| if (!pathEql(path, original.bytes)) continue :outer;
        return true;
    }
    return false;
}

fn fill(a: Allocator, sink: anytype, rows: p.JumpList.Input, names: []const []const u8, removed: p.JumpList) !void {
    var folders: usize = 0;
    for (rows) |row| {
        if (removedContains(removed, row)) continue;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        try sink.add(try Link.folder(arena.allocator(), row));
        folders += 1;
    }
    if (folders != 0) sink.category() catch |err| switch (err) {
        error.AccessDenied => {}, // Recent items disabled. Windows still accepts user tasks.
        else => return err,
    };
    for (names, 0..) |name, i| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        try sink.add(try Link.task(arena.allocator(), name, i));
    }
    try sink.tasks();
    try sink.commit();
}

const Job = struct {
    a: Allocator,
    arena: std.heap.ArenaAllocator,
    rows: p.JumpList.Input,
    names: []const []const u8,
    pub const Output = p.JumpList;
    pub fn deinit(self: *Job) void {
        self.arena.deinit();
    }
    pub fn run(self: *Job) Output {
        if (!com.windows) return empty(self.a);
        return updateNative(self) catch |err| {
            std.log.warn("Jump list update failed ({s})", .{@errorName(err)});
            return empty(self.a);
        };
    }
};

/// Retain the last workspace rows across dock-only updates. update consumes
/// supplied rows, borrows menus, and returns the shell's removed workspaces.
pub const JumpList = struct {
    allocator: Allocator,
    actions: std.ArrayList(Action) = .empty,
    recent: p.JumpList,

    pub fn init(a: Allocator) JumpList {
        return .{ .allocator = a, .recent = empty(a) };
    }
    fn clearActions(self: *JumpList) void {
        for (self.actions.items) |action_value| action_value.deinit(self.allocator);
        self.actions.deinit(self.allocator);
    }
    pub fn deinit(self: *JumpList) void {
        self.clearActions();
        self.recent.deinit();
        self.* = undefined;
    }
    /// Return an independent action. Release with action.deinit(allocator).
    pub fn action(self: *const JumpList, index: usize) !?Action {
        if (index >= self.actions.items.len) return null;
        return try self.actions.items[index].clone(self.allocator);
    }

    fn snapshot(self: *JumpList, menus: []const p.types.MenuItem, entries: ?p.JumpList) !Job {
        const a = self.allocator;
        var next = entries;
        errdefer if (next) |*value| value.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const temp = arena.allocator();
        var actions: std.ArrayList(Action) = .empty;
        errdefer {
            for (actions.items) |value| value.deinit(a);
            actions.deinit(a);
        }
        try actions.ensureTotalCapacity(a, menus.len);
        const names = try temp.alloc([]const u8, menus.len);
        for (menus) |*item| switch (item.*) {
            .action => |*value| {
                names[actions.items.len] = try temp.dupe(u8, value.name.asStr());
                actions.appendAssumeCapacity(try value.action.clone(a));
            },
            else => std.log.debug("Windows dock menus support actions only", .{}),
        };
        const recent = next orelse self.recent;
        const rows = try temp.alloc(p.Paths.Input, recent.items.len);
        for (rows, recent.items) |*row, source| {
            const paths = try temp.alloc([]const u8, source.items.len);
            for (paths, source.items) |*path, original| path.* = try temp.dupe(u8, original.bytes);
            row.* = paths;
        }
        self.clearActions();
        self.actions = actions;
        if (next) |value| {
            self.recent.deinit();
            self.recent = value;
        }
        return .{ .a = a, .arena = arena, .rows = rows, .names = names[0..actions.items.len] };
    }

    pub fn update(self: *JumpList, bg: ex.BackgroundExecutor, menus: []const p.types.MenuItem, entries: ?p.JumpList) p.JumpListTask {
        var job = self.snapshot(menus, entries) catch return .ready(empty(self.allocator));
        return bg.spawnBlocking(job) catch {
            job.deinit();
            return .ready(empty(self.allocator));
        };
    }
};

const list_class = com.guid("77f10cf0-3db5-4966-b520-b7c54fd35ed6");
const list_iid = com.guid("6332debf-87b5-4670-90c0-5e57b408a49e");
const collection_class = com.guid("2d3468c1-36a7-43b6-ac24-d3f02fd9607a");
const collection_iid = com.guid("5632b1a4-e38a-400a-928a-d4cd63230295");
const array_iid = com.guid("92ca9dcd-5622-4bba-a805-5e9f541bd8c9");
const link_class = com.guid("00021401-0000-0000-c000-000000000046");
const link_iid = com.guid("000214f9-0000-0000-c000-000000000046");
const store_iid = com.guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99");
const Key = extern struct { fmtid: com.Guid, pid: u32 };
const title_key = Key{ .fmtid = com.guid("f29f85e0-4ff9-1068-ab91-08002b27b3d9"), .pid = 2 };
extern "kernel32" fn GetModuleFileNameW(?com.Handle, [*]u16, u32) callconv(com.abi) u32;

fn shellLink(a: Allocator, link: Link, exe: com.Wide) !*Obj {
    const result = try Obj.create(link_class, link_iid, 1);
    errdefer result.release();
    const args = try std.unicode.wtf8ToWtf16LeAllocZ(a, link.arguments);
    defer a.free(args);
    const description = try std.unicode.utf8ToUtf16LeAllocZ(a, link.description);
    defer a.free(description);
    const title = try std.unicode.utf8ToUtf16LeAllocZ(a, link.title);
    defer a.free(title);
    try result.call(20, .{exe});
    try result.call(11, .{args.ptr});
    try result.call(7, .{description.ptr});
    if (link.folder_icon) try result.call(17, .{ wide("explorer.exe"), @as(i32, 0) });
    const store = try result.query(store_iid);
    defer store.release();
    // VT_LPWSTR is borrowed through SetValue. IPropertyStore copies it.
    const value = com.Variant{ .kind = 31, .data = .{ .text = title.ptr } };
    try store.call(6, .{ &title_key, &value });
    try store.call(7, .{});
    return result;
}

fn parseDescription(a: Allocator, words: []const u16) !p.Paths {
    const text = try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf16Le(std.mem.sliceTo(words, 0))});
    defer a.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(a);
    while (it.next()) |name| try names.append(a, name);
    return p.Paths.init(a, names.items);
}

fn removedRows(a: Allocator, removed: *Obj) !p.JumpList {
    var count: u32 = 0;
    try removed.call(3, .{&count});
    const rows = try a.alloc(p.Paths, count);
    errdefer a.free(rows);
    var used: u32 = 0;
    errdefer for (rows[0..used]) |*row| row.deinit();
    while (used < count) : (used += 1) {
        const link = try removed.out(4, .{ used, &link_iid });
        defer link.release();
        var buf: [1024]u16 = @splat(0); // INFOTIPSIZE
        try link.call(6, .{ &buf, @as(i32, buf.len) });
        rows[used] = try parseDescription(a, &buf);
    }
    return .{ .allocator = a, .items = rows };
}

const Native = struct {
    a: Allocator,
    list: *Obj,
    folders: *Obj,
    commands: *Obj,
    exe: com.Wide,

    fn add(self: Native, link: Link) !void {
        const shell = try shellLink(self.a, link, self.exe);
        defer shell.release();
        const collection = if (link.folder_icon) self.folders else self.commands;
        try collection.call(5, .{shell}); // IObjectCollection::AddObject
    }
    fn category(self: Native) !void {
        var count: u32 = 0;
        self.folders.call(3, .{&count}) catch return;
        if (count != 0) try self.list.call(5, .{ wide("Recent Folders"), self.folders });
    }
    fn tasks(self: Native) !void {
        try self.list.call(7, .{self.commands});
    }
    fn commit(self: Native) !void {
        try self.list.call(8, .{});
    }
};

fn updateNative(job: *Job) !p.JumpList {
    const apartment = try com.Apartment.init(.mta);
    defer apartment.deinit();
    const list = try Obj.create(list_class, list_iid, 1);
    defer list.release();
    var slots: u32 = 0;
    const removed = try list.out(4, .{ &slots, &array_iid });
    defer removed.release();
    errdefer list.call(11, .{}) catch {}; // AbortList
    var rows = try removedRows(job.a, removed);
    errdefer rows.deinit();
    const folders = try Obj.create(collection_class, collection_iid, 1);
    defer folders.release();
    const tasks = try Obj.create(collection_class, collection_iid, 1);
    defer tasks.release();
    var buf: [32768]u16 = undefined;
    const n = GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return error.MissingExecutable;
    const sink = Native{ .a = job.a, .list = list, .folders = folders, .commands = tasks, .exe = buf[0..n :0] };
    try fill(job.a, sink, job.rows, job.names, rows);
    return rows;
}

test "jump list registry clones only actions and retains recent rows on dock changes" {
    try t.checkAllAllocationFailures(t.allocator, exerciseSnapshot, .{});
}
fn exerciseSnapshot(a: Allocator) !void {
    var state = JumpList.init(a);
    defer state.deinit();
    var menu = try p.types.MenuItem.initAction(a, "New Window", Action.unbind("fixture-action"));
    defer menu.deinit(a);
    const rows = try p.JumpList.init(a, &.{&.{"D:\\"}});
    var job = try state.snapshot(&.{ .separator, menu }, rows);
    defer job.deinit();
    try t.expectEqual(1, job.names.len);
    try t.expectEqualStrings("New Window", job.names[0]);
    try t.expect(try state.action(1) == null);
    const action = (try state.action(0)).?;
    defer action.deinit(a);
    var dock = try state.snapshot(&.{}, null);
    defer dock.deinit();
    try t.expectEqualStrings("fixture-action", action.unbindTarget().?);
    try t.expectEqualStrings("D:\\", dock.rows[0][0]);
    try t.expect(try state.action(0) == null);
}

test "jump list category policy denial keeps tasks, other errors abort before commit" {
    const Fake = struct {
        result: ?anyerror,
        stage: u8 = 0,
        fn add(self: *@This(), link: Link) !void {
            if (link.folder_icon) {
                try t.expectEqual(0, self.stage);
                try t.expectEqualStrings("\"C:\\my code\\project\" \"D:\\\\\"", link.arguments);
                try t.expectEqualStrings("project, D:\\", link.title);
                try t.expectEqualStrings("C:\\my code\\project\nD:\\", link.description);
                self.stage = 1;
            } else {
                try t.expectEqual(2, self.stage);
                try t.expectEqualStrings("--dock-action 0", link.arguments);
                try t.expectEqualStrings("Opens a new window", link.description);
                self.stage = 3;
            }
        }
        fn category(self: *@This()) !void {
            try t.expectEqual(1, self.stage);
            self.stage = 2;
            if (self.result) |err| return err;
        }
        fn tasks(self: *@This()) !void {
            try t.expectEqual(3, self.stage);
            self.stage = 4;
        }
        fn commit(self: *@This()) !void {
            try t.expectEqual(4, self.stage);
            self.stage = 5;
        }
    };
    var removed = try p.JumpList.init(t.allocator, &.{&.{"C:\\hidden"}});
    defer removed.deinit();
    for ([_]?anyerror{ null, error.AccessDenied, error.Other }) |result| {
        var fake = Fake{ .result = result };
        const status = fill(t.allocator, &fake, &.{ &.{"C:/hidden/"}, &.{ "C:\\my code\\project", "D:\\" } }, &.{"New Window"}, removed);
        if (result != null and result.? == error.Other) {
            try t.expectError(error.Other, status);
            try t.expectEqual(2, fake.stage);
        } else {
            try status;
            try t.expectEqual(5, fake.stage);
        }
    }
}
test "jump list removed descriptions use lossy UTF-16 and retain empty components" {
    var paths = try parseDescription(t.allocator, &.{ 'a', '\n', 0xd800, '\n', 0, 'x' });
    defer paths.deinit();
    try t.expectEqual(3, paths.items.len);
    try t.expectEqualStrings("�", paths.items[1].bytes);
    try t.expectEqualStrings("", paths.items[2].bytes);
}

extern "shell32" fn CommandLineToArgvW(com.Wide, *i32) callconv(com.abi) ?[*][*:0]u16;
extern "kernel32" fn LocalFree(com.Handle) callconv(com.abi) ?com.Handle;
test "Windows in-memory shell links round trip quoted roots, shares, unicode and literal quotes" {
    if (!com.windows) return error.SkipZigTest;
    const apartment = try com.Apartment.init(.mta);
    defer apartment.deinit();
    const a = t.allocator;
    const args = [_][]const u8{ "D:\\", "\\\\server\\share\\", "C:\\my code\\雪", "a\\\"b", "" };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const link = try Link.folder(arena.allocator(), &args);
    const obj = try shellLink(a, link, wide("C:\\Windows\\explorer.exe"));
    defer obj.release();
    var buf: [1024]u16 = @splat(0);
    const prefix = wide("app.exe ");
    @memcpy(buf[0..prefix.len], prefix);
    try obj.call(10, .{ buf[prefix.len..].ptr, @as(i32, buf.len - prefix.len) });
    var count: i32 = 0;
    const parsed = CommandLineToArgvW(buf[0..std.mem.findScalar(u16, &buf, 0).? :0], &count) orelse return error.BadCommandLine;
    defer _ = LocalFree(@ptrCast(parsed));
    try t.expectEqual(@as(i32, args.len + 1), count);
    for (args, 1..) |arg, i| {
        const value = try std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(parsed[i]));
        defer a.free(value);
        try t.expectEqualStrings(arg, value);
    }
}

test "Windows argv quoting preserves arbitrary slash runs around delimiters" {
    const a = t.allocator;
    var random = std.Random.DefaultPrng.init(0xdb0441);
    const alphabet = "a \\\"\\\tb";
    var inputs: [5][64]u8 = undefined;
    var args: [5][]const u8 = undefined;
    for (0..300) |_| {
        for (&inputs, &args) |*buf, *arg| {
            const len = random.random().uintLessThan(usize, buf.len);
            for (buf[0..len]) |*ch| ch.* = alphabet[random.random().uintLessThan(usize, alphabet.len)];
            arg.* = buf[0..len];
        }
        const encoded = try encodeArguments(a, &args);
        defer a.free(encoded);
        var i: usize = 0;
        for (args, 0..) |expected, idx| {
            if (idx > 0) {
                try t.expectEqual(' ', encoded[i]);
                i += 1;
            }
            try t.expectEqual('"', encoded[i]);
            i += 1;
            var decoded: std.ArrayList(u8) = .empty;
            defer decoded.deinit(a);
            while (i < encoded.len) {
                const start = i;
                while (i < encoded.len and encoded[i] == '\\') i += 1;
                const n = i - start;
                try t.expect(i < encoded.len);
                const next = encoded[i];
                i += 1;
                try decoded.appendNTimes(a, '\\', if (next == '"') n / 2 else n);
                if (next == '"' and n % 2 == 0) break;
                try decoded.append(a, next);
            }
            try t.expectEqualStrings(expected, decoded.items);
        }
        try t.expectEqual(encoded.len, i);
    }
}
