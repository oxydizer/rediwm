//! Native observation epochs, waits and presentation receipts.

const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const workspace = @import("native_workspace.zig");
const Desktop = @import("native_ipc.zig");
const appliedBox = Desktop.appliedBox;
const settingsWindow = Desktop.settingsWindow;
const headName = Desktop.headName;

/// The ordinary window observations share the seat/lock generation fence
/// but don't require any synthetic input or capture authorization.
pub fn windowEpoch(context: *anyopaque) !u64 {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (host.session_locked or scene.locker != null) return error.SessionLocked;
    if (scene.capture_suspended or scene.head_count == 0 or scene.seat == null or !scene.seat.*.active or scene.publish == null) return error.Unavailable;
    return scene.capture_epoch;
}

pub fn epoch(context: *anyopaque) !u64 {
    const generation = try windowEpoch(context);
    const host = Host.from(context);
    if (host.preferences == null or !host.preferences.?.ipc.automation) return error.AutomationDisabled;
    return generation;
}

pub fn launchEpoch(host: *Host) !u64 {
    if (!@import("native_test_motion.zig").isolatedFixture(host)) return error.PermissionDenied;
    return try epoch(host);
}

pub fn launchToken(context: *anyopaque, caller: u64, id: ?[]const u8) !u64 {
    const host = Host.from(context);
    const current = try launchEpoch(host);
    return host.fixture_launches.lookupToken(caller, current, id);
}

pub fn launchStarted(context: *anyopaque, caller: u64, token: u64) !bool {
    const host = Host.from(context);
    const current = try launchEpoch(host);
    return host.fixture_launches.started(caller, current, token);
}

pub fn retainedPanel(panel: []const u8) bool {
    for ([_][]const u8{ "taskbar", "start_menu", "launcher", "emoji_picker", "power_menu", "volume_popup" }) |name|
        if (std.mem.eql(u8, name, panel)) return true;
    return false;
}

pub fn startFamily(panel: []const u8) bool {
    return std.mem.eql(u8, panel, "start_menu") or std.mem.eql(u8, panel, "launcher") or std.mem.eql(u8, panel, "emoji_picker");
}

/// Predicate only over the same compositor-owned, painted retained tree as
/// get_widget_tree. No external client's controls, no unqualified cross-panel
/// searches, no retained label copy or request to lay out/paint/present.
pub fn widgetWait(context: *anyopaque, condition: p.WaitCondition) !bool {
    const host = Host.from(context);
    if (!@import("native_test_motion.zig").isolatedFixture(host)) return error.PermissionDenied;
    _ = try epoch(host);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const tree = @import("native_widget_tree.zig");
    const shell = @import("native_shell.zig");
    const predicate = @import("ipc/widget_predicate.zig");
    const path = switch (condition) {
        .widget_present => |args| args.path,
        .widget_absent => |args| args.path,
        .widget_state => |args| args.path,
        .panel_settled => |args| args.panel,
        else => return error.Unsupported,
    };
    const slash = std.mem.indexOfScalar(u8, path, '/');
    const prefix = if (slash) |index| path[0..index] else path;
    const panel = if (condition == .panel_settled and std.mem.eql(u8, prefix, "menu")) "start_menu" else prefix;
    if (!retainedPanel(panel)) return error.Unsupported;
    if (condition == .panel_settled) {
        if (slash != null or std.mem.eql(u8, panel, "volume_popup")) return error.Unsupported;
    }
    if (condition == .widget_state and !predicate.supportedField(condition.widget_state.field)) return error.Unsupported;
    if (condition == .panel_settled) {
        tree.settled(scene, &host.bar, panel) catch |err| return switch (err) {
            error.Busy, error.PanelNotOpen => false,
            else => err,
        };
        if (startFamily(panel)) {
            const receipt = @import("native_menu_wait.zig");
            return receipt.opened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene));
        }
        if (std.mem.eql(u8, panel, "power_menu")) {
            const receipt = @import("native_menu_wait.zig");
            return receipt.powerOpened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene));
        }
        return true;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const result = tree.query(scene, &host.bar, arena.allocator(), panel) catch |err| return switch (err) {
        error.Busy => false,
        // A closed model is not absence while its old native view might
        // still be visible. Conservative for a different visible menu.
        error.PanelNotOpen => condition == .widget_absent and
            (if (std.mem.eql(u8, panel, "taskbar")) !shell.panelViewVisible(scene) else !shell.menuViewVisible(scene)),
        else => err,
    };
    if (startFamily(panel)) {
        const receipt = @import("native_menu_wait.zig");
        if (!receipt.opened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene))) return false;
    }
    if (std.mem.eql(u8, panel, "power_menu")) {
        const receipt = @import("native_menu_wait.zig");
        if (!receipt.powerOpened(receipt.current(&host.bar), host.test_menu_painted, shell.menuViewVisible(scene))) return false;
    }
    const nodes = switch (result) {
        .ok => |value| switch (value) {
            .widget_tree => |widgets| widgets.widgets,
            else => return error.Unsupported,
        },
        else => return error.Unavailable,
    };
    const subpath = if (slash) |index| path[index + 1 ..] else path;
    const node: ?p.WidgetNodeData = if (predicate.findWidgetInNodes(nodes, path, subpath)) |found| found else if (slash == null and nodes.len != 0) nodes[0] else null;
    return switch (condition) {
        .widget_present => node != null,
        .widget_absent => node == null,
        .widget_state => |args| if (node) |found| predicate.checkWidgetState(found, args.field, args.equals) else false,
        else => unreachable,
    };
}

pub const geometrySettled = @import("native_window_management.zig").geometrySettled;

pub fn matches(context: *anyopaque, condition: p.WaitCondition) bool {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (!@import("native_test_motion.zig").isolatedFixture(host)) if (@import("native_ipc_shell.zig").matches(host, condition)) |matched| return matched;
    if (@import("native_ipc_services.zig").matches(host, condition)) |matched| return matched;
    if (condition == .wallpaper_presented) {
        const scope = wallpaperScope(host) orelse return false;
        return host.wallpaper_receipt.ready(scope);
    }
    if (condition == .catalog_published or condition == .menu_opened or condition == .menu_closed) {
        if (!@import("native_test_motion.zig").isolatedFixture(host)) return false;
        const app = if (host.app) |*value| value else return false;
        if (condition == .catalog_published) return app.catalog_published;
        const menu = @import("native_menu_wait.zig");
        const model = menu.current(&host.bar);
        const visible = @import("native_shell.zig").menuViewVisible(scene);
        return if (condition == .menu_opened) menu.opened(model, host.test_menu_painted, visible) else menu.closed(model, host.test_menu_painted, visible);
    }
    if (condition == .power_menu_opened or condition == .power_menu_closed) {
        if (!@import("native_test_motion.zig").isolatedFixture(host)) return false;
        const menu = @import("native_menu_wait.zig");
        const model = menu.current(&host.bar);
        const shell = @import("native_shell.zig");
        if (condition == .power_menu_closed)
            return menu.powerClosed(model, host.test_menu_painted, shell.menuViewVisible(scene));
        if (host.bar.dirty or scene.head_count == 0) return false;
        const box = shell.menuViewBox(scene) orelse return false;
        return appliedBox(box, scene.heads[0].box, host.bar.power_menu.box) and menu.powerOpened(model, host.test_menu_painted, true);
    }
    if (condition == .control_center_opened) return settingsWindow(scene) != null;
    if (condition == .control_center_closed) return settingsWindow(scene) == null;
    if (condition == .window_focused and condition.window_focused.id == null)
        return scene.seat != null and scene.seat.*.focus == null;
    var it = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (it.next()) |s| {
        if (!@import("native_seat_windows.zig").presentAny(s)) continue;
        switch (condition) {
            .window_mapped => |args| {
                // Classic gives an explicit ID precedence over text filters.
                if (args.id) |id| {
                    if (s.map_id == id) return true;
                    continue;
                }
                if (args.app_id) |app| if (!std.mem.eql(u8, app, if (s.app_id != null) std.mem.span(s.app_id) else "")) continue;
                if (args.title) |title| if (!std.mem.eql(u8, title, if (s.title != null) std.mem.span(s.title) else "")) continue;
                return true;
            },
            .window_closed => |args| if (args.id == s.map_id) return false,
            .window_geometry_settled => |args| if (args.id == s.map_id) return geometrySettled(scene, s),
            .window_focused => |args| {
                if (s.map_id != args.id or scene.seat == null) continue;
                const focus = scene.seat.*.focus;
                return focus != null and focus.*.root == s and workspace.visible(s) and !s.minimized;
            },
            else => return false,
        }
    }
    return condition == .window_closed;
}

// Frame waits are observational: a parent that cannot report actual
// presentation must fail closed, not manufacture a frame on demand.
pub fn frameLayout(context: *anyopaque) !u64 {
    _ = try epoch(context);
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    if (!scene.presentation_available) return error.Unsupported;
    return scene.capture_layout_revision;
}

pub fn outputExists(context: *anyopaque, name: []const u8) bool {
    const host = Host.from(context);
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    for (0..scene.head_count) |head| {
        if (std.mem.eql(u8, name, headName(scene, @intCast(head)).?)) return true;
    }
    return false;
}

pub fn wallpaperScope(host: *Host) ?@import("native_wallpaper_receipt.zig").Scope {
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const app = if (host.app) |*value| value else return null;
    if (host.session_locked or scene.locker != null or scene.capture_suspended or scene.head_count == 0 or !scene.presentation_available or scene.failed != 0) return null;
    if (app.wallpaper == null or app.separate_wallpaper) return null;
    return .{ .revision = app.wallpaper_revision, .epoch = scene.capture_epoch, .layout = scene.capture_layout_revision };
}

pub fn wallpaperModeset(context: ?*anyopaque, head: c_uint) callconv(.c) void {
    const host = Host.from(context);
    const ipc = host.ipc orelse return;
    if (ipc.port.observer == null) return;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    _ = headName(scene, head) orelse return;
    const scope = wallpaperScope(host) orelse return;
    if (host.wallpaper_receipt.modeset(scope)) ipc.windowsChanged();
}

pub fn frameSubmitted(context: ?*anyopaque, head: c_uint) callconv(.c) u64 {
    const host = Host.from(context);
    const ipc = host.ipc orelse return 0;
    if (ipc.port.observer == null) return 0;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    _ = headName(scene, head) orelse return 0;
    const scope = wallpaperScope(host);
    const observe_wallpaper = if (scope) |value| host.wallpaper_receipt.needs(value) else false;
    const observe_frame = ipc.frame_pending != 0 and (frameLayout(host) catch null) != null;
    if (!observe_wallpaper and !observe_frame) return 0;
    const ticket = ipc.observationTicket(observe_wallpaper);
    if (observe_wallpaper) host.wallpaper_receipt.submitted(ticket, head, scope.?);
    return ticket;
}

pub fn framePresented(context: ?*anyopaque, ticket: u64, head: c_uint) callconv(.c) void {
    const host = Host.from(context);
    const ipc = host.ipc orelse return;
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const name = headName(scene, head) orelse return;
    if (wallpaperScope(host)) |scope| {
        if (host.wallpaper_receipt.present(ticket, head, scope)) ipc.windowsChanged();
    }
    _ = frameLayout(host) catch return;
    ipc.framePresented(ticket, name);
}
