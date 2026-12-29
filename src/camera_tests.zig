const std = @import("std");
const camera_mod = @import("camera.zig");
const Offset = camera_mod.Offset;
const Vec = camera_mod.Vec;
const boostedScale = camera_mod.boostedScale;
const zoomPercentAtIndex = camera_mod.zoomPercentAtIndex;
const zoomAtIndex = camera_mod.zoomAtIndex;
const nearestIndex = camera_mod.nearestIndex;
const offsetLimits = camera_mod.offsetLimits;
const rubberBand = camera_mod.rubberBand;
const Camera = camera_mod.Camera;
const focusOffset = camera_mod.focusOffset;
const Bounds = camera_mod.Bounds;
const ZoomScroll = camera_mod.ZoomScroll;
const default_multiplier = camera_mod.default_multiplier;
const computeBounds = camera_mod.computeBounds;
const computeGridBounds = camera_mod.computeGridBounds;
const applyMotion = camera_mod.applyMotion;
const applyMotionRubber = camera_mod.applyMotionRubber;
const appliedOffset = camera_mod.appliedOffset;
const layoutToWorld = camera_mod.layoutToWorld;
const worldToLayout = camera_mod.worldToLayout;
const reveal = camera_mod.reveal;

test "minimum zoom fits the canvas and remains selectable with custom steps" {
    const table = camera_mod.DesktopSteps.init(&.{ 30, 155, 85, 85, 62 }, 60);
    try std.testing.expectEqualSlices(u8, &.{ 100, 85, 62, 60 }, table.items());
    const bounds = computeBounds(-100, -200, 1920, 1080, 1 / @as(f64, 0.6));
    const limits = offsetLimits(bounds, 0.6);
    try std.testing.expectApproxEqAbs(limits.lo_x, limits.hi_x, 1e-9);
    try std.testing.expectApproxEqAbs(limits.lo_y, limits.hi_y, 1e-9);
}

test "rectangular canvas sizes include even counts and a single screen" {
    const b = computeGridBounds(-200, 100, 1000, 700, 10, 2);
    try std.testing.expectEqual(@as(f64, 4500), b.max_x);
    try std.testing.expectEqual(@as(f64, 350), b.max_y);
    const single = computeGridBounds(0, 0, 1000, 700, 1, 1);
    try std.testing.expectEqual(@as(f64, 0), single.max_x);
    try std.testing.expectEqual(@as(f64, 0), single.max_y);
}

test "computeBounds default multiplier" {
    const b = computeBounds(0, 0, 1920, 1080, default_multiplier);
    try std.testing.expectEqual(@as(f64, 1920), b.max_x);
    try std.testing.expectEqual(@as(f64, 1080), b.max_y);
}

test "computeBounds multiplier 5" {
    const b = computeBounds(0, 0, 1920, 1080, 5);
    try std.testing.expectEqual(@as(f64, 3840), b.max_x);
    try std.testing.expectEqual(@as(f64, 2160), b.max_y);
}

test "computeBounds non-zero layout origin" {
    const b = computeBounds(100, 200, 1920, 1080, default_multiplier);
    try std.testing.expectEqual(@as(f64, 1920), b.max_x);
    try std.testing.expectEqual(@as(f64, 1080), b.max_y);
}

test "computeBounds zero size" {
    const b = computeBounds(0, 0, 0, 0, default_multiplier);
    try std.testing.expectEqual(@as(f64, 0), b.max_x);
    try std.testing.expectEqual(@as(f64, 0), b.max_y);
}

test "focusOffset is null when the clamped camera cannot reveal more" {
    const b = computeGridBounds(0, 0, 1920, 1080, 1, 1);
    const cam: Camera = .{};
    try std.testing.expect(focusOffset(cam, b, .{ .x = 200, .y = 900 }, .{ .x = 800, .y = 600 }, .{ .x = 0, .y = 0 }, .{ .x = 1920, .y = 1080 }, .center) == null);
}

test "applyMotion basic pan" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    var cam: Camera = .{};

    const r = applyMotion(&cam, 100, 50, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, 100), r.applied_dx, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 50), r.applied_dy, 1e-9);
    try std.testing.expectEqual(@as(i32, 100), r.offset_x);
    try std.testing.expectEqual(@as(i32, 50), r.offset_y);
    try std.testing.expectApproxEqAbs(@as(f64, 100), cam.offset_x, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 50), cam.offset_y, 1e-9);
}

test "applyMotion negative direction" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    var cam: Camera = .{};

    const r = applyMotion(&cam, -300, -200, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, -300), r.applied_dx, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -200), r.applied_dy, 1e-9);
    try std.testing.expectEqual(@as(i32, -300), r.offset_x);
    try std.testing.expectEqual(@as(i32, -200), r.offset_y);
}

test "applyMotion clamps at positive boundary" {
    const bounds: Bounds = .{ .max_x = 500, .max_y = 500 };
    var cam: Camera = .{};

    const r = applyMotion(&cam, 600, 600, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, 500), r.applied_dx, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 500), r.applied_dy, 1e-9);
    try std.testing.expectEqual(@as(i32, 500), r.offset_x);
    try std.testing.expectEqual(@as(i32, 500), r.offset_y);
    try std.testing.expectApproxEqAbs(@as(f64, 500), cam.offset_x, 1e-9);
}

test "applyMotion clamps at negative boundary" {
    const bounds: Bounds = .{ .max_x = 500, .max_y = 500 };
    var cam: Camera = .{};

    const r = applyMotion(&cam, -700, -700, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, -500), r.applied_dx, 1e-9);
    try std.testing.expectEqual(@as(i32, -500), r.offset_x);
}

test "applyMotion boundary reversal moves immediately" {
    const bounds: Bounds = .{ .max_x = 500, .max_y = 500 };
    var cam: Camera = .{};

    // Drive to positive boundary
    _ = applyMotion(&cam, 1000, 0, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, 500), cam.offset_x, 1e-9);

    // More in same direction → no movement
    const r1 = applyMotion(&cam, 50, 0, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, 0), r1.applied_dx, 1e-9);

    // Reverse → should start moving immediately
    const r2 = applyMotion(&cam, -10, 0, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, -10), r2.applied_dx, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 490), cam.offset_x, 1e-9);
}

test "applyMotion fractional accumulation" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    var cam: Camera = .{};

    _ = applyMotion(&cam, 0.3, 0, bounds);
    _ = applyMotion(&cam, 0.3, 0, bounds);
    _ = applyMotion(&cam, 0.3, 0, bounds);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), cam.offset_x, 1e-9);
    const off = appliedOffset(cam);
    try std.testing.expectEqual(@as(i32, 1), off.x);
}

test "appliedOffset rounding" {
    const cam: Camera = .{ .offset_x = 2.5, .offset_y = -3.6 };
    const off = appliedOffset(cam);
    try std.testing.expectEqual(@as(i32, 3), off.x);
    try std.testing.expectEqual(@as(i32, -4), off.y);
}

test "layoutToWorld and worldToLayout round-trip" {
    const offset: Offset = .{ .x = 100, .y = -50 };
    const world = layoutToWorld(200, 300, offset);
    try std.testing.expectEqual(@as(i32, 300), world.x);
    try std.testing.expectEqual(@as(i32, 250), world.y);

    const back = worldToLayout(world.x, world.y, offset);
    try std.testing.expectEqual(@as(i32, 200), back.x);
    try std.testing.expectEqual(@as(i32, 300), back.y);
}

test "reveal window already visible" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    const offset: Offset = .{ .x = 0, .y = 0 };
    const d = reveal(100, 100, 400, 300, 0, 0, 1920, 1080, offset, bounds, false);
    try std.testing.expectEqual(@as(i32, 0), d.dx);
    try std.testing.expectEqual(@as(i32, 0), d.dy);
}

test "reveal window off-screen to the right" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    const offset: Offset = .{ .x = 0, .y = 0 };
    // Window at world x=1800, width=400. In layout space: 1800..2200. Screen: 0..1920.
    // Shift layout by -280 to bring right edge to 1920.
    // target_ox = 0 - (-280) = +280.
    const d = reveal(1800, 100, 400, 300, 0, 0, 1920, 1080, offset, bounds, false);
    try std.testing.expectEqual(@as(i32, 280), d.dx);
    try std.testing.expectEqual(@as(i32, 0), d.dy);
}

test "reveal window off-screen to the left" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    const offset: Offset = .{ .x = 0, .y = 0 };
    // Window at world x=-200. Layout x=-200. Shift layout by +200 so left edge is at 0.
    // target_ox = 0 - 200 = -200.
    const d = reveal(-200, 100, 400, 300, 0, 0, 1920, 1080, offset, bounds, false);
    try std.testing.expectEqual(@as(i32, -200), d.dx);
    try std.testing.expectEqual(@as(i32, 0), d.dy);
}

test "reveal window off-screen to the top" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    const offset: Offset = .{ .x = 0, .y = 0 };
    const d = reveal(100, -300, 400, 300, 0, 0, 1920, 1080, offset, bounds, false);
    try std.testing.expectEqual(@as(i32, 0), d.dx);
    try std.testing.expectEqual(@as(i32, -300), d.dy);
}

test "reveal clamped to bounds" {
    const bounds: Bounds = .{ .max_x = 100, .max_y = 100 };
    const offset: Offset = .{ .x = 0, .y = 0 };
    // Window at x=-500, needs ox=-500, but clamped to -100
    const d = reveal(-500, 100, 400, 300, 0, 0, 1920, 1080, offset, bounds, false);
    try std.testing.expectEqual(@as(i32, -100), d.dx);
}

test "reveal with non-zero camera offset" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    const offset: Offset = .{ .x = 200, .y = 0 };
    // Window at world x=300, layout x = 300 - 200 = 100 (visible)
    const d = reveal(300, 100, 400, 300, 0, 0, 1920, 1080, offset, bounds, false);
    try std.testing.expectEqual(@as(i32, 0), d.dx);
    try std.testing.expectEqual(@as(i32, 0), d.dy);
}

test "reveal maximized window" {
    const bounds: Bounds = .{ .max_x = 1920, .max_y = 1080 };
    const offset: Offset = .{ .x = 0, .y = 0 };
    // Maximized window placed at world (400, 200)
    const d = reveal(400, 200, 1920, 1040, 0, 0, 1920, 1040, offset, bounds, true);
    try std.testing.expectEqual(@as(i32, 400), d.dx);
    try std.testing.expectEqual(@as(i32, 200), d.dy);
}

test "zoom anchor and world geometry round trip on negative layout" {
    const bounds = computeBounds(-1920, -200, 3200, 1080, 3);
    var camera: Camera = .{ .offset_x = -100, .offset_y = -100 };
    const anchor: Vec = .{ .x = -500, .y = 300 };
    const point = camera.toWorld(bounds, anchor.x, anchor.y);
    for ([_]usize{ 1, 2, 3, 2, 1, 0 }) |index| {
        camera.setZoom(bounds, index, anchor);
        const projected = camera.toLayout(bounds, point.x, point.y);
        try std.testing.expectApproxEqAbs(anchor.x, projected.x, 0.000001);
        try std.testing.expectApproxEqAbs(anchor.y, projected.y, 0.000001);
        const inverse = camera.toWorld(bounds, projected.x, projected.y);
        try std.testing.expectApproxEqAbs(point.x, inverse.x, 0.000001);
        try std.testing.expectApproxEqAbs(point.y, inverse.y, 0.000001);
    }
    try std.testing.expectApproxEqAbs(@as(f64, -100), camera.offset_x, 0.000001);
}

test "pan preserves screen distance at all zoom levels and reverses at bounds" {
    const bounds = computeBounds(0, 0, 1000, 700, 3);
    for (0..camera_mod.zoom_levels.len) |index| {
        var camera: Camera = .{ .zoom_index = index, .zoom_value = zoomAtIndex(index) };
        const before = camera.toLayout(bounds, 200, 200);
        _ = applyMotion(&camera, -100 / camera.zoom(), -20 / camera.zoom(), bounds);
        const after = camera.toLayout(bounds, 200, 200);
        try std.testing.expectApproxEqAbs(@as(f64, 100), after.x - before.x, 0.000001);
        try std.testing.expectApproxEqAbs(@as(f64, 20), after.y - before.y, 0.000001);
        _ = applyMotion(&camera, -100000, 0, bounds);
        const reverse = applyMotion(&camera, 1, 0, bounds);
        try std.testing.expectEqual(@as(f64, 1), reverse.applied_dx);
    }
}

test "zoom bounds contain full expanded viewport and handle undersized worlds" {
    const bounds = computeBounds(-1000, 0, 1000, 700, 3);
    var camera: Camera = .{ .offset_x = 10000, .offset_y = 10000, .zoom_index = 3, .zoom_value = zoomAtIndex(3) };
    camera.clamp(bounds);
    const edge = camera.toWorld(bounds, 0, 700);
    try std.testing.expectApproxEqAbs(@as(f64, 1000), edge.x, 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, 1400), edge.y, 0.000001);
    const small = computeBounds(0, 0, 1000, 700, 1);
    camera.clamp(small);
    const center = camera.toWorld(small, 500, 350);
    try std.testing.expectApproxEqAbs(@as(f64, 500), center.x, 0.000001);
}

test "wheel v120 accumulation and continuous direction reversal" {
    var scroll: ZoomScroll = .{};
    try std.testing.expectEqual(@as(i32, 0), scroll.feed(60, 5, 0));
    try std.testing.expectEqual(@as(i32, 1), scroll.feed(60, 5, 0));
    try std.testing.expectEqual(@as(i32, 0), scroll.feed(0, 25, 1));
    try std.testing.expectEqual(@as(i32, -1), scroll.feed(0, -40, 1));
    _ = scroll.feed(0, 20, 1);
    _ = scroll.feed(0, 0, 1);
    try std.testing.expectEqual(@as(f64, 0), scroll.remainder);
}

test "rubber band resists past the limit and never reaches the viewport size" {
    const bounds = computeBounds(0, 0, 1000, 700, 3);
    var cam: Camera = .{};
    var raw_x: f64 = 0;
    var raw_y: f64 = 0;
    const limits = offsetLimits(bounds, cam.zoom());

    _ = applyMotionRubber(&cam, limits.hi_x + 400, 0, bounds, &raw_x, &raw_y);
    try std.testing.expect(cam.offset_x > limits.hi_x);
    try std.testing.expect(cam.offset_x < limits.hi_x + 400);
    try std.testing.expect(cam.offset_x < limits.hi_x + bounds.width);
    try std.testing.expectApproxEqAbs(rubberBand(raw_x, limits.lo_x, limits.hi_x, bounds.width), cam.offset_x, 1e-9);

    // Interior motion is still 1:1.
    cam = .{};
    raw_x = 0;
    raw_y = 0;
    const inner = applyMotionRubber(&cam, 80, -40, bounds, &raw_x, &raw_y);
    try std.testing.expectApproxEqAbs(@as(f64, 80), inner.applied_dx, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -40), inner.applied_dy, 1e-9);
}

test "placeZoom keeps the world point under the layout anchor" {
    const bounds = computeBounds(0, 0, 1920, 1080, 3);
    var cam: Camera = .{ .offset_x = 120, .offset_y = -40 };
    const anchor: Vec = .{ .x = 400, .y = 300 };
    const world = cam.toWorld(bounds, anchor.x, anchor.y);
    cam.placeZoom(bounds, 0.7, world, anchor);
    const projected = cam.toLayout(bounds, world.x, world.y);
    try std.testing.expectApproxEqAbs(anchor.x, projected.x, 1e-6);
    try std.testing.expectApproxEqAbs(anchor.y, projected.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), cam.zoom(), 1e-9);
}

test "nearestIndex picks the closest discrete zoom step" {
    try std.testing.expectEqual(@as(usize, 0), nearestIndex(1.0));
    try std.testing.expectEqual(@as(usize, 0), nearestIndex(0.96));
    try std.testing.expectEqual(@as(usize, 1), nearestIndex(0.90));
    try std.testing.expectEqual(@as(usize, 1), nearestIndex(0.85));
    try std.testing.expectEqual(@as(usize, 3), nearestIndex(0.40));
    try std.testing.expectEqual(@as(usize, 3), nearestIndex(0.0));
}

test "camera zoom caps custom steps and continuous magnification at 100 percent" {
    const previous = camera_mod.desktop_steps;
    defer camera_mod.desktop_steps = previous;
    camera_mod.desktop_steps = camera_mod.DesktopSteps.init(&.{ 150, 100, 85, 70, 55 }, 60);
    const bounds = computeBounds(0, 0, 1280, 720, 3);
    var cam: Camera = .{};
    const anchor: Vec = .{ .x = 320, .y = 240 };
    cam.setZoom(bounds, 0, anchor);
    try std.testing.expectEqual(@as(f64, 1), cam.zoom());
    try std.testing.expectEqual(@as(u8, 100), zoomPercentAtIndex(0));
    cam.placeZoom(bounds, 2, anchor, anchor);
    try std.testing.expectEqual(@as(f64, 1), cam.zoom_value);
    try std.testing.expectEqual(anchor, cam.toWorld(bounds, anchor.x, anchor.y));
    cam.setZoom(bounds, 2, anchor);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), cam.zoom(), 1e-9);
    try std.testing.expectApproxEqAbs(anchor.x, cam.toWorld(bounds, anchor.x, anchor.y).x, 1e-9);
    try std.testing.expectApproxEqAbs(anchor.y, cam.toWorld(bounds, anchor.x, anchor.y).y, 1e-9);
}

test "temporary boost compensates desktop zoom without changing the saved window scale" {
    for ([_]f64{ 1, 0.85, 0.55, 0.25 }) |desktop| {
        for ([_]f64{ 1, 0.7, 0.4 }) |window| {
            try std.testing.expectApproxEqAbs(window, boostedScale(window, desktop, 0), 1e-9);
            try std.testing.expectApproxEqAbs(@as(f64, 1), boostedScale(window, desktop, 1) * desktop, 1e-9);
            const half = boostedScale(window, desktop, 0.5) * desktop;
            try std.testing.expect(half >= window * desktop and half <= 1);
        }
    }
}

test "focus reveal ignores a visible sliver and centers the destination" {
    const bounds = computeBounds(0, 0, 1280, 720, 3);
    const cam = Camera{};
    const area = Vec{ .x = 1280, .y = 660 };
    const size = Vec{ .x = 400, .y = 300 };
    try std.testing.expectEqual(@as(?Vec, null), focusOffset(cam, bounds, .{ .x = 100, .y = 100 }, size, .{ .x = 0, .y = 0 }, area, .mostly_visible));
    const offset = focusOffset(cam, bounds, .{ .x = 1279, .y = 100 }, size, .{ .x = 0, .y = 0 }, area, .mostly_visible).?;
    try std.testing.expectEqual(@as(f64, 839), offset.x);
    try std.testing.expectEqual(@as(f64, -80), offset.y);
    const oversized = focusOffset(cam, bounds, .{ .x = -200, .y = -100 }, .{ .x = 1800, .y = 1400 }, .{ .x = 0, .y = 0 }, area, .center).?;
    try std.testing.expectEqual(@as(f64, -200), oversized.x);
    try std.testing.expectEqual(@as(f64, -100), oversized.y);
}

test "camera focus respects the same floor and ceiling as manual zoom" {
    var cam = Camera{ .focus_zoom = 4 };
    try std.testing.expectEqual(@as(u16, 100), cam.targetPercent());
    cam.focus_zoom = 0.25;
    try std.testing.expectEqual(@as(u16, 60), cam.targetPercent());
}

test "Classic floating window retains a draggable strip inside resized canvas" {
    const bounds: Bounds = .{ .origin_x = -100, .origin_y = 50, .width = 1000, .height = 600, .max_x = 500, .max_y = 300 };
    try std.testing.expectEqualDeep(camera_mod.Point{ .x = -904, .y = -250 }, camera_mod.reachablePosition(bounds, -5000, -5000, 400, 300, 1));
    try std.testing.expectEqualDeep(camera_mod.Point{ .x = 1304, .y = 854 }, camera_mod.reachablePosition(bounds, 5000, 5000, 400, 300, 1));
    try std.testing.expectEqualDeep(camera_mod.Point{ .x = 0, .y = 20 }, camera_mod.reachablePosition(bounds, 0, 20, 100, 80, 0.5));
}

test "Classic zoom stepping retains directional and epsilon precedence" {
    const saved = camera_mod.desktop_steps;
    defer camera_mod.desktop_steps = saved;
    camera_mod.desktop_steps = camera_mod.DesktopSteps.init(&.{ 85, 70, 55 }, 60);
    try std.testing.expectEqual(@as(f64, 0.85), camera_mod.stepTarget(1, 1));
    try std.testing.expectEqual(@as(f64, 0.7), camera_mod.stepTarget(1, 2));
    try std.testing.expectEqual(@as(f64, 0.6), camera_mod.stepTarget(0.9, 20));
    try std.testing.expectEqual(@as(f64, 0.85), camera_mod.stepTarget(0.71, -1));
    try std.testing.expectEqual(@as(f64, 1), camera_mod.stepTarget(0.71, -20));
}

test "Classic camera inspection samples curves without changing gesture ownership" {
    const Anim = @import("ui").anim.Anim;
    const bounds: Bounds = .{ .width = 1000, .height = 600, .max_x = 500, .max_y = 300 };
    const cam: Camera = .{ .offset_x = 12, .offset_y = 30 };
    const z: Anim = .{ .from = 1, .to = 0.7, .start_ms = 0, .settle_ms = 200, .curve = .{ .duration = .{ .ms = 200, .ease = .out_cubic } } };
    const x: Anim = .{ .from = 12, .to = 100, .start_ms = 0, .settle_ms = 200, .curve = .{ .duration = .{ .ms = 200, .ease = .out_cubic } } };
    const y: Anim = .{};
    const anchor: Vec = .{ .x = 500, .y = 300 };
    const point = cam.toWorld(bounds, anchor.x, anchor.y);
    try std.testing.expectEqualDeep(cam, camera_mod.sampledCamera(cam, bounds, true, &z, true, point, anchor, &x, &y, 100));
    const sampled = camera_mod.sampledCamera(cam, bounds, false, &z, false, point, anchor, &x, &y, 100);
    try std.testing.expectEqual(@as(f64, x.value(100)), sampled.offset_x);
    try std.testing.expectEqual(@as(f64, 30), sampled.offset_y);
    var expected = cam;
    expected.placeZoom(bounds, camera_mod.clampZoom(z.value(100)), point, anchor);
    try std.testing.expectEqualDeep(expected, camera_mod.sampledCamera(cam, bounds, false, &z, true, point, anchor, &x, &y, 100));
    var ending = x;
    ending.to = 1000;
    var dest: f64 = 0;
    try std.testing.expect(!camera_mod.tickPanAxis(&ending, &dest, 300, true, bounds, 1, true));
    try std.testing.expectEqual(@as(f64, 500), dest);
}
