//! Retained taskbar painting and per-chip damage.

const std = @import("std");
const ui = @import("ui");
const c = @import("c");
const metrics = @import("metrics.zig");
const shape = @import("shape.zig");
const clock = @import("clock.zig");
const BatteryDecoration = @import("native_battery_decoration.zig");
const raster = @import("raster.zig");
const types = @import("types.zig");
const chip_text = @import("chip_text.zig");
const chip_button = @import("chip_button.zig");
const classify = @import("classify.zig");
const Color = types.Color;
const Taskbar = @import("../Taskbar.zig");
const a = std.heap.c_allocator;
const icons = @import("../icon_service.zig");
const start_button = @import("start_button.zig");
const Bar = @import("native.zig");
const start_id = Bar.start_id;
const capture_id = Bar.capture_id;
const notice_id = Bar.notice_id;
const power_id = Bar.power_id;
const clock_id = Bar.clock_id;
const volume_id = Bar.volume_id;
const capture_folder_id = Bar.capture_folder_id;
const capture_dismiss_id = Bar.capture_dismiss_id;
const battery_id = Bar.battery_id;
const wifi_id = Bar.wifi_id;
const wired_id = Bar.wired_id;
const source_id = Bar.source_id;
const transfer_id = Bar.transfer_id;
const workspace_id = Bar.workspace_id;
const Box = Bar.Box;
const Chip = Bar.Chip;

pub fn drawChip(self: *Bar, chip: Chip, pixels: []u32) !void {
    return drawChipAtScale(self, chip, pixels, self.box.width, self.box.height, 1);
}

fn scaledEdge(logical: i32, scale: f32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(logical)) * scale));
}

fn iconSize(logical: i32, scale: f32) i32 {
    return @max(1, scaledEdge(logical, scale));
}

fn drawChipAtScale(self: *Bar, chip: Chip, pixels: []u32, width: i32, height: i32, scale: f32) !void {
    const box = chip.box;
    if (box.width < 1 or box.height < 1) return;
    const x0 = scaledEdge(box.x, scale);
    const y0 = scaledEdge(box.y, scale);
    // Use shared edges so adjacent logical boxes do not overlap or leave
    // gaps when their extents are rounded to device pixels.
    const w = scaledEdge(box.x + box.width, scale) - x0;
    const h = scaledEdge(box.y + box.height, scale) - y0;
    if (w <= 0 or h <= 0) return;
    const count = try std.math.mul(usize, @intCast(w), @intCast(h));
    try self.scratch.resize(a, count);
    const active = chip.active and !chip.minimized;
    const kind = classify.classifyText(chip.app_id, chip.title);
    const chip_paint = types.ChipPaint{
        .width = @floatFromInt(box.width),
        .kind = kind,
        .icon = self.lookup(@import("../server/icons.zig").iconNameForEntries(self.catalog, chip.app_id), iconSize(metrics.tileSize(), scale)),
        .x = 0,
        .bar_height = box.height,
        .palette = chip_button.palette(),
        .sample = .{ .active = active, .attention = false, .hover = if (self.hover == chip.id) 1 else 0, .press = if (self.pressed == chip.id) 1 else 0 },
        .icons_only = self.icons_only or box.width < metrics.chipSize(),
    };
    const layer = self.scratch.items;
    raster.paintChip(&chip_paint, layer, w, h, 0, 0, scale);
    if (chip_paint.icon == null and (kind == .other or kind == .terminal)) {
        var storage: [4]u8 = undefined;
        const label = if (kind == .terminal) ">_" else classify.monogram(chip.app_id, chip.title, &storage);
        chip_text.drawMonogram(layer, w, h, @intFromFloat(@round(chip_paint.tileX())), @divTrunc(box.height - metrics.tileSize(), 2), label, scale);
    }
    if (!chip_paint.icons_only) if (chip_text.chipTitleRect(0, box.height, chip_paint.width, 0, 0)) |rect| {
        const color = if (chip.minimized) Color.clock_date() else Color.chip_title_idle();
        chip_text.drawChipTitle(layer, w, h, rect, chip.title, color, scale);
    };
    for (layer, 0..) |pixel, index| {
        const x = x0 + @mod(@as(i32, @intCast(index)), w);
        const y = y0 + @divTrunc(@as(i32, @intCast(index)), w);
        if (x < 0 or y < 0 or x >= width or y >= height or pixel == 0) continue;
        const at = @as(usize, @intCast(y)) * @as(usize, @intCast(width)) + @as(usize, @intCast(x));
        pixels[at] = Color.fromPremultiplied(pixel).over(Color.fromPremultiplied(pixels[at])).argb();
    }
}

// Sample the expensive device-density foreground
// SDFs and icon only where they can contribute (including feather and the
// open indicator). Keep the straight-alpha blend even for transparent
// samples, so the resulting pixel quantization agrees with the full paint.
pub const StripPaint = struct {
    look: shape.Look,
    tint: ?f32 = null,
    start: Box,
    logo: ?icons.Entry,
    sample: start_button.Paint,
    capture: Box,
    capture_hover: f32,
    capture_press: f32,

    pub fn render(self: StripPaint, pixels: []u32, width: i32, height: i32, comptime clip: bool) void {
        self.renderAtScale(pixels, width, height, 1, clip);
    }

    pub fn renderAtScale(self: StripPaint, pixels: []u32, width: i32, height: i32, scale: f32, comptime clip: bool) void {
        var fill = Color.bar_fill();
        if (self.tint) |tint| fill.a = tint;
        const outline = Color.outline();
        const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
        const button_size = metrics.buttonSize();
        const start_x: f32 = @floatFromInt(self.start.x);
        const start_y: f32 = @floatFromInt(self.start.y);
        const start_right = start_x + @as(f32, @floatFromInt(button_size));
        const start_top = start_y + start_button.top(self.start.height, button_size);
        const start_bottom = start_y + start_button.paintBottom(self.start.height, button_size);
        const capture_x: f32 = @floatFromInt(self.capture.x);
        const capture_y: f32 = @floatFromInt(self.capture.y);
        const capture_width: f32 = @floatFromInt(self.capture.width);
        const capture_top = capture_y + @as(f32, @floatFromInt(@divTrunc(self.capture.height - metrics.trayHit(), 2)));
        const capture_bottom = capture_top + @as(f32, @floatFromInt(metrics.trayHit()));
        const stride: usize = @intCast(width);
        for (0..@as(usize, @intCast(height))) |dy| {
            const py = (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
            const start_row = !clip or (py >= start_top - 1 and py <= start_bottom + 1);
            const capture_row = !clip or (py >= capture_top - 1 and py <= capture_bottom + 1);
            for (pixels[dy * stride ..][0..stride], 0..) |*pixel, dx| {
                const px = (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
                var color = shape.background(Color, self.look, px, py, scale, fill, outline);
                if (self.start.width > 0) {
                    const foreground = if (start_row and (!clip or (px >= start_x - 1 and px <= start_right + 1)))
                        raster.paintStartPixel(self.start.x, self.logo, self.sample, self.start.height, px, py - start_y, scale, .all)
                    else
                        transparent;
                    color = foreground.over(color);
                }
                if (self.capture.width > 0) {
                    // A pressed capture button shrinks about its center; the
                    // unpressed bounds still contain the full painted button.
                    const foreground = if (capture_row and (!clip or (px >= capture_x - 1 and px <= capture_x + capture_width + 1)))
                        Taskbar.paintCapturePixel(self.capture.height, self.capture_hover, self.capture_press, capture_x, capture_width, px, py - capture_y, scale)
                    else
                        transparent;
                    color = foreground.over(color);
                }
                pixel.* = color.argb();
            }
        }
    }
};

pub fn paint(self: *Bar, ptr: [*c]u32) !void {
    return paintAtScale(self, ptr, self.box.width, self.box.height, 1);
}

pub fn paintAtScale(self: *Bar, ptr: [*c]u32, width: i32, height: i32, scale: f32) !void {
    if (ptr == null or width <= 0 or height <= 0 or scale <= 0 or !std.math.isFinite(scale)) return error.InvalidRaster;
    const count = try std.math.mul(usize, @intCast(width), @intCast(height));
    const pixels = ptr[0..count];
    const radius = shape.effectiveRadius(ui.theme.global.taskbar_radius, @min(self.box.width, self.box.height));
    const look = shape.Look{ .width = @floatFromInt(self.box.width), .height = @floatFromInt(self.box.height), .radius = radius, .outline = ui.theme.global.taskbar_outline_width, .flush = shape.flush(self.output, self.box, radius, false), .top = self.position == .top, .side = if (self.position.vertical()) self.position else null };
    const capture = self.capture_box;
    const start = self.start_box;
    // Only borrow service rasters for this synchronous paint. The service
    // publishes/evicts on the same event loop, never from its worker.
    const custom = ui.theme.global.start_button_icon;
    const logo = if (start.width > 0) self.lookup(if (custom.len > 0) custom else start_button.builtin_logo, iconSize(metrics.startIconSize(), scale)) else null;
    const sample = start_button.Paint{ .hover = if (self.hover == start_id) 1 else 0, .open_amt = if (self.start.open or self.pressed == start_id) 1 else 0 };
    (StripPaint{
        .look = look,
        .tint = if (self.active_material) |look_| look_.tint else null,
        .start = start,
        .logo = logo,
        .sample = sample,
        .capture = if (self.recording_status == .idle) capture else .{},
        .capture_hover = if (self.hover == capture_id) 1 else 0,
        .capture_press = if (self.pressed == capture_id) Taskbar.press_scale else 1,
    }).renderAtScale(pixels, width, height, scale, true);
    for (self.chips.items) |chip| try drawChipAtScale(self, chip, pixels, width, height, scale);
    paintCapture(self, pixels, width, height, scale);
    paintWorkspaceAndClock(self, pixels, width, height, scale);
    paintStatus(self, pixels, width, height, scale);
    self.dirty = false;
}

fn paintCapture(self: *Bar, pixels: []u32, width: i32, height: i32, scale: f32) void {
    const capture = self.capture_box;
    if (capture.width > 0 and self.recording_status == .idle) chip_text.drawCaptureLabel(pixels, width, height, Taskbar.capture_label, capture.x, capture.width, capture.height, 0, -capture.y, scale);
    if (capture.width > 0 and self.recording_status != .idle) {
        var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
        const palette = ui.theme.shellPalette();
        renderer.palette = palette;
        const duration = self.recording_duration_box;
        var storage: [32]u8 = undefined;
        const label = if (self.recording_status == .starting) "…" else @import("../capture/controls_geometry.zig").durationLabel(self.recording_seconds, &storage);
        renderer.drawTextCentered(@floatFromInt(duration.x), @floatFromInt(duration.y), @floatFromInt(duration.width), @floatFromInt(duration.height), .{ .content = label, .font_size = 12, .color = palette.window_fg });
        ui.widgets.button.paint(&renderer, .{ .x = @floatFromInt(capture.x), .y = @floatFromInt(capture.y), .w = @floatFromInt(capture.width), .h = @floatFromInt(capture.height) }, .{ .variant = .secondary, .size = .sm, .icon = .stop, .destructive = true }, .{ .pointer = if (self.recording_status == .saving) .disabled else if (self.pressed == capture_id and self.hover == capture_id) .press else if (self.hover == capture_id) .hover else .idle });
    }
    if (self.capture_folder_box.width > 0) {
        var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
        renderer.palette = ui.theme.shellPalette();
        const buttons = ui.widgets.button;
        for ([_]Box{ self.capture_folder_box, self.capture_dismiss_box }, [_]u64{ capture_folder_id, capture_dismiss_id }, [_]@FieldType(ui.widgets.button.Options, "icon"){ .folder, .close }) |bounds, id, icon| {
            const progress = self.completion_progress;
            const folder = id == capture_folder_id;
            buttons.paint(&renderer, .{ .x = @floatFromInt(bounds.x), .y = @floatFromInt(bounds.y), .w = @floatFromInt(bounds.width), .h = @floatFromInt(bounds.height) }, .{ .variant = if (folder) .secondary else .chrome, .size = .sm, .icon = if (folder and progress <= 0.4) null else icon, .icon_scale = if (folder) @max(0.01, @min(0.5, (progress - 0.4) / 1.2)) else 0.5 }, .{ .pointer = if (self.pressed == id and self.hover == id) .press else if (self.hover == id) .hover else .idle });
            if (folder and progress < 0.5) {
                var label_storage: [32]u8 = undefined;
                const label = @import("../capture/controls_geometry.zig").durationLabel(self.completion_seconds, &label_storage);
                var ink = ui.theme.shellPalette().window_fg;
                ink[3] *= 1 - progress * 2;
                renderer.drawTextCentered(@floatFromInt(bounds.x), @floatFromInt(bounds.y), @floatFromInt(bounds.width), @floatFromInt(bounds.height), .{ .content = label, .font_size = 12, .color = ink });
            }
        }
    }
}

fn paintWorkspaceAndClock(self: *Bar, pixels: []u32, width: i32, height: i32, scale: f32) void {
    if (self.workspace_box.width > 0) {
        const area_w = self.workspace_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = palette;
        const x: f32 = @floatFromInt(area_w.x);
        const y: f32 = @floatFromInt(area_w.y);
        const w: f32 = @floatFromInt(area_w.width);
        const h: f32 = @floatFromInt(area_w.height);
        if (self.hover == workspace_id or self.workspace_menu.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        var label: [3]u8 = undefined;
        const text = std.fmt.bufPrint(&label, "{d}", .{@max(1, self.workspace_state.current)}) catch "";
        r.drawTextCentered(x, y, w, h, .{ .content = text, .font_size = 14, .weight = 600, .color = palette.window_fg });
    }
    const area = self.clock_box;
    if (area.width > 0) {
        if (self.hover == clock_id or self.calendar.open) {
            var r = ui.paint.Renderer.init(pixels, width, height, scale);
            r.fillRect(@floatFromInt(area.x), @floatFromInt(area.y), @floatFromInt(area.width), @floatFromInt(area.height), .{ .color = ui.theme.shellPalette().surface_hover, .radius = 8 });
        }
        const time = std.mem.trimStart(u8, std.mem.sliceTo(&self.clock_time, 0), " ");
        const date = std.mem.sliceTo(&self.clock_date, 0);
        chip_text.drawClock(pixels, width, height, scale, date, clock.makeLine(time, scale, self.clock_cell) catch null, area.x, area.width, area.height, 0, -area.y, !self.position.vertical() and self.region.clock_date_position == .beside);
    }
}

fn paintStatus(self: *Bar, pixels: []u32, width: i32, height: i32, scale: f32) void {
    if (self.transfer_box.width > 0) if (self.transfer_model) |model| {
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        const palette = ui.theme.shellPalette();
        r.palette = palette;
        const area_t = self.transfer_box;
        const x: f32 = @floatFromInt(area_t.x);
        const y: f32 = @floatFromInt(area_t.y);
        const w: f32 = @floatFromInt(area_t.width);
        const h: f32 = @floatFromInt(area_t.height);
        if (self.hover == transfer_id or self.transfers.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        const size = @min(w, h) * 0.68;
        @import("../transfers/icon.zig").paintSummary(&r, model.summary(), x + (w - size) / 2, y + (h - size) / 2, size, palette.window_fg);
    };
    if (self.notice_box.width > 0) {
        const area_n = self.notice_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = palette;
        const x: f32 = @floatFromInt(area_n.x);
        const y: f32 = @floatFromInt(area_n.y);
        const w: f32 = @floatFromInt(area_n.width);
        const h: f32 = @floatFromInt(area_n.height);
        const m = self.notices.manager;
        const dnd = if (m) |mgr| mgr.dnd else false;
        const unread = if (m) |mgr| mgr.unreadCount() else 0;
        if (self.hover == notice_id or self.notices.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        const icon_y = y + (h - 20) / 2;
        r.drawIcon(x + (w - 20) / 2, icon_y, 20, 20, .{ .id = .notification, .color = if (dnd) palette.window_dim else palette.window_fg });
        @import("notification_badge.zig").paint(&r, .{ .x = x, .y = y, .w = w, .h = h }, icon_y, unread);
    }
    if (self.battery_box.width > 0) if (self.battery.state.percent) |percent| {
        const b = self.battery_box;
        const badge = ui.widgets.battery;
        const factor = @min(1, @min(@as(f32, @floatFromInt(b.width)) / badge.width, @as(f32, @floatFromInt(b.height)) / badge.default_height));
        const x = @as(f32, @floatFromInt(b.x));
        const y = @as(f32, @floatFromInt(b.y));
        const bh = @as(f32, @floatFromInt(b.height));
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        if (self.hover == battery_id or self.battery.open) r.fillRect(x, y, @floatFromInt(b.width), bh, .{ .color = ui.theme.taskbar(.surface_hover), .radius = 8 });
        r.scale = scale * factor;
        r.palette = ui.theme.taskbar_override orelse ui.theme.global;
        badge.paint(&r, x / factor, (y + (bh - badge.default_height * factor) / 2) / factor, .{
            .percent = percent,
            .plugged = self.battery.state.plugged,
            .shimmer = BatteryDecoration.value(self.battery_decoration, &self.battery_shimmer, if (self.battery_decoration == .legacy) ui.anim.nowMs() else 0),
        });
    };
    for ([_]Box{ self.wifi_box, self.wired_box }, [_]u64{ wifi_id, wired_id }, [_]ui.layout.IconId{ .wifi, .ethernet }) |b, id, icon| {
        if (b.width <= 0) continue;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = palette;
        const x: f32 = @floatFromInt(b.x);
        const y: f32 = @floatFromInt(b.y);
        const w: f32 = @floatFromInt(b.width);
        const h: f32 = @floatFromInt(b.height);
        const available = if (self.network.manager) |m| m.available else false;
        if (self.hover == id or (self.network.open and (id == wifi_id) == (self.network.mode == .wifi)))
            r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = icon, .color = if (!available) palette.window_dim else if (self.network_offline) palette.danger else palette.window_fg });
    }
    if (self.source_box.width > 0) if (self.sources.model) |model| {
        const source_box = self.source_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = palette;
        const x: f32 = @floatFromInt(source_box.x);
        const y: f32 = @floatFromInt(source_box.y);
        const w: f32 = @floatFromInt(source_box.width);
        const h: f32 = @floatFromInt(source_box.height);
        if (self.hover == source_id or self.sources.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        const label = model.activeLabel();
        var size: f32 = 13;
        const measured: f32 = @floatFromInt(ui.text.measureWidth(label, .manrope_heavy, size, scale) catch 0);
        if (measured > w - 4) size = @max(6, size * (w - 4) / measured);
        r.drawTextCentered(x, y, w, h, .{ .content = label, .font_size = size, .weight = 700, .color = palette.window_fg });
    };
    if (self.volume_box.width > 0) {
        const v = self.volume_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = palette;
        const x: f32 = @floatFromInt(v.x);
        const y: f32 = @floatFromInt(v.y);
        const w: f32 = @floatFromInt(v.width);
        const h: f32 = @floatFromInt(v.height);
        const audio = @import("../volume_snapshot.zig");
        const device: ?audio.Device = if (self.volume.service) |service| blk: {
            const index = audio.defaultDevice(service.snapshot.outputs()) orelse break :blk null;
            break :blk service.snapshot.sinks[index];
        } else null;
        if (self.hover == volume_id or self.volume.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = if (device) |d| ui.layout.volumeIcon(d.volume, d.muted) else .volume_muted, .color = if (device != null) palette.window_fg else palette.window_dim });
    }
    if (self.power_box.width > 0) {
        const p = self.power_box;
        const palette = ui.theme.shellPalette();
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = palette;
        const x: f32 = @floatFromInt(p.x);
        const y: f32 = @floatFromInt(p.y);
        const w: f32 = @floatFromInt(p.width);
        const h: f32 = @floatFromInt(p.height);
        if (self.hover == power_id or self.power_menu.open) r.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        r.drawIcon(x + (w - 22) / 2, y + (h - 22) / 2, 22, 22, .{ .id = .power, .color = palette.window_fg });
    }
    if (self.lip_box.width > 0) {
        var r = ui.paint.Renderer.init(pixels, width, height, scale);
        r.palette = ui.theme.shellPalette();
        const hover = self.hover == Bar.show_desktop_id;
        @import("show_desktop_lip.zig").paint(&r, .{ .x = @floatFromInt(self.lip_box.x), .y = @floatFromInt(self.lip_box.y), .w = @floatFromInt(self.lip_box.width), .h = @floatFromInt(self.lip_box.height) }, self.position.vertical(), .{
            .hover = hover,
            .pressed = hover and self.pressed == Bar.show_desktop_id,
            .active = self.showing_desktop,
        });
    }
    var tray_renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    self.tray.paintIcons(&tray_renderer, self.icon_service);
}
