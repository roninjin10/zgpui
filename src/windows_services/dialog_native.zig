//! Native STA operations for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_windows/src/dialog.rs. No HWND escapes a modal call.
const std = @import("std");
const p = @import("../platform.zig");
const com = @import("com.zig");
const Cancellation = @import("dialog.zig").Cancellation;
const Allocator = std.mem.Allocator;
const Obj = com.Obj;
const Wide = com.Wide;
const wide = com.wide;
const abi = com.abi;
const t = std.testing;

const TimerProc = *const fn (usize, u32, usize, u32) callconv(abi) void;
extern "user32" fn SetTimer(usize, usize, u32, TimerProc) callconv(abi) usize;
extern "user32" fn KillTimer(usize, usize) callconv(abi) i32;
extern "kernel32" fn GetCurrentThreadId() callconv(abi) u32;
extern "user32" fn EnumThreadWindows(u32, *const fn (usize, isize) callconv(abi) i32, isize) callconv(abi) i32;
extern "user32" fn GetClassNameW(usize, [*]u16, i32) callconv(abi) i32;
extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(abi) i32;
extern "shell32" fn SHGetSettings(*u32, u32) callconv(abi) void;
extern "shell32" fn SHCreateItemFromParsingName(Wide, ?*Obj, *const com.Guid, *?*Obj) callconv(abi) i32;
extern "kernel32" fn LoadLibraryW(Wide) callconv(abi) ?com.Handle;
extern "kernel32" fn GetProcAddress(com.Handle, [*:0]const u8) callconv(abi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(com.Handle) callconv(abi) i32;

threadlocal var current: ?*const Cancellation = null;

fn requested() bool {
    return if (current) |cancel| cancel.isRequested() else false;
}

fn closeDialog(hwnd: usize, _: isize) callconv(abi) i32 {
    var buf: [32]u16 = undefined;
    const n = GetClassNameW(hwnd, &buf, buf.len);
    if (n > 0 and std.mem.eql(u16, buf[0..@intCast(n)], wide("#32770")))
        _ = PostMessageW(hwnd, 0x10, 0, 0); // WM_CLOSE, including nested shell dialogs
    return 1;
}
fn tick(_: usize, _: u32, _: usize, _: u32) callconv(abi) void {
    if (requested()) _ = EnumThreadWindows(GetCurrentThreadId(), closeDialog, 0);
}

const Loop = struct {
    apartment: com.Apartment,
    timer: usize,
    hwnd: usize,
    fn init(cancel: *const Cancellation) !Loop {
        if (cancel.isRequested()) return error.DialogCancelled;
        const apartment = try com.Apartment.init(.sta);
        errdefer apartment.deinit();
        const interval = std.Io.Duration.fromMilliseconds(100);
        const id = SetTimer(0, 0, @intCast(interval.toMilliseconds()), tick);
        if (id == 0) return error.CancellationTimer;
        current = cancel;
        return .{ .apartment = apartment, .timer = id, .hwnd = if (cancel.owner) |o| o.hwnd else 0 };
    }
    fn deinit(self: Loop) void {
        current = null;
        _ = KillTimer(0, self.timer);
        self.apartment.deinit();
    }
};

// The SDK packs both structures at byte alignment (pshpack1.h).
const Button = extern struct {
    id: i32 align(1),
    text: Wide align(1),
};
const Callback = *const fn (usize, u32, usize, isize, isize) callconv(abi) i32;
const Config = extern struct {
    size: u32 align(1) = @sizeOf(Config),
    parent: usize align(1) = 0,
    instance: usize align(1) = 0,
    flags: u32 align(1) = 0x1000008,
    common: u32 align(1) = 0,
    title: Wide align(1),
    icon: usize align(1),
    message: Wide align(1),
    detail: ?Wide align(1),
    count: u32 align(1),
    buttons: [*]const Button align(1),
    default_button: i32 align(1) = 0,
    radio_count: u32 align(1) = 0,
    radios: usize align(1) = 0,
    default_radio: i32 align(1) = 0,
    verification: usize align(1) = 0,
    expanded: usize align(1) = 0,
    expanded_label: usize align(1) = 0,
    collapsed_label: usize align(1) = 0,
    footer_icon: usize align(1) = 0,
    footer: usize align(1) = 0,
    callback: Callback align(1) = taskCallback,
    has_cancel: isize align(1),
    width: u32 align(1) = 0,
};
const TaskDialogIndirect = *const fn (*const Config, *i32, ?*i32, ?*i32) callconv(abi) i32;
fn taskCallback(_: usize, event: u32, button: usize, _: isize, has_cancel: isize) callconv(abi) i32 {
    // S_FALSE vetoes Esc/X while still permitting an internal WM_CLOSE.
    return @intFromBool(event == 2 and button == 2 and has_cancel == 0 and !requested());
}

fn toWide(a: Allocator, str: []const u8) !Wide {
    return (try std.unicode.utf8ToUtf16LeAllocZ(a, str)).ptr;
}

pub const Prompt = struct {
    pub const Output = usize;
    arena: std.heap.ArenaAllocator,
    config: Config,

    pub fn init(a: Allocator, level: p.types.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const p.types.PromptButton) !Prompt {
        if (answers.len > std.math.maxInt(i32)) return error.TooManyButtons;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const temp = arena.allocator();
        const buttons = try temp.alloc(Button, answers.len);
        var has_cancel = false;
        for (buttons, answers, 0..) |*button, *answer, i| {
            has_cancel = has_cancel or answer.isCancel();
            button.* = .{
                .text = try toWide(temp, answer.label().asStr()),
                .id = switch (answer.*) {
                    .ok => 1,
                    .cancel => 2,
                    .other => -@as(i32, @intCast(i)) - 1,
                },
            };
        }
        // Finish allocating strings before moving the arena. A large label
        // or message can add a new block to its allocation list.
        const config = Config{
            .title = switch (level) {
                .info => wide("Info"),
                .warning => wide("Warning"),
                .critical => wide("Critical"),
            },
            .icon = switch (level) {
                .info => 0xfffd,
                .warning => 0xffff,
                .critical => 0xfffe,
            },
            .message = try toWide(temp, message),
            .detail = if (detail) |str| try toWide(temp, str) else null,
            .buttons = buttons.ptr,
            .count = @intCast(buttons.len),
            .has_cancel = @intFromBool(has_cancel),
        };
        return .{ .arena = arena, .config = config };
    }
    pub fn deinit(self: *Prompt) void {
        self.arena.deinit();
    }
    pub fn run(self: *Prompt, cancel: *const Cancellation) !usize {
        if (!com.windows) return error.UnsupportedPlatform;
        const loop = try Loop.init(cancel);
        defer loop.deinit();
        // Resolve lazily so a missing common-controls v6 manifest cannot
        // prevent the whole executable (including headless tests) starting.
        const module = LoadLibraryW(wide("comctl32.dll")) orelse return error.CommonControlsUnavailable;
        defer _ = FreeLibrary(module);
        const present: TaskDialogIndirect = @ptrCast(@alignCast(GetProcAddress(module, "TaskDialogIndirect") orelse return error.TaskDialogUnavailable));
        self.config.parent = loop.hwnd;
        var clicked: i32 = 0;
        if (requested()) return error.DialogCancelled;
        try com.check(present(&self.config, &clicked, null, null));
        for (self.config.buttons[0..self.config.count], 0..) |button, i| if (button.id == clicked) return i;
        return error.DialogCancelled;
    }
};

const item_iid = com.guid("43826d1e-e718-42ee-bc55-a1e261c37bfe");
const open_class = com.guid("dc1c5a9c-e88a-4dde-a5a1-60f82a20aef7");
const open_iid = com.guid("d57c7288-d4ad-4768-be02-9d969532d960");
const save_class = com.guid("c0b4e2f3-ba21-4773-8dba-335ec946eb8b");
const save_iid = com.guid("84bccd23-5fde-4cdb-aea4-af64b83d78ab");
const Filter = extern struct { name: Wide, spec: Wide };

// Zig's Windows realPathFileAlloc returns a DOS or UNC path without the
// verbatim prefix. Restore the prefix if ordinary Win32 parsing could
// reinterpret a component, as in canonicalize followed by dunce::simplified.
fn needsVerbatim(path: []const u8) bool {
    if (path.len < 3 or path[1] != ':' or path[2] != '\\') return false;
    if ((std.unicode.calcUtf16LeLen(path) catch return true) > 256) return true;
    var it = std.mem.tokenizeScalar(u8, path[3..], '\\');
    while (it.next()) |part| {
        if (part[part.len - 1] == ' ' or part[part.len - 1] == '.') return true;
        for (part) |ch| if (ch <= 31 or std.mem.findScalar(u8, "<>:\"/|?*", ch) != null) return true;
        const last_dot = std.mem.findScalarLast(u8, part, '.') orelse part.len;
        const stem = std.mem.trimEnd(u8, part[0..if (last_dot == 0) part.len else last_dot], ". ");
        for ([_][]const u8{ "AUX", "NUL", "PRN", "CON" }) |reserved|
            if (std.ascii.eqlIgnoreCase(stem, reserved)) return true;
        if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9' and
            (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) return true;
    }
    return false;
}

fn directoryName(a: Allocator, canonical: []const u8) ![:0]u16 {
    const unc = std.mem.startsWith(u8, canonical, "\\\\") and !std.mem.startsWith(u8, canonical, "\\\\?\\") and
        !std.mem.startsWith(u8, canonical, "\\\\.\\");
    const prefix: []const u16 = if (unc) wide("\\\\?\\UNC\\") else if (needsVerbatim(canonical)) wide("\\\\?\\") else &.{};
    const tail = if (unc) canonical[2..] else canonical;
    const n = try std.unicode.calcWtf16LeLen(tail);
    const words = try a.allocSentinel(u16, n + prefix.len, 0);
    errdefer a.free(words);
    @memcpy(words[0..prefix.len], prefix);
    _ = try std.unicode.wtf8ToWtf16Le(words[prefix.len..], tail);
    return words;
}

fn setFolder(a: Allocator, io: std.Io, dialog: *Obj, dir: []const u8, check_read: bool) !void {
    if (dir.len == 0 or std.mem.findScalar(u8, dir, 0) != null or !std.unicode.wtf8ValidateSlice(dir)) return;
    const cwd = std.Io.Dir.cwd();
    if (check_read) {
        var opened = cwd.openDir(io, dir, .{ .iterate = true }) catch return;
        opened.close(io);
    }
    const canonical = cwd.realPathFileAlloc(io, dir, a) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer a.free(canonical);
    const path = try directoryName(a, canonical);
    defer a.free(path);
    var item: ?*Obj = null;
    try com.check(SHCreateItemFromParsingName(path.ptr, null, &item_iid, &item));
    const folder = item orelse return error.MissingFolder;
    defer folder.release();
    dialog.call(12, .{folder}) catch |err| std.log.warn("SetFolder failed ({s})", .{@errorName(err)});
}

fn shellPath(a: Allocator, item: *Obj) !p.Path {
    var name: ?[*:0]u16 = null;
    try item.call(5, .{ @as(u32, 0x80058000), &name }); // SIGDN_FILESYSPATH
    const ptr = name orelse return error.MissingPath;
    defer com.CoTaskMemFree(@ptrCast(ptr));
    return .{ .allocator = a, .bytes = try std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(ptr)) };
}

fn show(dialog: *Obj, hwnd: usize) !bool {
    if (requested()) return error.DialogCancelled;
    dialog.call(3, .{hwnd}) catch |err| switch (err) {
        error.Cancelled => return false,
        else => return err,
    };
    return true;
}

fn flags(options: p.types.PathPromptOptions) u32 {
    var value: u32 = 0x1000;
    if (options.multiple) value |= 0x200;
    if (options.directories) value |= 0x20;
    return value;
}

pub const Open = struct {
    pub const Output = p.PathsTask.Output;
    a: Allocator,
    io: std.Io,
    options: p.types.PathPromptOptions,
    pub fn init(a: Allocator, io: std.Io, options: p.types.PathPromptOptions) !Open {
        // The caller may use a temporary UI arena for both path and label.
        var owned = options;
        owned.prompt = if (options.prompt) |*label| try label.cloneInto(a) else null;
        errdefer if (owned.prompt) |*label| label.deinit();
        if (options.starting_directory) |dir| owned.starting_directory = try a.dupe(u8, dir);
        return .{ .a = a, .io = io, .options = owned };
    }
    pub fn deinit(self: *Open) void {
        self.options.deinit(self.a);
    }
    pub fn run(self: *Open, cancel: *const Cancellation) !Output {
        if (!com.windows) return error.UnsupportedPlatform;
        const loop = try Loop.init(cancel);
        defer loop.deinit();
        const dialog = try Obj.create(open_class, open_iid, 23);
        defer dialog.release();
        if (self.options.starting_directory) |dir| setFolder(self.a, self.io, dialog, dir, true) catch |err|
            std.log.warn("Starting folder ignored ({s})", .{@errorName(err)});
        try dialog.call(9, .{flags(self.options)});
        if (self.options.prompt) |*label| {
            const text = try std.unicode.utf8ToUtf16LeAllocZ(self.a, label.asStr());
            defer self.a.free(text);
            try dialog.call(18, .{text.ptr});
        }
        if (!try show(dialog, loop.hwnd)) return .{ .success = null };
        const results = try dialog.out(27, .{});
        defer results.release();
        var count: u32 = 0;
        try results.call(7, .{&count});
        if (count == 0) return .{ .success = null };
        const paths = try self.a.alloc(p.Path, count);
        errdefer self.a.free(paths);
        var used: u32 = 0;
        errdefer for (paths[0..used]) |*path| path.deinit();
        while (used < count) : (used += 1) {
            const item = try results.out(8, .{used});
            defer item.release();
            paths[used] = try shellPath(self.a, item);
        }
        return .{ .success = .{ .allocator = self.a, .items = paths } };
    }
};

fn hiddenExtension(suggested: []const u8, comptime settings: anytype) ?[]const u8 {
    const name = std.fs.path.basenameWindows(suggested);
    const i = std.mem.findScalarLast(u8, name, '.') orelse return null;
    if (i == 0 or i + 1 == name.len or std.mem.findScalar(u8, name[i + 1 ..], 0) != null) return null;
    const show_extensions = 2;
    var state: u32 = 0;
    settings(&state, show_extensions);
    return if (state & show_extensions == 0) name[i + 1 ..] else null;
}

pub const Save = struct {
    pub const Output = p.NewPathTask.Output;
    a: Allocator,
    io: std.Io,
    directory: []u8,
    name: ?[]u8,
    pub fn init(a: Allocator, io: std.Io, directory: []const u8, name: ?[]const u8) !Save {
        const dir = try a.dupe(u8, directory);
        errdefer a.free(dir);
        return .{ .a = a, .io = io, .directory = dir, .name = if (name) |str| try a.dupe(u8, str) else null };
    }
    pub fn deinit(self: *Save) void {
        self.a.free(self.directory);
        if (self.name) |name| self.a.free(name);
    }
    pub fn run(self: *Save, cancel: *const Cancellation) !Output {
        if (!com.windows) return error.UnsupportedPlatform;
        const loop = try Loop.init(cancel);
        defer loop.deinit();
        const dialog = try Obj.create(save_class, save_iid, 23);
        defer dialog.release();
        try setFolder(self.a, self.io, dialog, self.directory, false);
        if (self.name) |name| {
            const text = try std.unicode.utf8ToUtf16LeAllocZ(self.a, name);
            defer self.a.free(text);
            dialog.call(15, .{text.ptr}) catch |err| std.log.warn("SetFileName failed ({s})", .{@errorName(err)});
            if (hiddenExtension(name, SHGetSettings)) |ext| {
                const suffix = try std.unicode.utf8ToUtf16LeAllocZ(self.a, ext);
                defer self.a.free(suffix);
                dialog.call(22, .{suffix.ptr}) catch |err| std.log.warn("SetDefaultExtension failed ({s})", .{@errorName(err)});
            }
        }
        const filter = Filter{ .name = wide("All files"), .spec = wide("*.*") };
        try dialog.call(4, .{ @as(u32, 1), &filter });
        if (!try show(dialog, loop.hwnd)) return .{ .success = null };
        const item = try dialog.out(20, .{});
        defer item.release();
        return .{ .success = try shellPath(self.a, item) };
    }
};

test "task dialog packed ABI, button IDs, labels and cancellation veto" {
    try t.expectEqual(if (@sizeOf(usize) == 8) @as(usize, 160) else 96, @sizeOf(Config));
    try t.expectEqual(@sizeOf(usize) + 4, @sizeOf(Button));
    var prompt = try Prompt.init(t.allocator, .warning, "message", "detail", &.{
        .initOk(.newStatic("Save")), .init(.newStatic("Discard")), .initCancel(.newStatic("Back")),
    });
    defer prompt.deinit();
    try t.expectEqual(1, prompt.config.buttons[0].id);
    try t.expectEqual(-2, prompt.config.buttons[1].id);
    try t.expectEqual(2, prompt.config.buttons[2].id);
    try t.expectEqualSlices(u16, wide("Back"), std.mem.span(prompt.config.buttons[2].text));
    var cancel: Cancellation = .{ .owner = null };
    current = &cancel;
    defer current = null;
    for ([_]bool{ false, true }) |internal| {
        cancel.requested.store(internal, .release);
        for ([_]isize{ 0, 1 }) |button| {
            for ([_]usize{ 1, 2, std.math.maxInt(usize) }) |id| {
                try t.expectEqual(@as(i32, @intFromBool(id == 2 and button == 0 and !internal)), taskCallback(0, 2, id, 0, button));
            }
        }
    }
}

test "file picker options and proposed default extension do not inspect shell settings" {
    const Fixture = struct {
        fn never(_: *u32, _: u32) void {
            unreachable;
        }
        fn hidden(state: *u32, mask: u32) void {
            std.debug.assert(mask == 2);
            state.* = ~mask;
        }
        fn visible(state: *u32, mask: u32) void {
            std.debug.assert(mask == 2);
            state.* = mask;
        }
    };
    try t.expectEqual(0x1220, flags(.{ .files = true, .directories = true, .multiple = true }));
    try t.expectEqual(0x1000, flags(.{ .files = true, .directories = false, .multiple = false }));
    for ([_][]const u8{ "", "Makefile", ".gitignore", "note.", "dir.d\\Makefile", ".a\\file.b\x00c" }) |name|
        try t.expect(hiddenExtension(name, Fixture.never) == null);
    try t.expectEqualStrings("rs", hiddenExtension("foo.bar.rs", Fixture.hidden).?);
    try t.expectEqualStrings("txt", hiddenExtension("note.txt", Fixture.hidden).?);
    try t.expect(hiddenExtension("note.txt", Fixture.visible) == null);
}

test "picker directories preserve verbatim-only spellings, UNC and long names" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "C:\\Temp\\雪", "C:\\Temp\\雪" },
        .{ "C:\\NUL.txt", "\\\\?\\C:\\NUL.txt" },
        .{ "C:\\folder.\\x", "\\\\?\\C:\\folder.\\x" },
        .{ "\\\\server\\share\\x", "\\\\?\\UNC\\server\\share\\x" },
        .{ "\\\\?\\C:\\LPT1", "\\\\?\\C:\\LPT1" },
    };
    inline for (cases) |case| {
        const words = try directoryName(t.allocator, case[0]);
        defer t.allocator.free(words);
        try t.expectEqualSlices(u16, wide(case[1]), words);
    }
    var path: [257]u8 = @splat('x');
    @memcpy(path[0..3], "D:\\");
    try t.expect(needsVerbatim(&path));
    try t.expect(!needsVerbatim(path[0..256]));
}

extern "ole32" fn CoTaskMemAlloc(usize) callconv(abi) ?*anyopaque;
test "Windows synthetic IShellItem returns COM-owned UTF-16 through the file picker ABI" {
    if (!com.windows) return error.SkipZigTest;
    const Item = extern struct {
        base: Obj,
        invalid: bool = false,
        fn getName(raw: *Obj, kind: u32, dest: *?[*:0]u16) callconv(abi) i32 {
            const self: *const @This() = @fieldParentPtr("base", raw);
            if (kind != 0x80058000) return -1;
            const label = wide("D:\\🦀\\雪");
            const bytes = CoTaskMemAlloc((label.len + 1) * 2) orelse return -1;
            const ptr: [*:0]u16 = @ptrCast(@alignCast(bytes));
            @memcpy(ptr[0 .. label.len + 1], label[0 .. label.len + 1]);
            if (self.invalid) ptr[0] = 0xd800;
            dest.* = ptr;
            return 0;
        }
    };
    const table: [6]*const anyopaque = @splat(@ptrCast(&Item.getName));
    var item = Item{ .base = .{ .vtable = &table } };
    var path = try shellPath(t.allocator, &item.base);
    defer path.deinit();
    try t.expectEqualStrings("D:\\🦀\\雪", path.bytes);
    try t.expectError(error.OutOfMemory, shellPath(t.failing_allocator, &item.base));
    item.invalid = true;
    const result = shellPath(t.allocator, &item.base);
    if (result) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.MalformedShellNameAccepted;
    } else |_| {}
}

test "dialog request capture copies text, labels and file paths and unwinds every allocation" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(a: Allocator) !void {
            var message = "Important text copied into native storage".*;
            var prompt = try Prompt.init(a, .critical, &message, "detail", &.{
                .initCancel(.newStatic("Back")), .initOk(.newStatic("Continue")),
            });
            defer prompt.deinit();
            @memset(&message, 'X');
            try t.expectEqualSlices(u16, wide("Important text copied into native storage"), std.mem.span(prompt.config.message));
            var label = try @import("../shared_string.zig").SharedString.init(a, "Choose a folder and continue to the next step");
            defer label.deinit();
            var open = try Open.init(a, t.io, .{ .files = false, .directories = true, .multiple = false, .starting_directory = "directory", .prompt = label });
            defer open.deinit();
            var save = try Save.init(a, t.io, "directory", "proposed.txt");
            defer save.deinit();
            try t.expect(open.options.prompt.?.eql(label));
            try t.expect(open.options.prompt.?.asStr().ptr != label.asStr().ptr);
            try t.expectEqualStrings("proposed.txt", save.name.?);
        }
    }.run, .{});
}
