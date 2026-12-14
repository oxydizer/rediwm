//! The Appearance page's Popup backgrounds section: shader materials behind
//! the Start menu's and taskbar popups' controls (`effects/popup_material.zig`),
//! with or without the laser projection. Every control saves one
//! `[compositor]` key and applies at once: an open surface's material reads
//! it every frame, and surfaces painted afterwards leave out their fill. Off,
//! popups are solid, the chosen preset is kept and the other controls are
//! disabled, the projection's haze and drift sliders with them: smoke is a
//! popup background effect.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const Widget = ui.layout.Widget;
const main = @import("../../main.zig");
const setting_save = @import("config").setting_save;
const PopupMaterial = @import("config").types.PopupMaterial;
const panel = @import("../panel.zig");
const appearance = @import("appearance.zig");
const Section = appearance.Section;
const labelWidget = appearance.labelWidget;
const unitGroup = appearance.unitGroup;
const section = @import("appearance_dock.zig").section;
const laser_scene = @import("../../effects/laser_scene.zig");

pub const px_popup_material_intensity = 28;

/// Preset names in `PopupMaterial` order.
const preset_labels = [_]i18n.Message{ i18n.msg("Smoke"), i18n.msg("Frosted glass"), i18n.msg("Clear air") };

comptime {
    std.debug.assert(preset_labels.len == @typeInfo(PopupMaterial).@"enum".field_names.len);
}

pub fn build(out: *Section) Widget {
    const config = out.cc.server.config.compositor;
    const off = !config.popup_material_enabled;
    out.material_enabled_children = .{
        labelWidget(i18n.tr("Popup background effects")),
        .{ .name = "popup_material_enabled", .kind = .{ .toggle = .{ .on = config.popup_material_enabled, .owner = out, .on_change = &onEnabledChanged } } },
    };
    out.material_preset_children = .{
        labelWidget(i18n.tr("Material")),
        .{ .name = "popup_material", .kind = .{ .select = .{ .labels = panel.translatedLabels(&preset_labels), .selected = @backingInt(config.popup_material), .disabled = off, .owner = out, .on_change = &onPresetChanged } } },
    };
    out.material_animated_children = .{
        labelWidget(i18n.tr("Animate material")),
        .{ .name = "popup_material_animated", .kind = .{ .toggle = .{ .on = config.popup_material_animated, .disabled = off, .owner = out, .on_change = &onAnimatedChanged } } },
    };
    out.material_children[0] = panel.sectionTitle(i18n.tr("Popup backgrounds"));
    out.material_children[1] = panel.settingRow(&out.material_enabled_children);
    out.material_children[2] = panel.settingRow(&out.material_preset_children);
    out.material_children[3] = unitGroup(out, px_popup_material_intensity, i18n.tr("Material intensity"), config.popup_material_intensity * 100, 0, 100, 1, &onIntensityChanged, "%");
    const intensity = &out.px[px_popup_material_intensity].header_children[0];
    intensity.name = "popup_material_intensity";
    intensity.kind.slider.disabled = off;
    out.material_children[4] = panel.settingRow(&out.material_animated_children);
    return .{ .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .children = &out.material_children };
}

/// Enable or disable the controls that depend on the switch.
fn syncDependents(self: *Section, on: bool) void {
    self.material_preset_children[1].kind.select.disabled = !on;
    self.material_preset_children[1].kind.select.open = false;
    self.material_preset_children[1].markDirty();
    self.px[px_popup_material_intensity].header_children[0].kind.slider.disabled = !on;
    self.px[px_popup_material_intensity].header_children[0].markDirty();
    self.material_animated_children[1].kind.toggle.disabled = !on;
    self.material_animated_children[1].markDirty();
    @import("appearance_projection.zig").syncSmokeControls(self, on);
}

fn onEnabledChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "popup_material_enabled", on) catch |err| {
        std.log.warn("could not save popup_material_enabled: {}", .{err});
        self.material_enabled_children[1].kind.toggle.on = server.config.compositor.popup_material_enabled;
        self.material_enabled_children[1].markDirty();
        return;
    };
    const was_wanted = laser_scene.wanted(server.config.compositor);
    server.config.compositor.popup_material_enabled = on;
    syncDependents(self, on);
    // The ribbon program follows whether anything needs it.
    if (laser_scene.wanted(server.config.compositor) != was_wanted) @import("../../effects/window_move.zig").configure(server);
    server.scheduleFrames();
}

fn onPresetChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index >= preset_labels.len) return;
    const self = section(owner);
    const server = self.cc.server;
    const preset: PopupMaterial = @fromBackingInt(@intCast(index));
    if (preset == server.config.compositor.popup_material) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "popup_material", preset) catch |err| {
        std.log.warn("could not save popup_material: {}", .{err});
        self.material_preset_children[1].kind.select.selected = @backingInt(server.config.compositor.popup_material);
        self.material_preset_children[1].markDirty();
        return;
    };
    server.config.compositor.popup_material = preset;
    server.scheduleFrames();
}

fn onAnimatedChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "popup_material_animated", on) catch |err| {
        std.log.warn("could not save popup_material_animated: {}", .{err});
        self.material_animated_children[1].kind.toggle.on = server.config.compositor.popup_material_animated;
        self.material_animated_children[1].markDirty();
        return;
    };
    server.config.compositor.popup_material_animated = on;
    server.scheduleFrames();
}

fn onIntensityChanged(owner: ?*anyopaque, _: usize, raw: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    const value = @round(raw) / 100;
    if (server.config.compositor.popup_material_intensity == value) return;
    server.config.compositor.popup_material_intensity = value;
    const control = &self.px[px_popup_material_intensity];
    control.header_children[1].kind.text.content = std.fmt.bufPrint(&control.value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(raw)))}) catch "?";
    control.header_children[1].markDirty();
    server.scheduleFrames();
    if (@import("../slider_live.zig").hold(self.cc, "popup_material_intensity")) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "popup_material_intensity", value) catch |err| {
        std.log.warn("could not save popup_material_intensity: {}", .{err});
    };
}

pub fn onTaskbarEnabledChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "taskbar_material_enabled", on) catch |err| {
        std.log.warn("could not save taskbar_material_enabled: {}", .{err});
        self.taskbar_material_children[1].kind.toggle.on = server.config.compositor.taskbar_material_enabled;
        self.taskbar_material_children[1].markDirty();
        return;
    };
    server.config.compositor.taskbar_material_enabled = on;
    server.refreshTaskbarsGeometry();
    server.scheduleFrames();
}
