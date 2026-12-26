//! Identity checks for the real login-manager observation path. These checks
//! do NOT authenticate input, prove unlock, or authorize a provider. The
//! supervisor owns its verified primary lease; a future positive authority
//! attestation also needs subscribed current-session state and protected input.
const std = @import("std");
const wire = @import("dbus").wire;

pub fn uniqueOwner(value: []const u8) bool {
    if (value.len < 4 or value.len > 255 or value[0] != ':') return false;
    var parts = std.mem.splitScalar(u8, value[1..], '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
        count += 1;
    }
    return count >= 2;
}

fn senderMatches(msg: wire.Message, expected: []const u8) bool {
    return std.mem.eql(u8, msg.headers.sender orelse return false, expected);
}

/// Independently fence a pending request's exact sender and serial before
/// consuming its typed body, even when the D-Bus dispatcher correlated it.
pub fn correlatedReply(msg: wire.Message, serial: u32, sender: []const u8) bool {
    return serial != 0 and msg.kind == .method_return and msg.headers.reply_serial != null and
        msg.headers.reply_serial.? == serial and senderMatches(msg, sender) and msg.headers.unix_fds == 0;
}

pub fn busOwnerReply(msg: wire.Message) ![]const u8 {
    if (msg.kind != .method_return or !senderMatches(msg, "org.freedesktop.DBus") or
        !std.mem.eql(u8, msg.headers.signature, "s")) return error.InvalidOwnerReply;
    var body = msg.body;
    const owner = try body.string();
    try body.done();
    if (!uniqueOwner(owner)) return error.InvalidOwnerReply;
    return owner;
}

pub fn changedOwner(msg: wire.Message, service: []const u8) !?[]const u8 {
    if (msg.kind != .signal or !senderMatches(msg, "org.freedesktop.DBus") or
        !std.mem.eql(u8, msg.headers.path orelse "", "/org/freedesktop/DBus") or
        !std.mem.eql(u8, msg.headers.interface orelse "", "org.freedesktop.DBus") or
        !std.mem.eql(u8, msg.headers.member orelse "", "NameOwnerChanged") or
        !std.mem.eql(u8, msg.headers.signature, "sss")) return error.InvalidOwnerReply;
    var body = msg.body;
    const name = try body.string();
    const old = try body.string();
    const next = try body.string();
    try body.done();
    if (!std.mem.eql(u8, name, service)) return null;
    if ((old.len != 0 and !uniqueOwner(old)) or (next.len != 0 and !uniqueOwner(next)) or std.mem.eql(u8, old, next))
        return error.InvalidOwnerReply;
    return next;
}

fn canonicalPath(value: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, value, prefix) or value.len <= prefix.len) return false;
    // These login-manager session objects have one final component.
    for (value[prefix.len..]) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

/// The actual GetSession request was addressed to this unique owner with the
/// supervisor-selected login ID. A path observation accepts only its precise
/// reply. Linux's object path is escaped, not necessarily the raw login ID.
/// CK2's chosen identity is already an object path and must match exactly.
pub fn sessionPathReply(msg: wire.Message, owner: []const u8, selected_id: []const u8, consolekit: bool) ![]const u8 {
    if (selected_id.len == 0 or !uniqueOwner(owner) or !senderMatches(msg, owner) or
        msg.kind != .method_return or !std.mem.eql(u8, msg.headers.signature, "o")) return error.InvalidSessionReply;
    var body = msg.body;
    const path = try body.objectPath();
    try body.done();
    const prefix: []const u8 = if (consolekit) "/org/freedesktop/ConsoleKit/" else "/org/freedesktop/login1/session/";
    if (!canonicalPath(path, prefix) or (consolekit and !std.mem.eql(u8, path, selected_id)))
        return error.InvalidSessionReply;
    return path;
}

/// Generation identity does not assert session Active, lock state, or lease
/// ownership. It only prevents stale asynchronous work from surviving a
/// login-service owner reset.
pub fn current(generation: u64, observed: ?u64) bool {
    return generation != std.math.maxInt(u64) and observed != null and observed.? == generation;
}

/// Shared by valid and malformed owner-change callbacks. Re-registration
/// can fail (including allocation failure); retiring the old generation and
/// all of its owned observations must happen before that fallible operation.
/// The ordinary generation check then rejects late async replies.
pub fn retireOwnerAndWatch(manager: anytype, conn: anytype) !void {
    manager.owner_changed = true;
    conn.unregisterSignalsByOwner(manager);
    manager.resetSignalOwner();
    try manager.watchSignalOwner(conn);
}

pub fn lockSignal(msg: wire.Message, owner: []const u8, path: []const u8) bool {
    if (!uniqueOwner(owner) or !senderMatches(msg, owner) or
        msg.kind != .signal or !std.mem.eql(u8, msg.headers.path orelse "", path) or
        !std.mem.eql(u8, msg.headers.signature, "")) return false;
    msg.body.done() catch return false;
    return true;
}

test "unique login owner and generation do not accept an old or well-known identity" {
    try std.testing.expect(uniqueOwner(":1.42"));
    for ([_][]const u8{ "", "org.freedesktop.login1", ":1", ":1.", ":.42", ":1..42", ":1.4/2" }) |bad|
        try std.testing.expect(!uniqueOwner(bad));
    try std.testing.expect(current(8, 8));
    try std.testing.expect(!current(9, 8));
    try std.testing.expect(!current(8, null));
    try std.testing.expect(!current(std.math.maxInt(u64), std.math.maxInt(u64)));
    var body: wire.Writer = .{ .allocator = std.testing.allocator };
    defer body.deinit();
    try body.string(":1.42");
    var msg: wire.Message = .{ .kind = .method_return, .serial = 1, .headers = .{ .sender = "org.freedesktop.DBus", .signature = "s" }, .body = .{ .bytes = body.bytes.items } };
    try std.testing.expectEqualStrings(":1.42", try busOwnerReply(msg));
    msg.headers.sender = ":1.99";
    try std.testing.expectError(error.InvalidOwnerReply, busOwnerReply(msg));
}

test "selected login path requires exact owner, path shape and complete reply" {
    var body: wire.Writer = .{ .allocator = std.testing.allocator };
    defer body.deinit();
    try body.objectPath("/org/freedesktop/login1/session/_31");
    var msg: wire.Message = .{ .kind = .method_return, .serial = 1, .headers = .{ .sender = ":1.42", .signature = "o" }, .body = .{ .bytes = body.bytes.items } };
    try std.testing.expectEqualStrings("/org/freedesktop/login1/session/_31", try sessionPathReply(msg, ":1.42", "1", false));
    try std.testing.expectError(error.InvalidSessionReply, sessionPathReply(msg, ":1.43", "1", false));
    try std.testing.expectError(error.InvalidSessionReply, sessionPathReply(msg, ":1.42", "", false));
    try body.uint32(7);
    msg.body = .{ .bytes = body.bytes.items };
    try std.testing.expectError(error.InvalidMessage, sessionPathReply(msg, ":1.42", "1", false));
    body.bytes.clearRetainingCapacity();
    try body.objectPath("/org/freedesktop/login1/not_a_session");
    msg.body = .{ .bytes = body.bytes.items };
    try std.testing.expectError(error.InvalidSessionReply, sessionPathReply(msg, ":1.42", "1", false));
    body.bytes.clearRetainingCapacity();
    try body.objectPath("/org/freedesktop/ConsoleKit/Session3");
    msg.body = .{ .bytes = body.bytes.items };
    try std.testing.expectEqualStrings("/org/freedesktop/ConsoleKit/Session3", try sessionPathReply(msg, ":1.42", "/org/freedesktop/ConsoleKit/Session3", true));
    try std.testing.expectError(error.InvalidSessionReply, sessionPathReply(msg, ":1.42", "/org/freedesktop/ConsoleKit/Session4", true));
}

test "selected lock signal denies another owner's object or payload" {
    var msg: wire.Message = .{ .kind = .signal, .serial = 1, .headers = .{ .sender = ":1.42", .path = "/session/ours" }, .body = .{ .bytes = &.{} } };
    try std.testing.expect(lockSignal(msg, ":1.42", "/session/ours"));
    try std.testing.expect(!lockSignal(msg, ":1.43", "/session/ours"));
    try std.testing.expect(!lockSignal(msg, ":1.42", "/session/theirs"));
    msg.body = .{ .bytes = &.{1} };
    try std.testing.expect(!lockSignal(msg, ":1.42", "/session/ours"));
}

test "owner changes accept only complete bus-daemon identity transitions" {
    var body: wire.Writer = .{ .allocator = std.testing.allocator };
    defer body.deinit();
    for ([_][]const u8{ "org.freedesktop.login1", ":1.42", ":1.43" }) |part| try body.string(part);
    var msg: wire.Message = .{
        .kind = .signal,
        .serial = 1,
        .headers = .{
            .sender = "org.freedesktop.DBus",
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "NameOwnerChanged",
            .signature = "sss",
        },
        .body = .{ .bytes = body.bytes.items },
    };
    try std.testing.expectEqualStrings(":1.43", (try changedOwner(msg, "org.freedesktop.login1")).?);
    try std.testing.expect((try changedOwner(msg, "org.freedesktop.ConsoleKit")) == null);
    msg.headers.sender = ":1.99";
    try std.testing.expectError(error.InvalidOwnerReply, changedOwner(msg, "org.freedesktop.login1"));
    msg.headers.sender = "org.freedesktop.DBus";
    try body.uint32(0);
    msg.body = .{ .bytes = body.bytes.items };
    try std.testing.expectError(error.InvalidMessage, changedOwner(msg, "org.freedesktop.login1"));
}

test "owner re-registration failure cannot preserve a departed generation" {
    const Context = struct {
        owner_changed: bool = false,
        generation: u64 = 8,
        sender: ?[]const u8 = ":1.42",
        path: ?[]const u8 = "/org/freedesktop/login1/session/_31",
        observed_generation: ?u64 = 8,
        pending: bool = true,

        pub fn resetSignalOwner(self: *@This()) void {
            self.generation += 1;
            self.sender = null;
            self.path = null;
            self.observed_generation = null;
            self.pending = false;
        }

        pub fn watchSignalOwner(self: *@This(), conn: anytype) !void {
            try std.testing.expect(conn.removed);
            try std.testing.expect(self.owner_changed);
            try std.testing.expect(self.sender == null and self.path == null and !self.pending);
            try std.testing.expect(!current(self.generation, 8));
            return error.OutOfMemory;
        }
    };
    const Connection = struct {
        removed: bool = false,

        pub fn unregisterSignalsByOwner(self: *@This(), owner: *Context) void {
            std.debug.assert(owner.owner_changed);
            self.removed = true;
        }
    };
    var manager: Context = .{};
    var conn: Connection = .{};
    try std.testing.expectError(error.OutOfMemory, retireOwnerAndWatch(&manager, &conn));
    try std.testing.expect(manager.sender == null and manager.path == null and manager.observed_generation == null);
    try std.testing.expect(!current(manager.generation, 8));
    try std.testing.expect(!current(manager.generation, manager.observed_generation));
}


test "pending login reply requires exact serial and bus sender" {
    var msg: wire.Message = .{
        .kind = .method_return,
        .serial = 9,
        .headers = .{ .sender = ":1.42", .reply_serial = 7, .signature = "v" },
        .body = .{ .bytes = &.{} },
    };
    try std.testing.expect(correlatedReply(msg, 7, ":1.42"));
    try std.testing.expect(!correlatedReply(msg, 8, ":1.42"));
    try std.testing.expect(!correlatedReply(msg, 7, ":1.43"));
    msg.headers.reply_serial = null;
    try std.testing.expect(!correlatedReply(msg, 7, ":1.42"));
    msg.headers.reply_serial = 7;
    msg.headers.unix_fds = 1;
    try std.testing.expect(!correlatedReply(msg, 7, ":1.42"));
}
