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
