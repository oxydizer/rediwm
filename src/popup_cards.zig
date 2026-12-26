//! Shared theme-specific card painting without compositor dependencies.
const ui = @import("ui");

pub fn cardPalette(theme: ui.theme.Theme) ui.theme.Theme {
    var result = theme;
    result.window_fg = theme.popup_card_fg orelse theme.window_fg;
    result.fg = theme.popup_card_fg orelse theme.fg;
    result.window_dim = theme.popup_card_dim orelse theme.window_dim;
    result.dim = theme.popup_card_dim orelse theme.dim;
    result.faint = theme.popup_card_dim orelse theme.faint;
    if (theme.popup_card_bg != null) {
        result.surface_hover = theme.accent;
        result.surface_hover[3] = 0.18;
        result.border_soft = theme.popup_card_border orelse theme.border_soft;
    }
    return result;
}

pub fn card(renderer: *ui.paint.Renderer, x: f32, y: f32, w: f32, h: f32) void {
    const palette = renderer.palette.?;
    renderer.fillRect(x, y, w, h, .{
        .color = palette.popup_card_bg orelse palette.surface_hover,
        .radius = palette.popup_card_radius,
        .border_width = if (palette.popup_card_border != null) 1 else 0,
        .border_color = palette.popup_card_border orelse palette.border_soft,
    });
}
