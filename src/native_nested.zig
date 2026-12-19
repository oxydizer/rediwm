const std = @import("std");

comptime {
    _ = @import("native_headless.zig").frame_time_ms;
    _ = @import("native_headless.zig").frame_time_ns;
    _ = @import("native_headless.zig").native_wake_fd;
}

extern fn run_nested(parent: [*:0]const u8, socket: [*:0]const u8, host: ?*const anyopaque) c_int;

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 3) {
        std.debug.print("usage: rediwm-native-nested PARENT native-NAME\n", .{});
        return 2;
    }
    return @intCast(run_nested(args[1], args[2], null));
}
