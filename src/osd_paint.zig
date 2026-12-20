const i18n = @import("i18n");
const std = @import("std");
const ui = @import("ui");
const Profile = @import("power_profiles.zig").Profile;
const UndoKind = @import("undo.zig").Kind;

pub const Kind = enum { volume, microphone, brightness, keyboard_backlight, caps_lock, power_profile, zoom, window_zoom, undo, app_choice };

/// A line of text that confirms an action: Undo, and a floating choice saved for an app.
pub fn textNotice(kind: Kind) bool {
    return kind == .undo or kind == .app_choice;
}

/// "Firefox will open floating": shown only to the user who just chose it,
/// the one place the app's name appears (`auto_tiling.applyAppChoice`).
pub const AppChoice = struct {
    action: Action = .forget,
    name: [max_name]u8 = @splat(0),
    name_len: u8 = 0,

    pub const Action = enum { float, tile, forget };
    const max_name = 96;

    pub fn init(action: Action, name: []const u8) AppChoice {
        var choice: AppChoice = .{ .action = action };
        const length = utf8Prefix(name, max_name);
        @memcpy(choice.name[0..length], name[0..length]);
        choice.name_len = @intCast(length);
        return choice;
    }

    pub fn label(self: *const AppChoice, buffer: []u8) []const u8 {
        const app = self.name[0..self.name_len];
        return switch (self.action) {
            .float => i18n.fmt(buffer, i18n.tr("{app} will open floating"), .{ .app = app }) catch app,
            .tile => i18n.fmt(buffer, i18n.tr("{app} will open tiled"), .{ .app = app }) catch app,
            .forget => i18n.tr("Saved choice removed"),
        };
    }
};
const KeyboardLevel = struct {
    current: u32 = 0,
    maximum: u32 = 3,

    fn label(self: KeyboardLevel) []const u8 {
        if (self.current == 0) return i18n.tr("Off");
        if (self.maximum == 1) return i18n.tr("On");
        if (self.maximum > 3) return i18n.tr("Keyboard backlight");
        if (self.current == self.maximum) return i18n.tr("High");
        return if (self.current == 1) i18n.tr("Low") else i18n.tr("Medium");
    }
};
pub const State = struct {
    kind: Kind,
    level: f32 = 0,
    active: bool = false, // muted for audio, enabled for Caps Lock
    profile: Profile = .balanced,
    keyboard: KeyboardLevel = .{},
    window_id: ?u64 = null,
    undo_change: ?UndoKind = null,
    app_choice: AppChoice = .{},
};

pub fn width(kind: Kind) i32 {
    return switch (kind) {
        .volume, .brightness => 304,
        .zoom => 320,
        .window_zoom => 72,
        .undo => 280,
        .app_choice => 360,
        .power_profile, .keyboard_backlight => 212,
        .microphone, .caps_lock => 76,
    };
}
pub fn glides(kind: Kind) bool {
    return kind == .volume or kind == .brightness;
}
pub fn height(kind: Kind) i32 {
    return switch (kind) {
        .window_zoom => 32,
        .undo, .app_choice => 44,
        else => 60,
    };
}
const icon_size = 26;
const canvas_label_size = 17;
pub const slider_width = 182;
const slider_height = 11;
pub fn paint(renderer: *ui.paint.Renderer, state: State) void {
    const palette = ui.theme.shellPalette();
    const white = palette.window_fg;
    const red = palette.accent;
    const track = palette.app_divider;
    const wide = glides(state.kind);
    const w: f32 = @floatFromInt(width(state.kind));
    const h: f32 = @floatFromInt(height(state.kind));
    const inset: f32 = switch (state.kind) {
        .window_zoom, .undo, .app_choice => 0,
        else => 4,
    };
    // Border uses the same premultiplied painter as the shell.
    renderer.fillRect(inset, inset, w - 2 * inset, h - 2 * inset, .{ .color = .{ palette.window_bg[0], palette.window_bg[1], palette.window_bg[2], palette.osd_opacity }, .radius = palette.osd_radius, .border_width = 1, .border_color = palette.osd_border });
    if (state.kind == .zoom) return paintCanvasZoom(renderer, state.level, palette);
    if (state.kind == .undo) return paintUndo(renderer, state.undo_change, w, h, palette);
    if (state.kind == .app_choice) {
        var buffer: [256]u8 = undefined;
        return paintNotice(renderer, state.app_choice.label(&buffer), true, w, h, palette);
    }
    if (state.kind == .window_zoom) {
        var buf: [16]u8 = undefined;
        const percent: u32 = @intFromFloat(@round(state.level * 100));
        const label = std.fmt.bufPrint(&buf, "{d}%", .{percent}) catch unreachable;
        renderer.drawTextCentered(4, 0, w - 8, h, .{ .content = label, .font_size = 16, .weight = 600, .color = white });
        return;
    }
    const icon: ui.layout.IconId = switch (state.kind) {
        .volume => ui.layout.volumeIcon(state.level, state.active),
        .microphone => if (state.active) .mic_muted else .mic_outline,
        .brightness => .brightness,
        .keyboard_backlight => .keyboard,
        .zoom, .window_zoom, .undo, .app_choice => unreachable,
        .caps_lock => .caps_lock,
        .power_profile => switch (state.profile) {
            .power_saver => .power_saver,
            .balanced => .power_balanced,
            .performance => .power_performance,
        },
    };
    if (state.kind == .power_profile or state.kind == .keyboard_backlight) {
        renderer.drawIcon(16, 17, icon_size, icon_size, .{ .id = icon, .color = white, .stroke_width = 2.5 });
        const label = if (state.kind == .power_profile) state.profile.label() else state.keyboard.label();
        renderer.drawText(54, 10, w - 70, 22, .{ .content = label, .font_size = 15, .color = white });
        if (state.kind == .power_profile) {
            paintSegments(renderer, w - 70, @backingInt(state.profile) + 1, 3, red, track);
        } else if (state.keyboard.maximum <= 3) {
            paintSegments(renderer, w - 70, state.keyboard.current, state.keyboard.maximum, red, track);
        } else {
            const fraction = @as(f32, @floatFromInt(state.keyboard.current)) / @as(f32, @floatFromInt(state.keyboard.maximum));
            renderer.fillRect(54, 37, w - 70, 6, .{ .color = track, .radius = 3 });
            renderer.fillRect(54, 37, (w - 70) * fraction, 6, .{ .color = red, .radius = 3 });
        }
        return;
    }
    renderer.drawIcon(if (wide) 16 else 25, if (wide) 17 else 8, icon_size, icon_size, .{ .id = icon, .color = white, .stroke_width = 2.5 });
    if (wide) {
        renderer.fillRect(54, 24.5, slider_width, slider_height, .{ .color = track, .radius = 5.5 });
        const level = if (state.kind == .volume and state.active) 0 else std.math.clamp(state.level, 0, 1);
        renderer.fillRect(54, 24.5, slider_width * level, slider_height, .{ .color = red, .radius = 5.5 });
        var buf: [16]u8 = undefined;
        const percent: u32 = @intFromFloat(@round(std.math.clamp(state.level, 0, 10) * 100));
        const label = std.fmt.bufPrint(&buf, "{d}", .{percent}) catch "";
        renderer.drawText(248, 14, w - 260, 32, .{ .content = label, .font_size = 18, .color = white });
    } else {
        if (state.active) renderer.fillRect(47, 27, 6, 6, .{ .color = if (state.kind == .microphone) red else white, .radius = 3 });
        renderer.drawText(if (state.kind == .microphone) 17 else 30, 34, 52, 20, .{ .content = if (state.kind == .microphone) (if (state.active) i18n.tr("Muted") else i18n.tr("Mic on")) else (if (state.active) i18n.tr("On") else i18n.tr("Off")), .font_size = 12, .color = white });
    }
}

/// Absolute zoom, with a graduation at each configured desktop stop.
fn paintCanvasZoom(renderer: *ui.paint.Renderer, level: f32, palette: ui.theme.Theme) void {
    const accent = palette.accent;
    const start = 54;
    renderer.drawIcon(14, 14, 32, 32, .{ .id = .region, .color = accent, .stroke_width = 2 });
    renderer.fillRect(28.5, 28.5, 3, 3, .{ .color = accent, .radius = 1.5 });
    renderer.fillRect(start, 28, slider_width, 4, .{ .color = palette.app_divider, .radius = 2 });
    const fill = slider_width * std.math.clamp(level, 0, 1);
    renderer.fillRect(start, 28, fill, 4, .{ .color = accent, .radius = 2 });
    renderer.fillRect(start + fill - 1, 24, 2, 12, .{ .color = accent, .radius = 1 });
    for (@import("camera.zig").desktop_steps.items()) |percent| {
        const x = start + slider_width * @as(f32, @floatFromInt(percent)) / 100;
        renderer.fillRect(x - 0.5, 37, 1, 3, .{ .color = palette.window_dim });
    }
    var buf: [8]u8 = undefined;
    const percent: u32 = @intFromFloat(@round(level * 100));
    const label = std.fmt.bufPrint(&buf, "{d}%", .{percent}) catch unreachable;
    renderer.drawTextCentered(244, 12, 65, 36, .{ .content = label, .font_size = canvas_label_size, .weight = 600, .family = .mono, .color = palette.window_fg });
}

fn paintUndo(renderer: *ui.paint.Renderer, change: ?UndoKind, w: f32, h: f32, palette: ui.theme.Theme) void {
    const label = if (change) |kind| switch (kind) {
        .move => i18n.tr("Window move undone"),
        .resize => i18n.tr("Window resize undone"),
        .window_zoom => i18n.tr("Window zoom undone"),
        .pan => i18n.tr("Canvas pan undone"),
        .camera_zoom => i18n.tr("Canvas zoom undone"),
        .focus => i18n.tr("Focus restored"),
        .workspace_layout => i18n.tr("Layout restored"),
    } else i18n.tr("Nothing to undo");
    paintNotice(renderer, label, change != null, w, h, palette);
}

/// A centered line between corner brackets; dimmer brackets when nothing happened.
fn paintNotice(renderer: *ui.paint.Renderer, label: []const u8, happened: bool, w: f32, h: f32, palette: ui.theme.Theme) void {
    var accent = palette.accent;
    if (!happened) accent[3] *= 0.55;
    const inset = 8;
    const reach = 8;
    const stroke = 1.5;
    for ([_]f32{ inset, w - inset - reach }) |x| {
        renderer.fillRect(x, inset, reach, stroke, .{ .color = accent });
        renderer.fillRect(x, h - inset - stroke, reach, stroke, .{ .color = accent });
    }
    for ([_]f32{ inset, w - inset - stroke }) |x| {
        renderer.fillRect(x, inset + stroke, stroke, reach - stroke, .{ .color = accent });
        renderer.fillRect(x, h - inset - reach, stroke, reach - stroke, .{ .color = accent });
    }
    const padding = inset + reach + 6;
    renderer.drawTextCentered(padding, 0, w - 2 * padding, h, .{
        .content = label,
        .font_size = canvas_label_size,
        .weight = 600,
        .family = .mono,
        .color = palette.window_fg,
    });
}

/// The longest start of `text` within `limit` bytes that ends on a character.
fn utf8Prefix(text: []const u8, limit: usize) usize {
    if (text.len <= limit) return text.len;
    var length = limit;
    while (length > 0 and text[length] & 0xc0 == 0x80) length -= 1;
    return length;
}

fn paintSegments(renderer: *ui.paint.Renderer, bar_width: f32, filled: u32, count: u32, accent: [4]f32, track: [4]f32) void {
    const meter: ui.widgets.SegmentedMeter = .{
        .bounds = .{ .x = 54, .y = 37, .w = bar_width, .h = 6 },
        .count = count,
        .gap = 4,
    };
    for (0..meter.count) |i| {
        const segment = meter.segment(.right, i);
        renderer.fillRect(segment.x, segment.y, segment.w, segment.h, .{ .color = if (i < filled) accent else track, .radius = 3 });
    }
}

test "OSD pixels are premultiplied at integer and fractional scales" {
    for ([_]f32{ 1, 1.5, 2 }) |scale| {
        inline for (std.meta.tags(Kind)) |kind| {
            const w: i32 = @intFromFloat(@as(f32, @floatFromInt(width(kind))) * scale);
            const h: i32 = @intFromFloat(@as(f32, @floatFromInt(height(kind))) * scale);
            const pixels = try std.testing.allocator.alloc(u32, @intCast(w * h));
            defer std.testing.allocator.free(pixels);
            @memset(pixels, 0);
            var renderer = ui.paint.Renderer.init(pixels, w, h, scale);
            paint(&renderer, .{ .kind = kind, .level = 0.7, .active = true });
            for (pixels) |pixel| {
                const a = pixel >> 24;
                try std.testing.expect((pixel & 255) <= a and ((pixel >> 8) & 255) <= a and ((pixel >> 16) & 255) <= a);
            }
        }
    }
}
