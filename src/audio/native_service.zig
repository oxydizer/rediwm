//! The native shell owns the existing asynchronous Pulse/PipeWire manager.
//! Do not connect a nested test to the real login's sound server.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const Audio = @import("pipewire.zig").AudioManager;
const Snapshot = @import("../volume_snapshot.zig").Snapshot;
const defaultDevice = @import("../volume_snapshot.zig").defaultDevice;
const launch = @import("../session/launch_policy.zig");
const Service = @This();

manager: ?*Audio = null,
source: ?*wl.EventSource = null,
snapshot: Snapshot = .{},
context: ?*anyopaque = null,
changed: ?*const fn (?*anyopaque) void = null,
/// The user is changing the output volume. The new level comes with `changed`.
asked: ?*const fn (?*anyopaque) void = null,

pub fn allowed(managed_seat: bool, private_test: bool, address: ?[]const u8, runtime: ?[]const u8) bool {
    if (managed_seat) return true;
    if (!private_test) return false;
    const server = address orelse return false;
    const directory = runtime orelse return false;
    if (directory.len <= 1 or !std.fs.path.isAbsolute(directory) or !std.mem.startsWith(u8, server, "unix:")) return false;
    const socket = server["unix:".len..];
    if (!std.mem.startsWith(u8, socket, directory) or socket.len <= directory.len or socket[directory.len] != '/') return false;
    const relative = socket[directory.len + 1 ..];
    // Only one explicit local socket below the disposable runtime. Never
    // accept a server list, a relative path or a socket outside that root.
    if (std.mem.eql(u8, relative, "pulse/native")) return true;
    return relative.len > 0 and std.mem.indexOfAny(u8, relative, "/ ,\t\n") == null and
        !std.mem.eql(u8, relative, ".") and !std.mem.eql(u8, relative, "..");
}

pub fn start(self: *Service, allocator: std.mem.Allocator, loop: *wl.EventLoop, env: std.process.Environ, managed_seat: bool, primary_login: bool) !void {
    // A managed seat only honors the fixture flag under the KMS interposer.
    const live_for_fixture = primary_login or (managed_seat and !launch.simulatedKmsFixture(env));
    if (launch.fixtureDisablesAudio(env, live_for_fixture)) return;
    if (!allowed(managed_seat, launch.isTruthy(env.getPosix("REDIWM_NATIVE_AUDIO_TEST_PRIVATE")), env.getPosix("PULSE_SERVER"), env.getPosix("PIPEWIRE_RUNTIME_DIR") orelse env.getPosix("XDG_RUNTIME_DIR"))) return;
    if (self.manager != null) return;
    const fd = platform.wake.create() orelse return error.AudioWakeUnavailable;
    errdefer _ = std.posix.system.close(fd);
    const manager = try Audio.createAsync(allocator, managed_seat and primary_login and launch.wantsBassFilter(env.getPosix("REDIWM_BASS_FILTER"), true));
    errdefer manager.deinit();
    // The manager owns the fd only after successful registration. Remove the
    // Wayland source before joining and destroying the audio thread.
    self.source = try loop.addFd(*Service, fd, .{ .readable = true }, wake, self);
    manager.setWakeFd(fd);
    self.manager = manager;
    _ = self.refresh();
}

fn wake(fd: c_int, _: wl.EventMask, self: *Service) c_int {
    platform.wake.drain(fd);
    _ = self.refresh();
    return 0;
}

pub fn refresh(self: *Service) bool {
    const manager = self.manager orelse return false;
    if (!self.snapshot.refresh(manager)) return false;
    if (self.changed) |changed| changed(self.context);
    return true;
}

pub fn deinit(self: *Service) void {
    if (self.source) |source| source.remove();
    self.source = null;
    if (self.manager) |manager| manager.deinit();
    self.manager = null;
    self.snapshot = .{};
}

pub fn available(self: *const Service, action: Audio.HardwareAction) bool {
    if (!self.snapshot.connected) return false;
    return defaultDevice(if (action == .mic_mute) self.snapshot.inputs() else self.snapshot.outputs()) != null;
}

pub fn hardware(self: *Service, action: Audio.HardwareAction) bool {
    if (!self.available(action)) return false;
    const manager = self.manager orelse return false;
    if (action != .mic_mute) self.outputAsked();
    // Serialize with server readback, not the displayed volume (which can
    // lag behind rapid key presses).
    manager.hardwareAction(action);
    return true;
}

pub fn outputAsked(self: *const Service) void {
    if (self.asked) |asked| asked(self.context);
}

pub fn keyAction(route: @import("config").keybinds.routes.Route) ?Audio.HardwareAction {
    const routes = @import("config").keybinds.routes;
    return switch (route) {
        .hardware => |control| switch (control) {
            .audio => |audio| routes.namedEnum(Audio.HardwareAction, audio),
            .brightness => null,
        },
        else => null,
    };
}

test "native audio service never connects nested sessions to an inherited server" {
    try std.testing.expect(!allowed(false, false, "unix:/tmp/test/private", "/tmp/test"));
    try std.testing.expect(!allowed(false, true, null, "/tmp/test"));
    try std.testing.expect(!allowed(false, true, "unix:/tmp/test2/private", "/tmp/test"));
    try std.testing.expect(!allowed(false, true, "unix:/tmp/test/../host", "/tmp/test"));
    try std.testing.expect(!allowed(false, true, "unix:/tmp/test/a unix:/run/user/1000/pulse/native", "/tmp/test"));
    try std.testing.expect(allowed(false, true, "unix:/tmp/test/private", "/tmp/test"));
    try std.testing.expect(allowed(false, true, "unix:/tmp/test/pulse/native", "/tmp/test"));
    try std.testing.expect(allowed(true, false, null, null));
}

test "native audio service actions require a confirmed default device" {
    var service: Service = .{};
    try std.testing.expect(!service.available(.volume_up));
    service.snapshot.connected = true;
    try std.testing.expect(!service.available(.volume_mute));
    try std.testing.expect(!service.available(.mic_mute));
    service.snapshot.sink_count = 1;
    service.snapshot.sinks[0] = .{ .index = 1, .key = .{}, .description = .{}, .volume = 0.5, .muted = false, .is_default = true };
    try std.testing.expect(service.available(.volume_down));
    try std.testing.expect(!service.available(.mic_mute));
    try std.testing.expect(!service.hardware(.volume_down)); // test never touches a real audio server
    service.snapshot.connected = false;
    try std.testing.expect(!service.available(.volume_up));
    try std.testing.expectEqual(@as(?Audio.HardwareAction, .mic_mute), keyAction(@import("config").keybinds.routes.resolve(.mic_mute)));
    try std.testing.expectEqual(@as(?Audio.HardwareAction, null), keyAction(@import("config").keybinds.routes.resolve(.toggle_emoji)));
}

test "native audio service disabled simulated managed fixture creates no manager or wake source" {
    const env: std.process.Environ = .{ .block = .{ .slice = &.{
        "REDIWM_TEST_NO_AUDIO=1",     "LIBSEAT_BACKEND=fixture",
        "REDIWM_TEST_KMS_CASE=input", "REDIWM_TEST_SEAT_FD=8",
    } } };
    var service: Service = .{};
    defer service.deinit();
    // A real backend start would need a Wayland loop. The fixture policy
    // must return before allocating a manager, thread, wake fd or timer.
    for (0..3) |_| {
        try service.start(std.testing.allocator, undefined, env, true, false);
        try std.testing.expect(service.manager == null and service.source == null);
        try std.testing.expect(!service.refresh());
        try std.testing.expect(!service.available(.volume_up));
    }
}
