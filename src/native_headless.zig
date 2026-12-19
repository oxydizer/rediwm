const std = @import("std");
const clock = @import("platform/clock.zig");

pub export fn frame_time_ms() u32 {
    return @truncate(@as(u64, @intCast(clock.monotonicMs())));
}

pub export fn frame_time_ns() u64 {
    return @intCast(clock.monotonicNs());
}

pub export fn native_wake_fd() c_int {
    return @import("platform/wake.zig").create() orelse -1;
}

extern fn run_headless(socket: [*:0]const u8) c_int;

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 2) {
        std.debug.print("usage: rediwm-native-headless native-NAME\n", .{});
        return 2;
    }
    return @intCast(run_headless(args[1]));
}
