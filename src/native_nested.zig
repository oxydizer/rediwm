const std = @import("std");

comptime {
    _ = @import("native_nested_output.zig");
    _ = @import("native_pointer.zig");
    _ = @import("native_seat.zig");
    _ = @import("native_seat_protocols.zig");
    _ = @import("native_scroll.zig");
    if (@hasDecl(@import("native_scene"), "xwm_init")) {
        _ = @import("native_xselection.zig");
        _ = @import("native_xwm.zig");
    }
    _ = @import("native_headless.zig").frame_time_ms;
    _ = @import("native_headless.zig").frame_time_ns;
    _ = @import("native_headless.zig").native_wake_fd;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 3) {
        std.debug.print("usage: rediwm-native-nested PARENT native-NAME\n", .{});
        return 2;
    }
    return @intCast(@import("native_nested_output.zig").run_nested(args[1], args[2], null));
}

pub export fn native_activation_token(name: [*]u8, capacity: usize) bool {
    var random: [16]u8 = undefined;
    @import("platform").login_io.random(&random) catch return false;
    const encoded = std.fmt.bytesToHex(random, .lower);
    if (capacity != encoded.len + 1) return false;
    @memcpy(name[0..encoded.len], &encoded);
    name[encoded.len] = 0;
    return true;
}
