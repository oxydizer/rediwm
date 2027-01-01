//! Settings' connection to the compositor (`REDIWM_SOCKET`): the state the
//! config file does not hold, a nudge when it changes, and the few changes
//! only the compositor can make (`ipc/protocol_settings.zig`).
//!
//! Every page works without it: the state stays at its defaults, and saved
//! settings still reach the compositor through the config file.
const std = @import("std");
const wl = @import("wayland").server.wl;
const c = @import("c");
const types = @import("../ipc/protocol_settings.zig");
const Host = @import("Host.zig");
const a = std.heap.c_allocator;
const log = std.log.scoped(.settings);
const Link = @This();

const event_id = 1;
const state_id = 2;
/// The compositor refuses longer requests.
const max_request = 60 * 1024;
const max_reply = 4 * 1024 * 1024;
const first_state_ms = 1500;

pub const Done = *const fn (*Host, anyerror!void) void;
const Waiting = struct { id: i64, done: Done };

server: *Host = undefined,
fd: c_int = -1,
source: ?*wl.EventSource = null,
input: std.ArrayList(u8) = .empty,
output: std.ArrayList(u8) = .empty,
/// Owns `server.state`; replaced with it.
arena: ?std.heap.ArenaAllocator = null,
waiting: std.ArrayList(Waiting) = .empty,
next_id: i64 = 16,
asked: bool = false,
/// Something changed after the pending question was asked.
stale: bool = false,

/// Asks for the state and waits briefly, so the first page is complete.
pub fn connect(self: *Link, server: *Host) void {
    self.server = server;
    self.open() catch |err| {
        log.info("no compositor to ask ({s}); showing saved settings only", .{@errorName(err)});
        return;
    };
    self.send(.{ .version = 1, .id = @as(i64, event_id), .command = "event_stream", .params = .{ .events = [_][]const u8{"settings_changed"} } }) catch return;
    self.refresh();
    const step_ms = 50;
    var left: c_int = first_state_ms;
    while (self.fd >= 0 and self.asked and left > 0) : (left -= step_ms) {
        var fds = [_]c.struct_pollfd{.{ .fd = self.fd, .events = c.POLLIN, .revents = 0 }};
        if (c.poll(&fds, 1, step_ms) > 0) self.receive();
    }
}

fn open(self: *Link) !void {
    const server = self.server;
    var path_buf: [108]u8 = undefined;
    const path = server.environ.getPosix("REDIWM_SOCKET") orelse blk: {
        const runtime = server.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.NoSocket;
        const display = server.environ.getPosix("WAYLAND_DISPLAY") orelse return error.NoSocket;
        break :blk std.fmt.bufPrint(&path_buf, "{s}/rediwm-{s}.sock", .{ runtime, display }) catch return error.NoSocket;
    };
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (path.len == 0 or path.len >= addr.path.len) return error.NoSocket;
    @memcpy(addr.path[0..path.len], path);
    const fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.NoSocket;
    errdefer _ = c.close(fd);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) != 0) return error.NoCompositor;
    _ = c.fcntl(fd, c.F_SETFL, c.fcntl(fd, c.F_GETFL) | c.O_NONBLOCK);
    self.fd = fd;
    self.source = server.wl_server.loop.addFd(*Link, fd, .{ .readable = true }, ready, self) catch return error.NoLoop;
}

pub fn deinit(self: *Link) void {
    self.close();
    self.input.deinit(a);
    self.output.deinit(a);
    self.waiting.deinit(a);
    if (self.arena) |*arena| arena.deinit();
}

fn close(self: *Link) void {
    if (self.source) |source| source.remove();
    self.source = null;
    if (self.fd >= 0) _ = c.close(self.fd);
    self.fd = -1;
    self.asked = false;
    // A callback may ask again; it finds the link closed.
    const waiting = self.waiting.toOwnedSlice(a) catch return;
    defer a.free(waiting);
    for (waiting) |entry| entry.done(self.server, error.Disconnected);
}

pub fn connected(self: *const Link) bool {
    return self.fd >= 0;
}

pub fn idle(self: *const Link) bool {
    return !self.asked and !self.stale and self.waiting.items.len == 0 and self.output.items.len == 0;
}

/// A one-shot snapshot for System Information, separate from the cached
/// Settings state. Ordinary Settings requests do not enable GPU timing.
pub fn requestDiagnostics(self: *Link) !i64 {
    const id = self.next_id;
    self.next_id += 1;
    try self.send(.{ .version = 1, .id = id, .command = "get_settings_state", .params = .{ .diagnostics = true } });
    return id;
}

pub fn refresh(self: *Link) void {
    if (self.fd < 0) return;
    if (self.asked) {
        self.stale = true;
        return;
    }
    self.stale = false;
    self.send(.{ .version = 1, .id = @as(i64, state_id), .command = "get_settings_state" }) catch return;
    self.asked = true;
}

/// Asks the compositor to do something; `done` hears how it went.
pub fn act(self: *Link, action: types.Action, done: ?Done) void {
    self.request(action, done) catch |err| {
        if (done) |callback| callback(self.server, err) else log.warn("could not ask the compositor: {s}", .{@errorName(err)});
    };
}

/// Config text to show without saving, until `end_preview`.
pub fn preview(self: *Link, text: []const u8) !void {
    try self.request(.{ .preview = text }, null);
}

/// Starts a program as the shell would: in its own app scope, outliving Settings.
pub fn launch(self: *Link, argv: []const []const u8) void {
    if (self.fd < 0) return;
    self.next_id += 1;
    self.send(.{ .version = 1, .id = self.next_id, .command = "spawn", .params = .{ .argv = argv } }) catch |err|
        log.warn("could not start {s}: {s}", .{ argv[0], @errorName(err) });
}

fn request(self: *Link, action: types.Action, done: ?Done) !void {
    if (self.fd < 0) return error.Disconnected;
    const id = self.next_id;
    if (done) |callback| try self.waiting.append(a, .{ .id = id, .done = callback });
    errdefer if (done != null) {
        _ = self.waiting.pop();
    };
    try self.send(.{ .version = 1, .id = id, .command = "settings_action", .params = .{ .action = action } });
    self.next_id += 1;
}

fn send(self: *Link, message: anytype) !void {
    const line = try std.json.Stringify.valueAlloc(a, message, .{});
    defer a.free(line);
    if (line.len > max_request) return error.RequestTooLong;
    try self.output.ensureUnusedCapacity(a, line.len + 1);
    self.output.appendSliceAssumeCapacity(line);
    self.output.appendAssumeCapacity('\n');
    self.flush();
}

fn flush(self: *Link) void {
    var sent: usize = 0;
    while (sent < self.output.items.len) {
        const rest = self.output.items[sent..];
        const got = c.send(self.fd, rest.ptr, rest.len, c.MSG_NOSIGNAL);
        if (got < 0) switch (std.posix.errno(got)) {
            .INTR => continue,
            .AGAIN => break,
            // The reader sees the hangup and closes.
            else => {
                sent = self.output.items.len;
                break;
            },
        };
        sent += @intCast(got);
    }
    self.output.replaceRangeAssumeCapacity(0, sent, &.{});
    if (self.source) |source| source.fdUpdate(.{ .readable = true, .writable = self.output.items.len > 0 }) catch {};
}

fn ready(_: c_int, mask: wl.EventMask, self: *Link) c_int {
    if (mask.writable) self.flush();
    if (mask.readable or mask.hangup or mask.@"error") self.receive();
    return 0;
}

fn receive(self: *Link) void {
    var ended = false;
    while (true) {
        self.input.ensureUnusedCapacity(a, 16 * 1024) catch break;
        const space = self.input.unusedCapacitySlice();
        const got = c.recv(self.fd, space.ptr, space.len, 0);
        if (got < 0) switch (std.posix.errno(got)) {
            .INTR => continue,
            .AGAIN => break,
            else => {
                ended = true;
                break;
            },
        };
        if (got == 0) {
            ended = true;
            break;
        }
        self.input.items.len += @intCast(got);
        if (self.input.items.len > max_reply) {
            ended = true;
            break;
        }
    }
    while (std.mem.indexOfScalar(u8, self.input.items, '\n')) |end| {
        // Own the line: a callback may run anything.
        const line = a.dupe(u8, self.input.items[0..end]) catch break;
        defer a.free(line);
        self.input.replaceRangeAssumeCapacity(0, end + 1, &.{});
        self.take(line) catch |err| log.warn("unexpected answer from the compositor: {s}", .{@errorName(err)});
    }
    if (ended) self.close();
}

const Reply = struct {
    id: ?i64 = null,
    Ok: ?std.json.Value = null,
    Err: ?[]const u8 = null,
    SettingsChanged: ?struct { locked: bool = false } = null,
};

fn take(self: *Link, line: []const u8) !void {
    const server = self.server;
    var arena = std.heap.ArenaAllocator.init(a);
    var kept = false;
    defer if (!kept) arena.deinit();
    const reply = try std.json.parseFromSliceLeaky(Reply, arena.allocator(), line, .{ .ignore_unknown_fields = true });
    if (reply.SettingsChanged) |event| {
        const was = server.locker != null;
        server.locker = if (event.locked) {} else null;
        if (event.locked and !was) if (server.input.open_control_center) |cc| cc.sessionLocked();
        if (!event.locked) self.refresh();
        return;
    }
    const id = reply.id orelse return;
    if (server.input.open_control_center) |cc| {
        const client = &cc.system_info.client;
        if (client.query == id) {
            const snapshot = if (reply.Ok) |ok| blk: {
                if (ok != .object) break :blk server.state;
                const value = ok.object.get("SettingsState") orelse break :blk server.state;
                break :blk std.json.parseFromValueLeaky(types.State, arena.allocator(), value, .{ .ignore_unknown_fields = true }) catch server.state;
            } else server.state;
            client.received(cc, snapshot);
            return;
        }
    }
    if (id == state_id) {
        self.asked = false;
        defer if (self.stale) self.refresh();
        const ok = reply.Ok orelse return;
        if (ok != .object) return error.InvalidState;
        const value = ok.object.get("SettingsState") orelse return error.InvalidState;
        server.state = try std.json.parseFromValueLeaky(types.State, arena.allocator(), value, .{ .ignore_unknown_fields = true });
        server.followMode();
        if (self.arena) |*old| {
            // The open page may still point into the old answer until it is rebuilt.
            if (server.input.open_control_center) |cc| cc.retireState(old.*) else old.deinit();
        }
        self.arena = arena;
        kept = true;
        if (server.input_sources) |sources| sources.follow(server.state.active_layout);
        server.settingsChanged();
        return;
    }
    for (self.waiting.items, 0..) |entry, i| {
        if (entry.id != id) continue;
        _ = self.waiting.orderedRemove(i);
        entry.done(server, if (reply.Err) |message| failure(message) else {});
        return;
    }
}

fn failure(message: []const u8) anyerror {
    inline for (.{ error.OutputSaveFailed, error.SessionLocked, error.UnknownOutput, error.Busy, error.DeviceRefused, error.DeviceUnsupported, error.DeviceNotRestored, error.SoundPlayersBusy, error.SoundQueueFull, error.SoundEventDisabled, error.SoundEventUnavailable }) |err|
        if (std.mem.eql(u8, message, @errorName(err))) return err;
    return error.Refused;
}
