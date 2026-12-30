//! AT-SPI2 application, window lifetime and remote calls. Apache-2.0 Zig
//! rewrite of crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
const std = @import("std");
const ax = @import("../a11y.zig");
const w = @import("wire.zig");
const roles = @import("roles.zig");
const tree = @import("tree.zig");
const events = @import("events.zig");
const methods = @import("methods.zig");
const Allocator = std.mem.Allocator;
const Entry = tree.Entry;
const Snapshot = tree.Snapshot;
const V = w.Value;
const Str = w.Str;
const eq = w.eq;
pub const Callbacks = @import("../platform_types/services.zig").A11yCallbacks(ax.TreeUpdate, ax.ActionRequest);
pub const WindowId = @import("../platform_types/popup.zig").WindowId;

pub const Options = struct {
    application_name: Str = "GPUI",
    toolkit_name: Str = "GPUI",
    toolkit_version: Str = "",
    locale: Str = "C",
    /// Optional private session address, primarily for isolated Linux tests.
    session_address: ?w.Z = null,
    retry: std.Io.Duration = .fromSeconds(2),
    timeout: std.Io.Duration = .fromMilliseconds(1000),
};

pub const Signal = struct { path: w.Z, interface: w.Z, member: w.Z, args: w.Args };
pub const Sink = struct {
    context: *anyopaque,
    send: *const fn (*anyopaque, Signal) anyerror!void,
};

/// Only the callback gate is shared. Its lifetime ends synchronously on the
/// platform thread, even during bus reconnection or a pending Embed reply.
pub const Window = struct {
    serial: u64,
    callbacks: ?Callbacks,
    gate: std.Io.Mutex = .init,
    epoch: std.atomic.Value(u64) = .init(0),
    io: std.Io,
    next: ?*Window = null,
    focused: bool = false,
    geometry: ?tree.Geometry = null,
    snapshot: ?Snapshot = null,

    fn deactivateLocked(self: *Window) void {
        if (self.epoch.load(.monotonic) & 1 == 0) return;
        _ = self.epoch.fetchAdd(1, .release);
        if (self.callbacks) |c| c.deactivation(c.context);
    }
    pub fn close(self: *Window) void {
        self.gate.lockUncancelable(self.io);
        self.deactivateLocked();
        var capture = self.callbacks;
        self.callbacks = null;
        self.gate.unlock(self.io);
        if (capture) |*c| c.deinit();
    }
    fn activate(self: *Window, svc: *Service) void {
        const initial = blk: {
            self.gate.lockUncancelable(self.io);
            defer self.gate.unlock(self.io);
            const c = self.callbacks orelse return;
            if (self.epoch.load(.monotonic) & 1 != 0) return;
            _ = self.epoch.fetchAdd(1, .release);
            break :blk c.activation(c.context);
        };
        if (initial) |frame| {
            var owned = frame;
            defer owned.deinit();
            self.publish(svc, frame) catch |err| svc.report(err);
        }
    }
    fn deactivate(self: *Window, svc: *Service) void {
        self.gate.lockUncancelable(self.io);
        self.deactivateLocked();
        self.gate.unlock(self.io);
        if (self.snapshot) |*old| {
            events.change(svc, self, old, null) catch |err| svc.report(err);
            old.deinit();
            self.snapshot = null;
        }
    }
    pub fn update(self: *Window, svc: *Service, frame: ax.TreeUpdate, epoch: u64) !void {
        if (epoch & 1 == 0 or self.epoch.load(.acquire) != epoch) return;
        try self.publish(svc, frame);
    }
    fn publish(self: *Window, svc: *Service, frame: ax.TreeUpdate) !void {
        const next = try Snapshot.init(svc.allocator, self.serial, frame, self.focused, self.geometry);
        const old = if (self.snapshot) |*s| s else null;
        events.change(svc, self, old, &next) catch |err| svc.report(err);
        if (old) |s| s.deinit();
        self.snapshot = next;
    }
    pub fn focus(self: *Window, svc: *Service, focused: bool) !void {
        if (focused == self.focused and (self.snapshot == null or self.snapshot.?.active == focused)) return;
        self.focused = focused;
        if (self.snapshot) |*old| try self.publish(svc, old.frame);
    }
    pub fn bounds(self: *Window, svc: *Service, g: tree.Geometry) void {
        if (self.geometry) |before| if (std.meta.eql(before, g)) return;
        self.geometry = g;
        if (self.snapshot) |*s| {
            var before = s.*;
            s.geometry = g;
            events.change(svc, self, &before, s) catch |err| svc.report(err);
        }
    }
    pub fn action(self: *Window, e: *const Entry, act: ax.Action, data: ?ax.ActionData) bool {
        if (e.node.disabled or !e.node.supportsAction(act)) return false;
        self.gate.lockUncancelable(self.io);
        defer self.gate.unlock(self.io);
        const c = self.callbacks orelse return false;
        if (self.epoch.load(.monotonic) & 1 == 0) return false;
        const request: ax.ActionRequest = .{ .target_tree = self.snapshot.?.frame.tree_id, .target_node = e.id, .action = act, .data = data };
        c.action(c.context, request);
        return true;
    }
};

pub const Target = struct {
    window: ?*Window = null,
    entry: ?*Entry = null,
    is_cache: bool = false,
    pub fn interfaces(self: Target) w.Interfaces {
        if (self.is_cache) return .initOne(.cache);
        if (self.entry) |e| return e.interfaces;
        return .initMany(&.{ .application, .accessible });
    }
    pub fn path(self: Target) Str {
        return if (self.entry) |e| e.path else w.root;
    }
    pub fn name(self: Target, svc: *Service) Str {
        return if (self.entry) |e| e.name else svc.options.application_name;
    }
    pub fn description(self: Target) Str {
        return if (self.entry) |e| e.description() else "";
    }
    pub fn role(self: Target) roles.Role {
        return if (self.entry) |e| roles.role(e.node) else .application;
    }
    pub fn parent(self: Target, svc: *Service, a: Allocator) !V {
        if (self.entry) |e| return svc.ref(a, if (e.parent) |p| p.path else w.root);
        return V.reference(a, svc.desktop_name, svc.desktop_path);
    }
    pub fn index(self: Target, svc: *Service) V {
        if (self.entry) |e| return V.int(if (e.parent != null) e.index else svc.indexOf(self.window.?));
        return .{ .i = -1 };
    }
    pub fn childCount(self: Target, svc: *Service) usize {
        return if (self.entry) |e| e.children.items.len else svc.indexOf(null);
    }
    pub fn child(self: Target, svc: *Service, i: usize) ?*Entry {
        if (self.entry) |e| return if (i < e.children.items.len) e.children.items[i] else null;
        var next = svc.first;
        var pos: usize = 0;
        while (next) |win| : (next = win.next) if (win.snapshot) |s| {
            if (i == pos) return &s.entries[0];
            pos += 1;
        };
        return null;
    }
    fn interfaceNames(self: Target, a: Allocator) !V {
        const interfaces_set = self.interfaces();
        const list = try a.alloc(V, interfaces_set.count());
        var it = interfaces_set.iterator();
        for (list) |*slot| slot.* = V.string(it.next().?.name());
        return V.list("s", list);
    }
    fn states(self: Target, a: Allocator) !V {
        const bits = if (self.entry) |e| e.states else roles.State.enabled.bit() | roles.State.sensitive.bit();
        return V.list("u", try w.values(a, &.{ .{ .u = @truncate(bits) }, .{ .u = @truncate(bits >> 32) } }));
    }
    pub fn cacheItem(self: Target, svc: *Service, a: Allocator) !V {
        return V.tuple(a, &.{
            try svc.ref(a, self.path()),  try svc.ref(a, w.root),     try self.parent(svc, a),  self.index(svc),
            V.int(self.childCount(svc)),  try self.interfaceNames(a), V.string(self.name(svc)), .{ .u = @backingInt(self.role()) },
            V.string(self.description()), try self.states(a),
        });
    }
};

pub const Service = struct {
    allocator: Allocator,
    options: Options,
    first: ?*Window = null,
    last: ?*Window = null,
    bus_name: Str = "",
    desktop_name: Str = "",
    desktop_path: Str = w.null_path,
    application_id: i32 = -1,
    enabled: bool = false,
    sink: ?Sink = null,
    last_error: ?anyerror = null,
    resync: bool = false,

    pub fn report(self: *Service, err: anyerror) void {
        self.last_error = err;
        std.log.debug("AT-SPI: {t}", .{err});
    }
    pub fn add(self: *Service, win: *Window) void {
        if (self.last) |last| last.next = win else self.first = win;
        self.last = win;
        if (self.enabled) win.activate(self);
    }
    pub fn remove(self: *Service, win: *Window) void {
        win.deactivate(self);
        var prev: ?*Window = null;
        var next = self.first;
        while (next) |current| : (next = current.next) {
            if (win == current) {
                if (prev) |p| p.next = win.next else self.first = win.next;
                if (self.last == win) self.last = prev;
                win.next = null;
                return;
            }
            prev = current;
        }
        unreachable;
    }
    pub fn setEnabled(self: *Service, enabled: bool) void {
        if (enabled == self.enabled) return;
        self.enabled = enabled;
        var next = self.first;
        while (next) |win| : (next = win.next) {
            if (enabled) win.activate(self) else win.deactivate(self);
        }
    }
    pub fn emit(self: *Service, signal: Signal) !void {
        const sink = self.sink orelse return;
        sink.send(sink.context, signal) catch |err| {
            // A dropped cache update invalidates the peer's view. Start a
            // new application epoch instead of sending dependent deltas.
            self.resync = true;
            return err;
        };
    }
    pub fn indexOf(self: *Service, win: ?*Window) usize {
        var next = self.first;
        var count: usize = 0;
        while (next) |current| : (next = current.next) {
            if (current == win) break;
            if (current.snapshot != null) count += 1;
        }
        return count;
    }
    pub fn ref(self: *Service, a: Allocator, path: Str) !V {
        return V.reference(a, self.bus_name, path);
    }
    pub fn entryRef(self: *Service, a: Allocator, e: ?*const Entry) !V {
        return if (e) |entry| self.ref(a, entry.path) else V.reference(a, "", w.null_path);
    }
    fn resolve(self: *Service, path: Str) !Target {
        if (eq(path, w.root)) return .{};
        if (eq(path, w.cache)) return .{ .is_cache = true };
        if (!std.mem.startsWith(u8, path, w.prefix)) return error.UnknownObject;
        const rest = path[w.prefix.len..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse return error.UnknownObject;
        const serial = std.fmt.parseInt(u64, rest[0..slash], 10) catch return error.UnknownObject;
        const id = std.fmt.parseInt(u64, rest[slash + 1 ..], 10) catch return error.UnknownObject;
        var next = self.first;
        while (next) |win| : (next = win.next) {
            if (win.serial != serial) continue;
            const snap = if (win.snapshot) |*s| s else break;
            const e = snap.find(id) orelse break;
            if (!eq(e.path, path)) break;
            return .{ .window = win, .entry = e };
        }
        return error.UnknownObject;
    }
    fn cacheItems(self: *Service, a: Allocator) !V {
        var list: std.ArrayList(V) = .empty;
        try list.append(a, try (Target{}).cacheItem(self, a));
        var next = self.first;
        while (next) |win| : (next = win.next) if (win.snapshot) |s| {
            for (s.entries) |*e| if (e.visible) {
                try list.append(a, try (Target{ .window = win, .entry = e }).cacheItem(self, a));
            };
        };
        return V.list(w.item, list.items);
    }

    /// All arguments are checked against introspection before dispatch. No
    /// mutation is allowed before checking the complete signature and path.
    pub fn call(self: *Service, a: Allocator, path: Str, interface: Str, member: Str, args: w.Args) !w.Args {
        const target = try self.resolve(path);
        const interfaces = target.interfaces();
        if (eq(interface, w.introspect) and eq(member, "Introspect")) {
            if (args.len != 0) return error.InvalidArgs;
            return w.values(a, &.{V.string(try w.xml(a, interfaces))});
        }
        if (eq(interface, "org.freedesktop.DBus.Peer") and eq(member, "Ping")) {
            if (args.len != 0) return error.InvalidArgs;
            return &.{};
        }
        if (eq(interface, w.properties)) return self.properties(a, target, member, args);
        const iface = w.Interface.from(interface) orelse return error.UnknownInterface;
        if (!interfaces.contains(iface)) return error.UnknownInterface;
        for (iface.methods()) |method| {
            if (!eq(member, method.name)) continue;
            if (!w.check(args, method.input)) return error.InvalidArgs;
            const result = try switch (iface) {
                .cache => w.values(a, &.{try self.cacheItems(a)}),
                .application => w.values(a, &.{V.string(self.options.locale)}),
                .accessible => self.accessible(a, target, member, args),
                else => methods.invoke(self, a, target, iface, member, args),
            };
            std.debug.assert(w.check(result, method.output));
            return result;
        }
        return error.UnknownMethod;
    }
    fn accessible(self: *Service, a: Allocator, t: Target, member: Str, args: w.Args) !w.Args {
        const result = try self.accessibleValue(a, t, member, args);
        return w.values(a, &.{result});
    }
    fn accessibleValue(self: *Service, a: Allocator, t: Target, member: Str, args: w.Args) !V {
        if (eq(member, "GetChildAtIndex")) return try self.entryRef(a, t.child(self, std.math.cast(usize, args[0].i) orelse std.math.maxInt(usize)));
        if (eq(member, "GetChildren")) {
            const list = try a.alloc(V, t.childCount(self));
            if (t.entry) |e| {
                for (list, e.children.items) |*slot, child| slot.* = try self.entryRef(a, child);
            } else {
                var next = self.first;
                var i: usize = 0;
                while (next) |win| : (next = win.next) if (win.snapshot) |snap| {
                    list[i] = try self.entryRef(a, &snap.entries[0]);
                    i += 1;
                };
            }
            return V.list("(so)", list);
        }
        if (eq(member, "GetIndexInParent")) return t.index(self);
        if (eq(member, "GetRole")) return .{ .u = @backingInt(t.role()) };
        if (eq(member, "GetRoleName")) return V.string(t.role().name());
        if (eq(member, "GetLocalizedRoleName")) return V.string(if (t.entry) |e| e.node.role_description orelse t.role().name() else t.role().name());
        if (eq(member, "GetState")) return t.states(a);
        if (eq(member, "GetInterfaces")) return t.interfaceNames(a);
        if (eq(member, "GetApplication")) return self.ref(a, w.root);
        if (eq(member, "GetAttributes")) return methods.attributes(a, t.entry);
        if (eq(member, "GetRelationSet")) return methods.relations(self, a, t.entry);
        return error.UnknownMethod;
    }
    fn properties(self: *Service, a: Allocator, t: Target, member: Str, args: w.Args) !w.Args {
        const all = eq(member, "GetAll");
        const set = eq(member, "Set");
        if (!all and !set and !eq(member, "Get")) return error.UnknownMethod;
        if (!w.check(args, if (all) "s" else if (set) "ssv" else "ss")) return error.InvalidArgs;
        const iface = w.Interface.from(args[0].s) orelse return error.UnknownInterface;
        if (!t.interfaces().contains(iface)) return error.UnknownInterface;
        var list: std.ArrayList(V) = .empty;
        for (iface.props()) |prop| {
            if (!all and !eq(args[1].s, prop.name)) continue;
            if (set) {
                if (!prop.write) return error.PropertyReadOnly;
                const box = args[2].variant;
                if (!eq(box.signature, prop.sig)) return error.InvalidArgs;
                switch (iface) {
                    .application => self.application_id = box.value.i,
                    .value => {
                        const value = box.value.d;
                        const n = t.entry.?.node;
                        if (!std.math.isFinite(value) or value < (n.min_numeric_value orelse -std.math.inf(f64)) or value > (n.max_numeric_value orelse std.math.inf(f64))) return error.InvalidArgs;
                        if (!t.window.?.action(t.entry.?, .set_value, .{ .numeric_value = value })) return error.PropertyReadOnly;
                    },
                    else => return error.PropertyReadOnly,
                }
                return &.{};
            }
            const v = self.property(a, t, iface, prop.name) catch |err| {
                // GetAll only contains readable properties. A direct Get must
                // still tell the client why a declared property is absent.
                if (all and err == error.NotSupported) continue;
                return err;
            };
            const boxed = try v.boxed(a, prop.sig);
            if (!all) return w.values(a, &.{boxed});
            try list.append(a, .{ .entry = try w.values(a, &.{ V.string(prop.name), boxed }) });
        }
        if (!all) return error.UnknownProperty;
        return w.values(a, &.{V.list("{sv}", list.items)});
    }
    fn property(self: *Service, a: Allocator, t: Target, iface: w.Interface, key: Str) !V {
        if (iface == .accessible) {
            if (eq(key, "Name")) return V.string(t.name(self));
            if (eq(key, "Description")) return V.string(t.description());
            if (eq(key, "Parent")) return t.parent(self, a);
            if (eq(key, "ChildCount")) return V.int(t.childCount(self));
            if (eq(key, "Locale")) return V.string(self.options.locale);
            if (eq(key, "AccessibleId")) return V.string(if (t.entry) |e| e.node.author_id orelse "" else "");
            if (eq(key, "HelpText")) return V.string(if (t.entry) |e| e.node.tooltip orelse "" else "");
        }
        if (iface == .application) {
            if (eq(key, "Id")) return V.int(self.application_id);
            if (eq(key, "ToolkitName")) return V.string(self.options.toolkit_name);
            if (eq(key, "Version")) return V.string(self.options.toolkit_version);
            if (eq(key, "AtspiVersion")) return V.string("2.1");
        }
        const e = t.entry orelse return error.UnknownProperty;
        const n = e.node;
        if (iface == .image) {
            if (eq(key, "ImageDescription")) return V.string(t.description());
            // GPUI has no per-image locale. Match the upstream D-Bus error
            // instead of substituting the application's language.
            if (eq(key, "ImageLocale")) return error.NotSupported;
        }
        if (iface == .action) return V.int(roles.actionCount(n));
        if (iface == .selection) {
            var count: usize = 0;
            for (e.children.items) |child| count += @intFromBool(child.isSelected());
            return V.int(count);
        }
        if (iface == .text) {
            const doc = e.doc.?;
            if (eq(key, "CharacterCount")) return V.int(doc.len());
            return if (doc.caret) |i| V.int(i) else .{ .i = -1 };
        }
        if (iface == .value) {
            if (eq(key, "CurrentValue")) return V.number(n.numeric_value.?);
            if (eq(key, "MinimumValue")) return V.number(n.min_numeric_value orelse -std.math.floatMax(f64));
            if (eq(key, "MaximumValue")) return V.number(n.max_numeric_value orelse std.math.floatMax(f64));
            if (eq(key, "MinimumIncrement")) return V.number(n.numeric_value_step orelse 0);
            if (eq(key, "Text")) return V.string(n.value orelse "");
        }
        return error.UnknownProperty;
    }
};
