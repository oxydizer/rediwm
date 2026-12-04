const std = @import("std");
const expect = std.testing.expect;
const layout = @import("overview_layout.zig");

test "four windows use two equal rows; five centre two above three" {
    const area: layout.Rect = .{ .x = 1280, .y = -100, .width = 1280, .height = 720 };
    {
        const top_left = layout.place(4, 0, area, 1000, 800);
        const top_right = layout.place(4, 1, area, 1000, 800);
        const bottom_left = layout.place(4, 2, area, 1000, 800);
        const bottom_right = layout.place(4, 3, area, 1000, 800);
        try expect(top_left.y == top_right.y and bottom_left.y == bottom_right.y and top_left.y < bottom_left.y);
        try expect(top_left.x == bottom_left.x and top_right.x == bottom_right.x);
    }
    {
        const top_left = layout.place(5, 0, area, 1000, 800);
        const top_right = layout.place(5, 1, area, 1000, 800);
        const bottom_left = layout.place(5, 2, area, 1000, 800);
        const bottom_middle = layout.place(5, 3, area, 1000, 800);
        const bottom_right = layout.place(5, 4, area, 1000, 800);
        try expect(top_left.y == top_right.y and bottom_left.y == bottom_middle.y and
            bottom_middle.y == bottom_right.y and top_left.y < bottom_left.y);
        try std.testing.expectApproxEqAbs(area.x + area.width / 2, (top_left.x + top_right.x + top_right.width) / 2, 0.001);
        try expect(top_left.x > bottom_left.x and top_right.x < bottom_right.x);
    }
}

test "mixed aspect previews fit without intersections on small and large outputs" {
    for ([_]f64{ 320, 1280, 2560 }) |width| for (1..65) |count| {
        const area: layout.Rect = .{ .x = -320, .y = 20, .width = width, .height = width * 0.6 };
        for (0..count) |i| {
            const w: f64 = if (i % 2 == 0) 2200 else 240;
            const h: f64 = if (i % 2 == 0) 300 else 1500;
            const preview = layout.place(count, i, area, w, h);
            try expect(preview.width > 0 and preview.height > 0);
            try std.testing.expectApproxEqAbs(w / h, preview.width / preview.height, 0.0001);
            try expect(preview.x >= area.x and preview.y >= area.y);
            try expect(preview.x + preview.width <= area.x + area.width);
            try expect(preview.y + preview.height <= area.y + area.height + 0.001);
            for (0..i) |j| {
                const earlier = layout.place(count, j, area, if (j % 2 == 0) 2200 else 240, if (j % 2 == 0) 300 else 1500);
                try expect(preview.x + preview.width <= earlier.x or earlier.x + earlier.width <= preview.x or
                    preview.y + preview.height <= earlier.y or earlier.y + earlier.height <= preview.y);
            }
        }
    };
}
