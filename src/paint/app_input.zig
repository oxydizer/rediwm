//! Semantic pointer and key dispatch for Paint. The view supplies the layout;
//! this module never computes a second control layout.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const App = @import("app.zig").App;
const view = @import("view.zig");
const raster = @import("raster_tools.zig");
const actions = @import("actions.zig");
const HexEdit = @import("hex.zig").HexEdit;
const resize_dialog = @import("resize_dialog.zig");
const export_dialog = @import("export_dialog.zig");
const rename_dialog = @import("rename_dialog.zig");

pub fn cursorName(self: *App) [*:0]const u8 {
    const l = self.geometry();
    if (self.rename_state != null) return switch (rename_dialog.Geometry.init(self.w, self.h).hit(self.x, self.y) orelse return "default") {
        .name => "text",
        else => "pointer",
    };
    if (self.export_state != null) return if (export_dialog.Geometry.init(self.w, self.h).hit(self.x, self.y) != null) "pointer" else "default";
    if (self.resize_state != null) return switch (resize_dialog.Geometry.init(self.w, self.h).hit(self.x, self.y) orelse return "default") {
        .width, .height => "text",
        else => "pointer",
    };
    if (self.palette.visible) return switch (self.palette.hit(self.palette.layout(self.w, self.h), self.x, self.y)) {
        .query => "text",
        .clear, .close, .command => "pointer",
        else => "default",
    };
    if (self.close_confirmation != null) return if (l.closeDialogButtonAt(self.x, self.y) != null) "pointer" else "default";
    if (self.file_menu != null) return if (l.buttonAt(self.x, self.y, true) != null) "pointer" else "default";
    if (self.inspector == .color and l.hexField().contains(self.x, self.y)) return "text";
    if (l.canvasViewport().contains(self.x, self.y) and l.canvas.contains(self.x, self.y)) {
        return if (self.tool == .pan) "grab" else if (self.tool == .text) "text" else "crosshair";
    }
    if (l.buttonAt(self.x, self.y, false) != null or l.swatchAt(self.x, self.y) != null or
        l.size.contains(self.x, self.y) or l.opacity.contains(self.x, self.y)) return "pointer";
    return "default";
}

pub fn canvasPoint(self: *const App, rect: view.Rect) raster.Point {
    // Input and layout use the same logical box, independent of the output scale.
    const w: f64 = @floatFromInt(self.canvas.width);
    const h: f64 = @floatFromInt(self.canvas.height);
    var point: raster.Point = .{
        .x = @intFromFloat(@floor(std.math.clamp((self.x - rect.x) * w / rect.w, -w, 2 * w))),
        .y = @intFromFloat(@floor(std.math.clamp((self.y - rect.y) * h / rect.h, -h, 2 * h))),
    };
    if (self.snap_to_grid and self.tool != .picker and self.tool != .pan and self.tool != .zoom) {
        const spacing: i32 = @intCast(@max(1, self.grid_spacing));
        point.x = @divFloor(point.x + @divTrunc(spacing, 2), spacing) * spacing;
        point.y = @divFloor(point.y + @divTrunc(spacing, 2), spacing) * spacing;
    }
    return point;
}

pub fn handleMotion(self: *App, x: f64, y: f64) void {
    self.x = x;
    self.y = y;
    const l = self.geometry();
    if (l.fallback_tabs) {
        var storage: [kit.ui.tab_strip.max_tabs]kit.ui.client_tabs.Tab = undefined;
        _ = self.fallback_strip.motion(l.w, self.stripTabs(&storage), self.documents.active, if (y >= 0 and y < kit.ui.tab_strip.height()) .{ x, y } else null);
    }
    if (self.export_state) |*state| {
        state.motion(export_dialog.Geometry.init(self.w, self.h), self.x, self.y);
        self.dirty = true;
        return;
    }
    if (self.close_confirmation != null or self.resize_state != null or self.rename_state != null or self.palette.visible) {
        self.dirty = true;
        return;
    }
    if (self.file_menu != null) {
        if (l.buttonAt(x, y, true)) |item| {
            if (item != .file_menu) self.file_menu = item;
        }
    } else self.updateDrag(l);
    self.dirty = true;
}

pub fn updateDrag(self: *App, l: view.Layout) void {
    switch (self.drag) {
        .none => {},
        .stroke => {
            const point = self.canvasPoint(l.canvas);
            const stroke_point = if (self.tool == .brush and self.smooth_brush)
                raster.Point{
                    .x = @divTrunc(self.last_brush_point.x + point.x, 2),
                    .y = @divTrunc(self.last_brush_point.y + point.y, 2),
                }
            else
                point;
            self.canvas.extendStroke(stroke_point.x, stroke_point.y);
            self.last_brush_point = point;
        },
        .specialty => self.extendSpecialty(self.canvasPoint(l.canvas)),
        .shape => self.updateShape(self.canvasPoint(l.canvas)),
        .select => self.updateSelection(self.canvasPoint(l.canvas)),
        .move_selection => self.updateSelectionMove(self.canvasPoint(l.canvas)),
        .size => if (self.tool == .text) {
            self.text_size = view.sliderValue(l.size, self.x, 8, 128);
        } else {
            self.canvas.brush_size = view.sliderValue(l.size, self.x, 1, 64);
        },
        .opacity => self.canvas.brush_opacity = view.sliderValue(l.opacity, self.x, 0, 255),
        .color_picker => {
            if (self.color_picker.drag(l.pickerLayout(), @floatCast(self.x), @floatCast(self.y)))
                self.setColor(view.fromColor(self.color_picker.color()));
        },
        .layer_opacity => self.previewLayerOpacity(view.sliderValue(l.layerOpacity(), self.x, 0, 255)),
        .pan => {
            const doc = self.documents.activeDocument();
            doc.pan_x += self.x - self.pan_last_x;
            doc.pan_y += self.y - self.pan_last_y;
            self.pan_last_x = self.x;
            self.pan_last_y = self.y;
        },
    }
}

pub fn releasePointer(self: *App, l: view.Layout, button_at_pointer: ?view.Button) void {
    switch (self.drag) {
        .stroke => {
            if (self.tool == .brush and self.smooth_brush) self.canvas.extendStroke(self.last_brush_point.x, self.last_brush_point.y);
            self.canvas.endStroke();
            self.syncDocument();
        },
        .specialty => self.finishSpecialty(),
        .shape => self.commitShape(),
        .move_selection => self.commitSelectionMove(),
        .color_picker => {
            self.color_picker.release();
            self.rememberColor();
        },
        .layer_opacity => {
            self.layerOpacity(view.sliderValue(l.layerOpacity(), self.x, 0, 255));
            self.pending_layer_opacity = null;
            self.clearPreview();
        },
        .select => if (self.selection) |selection| {
            if (selection.w == 0 or selection.h == 0) self.selection = null;
        },
        else => {},
    }
    self.drag = .none;
    if (self.pressed) |button| {
        if (button_at_pointer == button) self.activate(button);
    }
    self.pressed = null;
}

pub fn handleButton(self: *App, code: u32, down: bool) void {
    if (code != 0x110 and code != 0x111) return;
    const l = self.geometry();
    if (code == 0x111) {
        if (down) {
            if (self.drag != .none or self.palette.visible or self.chooser != null or
                self.close_confirmation != null or self.resize_state != null or self.export_state != null or
                self.rename_state != null or self.file_menu != null or
                !l.canvasViewport().contains(self.x, self.y) or !l.canvas.contains(self.x, self.y)) return;
            switch (self.tool) {
                .pencil, .brush, .calligraphy, .airbrush, .eraser, .fill, .line, .arrow, .rect, .rounded_rect, .ellipse, .polygon => {},
                else => return,
            }
            self.secondary_stroke = true;
        } else if (!self.secondary_stroke) return;
    } else if (self.secondary_stroke) return;
    defer if (code == 0x111 and !down) {
        self.secondary_stroke = false;
    };
    self.dirty = true;
    if (self.rename_state) |*state| {
        const result = state.pointer(rename_dialog.Geometry.init(self.w, self.h), self.x, self.y, down);
        self.renameAction(result);
        return;
    }
    if (self.export_state) |*state| {
        const result = state.pointer(export_dialog.Geometry.init(self.w, self.h), self.x, self.y, down);
        self.exportAction(result);
        return;
    }
    if (self.resize_state) |*state| {
        const result = state.pointer(resize_dialog.Geometry.init(self.w, self.h), self.x, self.y, down);
        self.resizeAction(result);
        return;
    }
    if (self.palette.visible) {
        const palette_box = self.palette.layout(self.w, self.h);
        if (down) {
            self.palette_pressed = self.palette.hit(palette_box, self.x, self.y);
        } else if (self.palette_pressed) |pressed| {
            const hit = self.palette.hit(palette_box, self.x, self.y);
            if (std.meta.eql(pressed, hit))
                self.paletteAction(self.palette.click(palette_box, self.x, self.y));
            self.palette_pressed = null;
        }
        return;
    }
    const button_at_pointer = if (self.close_confirmation != null)
        l.closeDialogButtonAt(self.x, self.y)
    else
        l.buttonAt(self.x, self.y, self.file_menu != null);
    if (!down) {
        self.releasePointer(l, button_at_pointer);
        return;
    }
    if (self.chooser != null) return;
    if (self.text_point != null and self.close_confirmation == null) {
        const editing_option = if (button_at_pointer) |button|
            button == .text_font or button == .text_bold or button == .text_italic
        else
            l.size.contains(self.x, self.y) or l.opacity.contains(self.x, self.y);
        if (!editing_option) self.commitText();
    }
    if (self.close_confirmation != null) {
        self.pressed = button_at_pointer;
        return;
    }
    if (self.file_menu != null and button_at_pointer == null) {
        self.file_menu = null;
        self.pressed = null;
        return;
    }
    if (l.fallback_tabs and self.y >= 0 and self.y < kit.ui.tab_strip.height()) {
        var storage: [kit.ui.tab_strip.max_tabs]kit.ui.client_tabs.Tab = undefined;
        self.tabAction(self.fallback_strip.press(l.w, self.stripTabs(&storage), self.documents.active, self.x, self.y));
        return;
    }
    if (self.file_menu == null and self.inspector == .color and l.hexField().contains(self.x, self.y)) {
        var edit: HexEdit = .{};
        const color = self.activeColor();
        const initial = if (color >> 24 == 255)
            std.fmt.bufPrint(&edit.bytes, "#{X:0>6}", .{color & 0xffffff}) catch unreachable
        else
            std.fmt.bufPrint(&edit.bytes, "#{X:0>8}", .{(color << 8) | (color >> 24)}) catch unreachable;
        edit.len = initial.len;
        edit.cursor = initial.len;
        self.hex_edit = edit;
        self.pressed = null;
        return;
    }
    self.hex_edit = null;
    self.picker_focused = false;
    if (button_at_pointer) |button| {
        if (!view.buttonEnabled(self, button)) return;
        self.pressed = button;
        return;
    }
    if (self.inspector == .color) {
        if (l.swatchAt(self.x, self.y)) |i| {
            self.setColor(view.swatches[i]);
            return;
        }
        const picker_layout = l.pickerLayout();
        if (picker_layout.partAt(@floatCast(self.x), @floatCast(self.y), self.recent_colors.len) != null) {
            self.picker_focused = true;
            if (self.color_picker.press(picker_layout, @floatCast(self.x), @floatCast(self.y), &self.recent_colors))
                self.setColor(view.fromColor(self.color_picker.color()));
            if (self.color_picker.dragging != null) self.drag = .color_picker;
            return;
        }
    } else if (self.inspector == .layers) {
        if (l.layerAt(self.x, self.y, self.canvas.layers.items.len -| self.layer_scroll)) |slot| {
            self.selectLayer(slot);
            return;
        }
        if (l.layerOpacity().contains(self.x, self.y)) {
            self.drag = .layer_opacity;
            self.previewLayerOpacity(view.sliderValue(l.layerOpacity(), self.x, 0, 255));
            return;
        }
    } else if (self.inspector == .history) {
        if (l.historyAt(self.x, self.y, self.canvas.historyCount() + self.canvas.redoCount() + 1 -| self.history_scroll)) |slot| {
            self.historySelect(slot);
            return;
        }
    }
    if (l.size.contains(self.x, self.y)) {
        self.drag = .size;
    } else if (l.opacity.contains(self.x, self.y)) {
        self.drag = .opacity;
    } else if (l.canvasViewport().contains(self.x, self.y) and l.canvas.contains(self.x, self.y)) {
        const point = self.canvasPoint(l.canvas);
        switch (self.tool) {
            .picker => {
                if (self.canvas.sample(point.x, point.y)) |color| self.setColor(actions.straight(color));
                self.tool = .pencil;
            },
            .calligraphy, .airbrush => self.beginSpecialty(point),
            .pencil, .brush, .eraser => {
                const saved_size = self.canvas.brush_size;
                if (self.tool == .pencil) self.canvas.brush_size = 1;
                defer self.canvas.brush_size = saved_size;
                self.canvas.beginStrokeRgba(point.x, point.y, if (self.tool == .eraser) .eraser else .pencil, self.paintColor()) catch {
                    self.setStatus("Select an editable layer", .{});
                    return;
                };
                self.last_brush_point = point;
                self.drag = .stroke;
            },
            .fill => self.fillAt(point),
            .select => {
                if (!self.beginSelectionMove(point)) {
                    self.shape_origin = point;
                    self.updateSelection(point);
                    self.drag = .select;
                }
            },
            .pan => {
                self.pan_last_x = self.x;
                self.pan_last_y = self.y;
                self.drag = .pan;
            },
            .zoom => self.zoomAt(if (self.shift) 0.8 else 1.25, self.x, self.y),
            .text => {
                self.commitText();
                self.text_point = point;
                self.text_len = 0;
                self.setStatus("Type text; Enter applies, Escape cancels", .{});
            },
            .line, .arrow, .rect, .rounded_rect, .ellipse, .polygon => self.beginShape(point),
        }
        return;
    }
    self.updateDrag(l);
}

pub fn handleAxis(self: *App, dx: f64, dy: f64) void {
    const l = self.geometry();
    if (self.rename_state != null or self.export_state != null or self.resize_state != null or self.close_confirmation != null or self.file_menu != null or self.drag != .none) return;
    if (self.palette.visible) {
        self.palette.wheel(self.palette.layout(self.w, self.h), if (dy > 0) 1 else if (dy < 0) -1 else 0);
        self.dirty = true;
        return;
    }
    if (l.fallback_tabs and self.y < kit.ui.tab_strip.height()) {
        var storage: [kit.ui.tab_strip.max_tabs]kit.ui.client_tabs.Tab = undefined;
        self.tabAction(self.fallback_strip.scroll(l.w, self.stripTabs(&storage), self.documents.active, dy));
        return;
    }
    if (self.x >= l.right and dy != 0) {
        if (self.inspector == .layers) self.layer_scroll = if (dy > 0) @min(self.canvas.layers.items.len -| 1, self.layer_scroll + 1) else self.layer_scroll -| 1;
        if (self.inspector == .history) self.history_scroll = if (dy > 0) @min(self.canvas.historyCount() + self.canvas.redoCount(), self.history_scroll + 1) else self.history_scroll -| 1;
    } else if (l.canvasViewport().contains(self.x, self.y)) {
        if (self.ctrl and dy != 0) self.zoomAt(if (dy < 0) 1.25 else 0.8, self.x, self.y) else {
            const doc = self.documents.activeDocument();
            doc.pan_x -= dx;
            doc.pan_y -= dy;
        }
    }
    self.dirty = true;
}

pub fn activate(self: *App, button: view.Button) void {
    if (view.toolOf(button)) |tool| {
        self.commitText();
        self.tool = tool;
        self.dirty = true;
        return;
    }
    switch (button) {
        .file_menu => if (self.chooser == null) {
            if (!self.titlebar_menu and self.native_tabs) self.menu_anchor_x = 9;
            self.file_menu = if (self.file_menu == null) .open else null;
        },
        .undo => {
            _ = self.canvas.undo();
            self.syncDocument();
        },
        .redo => {
            _ = self.canvas.redo();
            self.syncDocument();
        },
        .open => self.choose(.open),
        .save => self.openExport(),
        .save_project => self.choose(.save_project),
        .new_document => self.newDocument(),
        .commands => self.openPalette(),
        .color_tab => self.inspector = .color,
        .layers_tab => self.inspector = .layers,
        .history_tab => self.inspector = .history,
        .foreground => self.chooseColorSlot(.foreground),
        .background => self.chooseColorSlot(.background),
        .swap_colors => {
            std.mem.swap(u32, &self.color, &self.background_color);
            self.chooseColorSlot(self.color_slot);
        },
        .shape_mode => self.shape_mode = switch (self.shape_mode) {
            .stroke => .fill,
            .fill => .both,
            .both => .stroke,
        },
        .shape_dashed => self.shape_dashed = !self.shape_dashed,
        .shape_detail => if (self.tool == .rounded_rect) {
            self.corner_radius = if (self.corner_radius >= 32) 4 else self.corner_radius + 4;
        } else {
            self.polygon_sides = if (self.polygon_sides >= 12) 3 else self.polygon_sides + 1;
        },
        .star_mode => self.star_mode = !self.star_mode,
        .fill_tolerance => self.fill_tolerance = if (self.fill_tolerance >= 100) 0 else self.fill_tolerance + 10,
        .fill_contiguous => self.fill_contiguous = !self.fill_contiguous,
        .sample_all_layers => self.sample_all_layers = !self.sample_all_layers,
        .brush_angle => self.brush_angle = @mod(self.brush_angle + 15, 180),
        .brush_smooth => self.smooth_brush = !self.smooth_brush,
        .airbrush_density => self.airbrush_density = if (self.airbrush_density >= 100) 10 else @min(100, self.airbrush_density + 15),
        .text_font => self.text_mono = !self.text_mono,
        .text_bold => self.text_bold = !self.text_bold,
        .text_italic => self.text_italic = !self.text_italic,
        .confirm_close => self.confirmClose(true),
        .cancel_close => self.confirmClose(false),
        .add_layer, .duplicate_layer, .delete_layer, .move_layer_up, .move_layer_down, .merge_layer_down, .clear_layer, .layer_visible, .layer_locked, .layer_blend => self.layerAction(button),
        else => {},
    }
    self.dirty = true;
}

pub fn menuStep(self: *App, current: view.Button, backwards: bool) void {
    for (view.file_items, 0..) |item, i| if (item == current) {
        const index = if (backwards) (i + view.file_items.len - 1) % view.file_items.len else (i + 1) % view.file_items.len;
        self.file_menu = view.file_items[index];
        return;
    };
}

pub fn handleKey(self: *App, symbol: u32, utf8: []const u8) void {
    if (!self.focused or self.alt or self.drag != .none) return;
    if (self.close_confirmation != null) {
        switch (symbol) {
            c.XKB_KEY_Escape => self.confirmClose(false),
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Left, c.XKB_KEY_Right => {
                self.close_focus_confirm = !self.close_focus_confirm;
                self.dirty = true;
            },
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => self.confirmClose(self.close_focus_confirm),
            else => {},
        }
        return;
    }
    if (self.chooser != null) return;
    if (self.rename_state) |*state| {
        if (self.ctrl and (symbol == c.XKB_KEY_v or symbol == c.XKB_KEY_V)) {
            self.paste_requested = true;
        } else self.renameAction(state.key(symbol, utf8, self.ctrl, self.shift));
        self.dirty = true;
        return;
    }
    if (self.export_state) |*state| {
        self.exportAction(state.key(symbol, utf8, self.ctrl, self.shift));
        self.dirty = true;
        return;
    }
    if (self.resize_state) |*state| {
        if (self.ctrl and (symbol == c.XKB_KEY_v or symbol == c.XKB_KEY_V)) {
            self.paste_requested = true;
        } else {
            const result = state.key(symbol, utf8, self.ctrl, self.shift);
            self.resizeAction(result);
        }
        self.dirty = true;
        return;
    }
    if (self.palette.visible) {
        self.paletteKey(symbol, utf8);
        return;
    }
    if (self.text_point != null) {
        self.handleTextKey(symbol, utf8);
        return;
    }
    if (self.hex_edit != null) {
        self.handleHexKey(symbol, utf8);
        return;
    }
    if (self.file_menu) |selected| {
        self.dirty = true;
        switch (symbol) {
            c.XKB_KEY_Escape, c.XKB_KEY_F10 => self.file_menu = null,
            c.XKB_KEY_Up => self.menuStep(selected, true),
            c.XKB_KEY_Down, c.XKB_KEY_Tab => self.menuStep(selected, false),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => self.activate(selected),
            else => {},
        }
        if (!self.ctrl or symbol == c.XKB_KEY_F10) return;
    }
    if (symbol == c.XKB_KEY_F10) {
        self.activate(.file_menu);
        return;
    }
    if (self.ctrl) {
        switch (symbol) {
            c.XKB_KEY_z, c.XKB_KEY_Z => self.activate(if (self.shift) .redo else .undo),
            c.XKB_KEY_y, c.XKB_KEY_Y => self.activate(.redo),
            c.XKB_KEY_o, c.XKB_KEY_O => self.activate(.open),
            c.XKB_KEY_n, c.XKB_KEY_N => self.newDocument(),
            c.XKB_KEY_k, c.XKB_KEY_K => self.openPalette(),
            c.XKB_KEY_a, c.XKB_KEY_A => self.selectAll(),
            c.XKB_KEY_d, c.XKB_KEY_D => {
                self.selection = null;
                self.dirty = true;
            },
            c.XKB_KEY_r, c.XKB_KEY_R => self.openResize(),
            c.XKB_KEY_s, c.XKB_KEY_S => self.activate(.save_project),
            c.XKB_KEY_e, c.XKB_KEY_E => if (self.shift and self.chooser == null) {
                self.save();
                self.dirty = true;
            } else self.activate(.save),
            c.XKB_KEY_q, c.XKB_KEY_Q => self.requestClose(),
            c.XKB_KEY_w, c.XKB_KEY_W => self.closeDocument(self.documents.active, false),
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => self.cycleDocument(self.shift),
            c.XKB_KEY_c, c.XKB_KEY_C => self.copySelection(false),
            c.XKB_KEY_x, c.XKB_KEY_X => self.copySelection(true),
            c.XKB_KEY_v, c.XKB_KEY_V => self.pasteSelection(),
            c.XKB_KEY_plus, c.XKB_KEY_equal => self.zoomBy(1.25),
            c.XKB_KEY_minus => self.zoomBy(0.8),
            c.XKB_KEY_0 => self.resetView(),
            else => {},
        }
        return;
    }
    if (self.picker_focused) {
        const key: ?view.Picker.Key = switch (symbol) {
            c.XKB_KEY_Left => .left,
            c.XKB_KEY_Right => .right,
            c.XKB_KEY_Up => .up,
            c.XKB_KEY_Down => .down,
            c.XKB_KEY_Tab => if (self.shift) .back_tab else .tab,
            c.XKB_KEY_ISO_Left_Tab => .back_tab,
            else => null,
        };
        if (key) |value| {
            if (self.color_picker.key(value, self.shift)) self.setColor(view.fromColor(self.color_picker.color()));
            self.dirty = true;
            return;
        }
    }
    switch (symbol) {
        c.XKB_KEY_m, c.XKB_KEY_M => self.activate(.select),
        c.XKB_KEY_h, c.XKB_KEY_H => self.activate(.pan),
        c.XKB_KEY_p, c.XKB_KEY_P => self.activate(.pencil),
        c.XKB_KEY_b, c.XKB_KEY_B => self.activate(.brush),
        c.XKB_KEY_c, c.XKB_KEY_C => self.activate(.calligraphy),
        c.XKB_KEY_s, c.XKB_KEY_S => self.activate(.airbrush),
        c.XKB_KEY_e, c.XKB_KEY_E => self.activate(.eraser),
        c.XKB_KEY_g, c.XKB_KEY_G => self.activate(.fill),
        c.XKB_KEY_i, c.XKB_KEY_I => self.activate(.picker),
        c.XKB_KEY_t, c.XKB_KEY_T => self.activate(.text),
        c.XKB_KEY_l, c.XKB_KEY_L => self.activate(.line),
        c.XKB_KEY_a, c.XKB_KEY_A => self.activate(.arrow),
        c.XKB_KEY_r, c.XKB_KEY_R => self.activate(.rect),
        c.XKB_KEY_u, c.XKB_KEY_U => self.activate(.rounded_rect),
        c.XKB_KEY_o, c.XKB_KEY_O => self.activate(.ellipse),
        c.XKB_KEY_y, c.XKB_KEY_Y => self.activate(.polygon),
        c.XKB_KEY_z, c.XKB_KEY_Z => self.activate(.zoom),
        c.XKB_KEY_x, c.XKB_KEY_X => self.activate(.swap_colors),
        c.XKB_KEY_Escape => {
            self.selection = null;
            self.picker_focused = false;
        },
        c.XKB_KEY_Delete => self.eraseSelection(),
        else => {},
    }
    self.dirty = true;
}

pub fn handleHexKey(self: *App, symbol: u32, utf8: []const u8) void {
    const edit = if (self.hex_edit) |*value| value else return;
    self.dirty = true;
    if (self.ctrl) {
        switch (symbol) {
            c.XKB_KEY_a, c.XKB_KEY_A => edit.select_all = true,
            c.XKB_KEY_v, c.XKB_KEY_V => self.paste_requested = true,
            else => {},
        }
        return;
    }
    switch (symbol) {
        c.XKB_KEY_Escape => self.hex_edit = null,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            const color = edit.color() catch {
                edit.invalid = true;
                return;
            };
            self.setColor(color);
            self.hex_edit = null;
        },
        c.XKB_KEY_BackSpace, c.XKB_KEY_Delete => {
            if (edit.select_all) {
                edit.len = 0;
                edit.cursor = 0;
            } else if (symbol == c.XKB_KEY_BackSpace and edit.cursor > 0) {
                edit.cursor -= 1;
                edit.erase(edit.cursor);
            } else if (symbol == c.XKB_KEY_Delete) edit.erase(edit.cursor);
            edit.select_all = false;
            edit.invalid = false;
        },
        c.XKB_KEY_Left, c.XKB_KEY_Home => {
            edit.cursor = if (edit.select_all or symbol == c.XKB_KEY_Home) 0 else edit.cursor -| 1;
            edit.select_all = false;
        },
        c.XKB_KEY_Right, c.XKB_KEY_End => {
            edit.cursor = if (edit.select_all or symbol == c.XKB_KEY_End) edit.len else @min(edit.len, edit.cursor + 1);
            edit.select_all = false;
        },
        else => edit.insert(utf8),
    }
}

pub fn clipboardText(_: *App) []const u8 {
    return "";
}

pub fn pasteText(self: *App, text: []const u8) void {
    if (self.rename_state) |*state| {
        state.paste(text);
        self.dirty = true;
        return;
    }
    if (self.resize_state) |*state| {
        state.paste(text);
        self.dirty = true;
        return;
    }
    if (self.palette.visible) {
        self.palette.insert(text);
        self.dirty = true;
        return;
    }
    if (self.hex_edit) |*edit| {
        edit.insert(std.mem.trim(u8, text, " \t\r\n"));
        self.dirty = true;
    }
}

pub fn keyRepeats(_: *App, _: u32, _: []const u8) bool {
    return false;
}

pub const inspectionSnapshot = @import("app_inspection.zig").snapshot;
