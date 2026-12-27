const std = @import("std");
const grant = @import("session/authority_grant.zig");
const synthetic = @import("secret_service/authority_fixture_evidence.zig");
const lease: grant.Lease = .{ .generation = 7, .session = "synthetic-local-login", .uid = 1000 };

test "authority challenge permits only a complete independent observation" {
    for (std.enums.values(synthetic.Fault)) |fault| {
        var gate: grant.Gate = .{};
        const challenge = try gate.begin(lease, 4, @splat(0x5a));
        try std.testing.expect(!gate.current(lease, 4));
        const proof = synthetic.build(challenge, lease, fault);
        try std.testing.expectEqual(fault == .none, gate.accept(challenge, lease, proof));
        try std.testing.expectEqual(fault == .none, gate.current(lease, 4));
        if (fault == .none) {
            try std.testing.expect(!gate.accept(challenge, lease, proof));
            try std.testing.expect(!gate.current(lease, 4));
        }
    }
}

test "challenge encoding is exact, stale lease/publication or replay cannot reauthorize" {
    var gate: grant.Gate = .{};
    const old = try gate.begin(lease, 4, @splat(1));
    const packet = grant.encode(.response, old);
    try std.testing.expect(old.eql(try grant.decode(&packet, .response)));
    try std.testing.expectError(error.InvalidAuthorityPacket, grant.decode(&packet, .challenge));
    for (0..packet.len) |len| try std.testing.expectError(error.InvalidAuthorityPacket, grant.decode(packet[0..len], .response));
    var bad = packet;
    bad[6] = 1;
    try std.testing.expectError(error.InvalidAuthorityPacket, grant.decode(&bad, .response));
    gate.revoke(); // lock, suspend, EOF or publication change
    const fresh = try gate.begin(lease, 5, @splat(2));
    try std.testing.expect(old.serial != fresh.serial);
    try std.testing.expect(!gate.accept(old, lease, synthetic.build(old, lease, .none)));
    try std.testing.expect(!gate.current(lease, 5));
    const next = try gate.begin(lease, 5, @splat(3));
    var different_lease = lease;
    different_lease.generation += 1;
    try std.testing.expect(!gate.accept(next, different_lease, synthetic.build(next, lease, .none)));
    const final = try gate.begin(lease, 5, @splat(4));
    try std.testing.expect(gate.accept(final, lease, synthetic.build(final, lease, .none)));
    try std.testing.expect(!gate.current(different_lease, 5));
    var wrong_session = lease;
    wrong_session.session = "other-login";
    try std.testing.expect(!gate.current(wrong_session, 5));
    try std.testing.expect(!gate.current(lease, 4));
    gate.revoke();
    try std.testing.expect(!gate.current(lease, 5));
}

test "echo without observation does not constitute authority" {
    var gate: grant.Gate = .{};
    const challenge = try gate.begin(lease, 4, @splat(2));
    try std.testing.expect(!gate.accept(challenge, lease, null));
    try std.testing.expect(!gate.current(lease, 4));
}

test "pending challenge tracks the checked login seat and keyboard lifetime only" {
    const identity = @import("secret_service/seat_identity_fixture.zig");
    const Fence = @import("capture/prompt_fence.zig");
    const t = std.testing;
    var seat: identity.Seat = .{ .id = 1 };
    const replacement: identity.Seat = .{ .id = 1 };
    var device: identity.Device = .{ .seat = &seat };
    const other: identity.Device = .{ .seat = &seat };
    const source: identity.Registration = .{ .seat = &seat, .device = &device, .generation = 4 };
    try t.expect(source.matches(&device, 4));
    try t.expect(!source.matches(&device, 5) and !source.matches(&other, 4));
    device.seat = &replacement;
    try t.expect(!source.matches(&device, 4));
    device.seat = &seat;
    device.path = "/sys/devices/virtual/input/input1";
    try t.expect(!source.matches(&device, 4));
    device.path = "/sys/devices/platform/fixture/input/input0/event0";
    seat.active = false;
    try t.expect(!source.matches(&device, 4));
    seat.active = true;
    const Owner = struct {
        gate: grant.Gate = .{},
        fn lose(context: *anyopaque, _: Fence.Cause) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.gate.revoke();
        }
    };
    var host: Owner = .{};
    for ([_]Fence.Cause{ .lock, .deactivate, .device }) |cause| {
        var fence: Fence = .{};
        try t.expect(fence.close() and fence.watch(.{ .device = &device, .context = &host, .cancel = Owner.lose }));
        const challenge = try host.gate.begin(lease, 3, @splat(7));
        const proof = synthetic.build(challenge, lease, .missing_input) orelse return error.MissingObservation;
        const obs = &proof.observation;
        const ticket = obs.ticket;
        try t.expect(obs.tracks(ticket, lease, 3, 1, seat.name));
        try t.expect(!obs.tracks(ticket, lease, 3, 1, "seat1"));
        try t.expect(!obs.tracks(ticket, lease, 3, 2, seat.name));
        try t.expect(!obs.tracks(ticket, lease, 4, 1, seat.name));
        var stale = ticket;
        stale.challenge.nonce[2] ^= 1;
        try t.expect(!obs.tracks(stale, lease, 3, 1, seat.name));
        var foreign = lease;
        foreign.uid += 1;
        try t.expect(!obs.tracks(ticket, foreign, 3, 1, seat.name));
        try t.expect(host.gate.expected(challenge) and !obs.input_confirmed);
        fence.removed(&other);
        try t.expect(host.gate.expected(challenge));
        if (cause == .device) fence.removed(&device) else fence.lose(cause);
        try t.expect(!host.gate.expected(challenge) and !host.gate.current(lease, 3));
        try t.expect(!host.gate.accept(challenge, lease, synthetic.build(challenge, lease, .none)));
    }
}
