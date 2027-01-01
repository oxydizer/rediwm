//! Taskbar background rasters and surface materials.

const Taskbar = @import("../Taskbar.zig");
const shape = @import("../taskbar/shape.zig");
const ui_theme = @import("ui").theme;
const Color = Taskbar.Color;
const BarBuffer = Taskbar.BarBuffer;
const barRadius = Taskbar.barRadius;
const paint = @import("paint.zig");
const traceTitleEffect = paint.traceTitleEffect;

/// Prepare an independent background raster without changing the scene.
pub fn prepareBackground(bar: *Taskbar, omit_fill: bool) !*BarBuffer {
    const width = bar.box.width + bar.bleed.x;
    const height = bar.box.height + bar.bleed.y;
    const buf = try BarBuffer.forPart(bar, 0, 0, width, height);
    paintBackground(bar, buf, omit_fill);
    return buf;
}

// The first source keeps the theme unchanged. Space the remaining hues
// around the shell accent, starting with the accent itself.
fn sourceTint(bar: *const Taskbar) ?Color {
    if (!bar.server.config.compositor.taskbar_layout_tint) return null;
    const sources = bar.server.input_sources orelse return null;
    const index = sources.activeIndex() orelse return null;
    if (index == 0) return null;
    const picker = @import("ui").widgets.color_picker;
    var hue = picker.toHsva(ui_theme.shellPalette().accent);
    hue.h += @as(f32, @floatFromInt(index - 1)) / @as(f32, @floatFromInt(sources.list.len - 1));
    const strength = 0.22;
    return Color.fromRgba(picker.toRgba(hue)).scaled(strength);
}

fn backgroundFill(bar: *const Taskbar, omit_fill: bool) Color {
    const base = Color.bar_fill();
    const tint = sourceTint(bar) orelse return base.scaled(if (omit_fill) 0 else 1);
    // The material supplies its own base, including Clear Air's transparent
    // backdrop. The outline raster carries only the tint over that material.
    if (omit_fill) return tint;
    var mixed = Color.lerp(base, tint, tint.a);
    mixed.a = base.a;
    return mixed;
}

pub fn paintBackground(bar: *Taskbar, buf: *BarBuffer, omit_fill: bool) void {
    const scale = bar.wlr_output.scale;
    const fill = backgroundFill(bar, omit_fill);
    const stride: usize = @intCast(buf.width);
    if (Taskbar.hasPolygon()) {
        if (shape.polygon(ui_theme.global.taskbar_shape, @floatFromInt(bar.box.width), @floatFromInt(bar.box.height))) |poly| {
            shape.paintPolygon(Color, .{ .pixels = buf.pixels, .stride = stride, .width = @intCast(buf.width), .height = @intCast(buf.height), .scale = scale }, poly, ui_theme.global.taskbar_outline_width, fill, Color.outline());
            return;
        }
    }
    for (0..@intCast(buf.height)) |dy| {
        const py = (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
        for (0..stride) |dx| {
            const px = (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
            buf.pixels[dy * stride + dx] = backgroundPixel(bar, px, py, scale, fill).argb();
        }
    }
}

/// Replace the retained pair only after both allocations succeed.
pub fn prepareBackgroundPair(bar: *Taskbar) !void {
    const fallback = try prepareBackground(bar, false);
    errdefer fallback.base.drop();
    const outline = try prepareBackground(bar, true);
    if (bar.background_fallback) |old| old.base.drop();
    if (bar.background_outline) |old| old.base.drop();
    bar.background_fallback = fallback;
    bar.background_outline = outline;
    bar.background_dirty = false;
    bar.background_material_active = false;
    presentBackground(bar, false);
}

/// The scene takes its own reference; both alternatives remain owned by the bar.
pub fn presentBackground(bar: *Taskbar, material_active: bool) void {
    const buf = (if (material_active) bar.background_outline else bar.background_fallback) orelse return;
    bar.buffer_node.node.setPosition(0, 0);
    bar.buffer_node.setBuffer(&buf.base);
    bar.buffer_node.setDestSize(bar.box.width + bar.bleed.x, bar.box.height + bar.bleed.y);
    bar.background_material_active = material_active;
}

fn backgroundPixel(bar: *Taskbar, px: f32, py: f32, scale: f32, fill: Color) Color {
    return shape.background(Color, .{
            .width = @floatFromInt(bar.box.width),
            .height = @floatFromInt(bar.box.height),
            .radius = shape.effectiveRadius(barRadius(), @min(bar.box.width, bar.box.height)),
            .outline = ui_theme.global.taskbar_outline_width,
            .flush = bar.flush,
            .top = bar.position == .top,
            .side = if (bar.position.vertical()) bar.position else null,
        }, px, py, scale, fill, Color.outline());
}

/// The glass effect whose blur colors the clock and the tray glyph layers
/// black or white (`sn.Buffer.setContrastEffect`): the bar's own, by serial,
/// and only while Clear Air shows. Every other material, the conventional
/// background and a bar without glass (serial 0) keep the theme color.
pub fn contrastEffect(
    preset: @import("../effects/popup_material.zig").Preset,
    presentation: @import("../effects/material_scene.zig").Material.Presentation,
    effect_serial: u64,
) u64 {
    return if (preset == .clear and presentation == .clear) effect_serial else 0;
}

/// Reconcile after reveal, independently of foreground raster dirt.
pub fn syncMaterial(bar: *Taskbar) void {
    const scene = @import("../effects/material_scene.zig");
    const glass = @import("../glass.zig");
    const config = bar.server.config.compositor;
    const look = scene.currentTaskbar(bar.server);
    if (!config.taskbar_material_enabled or look == null or bar.parked or bar.fullscreen_hidden or bar.buffer_node.opacity <= 0) {
        hideMaterial(bar);
        return;
    }
    if (bar.background_dirty or bar.background_outline == null) {
        prepareBackgroundPair(bar) catch {
            hideMaterial(bar);
            bar.background_dirty = true;
            bar.dirty = true;
            return;
        };
    }
    const output = @import("../Output.zig").fromWlr(bar.wlr_output) orelse {
        hideMaterial(bar);
        return;
    };
    const tint = Color.bar_fill();
    const result = bar.material.syncChecked(output, bar.buffer_node, .{
        .taskbar = true,
        .final = .{ .x = 0, .y = 0, .width = bar.box.width + bar.bleed.x, .height = bar.box.height + bar.bleed.y },
        .radius = shape.effectiveRadius(barRadius(), @min(bar.box.width, bar.box.height)),
        .fill = .{ tint.r, tint.g, tint.b, tint.a },
    });
    const active = result != .conventional;
    if (active != bar.background_material_active) presentBackground(bar, active);
    glass.Effect.setSigma(bar.glass_effect, if (active) look.?.blur else 0);
    // Read the serial every sync: a recreated effect is picked up at once, and a
    // stale one would only match nothing (theme color). The raster is untouched.
    const serial = contrastEffect(look.?.preset, result, glass.Effect.serial(bar.glass_effect));
    for (bar.chips.items) |*chip| {
        if (chip.title_glyph_node) |glyph| {
            const chosen = if (chip.title_split) serial else 0;
            glyph.setContrastEffect(chosen);
            traceTitleEffect(bar, chip, chosen);
        }
    }
    bar.clock_node.setContrastEffect(serial);
    bar.start_glyph_node.setContrastEffect(if (bar.start_split) serial else 0);
    for (bar.tray_glyph_nodes, bar.tray_split) |node, split| node.setContrastEffect(if (split) serial else 0);
}

pub fn hideMaterial(bar: *Taskbar) void {
    for (bar.chips.items) |*chip| {
        if (chip.title_glyph_node) |glyph| {
            glyph.setContrastEffect(0);
            traceTitleEffect(bar, chip, 0);
        }
    }
    bar.clock_node.setContrastEffect(0);
    bar.start_glyph_node.setContrastEffect(0);
    for (bar.tray_glyph_nodes) |node| node.setContrastEffect(0);
    bar.material.hide();
    if (bar.background_material_active) presentBackground(bar, false);
    @import("../glass.zig").Effect.setSigma(bar.glass_effect, 0);
}
