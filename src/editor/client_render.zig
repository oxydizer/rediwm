//! Rendering: shm buffers, the frame and the client-side titlebar.

const std = @import("std");
const c = @import("c_gfx");
const shell_ui = @import("ui").cairo;
const wl = @import("wayland").client.wl;
const ui_theme = @import("ui").theme;
const button_widget = @import("ui").widgets.button;
const IconId = @import("ui").layout.IconId;
const main_mod = @import("main.zig");
const Client = main_mod.Client;
const HeaderControl = Client.HeaderControl;
const client_tabs = @import("client_tabs.zig");
const Strip = @import("ui").tab_strip;

pub fn render(self: *Client) !void {
    self.updateCursor();
    if (!self.configured or (!self.app.dirty and !self.app.caret_dirty and !self.app.glow_dirty and !self.app.reflow_dirty and !self.app.search_trace_dirty and !self.app.drawer_dirty) or self.buffers.outstanding >= 2) return;
    // Glow, drawer motion and gliding lines follow the display; the
    // caret moving with them must not make them run ahead of it.
    if (!self.app.dirty and self.frame_callback != null and (!self.app.caret_dirty or self.app.reflow_dirty or self.app.search_trace_dirty or self.app.drawer_dirty)) return;
    var full = self.app.dirty or self.app.glow_dirty or self.app.reflow_dirty or self.app.search_trace_dirty or self.app.drawer_dirty;

    const tbh = self.titlebarHeight();
    const w = self.app.w;
    const h = self.app.h + tbh;
    const buffer = (try self.buffers.acquire(w * self.scale, h * self.scale)) orelse return;

    const cr = c.cairo_create(buffer.image) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);

    c.cairo_scale(cr, @floatFromInt(self.scale), @floatFromInt(self.scale));

    // CSD owns the complete frame, including transparent rounded corners.
    // Clear recycled buffers before clipping so old edge pixels cannot linger.
    if (self.wantsCsd()) {
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        if (!self.maximized and !self.fullscreen) {
            const radius: f64 = ui_theme.global.radius_lg;
            const width: f64 = @floatFromInt(w);
            const height: f64 = @floatFromInt(h);
            shell_ui.roundedPath(cr, 0, 0, width, height, radius);
            c.cairo_clip(cr);
        }
    }

    const next = if (tbh > 0) self.renderTitlebar(cr, w, tbh) else null;
    const targets_changed = client_tabs.targetsChanged(self, if (next) |*receipt| receipt else null);
    const placement_changed = client_tabs.installPainted(self, next);
    full = full or targets_changed or placement_changed;
    if (placement_changed) {
        const state = self.app.caretState();
        self.caret_state = state;
        self.app.stepCaret(@import("ui").key_repeat.nowMs(), state.active, true, true);
    }

    c.cairo_save(cr);
    c.cairo_translate(cr, 0, @floatFromInt(tbh));
    self.app.render(cr);
    c.cairo_restore(cr);

    c.cairo_surface_flush(buffer.image);
    // Never advertise painted hit geometry for a failed Cairo frame.
    if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS or c.cairo_surface_status(buffer.image) != c.CAIRO_STATUS_SUCCESS) return error.CairoFailed;

    if (self.applied_scale != self.scale) {
        self.surface.setBufferScale(self.scale);
        self.applied_scale = self.scale;
    }
    self.xdg_surface.setWindowGeometry(0, 0, w, h);
    self.buffers.submit(buffer);
    if (self.frame_callback == null) {
        if (self.surface.frame()) |callback| {
            callback.setListener(*Client, frameDone, self);
            self.frame_callback = callback;
        } else |_| {}
    }
    self.surface.attach(buffer.wl_buffer, 0, 0);
    if (full) self.surface.damageBuffer(0, 0, w * self.scale, h * self.scale) else {
        const rect = self.app.caretDamage();
        self.surface.damageBuffer(rect.x * self.scale, (rect.y + tbh) * self.scale, rect.width * self.scale, rect.height * self.scale);
    }
    self.surface.commit();
    self.painted_geometry = .{ .w = w, .h = self.app.h, .tbh = tbh, .strip_in_titlebar = self.app.strip_in_titlebar };
    if (full) @import("client_kinetic.zig").notePainted(self);
    // The cursor rectangle is in surface coordinates, including the exact
    // header offset. Publish the new body geometry in this same turn.
    if (placement_changed) self.ime.sync(tbh);
    self.app.dirty = false;
    self.app.caret_dirty = false;
    self.app.glow_dirty = false;
    self.app.reflow_dirty = false;
    self.app.search_trace_dirty = false;
    self.app.drawer_dirty = false;
    self.app.caret_painted = self.app.caret.box;
}

fn frameDone(callback: *wl.Callback, _: wl.Callback.Event, self: *Client) void {
    callback.destroy();
    self.frame_callback = null;
}

pub fn renderTitlebar(self: *Client, cr: *c.cairo_t, w: i32, h: i32) ?Strip.Painted {
    const w_f: f64 = @floatFromInt(w);
    const h_f: f64 = @floatFromInt(h);

    shell_ui.setSource(cr, ui_theme.global.window_bg);
    c.cairo_rectangle(cr, 0, 0, w_f, h_f);
    c.cairo_fill(cr);

    shell_ui.setSource(cr, ui_theme.global.app_divider);
    c.cairo_set_line_width(cr, 1);
    c.cairo_move_to(cr, 0, h_f - 0.5);
    c.cairo_line_to(cr, w_f, h_f - 0.5);
    c.cairo_stroke(cr);

    const receipt = client_tabs.paintLocal(self, cr);
    // Only a successfully rendered strip replaces the fallback title.
    if (receipt == null) {
        const minimize_rect = self.headerButton(.minimize);
        if (shell_ui.Layer.begin(cr, .{ .x = 16, .y = @floatCast((h_f - 20) / 2), .w = 20, .h = 20 })) |layer_value| {
            var layer = layer_value;
            layer.renderer.drawIcon(0, 0, 20, 20, .{ .id = .edit, .color = ui_theme.global.window_fg });
            layer.finish();
        }
        const title = std.mem.span(self.app.getTitle());
        const title_size = ui_theme.global.title_size;
        const metrics = shell_ui.fontMetrics(cr, title_size);
        shell_ui.setSource(cr, ui_theme.global.window_fg);
        c.cairo_save(cr);
        c.cairo_rectangle(cr, 46, 0, @max(0, minimize_rect.x - 54), h_f);
        c.cairo_clip(cr);
        shell_ui.drawText(cr, title, 46, (h_f + metrics.ascent - metrics.descent) / 2, title_size, true);
        c.cairo_restore(cr);
    }

    inline for (.{ HeaderControl.minimize, HeaderControl.maximize, HeaderControl.close }) |control| {
        const area = self.headerButton(control);
        if (shell_ui.Layer.begin(cr, area)) |layer_value| {
            var layer = layer_value;
            layer.renderer.palette = ui_theme.shellPalette();
            button_widget.paint(&layer.renderer, layer.local(), .{
                .label = if (control == .menu) @import("i18n").tr("Menu") else "",
                .icon = switch (control) {
                    .menu => IconId.more,
                    .minimize => IconId.minimize,
                    .maximize => IconId.maximize,
                    .close => IconId.close,
                },
                .variant = if (control == .close) .chrome else .ghost,
                .size = .sm,
                .icon_scale = if (control == .menu) 1.25 else 0.5,
            }, .{
                .pointer = if (self.overHeaderButton(control)) .hover else .idle,
                .selected = control == .menu and self.app.menu_open,
            });
            layer.finish();
        }
    }
    return receipt;
}
