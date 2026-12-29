//! Differential test against the actual wlroots geometry functions.
const std = @import("std");
const c = @import("wlr_c");
const model = @import("desktop_model").geometry;
const boxes = @import("box.zig");
const Edges = @import("edges.zig").Edges;

test "neutral rectangle operations equal Classic on valid C arithmetic" {
    const input = [_]boxes.Box{
        .{ .x = -200, .y = -10, .width = 300, .height = 20 },
        .{ .x = -2, .y = -3, .width = 2, .height = 3 },
        .{ .x = 100, .y = 10, .width = 1, .height = 1 },
        .{ .x = -50, .y = 50, .width = 0, .height = -2 },
        .{ .x = 5, .y = -8, .width = 19, .height = 30 },
    };
    for (input) |a| {
        const r = a.toModel();
        try std.testing.expectEqual(a, boxes.Box.fromModel(r));
        try std.testing.expectEqual(boxes.Box.empty(&a), r.empty());
        for (input) |b| {
            try std.testing.expectEqual(boxes.Box.equal(&a, &b), r.equal(b.toModel()));
            try std.testing.expectEqual(boxes.Box.containsBox(&a, &b), r.containsRect(b.toModel()));
            var dest: boxes.Box = undefined;
            const hit = boxes.Box.intersection(&dest, &a, &b);
            const clipped = r.intersection(b.toModel());
            try std.testing.expectEqual(hit, clipped != null);
            if (clipped) |rect| try std.testing.expectEqual(dest, boxes.Box.fromModel(rect)) else try std.testing.expectEqual(boxes.Box{ .x = 0, .y = 0, .width = 0, .height = 0 }, dest);
        }
        for ([_]f64{ -300, -200, -10, -0.5, 0, 9.99, 10, 100, 100.5, 512 }) |x| {
            for ([_]f64{ -10, -9.5, 0, 10, 20 }) |y| {
                try std.testing.expectEqual(boxes.Box.containsPoint(&a, x, y), r.containsPoint(x, y));
                var dx: f64 = undefined;
                var dy: f64 = undefined;
                a.closestPoint(x, y, &dx, &dy);
                if (r.closestPoint(x, y)) |point| {
                    try std.testing.expectEqual(dx, point.x);
                    try std.testing.expectEqual(dy, point.y);
                } else try std.testing.expect(std.math.isNan(dx) and std.math.isNan(dy));
            }
        }
        const f: boxes.FBox = .{ .x = @as(f64, @floatFromInt(a.x)) + 0.25, .y = @as(f64, @floatFromInt(a.y)) - 0.125, .width = @as(f64, @floatFromInt(a.width)) - 0.5, .height = @as(f64, @floatFromInt(a.height)) + 0.25 };
        try std.testing.expectEqual(boxes.FBox.empty(&f), f.toModel().empty());
        try std.testing.expectEqual(f, boxes.FBox.fromModel(f.toModel()));
        const empty: boxes.FBox = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        try std.testing.expectEqual(boxes.FBox.equal(&f, &empty), f.toModel().equal(empty.toModel()));
        for ([_]c.wl_output_transform{ c.WL_OUTPUT_TRANSFORM_NORMAL, c.WL_OUTPUT_TRANSFORM_90, c.WL_OUTPUT_TRANSFORM_180, c.WL_OUTPUT_TRANSFORM_270, c.WL_OUTPUT_TRANSFORM_FLIPPED, c.WL_OUTPUT_TRANSFORM_FLIPPED_90, c.WL_OUTPUT_TRANSFORM_FLIPPED_180, c.WL_OUTPUT_TRANSFORM_FLIPPED_270 }, std.enums.values(model.Transform)) |protocol, transform| {
            var dest: boxes.Box = undefined;
            boxes.Box.transform(&dest, &a, protocol, 1920, 1200);
            try std.testing.expectEqual(dest, boxes.Box.fromModel(try r.transformed(transform, 1920, 1200)));
            var float_dest: boxes.FBox = undefined;
            boxes.FBox.transform(&float_dest, &f, protocol, 1920.5, 1200.25);
            try std.testing.expectEqual(float_dest, boxes.FBox.fromModel(f.toModel().transformed(transform, 1920.5, 1200.25)));
        }
    }
    for (0..16) |mask| {
        const edges: Edges = @bitCast(@as(u32, @intCast(mask)));
        try std.testing.expectEqual(edges, Edges.fromModel(edges.toModel()));
    }
}
