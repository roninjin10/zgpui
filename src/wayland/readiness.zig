//! Level-triggered readiness for a Wayland display socket and its transfer
//! pipes. Hand one descriptor to the platform dispatcher. Dispatch must
//! distinguish a pipe wake from a readable display before wl_display_read_events.
const std = @import("std");
const os = @import("builtin").os.tag;
const c = std.c;
const linux = std.os.linux;
const Backend = if (os == .linux) Epoll else Kqueue;
const POLL = std.posix.POLL;

pub const Set = struct {
    fd: i32,
    display_events: i16 = 0,

    pub fn init() !Set {
        return .{ .fd = try Backend.create() };
    }
    pub fn deinit(self: Set) void {
        _ = std.posix.system.close(self.fd);
    }
    pub fn display(self: *Set, fd: i32, events: i16) bool {
        if (self.display_events == events) return true;
        if (!Backend.update(self.fd, fd, self.display_events, events, true)) return false;
        self.display_events = events;
        return true;
    }
    pub fn displayReady(self: Set, ready: i16) i16 {
        if (ready & POLL.IN == 0) return ready;
        return Backend.ready(self.fd);
    }
};

/// Explicit removal also handles pipes with another copy at the sender.
pub const Watch = struct {
    set: ?i32 = null,
    events: i16 = 0,

    pub fn add(self: *Watch, set: i32, fd: i32, events: i16) bool {
        if (self.set != null) return true;
        if (!Backend.update(set, fd, 0, events, false)) return false;
        self.* = .{ .set = set, .events = events };
        return true;
    }
    pub fn remove(self: Watch, fd: i32) void {
        if (self.set) |set| _ = Backend.update(set, fd, self.events, 0, false);
    }
};

const Epoll = struct {
    fn create() !i32 {
        const fd = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) return error.CannotCreatePollSet;
        return @intCast(fd);
    }
    fn update(set: i32, fd: i32, old: i16, events: i16, display: bool) bool {
        if (events == 0) return linux.epoll_ctl(set, linux.EPOLL.CTL_DEL, fd, null) == 0;
        const op: u32 = if (old == 0) linux.EPOLL.CTL_ADD else linux.EPOLL.CTL_MOD;
        var entry: linux.epoll_event = .{ .events = @intCast(events), .data = .{ .u64 = @intFromBool(display) } };
        return linux.epoll_ctl(set, op, fd, &entry) == 0;
    }
    fn ready(set: i32) i16 {
        var events: [32]linux.epoll_event = undefined;
        while (true) {
            const count = linux.epoll_wait(set, &events, events.len, 0);
            switch (linux.errno(count)) {
                .INTR => continue,
                .SUCCESS => {},
                else => return POLL.ERR,
            }
            for (events[0..count]) |entry| if (entry.data.u64 == 1) {
                return @intCast(entry.events & (linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.ERR | linux.EPOLL.HUP));
            };
            return 0;
        }
    }
};

const Kqueue = struct {
    extern "c" fn kqueuex(flags: c_uint) c_int;
    fn create() !i32 {
        // FreeBSD sys/event.h KQUEUE_CLOEXEC. Use the atomic operation to
        // avoid leaking a descriptor to a concurrent desktop launcher.
        if (os == .freebsd) {
            const fd = kqueuex(1);
            if (fd < 0) return error.CannotCreatePollSet;
            return fd;
        }
        const fd = c.kqueue();
        if (fd < 0) return error.CannotCreatePollSet;
        errdefer _ = c.close(fd);
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, 1)) < 0) return error.CannotSetCloseOnExec;
        return fd;
    }
    fn update(set: i32, fd: i32, old: i16, events: i16, display: bool) bool {
        // On BSD, reading and writing are independent filters. Leaving the
        // write filter armed after a successful flush would spin forever.
        inline for (.{ POLL.IN, POLL.OUT }, .{ c.EVFILT.READ, c.EVFILT.WRITE }) |mask, filter| {
            if ((old ^ events) & mask != 0) {
                const change: c.Kevent = .{
                    .ident = @intCast(fd),
                    .filter = filter,
                    .flags = if (events & mask != 0) c.EV.ADD else c.EV.DELETE,
                    .fflags = 0,
                    .data = 0,
                    .udata = @intFromBool(display),
                };
                var unused: [0]c.Kevent = .{};
                while (c.kevent(set, @as(*const [1]c.Kevent, &change), 1, &unused, 0, null) < 0) {
                    if (c.errno(@as(c_int, -1)) != .INTR) return false;
                }
            }
        }
        return true;
    }
    fn ready(set: i32) i16 {
        var events: [32]c.Kevent = undefined;
        const zero: c.timespec = .{ .sec = 0, .nsec = 0 };
        while (true) {
            const count = c.kevent(set, &.{}, 0, &events, events.len, &zero);
            if (count < 0) {
                if (c.errno(count) == .INTR) continue;
                return POLL.ERR;
            }
            var result: i16 = 0;
            for (events[0..@intCast(count)]) |event| {
                if (event.udata != 1) continue;
                if (event.filter == c.EVFILT.READ) result |= POLL.IN;
                if (event.filter == c.EVFILT.WRITE) result |= POLL.OUT;
                if (event.flags & c.EV.EOF != 0) result |= POLL.HUP;
                if (event.flags & c.EV.ERROR != 0) result |= POLL.ERR;
            }
            return result;
        }
    }
};

test "Wayland poll set distinguishes pipe activity, display backpressure, EOF and detached transfers" {
    if (os != .freebsd and os != .linux and os != .macos) return error.SkipZigTest;
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    const t = std.testing;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    var closed = false;
    defer if (!closed) {
        _ = c.close(pair[1]);
    };
    var pipe: [2]i32 = undefined;
    try t.expectEqual(0, c.pipe(&pipe));
    defer for (pipe) |fd| {
        _ = c.close(fd);
    };
    var set = try Set.init();
    defer set.deinit();
    try t.expect(c.fcntl(set.fd, c.F.GETFD, @as(c_int, 0)) & 1 != 0);
    try t.expect(set.display(pair[0], POLL.IN));
    try t.expectEqual(0, set.displayReady(POLL.IN));
    var watch: Watch = .{};
    try t.expect(watch.add(set.fd, pipe[1], POLL.OUT));
    try t.expectEqual(0, set.displayReady(POLL.IN));
    watch.remove(pipe[1]);
    try t.expect(set.display(pair[0], POLL.IN | POLL.OUT));
    try t.expectEqual(POLL.OUT, set.displayReady(POLL.IN));
    try t.expect(set.display(pair[0], POLL.IN));
    try t.expectEqual(0, set.displayReady(POLL.IN));
    try t.expectEqual(1, c.write(pair[1], "x", 1));
    try t.expectEqual(POLL.IN, set.displayReady(POLL.IN));
    _ = c.close(pair[1]);
    closed = true;
    try t.expect(set.displayReady(POLL.IN) & POLL.HUP != 0);
}
