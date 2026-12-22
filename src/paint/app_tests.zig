//! Real app input, modal routing and model integration without a Wayland
//! server. The semantic compositor tests exercise the same actions on a host.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const App = @import("app.zig").App;
const view = @import("view.zig");
const model = @import("model.zig");
const docs = @import("documents.zig");

fn create() !App {
    var canvas = try model.Canvas.init(std.testing.allocator, 64, 48);
    canvas.brush_size = 6;
    return .{
        .canvas = canvas,
        .documents = docs.Manager.init("Fixture"),
        .io = std.testing.io,
        .session_bus = "",
        .w = 1000,
        .h = 680,
        .focused = true,
        .native_tabs = true,
        .titlebar_menu = true,
    };
}

fn click(app: *App, box: view.Rect) void {
    app.handleMotion(box.x + box.w / 2, box.y + box.h / 2);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
}

fn button(app: *App, which: view.Button) void {
    click(app, app.geometry().button(which));
}

fn point(app: *App, x: u32, y: u32) void {
    const box = app.geometry().canvas;
    app.handleMotion(box.x + (@as(f64, @floatFromInt(x)) + 0.5) * box.w / @as(f64, @floatFromInt(app.canvas.width)), box.y + (@as(f64, @floatFromInt(y)) + 0.5) * box.h / @as(f64, @floatFromInt(app.canvas.height)));
}

fn stroke(app: *App, x: u32, y: u32, ex: u32, ey: u32) void {
    point(app, x, y);
    app.handleButton(0x110, true);
    point(app, ex, ey);
    app.handleButton(0x110, false);
}

test "app actions paint, add and hide layers, and keep undo identities" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xffb42337);
    button(&app, .brush);
    stroke(&app, 10, 20, 50, 20);
    try std.testing.expectEqual(@as(?u32, 0xffb42337), app.canvas.sample(30, 20));
    try std.testing.expect(app.documents.activeDocument().dirty);
    button(&app, .layers_tab);
    button(&app, .add_layer);
    try std.testing.expectEqual(@as(usize, 3), app.canvas.layers.items.len);
    app.setColor(0xff2244aa);
    button(&app, .fill);
    stroke(&app, 30, 20, 30, 20);
    try std.testing.expectEqual(@as(?u32, 0xff2244aa), app.canvas.sample(30, 20));
    button(&app, .layer_visible);
    try std.testing.expectEqual(@as(?u32, 0xffb42337), app.canvas.sample(30, 20));
    button(&app, .undo);
    try std.testing.expectEqual(@as(?u32, 0xff2244aa), app.canvas.sample(30, 20));
    button(&app, .redo);
    try std.testing.expectEqual(@as(?u32, 0xffb42337), app.canvas.sample(30, 20));
}

test "shape preview is isolated until release and undo restores content" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xff112233);
    app.background_color = 0xff307844;
    button(&app, .rect);
    button(&app, .shape_mode); // fill
    point(&app, 6, 6);
    app.handleButton(0x110, true);
    point(&app, 40, 40);
    try std.testing.expectEqual(@as(u32, 0xff307844), app.preview_pixels.?[35 * 64 + 35]);
    point(&app, 24, 24);
    try std.testing.expectEqual(@as(u32, model.white), app.preview_pixels.?[35 * 64 + 35]);
    const expected = try std.testing.allocator.dupe(u32, app.preview_pixels.?);
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqual(@as(usize, 0), app.canvas.historyCount());
    try std.testing.expectEqual(@as(?u32, model.white), app.canvas.sample(12, 12));
    try std.testing.expect(app.preview_pixels != null);
    app.handleButton(0x110, false);
    try std.testing.expectEqual(@as(usize, 1), app.canvas.historyCount());
    try std.testing.expectEqual(@as(?u32, 0xff307844), app.canvas.sample(12, 12));
    try std.testing.expect(app.preview_pixels == null and app.preview_damage == null);
    try std.testing.expectEqualSlices(u32, expected, app.canvas.pixels);
    button(&app, .undo);
    try std.testing.expectEqual(@as(?u32, model.white), app.canvas.sample(12, 12));
}

test "dirty tabs are isolated and discard requires explicit confirmation" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xff0000ff);
    stroke(&app, 20, 20, 20, 20);
    app.newDocument();
    try std.testing.expectEqual(@as(usize, 2), app.documents.len);
    try std.testing.expectEqual(@as(?u32, model.white), app.canvas.sample(20, 20));
    app.switchDocument(1);
    try std.testing.expectEqual(@as(?u32, 0xff0000ff), app.canvas.sample(20, 20));
    app.closeDocument(1, false);
    try std.testing.expectEqual(@as(?u32, 1), app.close_confirmation);
    button(&app, .cancel_close);
    try std.testing.expectEqual(@as(usize, 2), app.documents.len);
    app.closeDocument(1, false);
    button(&app, .confirm_close);
    try std.testing.expectEqual(@as(usize, 1), app.documents.len);
    try std.testing.expectEqual(@as(?u32, model.white), app.canvas.sample(20, 20));
}

test "resize history clips selection before cut and command palette opens resize" {
    var app = try create();
    defer app.deinit();
    app.openPalette();
    app.palette.insert("resize canvas");
    app.paletteKey(c.XKB_KEY_Return, "");
    try std.testing.expect(app.resize_state != null);
    app.resizeAction(.{ .apply = .{ .width = 96, .height = 72, .mode = .canvas } });
    try std.testing.expectEqual(@as(u32, 96), app.canvas.width);
    app.selectAll();
    button(&app, .undo);
    try std.testing.expectEqual(@as(u32, 64), app.canvas.width);
    try std.testing.expectEqual(@as(u32, 48), app.canvas.height);
    try std.testing.expect(app.selection == null or app.selection.?.w <= 64);
    app.copySelection(true); // must not index using old dimensions
    app.openPalette();
    app.palette.insert("toggle grid");
    app.paletteKey(c.XKB_KEY_Return, "");
    try std.testing.expect(app.show_grid);
}

test "native paint render handles inspectors and modal geometry without a display" {
    var app = try create();
    defer app.deinit();
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1000, 680) orelse return error.CairoSurface;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.CairoContext;
    defer c.cairo_destroy(cr);
    for ([_]view.Inspector{ .color, .layers, .history }) |tab| {
        app.inspector = tab;
        app.render(cr);
        try std.testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    }
    app.openPalette();
    app.render(cr);
    try std.testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    app.palette.close();
    app.openResize();
    app.render(cr);
    try std.testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    app.resizeAction(.cancel);
    app.openRename(.layer);
    app.render(cr);
    try std.testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    app.renameAction(.cancel);
    app.openExport();
    app.render(cr);
    try std.testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    app.exportAction(.cancel);
    app.native_tabs = false;
    app.show_grid = true;
    app.show_rulers = true;
    app.w = 640;
    app.h = 430;
    app.render(cr);
    try std.testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
}

test "layer opacity previews without changing history or exported composite" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xff0000ff);
    button(&app, .fill);
    stroke(&app, 20, 20, 20, 20);
    const history = app.canvas.historyCount();
    button(&app, .layers_tab);
    const slider = app.geometry().layerOpacity();
    app.handleMotion(slider.x + slider.w / 2, slider.y + slider.h / 2);
    app.handleButton(0x110, true);
    try std.testing.expect(app.preview_pixels != null);
    try std.testing.expectEqual(history, app.canvas.historyCount());
    try std.testing.expectEqual(@as(?u32, 0xff0000ff), app.canvas.sample(20, 20));
    app.handleButton(0x110, false);
    try std.testing.expectEqual(history + 1, app.canvas.historyCount());
    try std.testing.expect(app.preview_pixels == null);
    try std.testing.expectEqual(@as(u8, 128), app.canvas.activeLayer().opacity);
    try std.testing.expectEqual(@as(?u32, 0xff7f7fff), app.canvas.sample(20, 20));
}

test "moving a selection previews a cut, preserves original, and commits one undo" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xffff0000);
    button(&app, .brush);
    stroke(&app, 10, 12, 10, 12);
    try std.testing.expectEqual(@as(?u32, 0xffff0000), app.canvas.sample(10, 12));
    button(&app, .select);
    stroke(&app, 5, 5, 16, 19);
    const history = app.canvas.historyCount();
    point(&app, 10, 12);
    app.handleButton(0x110, true);
    point(&app, 35, 12);
    try std.testing.expect(app.preview_pixels != null);
    try std.testing.expectEqual(@as(?u32, 0xffff0000), app.canvas.sample(10, 12));
    try std.testing.expectEqual(history, app.canvas.historyCount());
    app.handleButton(0x110, false);
    try std.testing.expectEqual(history + 1, app.canvas.historyCount());
    try std.testing.expectEqual(@as(?u32, model.white), app.canvas.sample(10, 12));
    try std.testing.expectEqual(@as(?u32, 0xffff0000), app.canvas.sample(35, 12));
    button(&app, .undo);
    try std.testing.expectEqual(@as(?u32, 0xffff0000), app.canvas.sample(10, 12));
}

test "text styles, rename and export route through native modal state" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xff222222);
    button(&app, .text);
    button(&app, .text_bold);
    try std.testing.expect(app.text_bold);
    point(&app, 5, 5);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    app.handleKey(c.XKB_KEY_H, "H");
    app.handleKey(c.XKB_KEY_i, "i");
    try std.testing.expectEqual(@as(usize, 0), app.canvas.historyCount());
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(@as(usize, 1), app.canvas.historyCount());
    try std.testing.expect(for (app.canvas.pixels) |pixel| {
        if (pixel != model.white) break true;
    } else false);
    app.openRename(.layer);
    try std.testing.expect(app.rename_state != null);
    app.pasteText("Ink");
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqualStrings("Ink", app.canvas.activeLayer().label());
    app.openRename(.document);
    app.pasteText("Sketch");
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqualStrings("Sketch", app.documents.activeDocumentConst().title());

    app.openExport();
    try std.testing.expect(app.export_state != null);
    try std.testing.expect(!app.export_state.?.enabled(.quality));
    app.exportAction(.{ .apply = .{ .format = .jpeg, .quality = 71 } });
    try std.testing.expect(app.export_state == null);
    try std.testing.expectEqual(@as(u8, 71), app.export_quality);
    try std.testing.expect(app.documents.activeDocumentConst().dirty);
}

test "secondary button paints the background color without changing the foreground" {
    var app = try create();
    defer app.deinit();
    app.setColor(0xffff0000);
    app.background_color = 0xff00ff00;
    point(&app, 10, 10);
    app.handleButton(0x111, true);
    point(&app, 20, 10);
    app.handleButton(0x111, false);
    try std.testing.expectEqual(@as(?u32, 0xff00ff00), app.canvas.sample(15, 10));
    try std.testing.expectEqual(@as(u32, 0xffff0000), app.color);
    try std.testing.expect(!app.secondary_stroke);
}

test "Paint advertises and serializes client inspection" {
    try std.testing.expect(kit.window.Host(App).has_inspection);
    var app = try create();
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]view.Inspector{ .color, .layers, .history }, [_][]const u8{ "swatch_4", "add_layer", "history_0" }) |inspector, expected| {
        app.inspector = inspector;
        const snapshot = try app.inspectionSnapshot(a, 24, 0, 0);
        try std.testing.expectEqual(app.w, snapshot.width);
        try std.testing.expectEqual(app.h + 24, snapshot.height);
        var found = false;
        for (snapshot.toolbar) |control| {
            if (std.mem.eql(u8, control.id, expected)) found = true;
        }
        try std.testing.expect(found);
        var buf: []u8 = undefined;
        const wire = try kit.ui.client_inspection.serialize(a, &snapshot, &buf);
        const parsed = try kit.ui.client_inspection.parse(a, wire);
        try std.testing.expectEqual(snapshot.toolbar.len, parsed.toolbar.len);
    }
}
