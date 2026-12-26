//! Noninstalled synthetic session-owner harness. This is not rediwm-session
//! and never verifies a real login, reads a real vault or accepts bus clients.
//! It exercises the actual primary lease type with a disposable fake login
//! backend, dedicated child custody and actual non-activating bus probes.
const std = @import("std");
const supervisor = @import("session/secret_service_supervision.zig");
const publication = @import("session/publication.zig");
const protocol = @import("secret_service/lifecycle_channel.zig");
const c = std.c;

const bus_name = "org.rediwm.SecretService.VaultFixture";
const FixtureBus = struct {
    conflict_detected: bool = false,
    pub fn conflict(self: *FixtureBus, _: std.mem.Allocator, _: []const u8) !?[]const u8 {
        return if (self.conflict_detected) "synthetic-other-login" else null;
    }
    // No publication calls are authorized by the fixture. An unexpected
    // stale journal must fail, not mutate activation state.
    pub fn environment(_: *FixtureBus, _: std.mem.Allocator) !publication.Env {
        return error.FixturePublicationForbidden;
    }
    pub fn systemd(_: *FixtureBus, _: []const publication.Pair, _: []const []const u8) !void {
        return error.FixturePublicationForbidden;
    }
    pub fn activation(_: *FixtureBus, _: []const publication.Pair) !void {
        return error.FixturePublicationForbidden;
    }
};
const Lease = publication.Publication(FixtureBus);

pub fn main(init: std.process.Init) !u8 {
    const args = init.minimal.args.vector;
    if (args.len != 11 or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus") or
        !std.mem.eql(u8, std.mem.span(args[3]), "--fixture-dir") or
        !std.mem.eql(u8, std.mem.span(args[5]), "--provider") or
        !std.mem.eql(u8, std.mem.span(args[7]), "--prompt") or
        !std.mem.eql(u8, std.mem.span(args[9]), "--mode") or c.geteuid() == 0)
        return error.ExplicitFixtureRequired;
    const runtime = init.minimal.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.ExplicitFixtureRequired;
    if (!std.fs.path.isAbsolute(runtime) or !std.mem.startsWith(u8, std.fs.path.basename(runtime), "rediwm-vault-daemon-"))
        return error.ExplicitFixtureRequired;
    const expected_bus = try std.fmt.allocPrint(init.gpa, "unix:path={s}/bus", .{runtime});
    defer init.gpa.free(expected_bus);
    const expected_dir = try std.fmt.allocPrint(init.gpa, "{s}/vault", .{runtime});
    defer init.gpa.free(expected_dir);
    const address = std.mem.span(args[2]);
    if (!std.mem.eql(u8, expected_bus, address) or !std.mem.eql(u8, expected_dir, std.mem.span(args[4])))
        return error.ExplicitFixtureRequired;

    const provider = std.mem.span(args[6]);
    const prompt = std.mem.span(args[8]);
    if (!std.fs.path.isAbsolute(provider) or !std.mem.eql(u8, std.fs.path.basename(provider), "rediwm-secret-vault-daemon-fixture") or
        !std.fs.path.isAbsolute(prompt) or !std.mem.eql(u8, std.fs.path.basename(prompt), "rediwm-secret-prompt-ui-fixture"))
        return error.ExplicitFixtureRequired;
    const Mode = enum { enabled, disabled, unverified, unqualified, conflict };
    const mode = for (std.enums.values(Mode)) |candidate| {
        if (std.mem.eql(u8, std.mem.span(args[10]), @tagName(candidate))) break candidate;
    } else return error.ExplicitFixtureRequired;

    var bus: FixtureBus = .{ .conflict_detected = mode == .conflict };
    var lease = try Lease.init(init.gpa, &bus, runtime, "synthetic-local-login");
    defer lease.deinit();
    if (mode != .unverified) lease.acquire() catch {};
    var stdout = std.Io.File.stdout().writer(init.io, &.{});
    var env = try init.minimal.environ.createMap(init.gpa);
    defer env.deinit();
    // No ambient claim or endpoint selector is used by the shared launcher.
    for ([_][]const u8{ "REDIWM_LOGIN_SESSION", "REDIWM_SESSION_PRIMARY", "REDIWM_SESSION_FD", "DBUS_SESSION_BUS_ADDRESS" }) |key|
        _ = env.swapRemove(key);
    const envp = try env.createPosixBlock(init.gpa, .{});
    defer envp.deinit(init.gpa);
    const argv = [_:null]?[*:0]const u8{
        provider.ptr, "--fixture-bus", args[2], "--fixture-dir", args[4],
        "--locked-prompt-controlled", prompt.ptr, "--lifecycle-fd", "3",
    };

    var owned = (try supervisor.start(@as(?*Lease, &lease), mode != .disabled, mode != .unqualified, init.gpa, address, bus_name, provider, &argv, envp.slice.ptr)) orelse {
        try stdout.interface.print("SUPERVISOR_DISABLED\n", .{});
        try stdout.interface.flush();
        return 0;
    };
    defer owned.deinit();
    try stdout.interface.print("SUPERVISED {d}\n", .{owned.pid});
    try stdout.interface.flush();

    // Only this fixture accepts byte reports from its private test harness.
    // The installed session supervisor has no such command source.
    while (true) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = owned.handle.?.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const result = c.poll(&fds, fds.len, -1);
        if (result < 0) {
            if (std.posix.errno(result) == .INTR) continue;
            return error.FixtureControlFailed;
        }
        if (fds[0].revents != 0) return exitCode(try owned.stop(null));
        if (fds[1].revents == 0) continue;
        var byte: [1]u8 = undefined;
        const got = c.read(0, &byte, 1);
        if (got == 0) return exitCode(try owned.stop(null));
        if (got < 0) {
            if (std.posix.errno(got) == .INTR) continue;
            return error.FixtureControlFailed;
        }
        const event = std.enums.fromInt(protocol.Event, byte[0]) orelse return error.FixtureControlFailed;
        switch (event) {
            .ready_unlocked, .screen_locked, .suspended => {
                try owned.report(event);
                // Fixture-only delivery receipt: packet accepted by socket,
                // not an acknowledgement of provider dispatch or unlock.
                try stdout.interface.print("REPORTED {d} {d}\n", .{ owned.sender.sequence.next - 1, byte[0] });
                try stdout.interface.flush();
            },
            .compositor_lost, .bus_lost, .session_ended => return exitCode(try owned.stop(event)),
        }
    }
}

fn exitCode(status: u32) u8 {
    return if (std.posix.W.IFEXITED(status)) @truncate(std.posix.W.EXITSTATUS(status)) else 1;
}
