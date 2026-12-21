//! Shared Paint client geometry. Rendering, pointer dispatch and inspection
//! all use these boxes, in logical pixels.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const picker_widget = ui.widgets.color_picker;

pub const Tool = enum {
    select,
    pan,
    pencil,
    brush,
    calligraphy,
    airbrush,
    eraser,
    fill,
    picker,
    text,
    line,
    arrow,
    rect,
    rounded_rect,
    ellipse,
    polygon,
    zoom,
};
pub const Button = enum {
    file_menu,
    select,
    pan,
    pencil,
    brush,
    calligraphy,
    airbrush,
    eraser,
    fill,
    picker,
    text,
    line,
    arrow,
    rect,
    rounded_rect,
    ellipse,
    polygon,
    zoom,
    undo,
    redo,
    commands,
    open,
    save,
    save_project,
    new_document,
    color_tab,
    layers_tab,
    history_tab,
    foreground,
    background,
    swap_colors,
    add_layer,
    duplicate_layer,
    delete_layer,
    move_layer_up,
    move_layer_down,
    merge_layer_down,
    clear_layer,
    layer_visible,
    layer_locked,
    layer_blend,
    confirm_close,
    cancel_close,
    shape_mode,
    shape_dashed,
    shape_detail,
    star_mode,
    fill_tolerance,
    fill_contiguous,
    sample_all_layers,
    brush_angle,
    brush_smooth,
    airbrush_density,
    text_font,
    text_bold,
    text_italic,
};
pub const Inspector = enum { color, layers, history };
pub const ColorSlot = enum { foreground, background };
pub const Picker = picker_widget.Picker;
pub const tool_buttons = [_]Button{
    .select,      .pan,
    .pencil,      .brush,
    .calligraphy, .airbrush,
    .eraser,      .fill,
    .picker,      .text,
    .line,        .arrow,
    .rect,        .rounded_rect,
    .ellipse,     .polygon,
    .zoom,
};
pub const inspector_tabs = [_]Button{ .color_tab, .layers_tab, .history_tab };
pub const inspector_labels = [_][]const u8{ "Color", "Layers", "History" };
pub fn noopSegment(_: ?*anyopaque, _: usize, _: usize) void {}
pub const layer_buttons = [_]Button{
    .add_layer,     .duplicate_layer, .delete_layer, .merge_layer_down,
    .move_layer_up, .move_layer_down, .clear_layer,  .layer_visible,
    .layer_locked,  .layer_blend,
};
const common_buttons = tool_buttons ++ [_]Button{ .undo, .redo, .commands, .foreground, .background, .swap_colors } ++ inspector_tabs;
const layers_controls = common_buttons ++ layer_buttons;
pub const buttons = [_]Button{.file_menu} ++ common_buttons;
const layers_menu_controls = [_]Button{.file_menu} ++ layers_controls;
pub const file_items = [_]Button{ .new_document, .open, .save_project, .save };
pub const menu_width: f64 = 238;
pub const swatch_count = 16;

pub fn toolOf(button: Button) ?Tool {
    return switch (button) {
        .select, .pan, .pencil, .brush, .calligraphy, .airbrush, .eraser, .fill, .picker, .text, .line, .arrow, .rect, .rounded_rect, .ellipse, .polygon, .zoom => std.meta.stringToEnum(Tool, @tagName(button)),
        else => null,
    };
}

pub fn toolLabel(tool: Tool) []const u8 {
    return switch (tool) {
        .select => "Select (M)",
        .pan => "Pan (H)",
        .pencil => "Pencil (P)",
        .brush => "Brush (B)",
        .calligraphy => "Calligraphy (C)",
        .airbrush => "Airbrush (S)",
        .eraser => "Eraser (E)",
        .fill => "Fill bucket (G)",
        .picker => "Eyedropper (I)",
        .text => "Text (T)",
        .line => "Line (L)",
        .arrow => "Arrow (A)",
        .rect => "Rectangle (R)",
        .rounded_rect => "Rounded rectangle (U)",
        .ellipse => "Ellipse (O)",
        .polygon => "Polygon / Star (Y)",
        .zoom => "Zoom (Z)",
    };
}

pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn contains(r: Rect, x: f64, y: f64) bool {
        return r.w > 0 and r.h > 0 and x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    pub fn pickerRect(r: Rect) picker_widget.Rect {
        return .{ .x = @floatCast(r.x), .y = @floatCast(r.y), .w = @floatCast(r.w), .h = @floatCast(r.h) };
    }

    pub fn fromPicker(r: picker_widget.Rect) Rect {
        return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }
};

pub const Layout = struct {
    w: f64,
    h: f64,
    right: f64,
    canvas: Rect,
    fit: Rect,
    size: Rect,
    opacity: Rect,
    inspector: Inspector = .color,
    tool: Tool = .pencil,
    titlebar_menu: bool = false,
    fallback_tabs: bool = false,
    show_rulers: bool = false,
    menu_x: f64 = 9,

    pub const rail: f64 = 82;
    pub const top: f64 = 58;
    pub const footer: f64 = 30;
    pub const ruler_left: f64 = 34;
    pub const ruler_top: f64 = 22;
    const inset: f64 = 8;
    const gap: f64 = 4;
    const group_gap: f64 = 3;
    const row_count = 9;
    const palette_cols = 8;
    const palette_rows = 2;
    const layer_row_height: f64 = 34;
    const history_row_height: f64 = 27;

    pub fn init(width: i32, height: i32, image_width: u32, image_height: u32) Layout {
        const w: f64 = @floatFromInt(width);
        const h: f64 = @floatFromInt(height);
        // Keep the central workspace larger than either side at the app's
        // minimum width; provide the full picker width when space allows.
        const right = w - std.math.clamp(w * 0.29, 220, 302);
        const iw: f64 = @floatFromInt(@max(1, image_width));
        const ih: f64 = @floatFromInt(@max(1, image_height));
        const area_w = @max(1, right - rail);
        const area_h = @max(1, h - top - footer);
        const factor = @max(0.001, @min(@max(1, area_w - 28) / iw, @max(1, area_h - 28) / ih));
        const cw = iw * factor;
        const ch = ih * factor;
        const fit: Rect = .{ .x = rail + (area_w - cw) / 2, .y = top + (area_h - ch) / 2, .w = cw, .h = ch };
        const slider_width = std.math.clamp((right - rail - 76) / 2, 64, 126);
        return .{
            .w = w,
            .h = h,
            .right = right,
            .canvas = fit,
            .fit = fit,
            .size = .{ .x = rail + 12, .y = 29, .w = slider_width, .h = 20 },
            .opacity = .{ .x = rail + 24 + slider_width, .y = 29, .w = slider_width, .h = 20 },
        };
    }

    pub fn topY(l: Layout) f64 {
        return top + if (l.fallback_tabs) ui.tab_strip.height() else @as(f64, 0);
    }

    /// Recompute canvas fitting and toolbar positions once if the fallback
    /// strip occupies the top of the client. Call before zoom and pan.
    pub fn withFallbackTabs(l: Layout) Layout {
        if (l.fallback_tabs) return l;
        var result = l;
        result.fallback_tabs = true;
        result.size.y += ui.tab_strip.height();
        result.opacity.y += ui.tab_strip.height();
        result.refit();
        return result;
    }

    /// Reserve ruler strips before zoom and pan so inspection and input see
    /// precisely the same canvas bounds as the painter.
    pub fn withRulers(l: Layout) Layout {
        if (l.show_rulers) return l;
        var result = l;
        result.show_rulers = true;
        result.refit();
        return result;
    }

    fn refit(l: *Layout) void {
        const viewport = l.canvasViewport();
        const scale = @min(@max(1, viewport.w - 28) / @max(0.001, l.fit.w), @max(1, viewport.h - 28) / @max(0.001, l.fit.h));
        const cw = l.fit.w * scale;
        const ch = l.fit.h * scale;
        l.fit = .{ .x = viewport.x + (viewport.w - cw) / 2, .y = viewport.y + (viewport.h - ch) / 2, .w = cw, .h = ch };
        l.canvas = l.fit;
    }

    pub fn canvasViewport(l: Layout) Rect {
        const x = rail + if (l.show_rulers) ruler_left else @as(f64, 0);
        const y = l.topY() + if (l.show_rulers) ruler_top else @as(f64, 0);
        return .{ .x = x, .y = y, .w = @max(0, l.right - x), .h = @max(0, l.h - y - footer) };
    }

    fn railButtonHeight(l: Layout) f64 {
        // 3px group separators and 42px for the foreground/background wells.
        const available = l.h - l.topY() - footer - 2 * inset - 42 - (row_count - 1) * gap - 3 * group_gap;
        return std.math.clamp(available / row_count, 12, 34);
    }

    pub fn toolRow(l: Layout, index: usize) Rect {
        const row = index / 2;
        const col = index % 2;
        const button_h = l.railButtonHeight();
        const button_w = (rail - 2 * inset - gap) / 2;
        const groups_before: usize = @intFromBool(row >= 1);
        const groups = groups_before + @as(usize, @intFromBool(row >= 4)) + @as(usize, @intFromBool(row >= 5));
        return .{
            .x = inset + @as(f64, @floatFromInt(col)) * (button_w + gap),
            .y = l.topY() + inset + @as(f64, @floatFromInt(row)) * (button_h + gap) + @as(f64, @floatFromInt(groups)) * group_gap,
            .w = button_w,
            .h = button_h,
        };
    }

    pub fn inspectorStrip(l: Layout) Rect {
        return .{ .x = l.right + inset, .y = l.topY() + inset, .w = l.w - l.right - 2 * inset, .h = 32 };
    }

    fn inspectorTab(l: Layout, index: usize) Rect {
        const strip = l.inspectorStrip();
        const widget = ui.layout.Widget{
            .computed_x = @floatCast(strip.x),
            .computed_y = @floatCast(strip.y),
            .computed_width = @floatCast(strip.w),
            .computed_height = @floatCast(strip.h),
            .kind = .{ .segmented = .{ .labels = &inspector_labels, .selected = 0, .on_change = noopSegment } },
        };
        const cell = ui.widgets.segmented.geometry(&widget, inspector_tabs.len).cell(index);
        return .{ .x = cell.x, .y = cell.y, .w = cell.w, .h = cell.h };
    }

    fn layerAction(l: Layout, i: usize) Rect {
        const area_w = l.w - l.right - 2 * inset;
        const w = (area_w - 3 * gap) / 4;
        return .{
            .x = l.right + inset + @as(f64, @floatFromInt(i % 4)) * (w + gap),
            .y = l.h - footer - 120 + @as(f64, @floatFromInt(i / 4)) * (30 + gap),
            .w = w,
            .h = 30,
        };
    }

    fn contextButton(l: Layout, slot: usize, wide: bool) Rect {
        const left = l.opacity.x + l.opacity.w + 8;
        const available = @max(0, @min(250, l.w - 154 - left));
        const w = (available - gap) / 2;
        return .{
            .x = left + if (wide) @as(f64, 0) else @as(f64, @floatFromInt(slot % 2)) * (w + gap),
            .y = l.topY() - top + 5 + @as(f64, @floatFromInt(slot / 2)) * 24,
            .w = if (wide) available else @max(0, w),
            .h = 22,
        };
    }

    pub fn button(l: Layout, which: Button) Rect {
        for (tool_buttons, 0..) |tool, i| if (which == tool) return l.toolRow(i);
        for (inspector_tabs, 0..) |tab, i| if (which == tab) return l.inspectorTab(i);
        return switch (which) {
            .file_menu => .{ .x = 9, .y = l.topY() - top + 11, .w = 40, .h = 36 },
            .commands => .{ .x = l.w - 146, .y = l.topY() - top + 11, .w = 36, .h = 36 },
            .undo => .{ .x = l.w - 102, .y = l.topY() - top + 11, .w = 40, .h = 36 },
            .redo => .{ .x = l.w - 54, .y = l.topY() - top + 11, .w = 40, .h = 36 },
            .foreground => .{ .x = 9, .y = l.h - footer - 35, .w = 23, .h = 23 },
            .background => .{ .x = 35, .y = l.h - footer - 29, .w = 23, .h = 23 },
            .swap_colors => .{ .x = 60, .y = l.h - footer - 29, .w = 17, .h = 23 },
            .add_layer => l.layerAction(0),
            .duplicate_layer => l.layerAction(1),
            .delete_layer => l.layerAction(2),
            .merge_layer_down => l.layerAction(3),
            .move_layer_up => l.layerAction(4),
            .move_layer_down => l.layerAction(5),
            .clear_layer => l.layerAction(6),
            .layer_visible => l.layerAction(7),
            .layer_locked => .{ .x = l.right + inset, .y = l.h - footer - 52, .w = 34, .h = 24 },
            .shape_mode => l.contextButton(0, false),
            .shape_dashed => if (l.tool == .line or l.tool == .arrow) l.contextButton(0, true) else l.contextButton(1, false),
            .shape_detail => l.contextButton(2, l.tool == .rounded_rect),
            .star_mode => l.contextButton(3, false),
            .fill_tolerance => l.contextButton(0, true),
            .fill_contiguous => l.contextButton(2, false),
            .sample_all_layers => l.contextButton(3, false),
            .brush_angle, .brush_smooth, .airbrush_density, .text_font => l.contextButton(0, true),
            .text_bold => l.contextButton(2, false),
            .text_italic => l.contextButton(3, false),
            .layer_blend => .{ .x = l.right + inset + 40, .y = l.h - footer - 52, .w = l.w - l.right - 2 * inset - 40, .h = 24 },
            .confirm_close, .cancel_close => blk: {
                const footer_layout = l.closeFooter();
                const r = footer_layout.rect(which).?;
                break :blk .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
            },
            .new_document, .open, .save_project, .save => blk: {
                const frame = l.fileMenuBox();
                const i = std.mem.indexOfScalar(Button, &file_items, which).?;
                break :blk .{ .x = frame.x + 6, .y = frame.y + 6 + @as(f64, @floatFromInt(i)) * 32, .w = frame.w - 12, .h = 32 };
            },
            else => unreachable,
        };
    }

    fn toolbarFor(l: Layout, comptime additional: anytype) []const Button {
        const menu = l.titlebar_menu or l.fallback_tabs;
        if (l.inspector == .layers) return if (menu) &(layers_controls ++ additional) else &(layers_menu_controls ++ additional);
        return if (menu) &(common_buttons ++ additional) else &(buttons ++ additional);
    }

    pub fn toolbarButtons(l: Layout) []const Button {
        return switch (l.tool) {
            .line, .arrow => l.toolbarFor([_]Button{.shape_dashed}),
            .rect, .ellipse => l.toolbarFor([_]Button{ .shape_mode, .shape_dashed }),
            .rounded_rect => l.toolbarFor([_]Button{ .shape_mode, .shape_dashed, .shape_detail }),
            .polygon => l.toolbarFor([_]Button{ .shape_mode, .shape_dashed, .shape_detail, .star_mode }),
            .fill => l.toolbarFor([_]Button{ .fill_tolerance, .fill_contiguous, .sample_all_layers }),
            .calligraphy => l.toolbarFor([_]Button{.brush_angle}),
            .brush => l.toolbarFor([_]Button{.brush_smooth}),
            .airbrush => l.toolbarFor([_]Button{.airbrush_density}),
            .text => l.toolbarFor([_]Button{ .text_font, .text_bold, .text_italic }),
            else => l.toolbarFor([_]Button{}),
        };
    }

    pub fn fileMenuBox(l: Layout) Rect {
        return .{ .x = l.menu_x, .y = if (l.titlebar_menu) 6 else if (l.fallback_tabs) ui.tab_strip.height() else 49, .w = menu_width, .h = 12 + 32 * file_items.len };
    }

    pub fn buttonAt(l: Layout, x: f64, y: f64, menu_open: bool) ?Button {
        if (menu_open) {
            for (file_items) |which| if (l.button(which).contains(x, y)) return which;
            return if (!l.titlebar_menu and !l.fallback_tabs and l.button(.file_menu).contains(x, y)) .file_menu else null;
        }
        for (l.toolbarButtons()) |which| if (l.button(which).contains(x, y)) return which;
        return null;
    }

    pub const CloseFooter = ui.widgets.dialog_footer.Footer(Button);
    pub fn closeDialog(l: Layout) ui.widgets.dialog.Confirmation {
        return ui.widgets.dialog.Confirmation.centered(@intFromFloat(l.w), @intFromFloat(l.h));
    }

    pub fn closeFooter(l: Layout) CloseFooter.Layout {
        const actions = [_]CloseFooter.Action{
            .{ .id = .cancel_close, .role = .cancel },
            .{ .id = .confirm_close, .role = .primary, .destructive = true },
        };
        return CloseFooter.layout(&actions, ui.widgets.dialog_footer.preferred, l.closeDialog().footer, ui.widgets.dialog.Confirmation.options);
    }

    pub fn closeDialogButtonAt(l: Layout, x: f64, y: f64) ?Button {
        return l.closeFooter().hit(x, y);
    }

    /// Read the exact shared titlebar geometry for fallback inspection.
    /// `first` is the shared strip's last painted first-visible index.
    pub fn tabGeometry(l: Layout, tabs: []const ui.client_tabs.Tab, selected: u32, first: usize, leading: bool) ui.widgets.title_tabs.Geometry {
        const shared = ui.widgets.title_tabs;
        var storage: [ui.tab_strip.max_tabs]shared.Tab = undefined;
        const count = @min(tabs.len, storage.len);
        for (tabs[0..count], 0..) |tab, i| storage[i] = .{
            .id = tab.id,
            .title = tab.title,
            .active = tab.id == selected,
            .attention = tab.attention,
            .attention_kind = tab.attention_kind,
            .modified = tab.modified,
            .progress = tab.progress,
        };
        return shared.geometry(@intFromFloat(@max(0, @floor(l.w))), 1, .{
            .tabs = storage[0..count],
            .first = @min(first, count -| 1),
            .controls = false,
            .leading = leading,
        });
    }

    fn pickerBox(l: Layout) Rect {
        const strip = l.inspectorStrip();
        const palette_space: f64 = 58;
        const y = strip.y + strip.h + inset;
        const h = @min(318, @max(178, l.h - footer - palette_space - inset - y));
        return .{ .x = strip.x, .y = y, .w = strip.w, .h = h };
    }

    pub fn pickerLayout(l: Layout) picker_widget.Layout {
        return picker_widget.Layout.of(l.pickerBox().pickerRect());
    }

    pub fn hexField(l: Layout) Rect {
        if (l.inspector != .color) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return Rect.fromPicker(l.pickerLayout().hex);
    }

    // Legacy RGB sliders are replaced by the full shared HSV/alpha control.
    pub fn channel(_: Layout, _: usize) Rect {
        return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    }

    pub fn swatch(l: Layout, i: usize) Rect {
        if (l.inspector != .color) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const box = l.pickerBox();
        const w = (box.w - (palette_cols - 1) * gap) / palette_cols;
        const h = @min(24, @max(0, (l.h - footer - box.y - box.h - 2 * inset - gap) / palette_rows));
        return .{
            .x = box.x + @as(f64, @floatFromInt(i % palette_cols)) * (w + gap),
            .y = box.y + box.h + inset + @as(f64, @floatFromInt(i / palette_cols)) * (h + gap),
            .w = w,
            .h = h,
        };
    }

    pub fn swatchAt(l: Layout, x: f64, y: f64) ?usize {
        for (0..swatch_count) |i| if (l.swatch(i).contains(x, y)) return i;
        return null;
    }

    pub fn layerOpacity(l: Layout) Rect {
        return .{ .x = l.right + inset + 52, .y = l.h - footer - 25, .w = l.w - l.right - 2 * inset - 52, .h = 20 };
    }

    fn rowsTop(l: Layout) f64 {
        const tab = l.inspectorStrip();
        return tab.y + tab.h + inset;
    }

    pub fn layerCapacity(l: Layout) usize {
        return @intFromFloat(@max(0, @floor((l.h - footer - 126 - l.rowsTop()) / layer_row_height)));
    }

    pub fn layerRow(l: Layout, slot: usize) Rect {
        return .{ .x = l.right + inset, .y = l.rowsTop() + @as(f64, @floatFromInt(slot)) * layer_row_height, .w = l.w - l.right - 2 * inset, .h = layer_row_height - 3 };
    }

    pub fn layerAt(l: Layout, x: f64, y: f64, count: usize) ?usize {
        if (l.inspector != .layers) return null;
        for (0..@min(count, l.layerCapacity())) |i| if (l.layerRow(i).contains(x, y)) return i;
        return null;
    }

    pub fn historyCapacity(l: Layout) usize {
        return @intFromFloat(@max(0, @floor((l.h - footer - inset - l.rowsTop()) / history_row_height)));
    }

    pub fn historyRow(l: Layout, slot: usize) Rect {
        return .{ .x = l.right + inset, .y = l.rowsTop() + @as(f64, @floatFromInt(slot)) * history_row_height, .w = l.w - l.right - 2 * inset, .h = history_row_height - 2 };
    }

    pub fn historyAt(l: Layout, x: f64, y: f64, count: usize) ?usize {
        if (l.inspector != .history) return null;
        for (0..@min(count, l.historyCapacity())) |i| if (l.historyRow(i).contains(x, y)) return i;
        return null;
    }
};
