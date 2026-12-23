const std = @import("std");

comptime {
    _ = @import("native_seat_protocols.zig");
    _ = @import("native_scroll.zig");
    _ = @import("native_headless.zig").frame_time_ms;
    _ = @import("native_headless.zig").frame_time_ns;
    _ = @import("native_headless.zig").native_wake_fd;
    _ = @import("native_headless.zig").native_layer_layout;
    _ = @import("native_headless.zig").native_output_positions;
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

pub export fn native_activation_token(name: [*]u8, capacity: usize) bool {
    var random: [16]u8 = undefined;
    @import("platform").login_io.random(&random) catch return false;
    const encoded = std.fmt.bytesToHex(random, .lower);
    if (capacity != encoded.len + 1) return false;
    @memcpy(name[0..encoded.len], &encoded);
    name[encoded.len] = 0;
    return true;
}

const Limits = extern struct { min_width: i32, min_height: i32, max_width: i32, max_height: i32 };
const Box = extern struct { x: i32, y: i32, width: i32, height: i32 };

/// Native client-side decorations are already part of the logical client box.
pub export fn native_resize(width: i32, height: i32, dx: f64, dy: f64, top: bool, bottom: bool, left: bool, right: bool, limits: *const Limits, result: *Box) void {
    const resize = @import("resize.zig");
    const snapshot = resize.createSnapshot(0, 0, 0, 0, width, height, 0, 0, 0, .{
        .top = top,
        .bottom = bottom,
        .left = left,
        .right = right,
    });
    const size = resize.computeDesiredClientSize(snapshot, dx, dy, .{
        .min_width = limits.min_width,
        .min_height = limits.min_height,
        .max_width = limits.max_width,
        .max_height = limits.max_height,
    });
    const offset = resize.computeFramePosition(snapshot, size.width, size.height);
    result.* = .{ .x = offset.x, .y = offset.y, .width = size.width, .height = size.height };
}
