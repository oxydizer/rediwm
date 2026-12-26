//! Native desktop host for the existing MPRIS lifecycle. Registry references
//! never escape the event-loop callback; consumers copy their presentation.
const std = @import("std");
const wl = @import("wayland").server.wl;
const media = @import("media");
const launch = @import("../session/launch_policy.zig");
const Service = @This();

lifecycle: ?*media.Lifecycle = null,
serial: u64 = 1,
context: ?*anyopaque = null,
changed: ?*const fn (?*anyopaque) void = null,

pub fn allowed(managed: bool, explicit_bus: bool, address: ?[]const u8, runtime: ?[]const u8) bool {
    const bus = address orelse return false;
    if (bus.len == 0) return false;
    if (managed) return true;
    // An ordinary nested compositor must not discover or control the host
    // login's players. Explicit nested D-Bus access must name a single local
    // socket directly within that nested session's own runtime directory.
    if (!explicit_bus) return false;
    const dir = runtime orelse return false;
    if (dir.len <= 1 or !std.fs.path.isAbsolute(dir) or !std.mem.startsWith(u8, bus, "unix:path=")) return false;
    const path = bus["unix:path=".len..];
    if (!std.mem.startsWith(u8, path, dir) or path.len <= dir.len or path[dir.len] != '/') return false;
    const name = path[dir.len + 1 ..];
    return name.len > 0 and std.mem.indexOfAny(u8, name, "/,;% \t\n") == null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

pub fn start(self: *Service, allocator: std.mem.Allocator, loop: *wl.EventLoop, env: std.process.Environ, managed: bool) !void {
    const addresses = env.getPosix("DBUS_SESSION_BUS_ADDRESS");
    if (self.lifecycle != null or !allowed(managed, launch.isTruthy(env.getPosix("REDIWM_FORCE_DBUS")), addresses, env.getPosix("XDG_RUNTIME_DIR"))) return;
    self.lifecycle = try media.Lifecycle.create(allocator, loop, addresses.?, self, registryChanged);
}

fn registryChanged(context: ?*anyopaque, _: *const media.Registry) void {
    const self: *Service = @ptrCast(@alignCast(context.?));
    self.serial +%= 1;
    if (self.changed) |changed| changed(self.context);
}

pub fn client(self: *Service) ?*media.Client {
    const lifecycle = self.lifecycle orelse return null;
    return lifecycle.active();
}

pub fn command(self: *Service, token: ?u64, action: media.Client.Command) bool {
    const active = self.client() orelse return false;
    active.command(token, action, null, completed) catch return false;
    return true;
}

fn completed(_: ?*anyopaque, result: media.Client.CommandResult) void {
    if (result != .accepted) std.log.scoped(.native_media).debug("media command completion: {t}", .{result});
}

pub fn deinit(self: *Service) void {
    if (self.lifecycle) |lifecycle| {
        self.lifecycle = null;
        self.changed = null;
        lifecycle.destroy();
    }
}

test "native media service only enables an explicit private nested bus or a managed seat" {
    try std.testing.expect(!allowed(false, false, "unix:path=/tmp/inner/bus", "/tmp/inner"));
    try std.testing.expect(!allowed(false, true, "unix:path=/tmp/outer/bus", "/tmp/inner"));
    try std.testing.expect(!allowed(false, true, "unix:path=/tmp/inner/../bus", "/tmp/inner"));
    try std.testing.expect(!allowed(false, true, "unix:path=/tmp/inner/bus;unix:path=/run/user/1000/bus", "/tmp/inner"));
    try std.testing.expect(allowed(false, true, "unix:path=/tmp/inner/bus", "/tmp/inner"));
    try std.testing.expect(allowed(true, false, "unix:path=/run/user/1000/bus", null));
    try std.testing.expect(!allowed(true, false, "", null));
}

test "native media service maps playback keys and rejects submission without a player" {
    const keys = [_]u32{ 0x1008ff14, 0x1008ff31, 0x1008ff15, 0x1008ff17, 0x1008ff16 };
    const actions = [_]media.Action{ .play_pause, .pause, .stop, .next, .previous };
    var service: Service = .{};
    for (keys, actions) |key, action| {
        try std.testing.expectEqual(@as(?media.Action, action), media.keyAction(key));
        try std.testing.expect(!service.command(null, .{ .playback = action }));
    }
    try std.testing.expect(media.keyAction(0x1008ff13) == null);
}
