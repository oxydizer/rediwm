//! Standalone comparison of circular hit authority and production scene SDF.
//! cc -std=c11 -O2 -c tests/switcher_sector_reference.c -o /tmp/switcher-sector-reference.o
//! zig test src/switcher_sector_authority_test.zig /tmp/switcher-sector-reference.o -lc
const std = @import("std");
const layout = @import("switcher/layout.zig");
const Spec = @import("scene_sector.zig").Spec;
extern fn switcher_sector_reference(x: f64, y: f64, sector: *const Spec) f64;

test "actual shared C sector distance agrees with circular paint-hit sector samples" {
    var hits: usize = 0;
    var misses: usize = 0;
    for ([_]f64{ 0, 0.2, 1.5, 6.25 }) |rotation| {
        for ([_]f64{ 0.4, 0.7, 1 }) |appear| {
            const frame = layout.Frame.init(640, 19, 1, 9, rotation, 0.7, appear);
            for (8..16) |group| for ([_]f64{ 0, 0.5, 1.9 }) |depth| {
                const card = frame.place(group, depth).?;
                const sector = card.sector;
                var y: i32 = 0;
                while (y < sector.height) : (y += 7) {
                    var x: i32 = 0;
                    while (x < sector.width) : (x += 7) {
                        const px: f64 = @as(f64, @floatFromInt(x)) + 0.5;
                        const py: f64 = @as(f64, @floatFromInt(y)) + 0.5;
                        const distance = switcher_sector_reference(px, py, &sector.arc);
                        // The old Classic angular epsilon is preserved; do
                        // not compare points on the numeric equality edge.
                        if (@abs(distance) < 1e-6) continue;
                        const picked = layout.contains(sector, @as(f64, @floatFromInt(sector.x)) + px, @as(f64, @floatFromInt(sector.y)) + py);
                        try std.testing.expectEqual(distance < 0, picked);
                        if (picked) hits += 1 else misses += 1;
                    }
                }
            };
        }
    }
    try std.testing.expect(hits > 1000 and misses > 1000);
    std.debug.print("sector reference: {d} inside, {d} outside\n", .{ hits, misses });
}
