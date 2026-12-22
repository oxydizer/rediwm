//! One-shot framed transport for a worker-created anonymous pipe.
//! No path, listener, D-Bus method or ambient descriptor lookup. The caller
//! must give the write end only to its explicitly spawned local prompt.
//! The noninstalled fixture and tests use disposable synthetic values.
const std = @import("std");
const local = @import("local_prompt.zig");
const items = @import("vault_items.zig");
const limit = @import("vault_envelope.zig").max_password_bytes;
const secure = @import("../network/secure_allocator.zig").allocator;
const c = std.c;

const magic = "RDIPRM\x01\x00";
const header_len = 24;
pub const max_frame = header_len + 2 * limit;
pub const Action = enum(u8) { cancel, submit };

pub fn nowMs(io: std.Io) u64 {
    const ns = std.Io.Clock.boot.now(io).nanoseconds;
    return std.math.cast(u64, @divFloor(ns, std.time.ns_per_ms)) orelse 0;
}

pub const Frame = struct {
    action: Action,
    ticket: local.Ticket,
    password: []const u8,
    confirmation: []const u8,
};

pub fn encode(ticket: local.Ticket, action: Action, password: []const u8, confirmation: []const u8) ![]u8 {
    if (ticket.generation == 0 or password.len > limit or confirmation.len > limit) return error.InvalidFrame;
    if (action == .cancel and (password.len != 0 or confirmation.len != 0)) return error.InvalidFrame;
    if (ticket.mode == .unlock and confirmation.len != 0) return error.InvalidFrame;
    const bytes = try secure.alloc(u8, header_len + password.len + confirmation.len);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], magic);
    bytes[8] = @backingInt(action);
    bytes[9] = @backingInt(ticket.mode);
    std.mem.writeInt(u64, bytes[12..20], ticket.generation, .little);
    std.mem.writeInt(u16, bytes[20..22], @intCast(password.len), .little);
    std.mem.writeInt(u16, bytes[22..24], @intCast(confirmation.len), .little);
    @memcpy(bytes[header_len..][0..password.len], password);
    @memcpy(bytes[header_len + password.len ..], confirmation);
    return bytes;
}

pub fn free(bytes: []u8) void {
    secure.free(bytes);
}

pub fn decode(bytes: []const u8) !Frame {
    if (bytes.len < header_len or bytes.len > max_frame or !std.mem.eql(u8, bytes[0..8], magic)) return error.InvalidFrame;
    if (bytes[10] != 0 or bytes[11] != 0) return error.InvalidFrame;
    const action = std.enums.fromInt(Action, bytes[8]) orelse return error.InvalidFrame;
    const mode = std.enums.fromInt(local.Mode, bytes[9]) orelse return error.InvalidFrame;
    const generation = std.mem.readInt(u64, bytes[12..20], .little);
    const first: usize = std.mem.readInt(u16, bytes[20..22], .little);
    const second: usize = std.mem.readInt(u16, bytes[22..24], .little);
    if (generation == 0 or first > limit or second > limit or bytes.len != header_len + first + second) return error.InvalidFrame;
    if (action == .cancel and (first != 0 or second != 0)) return error.InvalidFrame;
    if (mode == .unlock and second != 0) return error.InvalidFrame;
    return .{
        .action = action,
        .ticket = .{ .generation = generation, .mode = mode },
        .password = bytes[header_len..][0..first],
        .confirmation = bytes[header_len + first ..],
    };
}

/// One frame, bounded in locked memory, for an event-driven prompt owner.
/// Each readiness callback performs at most one successful read. A complete
/// record is not accepted until EOF. A returned Frame borrows this storage;
/// retire the reader immediately after handling the result.
pub const SubmissionReader = struct {
    bytes: []u8,
    used: usize = 0,
    finished: bool = false,

    pub fn init() !SubmissionReader {
        return .{ .bytes = try secure.alloc(u8, max_frame + 1) };
    }

    pub fn deinit(self: *SubmissionReader) void {
        free(self.bytes);
        self.* = undefined;
    }

    pub fn readReady(self: *SubmissionReader, fd: c_int, expected: local.Ticket) !?Frame {
        if (self.finished) return error.PromptRetired;
        errdefer {
            self.finished = true;
            std.crypto.secureZero(u8, self.bytes);
        }
        while (true) {
            const n = c.read(fd, self.bytes[self.used..].ptr, self.bytes.len - self.used);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .INTR) continue;
                if (err == .AGAIN) return null;
                return error.PromptChannelFailed;
            }
            if (n == 0) {
                self.finished = true;
                const frame = try decode(self.bytes[0..self.used]);
                if (frame.ticket.generation != expected.generation or frame.ticket.mode != expected.mode)
                    return error.PromptRetired;
                return frame;
            }
            self.used += @intCast(n);
            if (self.used > max_frame) return error.InvalidFrame;
            return null;
        }
    }
};

/// Read exactly one complete frame until EOF, using an absolute boot-clock
/// deadline. Ownership of fd transfers to this function on entry. Only the
/// independent worker may wait here; never run this on the compositor loop.
pub fn receive(fd: c_int, io: std.Io, controller: *local.Controller, store: *items.ItemStore, expected: local.Ticket, deadline_ms: u64) !bool {
    defer _ = c.close(fd);
    errdefer _ = controller.cancel(expected);
    var reader = try SubmissionReader.init();
    defer reader.deinit();
    const frame = while (true) {
        const now = nowMs(io);
        if (now >= deadline_ms) return error.PromptTimeout;
        var pollfd = [_]c.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const remaining: c_int = @intCast(@min(deadline_ms - now, 1000));
        const ready = c.poll(&pollfd, 1, remaining);
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return error.PromptChannelFailed;
        }
        if (ready == 0) continue;
        if ((pollfd[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) == 0) return error.PromptChannelFailed;
        if (try reader.readReady(fd, expected)) |value| break value;
    };
    const now = nowMs(io);
    if (now >= deadline_ms) return error.PromptTimeout;
    if (frame.action == .cancel) {
        if (!controller.cancel(expected)) return error.PromptRetired;
        return false;
    }
    try controller.append(expected, .password, now, frame.password);
    if (expected.mode == .setup) try controller.append(expected, .confirmation, now, frame.confirmation);
    try controller.submit(store, expected, now);
    return true;
}

/// Fixture helper only: write the privately held frame to the inherited pipe.
/// Does not write to stdout, a named socket or any user-supplied file path.
pub fn writeAll(fd: c_int, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const got = c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (got < 0 and std.posix.errno(got) == .INTR) continue;
        if (got <= 0) return error.PromptChannelFailed;
        offset += @intCast(got);
    }
}

test "one-shot framing validates extent, mode, generation and cancellation" {
    const ticket: local.Ticket = .{ .generation = 7, .mode = .setup };
    const bytes = try encode(ticket, .submit, "synthetic password", "synthetic password");
    defer free(bytes);
    const frame = try decode(bytes);
    try std.testing.expectEqual(ticket, frame.ticket);
    try std.testing.expectEqualStrings("synthetic password", frame.password);
    try std.testing.expectEqualStrings("synthetic password", frame.confirmation);
    for (0..bytes.len) |n| try std.testing.expectError(error.InvalidFrame, decode(bytes[0..n]));
    bytes[10] = 1;
    try std.testing.expectError(error.InvalidFrame, decode(bytes));
    bytes[10] = 0;
    bytes[8] = 8;
    try std.testing.expectError(error.InvalidFrame, decode(bytes));
    bytes[8] = 1;
    bytes[9] = 1;
    try std.testing.expectError(error.InvalidFrame, decode(bytes));
    try std.testing.expectError(error.InvalidFrame, encode(ticket, .cancel, "unexpected", ""));
    const cancel = try encode(ticket, .cancel, "", "");
    defer free(cancel);
    try std.testing.expectEqual(Action.cancel, (try decode(cancel)).action);
}

fn privateFixturePipe(bytes: []const u8) !c_int {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeUnavailable;
    errdefer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    try writeAll(fds[1], bytes);
    return fds[0];
}

test "anonymous pipe cancellation, malformed data, and authenticated setup and unlock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "vault", .fromMode(0o700));
    const dir = try tmp.dir.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    var controller = try local.Controller.init();
    defer controller.deinit();
    const start = nowMs(io);
    const deadline = start + local.lifetime_ms;
    const cancelled = try controller.begin(&store, .setup, start);
    const cancel = try encode(cancelled, .cancel, "", "");
    defer free(cancel);
    try std.testing.expect(!try receive(try privateFixturePipe(cancel), io, &controller, &store, cancelled, deadline));
    try std.testing.expect(store.vault.isLocked());
    const rejected = try controller.begin(&store, .setup, nowMs(io));
    try std.testing.expectError(error.InvalidFrame, receive(try privateFixturePipe("truncated"), io, &controller, &store, rejected, deadline));
    try std.testing.expect(store.vault.isLocked());
    const setup = try controller.begin(&store, .setup, nowMs(io));
    try std.testing.expectError(error.PromptRetired, receive(try privateFixturePipe(cancel), io, &controller, &store, setup, deadline));
    const retry = try controller.begin(&store, .setup, nowMs(io));
    const password = "synthetic private channel password";
    const submitted = try encode(retry, .submit, password, password);
    defer free(submitted);
    try std.testing.expect(try receive(try privateFixturePipe(submitted), io, &controller, &store, retry, deadline));
    store.lock();
    const unlock = try controller.begin(&store, .unlock, nowMs(io));
    const reopened = try encode(unlock, .submit, password, "");
    defer free(reopened);
    try std.testing.expect(try receive(try privateFixturePipe(reopened), io, &controller, &store, unlock, deadline));
}

/// Fixed status codes only. No passwords, arbitrary diagnostics or paths
/// ever return to the UI, and no status can authorize another submission.
pub const Status = enum(u8) {
    success = 1,
    cancelled = 2,
    authentication_failed = 3,
    invalid_input = 4,
    expired = 5,
    failed = 6,
};

pub const status_len = 20;
const status_magic = "RDIPRS\x01\x00";

pub fn statusForError(err: anyerror) Status {
    return switch (err) {
        error.AuthenticationFailed => .authentication_failed,
        error.ConfirmationMismatch, error.InvalidPassphraseLength, error.InvalidInput => .invalid_input,
        error.PromptTimeout => .expired,
        else => .failed,
    };
}

pub fn encodeStatus(generation: u64, status: Status) [status_len]u8 {
    var bytes: [status_len]u8 = @splat(0);
    @memcpy(bytes[0..8], status_magic);
    std.mem.writeInt(u64, bytes[8..16], generation, .little);
    bytes[16] = @backingInt(status);
    return bytes;
}

pub fn decodeStatus(bytes: []const u8, expected: u64) !Status {
    if (bytes.len != status_len or !std.mem.eql(u8, bytes[0..8], status_magic)) return error.InvalidStatus;
    if (expected == 0 or std.mem.readInt(u64, bytes[8..16], .little) != expected) return error.InvalidStatus;
    for (bytes[17..20]) |byte| if (byte != 0) return error.InvalidStatus;
    return std.enums.fromInt(Status, bytes[16]) orelse error.InvalidStatus;
}

/// Event-driven UI reader; only a complete response followed by EOF is
/// definitive. A short, extra, stale or invalid response is never success.
/// Call on a nonblocking inherited status read end when poll says ready.
pub const StatusReader = struct {
    bytes: [status_len + 1]u8 = undefined,
    used: usize = 0,
    finished: bool = false,

    pub fn readReady(self: *StatusReader, fd: c_int, expected: u64) !?Status {
        if (self.finished) return error.StatusRetired;
        while (true) {
            const n = c.read(fd, self.bytes[self.used..].ptr, self.bytes.len - self.used);
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .INTR) continue;
                if (err == .AGAIN) return null;
                self.finished = true;
                return error.PromptChannelFailed;
            }
            if (n == 0) {
                self.finished = true;
                return try decodeStatus(self.bytes[0..self.used], expected);
            }
            self.used += @intCast(n);
            if (self.used > status_len) {
                self.finished = true;
                return error.InvalidStatus;
            }
        }
    }
};

test "status codes use fixed metadata only and require exact generation and size" {
    for (std.enums.values(Status)) |status| {
        const bytes = encodeStatus(9, status);
        try std.testing.expectEqual(status, try decodeStatus(&bytes, 9));
        try std.testing.expectError(error.InvalidStatus, decodeStatus(&bytes, 8));
        for (0..status_len) |n| try std.testing.expectError(error.InvalidStatus, decodeStatus(bytes[0..n], 9));
    }
    var invalid = encodeStatus(9, .success);
    invalid[17] = 1;
    try std.testing.expectError(error.InvalidStatus, decodeStatus(&invalid, 9));
    invalid[17] = 0;
    invalid[16] = 255;
    try std.testing.expectError(error.InvalidStatus, decodeStatus(&invalid, 9));
}

test "status pipe accepts EOF once and refuses truncated or trailing data" {
    const packet = encodeStatus(5, .success);
    const fd = try privateFixturePipe(&packet);
    defer _ = c.close(fd);
    var reader: StatusReader = .{};
    try std.testing.expectEqual(@as(?Status, .success), try reader.readReady(fd, 5));
    try std.testing.expectError(error.StatusRetired, reader.readReady(fd, 5));
    const truncated = try privateFixturePipe(packet[0..19]);
    defer _ = c.close(truncated);
    var short: StatusReader = .{};
    try std.testing.expectError(error.InvalidStatus, short.readReady(truncated, 5));
    const extra = packet ++ [_]u8{1};
    const trailing = try privateFixturePipe(&extra);
    defer _ = c.close(trailing);
    var long: StatusReader = .{};
    try std.testing.expectError(error.InvalidStatus, long.readReady(trailing, 5));
}

test "nonblocking status reader waits for EOF even after complete success packet" {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeUnavailable;
    defer _ = c.close(fds[0]);
    var writer = fds[1];
    defer if (writer >= 0) {
        _ = c.close(writer);
    };
    const old = c.fcntl(fds[0], std.posix.F.GETFL);
    if (old < 0) return error.PipeUnavailable;
    var flags: std.posix.O = @bitCast(@as(u32, @intCast(old)));
    flags.NONBLOCK = true;
    if (c.fcntl(fds[0], std.posix.F.SETFL, @as(c_int, @bitCast(flags))) != 0) return error.PipeUnavailable;
    var reader: StatusReader = .{};
    const packet = encodeStatus(2, .success);
    try writeAll(writer, packet[0..5]);
    try std.testing.expect((try reader.readReady(fds[0], 2)) == null);
    try writeAll(writer, packet[5..]);
    try std.testing.expect((try reader.readReady(fds[0], 2)) == null);
    _ = c.close(writer);
    writer = -1;
    try std.testing.expectEqual(@as(?Status, .success), try reader.readReady(fds[0], 2));
}

test "submission reader waits for EOF and rejects an old generation" {
    const ticket: local.Ticket = .{ .generation = 42, .mode = .unlock };
    const packet = try encode(ticket, .submit, "synthetic sample passphrase", "");
    defer free(packet);
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeUnavailable;
    defer _ = c.close(fds[0]);
    var writer = fds[1];
    defer if (writer >= 0) {
        _ = c.close(writer);
    };
    const old = c.fcntl(fds[0], std.posix.F.GETFL);
    if (old < 0) return error.PipeUnavailable;
    var flags: std.posix.O = @bitCast(@as(u32, @intCast(old)));
    flags.NONBLOCK = true;
    if (c.fcntl(fds[0], std.posix.F.SETFL, @as(u32, @bitCast(flags))) < 0) return error.PipeUnavailable;
    var reader = try SubmissionReader.init();
    defer reader.deinit();
    try std.testing.expect((try reader.readReady(fds[0], ticket)) == null);
    try writeAll(writer, packet[0..7]);
    try std.testing.expect((try reader.readReady(fds[0], ticket)) == null);
    try writeAll(writer, packet[7..]);
    try std.testing.expect((try reader.readReady(fds[0], ticket)) == null);
    try std.testing.expect((try reader.readReady(fds[0], ticket)) == null);
    _ = c.close(writer);
    writer = -1;
    const frame = (try reader.readReady(fds[0], ticket)).?;
    try std.testing.expectEqualStrings("synthetic sample passphrase", frame.password);
    try std.testing.expectError(error.PromptRetired, reader.readReady(fds[0], ticket));

    const fd = try privateFixturePipe(packet);
    defer _ = c.close(fd);
    var stale = try SubmissionReader.init();
    defer stale.deinit();
    const other: local.Ticket = .{ .generation = 43, .mode = .unlock };
    try std.testing.expect((try stale.readReady(fd, other)) == null);
    try std.testing.expectError(error.PromptRetired, stale.readReady(fd, other));
    for (stale.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "submission reader rejects trailing input and never returns a partial frame" {
    const ticket: local.Ticket = .{ .generation = 7, .mode = .unlock };
    const packet = try encode(ticket, .cancel, "", "");
    defer free(packet);
    const fd = try privateFixturePipe(packet[0 .. packet.len - 1]);
    defer _ = c.close(fd);
    var partial = try SubmissionReader.init();
    defer partial.deinit();
    try std.testing.expect((try partial.readReady(fd, ticket)) == null);
    try std.testing.expectError(error.InvalidFrame, partial.readReady(fd, ticket));

    const extra = try secure.alloc(u8, packet.len + 1);
    defer free(extra);
    @memcpy(extra[0..packet.len], packet);
    extra[packet.len] = 0;
    const trailing = try privateFixturePipe(extra);
    defer _ = c.close(trailing);
    var reader = try SubmissionReader.init();
    defer reader.deinit();
    try std.testing.expect((try reader.readReady(trailing, ticket)) == null);
    try std.testing.expectError(error.InvalidFrame, reader.readReady(trailing, ticket));
}
