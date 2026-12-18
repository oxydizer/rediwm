//! The Appearance page's Taskbar & previews section: live window previews and
//! the laser projection of taskbar popups and the start menu
//! (`effects/laser.zig`). Every control saves one `[compositor]` key and
//! applies at once: the beam reads its look every frame, previews and popups
//! opened afterwards take the new size and surface.
const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const Widget = ui.layout.Widget;
const main = @import("../../main.zig");
const setting_save = @import("config").setting_save;
const loader = @import("config").loader;
const PreviewSize = @import("config").types.PreviewSize;
const panel = @import("../panel.zig");
const appearance = @import("appearance.zig");
const Section = appearance.Section;
const labelWidget = appearance.labelWidget;
const unitGroup = appearance.unitGroup;
const section = @import("appearance_dock.zig").section;

pub const px_projection_opacity = 22;
pub const px_projection_intensity = 23;
pub const px_projection_haze = 24;
pub const px_projection_drift = 25;
pub const px_projection_duration = 26;
pub const px_projection_blur = 27;

fn toggleRow(children: *[2]Widget, label: []const u8, name: []const u8, on: bool, out: *Section, on_change: *const fn (?*anyopaque, usize, bool) void) Widget {
    children.* = .{ labelWidget(label), .{ .name = name, .kind = .{ .toggle = .{ .on = on, .owner = out, .on_change = on_change } } } };
    return panel.settingRow(children);
}

pub fn build(out: *Section) Widget {
    const config = out.cc.server.config.compositor;
    out.projection_children[0] = panel.sectionTitle(i18n.tr("Popup projection"));
    out.projection_children[1] = toggleRow(&out.taskbar_previews_children, i18n.tr("Live window previews"), "taskbar_previews", config.taskbar_previews, out, &Toggle("taskbar_previews", "taskbar_previews_children").changed);
    out.preview_size_children = .{
        labelWidget(i18n.tr("Preview size")),
        .{ .name = "preview_size", .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&.{ i18n.msg("Compact"), i18n.msg("Balanced"), i18n.msg("Detailed"), i18n.msg("Quarter") }), .selected = @backingInt(config.preview_size), .owner = out, .on_change = &onPreviewSizeChanged } } },
    };
    out.projection_children[2] = panel.settingRow(&out.preview_size_children);
    out.projection_children[3] = toggleRow(&out.popup_projection_children, i18n.tr("Project taskbar popups"), "popup_projection", config.popup_projection, out, &Toggle("popup_projection", "popup_projection_children").changed);
    out.projection_children[4] = toggleRow(&out.start_projection_children, i18n.tr("Project the start menu"), "start_projection", config.start_projection, out, &Toggle("start_projection", "start_projection_children").changed);
    out.projection_children[12] = segmentedRow(&out.projection_opening_children, i18n.tr("Opening"), "projection_opening", &.{ i18n.msg("Grow"), i18n.msg("Scan in") }, @backingInt(config.projection_opening), out, &EnumChoice("projection_opening", "projection_opening_children").changed);
    out.projection_children[5] = unitGroup(out, px_projection_opacity, i18n.tr("Projected surface opacity"), config.projection_surface_opacity * 100, 55, 92, 1, &Slider(px_projection_opacity, "projection_surface_opacity", 100, "%").changed, "%");
    out.projection_children[6] = unitGroup(out, px_projection_intensity, i18n.tr("Beam intensity"), config.projection_beam_intensity * 100, 8, 100, 1, &Slider(px_projection_intensity, "projection_beam_intensity", 100, "%").changed, "%");
    out.projection_children[7] = unitGroup(out, px_projection_haze, i18n.tr("Haze density"), config.projection_haze * 100, 0, 100, 1, &Slider(px_projection_haze, "projection_haze", 100, "%").changed, "%");
    out.projection_children[8] = unitGroup(out, px_projection_drift, i18n.tr("Smoke drift speed"), config.projection_drift_speed * 100, 20, 200, 5, &Slider(px_projection_drift, "projection_drift_speed", 100, "%").changed, "%");
    out.projection_children[9] = unitGroup(out, px_projection_duration, i18n.tr("Projection time"), @floatFromInt(config.projection_duration_ms), 140, 360, 5, &Slider(px_projection_duration, "projection_duration_ms", 1, "ms").changed, "ms");
    out.projection_children[10] = unitGroup(out, px_projection_blur, i18n.tr("Backdrop blur"), config.projection_blur, 0, 32, 1, &Slider(px_projection_blur, "projection_blur", 1, "px").changed, "px");
    out.projection_children[11] = toggleRow(&out.projection_sheen_children, i18n.tr("Optical sheen"), "projection_sheen", config.projection_sheen, out, &Toggle("projection_sheen", "projection_sheen_children").changed);
    out.projection_children[13] = toggleRow(&out.projection_outline_trace_children, i18n.tr("Outline trace"), "projection_outline_trace", config.projection_outline_trace, out, &Toggle("projection_outline_trace", "projection_outline_trace_children").changed);
    out.projection_children[14] = toggleRow(&out.projection_beams_children, i18n.tr("Smoke"), "projection_beams", config.projection_beams, out, &Toggle("projection_beams", "projection_beams_children").changed);
    out.projection_children[15] = toggleRow(&out.projection_widget_focus_children, i18n.tr("Project the hovered control"), "projection_widget_focus", config.projection_widget_focus, out, &Toggle("projection_widget_focus", "projection_widget_focus_children").changed);
    out.projection_children[16] = toggleRow(&out.text_field_focus_trace_children, i18n.tr("Text field focus trace"), "text_field_focus_trace", config.text_field_focus_trace, out, &Toggle("text_field_focus_trace", "text_field_focus_trace_children").changed);
    syncWidgetFocus(out);
    const slider_names = .{
        .{ px_projection_opacity, "projection_surface_opacity" },
        .{ px_projection_intensity, "projection_beam_intensity" },
        .{ px_projection_haze, "projection_haze" },
        .{ px_projection_drift, "projection_drift_speed" },
        .{ px_projection_duration, "projection_duration_ms" },
        .{ px_projection_blur, "projection_blur" },
    };
    inline for (slider_names) |entry| out.px[entry[0]].header_children[0].name = entry[1];
    syncSmokeControls(out, config.popup_material_enabled);
    // Keep motion together before the surface and beam appearance controls.
    for ([_]usize{ 12, 13, 16, 5, 6, 7, 8, 9, 10, 11 }, &out.projection_details) |index, *detail|
        detail.* = out.projection_children[index];
    out.projection_main[0] = out.projection_children[0];
    out.projection_main[1] = out.projection_children[3];
    out.projection_main[2] = out.projection_children[4];
    out.projection_main[3] = out.projection_children[14];
    out.projection_main[4] = out.projection_children[15];
    out.projection_main[5] = out.projection_advanced.advanced(out.cc, .projection_advanced, .{
        .kind = .container,
        .direction = .column,
        .gap = panel.metrics.row_gap,
        .width = .{ .percent = 1 },
        .children = &out.projection_details,
    });
    return .{ .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .children = &out.projection_main };
}

fn segmentedRow(children: *[2]Widget, label: []const u8, name: []const u8, comptime labels: []const i18n.Message, selected: usize, out: *Section, on_change: *const fn (?*anyopaque, usize, usize) void) Widget {
    children.* = .{
        labelWidget(label),
        .{ .name = name, .kind = .{ .segmented = .{ .labels = panel.translatedLabels(labels), .selected = selected, .owner = out, .on_change = on_change } } },
    };
    return panel.settingRow(children);
}

/// A segmented control over an enum `[compositor] key`, in declaration order.
fn EnumChoice(comptime key: []const u8, comptime _: []const u8) type {
    return struct {
        fn changed(owner: ?*anyopaque, _: usize, index: usize) void {
            const self = section(owner);
            const server = self.cc.server;
            const Value = @FieldType(loader.CompositorConfig, key);
            if (index >= @typeInfo(Value).@"enum".field_names.len) return;
            const value: Value = @fromBackingInt(@intCast(index));
            save_jobs.queueWith(server, setting_save.saveCompositor, .{ key, value }, .{}, value, done) catch |err|
                done(server, value, err);
        }

        fn done(server: *Server, value: @FieldType(loader.CompositorConfig, key), result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save " ++ key ++ ": {}", .{err});
                if (server.input.open_control_center) |cc| cc.refresh();
                return;
            };
            @field(server.config.compositor, key) = value;
            @import("../../taskbar/preview.zig").closeAll(server);
            server.scheduleFrames();
        }
    };
}

/// Haze and drift also control the independent hovered-control cone.
pub fn syncSmokeControls(out: *Section, materials_on: bool) void {
    const config = out.cc.server.config.compositor;
    const enabled = materials_on or (config.projection_widget_focus and
        (config.start_projection or config.popup_projection));
    for ([_]usize{ px_projection_haze, px_projection_drift }) |idx| {
        const slider = &out.px[idx].header_children[0];
        if (slider.kind.slider.disabled == !enabled) continue;
        slider.kind.slider.disabled = !enabled;
        slider.markDirty();
    }
}

/// Widget projection needs a projected surface to project from.
fn syncWidgetFocus(out: *Section) void {
    const config = out.cc.server.config.compositor;
    const toggle = &out.projection_widget_focus_children[1];
    const disabled = !(config.popup_projection or config.start_projection);
    if (toggle.kind.toggle.disabled == disabled) return;
    toggle.kind.toggle.disabled = disabled;
    toggle.markDirty();
}

/// The ribbon program follows whether any projection is on; the rest is read live.
fn applied(server: anytype, was_wanted: bool) void {
    const laser_scene = @import("../../effects/laser_scene.zig");
    if (laser_scene.wanted(server.config.compositor) != was_wanted) @import("../../effects/window_move.zig").configure(server);
    server.scheduleFrames();
}

fn Toggle(comptime key: []const u8, comptime _: []const u8) type {
    return struct {
        fn changed(owner: ?*anyopaque, _: usize, on: bool) void {
            const self = section(owner);
            const server = self.cc.server;
            save_jobs.queueWith(server, setting_save.saveCompositor, .{ key, on }, .{}, on, done) catch |err|
                done(server, on, err);
        }

        fn done(server: *Server, enabled: bool, result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save " ++ key ++ ": {}", .{err});
                if (server.input.open_control_center) |cc| cc.refresh();
                return;
            };
            const was = @import("../../effects/laser_scene.zig").wanted(server.config.compositor);
            @field(server.config.compositor, key) = enabled;
            if (comptime @import("../../taskbar/preview.zig").settingAffectsPreview(key)) @import("../../taskbar/preview.zig").closeAll(server);
            if (server.input.open_control_center) |cc| {
                syncWidgetFocus(&cc.appearance);
                syncSmokeControls(&cc.appearance, server.config.compositor.popup_material_enabled);
            }
            applied(server, was);
        }
    };
}

/// A slider over `[compositor] key`, shown as `value * scale` in `unit`.
fn Slider(comptime idx: usize, comptime key: []const u8, comptime scale: f32, comptime unit: []const u8) type {
    return struct {
        fn changed(owner: ?*anyopaque, _: usize, raw: f32) void {
            const self = section(owner);
            const server = self.cc.server;
            const Value = @FieldType(loader.CompositorConfig, key);
            const value: Value = if (Value == u32) @intFromFloat(@round(raw)) else @round(raw) / scale;
            if (@field(server.config.compositor, key) == value) return;
            @field(server.config.compositor, key) = value;
            @import("../../taskbar/preview.zig").closeAll(server);
            self.px[idx].header_children[1].kind.text.content = std.fmt.bufPrint(&self.px[idx].value_buf, "{d}" ++ unit, .{@as(i32, @intFromFloat(@round(raw)))}) catch "?";
            self.px[idx].header_children[1].markDirty();
            server.scheduleFrames();
            if (@import("../slider_live.zig").hold(self.cc, key)) return;
            save_jobs.queue(server, setting_save.saveCompositor, .{ key, value }, .{}) catch |err| {
                std.log.warn("could not save " ++ key ++ ": {}", .{err});
            };
        }
    };
}

fn onPreviewSizeChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index >= @typeInfo(PreviewSize).@"enum".field_names.len) return;
    const server = section(owner).cc.server;
    const size: PreviewSize = @fromBackingInt(@intCast(index));
    save_jobs.queueWith(server, setting_save.saveCompositor, .{ "preview_size", size }, .{}, size, previewSizeSaved) catch |err|
        previewSizeSaved(server, size, err);
}

fn previewSizeSaved(server: *Server, value: PreviewSize, result: anyerror!void) void {
    if (result) |_| {
        server.config.compositor.preview_size = value;
        @import("../../taskbar/preview.zig").closeAll(server);
        server.scheduleFrames();
    } else |err| {
        std.log.warn("could not save preview size: {}", .{err});
        if (server.input.open_control_center) |cc| cc.refresh();
    }
}
