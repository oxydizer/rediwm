const std = @import("std");
const model = @import("model.zig");
const max_steps = @import("history.zig").max_steps;

test "pencil interpolates both sides and eraser is one history step" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 7, 7);
    defer canvas.deinit();
    const blue: u32 = 0xff254a91;
    try canvas.beginStroke(0, 6, .pencil, blue);
    canvas.extendStroke(6, 0);
    canvas.endStroke();
    for (0..7) |x| {
        const xi: i32 = @intCast(x);
        try t.expectEqual(blue, canvas.sample(xi, 6 - xi).?);
    }
    try t.expect(canvas.sample(-1, 0) == null and canvas.sample(7, 1) == null);
    try canvas.beginStroke(3, 3, .eraser, blue);
    canvas.endStroke();
    try t.expectEqual(model.white, canvas.sample(3, 3).?);
    try t.expect(canvas.undo());
    try t.expectEqual(blue, canvas.sample(3, 3).?);
    try t.expect(canvas.undo());
    try t.expectEqual(model.white, canvas.sample(3, 3).?);
    try t.expect(canvas.redo());
    try t.expectEqual(blue, canvas.sample(3, 3).?);
    try t.expect(canvas.redo());
    try t.expectEqual(model.white, canvas.sample(3, 3).?);
}

test "overlapping dabs apply opacity once and new strokes clear redo" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 7, 7);
    defer canvas.deinit();
    canvas.brush_size = 3;
    canvas.brush_opacity = 128;
    try canvas.beginStroke(2, 3, .pencil, 0x00000000);
    canvas.extendStroke(3, 3);
    canvas.extendStroke(2, 3);
    canvas.endStroke();
    try t.expectEqual(@as(u32, 0xff7f7f7f), canvas.sample(2, 3).?);
    try t.expectEqual(@as(u32, 0xff7f7f7f), canvas.sample(4, 3).?);
    try t.expectEqual(model.white, canvas.sample(5, 3).?);
    try t.expect(canvas.undo());
    try t.expect(canvas.canRedo());
    try canvas.beginStroke(2, 3, .eraser, 0);
    canvas.endStroke();
    try t.expect(canvas.canRedo());
    try canvas.beginStroke(1, 3, .pencil, 0);
    canvas.endStroke();
    try t.expect(!canvas.canRedo());
}

test "off-canvas motion clips without smearing parallel edges" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 8, 8);
    defer canvas.deinit();
    try canvas.beginStroke(std.math.minInt(i32), 2, .pencil, 0);
    canvas.extendStroke(std.math.maxInt(i32), 2);
    canvas.endStroke();
    try canvas.beginStroke(-100, -2, .pencil, 0);
    canvas.extendStroke(100, -2);
    canvas.endStroke();
    for (0..8) |i| {
        const x: i32 = @intCast(i);
        try t.expectEqual(@as(u32, 0xff000000), canvas.sample(x, 2).?);
        try t.expectEqual(model.white, canvas.sample(x, 0).?);
    }
}

test "history retains only its bounded number of changes" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 1, 1);
    defer canvas.deinit();
    for (0..max_steps + 3) |i| {
        try canvas.beginStroke(0, 0, .pencil, @intCast(i));
        canvas.endStroke();
    }
    for (0..max_steps) |_| try t.expect(canvas.undo());
    try t.expect(!canvas.undo());
    try t.expectEqual(@as(u32, 0xff000002), canvas.pixels[0]);
    for (0..max_steps) |_| try t.expect(canvas.redo());
    try t.expect(!canvas.redo());
    try t.expectError(error.InvalidCanvasSize, model.Canvas.init(t.allocator, 0, 1));
    try t.expectError(error.InvalidCanvasSize, model.Canvas.init(t.allocator, model.max_side, model.max_side));
}

test "layer edits preserve selection, transparency, ids, and content identity" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2, 1);
    defer canvas.deinit();
    const initial_state = canvas.state_id;
    try t.expectEqual(@as(usize, 2), canvas.layers.items.len);
    try t.expect(canvas.layers.items[0].locked);
    try t.expectEqual(@as(u32, 0), canvas.activeLayer().pixels[0]);
    try t.expectEqual(@as(u32, model.white), canvas.sample(0, 0).?);
    try canvas.beginStrokeRgba(0, 0, .pencil, 0x80ff0000);
    canvas.endStroke();
    const painted_state = canvas.state_id;
    try t.expect(painted_state != initial_state);
    try t.expectEqual(@as(u32, 0x80800000), canvas.activeLayer().pixels[0]);
    try t.expectEqual(@as(u32, 0xffff7f7f), canvas.sample(0, 0).?);
    try canvas.setLayerVisible(1, false);
    try t.expectEqual(@as(u32, 0x80800000), canvas.sample(0, 0).?);
    try t.expect(canvas.undo());
    try t.expectEqual(painted_state, canvas.state_id);
    try t.expectEqual(@as(u32, 0xffff7f7f), canvas.sample(0, 0).?);
    try t.expect(canvas.undo());
    try t.expectEqual(initial_state, canvas.state_id);
    try t.expectEqual(@as(u32, model.white), canvas.sample(0, 0).?);
    try t.expect(canvas.redo());
    try t.expectEqual(painted_state, canvas.state_id);
    try t.expect(canvas.redo());
    try t.expectEqual(@as(u32, 0x80800000), canvas.sample(0, 0).?);

    const added = try canvas.addLayer("Top");
    try t.expectEqual(added, canvas.active_layer_id);
    const duplicate = try canvas.duplicateLayer(added);
    try t.expect(duplicate > added);
    try t.expectEqualStrings("Top copy", canvas.activeLayer().label());
    try canvas.setLayerName(duplicate, "Renamed");
    try t.expectEqualStrings("Renamed", canvas.activeLayer().label());
    try t.expectError(error.InvalidName, canvas.setLayerName(duplicate, "bad\x00name"));
    try canvas.moveLayer(duplicate, 0);
    try t.expectEqual(duplicate, canvas.layers.items[0].id);
    try canvas.moveLayer(duplicate, 3);
    try t.expectEqual(duplicate, canvas.layers.items[3].id);
    try canvas.deleteLayer(duplicate);
    try t.expect(canvas.layerById(duplicate) == null);
    try t.expect(canvas.undo());
    try t.expect(canvas.layerById(duplicate) != null);
    const fresh = try canvas.addLayer("Fresh");
    try t.expect(fresh > duplicate);
    try t.expect(!canvas.canRedo());
    try t.expectEqualStrings("Add layer", canvas.historyLabel(canvas.historyCount() - 1).?);
}

test "atomic external edits, cancellation, preview, and redo" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2, 1);
    defer canvas.deinit();
    const original = canvas.state_id;
    var preview = [_]u32{ 0xff0000ff, 0 };
    var surface: [2]u32 = undefined;
    try canvas.compositeWithActivePixels(&surface, &preview);
    try t.expectEqualSlices(u32, &.{ 0xff0000ff, model.white }, &surface);
    try t.expectEqual(@as(u32, model.white), canvas.pixels[0]);
    try t.expectEqual(original, canvas.state_id);
    const pixels = try canvas.beginEdit("Fill");
    try t.expectEqualSlices(u32, &.{ 0, 0 }, canvas.editOriginal().?);
    pixels[0] = 0xff0000ff;
    try t.expectError(error.EditInProgress, canvas.addLayer("No"));
    canvas.refreshEdit();
    try t.expectEqual(@as(u32, 0xff0000ff), canvas.pixels[0]);
    canvas.cancelEdit();
    try t.expectEqual(@as(u32, model.white), canvas.pixels[0]);
    try t.expectEqual(original, canvas.state_id);
    try t.expect(!canvas.canUndo());

    const edited = try canvas.beginEdit("Fill");
    edited[1] = 0xff00ff00;
    try t.expect(canvas.finishEdit());
    try t.expectEqual(@as(u32, 0xff00ff00), canvas.pixels[1]);
    try t.expect(canvas.undo());
    _ = try canvas.beginEdit("No change");
    try t.expect(!canvas.finishEdit());
    try t.expect(canvas.canRedo());
    try t.expectEqualStrings("Fill", canvas.redoLabel(0).?);
    try t.expect(canvas.redo());
    try t.expectEqual(@as(u32, 0xff00ff00), canvas.pixels[1]);
}

test "hidden and locked layers reject drawing and do not destroy history" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 3, 3);
    defer canvas.deinit();
    try canvas.selectLayer(1);
    try t.expectError(error.LayerNotEditable, canvas.beginStroke(1, 1, .eraser, 0));
    try t.expectError(error.LayerNotEditable, canvas.clearLayer(1));
    try t.expectError(error.LayerNotEditable, canvas.deleteLayer(1));
    try t.expectError(error.LayerNotEditable, canvas.beginEdit("Fill"));
    try t.expect(!canvas.canUndo());
    try canvas.selectLayer(2);
    try canvas.setLayerVisible(2, false);
    const state = canvas.state_id;
    try t.expectError(error.LayerNotEditable, canvas.beginStroke(1, 1, .pencil, 0));
    try t.expectEqual(state, canvas.state_id);
    try t.expectEqual(@as(usize, 1), canvas.historyCount());
    try t.expect(canvas.undo());
    try t.expect(canvas.activeLayer().visible);
}

test "opacity and normal blending merge down atomically" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 1, 1);
    defer canvas.deinit();
    const first = canvas.active_layer_id;
    try canvas.beginStroke(0, 0, .pencil, 0xffff0000);
    canvas.endStroke();
    const top = try canvas.addLayer("Blue");
    try canvas.beginStroke(0, 0, .pencil, 0xff0000ff);
    canvas.endStroke();
    try canvas.setLayerOpacity(top, 128);
    const composed = canvas.pixels[0];
    try t.expectEqual(@as(u32, 0xff7f0080), composed);
    try canvas.mergeDown(top);
    try t.expectEqual(first, canvas.active_layer_id);
    try t.expectEqual(composed, canvas.pixels[0]);
    try t.expect(canvas.layerById(top) == null);
    try t.expect(canvas.undo());
    try t.expectEqual(composed, canvas.pixels[0]);
    try t.expectEqual(@as(u8, 128), canvas.layerById(top).?.opacity);
    try canvas.setLayerBlendMode(top, .multiply);
    try t.expectEqual(@as(u32, 0xff7f0000), canvas.pixels[0]);
    try t.expect(canvas.redoCount() == 0);
    try canvas.mergeDown(top);
    try t.expectEqual(@as(u32, 0xff7f0000), canvas.pixels[0]);
}

test "merge cannot silently change backdrop-dependent layer blending" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2, 1);
    defer canvas.deinit();
    const top = try canvas.addLayer("Top");
    try canvas.setLayerBlendMode(top, .multiply);
    const state = canvas.state_id;
    try t.expectError(error.IncompatibleBlendModes, canvas.mergeDown(top));
    try t.expectEqual(state, canvas.state_id);
    try t.expectEqual(@as(usize, 3), canvas.layers.items.len);
}

test "project initializers retain IDs and imported premultiplied alpha" {
    const t = std.testing;
    var source = [_]u32{ 0x40200000, 0 };
    const layers = [_]model.Layer{.{ .id = 17, .name = try model.Label.init("Source"), .pixels = &source }};
    var canvas = try model.Canvas.initFromLayers(t.allocator, 2, 1, &layers, 17);
    defer canvas.deinit();
    source[0] = 0;
    try t.expectEqual(@as(u32, 0x40200000), canvas.pixels[0]);
    try t.expect(!canvas.canUndo());
    try t.expectEqual(@as(model.LayerId, 18), try canvas.addLayer("Next"));
    try t.expectError(error.InvalidLayerId, model.Canvas.initFromLayers(t.allocator, 2, 1, &layers, 1));
    try t.expectError(error.InvalidLayerId, model.Canvas.initFromLayers(t.allocator, 2, 1, &.{ layers[0], layers[0] }, 17));
    source[0] = 0x00100000;
    try t.expectError(error.InvalidPremultipliedPixel, model.Canvas.initFromLayers(t.allocator, 2, 1, &layers, 17));
    canvas.pixels[0] = 0x40200000; // Initial decoder may write directly into the composite.
    try canvas.replaceFromPixels(canvas.pixels);
    try t.expectEqual(@as(usize, 1), canvas.layers.items.len);
    try t.expectEqual(@as(u32, 0x40200000), canvas.activeLayer().pixels[0]);
    try t.expect(!canvas.canUndo());
    try t.expectError(error.LastLayer, canvas.deleteLayer(canvas.active_layer_id));
}

test "dimension changes apply to every layer and undo restores geometry" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2, 3);
    defer canvas.deinit();
    const pixels = try canvas.beginEdit("Fixture");
    pixels[0] = 0xffff0000;
    pixels[5] = 0xff0000ff;
    try t.expect(canvas.finishEdit());
    const first = canvas.state_id;
    try canvas.rotate90(true);
    try t.expectEqual(@as(u32, 3), canvas.width);
    try t.expectEqual(@as(u32, 2), canvas.height);
    try t.expectEqual(@as(u32, 0xffff0000), canvas.sample(2, 0).?);
    try t.expectEqual(@as(u32, 0xff0000ff), canvas.sample(0, 1).?);
    try canvas.rotate90(false);
    try t.expectEqual(@as(u32, 2), canvas.width);
    try t.expectEqual(@as(u32, 3), canvas.height);
    try t.expectEqual(@as(u32, 0xffff0000), canvas.sample(0, 0).?);
    try t.expect(canvas.undo());
    try t.expect(canvas.undo());
    try t.expectEqual(first, canvas.state_id);
    try t.expectEqual(@as(u32, 0xff0000ff), canvas.sample(1, 2).?);
    try t.expect(canvas.redo());
    try canvas.flipHorizontal();
    try t.expectEqual(@as(u32, 0xffff0000), canvas.sample(0, 0).?);
    try canvas.flipVertical();
    try t.expectEqual(@as(u32, 0xffff0000), canvas.sample(0, 1).?);
    try canvas.crop(0, 1, 1, 1);
    try t.expectEqual(@as(u32, 0xffff0000), canvas.sample(0, 0).?);
    try t.expectEqual(@as(usize, 1), canvas.layers.items[0].pixels.len);
    try canvas.resize(2, 2);
    try t.expectEqual(@as(u32, 0), canvas.sample(1, 1).?);
    try canvas.resizeScaled(4, 4);
    try t.expectEqual(@as(u32, 0xffff0000), canvas.sample(1, 1).?);
    try t.expectEqual(@as(u32, 0), canvas.sample(3, 3).?);
    try t.expectError(error.InvalidCrop, canvas.crop(-1, 0, 1, 1));
    try t.expect(canvas.undo());
    try t.expectEqual(@as(u32, 2), canvas.width);
    try t.expect(canvas.undo());
    try t.expectEqual(@as(u32, 1), canvas.width);
    try t.expect(canvas.redo());
    try t.expectEqual(@as(u32, 2), canvas.width);
}

test "history and layer limits bound owned raster memory" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 1, 1);
    defer canvas.deinit();
    for (2..model.max_layers) |_| _ = try canvas.addLayer("Layer");
    const state = canvas.state_id;
    try t.expectError(error.LayerLimit, canvas.addLayer("Too many layers"));
    try t.expectEqual(state, canvas.state_id);
    try t.expect(canvas.historyCount() <= max_steps);
    while (canvas.undo()) {
        try t.expect(canvas.undo_stack.bytes + canvas.redo_stack.bytes <= model.max_document_bytes);
    }
    while (canvas.redo()) {
        try t.expect(canvas.undo_stack.bytes + canvas.redo_stack.bytes <= model.max_document_bytes);
    }
}

test "import layer is one undo step and preview may not alias live pixels" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 2, 1);
    defer canvas.deinit();
    const source = [_]u32{ 0x80000080, 0 };
    const imported = try canvas.importLayer("Image", &source);
    try t.expectEqualSlices(u32, &source, canvas.activeLayer().pixels);
    try t.expectEqual(@as(usize, 1), canvas.historyCount());
    try t.expectError(error.AliasedPreview, canvas.compositeWithActivePixels(canvas.pixels, &source));
    try t.expectError(error.InvalidPremultipliedPixel, canvas.importLayer("Invalid", &.{ 1, 0 }));
    try t.expect(canvas.undo());
    try t.expect(canvas.layerById(imported) == null);
    try t.expect(canvas.redo());
    try t.expectEqual(imported, canvas.active_layer_id);
}

test "no-op document transforms preserve redo" {
    const t = std.testing;
    var canvas = try model.Canvas.init(t.allocator, 1, 1);
    defer canvas.deinit();
    try canvas.beginStroke(0, 0, .pencil, 0xff0000ff);
    canvas.endStroke();
    try t.expect(canvas.undo());
    const state = canvas.state_id;
    try canvas.flipHorizontal();
    try canvas.flipVertical();
    try canvas.rotate90(true);
    try canvas.crop(0, 0, 1, 1);
    try t.expectEqual(state, canvas.state_id);
    try t.expect(canvas.canRedo());
}

test "model owns every allocation across partial initialization and edits" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    var canvas = try model.Canvas.init(allocator, 4, 3);
    defer canvas.deinit();
    const layer_id = try canvas.addLayer("Added");
    const duplicate = try canvas.duplicateLayer(layer_id);
    try canvas.deleteLayer(duplicate);
    try canvas.beginStroke(1, 1, .pencil, 0xff336699);
    canvas.endStroke();
    try canvas.resize(3, 2);
    try canvas.rotate90(true);
    try canvas.setLayerOpacity(layer_id, 100);
    try canvas.setLayerName(layer_id, "Renamed");
    _ = try canvas.importLayer("Imported", canvas.pixels);
}
