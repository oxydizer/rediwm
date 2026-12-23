comptime {
    _ = @import("native_protocols.zig");
    _ = @import("native_visibility.zig");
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

pub export fn native_layer_layout(full: *const layers.Box, usable: *layers.Box, request: *const layers.Request, mapped: bool, box: *layers.Box) void {
    box.* = layers.place(full.*, usable, request.*, mapped);
}

pub export fn native_output_positions(boxes: [*]layers.Box, count: usize, pinned: u32) void {
    var row: @import("output/auto_row.zig") = .{};
    for (boxes[0..count], 0..) |box, index| {
        if (pinned & (@as(u32, 1) << @intCast(index)) != 0) row.include(box.x, box.y, box.width);
    }
    for (boxes[0..count], 0..) |*box, index| {
        if (pinned & (@as(u32, 1) << @intCast(index)) == 0)
            box.x, box.y = row.take(box.width);
    }
}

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

extern fn run_headless(socket: [*:0]const u8) c_int;

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 2) {
        std.debug.print("usage: rediwm-native-headless native-NAME\n", .{});
        return 2;
    }
    return @intCast(run_headless(args[1]));
}
