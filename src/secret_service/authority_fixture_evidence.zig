//! Disposable supervisor fixture only. Build checked, synthetic D-Bus
//! replies, never contact logind or claim actual input provenance.
const std = @import("std");
const wire = @import("dbus").wire;
const grant = @import("../session/authority_grant.zig");
const allocator = std.heap.page_allocator;
const bus = "org.freedesktop.DBus";
const owner = ":1.42";
const path = "/org/freedesktop/login1/session/synthetic_local_login";

pub const Fault = enum { none, stale_callback, stale_observation, failed_subscription, wrong_owner, wrong_path, inactive, remote, locked, wrong_identity, wrong_uid, seat_sender, seat_serial, missing_seat, wrong_seat_path, invalid_seat, truncated_seat, missing_input };

fn reply(body: *const wire.Writer, sender: []const u8, signature: []const u8) wire.Message {
    return .{ .kind = .method_return, .serial = 1, .headers = .{ .sender = sender, .signature = signature }, .body = .{ .bytes = body.bytes.items } };
}

pub fn build(challenge: grant.Challenge, lease: grant.Lease, fault: Fault) ?grant.Verification {
    return buildChecked(challenge, lease, fault) catch null;
}

fn buildChecked(challenge: grant.Challenge, lease: grant.Lease, fault: Fault) !?grant.Verification {
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string(owner);
    var proof = try grant.Observation.begin(challenge, lease, 1, reply(&body, bus, "s"));
    const ticket = proof.ticket;
    body.bytes.clearRetainingCapacity();
    if (!proof.subscribe(ticket, .owner_change, reply(&body, bus, ""))) return null;
    try body.objectPath(path);
    if (!proof.resolvePath(ticket, reply(&body, if (fault == .wrong_owner) ":1.43" else owner, "o"))) return null;
    body.bytes.clearRetainingCapacity();
    for ([_]grant.Subscription{ .selected_state, .selected_lock, .session_removed, .sleep, .shutdown }) |which| {
        var msg = reply(&body, bus, "");
        if (fault == .failed_subscription and which == .sleep) msg.kind = .error_reply;
        var callback_ticket = ticket;
        if (fault == .stale_callback and which == .selected_lock) callback_ticket.manager_generation += 1;
        if (!proof.subscribe(callback_ticket, which, msg)) return null;
    }
    for (std.enums.values(grant.Field)) |field| {
        body.bytes.clearRetainingCapacity();
        switch (field) {
            .id => {
                try body.variant("s");
                try body.string(if (fault == .wrong_identity) "other-login" else lease.session);
            },
            .uid => {
                try body.variant("(uo)");
                try body.alignTo(8);
                try body.uint32(if (fault == .wrong_uid) lease.uid ^ 1 else lease.uid);
                var path_buf: [64]u8 = undefined;
                const user_path = try std.fmt.bufPrint(&path_buf, "/org/freedesktop/login1/user/_{d}", .{lease.uid});
                try body.objectPath(user_path);
            },
            .seat => {
                if (fault == .missing_seat) continue;
                try body.variant("(so)");
                try body.alignTo(8);
                try body.string(if (fault == .invalid_seat) "" else "seat0");
                if (fault != .truncated_seat)
                    try body.objectPath(if (fault == .wrong_seat_path) "/org/freedesktop/login1/seat/seat1" else "/org/freedesktop/login1/seat/seat0");
            },
            .active, .remote, .locked_hint => {
                try body.variant("b");
                try body.boolean(switch (field) {
                    .active => fault != .inactive,
                    .remote => fault == .remote,
                    .locked_hint => fault == .locked,
                    else => unreachable,
                });
            },
        }
        const serial: u32 = 10 + @as(u32, @backingInt(field));
        var frame = try wire.encode(allocator, .method_return, 0, 100 + serial, .{
            .signature = "v",
            .sender = if (field == .seat and fault == .seat_sender) ":1.43" else owner,
            .reply_serial = if (field == .seat and fault == .seat_serial) serial - 1 else serial,
        }, &body);
        defer frame.deinit();
        const msg = try wire.decode(frame.bytes.items);
        if (!@import("../session/authority_observation.zig").correlatedReply(msg, serial, owner)) return null;
        if (!proof.property(ticket, if (fault == .wrong_path) "/org/freedesktop/login1/session/other" else path, field, msg)) return null;
    }
    if (fault != .missing_input and !proof.confirmInput(ticket, path, true)) return null;
    return .{ .observation = proof, .current_manager_generation = if (fault == .stale_observation) 2 else 1 };
}

/// This is the ONLY verifier installed by the disposable fixture. It has
/// no authority in a real session, even if a compositor can echo a packet.
pub fn verifySynthetic(challenge: grant.Challenge, lease: grant.Lease) ?grant.Verification {
    if (!std.mem.eql(u8, lease.session, "synthetic-local-login") or lease.uid != std.c.getuid()) return null;
    return build(challenge, lease, .none);
}
