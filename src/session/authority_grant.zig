//! Private positive-authority prerequisite. The lease challenge is only a
//! freshness/custody fence, not a credential. An independent checked login
//! observation AND separate protected-input proof must qualify it. No
//! installed caller or authority sender is provided by this module.
const std = @import("std");
const wire = @import("dbus").wire;
const checked = @import("authority_observation.zig");
pub const Lease = @import("lease_identity.zig").Identity;
pub const Kind = enum(u8) { challenge = 1, response = 2 };
const magic = "RDAU";
pub const packet_len = 48;
pub const Packet = [packet_len]u8;

pub const Challenge = struct {
    lease_generation: u64,
    publication_generation: u64,
    serial: u64,
    nonce: [16]u8,

    pub fn valid(self: Challenge) bool {
        return self.lease_generation != 0 and self.publication_generation != 0 and self.serial != 0 and !std.mem.allEqual(u8, &self.nonce, 0);
    }

    pub fn eql(self: Challenge, other: Challenge) bool {
        return self.lease_generation == other.lease_generation and
            self.publication_generation == other.publication_generation and
            self.serial == other.serial and std.mem.eql(u8, &self.nonce, &other.nonce);
    }
};

pub fn isAuthorityPacket(bytes: []const u8) bool {
    return bytes.len >= magic.len and std.mem.eql(u8, bytes[0..magic.len], magic);
}

pub fn encode(kind: Kind, challenge: Challenge) Packet {
    var bytes: Packet = @splat(0);
    @memcpy(bytes[0..4], magic);
    bytes[4] = 1;
    bytes[5] = @backingInt(kind);
    std.mem.writeInt(u64, bytes[8..16], challenge.lease_generation, .little);
    std.mem.writeInt(u64, bytes[16..24], challenge.publication_generation, .little);
    std.mem.writeInt(u64, bytes[24..32], challenge.serial, .little);
    @memcpy(bytes[32..48], &challenge.nonce);
    return bytes;
}

pub fn decode(bytes: []const u8, kind: Kind) !Challenge {
    if (bytes.len != packet_len or !isAuthorityPacket(bytes) or bytes[4] != 1 or
        bytes[5] != @backingInt(kind) or bytes[6] != 0 or bytes[7] != 0)
        return error.InvalidAuthorityPacket;
    const challenge: Challenge = .{
        .lease_generation = std.mem.readInt(u64, bytes[8..16], .little),
        .publication_generation = std.mem.readInt(u64, bytes[16..24], .little),
        .serial = std.mem.readInt(u64, bytes[24..32], .little),
        .nonce = bytes[32..48].*,
    };
    if (!challenge.valid()) return error.InvalidAuthorityPacket;
    return challenge;
}

const Text = struct {
    len: usize = 0,
    bytes: [256]u8 = @splat(0),

    fn init(bytes_in: []const u8) !Text {
        if (bytes_in.len == 0 or bytes_in.len > 256) return error.InvalidObservation;
        var text: Text = .{ .len = bytes_in.len };
        @memcpy(text.bytes[0..bytes_in.len], bytes_in);
        return text;
    }

    fn value(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Subscription = enum(u3) { owner_change, selected_state, selected_lock, session_removed, sleep, shutdown };
pub const Field = enum(u3) { id, uid, active, remote, locked_hint, seat };
// Keep the required sets explicit. Zig 0.17 changed enum reflection;
// verify the actual enumerated bits using the typed values API instead.
const all_subscriptions: u8 = 0b0011_1111;
const all_fields: u8 = 0b0011_1111;

fn mask(comptime E: type) u8 {
    var result: u8 = 0;
    for (std.enums.values(E)) |value| result |= @as(u8, 1) << @backingInt(value);
    return result;
}

comptime {
    if (mask(Subscription) != all_subscriptions or mask(Field) != all_fields)
        @compileError("authority required observation masks must cover exactly the declared fields");
}

pub const Ticket = struct {
    challenge: Challenge,
    manager_generation: u64,
};

/// A bounded, owned observation. Every asynchronous result carries the
/// same challenge and owner generation; errors permanently retire it.
/// Callers must additionally correlate the actual D-Bus pending call to
/// the indicated subscription/property. No field can substitute for the
/// separately trusted input proof. Linux wire shape only in this increment.
pub const Observation = struct {
    ticket: Ticket,
    session: Text,
    uid: u32,
    owner: Text,
    path: Text = .{},
    seat: Text = .{},
    subscriptions: u8 = 0,
    fields: u8 = 0,
    input_confirmed: bool = false,
    retired: bool = false,

    pub fn begin(challenge: Challenge, lease: Lease, manager_generation: u64, owner_reply: wire.Message) !Observation {
        if (!challenge.valid() or challenge.lease_generation != lease.generation or
            manager_generation == 0 or manager_generation == std.math.maxInt(u64) or owner_reply.headers.unix_fds != 0)
            return error.InvalidObservation;
        return .{
            .ticket = .{ .challenge = challenge, .manager_generation = manager_generation },
            .session = try Text.init(lease.session),
            .uid = lease.uid,
            .owner = try Text.init(try checked.busOwnerReply(owner_reply)),
        };
    }

    fn matches(self: *const Observation, ticket: Ticket) bool {
        return !self.retired and self.ticket.challenge.eql(ticket.challenge) and self.ticket.manager_generation == ticket.manager_generation;
    }

    pub fn retire(self: *Observation) void {
        self.retired = true;
        self.input_confirmed = false;
        self.subscriptions = 0;
        self.fields = 0;
    }

    fn reject(self: *Observation) bool {
        self.retire();
        return false;
    }

    pub fn subscribe(self: *Observation, ticket: Ticket, which: Subscription, reply: wire.Message) bool {
        const bit = @as(u8, 1) << @backingInt(which);
        if (!self.matches(ticket) or self.subscriptions & bit != 0 or self.fields != 0 or
            (which != .owner_change and self.path.len == 0) or reply.kind != .method_return or
            !std.mem.eql(u8, reply.headers.sender orelse "", "org.freedesktop.DBus") or
            reply.headers.signature.len != 0 or reply.headers.unix_fds != 0)
            return self.reject();
        reply.body.done() catch return self.reject();
        self.subscriptions |= bit;
        return true;
    }

    pub fn resolvePath(self: *Observation, ticket: Ticket, reply: wire.Message) bool {
        const owner_bit = @as(u8, 1) << @backingInt(Subscription.owner_change);
        if (!self.matches(ticket) or self.subscriptions != owner_bit or self.path.len != 0 or reply.headers.unix_fds != 0)
            return self.reject();
        const path = checked.sessionPathReply(reply, self.owner.value(), self.session.value(), false) catch return self.reject();
        self.path = Text.init(path) catch return self.reject();
        return true;
    }

    /// Property reply headers have no object path: the pending callback must
    /// supply its exact request path. A lock hint can deny, never grant input.
    pub fn property(self: *Observation, ticket: Ticket, request_path: []const u8, field: Field, reply: wire.Message) bool {
        const bit = @as(u8, 1) << @backingInt(field);
        if (!self.matches(ticket) or self.subscriptions != all_subscriptions or
            self.fields & bit != 0 or !std.mem.eql(u8, request_path, self.path.value()) or
            reply.kind != .method_return or !std.mem.eql(u8, reply.headers.sender orelse "", self.owner.value()) or
            !std.mem.eql(u8, reply.headers.signature, "v") or reply.headers.unix_fds != 0)
            return self.reject();
        var body = reply.body;
        const variant = body.variant() catch return self.reject();
        const valid = switch (field) {
            .id => std.mem.eql(u8, variant, "s") and std.mem.eql(u8, body.string() catch return self.reject(), self.session.value()),
            .active => std.mem.eql(u8, variant, "b") and (body.boolean() catch return self.reject()),
            .remote, .locked_hint => std.mem.eql(u8, variant, "b") and !(body.boolean() catch return self.reject()),
            .seat => blk: {
                if (!std.mem.eql(u8, variant, "(so)")) break :blk false;
                body.alignTo(8) catch return self.reject();
                const name = body.string() catch return self.reject();
                const path = body.objectPath() catch return self.reject();
                // Only canonical, unescaped login1 seat names in this slice.
                const prefix = "/org/freedesktop/login1/seat/";
                if (!std.mem.startsWith(u8, name, "seat") or name.len <= 4 or
                    !std.mem.startsWith(u8, path, prefix) or !std.mem.eql(u8, path[prefix.len..], name)) break :blk false;
                for (name[4..]) |ch| if (!std.ascii.isAlphanumeric(ch)) break :blk false;
                self.seat = Text.init(name) catch return self.reject();
                break :blk true;
            },
            .uid => blk: {
                if (!std.mem.eql(u8, variant, "(uo)")) break :blk false;
                body.alignTo(8) catch return self.reject();
                const uid = body.uint32() catch return self.reject();
                const user_path = body.objectPath() catch return self.reject();
                var expected_user_path: [64]u8 = undefined;
                const expected = std.fmt.bufPrint(&expected_user_path, "/org/freedesktop/login1/user/_{d}", .{self.uid}) catch return self.reject();
                break :blk uid == self.uid and std.mem.eql(u8, user_path, expected);
            },
        };
        if (!valid) return self.reject();
        body.done() catch return self.reject();
        self.fields |= bit;
        return true;
    }

    /// Only a trusted input owner may call this in a future implementation.
    /// The mock fixture calls it for synthetic input, never a real password.
    pub fn confirmInput(self: *Observation, ticket: Ticket, path: []const u8, unlocked: bool) bool {
        if (!self.matches(ticket) or self.fields != all_fields or
            !std.mem.eql(u8, path, self.path.value()) or !unlocked or self.input_confirmed)
            return self.reject();
        self.input_confirmed = true;
        return true;
    }

    /// Borrowed checked strings owned by this observation. They identify
    /// the pending read-only manager queries; they grant no input authority.
    pub fn uniqueOwner(self: *const Observation) []const u8 {
        return self.owner.value();
    }

    pub fn selectedPath(self: *const Observation) ?[]const u8 {
        return if (self.path.len != 0) self.path.value() else null;
    }

    pub fn stateComplete(self: *const Observation) bool {
        return !self.retired and self.path.len != 0 and self.subscriptions == all_subscriptions and self.fields == all_fields;
    }

    // Negative identity filter only. Never confirms input or unlocks a gate.
    pub fn tracks(self: *const Observation, ticket: Ticket, lease: Lease, publication: u64, manager: u64, seat_name: []const u8) bool {
        return self.matches(ticket) and self.stateComplete() and checked.current(manager, ticket.manager_generation) and
            ticket.challenge.publication_generation == publication and ticket.challenge.lease_generation == lease.generation and
            self.uid == lease.uid and std.mem.eql(u8, self.session.value(), lease.session) and
            self.seat.len != 0 and std.mem.eql(u8, self.seat.value(), seat_name);
    }

    pub fn ready(self: *const Observation, challenge: Challenge, lease: Lease, current_manager_generation: u64) bool {
        return !self.retired and checked.current(current_manager_generation, self.ticket.manager_generation) and self.ticket.challenge.eql(challenge) and challenge.lease_generation == lease.generation and
            self.uid == lease.uid and std.mem.eql(u8, self.session.value(), lease.session) and
            self.path.len != 0 and self.subscriptions == all_subscriptions and self.fields == all_fields and self.input_confirmed;
    }
};

/// A future independent verifier must consult its CURRENT owner generation
/// at acceptance, not merely return the ticket embedded in a stale result.
pub const Verification = struct {
    observation: Observation,
    current_manager_generation: u64,
};

/// One-use challenge. Every lock, suspend, authority loss, publication
/// change or EOF revokes it. A stale or malformed response cannot create
/// a new generation. An echo alone never qualifies without an independent
/// observation supplied by the supervisor's verifier.
pub const Gate = struct {
    serial: u64 = 0,
    pending: ?Challenge = null,
    accepted: ?Challenge = null,
    bound_session: Text = .{},
    bound_uid: u32 = 0,

    pub fn revoke(self: *Gate) void {
        self.pending = null;
        self.accepted = null;
        self.bound_session = .{};
        self.bound_uid = 0;
    }

    pub fn begin(self: *Gate, lease: Lease, publication_generation: u64, nonce: [16]u8) !Challenge {
        if (self.pending != null or self.accepted != null) return error.AuthorityAlreadyOpen;
        self.serial = try std.math.add(u64, self.serial, 1);
        const challenge: Challenge = .{ .lease_generation = lease.generation, .publication_generation = publication_generation, .serial = self.serial, .nonce = nonce };
        if (!challenge.valid() or lease.session.len == 0) return error.InvalidAuthorityPacket;
        self.bound_session = try Text.init(lease.session);
        self.bound_uid = lease.uid;
        self.pending = challenge;
        return challenge;
    }

    pub fn expected(self: *const Gate, challenge: Challenge) bool {
        return if (self.pending) |pending| pending.eql(challenge) else false;
    }

    pub fn accept(self: *Gate, challenge: Challenge, lease: Lease, observation: ?Verification) bool {
        const expected_challenge = self.pending;
        const same_identity = self.bound_uid == lease.uid and std.mem.eql(u8, self.bound_session.value(), lease.session);
        self.revoke();
        if (!same_identity or expected_challenge == null or !expected_challenge.?.eql(challenge)) return false;
        const proof = observation orelse return false;
        if (!proof.observation.ready(challenge, lease, proof.current_manager_generation)) return false;
        self.bound_session = Text.init(lease.session) catch return false;
        self.bound_uid = lease.uid;
        self.accepted = challenge;
        return true;
    }

    pub fn current(self: *const Gate, lease: Lease, publication_generation: u64) bool {
        const accepted = self.accepted orelse return false;
        return accepted.lease_generation == lease.generation and accepted.publication_generation == publication_generation and
            self.bound_uid == lease.uid and std.mem.eql(u8, self.bound_session.value(), lease.session);
    }
};
