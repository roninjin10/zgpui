//! FIFO prompt and restart channels. The receiver is a scheduler task.
//! Cancelling either side releases any response still in transit.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const fg = @import("../executor.zig").ForegroundExecutor;
const scheduler = @import("../scheduler.zig");
const invoke = @import("../entity.zig").invoke;
const drop = @import("../scheduler/core.zig").dropValue;
const String = []const u8;

pub const Restart = struct {
    path: ?p.Path,
    arguments: p.Paths,
    pub fn deinit(self: *Restart) void {
        if (self.path) |*path| path.deinit();
        self.arguments.deinit();
    }
};
pub const RestartTask = scheduler.Task(Restart);

fn Reply(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        refs: usize = 2,
        waiter: ?scheduler.Waker = null,
        result: ?T = null,
        closed: bool = false,

        fn create(a: Allocator, executor: fg, slot: **Self) !scheduler.Task(T) {
            const channel = try a.create(Self);
            errdefer a.destroy(channel);
            channel.* = .{ .allocator = a };
            const task = try executor.spawn(Receive{ .channel = channel });
            slot.* = channel;
            return task;
        }
        fn release(self: *Self) void {
            self.refs -= 1;
            if (self.refs == 0) {
                if (self.waiter) |w| w.deinit();
                if (self.result) |*value| drop(value);
                self.allocator.destroy(self);
            }
        }
        fn send(self: *Self, value: T) void {
            self.result = value;
            self.close();
        }
        fn close(self: *Self) void {
            self.closed = true;
            const waiter = self.waiter;
            self.waiter = null;
            if (waiter) |w| w.wake();
            self.release();
        }

        const Receive = struct {
            pub const Output = T;
            channel: *Self,
            pub fn poll(self: *Receive, w: scheduler.Waker) scheduler.Poll(T) {
                const ch = self.channel;
                if (ch.result) |response| {
                    ch.result = null;
                    return .{ .ready = response };
                }
                if (ch.closed) return .cancelled;
                if (ch.waiter) |prev| prev.deinit();
                ch.waiter = w.clone();
                return .pending;
            }
            pub fn deinit(self: *Receive) void {
                const ch = self.channel;
                if (ch.waiter) |prev| prev.deinit();
                ch.waiter = null;
                ch.release();
            }
        };
    };
}

pub const Prompt = struct {
    message: String,
    detail: String,
};

pub const Prompts = struct {
    choices: std.ArrayList(Choice) = .empty,
    paths: std.ArrayList(Selection) = .empty,
    new_paths: std.ArrayList(NewPath) = .empty,
    restart: ?*Reply(Restart) = null,
    const Choice = struct {
        prompt: Prompt,
        answers: []t.PromptButton,
        tx: *Reply(usize),
        fn free(self: Choice, a: Allocator) void {
            a.free(self.prompt.message);
            a.free(self.prompt.detail);
            for (self.answers) |*button| button.deinit();
            a.free(self.answers);
        }
    };
    const Selection = struct {
        options: t.PathPromptOptions,
        tx: *Reply(p.PathsTask.Output),
    };
    const NewPath = struct {
        directory: String,
        tx: *Reply(p.NewPathTask.Output),
    };

    pub fn deinit(self: *Prompts, a: Allocator) void {
        for (self.choices.items) |item| {
            item.tx.close();
            item.free(a);
        }
        self.choices.deinit(a);
        for (self.paths.items) |*item| {
            item.tx.close();
            item.options.deinit(a);
        }
        self.paths.deinit(a);
        for (self.new_paths.items) |item| {
            item.tx.close();
            a.free(item.directory);
        }
        self.new_paths.deinit(a);
        if (self.restart) |tx| tx.close();
    }

    pub fn expectRestart(self: *Prompts, a: Allocator, executor: fg) !RestartTask {
        var tx: *Reply(Restart) = undefined;
        const task = try Reply(Restart).create(a, executor, &tx);
        if (self.restart) |previous| previous.close();
        self.restart = tx;
        return task;
    }
    pub fn respondRestart(self: *Prompts, a: Allocator, path: ?String, arguments: []const String) !void {
        const tx = self.restart orelse return;
        var args = try p.Paths.init(a, arguments);
        errdefer args.deinit();
        const binary = if (path) |name| try p.Path.init(a, name) else null;
        self.restart = null;
        tx.send(.{ .path = binary, .arguments = args });
    }

    pub fn prompt(self: *Prompts, a: Allocator, executor: fg, msg: String, detail: ?String, answers: []const t.PromptButton) !p.PromptTask {
        try self.choices.ensureUnusedCapacity(a, 1);
        const text = try a.dupe(u8, msg);
        errdefer a.free(text);
        const explanation = try a.dupe(u8, detail orelse "");
        errdefer a.free(explanation);
        const buttons = try a.alloc(t.PromptButton, answers.len);
        errdefer a.free(buttons);
        var tx: *Reply(usize) = undefined;
        const task = try Reply(usize).create(a, executor, &tx);
        for (buttons, answers) |*dest, *source| dest.* = source.clone();
        self.choices.appendAssumeCapacity(.{ .prompt = .{ .message = text, .detail = explanation }, .answers = buttons, .tx = tx });
        return task;
    }
    pub fn pending(self: *const Prompts) ?Prompt {
        if (self.choices.items.len == 0) return null;
        return self.choices.items[0].prompt;
    }
    pub fn answer(self: *Prompts, a: Allocator, label: String) !void {
        if (self.choices.items.len == 0) return error.NoPendingPrompt;
        const item = self.choices.orderedRemove(0);
        defer item.free(a);
        for (item.answers, 0..) |*button, i| {
            if (button.label().eqlStr(label)) {
                item.tx.send(i);
                return;
            }
        }
        item.tx.close();
        return error.UnknownPromptAnswer;
    }

    pub fn requestPaths(self: *Prompts, a: Allocator, executor: fg, options: t.PathPromptOptions) !p.PathsTask {
        try self.paths.ensureUnusedCapacity(a, 1);
        var owned = try options.clone(a);
        errdefer owned.deinit(a);
        var tx: *Reply(p.PathsTask.Output) = undefined;
        const task = try Reply(p.PathsTask.Output).create(a, executor, &tx);
        self.paths.appendAssumeCapacity(.{ .options = owned, .tx = tx });
        return task;
    }
    pub fn selectPaths(self: *Prompts, a: Allocator, select: anytype) !void {
        if (self.paths.items.len == 0) return error.NoPendingPathsPrompt;
        var item = self.paths.orderedRemove(0);
        defer item.options.deinit(a);
        errdefer item.tx.close();
        const selection: ?[]const String = invoke(select, .{&item.options});
        if (selection) |paths| {
            if (!item.options.multiple and paths.len > 1) return error.MultipleSelectionDisallowed;
            item.tx.send(.{ .success = try p.Paths.init(a, paths) });
        } else item.tx.send(.{ .success = null });
    }
    pub fn requestNewPath(self: *Prompts, a: Allocator, executor: fg, directory: String) !p.NewPathTask {
        try self.new_paths.ensureUnusedCapacity(a, 1);
        const owned = try a.dupe(u8, directory);
        errdefer a.free(owned);
        var tx: *Reply(p.NewPathTask.Output) = undefined;
        const task = try Reply(p.NewPathTask.Output).create(a, executor, &tx);
        self.new_paths.appendAssumeCapacity(.{ .directory = owned, .tx = tx });
        return task;
    }
    pub fn selectNewPath(self: *Prompts, a: Allocator, select: anytype) !void {
        if (self.new_paths.items.len == 0) return error.NoPendingNewPathPrompt;
        const item = self.new_paths.orderedRemove(0);
        defer a.free(item.directory);
        errdefer item.tx.close();
        const selection: ?String = invoke(select, .{item.directory});
        item.tx.send(.{ .success = if (selection) |name| try p.Path.init(a, name) else null });
    }
};
