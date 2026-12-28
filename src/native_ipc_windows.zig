//! Mapping-specific actions after the shared IPC and seat admission checks.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const workspace = @import("native_workspace.zig");
const windows_api = @import("native_seat_windows.zig");
const management = @import("native_window_management.zig");
const canvas = @import("native_canvas.zig");
const geometrySettled = management.geometrySettled;
const A = std.mem.Allocator;

pub fn zoomAvailable(context: *anyopaque) bool {
    const host = @import("native_desktop.zig").Host.from(context);
    return canvas.windowZoomAvailable(@ptrCast(@alignCast(host.server)));
}

pub fn perform(scene: *c.struct_server, a: A, action: p.Action) !p.Response {
    const seat = scene.seat orelse return error.Unavailable;
    if (action == .undo) {
        try undo(scene);
        return .{ .ok = .handled };
    }
    const id = switch (action) {
        .focus_window => |args| args.id,
        .close_window => |args| args.id orelse if (scene.focused_window != 0) scene.focused_window else return error.NoFocusedWindow,
        .maximize_window => |args| args.id,
        .minimize_window => |args| args.id,
        .restore_window => |args| args.id,
        .fullscreen_window => |args| args.id,
        .move_to_workspace => |args| args.id,
        .move_window_to => |args| args.id,
        .tab_group_join => |args| args.id,
        .tab_group_leave => |args| args.id,
        .set_window_zoom => |args| args.id,
        .set_window_size => |args| args.id,
        .set_always_on_top => |args| args.id,
        .tiling_action => |args| args.id orelse if (scene.focused_window != 0) scene.focused_window else return error.NoFocusedWindow,
        else => return error.Unsupported,
    };
    const surface = management.find(scene, id) orelse {
        return .{ .err = if (action == .focus_window or action == .close_window or action == .move_window_to) try std.fmt.allocPrint(a, "UnknownWindow: {d}", .{id}) else "UnknownWindow" };
    };
    if (!windows_api.presentAny(surface)) return error.UnknownWindow;
    if (surface.tab_peer != 0) switch (action) {
        .tab_group_join, .tab_group_leave, .focus_window, .restore_window, .close_window => {},
        .move_window_to, .move_to_workspace, .minimize_window => if (surface.tab_hidden) return error.WindowNotVisible,
        else => return error.Unsupported,
    };
    switch (action) {
        .tab_group_join => |args| {
            const target = management.find(scene, args.into) orelse return error.UnknownWindow;
            if (!windows_api.presentAny(target)) return error.UnknownWindow;
            if (c.touch_active(&seat.*.touch) or !geometrySettled(scene, target) or !geometrySettled(scene, surface)) return error.Busy;
            try management.join(target, surface, args.index);
        },
        .tab_group_leave => {
            if (surface.tab_peer == 0) return error.NotInTabGroup;
            if (c.touch_active(&seat.*.touch)) return error.Busy;
            management.detach(surface);
            c.repaint(scene);
        },
        .set_window_zoom => |args| {
            if (!canvas.windowZoomAvailable(scene) or !canvas.desktop_layout_canvas(scene) or !management.independent(surface)) return error.Unsupported;
            if (!movable(scene, surface)) return error.Busy;
            // The v1 parser limits reductions. Keep reset available even
            // when the configured step list omits identity.
            if (args.percent != 100 and std.mem.indexOfScalar(u8, @import("camera.zig").zoom_levels, args.percent) == null)
                return .{ .err = "InvalidRequest: unsupported zoom percent" };
            try canvas.zoomWindow(scene, surface, args.percent);
        },
        .focus_window => if (c.seat_focus_window_id(seat, id) != 1) return error.Busy,
        .close_window => c.window_close(surface),
        .maximize_window => if (!surface.maximized and !c.window_toggle_mode(surface, false)) return error.WindowUnavailable,
        .minimize_window => {
            if (scene.desktop_input == null) return error.Unavailable;
            c.window_minimize(surface);
        },
        .restore_window => {
            if (surface.minimized or @as(*const c.struct_surface, workspace.owner(surface)).minimized) {
                if (c.seat_focus_window_id(seat, id) != 1) return error.Busy;
            } else if (surface.maximized) {
                if (!c.window_toggle_mode(surface, false)) return error.WindowUnavailable;
            } else if (surface.fullscreen) {
                if (!c.window_toggle_mode(surface, true)) return error.WindowUnavailable;
            }
        },
        .fullscreen_window => |args| {
            // Classic ignores the optional output. Clint must not claim to
            // implement an explicit monitor selection that it cannot honor.
            if (args.output != null) return error.Unsupported;
            if (!c.window_toggle_mode(surface, true)) return error.WindowUnavailable;
        },
        .move_window_to => |args| return moveFloating(scene, surface, a, args),
        .set_always_on_top => |args| @import("native_window_rules.zig").setPinned(surface, args.enabled),
        .set_window_size => |args| {
            if (surface.xwayland or surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0) return error.Unsupported;
            if (!movable(scene, surface)) return error.Busy;
            const before = c.window_bounds(surface);
            var box = before;
            box.width = args.width;
            box.height = args.height;
            if (!validSize(surface, box)) return error.InvalidCoordinates;
            management.record(surface, before, box);
            c.window_resize(surface, box, 0, false);
        },
        .tiling_action => |args| {
            if (!scene.automatic_layout) return error.WorkspaceModeRequired;
            if (!workspace.visible(surface) or surface.minimized) return error.WindowNotVisible;
            if (args.action == .toggle_floating) {
                if (!c.window_toggle_floating(surface)) return error.WindowUnavailable;
            } else {
                const shortcut: c_int = switch (args.action) {
                    .toggle_split => c.SHORTCUT_LAYOUT_ROTATE,
                    .swap_left => c.SHORTCUT_LAYOUT_SWAP_LEFT,
                    .swap_right => c.SHORTCUT_LAYOUT_SWAP_RIGHT,
                    .swap_up => c.SHORTCUT_LAYOUT_SWAP_UP,
                    .swap_down => c.SHORTCUT_LAYOUT_SWAP_DOWN,
                    .resize_split_left => c.SHORTCUT_LAYOUT_RESIZE_LEFT,
                    .resize_split_right => c.SHORTCUT_LAYOUT_RESIZE_RIGHT,
                    .resize_split_up => c.SHORTCUT_LAYOUT_RESIZE_UP,
                    .resize_split_down => c.SHORTCUT_LAYOUT_RESIZE_DOWN,
                    .consume_left => if (c.desktop_layout_scrolling(scene)) c.SHORTCUT_SCROLL_CONSUME_LEFT else return error.Unsupported,
                    .consume_right => if (c.desktop_layout_scrolling(scene)) c.SHORTCUT_SCROLL_CONSUME_RIGHT else return error.Unsupported,
                    .cycle_column_width => if (c.desktop_layout_scrolling(scene)) c.SHORTCUT_SCROLL_CYCLE_WIDTH else return error.Unsupported,
                    else => return error.Unsupported,
                };
                if (!c.window_layout_action(surface, shortcut)) return error.WindowUnavailable;
            }
        },
        .move_to_workspace => |args| {
            if (args.workspace == 0 or args.workspace > workspace.count) return error.InvalidWorkspace;
            // Classic IPC moves and follows; the native keyboard shortcut
            // keeps its separate no-follow behavior.
            if (workspace.slot(surface) != args.workspace) {
                if (!windows_api.moveWindowTo(seat, surface, args.workspace)) return error.Busy;
                if (c.seat_focus_window_id(seat, id) != 1) return error.Busy;
            }
        },
        else => unreachable,
    }
    return .{ .ok = .handled };
}

// Coordinate moves are deliberately limited to settled, visible floating
// XDG groups. An outstanding size configure can reposition a later commit;
// reject it before touching any member. Xwayland and fixed layout movement
// need their own configure/restore transactions rather than a scene-only move.
fn movable(scene: *c.struct_server, s: *c.struct_surface) bool {
    return !s.xwayland and s.tree != null and c.window_visible(s) and !s.maximized and !s.fullscreen and
        s.tile == 0 and s.automatic_box.width == 0 and geometrySettled(scene, s);
}

fn fitAxis(value: i64, start: i32, length: i32, size: i32) i32 {
    return c.rediwm_node_coordinate(std.math.clamp(value, @as(i64, start), @as(i64, start) + @max(0, @as(i64, length) - size)));
}

fn reachable(x: i64, y: i64, box: c.struct_rediwm_snap, area: c.struct_rediwm_snap) bool {
    const overlap_x = @min(x + box.width, @as(i64, area.x) + area.width) - @max(x, area.x);
    const strip = @min(box.height, 24);
    const overlap_y = @min(y + strip, @as(i64, area.y) + area.height) - @max(y, area.y);
    return overlap_x >= @min(32, box.width) and overlap_y >= @min(12, strip);
}

fn moveFloating(scene: *c.struct_server, surface: *c.struct_surface, a: A, args: p.MoveWindowToParams) !p.Response {
    if (surface.automatic_box.width != 0 and @import("native_auto_layout.zig").desktop_layout_scrolling(scene)) {
        const name = args.output orelse return error.Unsupported;
        if (surface.owner != null or surface.xwayland or !geometrySettled(scene, surface)) return error.Busy;
        const target = for (scene.heads[0..scene.head_count], 0..) |head, index| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&head.mode.name, 0))) break index;
        } else return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
        if (!@import("native_auto_layout.zig").transfer(scene, surface, target)) return error.Unsupported;
        return .{ .ok = .handled };
    }
    if (surface.owner != null or surface.xwayland or surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0) return error.Unsupported;
    if (!movable(scene, surface)) return error.Busy;
    // Do not detach a dialog or alter half a group if one member is busy.
    var members = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (members.next()) |member| {
        if (member == surface or member.map_id == 0 or workspace.owner(member) != surface) continue;
        if (!movable(scene, member)) return error.Busy;
    }
    const geometry = @import("native_output_geometry.zig");
    const box = c.window_bounds(surface);
    if (box.width <= 0 or box.height <= 0) return error.WindowUnavailable;
    const source = c.output_area(surface, false);
    var x: i64 = args.x;
    var y: i64 = args.y;
    if (args.output) |name| {
        const target = for (scene.heads[0..scene.head_count]) |*head| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&head.mode.name, 0))) break head;
        } else return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
        const area = geometry.usableArea(scene, target);
        x = fitAxis(@as(i64, box.x) - source.x + area.x, area.x, area.width, box.width);
        y = fitAxis(@as(i64, box.y) - source.y + area.y, area.y, area.height, box.height);
    } else if (@import("native_canvas.zig").worldBox(scene)) |area| {
        x = fitAxis(x, area.x, area.width, box.width);
        y = fitAxis(y, area.y, area.height, box.height);
    } else {
        const visible = for (scene.heads[0..scene.head_count]) |*head| {
            if (reachable(x, y, box, geometry.usableArea(scene, head))) break true;
        } else false;
        if (!visible) {
            x = fitAxis(x, source.x, source.width, box.width);
            y = fitAxis(y, source.y, source.height, box.height);
        }
    }
    const dx = x - box.x;
    const dy = y - box.y;
    members = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (members.next()) |member| {
        if (member.map_id == 0 or workspace.owner(member) != surface) continue;
        const node = &member.tree.*.node;
        c.rediwm_node_set_position(node, c.rediwm_node_coordinate(node.x + dx), c.rediwm_node_coordinate(node.y + dy));
    }
    management.record(surface, box, c.window_bounds(surface));
    @import("native_repaint_origin.zig").emit(scene, .seat_grab_move_to);
    c.desktop_windows_changed(scene);
    return .{ .ok = .handled };
}

fn validSize(surface: *c.struct_surface, box: c.struct_rediwm_snap) bool {
    const limits = surface.window.limits;
    return box.width > 0 and box.width <= c.MAX_SIDE and box.height > 0 and box.height <= c.MAX_SIDE and
        box.width >= limits.min_width and box.height >= limits.min_height and
        (limits.max_width == 0 or box.width <= limits.max_width) and (limits.max_height == 0 or box.height <= limits.max_height);
}

fn undo(scene: *c.struct_server) !void {
    if (scene.automatic_layout) return error.Unsupported;
    const saved = scene.window_undo;
    const surface = management.find(scene, saved.id) orelse return error.NothingToUndo;
    if (!management.current(scene, surface) or !management.independent(surface)) return error.NothingToUndo;
    if (!movable(scene, surface) or c.touch_active(&scene.seat.*.touch)) return error.Busy;
    // A client may reject a configure or change its limits. Never replay
    // an old position over a different committed geometry.
    if (!std.meta.eql(saved.after, c.window_bounds(surface))) {
        scene.window_undo = .{};
        return error.NothingToUndo;
    }
    if (saved.before.width != saved.after.width or saved.before.height != saved.after.height) {
        if (!validSize(surface, saved.before)) return error.InvalidCoordinates;
        c.window_resize(surface, saved.before, 0, false);
    } else {
        management.position(surface, saved.before);
        c.repaint(scene);
        c.desktop_windows_changed(scene);
    }
    scene.window_undo = .{};
}
