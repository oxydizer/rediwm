//! Native Paint UI built from shared RediKit painters. The view does not
//! mutate document state (only fallback tab geometry's retained scroll).
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const ui = kit.ui;
const Color = [4]f32;
const geometry = @import("view_layout.zig");
const icons = @import("view_icons.zig");
const picker_widget = ui.widgets.color_picker;

pub const Tool = geometry.Tool;
pub const Button = geometry.Button;
pub const Inspector = geometry.Inspector;
pub const ColorSlot = geometry.ColorSlot;
pub const Picker = geometry.Picker;
pub const Layout = geometry.Layout;
pub const Rect = geometry.Rect;
pub const buttons = geometry.buttons;
pub const file_items = geometry.file_items;
pub const tool_buttons = geometry.tool_buttons;
pub const inspector_tabs = geometry.inspector_tabs;
pub const layer_buttons = geometry.layer_buttons;
pub const menu_width = geometry.menu_width;
pub const toolOf = geometry.toolOf;
pub const toolLabel = geometry.toolLabel;

// Document colors, not interface colors. The interface follows the theme.
pub const swatches = [_]u32{
    0xff22272e, 0xff475266, 0xffaab6c0, 0xffffffff,
    0xffb42337, 0xffee604e, 0xfffa9454, 0xffedc455,
    0xff2e7356, 0xff5cbf69, 0xff38a9b2, 0xff4c6fe0,
    0xff6f54bc, 0xffb861bd, 0xffe689a7, 0xff80533e,
};
pub const suggestions = [_]Color{
    toColor(swatches[0]),  toColor(swatches[3]),  toColor(swatches[4]),
    toColor(swatches[7]),  toColor(swatches[8]),  toColor(swatches[11]),
    toColor(swatches[12]), toColor(swatches[15]),
};

/// Convert straight ARGB (document tool color) to the shared picker/paint format.
pub fn toColor(pixel: u32) Color {
    return .{
        @as(f32, @floatFromInt((pixel >> 16) & 255)) / 255,
        @as(f32, @floatFromInt((pixel >> 8) & 255)) / 255,
        @as(f32, @floatFromInt(pixel & 255)) / 255,
        @as(f32, @floatFromInt(pixel >> 24)) / 255,
    };
}

pub fn fromColor(rgba: Color) u32 {
    var channels: [4]u32 = undefined;
    for (rgba, 0..) |channel, i| channels[i] = @intFromFloat(@round(std.math.clamp(channel, 0, 1) * 255));
    return channels[3] << 24 | channels[0] << 16 | channels[1] << 8 | channels[2];
}

fn fill(cr: *c.cairo_t, r: Rect, color: Color, radius: f64) void {
    ui.cairo.setSource(cr, color);
    ui.cairo.roundedPath(cr, r.x, r.y, r.w, r.h, radius);
    c.cairo_fill(cr);
}

fn outline(cr: *c.cairo_t, r: Rect, color: Color, radius: f64) void {
    ui.cairo.setSource(cr, color);
    c.cairo_set_line_width(cr, 1);
    ui.cairo.roundedPath(cr, r.x, r.y, r.w, r.h, radius);
    c.cairo_stroke(cr);
}

fn label(cr: *c.cairo_t, text: []const u8, x: f64, y: f64, size: f64, fg: Color, bold: bool) void {
    ui.cairo.setSource(cr, fg);
    ui.cairo.drawText(cr, text, x, y, size, bold);
}

fn noopSlider(_: ?*anyopaque, _: usize, _: f32) void {}

fn sliderWidget(rect: Rect, value: f32, min: f32, max: f32) ui.layout.Widget {
    return .{
        .computed_x = @floatCast(rect.x),
        .computed_y = @floatCast(rect.y),
        .computed_width = @floatCast(rect.w),
        .computed_height = @floatCast(rect.h),
        .kind = .{ .slider = .{ .value = value, .min = min, .max = max, .step = 1, .on_change = noopSlider } },
    };
}

pub fn sliderValue(rect: Rect, x: f64, min: f32, max: f32) u8 {
    var widget = sliderWidget(rect, min, min, max);
    ui.widgets.slider.setFromPointer(&widget, @floatCast(x));
    return @intFromFloat(widget.kind.slider.value);
}

fn slider(cr: *c.cairo_t, rect: Rect, value: f32, min: f32, max: f32) void {
    if (rect.w <= 0 or rect.h <= 0) return;
    var layer = ui.cairo.Layer.begin(cr, .{
        .x = @floatCast(rect.x),
        .y = @floatCast(rect.y),
        .w = @floatCast(rect.w),
        .h = @floatCast(rect.h),
    }) orelse return;
    defer layer.finish();
    layer.renderer.palette = ui.theme.shellPalette();
    const widget = sliderWidget(.{ .x = 0, .y = 0, .w = rect.w, .h = rect.h }, value, min, max);
    ui.widgets.slider.paintShaded(&widget, widget.kind.slider, &layer.renderer);
}

fn sharedButton(cr: *c.cairo_t, rect: Rect, opts: ui.widgets.button.Options, state: ui.widgets.button.State, fg: Color) void {
    if (rect.w <= 0 or rect.h <= 0) return;
    var layer = ui.cairo.Layer.begin(cr, .{
        .x = @floatCast(rect.x),
        .y = @floatCast(rect.y),
        .w = @floatCast(rect.w),
        .h = @floatCast(rect.h),
    }) orelse return;
    defer layer.finish();
    var palette = ui.theme.shellPalette();
    palette.fg = fg;
    layer.renderer.palette = palette;
    ui.widgets.button.paint(&layer.renderer, layer.local(), opts, state);
}

fn noopSwatch(_: ?*anyopaque, _: usize, _: [4]f32) void {}

fn swatch(cr: *c.cairo_t, rect: Rect, color: Color, selected: bool) void {
    var layer = ui.cairo.Layer.begin(cr, .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) }) orelse return;
    defer layer.finish();
    layer.renderer.palette = ui.theme.shellPalette();
    const widget: ui.layout.Widget = .{
        .computed_width = @floatCast(rect.w),
        .computed_height = @floatCast(rect.h),
        .kind = .{ .swatch = .{ .color = color, .selected = selected, .on_select = noopSwatch } },
    };
    ui.paint.paintSwatch(&widget, widget.kind.swatch, &layer.renderer);
}

fn inspectorStrip(cr: *c.cairo_t, l: Layout) void {
    const rect = l.inspectorStrip();
    var layer = ui.cairo.Layer.begin(cr, .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) }) orelse return;
    defer layer.finish();
    layer.renderer.palette = ui.theme.shellPalette();
    const widget: ui.layout.Widget = .{
        .computed_width = @floatCast(rect.w),
        .computed_height = @floatCast(rect.h),
        .kind = .{ .segmented = .{ .labels = &geometry.inspector_labels, .selected = @backingInt(l.inspector), .on_change = geometry.noopSegment } },
    };
    ui.paint.paintSegmented(&widget, widget.kind.segmented, &layer.renderer);
}

/// Checkerboard is document artwork, not chrome, and is clipped to the
/// displayed raster. Use subdued document-neutral contrast in both themes.
fn checker(cr: *c.cairo_t, rect: Rect, cell: f64) void {
    if (rect.w <= 0 or rect.h <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    c.cairo_clip(cr);
    c.cairo_set_source_rgb(cr, 0.78, 0.78, 0.78);
    c.cairo_paint(cr);
    c.cairo_set_source_rgb(cr, 0.92, 0.92, 0.92);
    const cols: usize = @intFromFloat(@ceil(rect.w / cell));
    const rows: usize = @intFromFloat(@ceil(rect.h / cell));
    for (0..rows) |row| {
        for (0..cols) |col| {
            if ((row + col) % 2 != 0) continue;
            c.cairo_rectangle(cr, rect.x + @as(f64, @floatFromInt(col)) * cell, rect.y + @as(f64, @floatFromInt(row)) * cell, cell, cell);
        }
    }
    c.cairo_fill(cr);
}

fn colorWell(cr: *c.cairo_t, rect: Rect, color: u32, selected: bool) void {
    checker(cr, rect, 5);
    swatch(cr, rect, toColor(color), selected);
}

fn selectedFor(app: anytype, which: Button) bool {
    if (toolOf(which)) |tool| return app.tool == tool;
    return switch (which) {
        .file_menu => app.file_menu != null,
        .foreground => app.color_slot == .foreground,
        .background => app.color_slot == .background,
        .layer_visible => app.canvas.activeLayer().visible,
        .layer_locked => app.canvas.activeLayer().locked,
        .shape_dashed => app.shape_dashed,
        .star_mode => app.star_mode,
        .fill_contiguous => app.fill_contiguous,
        .sample_all_layers => app.sample_all_layers,
        .text_bold => app.text_bold,
        .brush_smooth => app.smooth_brush,
        .text_italic => app.text_italic,
        else => false,
    };
}

/// Used by inspection and painting to describe the same action availability.
pub fn buttonEnabled(app: anytype, which: Button) bool {
    const current = app.canvas.activeLayer();
    const index = for (app.canvas.layers.items, 0..) |item, i| {
        if (item.id == current.id) break i;
    } else 0;
    return switch (which) {
        .undo => app.canvas.canUndo(),
        .redo => app.canvas.canRedo(),
        .file_menu => app.chooser == null,
        .new_document, .open => app.documents.len < @import("documents.zig").max_documents,
        .add_layer, .duplicate_layer => app.canvas.layers.items.len < @import("model.zig").max_layers and
            @import("history.zig").rasterBytes(app.canvas.width, app.canvas.height, app.canvas.layers.items.len + 1) <= @import("model.zig").max_document_bytes,
        .delete_layer => app.canvas.layers.items.len > 1 and !current.locked,
        .move_layer_up => index + 1 < app.canvas.layers.items.len,
        .move_layer_down => index > 0,
        .merge_layer_down => index > 0 and current.editable() and app.canvas.layers.items[index - 1].editable(),
        .clear_layer => current.editable(),
        else => true,
    };
}

fn blendName(mode: anytype) []const u8 {
    return switch (mode) {
        .normal => "Normal",
        .multiply => "Multiply",
        .screen => "Screen",
        .overlay => "Overlay",
        .darken => "Darken",
        .lighten => "Lighten",
    };
}

fn regularButton(app: anytype, cr: *c.cairo_t, l: Layout, which: Button, fg: Color) void {
    const rect = l.button(which);
    const selected = selectedFor(app, which);
    const enabled = buttonEnabled(app, which);
    const hovered = enabled and app.close_confirmation == null and app.file_menu == null and rect.contains(app.x, app.y);
    const pointer: ui.layout.ButtonState = if (!enabled) .disabled else if (hovered and app.pressed == which) .press else if (hovered) .hover else .idle;
    if (which == .foreground or which == .background) {
        colorWell(cr, rect, if (which == .foreground) app.color else app.background_color, selected);
        return;
    }
    var value: [40]u8 = undefined;
    const caption: []const u8 = switch (which) {
        .layer_blend => blendName(app.canvas.activeLayer().blend_mode),
        .shape_mode => switch (app.shape_mode) {
            .stroke => "Stroke",
            .fill => "Fill",
            .both => "Both",
        },
        .shape_dashed => if (app.shape_dashed) "Dashed" else "Solid",
        .shape_detail => if (app.tool == .polygon)
            std.fmt.bufPrint(&value, "{d} sides", .{app.polygon_sides}) catch "Sides"
        else
            std.fmt.bufPrint(&value, "Radius {d}", .{@as(u32, @intFromFloat(app.corner_radius))}) catch "Radius",
        .star_mode => if (app.star_mode) "Star" else "Polygon",
        .fill_tolerance => std.fmt.bufPrint(&value, "Tolerance: {d}%", .{app.fill_tolerance}) catch "Tolerance",
        .fill_contiguous => if (app.fill_contiguous) "Adjacent" else "All matches",
        .sample_all_layers => if (app.sample_all_layers) "All layers" else "Layer only",
        .brush_angle => std.fmt.bufPrint(&value, "Angle: {d}°", .{@as(u32, @intFromFloat(app.brush_angle))}) catch "Angle",
        .brush_smooth => if (app.smooth_brush) "Smooth" else "Raw stroke",
        .airbrush_density => std.fmt.bufPrint(&value, "Density: {d}%", .{app.airbrush_density}) catch "Density",
        .text_font => if (app.text_mono) "Mono" else "Manrope",
        .text_bold => "Bold",
        .text_italic => "Italic",
        else => "",
    };
    if (caption.len != 0) {
        sharedButton(cr, rect, .{ .size = .sm, .label = caption, .font_size = 11, .horizontal_padding = 3 }, .{ .selected = selected, .pointer = pointer }, fg);
        return;
    }
    sharedButton(cr, rect, .{ .size = .sm }, .{ .selected = selected, .pointer = pointer }, fg);
    var ink = if (selected) ui.theme.global.accent else fg;
    if (!enabled) ink[3] *= 0.35;
    icons.paint(cr, rect, which, ink);
}

pub fn textFont(app: anytype) ui.text.Font {
    if (app.text_mono) return if (app.text_bold) .mono_bold else .mono;
    return if (app.text_bold) .manrope_bold else .manrope;
}

fn drawHex(app: anytype, cr: *c.cairo_t, l: Layout, fg: Color) void {
    const t = ui.theme.global;
    const hex = l.hexField();
    const field_focused = app.focused and app.hex_edit != null;
    if (ui.cairo.Layer.begin(cr, .{ .x = @floatCast(hex.x), .y = @floatCast(hex.y), .w = @floatCast(hex.w), .h = @floatCast(hex.h) })) |layer_value| {
        var layer = layer_value;
        layer.renderer.palette = ui.theme.shellPalette();
        _ = ui.widgets.field.paintFrame(&layer.renderer, layer.local(), .{}, .{
            .focused = field_focused,
            .invalid = if (app.hex_edit) |edit| edit.invalid else false,
        });
        layer.finish();
    }
    const hex_size: f64 = 13;
    const hex_x = hex.x + 10;
    const hex_y = hex.y + 20;
    var b: [9]u8 = undefined;
    const text = if (app.hex_edit) |*edit| edit.text() else picker_widget.formatHex(app.color_picker.color(), &b);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, hex.x + 3, hex.y + 2, hex.w - 6, hex.h - 4);
    c.cairo_clip(cr);
    if (field_focused) if (app.hex_edit) |edit| {
        if (edit.select_all and text.len != 0) {
            fill(cr, .{ .x = hex_x - 2, .y = hex.y + 5, .w = ui.cairo.measureText(cr, text, hex_size, false) + 4, .h = 20 }, t.surface_hover, 3);
        } else {
            const caret_x = hex_x + ui.cairo.measureText(cr, text[0..edit.cursor], hex_size, false);
            fill(cr, .{ .x = caret_x, .y = hex.y + 6, .w = 1, .h = 18 }, t.accent, 0);
        }
    };
    label(cr, text, hex_x, hex_y, hex_size, fg, false);
}

fn paintColor(app: anytype, cr: *c.cairo_t, l: Layout, fg: Color) void {
    const current = if (app.color_slot == .foreground) app.color else app.background_color;
    const picker_focused = app.focused and app.hex_edit == null and app.picker_focused;
    picker_widget.paint(cr, l.pickerLayout(), app.color_picker, &app.recent_colors, ui.theme.global, picker_focused);
    drawHex(app, cr, l, fg);
    for (swatches, 0..) |color, i| swatch(cr, l.swatch(i), toColor(color), current == color);
}

pub fn surface(canvas: anytype) ?*c.cairo_surface_t {
    const w: c_int = @intCast(canvas.width);
    const h: c_int = @intCast(canvas.height);
    return c.cairo_image_surface_create_for_data(@ptrCast(canvas.pixels.ptr), c.CAIRO_FORMAT_ARGB32, w, h, w * 4);
}

fn paintRaster(cr: *c.cairo_t, pixels: []u32, width: u32, height: u32, rect: Rect) void {
    const raster = .{ .pixels = pixels, .width = width, .height = height };
    if (surface(raster)) |image| {
        defer c.cairo_surface_destroy(image);
        if (c.cairo_surface_status(image) != c.CAIRO_STATUS_SUCCESS) return;
        c.cairo_surface_mark_dirty(image);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
        c.cairo_clip(cr);
        c.cairo_translate(cr, rect.x, rect.y);
        c.cairo_scale(cr, rect.w / @as(f64, @floatFromInt(width)), rect.h / @as(f64, @floatFromInt(height)));
        c.cairo_set_source_surface(cr, image, 0, 0);
        c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_NEAREST);
        c.cairo_paint(cr);
    }
}

fn paintLayerThumbnail(cr: *c.cairo_t, pixels: []u32, width: u32, height: u32, rect: Rect) void {
    checker(cr, rect, 4);
    const iw: f64 = @floatFromInt(width);
    const ih: f64 = @floatFromInt(height);
    const scale = @min(rect.w / iw, rect.h / ih);
    const w = iw * scale;
    const h = ih * scale;
    paintRaster(cr, pixels, width, height, .{ .x = rect.x + (rect.w - w) / 2, .y = rect.y + (rect.h - h) / 2, .w = w, .h = h });
    outline(cr, rect, ui.theme.global.app_divider, 2);
}

fn paintLayers(app: anytype, cr: *c.cairo_t, l: Layout, fg: Color, dim: Color) void {
    const layers = app.canvas.layers.items;
    const offset = if (@hasField(@TypeOf(app.*), "layer_scroll")) @min(app.layer_scroll, layers.len -| 1) else 0;
    const count = @min(l.layerCapacity(), layers.len -| offset);
    for (0..count) |slot| {
        const item = &layers[layers.len - 1 - offset - slot];
        const row = l.layerRow(slot);
        const current = item.id == app.canvas.active_layer_id;
        const hovered = row.contains(app.x, app.y) and app.close_confirmation == null;
        ui.cairo.drawItemHighlight(cr, .{ .x = row.x, .y = row.y, .w = row.w, .h = row.h }, current, if (current or hovered) 1 else 0, if (current or hovered) 1 else 0);
        const thumb: Rect = .{ .x = row.x + 5, .y = row.y + 4, .w = 29, .h = row.h - 8 };
        paintLayerThumbnail(cr, item.pixels, app.canvas.width, app.canvas.height, thumb);
        const name_x = thumb.x + thumb.w + 7;
        const marker_w: f64 = if (item.locked or !item.visible) 48 else 7;
        ui.cairo.setSource(cr, if (item.visible) fg else dim);
        ui.cairo.drawEllipsis(cr, item.label(), name_x, row.y + 20, @max(0, row.x + row.w - marker_w - name_x), 12, current);
        if (!item.visible or item.locked) {
            label(cr, if (!item.visible) "Hidden" else "Locked", row.x + row.w - 45, row.y + 20, 10, dim, false);
        }
    }
    const value = if (@hasField(@TypeOf(app.*), "pending_layer_opacity"))
        app.pending_layer_opacity orelse app.canvas.activeLayer().opacity
    else
        app.canvas.activeLayer().opacity;
    const opacity = l.layerOpacity();
    label(cr, "Opacity", l.right + 8, opacity.y + 13, 11, fg, false);
    slider(cr, opacity, @floatFromInt(value), 0, 255);
}

fn paintHistory(app: anytype, cr: *c.cairo_t, l: Layout, fg: Color, dim: Color) void {
    const undo = app.canvas.historyCount();
    const redo = app.canvas.redoCount();
    const total = undo + redo + 1; // Include the document's initial state.
    const offset = if (@hasField(@TypeOf(app.*), "history_scroll")) @min(app.history_scroll, total - 1) else 0;
    const count = @min(l.historyCapacity(), total - offset);
    for (0..count) |slot| {
        const index = slot + offset;
        const row = l.historyRow(slot);
        const name = if (index == total - 1) "Start" else (if (index < redo)
            app.canvas.redoLabel(redo - 1 - index)
        else
            app.canvas.historyLabel(undo - 1 - (index - redo))) orelse "Edit";
        const selected = index == redo;
        const hovered = row.contains(app.x, app.y) and app.close_confirmation == null;
        ui.cairo.drawItemHighlight(cr, .{ .x = row.x, .y = row.y, .w = row.w, .h = row.h }, selected, if (selected or hovered) 1 else 0, if (selected or hovered) 1 else 0);
        ui.cairo.setSource(cr, if (index < redo) dim else fg);
        ui.cairo.drawEllipsis(cr, name, row.x + 9, row.y + 17, row.w - 18, 12, selected);
    }
}
fn intersection(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y) };
}

/// Draw document-space guides without changing exported pixels. Use the
/// visible intersection to bound work even when a large canvas is zoomed in.
fn paintGrid(app: anytype, cr: *c.cairo_t, l: Layout, visible: Rect) void {
    if (!app.show_grid) return;
    const spacing: f64 = @floatFromInt(@max(1, app.grid_spacing));
    const step_x = l.canvas.w / @as(f64, @floatFromInt(app.canvas.width)) * spacing;
    const step_y = l.canvas.h / @as(f64, @floatFromInt(app.canvas.height)) * spacing;
    // Below this pitch guides become a dense texture rather than a useful
    // alignment aid. Snap remains active independently of visibility.
    if (@min(step_x, step_y) < 6) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, visible.x, visible.y, visible.w, visible.h);
    c.cairo_clip(cr);
    var color = ui.theme.global.accent;
    color[3] *= 0.45;
    ui.cairo.setSource(cr, color);
    c.cairo_set_line_width(cr, 0.75);
    var x = l.canvas.x + @ceil((visible.x - l.canvas.x) / step_x) * step_x;
    while (x <= visible.x + visible.w) : (x += step_x) {
        c.cairo_move_to(cr, x, visible.y);
        c.cairo_line_to(cr, x, visible.y + visible.h);
    }
    var y = l.canvas.y + @ceil((visible.y - l.canvas.y) / step_y) * step_y;
    while (y <= visible.y + visible.h) : (y += step_y) {
        c.cairo_move_to(cr, visible.x, y);
        c.cairo_line_to(cr, visible.x + visible.w, y);
    }
    c.cairo_stroke(cr);
}

/// The major ruler interval is a rounded 1, 2, or 5 × 10^n increment,
/// chosen so labels remain readable at each zoom level.
fn rulerInterval(pixels_per_unit: f64) f64 {
    const minimum = 65 / @max(0.0001, pixels_per_unit);
    var decade: f64 = 1;
    while (decade * 10 < minimum) decade *= 10;
    for ([_]f64{ 1, 2, 5, 10 }) |factor| {
        if (decade * factor >= minimum) return decade * factor;
    }
    unreachable;
}

fn paintRulerAxis(cr: *c.cairo_t, box: Rect, horizontal: bool, origin: f64, extent: f64, units: u32, fg: Color, dim: Color) void {
    if (box.w <= 0 or box.h <= 0 or extent <= 0 or units == 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, box.x, box.y, box.w, box.h);
    c.cairo_clip(cr);

    const scale = extent / @as(f64, @floatFromInt(units));
    const major = rulerInterval(scale);
    const minor = if (major >= 5 and major * scale / 5 >= 6) major / 5 else major;
    const start = if (horizontal) box.x else box.y;
    const end = start + if (horizontal) box.w else box.h;
    var coordinate = @max(0, @ceil((start - origin) / (scale * minor)) * minor);
    var buf: [32]u8 = undefined;
    while (coordinate <= @as(f64, @floatFromInt(units)) and origin + coordinate * scale <= end) : (coordinate += minor) {
        const position = origin + coordinate * scale;
        const major_tick = @abs(coordinate / major - @round(coordinate / major)) < 0.001;
        const length: f64 = if (major_tick) 7 else 3;
        if (horizontal) {
            fill(cr, .{ .x = position, .y = box.y + box.h - length, .w = 1, .h = length }, dim, 0);
        } else {
            fill(cr, .{ .x = box.x + box.w - length, .y = position, .w = length, .h = 1 }, dim, 0);
        }
        if (!major_tick) continue;
        const value: u32 = @intFromFloat(@round(coordinate));
        const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch "";
        if (horizontal) {
            label(cr, text, position + 3, box.y + 11, 9, fg, false);
        } else {
            label(cr, text, box.x + 2, position + 11, 9, fg, false);
        }
    }
}

fn paintRulers(app: anytype, cr: *c.cairo_t, l: Layout) void {
    if (!app.show_rulers) return;
    const viewport = l.canvasViewport();
    const t = ui.theme.global;
    const fg = t.app_fg orelse t.window_fg;
    const corner: Rect = .{ .x = Layout.rail, .y = l.topY(), .w = viewport.x - Layout.rail, .h = viewport.y - l.topY() };
    const horizontal: Rect = .{ .x = viewport.x, .y = l.topY(), .w = viewport.w, .h = corner.h };
    const vertical: Rect = .{ .x = Layout.rail, .y = viewport.y, .w = corner.w, .h = viewport.h };
    if (corner.w <= 0 or corner.h <= 0) return;
    fill(cr, corner, t.app_toolbar, 0);
    fill(cr, horizontal, t.app_toolbar, 0);
    fill(cr, vertical, t.app_toolbar, 0);
    fill(cr, .{ .x = Layout.rail, .y = viewport.y - 1, .w = corner.w + viewport.w, .h = 1 }, t.app_divider, 0);
    fill(cr, .{ .x = viewport.x - 1, .y = l.topY(), .w = 1, .h = corner.h + viewport.h }, t.app_divider, 0);
    label(cr, "px", corner.x + 8, corner.y + 14, 10, t.window_dim, false);
    paintRulerAxis(cr, horizontal, true, l.canvas.x, l.canvas.w, app.canvas.width, fg, t.window_dim);
    paintRulerAxis(cr, vertical, false, l.canvas.y, l.canvas.h, app.canvas.height, fg, t.window_dim);
}

fn paintCanvas(app: anytype, cr: *c.cairo_t, l: Layout) void {
    const viewport = l.canvasViewport();
    const visible = intersection(viewport, l.canvas);
    if (visible.w <= 0 or visible.h <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, viewport.x, viewport.y, viewport.w, viewport.h);
    c.cairo_clip(cr);
    // Only loop over visible pixels even for a large zoomed-in image.
    checker(cr, visible, 12);
    const pixels = if (@hasField(@TypeOf(app.*), "preview_pixels")) app.preview_pixels orelse app.canvas.pixels else app.canvas.pixels;
    paintRaster(cr, pixels, app.canvas.width, app.canvas.height, l.canvas);
    outline(cr, l.canvas, ui.theme.global.app_divider, 0);
    paintGrid(app, cr, l, visible);

    if (@hasField(@TypeOf(app.*), "selection")) if (app.selection) |selected| {
        const iw: f64 = @floatFromInt(app.canvas.width);
        const ih: f64 = @floatFromInt(app.canvas.height);
        const pixel_w = l.canvas.w / iw;
        const pixel_h = l.canvas.h / ih;
        const rect: Rect = .{
            .x = l.canvas.x + @as(f64, @floatFromInt(selected.x)) * pixel_w,
            .y = l.canvas.y + @as(f64, @floatFromInt(selected.y)) * pixel_h,
            .w = @as(f64, @floatFromInt(selected.w)) * pixel_w,
            .h = @as(f64, @floatFromInt(selected.h)) * pixel_h,
        };
        const pattern = [_]f64{ 4, 4 };
        c.cairo_set_line_width(cr, 1.4);
        c.cairo_set_dash(cr, &pattern, pattern.len, 0);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
        c.cairo_stroke(cr);
        c.cairo_set_dash(cr, &pattern, pattern.len, 4);
        c.cairo_set_source_rgb(cr, 0, 0, 0);
        c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
        c.cairo_stroke(cr);
        c.cairo_set_dash(cr, null, 0, 0);
    };

    if (@hasField(@TypeOf(app.*), "text_point")) if (app.text_point) |point| {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_rectangle(cr, l.canvas.x, l.canvas.y, l.canvas.w, l.canvas.h);
        c.cairo_clip(cr);
        c.cairo_translate(cr, l.canvas.x, l.canvas.y);
        c.cairo_scale(cr, l.canvas.w / @as(f64, @floatFromInt(app.canvas.width)), l.canvas.h / @as(f64, @floatFromInt(app.canvas.height)));
        const size: f64 = @floatFromInt(app.text_size);
        const x: f64 = @floatFromInt(point.x);
        const y: f64 = @floatFromInt(point.y);
        const text = app.text_bytes[0..app.text_len];
        var color = toColor(app.color);
        color[3] *= @as(f32, @floatFromInt(app.canvas.brush_opacity)) / 255;
        const font = textFont(app);
        ui.cairo.setSource(cr, color);
        ui.cairo.drawStyledText(cr, text, x, y + size, size, font, app.text_italic);
        const scale: f32 = @floatCast(@max(0.01, l.canvas.w / @as(f64, @floatFromInt(app.canvas.width)) * app.density));
        const caret_x = x + @as(f64, ui.text.measureWidthF(text, font, @floatCast(size), scale) catch 0);
        fill(cr, .{ .x = caret_x, .y = y, .w = @max(0.4, size / 20), .h = size + 2 }, ui.theme.global.accent, 0);
    };
}

fn paintFileMenu(app: anytype, cr: *c.cairo_t, l: Layout) void {
    const selected = app.file_menu orelse return;
    const menu = ui.context_menu;
    const frame = l.fileMenuBox();
    menu.frame(cr, .{ .x = frame.x, .y = frame.y, .w = frame.w, .h = frame.h }, true);
    for (file_items) |item| {
        const rect = l.button(item);
        menu.row(cr, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, .{
            .label = switch (item) {
                .new_document => "New",
                .open => "Open…",
                .save_project => "Save Project…",
                .save => "Export image…",
                else => unreachable,
            },
            .shortcut = switch (item) {
                .new_document => "Ctrl+N",
                .open => "Ctrl+O",
                .save_project => "Ctrl+S",
                .save => "Ctrl+E",
                else => unreachable,
            },
            .icon = switch (item) {
                .new_document => .plus,
                .open => .open,
                .save_project, .save => .save,
                else => unreachable,
            },
            .selected = item == selected,
            .disabled = !buttonEnabled(app, item),
        }, true);
    }
}

fn paintCloseDialog(app: anytype, cr: *c.cairo_t, l: Layout, fg: Color) void {
    _ = app.close_confirmation orelse return;
    const dialog = l.closeDialog();
    dialog.paint(cr, "Discard unsaved changes?", "Unsaved document changes will be lost.");
    const footer = l.closeFooter();
    for (footer.displayed()) |slot| {
        const button = slot.action.id;
        const rect = l.button(button);
        const hovered = rect.contains(app.x, app.y);
        sharedButton(cr, rect, .{
            .label = if (button == .confirm_close) "Discard" else "Cancel",
            .variant = if (button == .confirm_close) .secondary else .primary,
            .destructive = slot.action.destructive,
        }, .{
            .pointer = if (hovered and app.pressed == button) .press else if (hovered) .hover else .idle,
            .focused = app.focused and (if (@hasField(@TypeOf(app.*), "close_focus_confirm")) app.close_focus_confirm == (button == .confirm_close) else button == .cancel_close),
        }, fg);
    }
}

pub fn render(app: anytype, cr: *c.cairo_t) void {
    const l = app.geometry();
    const t = ui.theme.global;
    const fg = t.app_fg orelse t.window_fg;
    const dim = t.window_dim;
    const top_offset = l.topY() - Layout.top;
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    ui.cairo.setSource(cr, t.app_bg);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    if (l.fallback_tabs and @hasField(@TypeOf(app.*), "fallback_strip") and @hasDecl(@TypeOf(app.*), "stripTabs")) {
        var storage: [ui.tab_strip.max_tabs]ui.client_tabs.Tab = undefined;
        app.fallback_strip.paint(cr, l.w, app.stripTabs(&storage), app.documents.active, .{ .icon = .more });
    }
    fill(cr, .{ .x = 0, .y = top_offset, .w = l.w, .h = Layout.top }, t.app_toolbar, 0);
    fill(cr, .{ .x = 0, .y = l.topY(), .w = Layout.rail, .h = l.h - l.topY() - Layout.footer }, t.app_sidebar, 0);
    fill(cr, .{ .x = l.right, .y = l.topY(), .w = l.w - l.right, .h = l.h - l.topY() - Layout.footer }, t.app_sidebar, 0);
    fill(cr, .{ .x = 0, .y = l.h - Layout.footer, .w = l.w, .h = Layout.footer }, t.app_bar, 0);
    fill(cr, .{ .x = 0, .y = l.topY() - 1, .w = l.w, .h = 1 }, t.app_divider, 0);
    fill(cr, .{ .x = Layout.rail - 1, .y = l.topY(), .w = 1, .h = l.h - l.topY() - Layout.footer }, t.app_divider, 0);
    fill(cr, .{ .x = l.right, .y = l.topY(), .w = 1, .h = l.h - l.topY() - Layout.footer }, t.app_divider, 0);

    var b: [64]u8 = undefined;
    label(cr, std.fmt.bufPrint(&b, "Size: {d} px", .{if (app.tool == .text) app.text_size else app.canvas.brush_size}) catch "Size", l.size.x, l.size.y - 6, 12, fg, false);
    const opacity = (@as(u16, app.canvas.brush_opacity) * 100 + 127) / 255;
    label(cr, std.fmt.bufPrint(&b, "Opacity: {d}%", .{opacity}) catch "Opacity", l.opacity.x, l.opacity.y - 6, 12, fg, false);
    slider(cr, l.size, @floatFromInt(if (app.tool == .text) app.text_size else app.canvas.brush_size), if (app.tool == .text) 8 else 1, if (app.tool == .text) 128 else 64);
    slider(cr, l.opacity, @floatFromInt(app.canvas.brush_opacity), 0, 255);

    for ([_]usize{ 2, 8, 10 }) |first| {
        const previous = l.toolRow(first - 2);
        const next = l.toolRow(first);
        const y = (previous.y + previous.h + next.y) / 2;
        fill(cr, .{ .x = 10, .y = y, .w = Layout.rail - 20, .h = 1 }, t.app_divider, 0);
    }
    inspectorStrip(cr, l);
    for (l.toolbarButtons()) |which| {
        if (std.mem.indexOfScalar(Button, &inspector_tabs, which) != null) continue;
        regularButton(app, cr, l, which, fg);
    }
    switch (l.inspector) {
        .color => paintColor(app, cr, l, fg),
        .layers => paintLayers(app, cr, l, fg, dim),
        .history => paintHistory(app, cr, l, fg, dim),
    }

    paintCanvas(app, cr, l);
    paintRulers(app, cr, l);
    const hovered_tool = if (app.file_menu == null and app.close_confirmation == null)
        if (l.buttonAt(app.x, app.y, false)) |button| toolOf(button) else null
    else
        null;
    const status = if (hovered_tool) |tool| toolLabel(tool) else if (app.status_len > 0) app.status[0..app.status_len] else toolLabel(app.tool);
    ui.cairo.setSource(cr, fg);
    ui.cairo.drawEllipsis(cr, status, 14, l.h - 10, @max(0, l.w - 225), 12, false);
    const percent: u32 = @intFromFloat(@round(100 * l.canvas.w / @as(f64, @floatFromInt(app.canvas.width))));
    const dimensions = std.fmt.bufPrint(&b, "{d} x {d} px   {d}%{s}", .{ app.canvas.width, app.canvas.height, percent, if (app.snap_to_grid) "  Snap" else "" }) catch "";
    ui.cairo.setSource(cr, dim);
    const width = ui.cairo.measureText(cr, dimensions, 12, false);
    label(cr, dimensions, l.w - width - 12, l.h - 10, 12, dim, false);
    paintFileMenu(app, cr, l);
    paintCloseDialog(app, cr, l, fg);
}
