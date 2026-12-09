//! Wallpaper controls for the two zones of the selected workspace.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const gpa = @import("../../main.zig").gpa;
const panel = @import("../panel.zig");
const picker = @import("../folder_picker.zig");
const zones = @import("../../hybrid_zones.zig");
const ws = @import("../../workspaces.zig");
const CC = panel.ControlCenter;
const W = ui.layout.Widget;

fn chooseName(first: bool) []const u8 {
    return if (first) "zone_a_wallpaper" else "zone_b_wallpaper";
}

pub fn open(out: *@import("../../Output.zig"), id: u8) void {
    if (out.server.input.open_control_center) |cc| if (cc.is_welcome) return @import("../welcome.zig").openZoneSettings(cc, id);
    out.toggleControlCenter();
    if (out.server.input.open_control_center) |cc| show(cc, id);
}

pub fn show(cc: *CC, id: u8) void {
    if (zones.settings(&cc.server.world.workspaces, id) == null) return;
    cc.desktop.selected_workspace = zones.owner(id);
    cc.desktop.header_zone = id;
    cc.desktop.message = "";
    cc.search.destination = null;
    cc.selectPage(.desktop);
}

pub fn controls(cc: *CC, a: std.mem.Allocator, id: u8) !W {
    const first = id > ws.count;
    const manager = &cc.server.world.workspaces;
    const path = zones.settings(manager, id).?.wallpaper;
    const busy = picker.running();
    const title = if (first) i18n.tr("Zone A wallpaper") else i18n.tr("Zone B wallpaper");
    const failed = if (path) |value| blk: {
        const out = manager.slots[zones.owner(id) - 1].output orelse break :blk false;
        break :blk out.workspace_id == zones.owner(id) and out.zone_headers.wallpapers.forZone(id).failed(value);
    } else false;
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
    const zone = zones.settings(&cc.server.world.workspaces, @intCast(id)) orelse return;
    picker.startWithOptions(cc.server, .{
        .title = if (id > ws.count) i18n.tr("Zone A wallpaper") else i18n.tr("Zone B wallpaper"),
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

pub fn workspaceMerged(cc: *CC, id: u8) void {
    if (cc.desktop.header_zone) |slot| if (zones.owner(slot) == id) {
        cc.desktop.header_zone = null;
    };
    if (cc.desktop.picking_zone) |slot| if (zones.owner(slot) == id) {
        picker.cancelFor(cc);
        cc.desktop.picking_zone = null;
    };
}

fn reset(raw: ?*anyopaque, id: usize) void {
    const cc: *CC = @ptrCast(@alignCast(raw orelse return));
    set(cc, @intCast(id), null);
}

fn set(cc: *CC, id: u8, path: ?[]const u8) void {
    const server = cc.server;
    const manager = &server.world.workspaces;
    const zone = zones.edit(manager, id) orelse return;
    const owned = if (path) |value| gpa.dupe(u8, value) catch return else null;
    if (zone.wallpaper) |old| gpa.free(old);
    zone.wallpaper = owned;
    if (manager.slots[zones.owner(id) - 1].output) |out| {
        if (out.workspace_id == zones.owner(id)) out.zone_headers.wallpapers.forZone(id).clear();
    }
    if (server.layout_autosave) |save| save.touch(&.{zones.owner(id)});
    cc.desktop.message = "";
    cc.refresh();
    server.scheduleFrames();
}
