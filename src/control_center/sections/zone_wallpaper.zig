//! Wallpaper controls for the two zones of the selected workspace.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const picker = @import("../folder_picker.zig");
const types = @import("../../ipc/protocol_settings.zig");
const count = @import("config").workspace_layout.workspace_count;
const CC = panel.ControlCenter;
const W = ui.layout.Widget;

fn chooseName(first: bool) []const u8 {
    return if (first) "zone_a_wallpaper" else "zone_b_wallpaper";
}

/// Slots above `count` are the first zones, of workspace `id - count`.
fn ownerOf(id: u8) u8 {
    return if (id > count) id - count else id;
}

pub fn zoneOf(cc: *CC, id: u8) ?types.Zone {
    if (id == 0 or id > 2 * count or !cc.server.state.workspaces.active) return null;
    const pair = cc.server.workspace(ownerOf(id)).zones orelse return null;
    return pair[if (id > count) 0 else 1];
}

pub fn show(cc: *CC, id: u8) void {
    if (zoneOf(cc, id) == null) return;
    cc.desktop.selected_workspace = ownerOf(id);
    cc.desktop.header_zone = id;
    cc.desktop.message = "";
    cc.search.destination = null;
    cc.selectPage(.desktop);
}

pub fn controls(cc: *CC, a: std.mem.Allocator, id: u8) !W {
    const first = id > count;
    const zone = zoneOf(cc, id) orelse return error.NoZone;
    const path = zone.wallpaper;
    const busy = picker.running();
    const title = if (first) i18n.tr("Zone A wallpaper") else i18n.tr("Zone B wallpaper");
    const failed = zone.wallpaper_failed;
    const description = if (failed) i18n.tr("Could not load this wallpaper.") else if (path) |value| try a.dupe(u8, std.fs.path.basename(value)) else i18n.tr("Desktop wallpaper");
    const buttons = try a.dupe(W, &.{
        .{ .name = chooseName(first), .kind = .{ .button = .{ .label = i18n.tr("Choose image…"), .on_click = choose, .owner = cc, .id = id, .state = if (busy) .disabled else .idle } } },
        .{ .name = if (first) "zone_a_wallpaper_reset" else "zone_b_wallpaper_reset", .kind = .{ .button = .{ .label = i18n.tr("Use desktop wallpaper"), .on_click = reset, .owner = cc, .id = id, .state = if (path == null or busy) .disabled else .idle } } },
    });
    return .{ .kind = .container, .direction = .column, .gap = 5, .children = try a.dupe(W, &.{
        panel.sectionTitle(title),
        panel.label(description, 12, true),
        .{ .kind = .container, .direction = if (cc.panel_box.width < 480) .column else .row, .gap = 6, .children = buttons },
    }) };
}

pub fn back(raw: ?*anyopaque, _: usize) void {
    const cc: *CC = @ptrCast(@alignCast(raw orelse return));
    cc.desktop.header_zone = null;
    cc.refresh();
}

fn choose(raw: ?*anyopaque, id: usize) void {
    const cc: *CC = @ptrCast(@alignCast(raw orelse return));
    const zone = zoneOf(cc, @intCast(id)) orelse return;
    picker.startWithOptions(cc.server, .{
        .title = if (id > count) i18n.tr("Zone A wallpaper") else i18n.tr("Zone B wallpaper"),
        .accept_label = i18n.tr("Use wallpaper"),
        .current_folder = if (zone.wallpaper) |value| std.fs.path.dirname(value) orelse "" else "",
        .filters = &.{.{ .name = i18n.tr("Wallpaper images"), .rules = &.{
            .{ .kind = 1, .value = "image/png" }, .{ .kind = 1, .value = "image/jpeg" }, .{ .kind = 1, .value = "image/webp" },
        } }},
    }, cc, chosen) catch {
        cc.desktop.message = i18n.tr("Could not open the file chooser.");
        cc.refresh();
        return;
    };
    cc.desktop.picking_zone = @intCast(id);
    cc.refresh();
}

fn chosen(raw: ?*anyopaque, path: ?[]const u8) void {
    const cc: *CC = @ptrCast(@alignCast(raw orelse return));
    const id = cc.desktop.picking_zone orelse return;
    cc.desktop.picking_zone = null;
    if (path) |value| {
        if (std.fs.path.isAbsolute(value) and value.len <= std.fs.max_path_bytes) set(cc, id, value);
    }
    cc.refresh();
}

fn reset(raw: ?*anyopaque, id: usize) void {
    const cc: *CC = @ptrCast(@alignCast(raw orelse return));
    set(cc, @intCast(id), null);
}

fn set(cc: *CC, id: u8, path: ?[]const u8) void {
    cc.desktop.message = "";
    cc.server.link.act(.{ .zone_wallpaper = .{ .zone = id, .path = path } }, null);
}
