//! Inherited Unix SEQPACKET pair. Commands carry no credentials. Only
//! prompt_channel.encode/decode carries responses, bound to a local ticket.
const std = @import("std");
const c = std.c;
const posix = std.posix;
const Ticket = @import("prompt_frame.zig").Ticket;
pub const Command = enum(u8) {
    start = 'S', manual = 'M', rotate = 'P', lock = 'L', block = 'B', unblock = 'U',
    ready = 'R', closed = 'D', rejected = 'F', refused = 'X',
    vault_present = 'V', vault_absent = 'A',
};

pub fn send(fd: c_int, bytes: []const u8) !void {
    while (true) {
        const n = c.sendto(fd, bytes.ptr, bytes.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0);
        if (n == bytes.len) return;
        if (n < 0 and posix.errno(n) == .INTR) continue;
        return error.ControlLost;
    }
}

pub fn command(fd: c_int, cmd: Command) !void {
    try send(fd, &.{@backingInt(cmd)});
}

pub fn offer(fd: c_int, ticket: Ticket) !void {
    var data: [10]u8 = undefined;
    data[0] = 'P';
    data[1] = @backingInt(ticket.mode);
    std.mem.writeInt(u64, data[2..10], ticket.generation, .little);
    try send(fd, &data);
}

pub fn ticketOf(data: []const u8) !Ticket {
    if (data.len != 10 or data[0] != 'P') return error.InvalidOffer;
    const mode = std.enums.fromInt(@import("prompt_frame.zig").Mode, data[1]) orelse return error.InvalidOffer;
    const generation = std.mem.readInt(u64, data[2..10], .little);
    if (generation == 0) return error.InvalidOffer;
    return .{ .generation = generation, .mode = mode };
}

pub fn receive(fd: c_int, bytes: []u8) !?[]const u8 {
    while (true) {
        var iov: posix.iovec = .{ .base = bytes.ptr, .len = bytes.len };
        var msg: c.msghdr = std.mem.zeroes(c.msghdr);
        msg.iov = @ptrCast(&iov);
        msg.iovlen = 1;
        const n = c.recvmsg(fd, &msg, posix.MSG.DONTWAIT);
        if (n < 0) switch (posix.errno(n)) {
            .INTR => continue,
            .AGAIN => return null,
            else => return error.ControlLost,
        };
        if (n == 0 or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0) return error.ControlLost;
        return bytes[0..@intCast(n)];
    }
}

/// Give pending private commands and EOF priority over public bus work.
pub fn quiet(fd: c_int) bool {
    var byte: [1]u8 = undefined;
    var iov: posix.iovec = .{ .base = &byte, .len = 1 };
    var msg: c.msghdr = std.mem.zeroes(c.msghdr);
    msg.iov = @ptrCast(&iov);
    msg.iovlen = 1;
    const n = c.recvmsg(fd, &msg, posix.MSG.DONTWAIT | posix.MSG.PEEK);
    return n < 0 and posix.errno(n) == .AGAIN;
}
