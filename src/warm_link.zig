//! Private SOCK_SEQPACKET channel for the two bundled single-window apps.
//! The compositor owns one end. The managed client receives the other as
//! stdin. A new window and all of its state are built on each reuse.
const std = @import("std");
const c = @import("c");

pub const argument = "--warm";
pub const recycle = "reopen";
pub const Ready = extern struct { generation: u64, pss: u64 };

var generation: u64 = 0;

pub fn ready() void {
    generation += 1;
    const message: Ready = .{ .generation = generation, .pss = @import("system_monitor/proc.zig").selfPss() orelse 0 };
    _ = c.send(0, &message, @sizeOf(Ready), c.MSG_NOSIGNAL | c.MSG_DONTWAIT);
}

/// Only an explicit compositor close can consume a one-shot reuse request.
/// Ctrl+Q, a lost connection and normal unmanaged launches always exit.
pub fn again(closed_by_server: bool) bool {
    if (!closed_by_server) return false;
    var buf: [recycle.len + 1]u8 = undefined;
    const size = c.recv(0, &buf, buf.len, c.MSG_DONTWAIT);
    return size == recycle.len and std.mem.eql(u8, buf[0..recycle.len], recycle);
}
