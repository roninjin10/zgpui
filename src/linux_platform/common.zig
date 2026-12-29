//! Zig rewrite under Apache-2.0 of LinuxCommon and PlatformHandlers in
//! crates/gpui_platform_linux/src/linux/platform.rs.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const ex = @import("../executor.zig");
const Allocator = std.mem.Allocator;
const linux = @import("../linux_platform.zig");
const portal = @import("xdg_desktop_portal.zig");
const power = @import("power.zig");
const db = @import("bus.zig");
const Void = p.Slot(p.VoidCallback);

pub const PlatformHandlers = struct {
    open_urls: p.Slot(p.OpenUrlsCallback) = .{},
    quit: p.Slot(p.PredicateCallback) = .{},
    reopen: Void = .{},
    keyboard_layout_change: Void = .{},
    text_scale_factor_change: Void = .{},
    system_sleep: Void = .{},
    system_wake: Void = .{},
    power_mode_change: Void = .{},
    displays_changed: Void = .{},
    notification: p.Slot(p.NotificationCallback) = .{},

    fn deinit(self: *PlatformHandlers) void {
        inline for (@typeInfo(PlatformHandlers).@"struct".field_names) |field| @field(self, field).deinit();
    }
};

pub const TextBackend = struct {
    platform: p.PlatformTextSystem,
    context: *anyopaque,
    set_rendering_mode: *const fn (*anyopaque, portal.RenderingMode) bool,
    destroy: *const fn (*anyopaque, Allocator) void,
};
pub const TextFactory = *const fn (Allocator, std.Io, []const u8) anyerror!TextBackend;

/// Supply textFactory(linux_text.LinuxTextSystem) when building with text
/// support. The returned adapter owns one stable instance across switches.
pub fn textFactory(comptime Text: type) TextFactory {
    const Adapter = struct {
        fn create(a: Allocator, io: std.Io, name: []const u8) !TextBackend {
            const text = try a.create(Text);
            errdefer a.destroy(text);
            text.* = try Text.init(a, io, name);
            return .{ .platform = text.platform(), .context = text, .set_rendering_mode = set, .destroy = destroy };
        }
        fn set(ctx: *anyopaque, mode: portal.RenderingMode) bool {
            const text: *Text = @ptrCast(@alignCast(ctx));
            return text.setSystemRenderingMode(switch (mode) {
                .grayscale => .grayscale,
                .subpixel => .subpixel,
            });
        }
        fn destroy(ctx: *anyopaque, a: Allocator) void {
            const text: *Text = @ptrCast(@alignCast(ctx));
            text.deinit();
            a.destroy(text);
        }
    };
    return Adapter.create;
}

pub const Event = union(enum) {
    power: power.Event,
    setting: struct { generation: u64, value: portal.Event },
    notification: t.SystemNotificationResponse,

    pub fn deinit(self: *Event, a: Allocator) void {
        switch (self.*) {
            .power => {},
            .setting => |setting| setting.value.deinit(a),
            .notification => |*n| n.deinit(),
        }
    }
};

const SettingsSink = struct {
    common: *LinuxCommon,
    generation: u64,
    pub fn postSetting(self: SettingsSink, value: portal.Event) void {
        self.common.post(.{ .setting = .{ .generation = self.generation, .value = value.clone(self.common.allocator) catch return } });
    }
};

pub const LinuxCommon = struct {
    allocator: Allocator,
    io: std.Io,
    signal: *linux.LinuxDispatcher,
    foreground_executor: ex.ForegroundExecutor,
    text: ?TextBackend = null,
    noop: @import("../text_system.zig").NoopTextSystem = .{},
    appearance: t.WindowAppearance = .light,
    auto_hide_scrollbars: bool = false,
    button_layout: t.WindowButtonLayout = .linuxDefault(),
    text_scale_factor: f32 = 1,
    callbacks: PlatformHandlers = .{},
    power_mode: t.PowerMode = .unknown,
    app_id: ?[:0]u8 = null,
    app_name: ?[:0]u8 = null,
    closing: std.atomic.Value(bool) = .init(false),
    generation: u64 = 0,
    sleep_listener: db.Listener = .{},
    mode_listener: db.Listener = .{},
    settings_listener: db.Listener = .{},
    credentials: @import("keyring.zig").Cancellation = .{},
    mutex: std.Io.Mutex = .init,
    events: std.ArrayList(Event) = .empty,
    responses: std.ArrayList(t.SystemNotificationResponse) = .empty,

    pub fn init(a: Allocator, io: std.Io, options: linux.Options) !*LinuxCommon {
        const self = try a.create(LinuxCommon);
        errdefer a.destroy(self);
        const signal = try linux.LinuxDispatcher.init(a, io, options.dispatcher);
        errdefer signal.deinit();
        const fg = try ex.ForegroundExecutor.init(signal.dispatcher());
        errdefer fg.deinit();
        self.* = .{ .allocator = a, .io = io, .signal = signal, .foreground_executor = fg, .text = if (options.text) |factory| try factory(a, io, "IBM Plex Sans") else null };
        return self;
    }

    pub fn deinit(self: *LinuxCommon) void {
        self.closing.store(true, .release);
        self.credentials.cancel(self.io);
        self.settings_listener.deinit();
        self.sleep_listener.deinit();
        self.mode_listener.deinit();
        // Blocking jobs can still publish events until the pool joins.
        self.signal.deinit();
        self.credentials.deinit();
        self.callbacks.deinit();
        self.foreground_executor.deinit();
        const a = self.allocator;
        if (self.text) |text| text.destroy(text.context, a);
        if (self.app_id) |s| a.free(s);
        if (self.app_name) |s| a.free(s);
        for (self.events.items) |*e| e.deinit(a);
        self.events.deinit(a);
        for (self.responses.items) |*r| r.deinit();
        self.responses.deinit(a);
        a.destroy(self);
    }

    pub fn textSystem(self: *LinuxCommon) p.PlatformTextSystem {
        return if (self.text) |text| text.platform else .init(&self.noop);
    }

    pub fn startSettings(self: *LinuxCommon) void {
        self.settings_listener.start(SettingsSink{ .common = self, .generation = self.generation }, portal.listen);
    }

    pub fn postPower(self: *LinuxCommon, event: power.Event) void {
        self.post(.{ .power = event });
    }

    /// Transfers ownership even during shutdown. Never invoke user code
    /// with the cross-thread queue locked.
    pub fn post(self: *LinuxCommon, event: Event) void {
        self.mutex.lockUncancelable(self.io);
        self.events.append(self.allocator, event) catch {
            self.mutex.unlock(self.io);
            var moved = event;
            moved.deinit(self.allocator);
            return;
        };
        self.mutex.unlock(self.io);
        self.signal.wakeup();
    }
    pub fn takeEvents(self: *LinuxCommon) std.ArrayList(Event) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        defer self.events = .empty;
        return self.events;
    }
    pub fn handleSystemPowerEvent(self: *LinuxCommon, event: power.Event) void {
        switch (event) {
            .sleep => _ = self.callbacks.system_sleep.invoke(.{}),
            .wake => _ = self.callbacks.system_wake.invoke(.{}),
            .mode_changed => |mode| {
                if (mode == self.power_mode) return;
                self.power_mode = mode;
                _ = self.callbacks.power_mode_change.invoke(.{});
            },
        }
    }
    pub fn deliverResponse(self: *LinuxCommon, response: t.SystemNotificationResponse) void {
        if (self.callbacks.notification.invoke(.{response}) != null) return;
        var copy = response.clone();
        self.responses.append(self.allocator, copy) catch copy.deinit();
    }
    pub fn drainResponses(self: *LinuxCommon) void {
        if (self.callbacks.notification.value == null or self.responses.items.len == 0) return;
        var batch = self.responses;
        self.responses = .empty;
        defer batch.deinit(self.allocator);
        for (batch.items) |*response| {
            _ = self.callbacks.notification.invoke(.{response.*});
            response.deinit();
        }
    }

    /// Returns whether the client needs to update the live windows.
    pub fn applySetting(self: *LinuxCommon, backend: linux.Backend, event: portal.Event) bool {
        switch (event) {
            .window_appearance => |appearance| self.appearance = appearance,
            .button_layout => |layout| self.button_layout = t.WindowButtonLayout.parse(layout) catch .linuxDefault(),
            .text_rendering_mode => |mode| {
                const text = self.text orelse return false;
                return text.set_rendering_mode(text.context, mode);
            },
            .cursor_size, .cursor_theme => return backend == .wayland,
            .text_scale_factor => |scale| {
                // X11 already includes desktop scaling in Xft.dpi.
                if (backend == .x11 or scale == self.text_scale_factor) return false;
                self.text_scale_factor = scale;
                _ = self.callbacks.text_scale_factor_change.invoke(.{});
            },
        }
        return true;
    }
};
