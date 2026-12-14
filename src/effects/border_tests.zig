const std = @import("std");
const border = @import("border.zig");
const shape = @import("ui").window_shape;

test "border halo encloses and closes rounded and polygon frames" {
    const outline = (try shape.parse("0 16, 16 0, -0 0, -0 -0, 0 -0")).?;
    const polygon = shape.resolve(outline, 400, 300, 1);
    for ([_]?shape.Resolved{ null, polygon }) |poly| {
        const geo = border.mesh(400, 300, 12, poly, 18, 0.8, .{});
        try std.testing.expectEqual(@as(u32, 1), geo.mesh.edge);
        try std.testing.expect(geo.mesh.count <= geo.mesh.vertices.len);
        try std.testing.expect(geo.x < 0 and geo.y < 0 and geo.width > 400 and geo.height > 300);
        try std.testing.expectEqual(geo.mesh.vertices[0], geo.mesh.vertices[geo.mesh.count - 2]);
        try std.testing.expectEqual(geo.mesh.vertices[1], geo.mesh.vertices[geo.mesh.count - 1]);
        for (geo.mesh.vertices[0..geo.mesh.count]) |v| {
            try std.testing.expect(v[0] >= 0 and v[0] <= 1 and v[1] >= 0 and v[1] <= 1);
        }
    }
    try std.testing.expectEqual(@as(u32, 0), border.mesh(400, 300, 12, null, 18, 0, .{}).mesh.count);
}
