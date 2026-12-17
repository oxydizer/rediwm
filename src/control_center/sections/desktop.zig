const i18n = @import("i18n");
// Desktop mode settings. All tree storage belongs to the open panel.
const std = @import("std");
const panel = @import("../panel.zig");
const ui = @import("ui");
const W = ui.layout.Widget;
const gpa = @import("../../main.zig").gpa;

// Segmented callbacks carry no owner; the open panel's tree owns the widget.

const map_delays = [_]u32{ 1000, 1500, 2000, 3000, 5000 };
const map_delay_labels = [_]i18n.Message{ i18n.msg("1 second"), i18n.msg("1.5 seconds"), i18n.msg("2 seconds"), i18n.msg("3 seconds"), i18n.msg("5 seconds") };
const map_positions = [_]@import("../../mini_map_geometry.zig").Position{ .bottom_right, .bottom_center, .bottom_left };
const map_position_labels = [_]i18n.Message{ i18n.msg("Bottom right"), i18n.msg("Bottom center"), i18n.msg("Bottom left") };

const switch_ms = [_]u32{ 200, 400, 700, 1000, 1500, 2500 };
const switch_labels = [_][]const u8{ "0.2 s", "0.4 s", "0.7 s", "1 s", "1.5 s", "2.5 s" };

fn nearestSwitch(ms: u32) usize {
    var best: usize = 0;
    for (switch_ms, 0..) |candidate, i| {
        if (@abs(@as(i64, candidate) - ms) < @abs(@as(i64, switch_ms[best]) - ms)) best = i;
    }
    return best;
}

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    message: []const u8 = "",
    selected_workspace: u8 = 0,
    header_zone: ?u8 = null,
    picking_zone: ?u8 = null,
};

fn text(value: []const u8, size: f32, dim: bool) W {
    const palette = panel.palette();
    return .{ .kind = .{ .text = .{ .content = value, .font_size = size, .weight = if (dim) 400 else 600, .color = if (dim) palette.dim else palette.fg } } };
}

fn container(a: std.mem.Allocator, direction: ui.layout.Direction, items: []const W) !W {
    return .{ .kind = .container, .direction = direction, .gap = 12, .@"align" = .stretch, .width = .{ .flex = 1 }, .children = try a.dupe(W, items) };
}

fn card(a: std.mem.Allocator, items: []const W) !W {
    return panel.quietCard(try a.dupe(W, items));
}

pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    _ = section.arena.reset(.retain_capacity);
    section.root = tree(section, cc, section.arena.allocator()) catch panel.outOfMemory();
}

fn tree(self: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    if (self.header_zone) |id| {
        if (@import("../../hybrid_zones.zig").settings(&cc.server.world.workspaces, id) != null) {
            const section = @import("zone_wallpaper.zig");
            const items = [_]W{
                try section.controls(cc, a, id),
                .{ .kind = .{ .button = .{ .label = i18n.tr("Desktop settings"), .variant = .ghost, .on_click = section.back, .owner = cc } } },
                text(self.message, 12, true),
            };
            return card(a, items[0..if (self.message.len > 0) items.len else items.len - 1]);
        }
        self.header_zone = null;
    }
    const cfg = cc.server.config.compositor;
    const mode_items = [_]W{
        panel.sectionTitle(i18n.tr("Desktop mode")),
        .{ .name = "desktop_mode", .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&.{ i18n.msg("Classic"), i18n.msg("Canvas"), i18n.msg("Tiling"), i18n.msg("Scrolling") }), .selected = @backingInt(cfg.desktop_mode), .owner = cc, .on_change = modeChanged } }, .width = .{ .percent = 1 } },
        text(switch (cfg.desktop_mode) {
            .classic => i18n.tr("Move, resize and overlap windows."),
            .tiling => i18n.tr("Automatic tiles with a fixed view and Hyprland-style shortcuts. Drag tiles to rearrange; Super+V toggles floating."),
            .scrolling => i18n.tr("New windows open as columns on a strip that scrolls. Super+arrows move along it; Super+W changes a column's width."),
            .canvas => i18n.tr("Pan and zoom the canvas."),
        }, 12, true),
        .{ .name = "workspace_window_chrome", .kind = .{ .checkbox = .{ .label = i18n.tr("Show window chrome"), .checked = cfg.workspace_window_chrome, .owner = cc, .on_change = windowChromeChanged } }, .width = .{ .percent = 1 } },
    };
    const mode_card = try card(a, mode_items[0..if (cfg.desktop_mode.tiled()) mode_items.len else mode_items.len - 1]);
    const zone_id = if (cc.server.world.workspaces.active and self.selected_workspace != 0) self.selected_workspace else if (cc.server.getDefaultOutput()) |out| @max(1, out.workspace_id) else 1;
    const panorama_card = try @import("desktop_panorama.zig").build(cc, a);
    const zone_card = try zoneCard(cc, a, zone_id);
    const icons_card = try systemIconsCard(cc, a);
    if (cfg.desktop_mode.tiled()) return workspaceTree(self, cc, a, mode_card, panorama_card, zone_card, icons_card);
    if (cfg.desktop_mode == .classic) {
        const items = [_]W{ mode_card, icons_card, panorama_card, zone_card, text(self.message, 12, true) };
        const children = try a.dupe(W, items[0..if (self.message.len == 0) items.len - 1 else items.len]);
        if (self.message.len != 0) children[children.len - 1].grid_span = true;
        return panel.pageGrid(children);
    }
    const controls = try card(a, &.{
        panel.sectionTitle(i18n.tr("Minimum canvas zoom")),
        .{ .name = "camera_zoom_min", .kind = .{ .stepper = .{ .value = @floatFromInt(cfg.minimumZoomPercent()), .min = 1, .max = 100, .step = 1, .unit = "%", .owner = cc, .on_change = minimumZoomChanged } } },
        text(i18n.tr("The whole canvas fits at minimum zoom. At 100%, move the pointer to a screen edge to pan."), 12, true),
        text(i18n.tr("Edge scroll speed"), 13, false),
        .{ .name = "canvas_edge_scroll_speed", .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&.{ i18n.msg("Slow"), i18n.msg("Normal"), i18n.msg("Fast") }), .selected = @backingInt(cfg.canvas_edge_scroll_speed), .owner = cc, .on_change = edgeScrollSpeedChanged } }, .width = .{ .percent = 1 } },
        .{ .name = "canvas_scroll_grid", .kind = .{ .checkbox = .{ .label = i18n.tr("Show grid while scrolling"), .checked = cfg.canvas_scroll_grid, .owner = cc, .on_change = gridChanged } }, .width = .{ .percent = 1 } },
    });
    const switching = try card(a, &.{
        panel.sectionTitle(i18n.tr("Desktop Switching")),
        text(i18n.tr("How long Super + arrow keys take to slide to the next desktop."), 12, true),
        .{ .name = "desktop_switch_ms", .kind = .{ .segmented = .{ .labels = &switch_labels, .selected = nearestSwitch(cfg.desktop_switch_ms), .owner = cc, .on_change = &switchChanged } }, .width = .{ .percent = 1 } },
    });
    const map_on = cfg.mini_map_enabled;
    var map_toggle = try container(a, .row, &.{
        text(i18n.tr("Show mini map"), 13, false),
        .{ .name = "mini_map_enabled", .kind = .{ .toggle = .{ .on = map_on, .owner = cc, .on_change = &mapEnabledChanged } } },
    });
    map_toggle.justify = .space_between;
    map_toggle.@"align" = .center;
    var position_index: usize = 0;
    for (map_positions, 0..) |position, i| if (position == cfg.mini_map_position) {
        position_index = i;
    };
    var delay_index: usize = 0;
    for (map_delays, 0..) |delay, i| {
        if (@abs(@as(i64, delay) - cfg.mini_map_hide_ms) < @abs(@as(i64, map_delays[delay_index]) - cfg.mini_map_hide_ms)) delay_index = i;
    }
    const mini_map = try card(a, &.{
        panel.sectionTitle(i18n.tr("Mini Map")),
        text(i18n.tr("See your position while navigating. Drag the highlighted view to pan."), 12, true),
        map_toggle,
        try mapSelect(cc, a, i18n.tr("Position"), "mini_map_position", panel.translatedLabels(&map_position_labels), position_index, !map_on, &mapPositionChanged),
        try mapSelect(cc, a, i18n.tr("Hide after"), "mini_map_hide_ms", panel.translatedLabels(&map_delay_labels), delay_index, !map_on, &mapDelayChanged),
    });
    var fixed_row = try container(a, .row, &.{
        text(i18n.tr("Keep desktop icons in place"), 13, false),
        .{ .name = "desktop_icons_fixed", .kind = .{ .toggle = .{ .on = cfg.desktop_icons_fixed, .owner = cc, .on_change = &fixedChanged } } },
    });
    fixed_row.justify = .space_between;
    fixed_row.@"align" = .center;
    var root = try container(a, .column, &.{
        mode_card,
        icons_card,
        controls,
        panorama_card,
        zone_card,
        switching,
        mini_map,
        try card(a, &.{ fixed_row, text(i18n.tr("Keep icons fixed on screen while panning and zooming."), 12, true) }),
        text(i18n.tr("Dragging stops on release. Edges settle with a short animation."), 12, true),
        text(self.message, 12, true),
    });
    if (self.message.len == 0) root.children = root.children[0 .. root.children.len - 1];
    for (root.children) |*item| if (item.kind == .text) {
        item.grid_span = true;
    };
    return panel.pageGrid(root.children);
}

fn systemIconsCard(cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const settings = cc.server.config.desktop;
    const common = [_]W{
        panel.sectionTitle(i18n.tr("Desktop icons")),
        try panel.allocatedRow(a, i18n.tr("Show Home"), .{ .name = "show_home", .kind = .{ .toggle = .{
            .on = settings.show_home,
            .owner = cc,
            .on_change = showHomeChanged,
        } } }),
        try panel.allocatedRow(a, i18n.tr("Show Trash"), .{ .name = "show_trash", .kind = .{ .toggle = .{
            .on = settings.show_trash,
            .owner = cc,
            .on_change = showTrashChanged,
        } } }),
        try panel.allocatedRow(a, i18n.tr("Show mounted removable storage"), .{ .name = "show_mounted_volumes", .kind = .{ .toggle = .{
            .on = settings.show_mounted_volumes,
            .owner = cc,
            .on_change = showMountedVolumesChanged,
        } } }),
    };
    if (@import("builtin").os.tag != .linux) return card(a, &common);
    return card(a, &(common ++ [_]W{
        try panel.allocatedRow(a, i18n.tr("Automatically mount removable storage"), .{ .name = "automount_removable", .kind = .{ .toggle = .{
            .on = cc.server.config.automount_removable,
            .owner = cc,
            .on_change = automountChanged,
        } } }),
    }));
}

fn showHomeChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    saveIconVisibility(owner, "show_home", on);
}

fn showTrashChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    saveIconVisibility(owner, "show_trash", on);
}

fn automountChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (@import("builtin").os.tag != .linux) {
        cc.refresh();
        return;
    }
    @import("config").setting_save.saveAutomount(gpa, cc.server.io, cc.server.config.path, on) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    cc.server.config.automount_removable = on;
    @import("../../storage/session_owner.zig").configure(cc.server, on);
    cc.refresh();
}

fn showMountedVolumesChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    saveIconVisibility(owner, "show_mounted_volumes", on);
}

fn saveIconVisibility(owner: ?*anyopaque, comptime key: []const u8, on: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    @import("config").setting_save.saveDesktop(gpa, cc.server.io, cc.server.config.path, key, on) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    @field(cc.server.config.desktop, key) = on;
    cc.server.syncDesktop();
    if (cc.desktop.message.len != 0) {
        cc.desktop.message = "";
        cc.refresh();
    }
}

fn zoneCard(cc: *panel.ControlCenter, a: std.mem.Allocator, id: u8) !W {
    const pair = cc.server.world.workspaces.slots[id - 1].zones;
    const orientation: usize = if (pair) |found| if (found.orientation == .rows) @as(usize, 1) else 2 else 0;
    const items = [_]W{
        panel.sectionTitle(i18n.tr("Hybrid zones")),
        .{ .name = "zone_arrangement", .kind = .{ .segmented = .{ .labels = panel.translatedLabels(&.{ i18n.msg("Single"), i18n.msg("Top / bottom"), i18n.msg("Left / right") }), .selected = orientation, .owner = cc, .id = id, .on_change = zoneArrangement } }, .width = .{ .percent = 1 } },
        text(i18n.tr("Choose each zone’s layout and zoom in its header. Drag the divider to resize the zones."), 12, true),
        if (pair != null) try @import("zone_wallpaper.zig").controls(cc, a, id + @import("../../workspaces.zig").count) else undefined,
        if (pair != null) try @import("zone_wallpaper.zig").controls(cc, a, id) else undefined,
    };
    return card(a, items[0..if (pair != null) items.len else items.len - 2]);
}
fn zoneArrangement(raw: ?*anyopaque, id: usize, choice: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(raw orelse return));
    @import("../../hybrid_zones.zig").setArrangement(cc.server, @intCast(id), choice);
}
fn mapSelect(cc: *panel.ControlCenter, a: std.mem.Allocator, label: []const u8, name: []const u8, labels: []const []const u8, selected: usize, disabled: bool, callback: *const fn (?*anyopaque, usize, usize) void) !W {
    return panel.allocatedRow(a, label, .{
        .name = name,
        .kind = .{ .select = .{ .labels = labels, .selected = selected, .disabled = disabled, .owner = cc, .on_change = callback } },
    });
}

fn saveMap(owner: ?*anyopaque, comptime key: []const u8, value: @FieldType(@import("config").loader.CompositorConfig, key)) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, key, value) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    @field(cc.server.config.compositor, key) = value;
    cc.server.world.mini_map.reconfigure();
    cc.server.scheduleFrames();
    cc.desktop.message = "";
    cc.refresh();
}
fn mapEnabledChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    saveMap(owner, "mini_map_enabled", on);
}
fn mapPositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index < map_positions.len) saveMap(owner, "mini_map_position", map_positions[index]);
}
fn mapDelayChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index < map_delays.len) saveMap(owner, "mini_map_hide_ms", map_delays[index]);
}

fn fixedChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    saveCanvasSetting(owner, "desktop_icons_fixed", on);
}

fn gridChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    saveCanvasSetting(owner, "canvas_scroll_grid", on);
}

fn edgeScrollSpeedChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const speeds = std.enums.values(@import("config").types.CanvasEdgeScrollSpeed);
    if (index < speeds.len) saveCanvasSetting(owner, "canvas_edge_scroll_speed", speeds[index]);
}

fn saveCanvasSetting(owner: ?*anyopaque, comptime key: []const u8, value: @FieldType(@import("config").loader.CompositorConfig, key)) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, key, value) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    @field(cc.server.config.compositor, key) = value;
    cc.server.scheduleFrames();
    cc.desktop.message = "";
}

fn switchChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const ms = switch_ms[index];
    // The config watcher's reload rebuilds the camera_desktop curve.
    @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, "desktop_switch_ms", ms) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    cc.server.config.compositor.desktop_switch_ms = ms;
    if (cc.desktop.message.len != 0) {
        cc.desktop.message = "";
        cc.refresh();
    }
}

fn minimumZoomChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, "camera_zoom_min", value / 100) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    cc.desktop.message = "";
    // Apply through the same path even on systems without a file watcher.
    if (cc.server.config_watcher == null) @import("../../config_runtime/watcher.zig").reloadConfig(cc.server);
}

fn modeChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const modes = std.enums.values(@import("config").loader.DesktopMode);
    if (index >= modes.len) return;
    const mode = modes[index];
    @import("../../config_runtime/workspace_controls.zig").mode(cc.server, mode, true) catch {
        cc.desktop.message = i18n.tr("Could not save desktop mode.");
        cc.refresh();
    };
}

fn windowChromeChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    defer cc.refresh();
    @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, "workspace_window_chrome", on) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        return;
    };
    cc.desktop.message = "";
    cc.server.config.compositor.workspace_window_chrome = on;
    @import("../../config_runtime/workspace_controls.zig").refreshWindowChrome(cc.server);
}

const gaps = [_]u32{ 0, 4, 8, 12, 16, 24, 32 };
const gap_labels = [_][]const u8{ "0 px", "4 px", "8 px", "12 px", "16 px", "24 px", "32 px" };
fn workspaceTree(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator, mode_card: W, panorama_card: W, zone_card: W, icons_card: W) !W {
    const manager = &cc.server.world.workspaces;
    const id = if (section.selected_workspace > 0) section.selected_workspace else if (cc.server.getDefaultOutput()) |out| @max(1, out.workspace_id) else 1;
    section.selected_workspace = id;
    const labels = try a.alloc([]const u8, 32);
    for (labels, 0..) |*label, i| label.* = try i18n.allocPrint(a, i18n.tr("Workspace {n}"), .{ .n = i + 1 });
    const slot = manager.slots[id - 1];
    const layout_index: usize = switch (manager.layoutOf(id)) {
        .split => 0,
        .scrolling => 1,
        .floating => 2,
    };
    const workspace_card = try card(a, &.{
        panel.sectionTitle(i18n.tr("Workspace layout")),
        try mapSelect(cc, a, i18n.tr("Workspace"), "workspace_select", labels, id - 1, false, workspaceSelected),
        try mapSelect(cc, a, i18n.tr("Placement"), "workspace_layout", panel.translatedLabels(&.{ i18n.msg("Automatic tiling"), i18n.msg("Scrolling"), i18n.msg("Floating") }), layout_index, false, layoutChanged),
        text(if (slot.output) |out| try i18n.allocPrint(a, i18n.tr("Output: {name}"), .{ .name = std.mem.span(out.wlr_output.name) }) else i18n.tr("Assigned to the current output when first used."), 12, true),
        text(i18n.tr("Layouts and split sizes are saved for your next session."), 12, true),
    });
    var gap_index: usize = 0;
    const value = cc.server.config.compositor.windowGap();
    for (gaps, 0..) |candidate, i| if (@abs(@as(i64, candidate) - value) < @abs(@as(i64, gaps[gap_index]) - value)) {
        gap_index = i;
    };
    const spacing = try card(a, &.{
        panel.sectionTitle(i18n.tr("Window spacing")),
        try mapSelect(cc, a, try i18n.allocPrint(a, i18n.tr("Gap ({n} px)"), .{ .n = value }), "workspace_gap", &gap_labels, gap_index, false, gapChanged),
        text(i18n.tr("Applies to output edges and the space between automatic tiles."), 12, true),
    });
    // No list of apps here: choices are made from each window's menu.
    const floating = try card(a, &.{
        panel.sectionTitle(i18n.tr("Floating windows")),
        text(i18n.tr("Use the window menu or Super+V to float a window. “Always float this app” saves a choice for that app; patterns in floating_apps and [[window_rules]] still apply."), 12, true),
    });
    if (cc.server.config.compositor.desktop_mode == .scrolling)
        return container(a, .column, &.{ mode_card, icons_card, panorama_card, workspace_card, zone_card, try scrollingCard(cc, a), spacing, floating, text(section.message, 12, true) });
    return container(a, .column, &.{ mode_card, icons_card, panorama_card, workspace_card, zone_card, spacing, floating, text(section.message, 12, true) });
}

const column_widths = [_]f32{ 1.0 / 3.0, 0.5, 2.0 / 3.0, 1.0 };
const column_width_labels = [_]i18n.Message{ i18n.msg("One third"), i18n.msg("Half"), i18n.msg("Two thirds"), i18n.msg("Full width") };
const centers = [_]@import("config").types.ScrollCenter{ .never, .on_overflow, .always };
const center_labels = [_]i18n.Message{ i18n.msg("Never"), i18n.msg("When wider than the screen"), i18n.msg("Always") };

fn scrollingCard(cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const cfg = cc.server.config.compositor;
    var width_index: usize = 0;
    for (column_widths, 0..) |width, i| if (@abs(width - cfg.scroll_column_width) < @abs(column_widths[width_index] - cfg.scroll_column_width)) {
        width_index = i;
    };
    const center_index = std.mem.indexOfScalar(@import("config").types.ScrollCenter, &centers, cfg.scroll_center) orelse 1;
    return card(a, &.{
        panel.sectionTitle(i18n.tr("Scrolling")),
        try mapSelect(cc, a, i18n.tr("New column width"), "scroll_column_width", panel.translatedLabels(&column_width_labels), width_index, false, columnWidthChanged),
        try mapSelect(cc, a, i18n.tr("Center the focused column"), "scroll_center", panel.translatedLabels(&center_labels), center_index, false, centerChanged),
        text(i18n.tr("Super+W steps a column through the widths; Super+[ and Super+] move a window into the next column or out of its own."), 12, true),
    });
}
fn columnWidthChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index < column_widths.len) saveScrolling(owner, "scroll_column_width", column_widths[index]);
}
fn centerChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index < centers.len) saveScrolling(owner, "scroll_center", centers[index]);
}
fn saveScrolling(owner: ?*anyopaque, comptime key: []const u8, value: @FieldType(@import("config").loader.CompositorConfig, key)) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, key, value) catch {
        cc.desktop.message = i18n.tr("Could not save. Check the configuration file and try again.");
        cc.refresh();
        return;
    };
    @field(cc.server.config.compositor, key) = value;
    cc.server.world.workspaces.tiler.schedule(cc.server);
    cc.desktop.message = "";
    cc.refresh();
}
fn workspaceSelected(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (index >= 32) return;
    cc.desktop.selected_workspace = @intCast(index + 1);
    cc.refresh();
}
fn layoutChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const layouts = [_]@import("config").workspace_layout.Layout{ .split, .scrolling, .floating };
    if (index >= layouts.len) return;
    // The mode's own layout follows the mode again; others stay as chosen.
    const choice = layouts[index];
    const manager = &cc.server.world.workspaces;
    @import("../../config_runtime/workspace_controls.zig").layout(cc.server, cc.desktop.selected_workspace, if (choice == manager.defaultLayout()) null else choice);
}
fn gapChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (index >= gaps.len) return;
    @import("../../config_runtime/workspace_controls.zig").gap(cc.server, gaps[index], true) catch {
        cc.desktop.message = i18n.tr("Could not save window spacing.");
        cc.refresh();
    };
}
