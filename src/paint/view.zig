const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const ui = kit.ui;
const Color = [4]f32;

pub const Tool = enum { pencil, eraser, picker };
pub const Button = enum { file_menu, pencil, eraser, picker, undo, redo, open, save };
pub const buttons = [_]Button{ .file_menu, .pencil, .eraser, .picker, .undo, .redo };
pub const file_items = [_]Button{ .open, .save };
pub const menu_width: f64 = 238;
// Document colors, not interface colors. The interface follows the theme.
pub const swatches = [_]u32{
    0xff22272e, 0xff475266, 0xffaab6c0, 0xffffffff,
    0xffb42337, 0xffee604e, 0xfffa9454, 0xffedc455,
    0xff2e7356, 0xff5cbf69, 0xff38a9b2, 0xff4c6fe0,
    0xff6f54bc, 0xffb861bd, 0xffe689a7, 0xff80533e,
};

pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn contains(r: Rect, x: f64, y: f64) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
};

pub const Layout = struct {
    w: f64,
    h: f64,
    right: f64,
    canvas: Rect,
    size: Rect,
    opacity: Rect,
    titlebar_menu: bool = false,
    menu_x: f64 = 9,
    const rail = 58;
    const top = 58;
    const footer = 30;

    pub fn init(width: i32, height: i32, image_width: u32, image_height: u32) Layout {
        const w: f64 = @floatFromInt(width);
        const h: f64 = @floatFromInt(height);
        const right = w - 172;
        const iw: f64 = @floatFromInt(image_width);
        const ih: f64 = @floatFromInt(image_height);
        const area_w = @max(1, right - rail);
        const area_h = @max(1, h - top - footer);
        const factor = @max(0.001, @min((area_w - 40) / iw, (area_h - 40) / ih));
        const cw = iw * factor;
        const ch = ih * factor;
        return .{
            .w = w,
            .h = h,
            .right = right,
            .canvas = .{ .x = rail + (area_w - cw) / 2, .y = top + (area_h - ch) / 2, .w = cw, .h = ch },
            .size = .{ .x = 78, .y = 29, .w = 126, .h = 20 },
            .opacity = .{ .x = 228, .y = 29, .w = 126, .h = 20 },
        };
    }

    pub fn button(l: Layout, which: Button) Rect {
        return switch (which) {
            .file_menu => .{ .x = 9, .y = 11, .w = 40, .h = 36 },
            .pencil => .{ .x = 9, .y = 77, .w = 40, .h = 40 },
            .eraser => .{ .x = 9, .y = 125, .w = 40, .h = 40 },
            .picker => .{ .x = 9, .y = 173, .w = 40, .h = 40 },
            .undo => .{ .x = l.w - 102, .y = 11, .w = 40, .h = 36 },
            .redo => .{ .x = l.w - 54, .y = 11, .w = 40, .h = 36 },
            .open, .save => blk: {
                const frame = l.fileMenuBox();
                break :blk .{ .x = frame.x + 6, .y = frame.y + 6 + @as(f64, if (which == .save) 32 else 0), .w = frame.w - 12, .h = 32 };
            },
        };
    }

    pub fn toolbarButtons(l: Layout) []const Button {
        return if (l.titlebar_menu) buttons[1..] else &buttons;
    }

    pub fn fileMenuBox(l: Layout) Rect {
        return .{ .x = l.menu_x, .y = if (l.titlebar_menu) 6 else 49, .w = menu_width, .h = 76 };
    }

    pub fn buttonAt(l: Layout, x: f64, y: f64, menu_open: bool) ?Button {
        if (menu_open) {
            for (file_items) |which| if (l.button(which).contains(x, y)) return which;
            return if (!l.titlebar_menu and l.button(.file_menu).contains(x, y)) .file_menu else null;
        }
        for (l.toolbarButtons()) |which| if (l.button(which).contains(x, y)) return which;
        return null;
    }

    pub fn swatch(l: Layout, i: usize) Rect {
        const col: f64 = @floatFromInt(i % 4);
        const row: f64 = @floatFromInt(i / 4);
        return .{ .x = l.right + 14 + col * 36, .y = 154 + row * 34, .w = 28, .h = 26 };
    }

    pub fn swatchAt(l: Layout, x: f64, y: f64) ?usize {
        for (0..swatches.len) |i| if (l.swatch(i).contains(x, y)) return i;
        return null;
    }

    pub fn hexField(l: Layout) Rect {
        return .{ .x = l.right + 14, .y = 382, .w = 144, .h = 30 };
    }

    pub fn channel(l: Layout, i: usize) Rect {
        return .{ .x = l.right + 34, .y = 301 + @as(f64, @floatFromInt(i)) * 27, .w = 122, .h = 22 };
    }
};

fn toColor(pixel: u32) Color {
    return .{
        @as(f32, @floatFromInt((pixel >> 16) & 255)) / 255,
        @as(f32, @floatFromInt((pixel >> 8) & 255)) / 255,
        @as(f32, @floatFromInt(pixel & 255)) / 255,
        1,
    };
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

fn glyph(cr: *c.cairo_t, r: Rect, which: Button, fg: Color) void {
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, r.x + r.w / 2, r.y + r.h / 2);
    ui.cairo.setSource(cr, fg);
    c.cairo_set_line_width(cr, 2);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    switch (which) {
        .file_menu => {
            c.cairo_move_to(cr, 9, 0);
            c.cairo_curve_to(cr, 9, -7, 3, -10, -2, -9);
            c.cairo_curve_to(cr, -9, -8, -11, -2, -8, 4);
            c.cairo_curve_to(cr, -6, 8, 0, 10, 3, 7);
            c.cairo_curve_to(cr, 5, 5, 1, 3, 4, 1);
            c.cairo_curve_to(cr, 6, -1, 8, 2, 9, 0);
            c.cairo_close_path(cr);
            c.cairo_stroke(cr);
            for ([_][2]f64{ .{ -5, -2 }, .{ -1, -5 }, .{ 4, -5 } }) |dot| {
                c.cairo_new_sub_path(cr);
                c.cairo_arc(cr, dot[0], dot[1], 1.15, 0, 2 * std.math.pi);
            }
            c.cairo_fill(cr);
            return;
        },
        .undo, .redo => {
            if (which == .redo) c.cairo_scale(cr, -1, 1);
            c.cairo_move_to(cr, -3, -7);
            c.cairo_line_to(cr, -8, -2);
            c.cairo_line_to(cr, -3, 3);
            c.cairo_move_to(cr, -8, -2);
            c.cairo_line_to(cr, 1, -2);
            c.cairo_curve_to(cr, 10, -2, 10, 8, 2, 8);
        },
        .pencil => {
            c.cairo_move_to(cr, -8, 8);
            c.cairo_line_to(cr, -6, 2);
            c.cairo_line_to(cr, 5, -9);
            c.cairo_line_to(cr, 9, -5);
            c.cairo_line_to(cr, -2, 6);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, 3, -7);
            c.cairo_line_to(cr, 7, -3);
        },
        .eraser => {
            c.cairo_move_to(cr, -9, 2);
            c.cairo_line_to(cr, 2, -9);
            c.cairo_line_to(cr, 9, -2);
            c.cairo_line_to(cr, 1, 6);
            c.cairo_line_to(cr, -5, 6);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, -4, -3);
            c.cairo_line_to(cr, 3, 4);
        },
        .picker => {
            c.cairo_move_to(cr, -8, 8);
            c.cairo_line_to(cr, -5, 3);
            c.cairo_line_to(cr, 3, -5);
            c.cairo_line_to(cr, 6, -2);
            c.cairo_line_to(cr, -2, 6);
            c.cairo_close_path(cr);
            c.cairo_move_to(cr, 1, -7);
            c.cairo_line_to(cr, 8, 0);
            c.cairo_move_to(cr, 4, -7);
            c.cairo_line_to(cr, 7, -10);
            c.cairo_line_to(cr, 11, -6);
            c.cairo_line_to(cr, 8, -3);
        },
        else => unreachable,
    }
    c.cairo_stroke(cr);
}

pub fn surface(canvas: anytype) ?*c.cairo_surface_t {
    const w: c_int = @intCast(canvas.width);
    const h: c_int = @intCast(canvas.height);
    return c.cairo_image_surface_create_for_data(@ptrCast(canvas.pixels.ptr), c.CAIRO_FORMAT_ARGB32, w, h, w * 4);
}

pub fn render(app: anytype, cr: *c.cairo_t) void {
    const l = app.geometry();
    const t = ui.theme.global;
    const fg = t.app_fg orelse t.window_fg;
    const dim = t.window_dim;
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    ui.cairo.setSource(cr, t.app_bg);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    fill(cr, .{ .x = 0, .y = 0, .w = l.w, .h = Layout.top }, t.app_toolbar, 0);
    fill(cr, .{ .x = 0, .y = Layout.top, .w = Layout.rail, .h = l.h - Layout.top }, t.app_sidebar, 0);
    fill(cr, .{ .x = l.right, .y = Layout.top, .w = l.w - l.right, .h = l.h - Layout.top }, t.app_sidebar, 0);
    fill(cr, .{ .x = 0, .y = l.h - Layout.footer, .w = l.w, .h = Layout.footer }, t.app_bar, 0);
    fill(cr, .{ .x = 0, .y = Layout.top - 1, .w = l.w, .h = 1 }, t.app_divider, 0);
    label(cr, "Colors", l.right + 14, 89, 17, fg, true);

    var b: [32]u8 = undefined;
    label(cr, std.fmt.bufPrint(&b, "Size: {d} px", .{app.canvas.brush_size}) catch "Size", l.size.x, 23, 12, fg, false);
    const opacity = (@as(u16, app.canvas.brush_opacity) * 100 + 127) / 255;
    label(cr, std.fmt.bufPrint(&b, "Opacity: {d}%", .{opacity}) catch "Opacity", l.opacity.x, 23, 12, fg, false);
    slider(cr, l.size, @floatFromInt(app.canvas.brush_size), 1, 64);
    slider(cr, l.opacity, @floatFromInt(app.canvas.brush_opacity), 0, 255);

    for (l.toolbarButtons()) |which| {
        const rect = l.button(which);
        const selected = switch (which) {
            .pencil => app.tool == .pencil,
            .eraser => app.tool == .eraser,
            .picker => app.tool == .picker,
            .file_menu => app.file_menu != null,
            else => false,
        };
        const enabled = switch (which) {
            .undo => app.canvas.canUndo(),
            .redo => app.canvas.canRedo(),
            .file_menu => app.chooser == null,
            else => true,
        };
        const hovered = enabled and rect.contains(app.x, app.y);
        sharedButton(cr, rect, .{ .size = .sm }, .{
            .selected = selected,
            .pointer = if (!enabled) .disabled else if (hovered and app.pressed == which) .press else if (hovered) .hover else .idle,
        }, fg);
        var icon_color = if (selected) t.accent else fg;
        if (!enabled) icon_color[3] *= 0.35;
        glyph(cr, rect, which, icon_color);
    }

    const selected_color: Rect = .{ .x = l.right + 14, .y = 103, .w = 144, .h = 36 };
    fill(cr, selected_color, toColor(app.color), 6);
    outline(cr, selected_color, t.app_divider, 6);
    for (swatches, 0..) |color, i| {
        const rect = l.swatch(i);
        fill(cr, rect, toColor(color), 5);
        outline(cr, rect, if (color == app.color) t.accent else t.app_divider, 5);
    }
    for ([_][]const u8{ "R", "G", "B" }, 0..) |name, i| {
        const rect = l.channel(i);
        const shift: u5 = @intCast((2 - i) * 8);
        const value = (app.color >> shift) & 255;
        label(cr, name, l.right + 15, rect.y + 15, 12, fg, true);
        slider(cr, rect, @floatFromInt(value), 0, 255);
    }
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
    const hex_x = hex.x + 12;
    const hex_y = hex.y + 20;
    const hex_text = if (app.hex_edit) |*edit| edit.text() else std.fmt.bufPrint(&b, "#{X:0>6}", .{app.color & 0xffffff}) catch "";
    if (field_focused) if (app.hex_edit) |edit| {
        if (edit.select_all and hex_text.len != 0) {
            fill(cr, .{ .x = hex_x - 2, .y = hex.y + 5, .w = ui.cairo.measureText(cr, hex_text, hex_size, false) + 4, .h = 20 }, t.surface_hover, 3);
        } else {
            const caret_x = hex_x + ui.cairo.measureText(cr, hex_text[0..edit.cursor], hex_size, false);
            fill(cr, .{ .x = caret_x, .y = hex.y + 6, .w = 1, .h = 18 }, t.accent, 0);
        }
    };
    label(cr, hex_text, hex_x, hex_y, hex_size, fg, false);

    if (surface(&app.canvas)) |image| {
        defer c.cairo_surface_destroy(image);
        if (c.cairo_surface_status(image) == c.CAIRO_STATUS_SUCCESS) {
            c.cairo_surface_mark_dirty(image);
            c.cairo_save(cr);
            c.cairo_rectangle(cr, l.canvas.x, l.canvas.y, l.canvas.w, l.canvas.h);
            c.cairo_clip(cr);
            // A document checkerboard makes transparent image pixels visible.
            const cell: f64 = 12;
            var y = l.canvas.y;
            var row: usize = 0;
            while (y < l.canvas.y + l.canvas.h) : ({
                y += cell;
                row += 1;
            }) {
                var x = l.canvas.x;
                var col: usize = 0;
                while (x < l.canvas.x + l.canvas.w) : ({
                    x += cell;
                    col += 1;
                }) {
                    ui.cairo.setSource(cr, if ((row + col) % 2 == 0) t.app_sidebar else t.app_bg);
                    c.cairo_rectangle(cr, x, y, cell, cell);
                    c.cairo_fill(cr);
                }
            }
            c.cairo_translate(cr, l.canvas.x, l.canvas.y);
            c.cairo_scale(cr, l.canvas.w / @as(f64, @floatFromInt(app.canvas.width)), l.canvas.h / @as(f64, @floatFromInt(app.canvas.height)));
            c.cairo_set_source_surface(cr, image, 0, 0);
            c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_NEAREST);
            c.cairo_paint(cr);
            c.cairo_restore(cr);
            outline(cr, l.canvas, t.app_divider, 0);
        }
    }
    const tool: []const u8 = switch (app.tool) {
        .pencil => "Pencil (B)",
        .eraser => "Eraser (E)",
        .picker => "Eyedropper (I)",
    };
    const status = if (app.status_len > 0) app.status[0..app.status_len] else tool;
    ui.cairo.setSource(cr, fg);
    ui.cairo.drawEllipsis(cr, status, 14, l.h - 10, l.w - 180, 12, false);
    const dimensions = std.fmt.bufPrint(&b, "{d} x {d} px", .{ app.canvas.width, app.canvas.height }) catch "";
    label(cr, dimensions, l.w - 140, l.h - 10, 12, dim, false);
    if (app.file_menu) |selected| {
        const menu = ui.context_menu;
        const box = l.fileMenuBox();
        menu.frame(cr, .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h }, true);
        for (file_items) |item| {
            const rect = l.button(item);
            menu.row(cr, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, .{
                .label = if (item == .open) "Open…" else "Save As…",
                .shortcut = if (item == .open) "Ctrl+O" else "Ctrl+Shift+S",
                .icon = if (item == .open) .open else .save,
                .selected = item == selected,
            }, true);
        }
    }
}
