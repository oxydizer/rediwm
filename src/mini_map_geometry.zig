//! Pure world ↔ mini-map geometry. Map coordinates start at the grid edge.
const std = @import("std");
const camera = @import("camera.zig");
pub const Position = @import("config").types.MiniMapPosition;
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    pub fn contains(rect: Rect, x: f64, y: f64) bool {
        return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
    }
};
pub const Map = struct {
    world: Rect,
    width: f64,
    height: f64,
    scale: f64,
    /// The map is the reachable canvas and nothing else: zooming out never
    /// pads it (the viewport marker is clipped to the map instead).
    pub fn init(bounds: camera.Bounds, max_w: f64, max_h: f64) Map {
        const w = bounds.width + 2 * bounds.max_x;
        const h = bounds.height + 2 * bounds.max_y;
        const scale = @min(max_w / @max(1, w), max_h / @max(1, h));
        return .{ .world = .{ .x = bounds.origin_x + (bounds.width - w) / 2, .y = bounds.origin_y + (bounds.height - h) / 2, .w = w, .h = h }, .width = w * scale, .height = h * scale, .scale = scale };
    }
    pub fn project(map: Map, rect: Rect) Rect {
        return .{ .x = (rect.x - map.world.x) * map.scale, .y = (rect.y - map.world.y) * map.scale, .w = rect.w * map.scale, .h = rect.h * map.scale };
    }
    pub fn point(map: Map, x: f64, y: f64) camera.Vec {
        return .{ .x = map.world.x + x / map.scale, .y = map.world.y + y / map.scale };
    }
    pub fn viewport(map: Map, cam: camera.Camera, bounds: camera.Bounds, output: Rect) Rect {
        const corner = cam.toWorld(bounds, output.x, output.y);
        return map.project(.{ .x = corner.x, .y = corner.y, .w = output.w / cam.zoom(), .h = output.h / cam.zoom() });
    }
    pub fn drag(map: Map, cam: camera.Camera, bounds: camera.Bounds, output: Rect, x: f64, y: f64, anchor: camera.Vec) camera.Camera {
        const spot = map.point(x - anchor.x, y - anchor.y);
        var result = cam;
        result.offset_x = spot.x - bounds.origin_x - (output.x - bounds.origin_x) / cam.zoom();
        result.offset_y = spot.y - bounds.origin_y - (output.y - bounds.origin_y) / cam.zoom();
        result.clamp(bounds);
        return result;
    }
};

test "map drag round trips at negative origins and fractional zoom" {
    const b = camera.computeGridBounds(-1920, -200, 3200, 1080, 4, 2);
    const out: Rect = .{ .x = -1920, .y = -200, .w = 1920, .h = 1080 };
    const cam: camera.Camera = .{ .offset_x = 123, .offset_y = -321, .zoom_value = 0.85 };
    const m = Map.init(b, 220, 140);
    const v = m.viewport(cam, b, out);
    const anchor: camera.Vec = .{ .x = v.w / 3, .y = v.h / 4 };
    const same = m.drag(cam, b, out, v.x + anchor.x, v.y + anchor.y, anchor);
    try std.testing.expectApproxEqAbs(cam.offset_x, same.offset_x, 0.000001);
    try std.testing.expectApproxEqAbs(cam.offset_y, same.offset_y, 0.000001);
    const moved = m.drag(cam, b, out, v.x + anchor.x + 10, v.y + anchor.y, anchor);
    try std.testing.expectApproxEqAbs(cam.offset_x + 10 / m.scale, moved.offset_x, 0.000001);
    const clamped = m.drag(cam, b, out, 10000, -10000, anchor);
    const limits = camera.offsetLimits(b, cam.zoom());
    try std.testing.expectEqual(limits.hi_x, clamped.offset_x);
    try std.testing.expectEqual(limits.lo_y, clamped.offset_y);
}

test "map fits odd even narrow and expanded canvases, and ignores zoom" {
    for ([_]u32{ 1, 2, 3, 10 }) |cols| {
        var b = camera.computeGridBounds(0, 0, 1280, 720, cols, 1);
        for ([_]f64{ 0.25, 0.85, 1, 2 }) |z| {
            const m = Map.init(b, 220, 140);
            try std.testing.expect(m.width <= 220.000001 and m.height <= 140.000001);
            try std.testing.expectEqual(b.width + 2 * b.max_x, m.world.w);
            try std.testing.expectEqual(b.height, m.world.h);
            var cam: camera.Camera = .{ .zoom_value = z };
            cam.clamp(b);
            const v = m.viewport(cam, b, .{ .x = 0, .y = 0, .w = 1280, .h = 720 });
            // At 100% or closer the viewport lies inside the map; zoomed out it
            // may be larger and is clipped by the painter.
            if (z >= 1) {
                try std.testing.expect(v.x >= -0.000001 and v.y >= -0.000001);
                try std.testing.expect(v.x + v.w <= m.width + 0.000001);
                try std.testing.expect(v.y + v.h <= m.height + 0.000001);
            }
        }
        b.max_x += 5000;
        const m = Map.init(b, 220, 140);
        try std.testing.expectEqual(b.width + 2 * b.max_x, m.world.w);
    }
}
