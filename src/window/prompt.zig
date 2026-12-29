//! In-window prompts. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37, crates/gpui/src/window/prompts.rs,
//! window.rs (prompt and draw), app.rs and app/async_context.rs.
//!
//! Window.prompt and Window.promptLabels borrow their arguments. Poll the
//! returned receiver once to completion and deinit it, including on early
//! exit. Only GPUI-rendered prompts occupy the window's overlay slot.
//!
//! A custom builder receives (level, message, detail, buttons, handle,
//! window, app). Return handle.withView(view, window, app) with a newly
//! created Entity(T). The view answers by emitting PromptResponse from its
//! typed context. Builders can also delegate to fallbackPromptRenderer.
const std = @import("std");
const App = @import("../app.zig").App;
const Window = @import("../window.zig").Window;
const Entity = @import("../entity.zig").Entity;
const FocusHandle = @import("../focus.zig").FocusHandle;
const Subscription = @import("../subscription.zig").Subscription;
const platform = @import("../platform_types.zig");
const PromptLevel = platform.PromptLevel;
const PromptButton = platform.PromptButton;
const Reply = @import("prompt/receiver.zig").Reply;
const wc = @import("../window_context.zig");
const Callback = @import("../div/callback.zig").Callback;

pub const PromptReceiver = wc.PromptReceiver;
pub const FallbackPromptRenderer = @import("prompt/fallback.zig").FallbackPromptRenderer;
pub const fallbackPromptRenderer = @import("prompt/fallback.zig").fallbackPromptRenderer;

/// Index in the original answer list. Custom views control which index to emit.
pub const PromptResponse = struct { index: usize };

/// Structural equivalent of Prompt + Render. Every App entity can emit
/// typed events. withView installs the PromptResponse subscription.
pub fn Prompt(comptime T: type) type {
    if (!std.meta.hasFn(T, "focusHandle") or !std.meta.hasFn(T, "render"))
        @compileError("a prompt view must implement focusHandle and render");
    return Entity(T);
}

const Pending = struct {
    window: *Window,
    reply: *Reply,
    bound: bool = false,
    previous_focus: ?FocusHandle = null,

    fn rollback(self: *Pending) void {
        if (!self.bound) return;
        if (self.previous_focus) |*previous| {
            self.window.focus(previous, self.window.app) catch unreachable;
            previous.deinit();
        } else self.window.blur();
    }
};

/// Single-use capability borrowed for the duration of a builder call.
pub const PromptHandle = struct {
    pending: *Pending,

    /// Focuses the view and takes ownership on success. Return the result
    /// to present it. If a later builder step fails, deinit the result.
    /// The previous focus is restored when the builder returns an error.
    pub fn withView(self: PromptHandle, view: anytype, window: *Window, cx: *App) !RenderablePromptHandle {
        const T = @TypeOf(view).Value;
        const typed: Prompt(T) = view;
        if (self.pending.bound) return error.PromptAlreadyBound;
        if (self.pending.window != window or window.app != cx) return error.WrongContext;
        const state = try cx.entities.tryRead(&typed);
        var focus: FocusHandle = state.focusHandle(cx);
        errdefer focus.deinit();
        if (focus.state != cx.focus_registry.state) return error.ForeignFocusHandle;

        // The subscription is owned by this window and is synchronously
        // cancelled before destruction, even during another event dispatch.
        const Listener = struct {
            window: *Window,
            reply: *Reply,

            pub fn call(listener: *@This(), _: *const Entity(T), response: *const PromptResponse, _: *App) void {
                const current = listener.window.active_prompt orelse return;
                if (current.reply == listener.reply) dismiss(listener.window, response.index);
            }
        };
        const subscription = try cx.subscribe(&typed, PromptResponse, Listener{ .window = window, .reply = self.pending.reply });
        self.pending.previous_focus = window.focus_state.focused();
        self.pending.bound = true;
        window.focus(&focus, cx) catch unreachable; // registry checked above
        return .{
            .view = .from(typed),
            .focus = focus,
            .subscription = subscription,
            .reply = self.pending.reply,
        };
    }
};

/// Owned by one window. A separately retained view cannot keep the sender
/// alive after replacement or close, or respond to a later presentation.
pub const RenderablePromptHandle = struct {
    view: Window.Views.AnyView,
    focus: FocusHandle,
    previous_focus: ?FocusHandle = null,
    subscription: Subscription,
    reply: *Reply,

    pub fn anyView(self: *const RenderablePromptHandle) !Window.Views.AnyView {
        return self.view.clone();
    }

    fn finish(self: *RenderablePromptHandle, answer: ?usize) void {
        self.subscription.deinit();
        self.view.deinit();
        self.focus.deinit();
        if (self.previous_focus) |*previous| previous.deinit();
        const reply = self.reply;
        self.* = undefined;
        reply.finish(answer);
    }

    pub fn deinit(self: *RenderablePromptHandle) void {
        self.finish(null);
    }
};

/// The default path tries the platform before the built-in renderer.
/// A custom renderer always bypasses the platform.
pub const PromptBuilder = union(enum) {
    default,
    custom: Renderer,

    const Renderer = Callback(struct { PromptLevel, []const u8, ?[]const u8, []const PromptButton, PromptHandle, *Window, *App }, RenderablePromptHandle);

    pub fn deinit(self: *PromptBuilder) void {
        if (self.* == .custom) self.custom.deinit();
        self.* = .default;
    }
};

/// Install a function or an object implementing call. Objects are moved
/// even on allocation failure. Pointers are borrowed until reset or teardown.
pub fn setPromptBuilder(cx: *App, renderer: anytype) !void {
    var custom = try PromptBuilder.Renderer.init(cx.allocator, renderer);
    // GPUI puts the active builder back when it returns. A change made
    // from inside the builder itself cannot replace it or unlock recursion.
    const slot = if (cx.prompt_builder) |*slot| slot else return custom.deinit();
    var old = slot.*;
    slot.* = .{ .custom = custom };
    old.deinit();
}

/// Resume platform-first presentation. Existing prompts stay open.
pub fn resetPromptBuilder(cx: *App) void {
    var old = cx.prompt_builder orelse return;
    cx.prompt_builder = .default;
    old.deinit();
}

/// Present explicit button roles. The caller may release even a temporary
/// allocator backing the labels once this function returns.
pub fn prompt(window: *Window, level: PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const PromptButton, cx: *App) anyerror!PromptReceiver {
    return present(window, level, message, detail, answers, cx);
}

/// Accept string answers, inferring OK and Cancel roles like GPUI.
pub fn promptLabels(window: *Window, level: PromptLevel, message: []const u8, detail: ?[]const u8, labels: []const []const u8, cx: *App) anyerror!PromptReceiver {
    return present(window, level, message, detail, labels, cx);
}

/// Only one builder may run in an App at a time, even across windows.
fn present(window: *Window, level: PromptLevel, message: []const u8, detail: ?[]const u8, input: anytype, cx: *App) anyerror!PromptReceiver {
    if (window.app != cx) return error.WrongContext;
    if (!std.unicode.utf8ValidateSlice(message) or (detail != null and !std.unicode.utf8ValidateSlice(detail.?))) return error.InvalidUtf8;
    const builder = cx.prompt_builder orelse return error.ReentrantPrompt;
    cx.startUpdate();
    defer cx.finishUpdate();
    // A direct Window.prompt call can be outside a hosted update. A
    // builder may close its window, so keep it pinned through installation.
    const acquired = if (window.host) |host| blk: {
        if (host.closing) return error.WindowClosed;
        if (host.busy) break :blk null;
        host.busy = true;
        break :blk host;
    } else null;
    defer if (acquired) |host| host.leave();
    cx.prompt_builder = null;
    defer cx.prompt_builder = builder;

    const answers = try cx.allocator.alloc(PromptButton, input.len);
    defer cx.allocator.free(answers);
    var count: usize = 0;
    defer for (answers[0..count]) |*button| button.deinit();
    for (input, answers) |*source, *button| {
        button.* = if (@TypeOf(source.*) == PromptButton) switch (source.*) {
            inline else => |*text, tag| @unionInit(PromptButton, @tagName(tag), try text.cloneInto(cx.allocator)),
        } else try PromptButton.from(cx.allocator, source.*);
        count += 1;
    }

    if (builder == .default) {
        // Preserve the pre-existing WindowContext task presenter API.
        const presenter = if (cx.tryGlobal(wc.PromptBuilder)) |old| old.* else null;
        if (presenter == null or presenter.?.mode == .fallback) {
            if (window.host) |host| {
                if (host.native.prompt(level, message, detail, answers)) |task| return .{ .task = task };
            }
        }
        if (presenter) |p| return .{ .task = try p.present(p.context, level, message, detail, answers, window, cx) };
    }

    const reply = try Reply.init(cx.allocator, cx.io);
    errdefer reply.dropReceiver();
    var pending = Pending{ .window = window, .reply = reply };
    defer if (!pending.bound) reply.finish(null);
    errdefer pending.rollback();
    const handle = PromptHandle{ .pending = &pending };
    var next = switch (builder) {
        .default => try fallbackPromptRenderer(level, message, detail, answers, handle, window, cx),
        .custom => |renderer| try renderer.call(.{ level, message, detail, answers, handle, window, cx }),
    };
    errdefer next.deinit();
    if (next.reply != reply or !pending.bound) return error.WrongPromptHandle;
    var old = window.active_prompt;
    next.previous_focus = pending.previous_focus;
    // If the displaced prompt held focus, retain its original return target.
    if (old) |*previous| {
        if (next.previous_focus) |*focus| {
            if (focus.id == previous.focus.id) {
                focus.deinit();
                next.previous_focus = previous.previous_focus;
                previous.previous_focus = null;
            }
        }
    }
    window.active_prompt = next;
    window.pointer.prompt_active = true;
    window.refresh();
    if (old) |*previous| previous.deinit();
    return .{ .reply = reply };
}

const AsyncWindowContext = @import("../application.zig").AsyncWindowContext;

/// Adapter for Window.toAsync's weak application handle.
pub fn asyncPrompt(self: *const AsyncWindowContext, level: PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const PromptButton) PromptReceiver {
    var context = wc.WindowContext.fromAsync(self);
    defer context.deinit();
    return context.prompt(level, message, detail, answers);
}

/// As asyncPrompt, converting borrowed string labels to buttons.
pub fn asyncPromptLabels(self: *const AsyncWindowContext, a: std.mem.Allocator, level: PromptLevel, message: []const u8, detail: ?[]const u8, labels: []const []const u8) !PromptReceiver {
    var context = wc.WindowContext.fromAsync(self);
    defer context.deinit();
    return context.promptLabels(a, level, message, detail, labels);
}

/// Native dialogs do not occupy the window's overlay slot.
pub fn hasActivePrompt(window: *const Window) bool {
    return window.active_prompt != null;
}

fn dismiss(window: *Window, index: ?usize) void {
    var current = window.active_prompt orelse return;
    window.active_prompt = null;
    window.pointer.prompt_active = false;
    if (current.previous_focus) |*focus| {
        window.focus(focus, window.app) catch unreachable;
    } else if (window.isFocused(current.focus.id)) window.blur();
    window.refresh();
    current.finish(index);
}

/// Cancel an in-window prompt without choosing any of its buttons.
pub fn cancelPrompt(window: *Window) void {
    dismiss(window, null);
}

/// Prepaint the view as an independent viewport root, after deferred root
/// draws. Keep the erased element alive until its matching paint pass.
pub fn prepaint(window: *Window, cx: *App) !?Window.AnyElement {
    const current = if (window.active_prompt) |*active| active else return null;
    var element = try (try current.anyView()).intoAnyElement();
    errdefer element.deinit();
    const id = try element.requestLayout(window, cx);
    const size = if (@import("../inspector.zig").enabled) window.inspector.rootSize(window) else window.viewportSize();
    try window.engine.stretchAutoSizeToFill(id, size, window.scaleFactor());
    if (try element.prepaintAsRoot(.{}, Window.AvailableSpace.fromSize(size), window, cx)) |focus| {
        var owned = focus;
        owned.deinit();
    }
    return element;
}

test {
    _ = @import("prompt/tests.zig");
}
