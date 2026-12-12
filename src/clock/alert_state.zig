//! One bounded packet per action or snapshot. The owner's disk formats
//! deliberately separate per-display timers from persistent user alarms.
const std = @import("std");
const c = @import("c_gfx");
const kit = @import("app_kit");
const platform = @import("platform");
const launch_policy = @import("../session/launch_policy.zig");
const model = @import("alert_model.zig");
const Zone = @import("timezone.zig").Zone;
const a = std.heap.c_allocator;
pub const max_packet = 32768;
const max_epoch_s = @divFloor(std.math.maxInt(i64), std.time.ns_per_s);
// Allow room for the next weekly recurrence and a time zone offset.
const max_handled_day = @divFloor(max_epoch_s, std.time.s_per_day) - 9;

pub const Snapshot = struct {
    version: u8,
    next_id: u32 = 1,
    failed: bool = false,
    timer: model.Timer = .{},
    chime: bool = false,
    alarms: []const model.Alarm,
    zone: []const u8 = "",

    pub fn make(state: *const model.State) Snapshot {
        return .{
            .version = 1,
            .next_id = state.next_id,
            .timer = state.timer,
            .alarms = state.alarms[0..state.count],
            .chime = state.chime,
        };
    }

    pub fn decode(self: Snapshot) !model.State {
        if (self.version != 1 or self.alarms.len > model.max_alarms or !self.timer.valid()) return error.InvalidState;
        var result: model.State = .{ .timer = self.timer, .chime = self.chime, .next_id = self.next_id };
        for (self.alarms) |alarm| {
            if (!alarm.valid() or alarm.id == 0 or result.index(alarm.id) != null or
                alarm.last_day < -1 or alarm.last_day > max_handled_day or
                alarm.next_s < 0 or alarm.next_s > max_epoch_s or
                (alarm.next_s != 0) != (alarm.enabled or alarm.snoozed)) return error.InvalidState;
            result.alarms[result.count] = alarm;
            result.count += 1;
        }
        return result;
    }
};

pub fn send(fd: c_int, payload: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, payload, .{});
    defer a.free(bytes);
    if (bytes.len > max_packet or c.send(fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL) != bytes.len) return error.SendFailed;
}

pub fn read(fd: c_int, buffer: []u8) ![]const u8 {
    const got = c.recv(fd, buffer.ptr, buffer.len, c.MSG_TRUNC);
    if (got <= 0 or got > buffer.len) return error.ReadFailed;
    return buffer[0..@intCast(got)];
}

pub fn trusted(fd: c_int) bool {
    const peer = platform.peer.of(fd) orelse return false;
    return peer.uid == c.getuid() and !(platform.peer.sandboxed(fd) catch true);
}

pub const Endpoint = struct {
    address: c.struct_sockaddr_un,
    display_hash: u64,

    pub fn init(env: std.process.Environ) !Endpoint {
        const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
        var stat: c.struct_stat = undefined;
        if (!std.fs.path.isAbsolute(runtime) or c.lstat(runtime.ptr, &stat) != 0 or
            stat.st_mode & c.S_IFMT != c.S_IFDIR or stat.st_uid != c.getuid() or stat.st_mode & 0o077 != 0)
            return error.RuntimeDirectoryNotPrivate;
        const display = env.getPosix("WAYLAND_DISPLAY") orelse "wayland-0";
        const hash = std.hash.Wyhash.hash(0, display);
        var address = std.mem.zeroes(c.struct_sockaddr_un);
        address.sun_family = c.AF_UNIX;
        _ = try std.fmt.bufPrintSentinel(&address.sun_path, "{s}/clock-{x}.sock", .{ runtime, hash }, 0);
        return .{ .address = address, .display_hash = hash };
    }

    pub fn path(self: *const Endpoint) [:0]const u8 {
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.address.sun_path)), 0);
    }

    pub fn open() !c_int {
        const fd = c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_NONBLOCK | c.SOCK_CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        return fd;
    }
};

/// A stale runtime file can survive SIGTERM at logout, and the next display
/// may reuse the same socket name. Reuse a countdown only while the display
/// socket itself is the same, even for paused timers.
fn displaySession(env: std.process.Environ) !u64 {
    const display = env.getPosix("WAYLAND_DISPLAY") orelse "wayland-0";
    const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
    var path: [std.posix.PATH_MAX]u8 = undefined;
    const file = if (std.fs.path.isAbsolute(display)) display else try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ runtime, display }, 0);
    var meta: c.struct_stat = undefined;
    if (c.stat(file.ptr, &meta) != 0 or meta.st_mode & c.S_IFMT != c.S_IFSOCK) return error.NoDisplay;
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.asBytes(&meta.st_dev));
    hash.update(std.mem.asBytes(&meta.st_ino));
    hash.update(std.mem.asBytes(&meta.st_ctim.tv_sec));
    hash.update(std.mem.asBytes(&meta.st_ctim.tv_nsec));
    return hash.final();
}

pub const Store = struct {
    alarms: []const u8,
    timer: []const u8,
    io: std.Io,
    session: u64,

    pub fn init(process: std.process.Init, endpoint: *const Endpoint) !Store {
        const env = process.minimal.environ;
        const session = try displaySession(env);
        var view = launch_policy.viewFromEnviron(env);
        // Every client has a display, even when the compositor is on DRM.
        view.host_display = null;
        var name: [80]u8 = undefined;
        const alarm_file = if (launch_policy.isNested(view))
            try std.fmt.bufPrint(&name, "clock/nested-{x}.json", .{endpoint.display_hash})
        else
            "clock/alarms.json";
        const alarms = try kit.state.path(a, env, alarm_file) orelse return error.NoStateHome;
        errdefer a.free(alarms);
        const timer = try std.fmt.allocPrint(a, "{s}.timer", .{endpoint.path()});
        return .{ .alarms = alarms, .timer = timer, .io = process.io, .session = session };
    }

    pub fn deinit(self: Store) void {
        a.free(self.alarms);
        a.free(self.timer);
    }

    fn load(self: Store, comptime T: type, path: []const u8) !?std.json.Parsed(T) {
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(max_packet)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer a.free(bytes);
        return try std.json.parseFromSlice(T, a, bytes, .{ .allocate = .alloc_always });
    }

    pub fn restore(self: Store, zone: *Zone) !model.State {
        var state: model.State = .{};
        if (try self.load(Snapshot, self.alarms)) |saved| {
            defer saved.deinit();
            state = try saved.value.decode();
            if (!std.mem.eql(u8, saved.value.zone, zone.identifier())) state.refreshZone(model.Moment.now(), zone);
        }
        state.timer = .{};
        if (try self.load(model.Timer, self.timer)) |saved| {
            defer saved.deinit();
            if (saved.value.session != self.session) {
                self.clearTimer();
                return state;
            }
            if (!saved.value.valid()) return error.InvalidTimer;
            state.timer = saved.value;
        }
        return state;
    }

    pub fn saveAlarms(self: Store, state: *const model.State, zone: *Zone) !void {
        var snapshot = Snapshot.make(state);
        snapshot.zone = zone.identifier();
        snapshot.timer = .{};
        const data = try std.json.Stringify.valueAlloc(a, snapshot, .{});
        defer a.free(data);
        try kit.state.write(self.io, self.alarms, data);
    }

    pub fn saveTimer(self: Store, timer: model.Timer) !void {
        var saved = timer;
        saved.session = self.session;
        const data = try std.json.Stringify.valueAlloc(a, saved, .{});
        defer a.free(data);
        try kit.state.write(self.io, self.timer, data);
    }

    pub fn clearTimer(self: Store) void {
        std.Io.Dir.cwd().deleteFile(self.io, self.timer) catch {};
    }
};

test "a snapshot owns its labels and rejects invalid deadlines and duplicate IDs" {
    const testing = std.testing;
    var state: model.State = .{ .count = 1 };
    state.alarms[0] = .{ .id = 77, .next_s = 3600 };
    state.alarms[0].setLabel("Café");
    const data = try std.json.Stringify.valueAlloc(testing.allocator, Snapshot.make(&state), .{});
    defer testing.allocator.free(data);
    const decoded = try std.json.parseFromSlice(Snapshot, testing.allocator, data, .{});
    defer decoded.deinit();
    const copy = try decoded.value.decode();
    try testing.expectEqualStrings("Café", copy.alarms[0].label());
    state.alarms[1] = state.alarms[0];
    state.count = 2;
    try testing.expectError(error.InvalidState, Snapshot.make(&state).decode());
    state.count = 1;
    state.timer = .{ .mode = .running, .duration_s = 20, .deadline_ms = std.math.maxInt(i64) };
    try testing.expectError(error.InvalidState, Snapshot.make(&state).decode());
    state.timer = .{};
    state.alarms[0].next_s = std.math.maxInt(i64);
    try testing.expectError(error.InvalidState, Snapshot.make(&state).decode());
}
