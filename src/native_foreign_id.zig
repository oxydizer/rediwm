//! Shared stable identifier for the foreign-toplevel protocol and recorder.
const std = @import("std");

pub fn format(storage: *[33]u8, generation: u64, id: u64) [:0]u8 {
    return std.fmt.bufPrintSentinel(storage, "{x:0>16}{x:0>16}", .{ generation, id }, 0) catch unreachable;
}
