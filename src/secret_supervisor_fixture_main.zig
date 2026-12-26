//! Noninstalled synthetic session-owner harness. This is not rediwm-session
//! and never verifies a real login, reads a real vault or accepts bus clients.
//! It exercises the actual primary lease type with a disposable fake login
//! backend, dedicated child custody and actual non-activating bus probes.
const std = @import("std");
const supervisor = @import("session/secret_service_supervision.zig");
const session_supervisor = @import("session/supervisor.zig");
const publication = @import("session/publication.zig");
const protocol = @import("secret_service/lifecycle_channel.zig");
const fixture_evidence = @import("secret_service/authority_fixture_evidence.zig");
const authority = @import("session/authority_grant.zig");
var synthetic_fault: fixture_evidence.Fault = .none;

fn verifyFixtureAuthority(challenge: authority.Challenge, lease: authority.Lease) ?authority.Verification {
    if (!std.mem.eql(u8, lease.session, "synthetic-local-login") or lease.uid != std.c.getuid()) return null;
    return fixture_evidence.build(challenge, lease, synthetic_fault);
}
const c = std.c;
const platform = @import("platform");

const bus_name = "org.rediwm.SecretService.VaultFixture";
pub const FixtureBus = struct {
    conflict_detected: bool = false,
    allow_publication: bool = false,
    arena: std.heap.ArenaAllocator,
    env: publication.Env = .empty,
    audit_revoke: ?*supervisor.Relay = null,

    fn requireRevokedBeforeWrite(self: *FixtureBus) !void {
        if (self.audit_revoke) |relay| {
            if (relay.published or relay.grant.pending != null or relay.grant.accepted != null)
                return error.AuthorityNotRevokedBeforePublication;
        }
    }
    pub fn conflict(self: *FixtureBus, _: std.mem.Allocator, _: []const u8) !?[]const u8 {
        return if (self.conflict_detected) "synthetic-other-login" else null;
    }
    // Only the session-loop lane permits in-memory synthetic publication.
    // No real manager or session bus activation state is touched.
    pub fn environment(self: *FixtureBus, allocator: std.mem.Allocator) !publication.Env {
        if (!self.allow_publication) return error.FixturePublicationForbidden;
        var copy: publication.Env = .empty;
        var it = self.env.iterator();
        while (it.next()) |entry| try copy.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        return copy;
    }
    pub fn systemd(self: *FixtureBus, pairs: []const publication.Pair, absent: []const []const u8) !void {
        if (!self.allow_publication) return error.FixturePublicationForbidden;
        try self.requireRevokedBeforeWrite();
        const a = self.arena.allocator();
        for (pairs) |pair| try self.env.put(a, try a.dupe(u8, pair.key), try a.dupe(u8, pair.value));
        for (absent) |key| _ = self.env.orderedRemove(key);
    }
    pub fn activation(self: *FixtureBus, _: []const publication.Pair) !void {
        if (!self.allow_publication) return error.FixturePublicationForbidden;
        try self.requireRevokedBeforeWrite();
    }
};
const Lease = publication.Publication(FixtureBus);

pub fn main(init: std.process.Init) !u8 {
    const args = init.minimal.args.vector;
    if ((args.len != 11 and args.len != 13 and args.len != 15) or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus") or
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
    const Mode = enum { enabled, disabled, unverified, unqualified, conflict, session_loop, barrier_term, barrier_send_failed, barrier_group_member, barrier_voluntary };
    const mode = for (std.enums.values(Mode)) |candidate| {
        if (std.mem.eql(u8, std.mem.span(args[10]), @tagName(candidate))) break candidate;
    } else return error.ExplicitFixtureRequired;

    if ((mode == .session_loop) != (args.len == 13 or args.len == 15)) return error.ExplicitFixtureRequired;
    if (args.len == 15) {
        if (!std.mem.eql(u8, std.mem.span(args[13]), "--authority-fault")) return error.ExplicitFixtureRequired;
        synthetic_fault = for (std.enums.values(fixture_evidence.Fault)) |fault| {
            if (std.mem.eql(u8, std.mem.span(args[14]), @tagName(fault))) break fault;
        } else return error.ExplicitFixtureRequired;
        if (synthetic_fault == .none) return error.ExplicitFixtureRequired;
    }
    const compositor: ?[:0]const u8 = if (mode == .session_loop) blk: {
        if (!std.mem.eql(u8, std.mem.span(args[11]), "--compositor")) return error.ExplicitFixtureRequired;
        const path = std.mem.span(args[12]);
        if (!std.fs.path.isAbsolute(path) or !std.mem.eql(u8, std.fs.path.basename(path), "rediwm-secret-compositor-fixture")) return error.ExplicitFixtureRequired;
        break :blk path;
    } else null;
    var bus: FixtureBus = .{ .conflict_detected = mode == .conflict, .allow_publication = mode == .session_loop, .arena = .init(init.gpa) };
    defer bus.arena.deinit();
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

    // The orphan-member regression deliberately leaves a synthetic child
    // in the isolated group. Adopt it here so the fixture can collect it,
    // not the host's init process. The real supervisor already does this.
    if (mode == .barrier_group_member) try platform.process.setChildSubreaper(true);
    var owned = (try supervisor.start(@as(?*Lease, &lease), mode != .disabled, mode != .unqualified, init.gpa, address, bus_name, provider, &argv, envp.slice.ptr)) orelse {
        try stdout.interface.print("SUPERVISOR_DISABLED\n", .{});
        try stdout.interface.flush();
        return 0;
    };
    defer owned.deinit();
    try stdout.interface.print("SUPERVISED {d}\n", .{owned.pid});
    try stdout.interface.flush();

    if (mode == .barrier_term or mode == .barrier_send_failed or mode == .barrier_group_member or mode == .barrier_voluntary) {
        // This isolated fixture lane uses a non-serving synthetic child, not
        // a real provider or login authority. It exercises the exact stop
        // and barrier implementation with the verified synthetic lease.
        var trigger: [1]u8 = undefined;
        while (true) {
            const got = c.read(0, &trigger, 1);
            if (got == 1 and trigger[0] == 1) break;
            if (got < 0 and std.posix.errno(got) == .INTR) continue;
            return error.FixtureControlFailed;
        }
        var relay: supervisor.Relay = .{ .owned = &owned, .verifier = fixture_evidence.verifySynthetic };
        const verified_lease = lease.verifiedLease();
        try relay.publishResult(true, verified_lease);
        const challenge = (try relay.requestAuthority(verified_lease, @splat(0x5a))) orelse return error.FixtureControlFailed;
        try relay.confirmAuthority(challenge, verified_lease);
        const acknowledged = try relay.retirementBarrier(verified_lease);
        const evidence = owned.stop_evidence orelse return error.FixtureControlFailed;
        if (mode == .barrier_group_member) {
            // Only this disposable fixture adopts the deliberate orphan.
            // The provider leader is already collected. Wait for any
            // remaining fixture child without using its released PGID.
            const deadline = platform.clock.monotonicMs() + 2000;
            while (true) {
                var status: c_int = 0;
                const got = c.waitpid(-1, &status, c.W.NOHANG);
                if (got < 0 and std.posix.errno(got) == .CHILD) break;
                if (got < 0 and std.posix.errno(got) != .INTR) return error.FixtureControlFailed;
                if (platform.clock.monotonicMs() >= deadline) return error.FixtureControlFailed;
                if (got == 0) {
                    var fds = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
                    _ = c.poll(&fds, 1, 10);
                }
            }
        }
        try stdout.interface.print("BARRIER {s} delivered={d} escalated={d} group_leader_only={d} group_cleanup={d} status={d}\n", .{
            if (acknowledged) "ack" else "refused", @intFromBool(evidence.terminal_delivered), @intFromBool(evidence.escalated), @intFromBool(evidence.group_leader_only), @intFromBool(evidence.group_cleanup_requested), evidence.status,
        });
        try stdout.interface.flush();
        return 0;
    }

    if (compositor) |path| {
        // The actual supervisor forks the disposable compositor, which
        // reports through its inherited private seqpacket endpoint.
        var relay: supervisor.Relay = .{ .owned = &owned, .verifier = verifyFixtureAuthority, .receipt = relayReceipt, .authority_receipt = relayAuthorityReceipt };
        bus.audit_revoke = &relay;
        defer bus.audit_revoke = null;
        // Negative evidence tests wait until the real private provider owns
        // its name before asking for authority. This fixture-only flag can
        // only delay a request; it cannot grant a verifier or authority.
        _ = env.swapRemove("REDIWM_FIXTURE_DELAY_AUTHORITY");
        if (synthetic_fault != .none) try env.put("REDIWM_FIXTURE_DELAY_AUTHORITY", "1");
        return session_supervisor.supervise(Lease, .{
            .allocator = init.gpa,
            .compositor = path,
            .env = &env,
            .log_fd = 2,
            .publication = &lease,
            .secret_relay = &relay,
        });
    }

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

fn relayAuthorityReceipt() void {
    const line = "AUTHORITY_READY\n";
    _ = c.write(1, line.ptr, line.len);
}

fn relayReceipt(sequence: u64, event: protocol.Event) void {
    var buf: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "REPORTED {d} {d}\n", .{ sequence, @backingInt(event) }) catch return;
    // One small write to the supervisor-owned diagnostic receipt pipe. This
    // is fixture-only; production lifecycle dispatch has no stdout receipt.
    _ = c.write(1, line.ptr, line.len);
}

fn exitCode(status: u32) u8 {
    return if (std.posix.W.IFEXITED(status)) @truncate(std.posix.W.EXITSTATUS(status)) else 1;
}
