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

/// Read exactly one complete frame until EOF, using an absolute boot-clock
/// deadline. Ownership of fd transfers to this function on entry. Only the
/// independent worker may wait here; never run this on the compositor loop.
pub fn receive(fd: c_int, io: std.Io, controller: *local.Controller, store: *items.ItemStore, expected: local.Ticket, deadline_ms: u64) !bool {
    defer _ = c.close(fd);
    errdefer _ = controller.cancel(expected);
    const bytes = try secure.alloc(u8, max_frame + 1);
    defer free(bytes);
    var used: usize = 0;
    while (true) {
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
        const got = c.read(fd, bytes[used..].ptr, bytes.len - used);
        if (got < 0) {
            const err = std.posix.errno(got);
            if (err == .INTR or err == .AGAIN) continue;
            return error.PromptChannelFailed;
        }
        if (got == 0) break;
        used += @intCast(got);
        if (used > max_frame) return error.InvalidFrame;
    }
    const frame = try decode(bytes[0..used]);
    if (frame.ticket.generation != expected.generation or frame.ticket.mode != expected.mode) return error.PromptRetired;
    const now = nowMs(io);
    if (now >= deadline_ms) return error.PromptTimeout;
    if (frame.action == .cancel) {
        if (!controller.cancel(expected)) return error.PromptRetired;
        return false;
    }
    // Forward only the expected one-shot ticket; the controller independently
    // rechecks state and deadline before committing. Memory is wiped even
    // if the underlying operation fails.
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
