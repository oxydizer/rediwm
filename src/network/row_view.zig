//! Shared network-row ink. Hosts own cards, clipping, and pointer state.
const ui = @import("ui");
const network = @import("manager.zig");

pub fn wifi(renderer: *ui.paint.Renderer, net: network.Network, y: f32, selected: bool, palette: ui.theme.Theme) void {
    var signal_color = palette.window_fg;
    signal_color[3] *= 0.45 + @as(f32, @floatFromInt(net.strength)) / 100 * 0.55;
    renderer.drawIcon(30, y + 18, 28, 28, .{ .id = .wifi, .color = signal_color });
    renderer.drawText(78, y + 8, 272, 26, .{ .content = network.networkName(&net), .font_size = 16, .color = palette.window_fg });
    renderer.drawText(78, y + 34, 270, 22, .{ .content = network.networkSubtitle(net), .font_size = 12, .color = palette.window_dim });
    if (net.security != .open) renderer.drawIcon(353, y + 23, 18, 18, .{ .id = .lock, .color = palette.window_dim });
    if (selected or net.connected) renderer.drawIcon(379, y + 25, 14, 14, .{ .id = if (selected) .chevron_up else .chevron_right, .color = palette.window_fg });
}
