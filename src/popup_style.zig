//! Shared taskbar popup surfaces; controls still use the shared widgets.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const ui = @import("ui");
const glass = @import("glass.zig");
const popup_background = @import("popup_background.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const Server = @import("Server.zig");
const Output = @import("Output.zig");
const material_scene = @import("effects/material_scene.zig");

/// Input can arrive much faster than the display refreshes. Keep hit testing
/// synchronous, but paint the latest hover state on the owning output's frame.
pub const HoverPaint = struct {
    pending: bool = false,

    pub fn request(self: *HoverPaint, output: *Output) void {
        if (self.pending) return;
        self.pending = true;
        output.wlr_output.scheduleFrame();
    }
};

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
};

/// The surface of a popup whose projector is `on`.
pub fn surfaceFor(server: *const Server, on: bool) Surface {
    const laser_scene = @import("effects/laser_scene.zig");
    var surface: Surface = if (on) .{ .projected = true, .alpha = laser_scene.popupSurfaceAlpha(server) orelse 1, .blur = laser_scene.blur(server) } else .{};
    if (material_scene.current(server)) |look| {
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
        .projected = true,
        .fill = tokens.popup_bg orelse tokens.window_bg,
    });
    material.cutOutSmoke(node, &projector.cutouts);
    projector.restack(node, material);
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
    // Everything below draws through the renderer, into this same buffer.
    std.debug.assert(renderer.pixels.ptr == buf.pixels.ptr);
    popup_background.paint(renderer, width, height, tail, tip, top);
}

/// The popup's tail alone, `tail` px high at the bottom of a buffer `height`
/// logical px tall. Start uses it (`start_menu/menu_present.zig`).
pub fn paintTail(buf: *PanelBuffer, scale: f32, height: f32, tail: f32, tip: f32, fill: [4]f32, border: [4]f32, up: bool) void {
    popup_background.paintTail(buf.pixels, buf.width, buf.height, scale, height, tail, tip, fill, border, up);
}

pub const cardPalette = @import("popup_cards.zig").cardPalette;
pub const card = @import("popup_cards.zig").card;
