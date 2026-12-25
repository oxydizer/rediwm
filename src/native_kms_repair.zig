// Each primary target retains its own repair since its last complete draw.
// A scanout target cannot assume it was the previous displayed frame.
const std = @import("std");
const Box = @import("native_scene").struct_rediwm_snap;
const rect = @import("native_damage_rect.zig");

pub const Repair = struct {
    pending: [2]Box = @splat(.{}),
    valid: [2]bool = @splat(false),
    cursor: [2]Box = @splat(.{}),

    pub fn invalidate(self: *Repair) void {
        self.* = .{};
    }

    pub fn area(self: *Repair, slot: usize, whole: Box, changed: Box, software_cursor: Box) Box {
        for (&self.pending) |*damage| rect.include(damage, rect.local(whole, changed));
        if (!self.valid[slot]) return whole;
        var result = self.pending[slot];
        // Erase the previous software cursor in this particular buffer and
        // draw its new image. A hardware cursor has an empty rectangle.
        rect.include(&result, rect.local(whole, self.cursor[slot]));
        rect.include(&result, rect.local(whole, software_cursor));
        return result;
    }

    pub fn rendered(self: *Repair, slot: usize, software_cursor: Box) void {
        self.valid[slot] = true;
        self.pending[slot] = .{};
        self.cursor[slot] = software_cursor;
    }
};

test "alternating slots accumulate two publications, including cursor removal" {
    var repair: Repair = .{};
    const whole: Box = .{ .width = 100, .height = 80 };
    const one: Box = .{ .x = 1, .y = 2, .width = 3, .height = 4 };
    const two: Box = .{ .x = 7, .y = 8, .width = 9, .height = 10 };
    const three: Box = .{ .x = 10, .y = 12, .width = 2, .height = 2 };
    const cursor: Box = .{ .x = 95, .y = 75, .width = 12, .height = 12 };
    try std.testing.expectEqualDeep(whole, repair.area(0, whole, one, cursor));
    repair.rendered(0, cursor);
    try std.testing.expectEqualDeep(whole, repair.area(1, whole, two, .{}));
    repair.rendered(1, .{});
    try std.testing.expectEqualDeep(Box{ .x = 7, .y = 8, .width = 93, .height = 72 }, repair.area(0, whole, three, .{}));
    repair.rendered(0, .{});
    try std.testing.expectEqualDeep(three, repair.area(1, whole, .{}, .{}));
    repair.rendered(1, .{});
    try std.testing.expectEqualDeep(Box{}, repair.area(0, whole, .{}, .{}));
    repair.invalidate();
    try std.testing.expectEqualDeep(whole, repair.area(1, whole, .{}, .{}));
}

test "each repaired back buffer equals full redraw across animated changes" {
    const w = 12;
    const h = 8;
    const whole: Box = .{ .width = w, .height = h };
    var repair: Repair = .{};
    var buffers: [2][w * h]u32 = @splat(@splat(0));
    var scene: [w * h]u32 = @splat(1);
    for (0..40) |frame| {
        const slot = frame % 2;
        const x: c_int = @intCast((frame * 3) % w);
        const y: c_int = @intCast((frame * 5) % h);
        const changed: Box = .{ .x = x, .y = y, .width = 1, .height = 1 };
        scene[@as(usize, @intCast(y)) * w + @as(usize, @intCast(x))] = @intCast(frame + 2);
        const cursor: Box = if (frame % 5 == 0) .{} else .{ .x = @as(c_int, @intCast(frame % w)) - 1, .y = 2, .width = 3, .height = 2 };
        // Overlay/direct-scanout ownership can replace either target.
        if (frame == 17) {
            repair.invalidate();
            buffers = @splat(@splat(0));
        }
        const area = repair.area(slot, whole, changed, cursor);
        var reference = scene;
        const clipped = rect.local(whole, cursor);
        for (0..h) |row| for (0..w) |col| {
            const px: c_int = @intCast(col);
            const py: c_int = @intCast(row);
            if (px >= clipped.x and px < clipped.x + clipped.width and py >= clipped.y and py < clipped.y + clipped.height) reference[row * w + col] = 0xff;
            if (px >= area.x and px < area.x + area.width and py >= area.y and py < area.y + area.height) buffers[slot][row * w + col] = reference[row * w + col];
        };
        try std.testing.expectEqualDeep(reference, buffers[slot]);
        repair.rendered(slot, cursor);
    }
}
