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

extern fn run_headless(socket: [*:0]const u8) c_int;

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    if (args.len != 2) {
        std.debug.print("usage: rediwm-native-headless native-NAME\n", .{});
        return 2;
    }
    return @intCast(run_headless(args[1]));
}
