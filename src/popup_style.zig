//! Shared taskbar popup surfaces; controls still use the shared widgets.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const ui = @import("ui");
const glass = @import("glass.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const Server = @import("Server.zig");
const Output = @import("Output.zig");
const material_scene = @import("effects/material_scene.zig");

/// How a popup's surface is drawn: its theme's own (the default), or
/// projected out of its trigger (`effects/laser_scene.zig`), which replaces
/// the decorative tail with the whole panel at one background opacity and
/// blurs the backdrop by the projection's own setting. With a background
/// material (`effects/popup_material.zig`) the root fill is left out: the
/// material behind the buffer shows through empty space instead.
pub const Surface = struct {
    projected: bool = false,
    alpha: f32 = 1,
    /// Logical px; 0 for none.
    blur: f32 = 0,
    /// A background material replaces the root fill.
    material: bool = false,
    clear_air: bool = false,
    /// Smoke is drawn under the panel buffer but can show through a translucent control.
    smoke_behind_controls: bool = false,
};

/// The surface of a popup whose projector is `on`.
pub fn surfaceFor(server: *const Server, on: bool) Surface {
    const laser_scene = @import("effects/laser_scene.zig");
    var surface: Surface = if (on) .{ .projected = true, .alpha = laser_scene.popupSurfaceAlpha(server) orelse 1, .blur = laser_scene.blur(server) } else .{};
    const config = server.config.compositor;
    const haze = @import("effects/popup_material.zig").beamHaze(config);
    if (on and server.ribbons_ready) {
        surface.smoke_behind_controls = (config.projection_beams and haze > 0) or
            (config.projection_widget_focus and config.projection_haze > 0);
    }
    if (material_scene.current(server)) |look| {
        surface.smoke_behind_controls = surface.smoke_behind_controls or (on and look.smoke > 0);
        surface.material = true;
        surface.clear_air = look.preset == .clear;
        surface.blur = @max(surface.blur, look.blur);
    }
    return surface;
}

/// The alpha of a root fill whose theme alpha is `alpha`: none under a
/// material, the projection's one opacity on a projected surface. Every
/// popup surface's root background goes through here (`background`, Start).
pub fn rootAlpha(surface: Surface, alpha: f32) f32 {
    if (surface.material) return 0;
    return if (surface.projected) surface.alpha else alpha;
}

/// Draw a taskbar popup's background material behind `node` as placed this
/// frame (after the projector or the slide has placed it).
pub fn syncMaterial(material: *material_scene.Material, output: *Output, node: *sn.Buffer, final: wlr.Box, projector: *@import("effects/laser_scene.zig").Projector) void {
    const tokens = ui.theme.global;
    material.sync(output, node, .{
        .final = final,
        .radius = tokens.popup_radius,
        .reveal = projector.reveal,
        .fill = tokens.popup_bg orelse tokens.window_bg,
    });
    projector.restack(node);
}

pub fn configureGlass(effect: *?*glass.Effect, engine: ?*glass.Engine, node: *sn.Buffer, factor: f32, surface: Surface) void {
    const tokens = ui.theme.global;
    const wanted = if (surface.clear_air)
        surface.blur > 0
    else if (surface.projected or surface.material)
        surface.blur > 0 or (!surface.projected and tokens.popup_blur)
    else
        tokens.popup_blur;
    if (!wanted) {
        glass.Effect.detach(effect.*);
        effect.* = null;
        return;
    }
    if (effect.* == null) effect.* = glass.Engine.attach(engine, node, &node.node, .panel);
    glass.Effect.configure(effect.*, tokens.popup_radius * factor, node.opacity);
    glass.Effect.setSigma(effect.*, if (surface.projected or surface.blur > 0) surface.blur else 0);
}

pub fn background(renderer: *ui.paint.Renderer, buf: *PanelBuffer, width: f32, height: f32, tail: f32, tip: f32, top: bool, surface: Surface) void {
    const palette = renderer.palette.?;
    var popup_bg = palette.popup_bg orelse palette.window_bg;
    renderer.control_backing = if (surface.smoke_behind_controls) popup_bg[0..3].* else null;
    if (palette.popup_bg == null) popup_bg[3] = 1;
    const border = palette.popup_border orelse palette.border_hover;
    if (surface.material) {
        // The material behind the buffer is the background: only the edge
        // here, so empty layout space shows it and controls keep their own.
        // (Popups paint into a fresh, cleared `PanelBuffer`.)
        renderer.fillRect(0, 0, width, height, .{ .color = .{ 0, 0, 0, 0 }, .radius = palette.popup_radius, .border_width = 1, .border_color = border });
        renderer.fillRect(1, 1, width - 2, height - 2, .{ .color = .{ 0, 0, 0, 0 }, .radius = @max(0, palette.popup_radius - 1), .border_width = 1, .border_color = .{ border[0], border[1], border[2], border[3] * 0.18 } });
        return;
    }
    if (surface.projected) {
        // One opacity for the whole surface, never the theme's on top of it:
        // the beam shows through, the text above stays opaque.
        popup_bg[3] = surface.alpha;
        renderer.fillRect(0, 0, width, height, .{ .color = popup_bg, .radius = palette.popup_radius, .border_width = 1, .border_color = border });
        renderer.fillRect(1, 1, width - 2, height - 2, .{ .color = .{ 0, 0, 0, 0 }, .radius = @max(0, palette.popup_radius - 1), .border_width = 1, .border_color = .{ border[0], border[1], border[2], border[3] * 0.18 } });
        return;
    }
    // A glass panel uses one rounded footprint, matching the backdrop clip.
    renderer.fillRect(0, 0, width, height - (if (palette.popup_blur) @as(f32, 0) else tail), .{ .color = popup_bg, .radius = palette.popup_radius, .border_width = 1, .border_color = border });
    if (palette.popup_blur) {
        // Soft light along the inside edge gives the glass a little depth.
        renderer.fillRect(1, 1, width - 2, height - 2, .{ .color = .{ 0, 0, 0, 0 }, .radius = @max(0, palette.popup_radius - 1), .border_width = 1, .border_color = .{ border[0], border[1], border[2], border[3] * 0.18 } });
        return;
    }
    if (tail == 0) return;
    paintTail(buf, renderer.scale, height, tail, tip, popup_bg, border, false);
    if (top) buf.flipVertical();
}

/// The popup's tail: a chevron pointing down to `tip` (logical x) at the
/// bottom of a buffer `height` logical px tall, filling its last `tail`
/// px (and one more, over the panel's border). `up` points it up instead,
/// to the top of the buffer. Start uses it too (`start_menu/menu_present.zig`).
pub fn paintTail(buf: *PanelBuffer, scale: f32, height: f32, tail: f32, tip: f32, fill: [4]f32, border: [4]f32, up: bool) void {
    const rows: usize = @intCast(buf.height);
    for (0..rows) |row| {
        // Pointing up is the same chevron, mirrored row for row.
        const iy = if (up) rows - 1 - row else row;
        const y = (@as(f32, @floatFromInt(iy)) + 0.5) / scale;
        if (y < height - tail - 1) continue;
        for (0..@intCast(buf.width)) |ix| {
            const x = (@as(f32, @floatFromInt(ix)) + 0.5) / scale;
            const distance = (@abs(x - tip) + y - height) / @sqrt(@as(f32, 2));
            const coverage = std.math.clamp(0.5 - distance * scale, 0, 1);
            if (coverage == 0) continue;
            const mix = (1 - std.math.clamp((-distance - 1) * scale + 0.5, 0, 1)) * border[3];
            buf.pixels[row * @as(usize, @intCast(buf.width)) + ix] = (@import("color.zig").Straight{
                .r = fill[0] * (1 - mix) + border[0] * mix,
                .g = fill[1] * (1 - mix) + border[1] * mix,
                .b = fill[2] * (1 - mix) + border[2] * mix,
                .a = coverage * fill[3],
            }).argb();
        }
    }
}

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
        .color = renderer.controlFace(palette.popup_card_bg orelse palette.surface_hover),
        .radius = palette.popup_card_radius,
        .border_width = if (palette.popup_card_border != null) 1 else 0,
        .border_color = palette.popup_card_border orelse palette.border_soft,
    });
}
