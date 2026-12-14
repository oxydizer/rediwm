//! Independent popup and taskbar material selectors.
const std = @import("std");
const i18n = @import("i18n");
const Widget = @import("ui").layout.Widget;
const main = @import("../../main.zig");
const setting_save = @import("config").setting_save;
const types = @import("config").types;
const panel = @import("../panel.zig");
const appearance = @import("appearance.zig");
const Section = appearance.Section;
const section = @import("appearance_dock.zig").section;
const laser_scene = @import("../../effects/laser_scene.zig");

pub const px_popup_material_intensity = 28;
const px_taskbar = appearance.px_taskbar_material_intensity;
const popup_labels = [_]i18n.Message{ i18n.msg("None"), i18n.msg("Smoke"), i18n.msg("Frosted glass"), i18n.msg("Clear air") };
const taskbar_labels = [_]i18n.Message{ i18n.msg("None"), i18n.msg("Frosted glass"), i18n.msg("Clear air") };

fn selected(enabled: bool, preset: anytype) usize {
    return if (enabled) @as(usize, @backingInt(preset)) + 1 else 0;
}

pub fn build(out: *Section) Widget {
    const c = out.cc.server.config.compositor;
    out.material_preset_children = .{
        appearance.labelWidget(i18n.tr("Popup material")),
        .{ .name = "popup_material", .kind = .{ .select = .{ .labels = panel.translatedLabels(&popup_labels), .selected = selected(c.popup_material_enabled, c.popup_material), .owner = out, .on_change = &Selection("popup_material", types.PopupMaterial).changed } } },
    };
    out.taskbar_material_children = .{
        appearance.labelWidget(i18n.tr("Taskbar material")),
        .{ .name = "taskbar_material", .kind = .{ .select = .{ .labels = panel.translatedLabels(&taskbar_labels), .selected = selected(c.taskbar_material_enabled, c.taskbar_material), .owner = out, .on_change = &Selection("taskbar_material", types.TaskbarMaterial).changed } } },
    };
    out.material_animated_children = .{
        appearance.labelWidget(i18n.tr("Animate material")),
        .{ .name = "popup_material_animated", .kind = .{ .toggle = .{ .on = c.popup_material_animated, .disabled = !c.popup_material_enabled or c.popup_material != .smoke, .owner = out, .on_change = &onAnimatedChanged } } },
    };
    out.material_children = .{
        panel.sectionTitle(i18n.tr("Materials")),
        panel.settingRow(&out.material_preset_children),
        appearance.unitGroup(out, px_popup_material_intensity, i18n.tr("Popup material intensity"), c.popup_material_intensity * 100, 0, 100, 1, &Intensity("popup_material_intensity", px_popup_material_intensity).changed, "%"),
        panel.settingRow(&out.material_animated_children),
        panel.settingRow(&out.taskbar_material_children),
        appearance.unitGroup(out, px_taskbar, i18n.tr("Taskbar material intensity"), c.taskbar_material_intensity * 100, 0, 100, 1, &Intensity("taskbar_material_intensity", px_taskbar).changed, "%"),
    };
    out.px[px_popup_material_intensity].header_children[0].name = "popup_material_intensity";
    out.px[px_popup_material_intensity].header_children[0].kind.slider.disabled = !c.popup_material_enabled;
    out.px[px_taskbar].header_children[0].name = "taskbar_material_intensity";
    out.px[px_taskbar].header_children[0].kind.slider.disabled = !c.taskbar_material_enabled;
    return .{ .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .children = &out.material_children };
}

fn Selection(comptime key: []const u8, comptime Preset: type) type {
    return struct {
        fn changed(owner: ?*anyopaque, _: usize, index: usize) void {
            if (index > @typeInfo(Preset).@"enum".field_names.len) return;
            const self = section(owner);
            const server = self.cc.server;
            const c = &server.config.compositor;
            const preset: ?Preset = if (index == 0) null else @fromBackingInt(@intCast(index - 1));
            const control = if (comptime std.mem.eql(u8, key, "popup_material")) &self.material_preset_children[1] else &self.taskbar_material_children[1];
            setting_save.saveMaterial(main.gpa, server.io, server.config.path, key, preset) catch |err| {
                std.log.warn("could not save {s}: {}", .{ key, err });
                control.kind.select.selected = selected(@field(c.*, key ++ "_enabled"), @field(c.*, key));
                control.markDirty();
                return;
            };
            const was_wanted = laser_scene.wanted(c.*);
            @field(c.*, key ++ "_enabled") = preset != null;
            if (preset) |value| @field(c.*, key) = value;
            if (laser_scene.wanted(c.*) != was_wanted) @import("../../effects/window_move.zig").configure(server);
            if (comptime std.mem.eql(u8, key, "taskbar_material")) server.refreshTaskbarsGeometry();
            const popup_slider = &self.px[px_popup_material_intensity].header_children[0];
            popup_slider.kind.slider.disabled = !c.popup_material_enabled;
            popup_slider.markDirty();
            const taskbar_slider = &self.px[px_taskbar].header_children[0];
            taskbar_slider.kind.slider.disabled = !c.taskbar_material_enabled;
            taskbar_slider.markDirty();
            self.material_animated_children[1].kind.toggle.disabled = !c.popup_material_enabled or c.popup_material != .smoke;
            self.material_animated_children[1].markDirty();
            @import("appearance_projection.zig").syncSmokeControls(self, c.popup_material_enabled);
            server.scheduleFrames();
        }
    };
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

fn Intensity(comptime key: []const u8, comptime idx: usize) type {
    return struct {
        fn changed(owner: ?*anyopaque, _: usize, raw: f32) void {
            const self = section(owner);
            const server = self.cc.server;
            const value = @round(raw) / 100;
            if (@field(server.config.compositor, key) == value) return;
            @field(server.config.compositor, key) = value;
            const control = &self.px[idx];
            control.updateValue(std.fmt.bufPrint(&control.value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(raw)))}) catch "?");
            server.scheduleFrames();
            if (@import("../slider_live.zig").hold(self.cc, key)) return;
            setting_save.saveCompositor(main.gpa, server.io, server.config.path, key, value) catch |err| {
                std.log.warn("could not save {s}: {}", .{ key, err });
            };
        }
    };
}
