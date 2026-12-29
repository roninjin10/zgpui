//! Zig rewrite under Apache-2.0 of prompts and system notifications in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const SharedString = @import("../shared_string.zig").SharedString;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Path bytes use the host's native filesystem encoding. A literal may
/// borrow a directory. clone copies it for use by an asynchronous picker.
pub const PathPromptOptions = struct {
    files: bool,
    directories: bool,
    multiple: bool,
    starting_directory: ?[]const u8 = null,
    prompt: ?SharedString = null,

    pub fn clone(self: *const PathPromptOptions, allocator: Allocator) Allocator.Error!PathPromptOptions {
        var result = self.*;
        if (self.starting_directory) |path| result.starting_directory = try allocator.dupe(u8, path);
        if (self.prompt) |text| result.prompt = text.clone();
        return result;
    }

    /// Release a clone or a value constructed with an owned directory.
    pub fn deinit(self: *PathPromptOptions, allocator: Allocator) void {
        if (self.starting_directory) |path| allocator.free(path);
        if (self.prompt) |*text| text.deinit();
        self.* = undefined;
    }
};

pub const PromptLevel = enum { info, warning, critical };

/// An explicit role preserves a custom label. Only from infers a role.
pub const PromptButton = union(enum) {
    ok: SharedString,
    cancel: SharedString,
    other: SharedString,

    /// Move an arbitrary label into an ordinary button.
    pub fn init(text: SharedString) PromptButton {
        return .{ .other = text };
    }

    pub fn initOk(text: SharedString) PromptButton {
        return .{ .ok = text };
    }

    pub fn initCancel(text: SharedString) PromptButton {
        return .{ .cancel = text };
    }

    /// Rust's Unicode lowercase comparison also maps U+212A to ASCII k.
    /// No whitespace is stripped, and other labels retain their spelling.
    pub fn from(allocator: Allocator, text: []const u8) SharedString.Error!PromptButton {
        if (std.ascii.eqlIgnoreCase(text, "ok") or std.ascii.eqlIgnoreCase(text, "o\u{212a}"))
            return .{ .ok = .newStatic("OK") };
        if (std.ascii.eqlIgnoreCase(text, "cancel")) return .{ .cancel = .newStatic("Cancel") };
        return .{ .other = try .init(allocator, text) };
    }

    pub fn isCancel(self: *const PromptButton) bool {
        return self.* == .cancel;
    }

    /// Borrow the handle, including inline text, from the original button.
    pub fn label(self: *const PromptButton) *const SharedString {
        switch (self.*) {
            inline else => |*text| return text,
        }
    }

    pub fn eql(self: *const PromptButton, other: PromptButton) bool {
        return std.meta.activeTag(self.*) == std.meta.activeTag(other) and self.label().eql(other.label().*);
    }

    pub fn clone(self: *const PromptButton) PromptButton {
        switch (self.*) {
            inline else => |*text, tag| return @unionInit(PromptButton, @tagName(tag), text.clone()),
        }
    }

    pub fn deinit(self: *PromptButton) void {
        switch (self.*) {
            inline else => |*text| text.deinit(),
        }
    }
};

/// Buttons on a system notification are identified independently of their label.
pub const SystemNotificationAction = struct {
    id: SharedString,
    label: SharedString,

    pub fn init(allocator: Allocator, id: anytype, label: anytype) SharedString.Error!SystemNotificationAction {
        var key = try SharedString.from(allocator, id);
        errdefer key.deinit();
        return .{ .id = key, .label = try .from(allocator, label) };
    }

    pub fn clone(self: *const SystemNotificationAction) SystemNotificationAction {
        return .{ .id = self.id.clone(), .label = self.label.clone() };
    }

    pub fn deinit(self: *SystemNotificationAction) void {
        self.id.deinit();
        self.label.deinit();
    }

    pub fn eql(self: *const SystemNotificationAction, other: SystemNotificationAction) bool {
        return self.id.eql(other.id) and self.label.eql(other.label);
    }

    pub fn hash(self: *const SystemNotificationAction) u64 {
        return std.hash.Wyhash.hash(self.id.hash(), self.label.asStr());
    }
};

/// Stable tags allow replacement and dismissal. Body text is plain text.
/// The action slice belongs to the notification, even when the receiving
/// platform cannot display action buttons.
pub const SystemNotification = struct {
    tag: SharedString,
    title: SharedString,
    body: SharedString,
    actions: []SystemNotificationAction = &.{},

    /// Copy all inputs. On failure the caller retains the entire input.
    pub fn init(allocator: Allocator, tag: anytype, title: anytype, body: anytype, actions: []const SystemNotificationAction) SharedString.Error!SystemNotification {
        var result: SystemNotification = .{ .tag = .{}, .title = .{}, .body = .{} };
        errdefer result.deinit(allocator);
        result.tag = try .from(allocator, tag);
        result.title = try .from(allocator, title);
        result.body = try .from(allocator, body);
        result.actions = try allocator.alloc(SystemNotificationAction, actions.len);
        for (result.actions, actions) |*to, *from| to.* = from.clone();
        return result;
    }

    pub fn clone(self: *const SystemNotification, allocator: Allocator) Allocator.Error!SystemNotification {
        const actions = try allocator.alloc(SystemNotificationAction, self.actions.len);
        for (actions, self.actions) |*to, *from| to.* = from.clone();
        return .{
            .tag = self.tag.clone(),
            .title = self.title.clone(),
            .body = self.body.clone(),
            .actions = actions,
        };
    }

    pub fn deinit(self: *SystemNotification, allocator: Allocator) void {
        for (self.actions) |*action| action.deinit();
        allocator.free(self.actions);
        self.actions = &.{};
        self.tag.deinit();
        self.title.deinit();
        self.body.deinit();
    }

    pub fn eql(self: *const SystemNotification, other: SystemNotification) bool {
        if (!self.tag.eql(other.tag) or !self.title.eql(other.title) or !self.body.eql(other.body) or
            self.actions.len != other.actions.len) return false;
        for (self.actions, other.actions) |a, b| if (!a.eql(b)) return false;
        return true;
    }
};

/// A null action ID indicates activation of the body itself.
pub const SystemNotificationResponse = struct {
    tag: SharedString,
    action_id: ?SharedString = null,

    pub fn clone(self: *const SystemNotificationResponse) SystemNotificationResponse {
        return .{
            .tag = self.tag.clone(),
            .action_id = if (self.action_id) |id| id.clone() else null,
        };
    }

    pub fn deinit(self: *SystemNotificationResponse) void {
        self.tag.deinit();
        if (self.action_id) |*id| id.deinit();
        self.action_id = null;
    }

    pub fn eql(self: *const SystemNotificationResponse, other: SystemNotificationResponse) bool {
        if (!self.tag.eql(other.tag)) return false;
        if (self.action_id) |id| return id.eql(other.action_id orelse return false);
        return other.action_id == null;
    }
};

test "only inferred prompt buttons canonicalize labels" {
    const a = testing.allocator;
    for ([_][]const u8{ "ok", "OK", "Ok", "oK", "O\u{212a}" }) |label| {
        var button = try PromptButton.from(testing.failing_allocator, label);
        defer button.deinit();
        try testing.expect(button == .ok and button.label().eqlStr("OK"));
    }
    for ([_][]const u8{ "cancel", "CANCEL", "CaNcEl" }) |label| {
        var button = try PromptButton.from(a, label);
        defer button.deinit();
        try testing.expect(button.isCancel() and button.label().eqlStr("Cancel"));
    }
    try testing.expect(!PromptButton.init(.newStatic("Cancel")).isCancel());
    try testing.expect(PromptButton.initCancel(.newStatic("Dismiss")).isCancel());
    try testing.expect(PromptButton.initOk(.newStatic("Save")).label().eqlStr("Save"));
    for ([_][]const u8{ " cancel ", "", "Annuler", "Save this file and resume editing…" }) |text| {
        var button = try PromptButton.from(a, text);
        var copy = button.clone();
        defer copy.deinit();
        try testing.expect(button.eql(copy));
        button.deinit();
        try testing.expect(copy == .other and copy.label().eqlStr(text));
    }
    try testing.expectError(error.InvalidUtf8, PromptButton.from(a, "\xff"));
}

test "file prompt hints preserve raw native paths" {
    const source = PathPromptOptions{
        .files = true,
        .directories = true,
        .multiple = false,
        .starting_directory = "/some/\xff/path",
        .prompt = .newStatic("Open"),
    };
    var copy = try source.clone(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expect(copy.starting_directory.?.ptr != source.starting_directory.?.ptr);
    try testing.expectEqualStrings(source.starting_directory.?, copy.starting_directory.?);
    try testing.expect(copy.prompt.?.eqlStr("Open"));
    try testing.expectError(error.OutOfMemory, source.clone(testing.failing_allocator));
}

fn exerciseNotifications(a: Allocator) !void {
    const long = "a value long enough to require a shared allocation";
    var action = try SystemNotificationAction.init(a, long, long);
    defer action.deinit();
    var message = try SystemNotification.init(a, long, long, long, &.{action});
    defer message.deinit(a);
    var copy = try message.clone(a);
    defer copy.deinit(a);
    try testing.expect(copy.eql(message));
    try testing.expectEqual(action.hash(), message.actions[0].hash());
    var response: SystemNotificationResponse = .{
        .tag = message.tag.clone(),
        .action_id = message.actions[0].id.clone(),
    };
    defer response.deinit();
    var retained = response.clone();
    defer retained.deinit();
    try testing.expect(retained.eql(response));
    try testing.expect(!retained.eql(.{ .tag = response.tag }));
    message.deinit(a);
    action.deinit();
    response.deinit();
    try testing.expect(retained.action_id.?.eqlStr(long) and copy.actions[0].label.eqlStr(long));
}

test "notification actions and responses survive delivery and unwind allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseNotifications, .{});
}
