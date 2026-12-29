//! WinRT implementation for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_windows/src/system_notifications.rs.
//! The document is built with DOM methods so labels, arguments and text
//! remain data, including when they contain XML metacharacters.
const std = @import("std");
const com = @import("com.zig");
const n = @import("system_notifications.zig");
const p = @import("../platform.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const Allocator = std.mem.Allocator;
const Obj = com.Obj;
const Guid = com.Guid;
const abi = com.abi;
const t = std.testing;

extern "api-ms-win-core-winrt-l1-1-0" fn RoInitialize(u32) callconv(abi) i32;
extern "api-ms-win-core-winrt-l1-1-0" fn RoUninitialize() callconv(abi) void;
extern "api-ms-win-core-winrt-l1-1-0" fn RoActivateInstance(HString, *?*Obj) callconv(abi) i32;
extern "api-ms-win-core-winrt-l1-1-0" fn RoGetActivationFactory(HString, *const Guid, *?*Obj) callconv(abi) i32;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsCreateString([*]const u16, u32, *HString) callconv(abi) i32;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsDeleteString(HString) callconv(abi) i32;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsGetStringRawBuffer(HString, *u32) callconv(abi) ?[*]const u16;
extern "advapi32" fn RegCreateKeyExW(usize, com.Wide, u32, ?[*:0]u16, u32, u32, ?*anyopaque, *usize, ?*u32) callconv(abi) i32;
extern "advapi32" fn RegSetValueExW(usize, com.Wide, u32, u32, [*]const u8, u32) callconv(abi) i32;
extern "advapi32" fn RegCloseKey(usize) callconv(abi) i32;

const document_iid = com.guid("f7f3a506-1e87-42d6-bcfb-b8c809fa5494");
const node_iid = com.guid("1c741d59-2122-47d5-a856-83f3d4214875");
const serializer_iid = com.guid("5cc5b382-e6dd-4991-abef-06d8d2e7bd0c");
const manager_iid = com.guid("50ac103f-d235-4598-bbef-98fe4d1a3ad4");
const factory_iid = com.guid("04124b20-82c6-4229-b109-fd9ed4662b53");
const toast2_iid = com.guid("9dfb9fd1-143a-490e-90bf-b9fba7132de7");
const arguments_iid = com.guid("e3bf92f3-c197-436f-8265-0625824f8dac");
const unknown_iid = com.guid("00000000-0000-0000-c000-000000000046");
const agile_iid = com.guid("94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90");
// WinRT parameterized IID of TypedEventHandler<ToastNotification, IInspectable>.
const activated_iid = com.guid("ab54de2d-97d9-5528-b6ad-105afe156530");

const HString = enum(usize) {
    empty = 0,
    _,

    fn init(a: Allocator, text: []const u8) !HString {
        const words = try std.unicode.utf8ToUtf16LeAlloc(a, text);
        defer a.free(words);
        return fromWide(words);
    }
    fn fromWide(words: []const u16) !HString {
        var out: HString = .empty;
        try com.check(WindowsCreateString(words.ptr, std.math.cast(u32, words.len) orelse return error.StringTooLong, &out));
        return out;
    }
    fn deinit(self: HString) void {
        _ = WindowsDeleteString(self);
    }
    fn wordsView(self: HString) []const u16 {
        var len: u32 = 0;
        const ptr = WindowsGetStringRawBuffer(self, &len) orelse return &.{};
        return ptr[0..len];
    }
};

fn factory(comptime class: []const u8, iid: Guid) !*Obj {
    const name = try HString.fromWide(com.wide(class));
    defer name.deinit();
    var out: ?*Obj = null;
    try com.check(RoGetActivationFactory(name, &iid, &out));
    return out orelse error.NoFactory;
}

fn append(document: *Obj, parent: *Obj, comptime name: []const u8) !*Obj {
    const tag = try HString.fromWide(com.wide(name));
    defer tag.deinit();
    const element = try document.out(9, .{tag}); // IXmlDocument::CreateElement
    errdefer element.release();
    const node = try element.query(node_iid);
    defer node.release();
    const owner = try parent.query(node_iid);
    defer owner.release();
    const appended = try owner.out(22, .{node}); // IXmlNode::AppendChild
    appended.release();
    return element;
}

fn setAttribute(a: Allocator, element: *Obj, comptime name: []const u8, value: []const u8) !void {
    const key = try HString.fromWide(com.wide(name));
    defer key.deinit();
    const data = try HString.init(a, value);
    defer data.deinit();
    try element.call(8, .{ key, data });
}

fn toastDocument(a: Allocator, notification: *const p.types.SystemNotification) !*Obj {
    const class = try HString.fromWide(com.wide("Windows.Data.Xml.Dom.XmlDocument"));
    defer class.deinit();
    var instance: ?*Obj = null;
    try com.check(RoActivateInstance(class, &instance));
    const raw = instance orelse return error.NoDocument;
    defer raw.release();
    const document = try raw.query(document_iid);
    errdefer document.release();
    const toast = try append(document, document, "toast");
    defer toast.release();
    const visual = try append(document, toast, "visual");
    defer visual.release();
    const binding = try append(document, visual, "binding");
    defer binding.release();
    try setAttribute(a, binding, "template", "ToastGeneric");
    for ([_]*const SharedString{ &notification.title, &notification.body }) |text| {
        const element = try append(document, binding, "text");
        defer element.release();
        const serializer = try element.query(serializer_iid);
        defer serializer.release();
        const content = try HString.init(a, text.asStr());
        defer content.deinit();
        try serializer.call(8, .{content}); // SetInnerText
    }
    if (notification.actions.len != 0) {
        const actions = try append(document, toast, "actions");
        defer actions.release();
        for (notification.actions) |*action| {
            const button = try append(document, actions, "action");
            defer button.release();
            try setAttribute(a, button, "content", action.label.asStr());
            try setAttribute(a, button, "arguments", action.id.asStr());
        }
    }
    const audio = try append(document, toast, "audio");
    defer audio.release();
    try setAttribute(a, audio, "silent", "true");
    return document;
}

/// GPUI's Rust DefaultHasher hashes str with SipHash-1-3, zero keys, and a
/// terminal 0xff. The 16 ASCII hex digits fit the Windows toast tag limit.
pub fn toastTag(tag: []const u8) [16]u8 {
    var hash = std.crypto.auth.siphash.SipHash64(1, 3).init(&@splat(0));
    hash.update(tag);
    hash.update("\xff");
    var result: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&result, "{x:0>16}", .{hash.finalInt()}) catch unreachable;
    return result;
}

fn registerApp(a: Allocator, identity: n.AppIdentity) !void {
    if (identity.identifier.len == 0 or std.mem.findAny(u8, identity.identifier, "\\/\x00") != null or
        std.mem.findScalar(u8, identity.name, 0) != null) return error.InvalidAppIdentity;
    const path = try std.mem.concat(a, u8, &.{ "Software\\Classes\\AppUserModelId\\", identity.identifier });
    defer a.free(path);
    const key_name = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    defer a.free(key_name);
    const value = try std.unicode.utf8ToUtf16LeAllocZ(a, identity.name);
    defer a.free(value);
    const bytes = std.math.cast(u32, (value.len + 1) * 2) orelse return error.NameTooLong;
    const current_user: usize = @bitCast(@as(isize, -2147483647));
    var key: usize = 0;
    if (RegCreateKeyExW(current_user, key_name.ptr, 0, null, 0, 2, null, &key, null) != 0) return error.OpenAppKey;
    defer _ = RegCloseKey(key);
    if (RegSetValueExW(key, com.wide("DisplayName"), 0, 1, @ptrCast(value.ptr), bytes) != 0) return error.SetDisplayName;
}

fn actionId(a: Allocator, arguments: ?*Obj) !?SharedString {
    const args = (arguments orelse return null).query(arguments_iid) catch return null;
    defer args.release();
    var value: HString = .empty;
    args.call(6, .{&value}) catch return null;
    defer value.deinit();
    const words = value.wordsView();
    if (words.len == 0) return null;
    const text = try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf16Le(words)});
    defer a.free(text);
    return try SharedString.init(a, text);
}

// A separate capture keeps Zig-only fields out of the COM ABI. Each handler
// owns its original tag and a thread-safe response sender, never the UI state.
const Handler = extern struct {
    table: *const VTable = &vtable,
    refs: u32 = 1,
    capture: *Capture,
    const Capture = struct { a: Allocator, tag: SharedString, pipe: *n.Responses };
    const VTable = extern struct {
        query: *const fn (*Handler, *const Guid, *?*anyopaque) callconv(abi) i32,
        add_ref: *const fn (*Handler) callconv(abi) u32,
        release: *const fn (*Handler) callconv(abi) u32,
        invoke: *const fn (*Handler, ?*Obj, ?*Obj) callconv(abi) i32,
    };
    const vtable = VTable{ .query = query, .add_ref = addRef, .release = release, .invoke = invoke };

    fn init(a: Allocator, tag: *const SharedString, pipe: *n.Responses) !*Handler {
        const handler = try a.create(Handler);
        errdefer a.destroy(handler);
        const capture = try a.create(Capture);
        capture.* = .{ .a = a, .tag = tag.clone(), .pipe = pipe.retain() };
        handler.* = .{ .capture = capture };
        return handler;
    }
    fn query(self: *Handler, iid: *const Guid, result: *?*anyopaque) callconv(abi) i32 {
        if (com.eql(iid.*, unknown_iid) or com.eql(iid.*, agile_iid) or com.eql(iid.*, activated_iid)) {
            _ = addRef(self);
            result.* = self;
            return 0;
        }
        result.* = null;
        return @bitCast(@as(u32, 0x80004002));
    }
    fn addRef(self: *Handler) callconv(abi) u32 {
        return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
    }
    fn release(self: *Handler) callconv(abi) u32 {
        const left = @atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel) - 1;
        if (left == 0) {
            const capture = self.capture;
            const a = capture.a;
            capture.tag.deinit();
            capture.pipe.release();
            a.destroy(capture);
            a.destroy(self);
        }
        return left;
    }
    fn invoke(self: *Handler, _: ?*Obj, arguments: ?*Obj) callconv(abi) i32 {
        const capture = self.capture;
        const id = if (com.windows) actionId(capture.a, arguments) catch null else null;
        var response = p.types.SystemNotificationResponse{ .tag = capture.tag.clone(), .action_id = id };
        capture.pipe.send(response) catch response.deinit();
        return 0;
    }
};

pub const Native = struct {
    pub const Config = struct {};
    pub const Toast = struct {
        object: *Obj,
        token: i64,
        pub fn deinit(self: *Toast) void {
            self.object.call(12, .{self.token}) catch {}; // RemoveActivated
            self.object.release();
        }
    };
    notifier: ?*Obj = null,

    pub fn init(_: Config) !Native {
        if (!com.windows) return error.UnsupportedPlatform;
        try com.check(RoInitialize(1)); // RO_INIT_MULTITHREADED
        return .{};
    }
    pub fn deinit(self: *Native) void {
        if (self.notifier) |notifier| notifier.release();
        if (com.windows) RoUninitialize();
    }
    pub fn ensureNotifier(self: *Native, request: *const n.Show) !bool {
        if (!com.windows) return error.UnsupportedPlatform;
        if (self.notifier != null) return true;
        if (!request.packaged and request.identity == null) {
            std.log.warn("Set an app identity before showing an unpackaged notification", .{});
            return false;
        }
        const manager = try factory("Windows.UI.Notifications.ToastNotificationManager", manager_iid);
        defer manager.release();
        if (request.packaged) {
            self.notifier = try manager.out(6, .{});
        } else {
            const identity = request.identity.?;
            registerApp(request.allocator, identity) catch |err|
                std.log.warn("AppUserModelID registration failed ({s})", .{@errorName(err)});
            const id = try HString.init(request.allocator, identity.identifier);
            defer id.deinit();
            self.notifier = try manager.out(7, .{id});
        }
        return true;
    }
    pub fn prepare(_: *Native, request: *const n.Show, responses: *n.Responses) !Toast {
        if (!com.windows) return error.UnsupportedPlatform;
        const a = request.allocator;
        const document = try toastDocument(a, &request.notification);
        defer document.release();
        const creator = try factory("Windows.UI.Notifications.ToastNotification", factory_iid);
        defer creator.release();
        const toast = try creator.out(6, .{document});
        errdefer toast.release();
        const tagged = try toast.query(toast2_iid);
        defer tagged.release();
        const tag = try HString.init(a, &toastTag(request.notification.tag.asStr()));
        defer tag.deinit();
        try tagged.call(6, .{tag});
        const handler = try Handler.init(a, &request.notification.tag, responses);
        defer _ = handler.release();
        var token: i64 = 0;
        try toast.call(11, .{ handler, &token }); // Activated
        return .{ .object = toast, .token = token };
    }
    pub fn show(self: Native, toast: Toast) !void {
        try self.notifier.?.call(6, .{toast.object});
    }
    pub fn hide(self: Native, toast: Toast) !void {
        try self.notifier.?.call(7, .{toast.object});
    }
};

test "toast tag matches Rust DefaultHasher and always has sixteen lowercase ASCII digits" {
    try t.expectEqualStrings("30406ea523c53def", &toastTag(""));
    try t.expectEqualStrings("e037876b880b8ed9", &toastTag("hello"));
    var prng = std.Random.DefaultPrng.init(0x17839);
    var bytes: [512]u8 = undefined;
    for (0..bytes.len) |len| {
        prng.random().bytes(bytes[0..len]);
        for (toastTag(bytes[0..len])) |b| try t.expect(std.ascii.isDigit(b) or (b >= 'a' and b <= 'f'));
    }
}

test "Windows WinRT DOM creates silent toast XML with escaped text and action attributes in memory" {
    if (!com.windows) return error.SkipZigTest;
    try com.check(RoInitialize(1));
    defer RoUninitialize();
    const a = t.allocator;
    var action = try p.types.SystemNotificationAction.init(a, "open&read", "Yes <now>");
    defer action.deinit();
    var value = try p.types.SystemNotification.init(a, "tag", "A & B", "雪 <body>", &.{action});
    defer value.deinit(a);
    const doc = try toastDocument(a, &value);
    defer doc.release();
    const serializer = try doc.query(serializer_iid);
    defer serializer.release();
    var xml: HString = .empty;
    try serializer.call(6, .{&xml});
    defer xml.deinit();
    const str = try std.unicode.utf16LeToUtf8Alloc(a, xml.wordsView());
    defer a.free(str);
    for ([_][]const u8{ "ToastGeneric", "A &amp; B", "雪 &lt;body", "Yes &lt;now", "open&amp;read", "silent=\"true\"" }) |part|
        try t.expect(std.mem.find(u8, str, part) != null);
}

test "activation delegate supports COM identity, retains the original long tag and sends a body click" {
    const pipe = try n.Responses.init(t.allocator, t.io);
    defer pipe.release();
    const original = "a deliberately long tag that should remain available to the caller after WinRT activation";
    var tag = try SharedString.init(t.allocator, original);
    defer tag.deinit();
    const handler = try Handler.init(t.allocator, &tag, pipe);
    tag.deinit();
    var object: ?*anyopaque = null;
    for ([_]Guid{ unknown_iid, agile_iid, activated_iid }) |iid| {
        try t.expectEqual(0, handler.table.query(handler, &iid, &object));
        try t.expect(object.? == @as(*anyopaque, @ptrCast(handler)));
        try t.expectEqual(1, handler.table.release(handler));
    }
    try t.expect(handler.table.query(handler, &manager_iid, &object) < 0 and object == null);
    try t.expectEqual(0, handler.table.invoke(handler, null, null));
    try t.expectEqual(0, handler.table.release(handler));
    var result = pipe.poll(.noop).ready.?;
    defer result.deinit();
    try t.expect(result.tag.eqlStr(original) and result.action_id == null);
}

test "Windows in-memory activation arguments preserve action IDs and map empty arguments to body clicks" {
    if (!com.windows) return error.SkipZigTest;
    const Args = extern struct {
        base: Obj,
        empty: bool,
        fn query(self: *Obj, id: *const Guid, dest: *?*Obj) callconv(abi) i32 {
            if (!com.eql(id.*, arguments_iid)) return -1;
            dest.* = self;
            return 0;
        }
        fn release(_: *Obj) callconv(abi) u32 {
            return 1;
        }
        fn get(self: *Obj, out: *HString) callconv(abi) i32 {
            const args: *const @This() = @fieldParentPtr("base", self);
            out.* = if (args.empty) .empty else HString.fromWide(com.wide("open:雪&🦀")) catch return -1;
            return 0;
        }
    };
    var table: [7]*const anyopaque = @splat(@ptrCast(&Args.release));
    table[0] = @ptrCast(&Args.query);
    table[6] = @ptrCast(&Args.get);
    var args = Args{ .base = .{ .vtable = &table }, .empty = false };
    var id = (try actionId(t.allocator, &args.base)).?;
    defer id.deinit();
    try t.expect(id.eqlStr("open:雪&🦀"));
    args.empty = true;
    try t.expect(try actionId(t.allocator, &args.base) == null);
}
