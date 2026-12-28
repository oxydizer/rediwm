comptime {
    _ = @import("native_capture.zig");
    _ = @import("native_core.zig");
    _ = @import("native_auto_layout_exports.zig");
    _ = @import("native_protocols.zig");
    _ = @import("native_server.zig");
    if (@hasDecl(@import("native_scene"), "gles_start")) _ = @import("native_gles.zig");
    if (@hasDecl(@import("native_scene"), "vulkan_start")) _ = @import("native_vulkan.zig");
    _ = @import("native_shell.zig");
}

const std = @import("std");
const clock = @import("platform").clock;

pub export fn frame_time_ms() u32 {
    return @truncate(@as(u64, @intCast(clock.monotonicMs())));
}

pub export fn frame_time_ns() u64 {
    return @intCast(clock.monotonicNs());
}

pub export fn native_wake_fd() c_int {
    return @import("platform").wake.create() orelse -1;
}

const layers = @import("layer_layout.zig");

pub export fn native_x11_geometry(box: *layers.Box, factor: f64, to_x: bool) void {
    const scale = @import("xwayland_scale.zig");
    if (to_x) {
        box.* = scale.outputBox(box.*, 0, 0, factor);
    } else {
        box.x = scale.worldFloor(box.x, factor);
        box.y = scale.worldFloor(box.y, factor);
        box.width = scale.worldLength(box.width, factor);
        box.height = scale.worldLength(box.height, factor);
    }
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 2) {
        std.debug.print("usage: rediwm-native-headless native-NAME\n", .{});
        return 2;
    }
    return @intCast(@import("native_server.zig").run_server(args[1], null));
}
