//! Native player runtime entry point.
const std = @import("std");
pub fn main(init: std.process.Init) !void {
    try @import("player/runtime.zig").run(init);
}
