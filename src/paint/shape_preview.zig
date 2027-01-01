//! Incremental shape preview, isolated from the document and edit history.
const model = @import("model.zig");
const raster = @import("raster_tools.zig");

/// Both pixel buffers start as copies of the document and active layer.
/// Restore only the previous shape's damage, draw the next shape once, then
/// recompose only the newly changed spans. Pixels outside them remain exact.
pub fn update(canvas: *const model.Canvas, active: raster.Raster, composite: []u32, rows: []raster.RowSpan, shape: raster.Shape, start: raster.Point, end: raster.Point, options: raster.ShapeOptions) !void {
    const original = canvas.activeLayer().pixels;
    for (rows, 0..) |*span, y| {
        const offset = y * active.width;
        const left = offset + span.left;
        const right = offset + span.right;
        @memcpy(active.pixels[left..right], original[left..right]);
        @memcpy(composite[left..right], canvas.pixels[left..right]);
        span.* = .{};
    }
    _ = raster.drawShapeWithDamage(active, shape, start, end, options, rows);
    try canvas.compositeWithActiveDamage(composite, active.pixels, rows);
}

test "incremental previews match full recomposition including shrinking and offscreen drags" {
    const std = @import("std");
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 64, 48);
    defer canvas.deinit();
    const active_id = canvas.active_layer_id;
    const layer_pixels = try canvas.beginEdit("background");
    @memset(layer_pixels, 0x80402010);
    _ = canvas.finishEdit();
    const top = try canvas.addLayer("Above");
    const top_pixels = try canvas.beginEdit("overlay");
    for (top_pixels, 0..) |*pixel, i| pixel.* = if (i % 5 == 0) 0x60003060 else 0;
    _ = canvas.finishEdit();
    try canvas.setLayerOpacity(top, 170);
    try canvas.setLayerBlendMode(top, .multiply);
    try canvas.selectLayer(active_id);
    try canvas.setLayerOpacity(active_id, 190);
    const state = canvas.state_id;
    const history = canvas.historyCount();

    const active = try t.allocator.dupe(u32, canvas.activeLayer().pixels);
    defer t.allocator.free(active);
    const composite = try t.allocator.dupe(u32, canvas.pixels);
    defer t.allocator.free(composite);
    const original = try t.allocator.dupe(u32, canvas.pixels);
    defer t.allocator.free(original);
    const expected_active = try t.allocator.alloc(u32, active.len);
    defer t.allocator.free(expected_active);
    const expected = try t.allocator.alloc(u32, active.len);
    defer t.allocator.free(expected);
    var rows: [48]raster.RowSpan = @splat(.{});
    const start: raster.Point = .{ .x = 19, .y = 18 };
    const points = [_]raster.Point{
        .{ .x = 60, .y = 44 }, .{ .x = 25, .y = 21 }, .{ .x = -30, .y = 60 },
        .{ .x = 19, .y = 18 }, .{ .x = 25, .y = 3 },  .{ .x = 400, .y = -300 },
    };
    for (std.meta.tags(raster.Shape)) |shape| {
        for (points, 0..) |end, index| {
            const options: raster.ShapeOptions = .{
                .stroke_color = 0x80008000,
                .fill_color = 0x80800000,
                .opacity = 128,
                .stroke_width = 3,
                .mode = if (index % 2 == 0) .both else .stroke,
                .lock_aspect = index % 2 == 1,
                .dashed = index % 3 == 0,
                .star = true,
            };
            try update(&canvas, .{ .width = 64, .height = 48, .pixels = active }, composite, &rows, shape, start, end, options);
            @memcpy(expected_active, canvas.activeLayer().pixels);
            _ = raster.drawShape(.{ .width = 64, .height = 48, .pixels = expected_active }, shape, start, end, options);
            try canvas.compositeWithActivePixels(expected, expected_active);
            try t.expectEqualSlices(u32, expected_active, active);
            try t.expectEqualSlices(u32, expected, composite);
            try t.expectEqualSlices(u32, original, canvas.pixels);
            try t.expectEqual(state, canvas.state_id);
            try t.expectEqual(history, canvas.historyCount());
        }
    }
}

test "long thin diagonal shape damage scales with stroke rather than canvas area" {
    const std = @import("std");
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2048, 2048);
    defer canvas.deinit();
    const active = try t.allocator.dupe(u32, canvas.activeLayer().pixels);
    defer t.allocator.free(active);
    const composite = try t.allocator.dupe(u32, canvas.pixels);
    defer t.allocator.free(composite);
    const rows = try t.allocator.alloc(raster.RowSpan, canvas.height);
    defer t.allocator.free(rows);
    @memset(rows, .{});
    const start: raster.Point = .{ .x = 12, .y = 12 };
    const end: raster.Point = .{ .x = 2000, .y = 2000 };
    try update(&canvas, .{ .width = canvas.width, .height = canvas.height, .pixels = active }, composite, rows, .arrow, start, end, .{ .stroke_color = 0xff1080ff, .fill_color = 0, .stroke_width = 3 });
    var damaged: usize = 0;
    for (rows) |span| damaged += span.right - span.left;
    try t.expect(damaged > 1000 and damaged < 20000);
    try t.expectEqual(@as(u32, 0xff1080ff), composite[1000 * canvas.width + 1000]);
    try t.expectEqual(model.white, canvas.pixels[1000 * canvas.width + 1000]);
}
