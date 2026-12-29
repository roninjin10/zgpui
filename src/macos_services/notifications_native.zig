//! Native UserNotifications ABI for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/system_notifications.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! No service calls occur when this module is imported.

const std = @import("std");
const platform = @import("../platform_types.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const objc = @import("objc.zig");
const Id = objc.Id;
const send = objc.send;
const Allocator = std.mem.Allocator;
const Response = platform.SystemNotificationResponse;
const Action = platform.SystemNotificationAction;
const testing = std.testing;

extern const UNNotificationDefaultActionIdentifier: Id;
extern var _NSConcreteGlobalBlock: [32]?Id;
extern var _dispatch_main_q: anyopaque;
extern fn dispatch_async_f(queue: Id, context: ?Id, function: DispatchFunction) void;
extern fn objc_allocateClassPair(superclass: Id, name: [*:0]const u8, extra_bytes: usize) ?Id;
extern fn objc_registerClassPair(cls: Id) void;
extern fn objc_disposeClassPair(cls: Id) void;
extern fn class_addIvar(cls: Id, name: [*:0]const u8, size: usize, alignment: u8, types: [*:0]const u8) objc.Bool;
extern fn class_getInstanceVariable(cls: Id, name: [*:0]const u8) ?Id;
extern fn ivar_getOffset(ivar: Id) isize;

pub const DispatchFunction = *const fn (?Id) callconv(.c) void;

pub fn mainQueue() Id {
    return &_dispatch_main_q;
}

pub fn dispatchMain(context: ?Id, function: DispatchFunction) void {
    dispatch_async_f(mainQueue(), context, function);
}

// Apple Blocks ABI. Our two outgoing completion blocks capture nothing.
// Global storage means delayed callbacks need neither a live worker nor a
// copy/dispose helper. Incoming blocks are borrowed only during the method.
const Descriptor = extern struct {
    reserved: usize = 0,
    size: usize,
    signature: [*:0]const u8,
};

fn Block(comptime Invoke: type) type {
    return extern struct {
        isa: *const anyopaque = &_NSConcreteGlobalBlock,
        flags: u32 = (1 << 28) | (1 << 30), // BLOCK_IS_GLOBAL | BLOCK_HAS_SIGNATURE
        reserved: u32 = 0,
        invoke: *const Invoke,
        descriptor: *const Descriptor,
    };
}

const AuthorizationBlock = Block(fn (*const anyopaque, objc.Bool, ?Id) callconv(.c) void);
const DeliveryBlock = Block(fn (*const anyopaque, ?Id) callconv(.c) void);
const ReceivedBlock = Block(fn (*const anyopaque) callconv(.c) void);
const PresentationBlock = Block(fn (*const anyopaque, usize) callconv(.c) void);
const authorization = AuthorizationBlock{
    .invoke = &authorizationCompleted,
    .descriptor = &.{ .size = @sizeOf(AuthorizationBlock), .signature = "v20@?0" ++ objc.bool_encoding ++ "8@12" },
};
const delivery = DeliveryBlock{
    .invoke = &deliveryCompleted,
    .descriptor = &.{ .size = @sizeOf(DeliveryBlock), .signature = "v16@?0@8" },
};

fn description(failure: Id) []const u8 {
    const text = send(?Id, failure, "localizedDescription", .{}) orelse return "unknown error";
    return objc.utf8(text) orelse "unknown error";
}

fn authorizationCompleted(_: *const anyopaque, granted: objc.Bool, failure: ?Id) callconv(.c) void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    if (failure) |err| {
        std.log.warn("System notification authorization failed ({s})", .{description(err)});
    } else if (!objc.toBool(granted)) {
        std.log.info("System notification authorization denied", .{});
    }
}

fn deliveryCompleted(_: *const anyopaque, failure: ?Id) callconv(.c) void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    if (failure) |err| std.log.warn("System notification delivery failed ({s})", .{description(err)});
}

/// Move the callback into onResponse on success. The response is borrowed for
/// the duration of call_fn. Clone it to keep it. drop_fn runs on the main
/// thread after replacement or shutdown, including reentrant replacement.
pub const ResponseCallback = struct {
    context: ?Id = null,
    call_fn: *const fn (?Id, *const Response) void,
    drop_fn: ?*const fn (?Id) void = null,

    pub fn deinit(self: ResponseCallback) void {
        if (self.drop_fn) |drop| drop(self.context);
    }
};

// Stored inline in an Objective-C ivar. Only the main queue accesses these
// fields. A queued response retains its delegate, and therefore this storage,
// even when the platform is destroyed during the application's callback.
const Responder = struct {
    allocator: Allocator,
    enabled: bool = true,
    callback: ?ResponseCallback = null,

    fn replace(self: *Responder, callback: ResponseCallback) void {
        const old = self.callback;
        self.callback = callback;
        if (old) |taken| taken.deinit();
    }

    fn deliver(self: *Responder, response: *const Response) void {
        const taken = self.callback orelse return;
        self.callback = null;
        taken.call_fn(taken.context, response);
        if (self.enabled and self.callback == null) {
            self.callback = taken;
        } else {
            taken.deinit();
        }
    }

    fn disable(self: *Responder) void {
        self.enabled = false;
        const old = self.callback;
        self.callback = null;
        if (old) |taken| taken.deinit();
    }
};

fn decodeResponse(allocator: Allocator, tag: []const u8, action: ?[]const u8) !Response {
    var response = Response{ .tag = try SharedString.init(allocator, tag) };
    errdefer response.deinit();
    if (action) |id| response.action_id = try SharedString.init(allocator, id);
    return response;
}

fn readResponse(allocator: Allocator, response: Id) !Response {
    const notification = send(Id, response, "notification", .{});
    const request = send(Id, notification, "request", .{});
    const tag = send(Id, request, "identifier", .{});
    const action = send(Id, response, "actionIdentifier", .{});
    const is_default = objc.flag(action, "isEqualToString:", .{UNNotificationDefaultActionIdentifier});
    return decodeResponse(allocator, objc.utf8(tag) orelse return error.InvalidString, if (is_default)
        null
    else
        objc.utf8(action) orelse return error.InvalidString);
}

fn responseOnMain(context: ?Id) callconv(.c) void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    const envelope = context.?;
    defer objc.release(envelope);
    const delegate = send(Id, envelope, "objectAtIndex:", .{@as(usize, 0)});
    const target = responder(delegate);
    if (!target.enabled or target.callback == null) return;
    const native = send(Id, envelope, "objectAtIndex:", .{@as(usize, 1)});
    var response = readResponse(target.allocator, native) catch |err| {
        std.log.warn("Could not decode notification response ({s})", .{@errorName(err)});
        return;
    };
    defer response.deinit();
    target.deliver(&response);
}

fn didReceive(delegate: Id, _: objc.Sel, _: Id, response: Id, completion: *const ReceivedBlock) callconv(.c) void {
    // May run on an arbitrary thread. Capture only immutable native objects,
    // never the Zig platform or a pointer into the caller's stack.
    const pool = objc.Pool.init();
    defer pool.deinit();
    defer completion.invoke(completion);
    const envelope = objc.array(&.{ delegate, response }) catch {
        std.log.warn("Could not retain notification response", .{});
        return;
    };
    dispatchMain(objc.retain(envelope), &responseOnMain);
}

const banner_and_list: usize = (1 << 4) | (1 << 3);

fn willPresent(_: Id, _: objc.Sel, _: Id, _: Id, completion: *const PresentationBlock) callconv(.c) void {
    completion.invoke(completion, banner_and_list);
}

var registered_class: ?Id = null;
var responder_offset: usize = 0;

fn responder(delegate: Id) *Responder {
    const bytes: [*]u8 = @ptrCast(delegate);
    return @ptrCast(@alignCast(bytes + responder_offset));
}

fn delegateClass() !Id {
    if (registered_class) |cls| return cls;
    const cls = objc_allocateClassPair(objc.class("NSObject"), "GPUIZigNotificationResponseDelegate", 0) orelse return error.DelegateRegistrationFailed;
    errdefer objc_disposeClassPair(cls);
    const ivar_name = "_gpuiResponder";
    const encoding = std.fmt.comptimePrint("[{d}C]", .{@sizeOf(Responder)});
    if (!objc.toBool(class_addIvar(cls, ivar_name, @sizeOf(Responder), @ctz(@as(usize, @alignOf(Responder))), encoding)))
        return error.DelegateRegistrationFailed;
    try objc.addMethod(cls, "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:", &didReceive, "v@:@@@?");
    try objc.addMethod(cls, "userNotificationCenter:willPresentNotification:withCompletionHandler:", &willPresent, "v@:@@@?");
    try objc.addProtocol(cls, "UNUserNotificationCenterDelegate");
    objc_registerClassPair(cls);
    responder_offset = @intCast(ivar_getOffset(class_getInstanceVariable(cls, ivar_name).?));
    registered_class = cls;
    return cls;
}

/// Main-thread owner of the weak notification center delegate. Installing a
/// handler is safe outside a bundle because init checks before touching UN.
pub const Delegate = struct {
    center: Id,
    object: Id,

    pub fn init(allocator: Allocator) !?Delegate {
        const pool = objc.Pool.init();
        defer pool.deinit();
        const bundle = send(?Id, objc.class("NSBundle"), "mainBundle", .{}) orelse return null;
        if (send(?Id, bundle, "bundleIdentifier", .{}) == null) return null;
        const cls = try delegateClass();
        const center = send(?Id, objc.class("UNUserNotificationCenter"), "currentNotificationCenter", .{}) orelse return error.NoNotificationCenter;
        const delegate = send(?Id, cls, "new", .{}) orelse return error.NativeAllocationFailed;
        responder(delegate).* = .{ .allocator = allocator };
        send(void, center, "setDelegate:", .{delegate});
        return .{ .center = objc.retain(center), .object = delegate };
    }

    pub fn replace(self: Delegate, callback: ResponseCallback) void {
        responder(self.object).replace(callback);
    }

    pub fn deinit(self: Delegate) void {
        const pool = objc.Pool.init();
        defer pool.deinit();
        if (send(?Id, self.center, "delegate", .{}) == self.object)
            send(void, self.center, "setDelegate:", .{objc.nil});
        responder(self.object).disable();
        objc.release(self.object);
        objc.release(self.center);
    }
};

/// The serial worker owns a separate strong reference, so pending operations
/// can drain even after the UI removes its weak delegate.
pub const Backend = struct {
    pub const Category = Id;
    center: Id,

    pub fn init(delegate: Delegate) Backend {
        return .{ .center = objc.retain(delegate.center) };
    }

    pub fn deinit(self: Backend) void {
        objc.release(self.center);
    }

    pub fn authorize(self: Backend) void {
        const alert_and_sound: usize = (1 << 2) | (1 << 1);
        send(void, self.center, "requestAuthorizationWithOptions:completionHandler:", .{ alert_and_sound, &authorization });
    }

    pub fn makeCategory(_: Backend, allocator: Allocator, identifier: []const u8, actions: []const Action) !Category {
        const native = try allocator.alloc(Id, actions.len);
        defer allocator.free(native);
        const options: usize = 0;
        for (native, actions) |*dest, *action| {
            dest.* = send(?Id, objc.class("UNNotificationAction"), "actionWithIdentifier:title:options:", .{
                try objc.string(action.id.asStr()), try objc.string(action.label.asStr()), options,
            }) orelse return error.NativeAllocationFailed;
        }
        const category = send(?Id, objc.class("UNNotificationCategory"), "categoryWithIdentifier:actions:intentIdentifiers:options:", .{
            try objc.string(identifier), try objc.array(native), try objc.array(&.{}), options,
        }) orelse return error.NativeAllocationFailed;
        return objc.retain(category);
    }

    pub fn releaseCategory(_: Backend, category: Category) void {
        objc.release(category);
    }

    pub fn setCategories(self: Backend, categories: []const Category) !void {
        const set = send(?Id, objc.class("NSSet"), "setWithArray:", .{try objc.array(categories)}) orelse return error.NativeAllocationFailed;
        send(void, self.center, "setNotificationCategories:", .{set});
    }

    pub fn show(self: Backend, tag: []const u8, title: []const u8, body: []const u8, category: ?[]const u8) !void {
        const content = send(?Id, objc.class("UNMutableNotificationContent"), "new", .{}) orelse return error.NativeAllocationFailed;
        defer objc.release(content);
        send(void, content, "setTitle:", .{try objc.string(title)});
        send(void, content, "setBody:", .{try objc.string(body)});
        if (category) |identifier| send(void, content, "setCategoryIdentifier:", .{try objc.string(identifier)});
        const request = send(?Id, objc.class("UNNotificationRequest"), "requestWithIdentifier:content:trigger:", .{
            try objc.string(tag), content, objc.nil,
        }) orelse return error.NativeAllocationFailed;
        send(void, self.center, "addNotificationRequest:withCompletionHandler:", .{ request, &delivery });
    }

    pub fn dismiss(self: Backend, tag: []const u8) !void {
        const identifiers = try objc.array(&.{try objc.string(tag)});
        send(void, self.center, "removePendingNotificationRequestsWithIdentifiers:", .{identifiers});
        send(void, self.center, "removeDeliveredNotificationsWithIdentifiers:", .{identifiers});
    }
};

test "notification foreground completion uses the exact banner and list bits" {
    const Result = struct {
        calls: usize = 0,
        options: usize = 0,
    };
    const Capture = extern struct {
        block: PresentationBlock,
        result: *Result,
        fn invoke(ptr: *const anyopaque, options: usize) callconv(.c) void {
            const self: *const @This() = @ptrCast(@alignCast(ptr));
            self.result.calls += 1;
            self.result.options = options;
        }
    };
    var result: Result = .{};
    const capture = Capture{
        .block = .{
            .invoke = &Capture.invoke,
            .descriptor = &.{ .size = @sizeOf(Capture), .signature = "v16@?0Q8" },
        },
        .result = &result,
    };
    var token: u8 = 0;
    willPresent(&token, @ptrCast(&token), &token, &token, &capture.block);
    try testing.expectEqual(@as(usize, 1), result.calls);
    try testing.expectEqual(@as(usize, 24), result.options);
    try testing.expectEqual(@as(usize, 32), @sizeOf(AuthorizationBlock));
    try testing.expectEqual(@as(usize, 16), @offsetOf(DeliveryBlock, "invoke"));
}

test "notification handler can replace itself or shut down in a response" {
    const Handler = struct {
        target: *Responder,
        calls: usize = 0,
        drops: usize = 0,

        fn call(context: ?Id, response: *const Response) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            if (self.calls == 1) {
                std.debug.assert(response.action_id == null);
                self.target.replace(self.callback());
                self.target.deliver(response);
            } else if (self.calls == 2) {
                std.debug.assert(response.action_id == null);
            } else {
                std.debug.assert(response.action_id.?.eqlStr("reply\x00here"));
                self.target.disable();
            }
        }

        fn drop(context: ?Id) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.drops += 1;
        }

        fn callback(self: *@This()) ResponseCallback {
            return .{ .context = self, .call_fn = &call, .drop_fn = &drop };
        }
    };
    var target: Responder = .{ .allocator = testing.allocator };
    var handler = Handler{ .target = &target };
    target.replace(handler.callback());
    var body = try decodeResponse(testing.allocator, "thread", null);
    defer body.deinit();
    target.deliver(&body);
    try testing.expectEqual(@as(usize, 2), handler.calls);
    try testing.expectEqual(@as(usize, 1), handler.drops);
    var response = try decodeResponse(testing.allocator, "thread", "reply\x00here");
    defer response.deinit();
    target.deliver(&response);
    target.deliver(&body);
    try testing.expectEqual(@as(usize, 3), handler.calls);
    try testing.expectEqual(@as(usize, 2), handler.drops);
    try testing.expect(!target.enabled and target.callback == null);
}
