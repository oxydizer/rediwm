const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const std = @import("std");
const panel = @import("../panel.zig");
const i18n = @import("i18n");
const ui = @import("ui");
const W = ui.layout.Widget;
const panorama = @import("../../world/panorama.zig");
const gpa = @import("../../main.zig").gpa;
const Setting = enum { panorama_angle, panorama_width, panorama_peripheral_height, panorama_height, panorama_zoom, panorama_peripheral_zoom };

pub fn build(cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const active = cc.server.world.panorama.requested();
    var toggle: W = .{ .kind = .{ .button = .{
        .label = if (active) i18n.tr("Exit Panorama") else i18n.tr("Enter Panorama"),
        .owner = cc,
        .on_click = toggleMode,
    } }, .width = .{ .fixed = 180 } };
    toggle.name = "panorama_mode";
    return .{
        .kind = .{ .rect = .{ .color = panel.palette().settings_card_bg, .radius = panel.palette().settings_card_radius, .border_width = 1, .border_color = panel.palette().border_soft, .relief = panel.palette().settings_card_relief } },
        .direction = .column,
        .gap = 10,
        .padding = ui.layout.Edges.all(14),
        .width = .{ .percent = 1 },
        .children = try a.dupe(W, &.{
            panel.sectionTitle(i18n.tr("Panorama Mode")),
            label(i18n.tr("Super+P toggles Panorama. Use windows directly in any pane. Drag a window by its titlebar into a side pane to maximize it there. Super+Left and Super+Right change the center workspace."), true),
            toggle,
            try slider(cc, a, .panorama_angle, i18n.tr("Perspective angle"), 0, 100),
            try slider(cc, a, .panorama_width, i18n.tr("Peripheral width"), 12, 30),
            try slider(cc, a, .panorama_peripheral_height, i18n.tr("Peripheral height"), 0, 100),
            try slider(cc, a, .panorama_height, i18n.tr("Overall height"), 50, 100),
            try slider(cc, a, .panorama_zoom, i18n.tr("Center zoom"), 60, 125),
            try slider(cc, a, .panorama_peripheral_zoom, i18n.tr("Peripheral zoom"), 60, 125),
        }),
    };
}

fn label(text: []const u8, dim: bool) W {
    const pal = panel.palette();
    return .{ .kind = .{ .text = .{ .content = text, .font_size = if (dim) 12 else 13, .color = if (dim) pal.dim else pal.fg } } };
}

fn slider(cc: *panel.ControlCenter, a: std.mem.Allocator, comptime setting: Setting, title: []const u8, min: f32, max: f32) !W {
    const name = @tagName(setting);
    const value = @field(cc.server.config.compositor, name);
    const value_text = if (setting == .panorama_angle and value == 0) i18n.tr("Flat") else try std.fmt.allocPrint(a, "{d}%", .{value});
    return .{
        .kind = .container,
        .direction = .column,
        .gap = 4,
        .width = .{ .percent = 1 },
        .children = try a.dupe(W, &.{
            .{ .kind = .container, .direction = .row, .justify = .space_between, .children = try a.dupe(W, &.{ label(title, false), ui.widgets.slider.valuePill(value_text, 13, panel.palette().dim) }) },
            .{ .name = name, .kind = .{ .slider = .{
                .style = .settings,
                .owner = cc,
                .id = @backingInt(setting),
                .value = @floatFromInt(value),
                .min = min,
                .max = max,
                .step = 1,
                .on_change = changed,
            } }, .width = .{ .percent = 1 } },
        }),
    };
}

fn toggleMode(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    panorama.toggle(cc.server);
}

fn changed(owner: ?*anyopaque, id: usize, value: f32) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const amount: u32 = @intFromFloat(@round(value));
    switch (@as(Setting, @fromBackingInt(@intCast(id)))) {
        inline else => |setting| apply(cc, @tagName(setting), amount),
    }
}

fn apply(cc: *panel.ControlCenter, comptime key: []const u8, value: u32) void {
    if (@field(cc.server.config.compositor, key) == value) return;
    // The view follows the drag. The file is written when the pointer is released.
    if (@import("../slider_live.zig").hold(cc, key)) {
        @field(cc.server.config.compositor, key) = value;
        cc.desktop.message = "";
        cc.server.world.panorama.sync(cc.server);
        cc.server.scheduleFrames();
        return;
    }
    const Completion = struct {
        fn done(server: *Server, saved: u32, result: anyerror!void) void {
            if (result) |_| {
                @field(server.config.compositor, key) = saved;
                server.world.panorama.sync(server);
                server.scheduleFrames();
                if (server.input.open_control_center) |settings| settings.desktop.message = "";
            } else |_| {
                if (server.input.open_control_center) |settings|
                    settings.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
            }
            if (server.input.open_control_center) |settings| settings.refresh();
        }
    };
    save_jobs.queueWith(cc.server, @import("config").setting_save.saveCompositor, .{ key, value }, .{}, value, Completion.done) catch |err|
        Completion.done(cc.server, value, err);
}
