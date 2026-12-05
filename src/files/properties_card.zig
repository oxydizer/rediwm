//! The body shared by every Properties window: an identity row (preview tile,
//! name, kind, Open) and the label/value fields under it. File Properties
//! (`properties.zig`) and the Trash's (`trash_properties.zig`, also shown by the
//! desktop) both draw with these, so the two cannot drift apart.
//!
//! `s` is how far the content is scrolled, less the title bar's extra height:
//! a row at `y` is drawn at `y - s`. The renderer's palette is the body's
//! (`fg` for text, `accent` for Open); call these with it set.
const std = @import("std");
const ui = @import("ui");
const theme = ui.theme;
const button = ui.widgets.button;
const Renderer = ui.paint.Renderer;
const Rect = ui.cairo.Rect;

pub const fields_y: f32 = 157;
pub const field_step: f32 = 26;

pub fn openBox(width: f32, shift: f32) Rect {
    return .{ .x = width - 48, .y = 67 - shift, .w = 28, .h = 28 };
}

/// Where the content ends once it holds `count` fields.
pub fn fieldsBottom(count: usize) f32 {
    return fields_y + @as(f32, @floatFromInt(count)) * field_step;
}

pub const Identity = struct {
    /// Raster of the thing described, drawn 44 px wide in its tile.
    image: ?ui.paint.Image = null,
    /// Vector glyph for when there is no raster.
    glyph: ui.layout.IconId,
    name: []const u8,
    kind: []const u8,
};

pub fn paintIdentity(renderer: *Renderer, width: f32, shift: f32, id: Identity) void {
    const palette = renderer.palette orelse theme.global;
    renderer.fillRect(24, 66 - shift, 64, 64, .{ .color = theme.global.app_toolbar, .radius = 9, .border_width = 1, .border_color = theme.global.app_item_border });
    if (id.image) |image| renderer.drawImageCover(34, 76 - shift, 44, 44, 0, image) else renderer.drawIcon(34, 76 - shift, 44, 44, .{ .id = id.glyph, .color = palette.fg });
    renderer.drawText(108, 68 - shift, width - 162, 26, .{ .content = id.name, .font_size = palette.font_size, .weight = 600, .color = palette.fg });
    renderer.drawText(108, 99 - shift, width - 132, 24, .{ .content = id.kind, .font_size = palette.font_size, .color = palette.fg });
}

pub fn bodyClip(box: Rect, shift: f32) Rect {
    return .{ .x = 12, .y = 49 + shift, .w = box.w - 24, .h = box.h - 59 - shift };
}

const interaction = ui.button_interaction;
pub const Buttons = struct {
    close: interaction.Control = .{},
    open: interaction.Control = .{},

    pub fn step(self: *Buttons, now: i64, geo: anytype, x: f64, y: f64, shift: f32, show_open: bool, focus_close: bool, focus_open: bool) interaction.Frame {
        var frame = interaction.Frame.init(now, geo.box, x, y);
        frame.update(&self.close, geo.close, .chrome, .{ .focused = focus_close });
        frame.clip = bodyClip(geo.box, shift);
        frame.update(&self.open, if (show_open) geo.open else null, .secondary, .{ .focused = focus_open });
        return frame;
    }
};

pub fn paintOpen(renderer: *Renderer, box: Rect, label: []const u8, state: button.State) void {
    const body = renderer.palette orelse theme.global;
    var accent = body;
    accent.fg = body.accent;
    renderer.palette = accent;
    button.paint(renderer, box, .{ .icon = .open, .variant = .secondary, .label = label }, state);
    renderer.palette = body;
}

/// The rule under the identity row, then one label and value per line.
pub fn paintFields(renderer: *Renderer, width: f32, shift: f32, labels: []const []const u8, values: []const []const u8) void {
    paintFieldsEnabled(renderer, width, shift, labels, values, labels.len);
}

pub fn paintFieldsEnabled(renderer: *Renderer, width: f32, shift: f32, labels: []const []const u8, values: []const []const u8, enabled_count: usize) void {
    const palette = renderer.palette orelse theme.global;
    renderer.fillRect(24, 146 - shift, width - 48, 1, .{ .color = theme.global.app_divider });
    for (labels, values, 0..) |label, value, i| {
        const y = fields_y + @as(f32, @floatFromInt(i)) * field_step - shift;
        renderer.drawText(24, y, 120, 24, .{ .content = label, .font_size = palette.font_size, .color = if (i < enabled_count) palette.fg else palette.faint });
        renderer.drawText(162, y, width - 186, 24, .{ .content = value, .font_size = palette.font_size, .color = palette.fg });
    }
}
