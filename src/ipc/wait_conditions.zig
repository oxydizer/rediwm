//! Evaluating wait conditions, including widget state, and cloning conditions and request ids for storage.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const protocol = @import("protocol.zig");
const handlers = @import("handlers.zig");
const WaitManager = @import("wait.zig").WaitManager;

pub fn checkWidgetState(node: protocol.WidgetNodeData, field: []const u8, equals: protocol.WidgetStateValue) bool {
    if (std.mem.eql(u8, field, "visible")) {
        return equals == .boolean and node.visible == equals.boolean;
    } else if (std.mem.eql(u8, field, "clipped")) {
        return equals == .boolean and node.clipped == equals.boolean;
    } else if (std.mem.eql(u8, field, "focused") or std.mem.eql(u8, field, "is_focused")) {
        return equals == .boolean and node.is_focused == equals.boolean;
    } else if (std.mem.eql(u8, field, "disabled") or std.mem.eql(u8, field, "is_disabled")) {
        return equals == .boolean and node.is_disabled == equals.boolean;
    } else if (std.mem.eql(u8, field, "checked")) {
        return switch (equals) {
            .boolean => |boolean| node.checked != null and node.checked.? == boolean,
            .null_value => node.checked == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "on")) {
        return switch (equals) {
            .boolean => |boolean| node.on != null and node.on.? == boolean,
            .null_value => node.on == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "open")) {
        return switch (equals) {
            .boolean => |boolean| node.open != null and node.open.? == boolean,
            .null_value => node.open == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "selected")) {
        return switch (equals) {
            .boolean => |boolean| node.selected != null and node.selected.? == boolean,
            .null_value => node.selected == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "value")) {
        return switch (equals) {
            .number => |number| node.value != null and @abs(node.value.? - number) < 0.001,
            .null_value => node.value == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "min")) {
        return switch (equals) {
            .number => |number| node.min != null and @abs(node.min.? - number) < 0.001,
            .null_value => node.min == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "max")) {
        return switch (equals) {
            .number => |number| node.max != null and @abs(node.max.? - number) < 0.001,
            .null_value => node.max == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "step")) {
        return switch (equals) {
            .number => |number| node.step != null and @abs(node.step.? - number) < 0.001,
            .null_value => node.step == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "selected_index")) {
        return switch (equals) {
            .number => |number| node.selected_index != null and node.selected_index.? == @as(usize, @intFromFloat(number)),
            .null_value => node.selected_index == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "text_length")) {
        return switch (equals) {
            .number => |number| node.text_length != null and node.text_length.? == @as(usize, @intFromFloat(number)),
            .null_value => node.text_length == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "scroll_offset")) {
        return switch (equals) {
            .number => |number| node.scroll_offset != null and @abs(node.scroll_offset.? - number) < 0.001,
            .null_value => node.scroll_offset == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "content_size")) {
        return switch (equals) {
            .number => |number| node.content_size != null and @abs(node.content_size.? - number) < 0.001,
            .null_value => node.content_size == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "label")) {
        return switch (equals) {
            .string => |string| node.label != null and std.mem.eql(u8, node.label.?, string),
            .null_value => node.label == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "name")) {
        return switch (equals) {
            .string => |string| node.name != null and std.mem.eql(u8, node.name.?, string),
            .null_value => node.name == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "role")) {
        return switch (equals) {
            .string => |string| std.mem.eql(u8, node.role, string),
            else => false,
        };
    } else if (std.mem.eql(u8, field, "path")) {
        return switch (equals) {
            .string => |string| node.path != null and std.mem.eql(u8, node.path.?, string),
            .null_value => node.path == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "semantic_id")) {
        return switch (equals) {
            .string => |string| node.semantic_id != null and std.mem.eql(u8, node.semantic_id.?, string),
            .null_value => node.semantic_id == null,
            else => false,
        };
    }
    return false;
}

pub fn isConditionMet(mgr: *WaitManager, cond: protocol.WaitCondition, now: i64) bool {
    switch (cond) {
        .menu_opened => {
            const out = mgr.server.getDefaultOutput() orelse return false;
            const start_menu = out.start_menu orelse return false;
            return (start_menu.state == .open or (start_menu.state == .opening and start_menu.slide.settled(now)));
        },
        .menu_closed => {
            const out = mgr.server.getDefaultOutput() orelse return true;
            return out.start_menu == null;
        },
        .control_center_opened => {
            const cc = mgr.server.input.open_control_center orelse return false;
            return cc.settled();
        },
        .control_center_closed => {
            return mgr.server.input.open_control_center == null;
        },
        .power_menu_opened => {
            const out = mgr.server.getDefaultOutput() orelse return false;
            const power_menu = out.power_menu orelse return false;
            return (power_menu.state == .open or (power_menu.state == .opening and power_menu.slide.settled(now)));
        },
        .power_menu_closed => {
            const out = mgr.server.getDefaultOutput() orelse return true;
            return out.power_menu == null;
        },
        .window_mapped => |args| {
            if (args.id) |id| {
                if (mgr.server.findToplevelById(id)) |top| {
                    return top.isMapped();
                }
                return false;
            }
            var iterator = mgr.server.world.toplevels.iterator(.forward);
            while (iterator.next()) |top| {
                if (!top.isMapped()) continue;
                if (args.app_id) |app| {
                    if (!std.mem.eql(u8, top.appId(), app)) continue;
                }
                if (args.title) |title| {
                    if (!std.mem.eql(u8, top.title(), title)) continue;
                }
                return true;
            }
            return false;
        },
        .window_closed => |args| {
            return mgr.server.findToplevelById(args.id) == null;
        },
        .window_focused => |args| {
            const focused_surface = mgr.server.input.seat.keyboard_state.focused_surface;
            if (args.id) |id| {
                const top = mgr.server.findToplevelById(id) orelse return false;
                return if (focused_surface) |surface| Toplevel.fromSurface(mgr.server, surface) == top else false;
            } else {
                return focused_surface == null;
            }
        },
        .window_geometry_settled => |args| {
            const top = mgr.server.findToplevelById(args.id) orelse return false;
            return top.isGeometrySettled(now) and !@import("../scroll_tiling.zig").moving(mgr.server, top.workspace_id);
        },
        .output_frame => return false, // handled directly on frame
        .catalog_published => return @import("../startup.zig").marks.catalog_state == .published,
        .wallpaper_presented => return @import("../startup.zig").marks.wallpaper_state == .presented,
        .notification_count => |args| {
            const notif_mgr = mgr.server.notifications orelse return false;
            var count: usize = 0;
            for (notif_mgr.toasts.items) |toast| {
                if (args.app_name) |app| {
                    if (!std.mem.eql(u8, toast.content.app_name, app)) continue;
                }
                if (args.summary) |sum| {
                    if (!std.mem.eql(u8, toast.content.summary, sum)) continue;
                }
                count += 1;
            }
            if (args.count) |expected| {
                return count == expected;
            } else {
                return count > 0;
            }
        },
        .notification_closed => |args| {
            const notif_mgr = mgr.server.notifications orelse return false;
            if (notif_mgr.findToast(args.id) != null) return false;
            for (notif_mgr.history.items) |rec| {
                if (rec.id == args.id and rec.closed) return true;
            }
            return false;
        },
        .notification_action => return false,
        .launch_started => |args| {
            var iterator = mgr.server.world.toplevels.iterator(.forward);
            while (iterator.next()) |top| {
                if (top.backend == .placeholder) {
                    const placeholder = &top.backend.placeholder;
                    if (args.desktop_id) |target| {
                        if (std.mem.eql(u8, target, placeholder.desktop_id)) return true;
                    } else {
                        return true;
                    }
                } else if (top.isMapped()) {
                    if (args.desktop_id) |target| {
                        const stem = if (std.mem.endsWith(u8, target, ".desktop"))
                            target[0 .. target.len - ".desktop".len]
                        else
                            target;
                        if (std.ascii.eqlIgnoreCase(top.appId(), target) or
                            std.ascii.eqlIgnoreCase(top.appId(), stem))
                        {
                            return true;
                        }
                    }
                }
            }
            return false;
        },
        .launch_matched => |args| {
            var iterator = mgr.server.world.toplevels.iterator(.forward);
            while (iterator.next()) |top| {
                if (top.backend != .placeholder and top.isMapped()) {
                    if (args.window_id) |wid| {
                        if (top.id != wid) continue;
                    }
                    if (args.desktop_id) |target| {
                        const stem = if (std.mem.endsWith(u8, target, ".desktop"))
                            target[0 .. target.len - ".desktop".len]
                        else
                            target;
                        if (std.ascii.eqlIgnoreCase(top.appId(), target) or
                            std.ascii.eqlIgnoreCase(top.appId(), stem))
                        {
                            return true;
                        }
                    } else {
                        return true;
                    }
                }
            }
            return false;
        },
        .launch_timeout => return false,
        .widget_present => |args| {
            var arena = std.heap.ArenaAllocator.init(mgr.allocator);
            defer arena.deinit();
            const node = handlers.findWidgetNode(mgr.server, args.path, arena.allocator()) catch return false;
            return node != null;
        },
        .widget_absent => |args| {
            var arena = std.heap.ArenaAllocator.init(mgr.allocator);
            defer arena.deinit();
            const node = handlers.findWidgetNode(mgr.server, args.path, arena.allocator()) catch return false;
            return node == null;
        },
        .widget_state => |args| {
            var arena = std.heap.ArenaAllocator.init(mgr.allocator);
            defer arena.deinit();
            const node_opt = handlers.findWidgetNode(mgr.server, args.path, arena.allocator()) catch return false;
            const node = node_opt orelse return false;
            return checkWidgetState(node, args.field, args.equals);
        },
        .panel_settled => |args| {
            const out = mgr.server.getDefaultOutput() orelse return false;
            if (std.mem.eql(u8, args.panel, "control_center")) {
                const cc = mgr.server.input.open_control_center orelse return false;
                // The window's own open animation must be done, too.
                return cc.settled() and cc.toplevel.map_motion.settled(now) and cc.toplevel.map_opacity.settled(now);
            } else if (std.mem.eql(u8, args.panel, "start_menu") or std.mem.eql(u8, args.panel, "menu")) {
                const start_menu = out.start_menu orelse return false;
                return start_menu.state == .open and start_menu.slide.settled(now) and
                    start_menu.projector.settled(now) and !start_menu.dirty;
            } else if (std.mem.eql(u8, args.panel, "power_menu")) {
                const power_menu = out.power_menu orelse return false;
                return power_menu.state == .open and power_menu.slide.settled(now) and !power_menu.dirty and (power_menu.state != .selecting or power_menu.selection_presented);
            } else if (std.mem.eql(u8, args.panel, "taskbar")) {
                const taskbar = out.taskbar orelse return false;
                return !taskbar.dirty;
            }
            return false;
        },
    }
}

pub fn cloneCondition(mgr: *WaitManager, cond: protocol.WaitCondition) !protocol.WaitCondition {
    switch (cond) {
        .window_mapped => |args| {
            const app_id = if (args.app_id) |app_id_value| try mgr.allocator.dupe(u8, app_id_value) else null;
            errdefer if (app_id) |owned| mgr.allocator.free(owned);
            const title = if (args.title) |title_value| try mgr.allocator.dupe(u8, title_value) else null;
            return .{ .window_mapped = .{ .id = args.id, .app_id = app_id, .title = title } };
        },
        .output_frame => |args| {
            const output = if (args.output) |output_value| try mgr.allocator.dupe(u8, output_value) else null;
            return .{ .output_frame = .{ .output = output } };
        },
        .notification_count => |args| {
            const app_name = if (args.app_name) |app_name_value| try mgr.allocator.dupe(u8, app_name_value) else null;
            errdefer if (app_name) |owned| mgr.allocator.free(owned);
            const summary = if (args.summary) |summary_value| try mgr.allocator.dupe(u8, summary_value) else null;
            return .{ .notification_count = .{ .count = args.count, .app_name = app_name, .summary = summary } };
        },
        .notification_action => |args| {
            const action_key = if (args.action_key) |k| try mgr.allocator.dupe(u8, k) else null;
            return .{ .notification_action = .{ .id = args.id, .action_key = action_key } };
        },
        .launch_started => |args| {
            const desktop_id = if (args.desktop_id) |desktop_id_value| try mgr.allocator.dupe(u8, desktop_id_value) else null;
            return .{ .launch_started = .{ .desktop_id = desktop_id } };
        },
        .launch_matched => |args| {
            const desktop_id = if (args.desktop_id) |desktop_id_value| try mgr.allocator.dupe(u8, desktop_id_value) else null;
            return .{ .launch_matched = .{ .desktop_id = desktop_id, .window_id = args.window_id } };
        },
        .launch_timeout => |args| {
            const desktop_id = if (args.desktop_id) |desktop_id_value| try mgr.allocator.dupe(u8, desktop_id_value) else null;
            return .{ .launch_timeout = .{ .desktop_id = desktop_id } };
        },
        .widget_present => |args| {
            const path = try mgr.allocator.dupe(u8, args.path);
            return .{ .widget_present = .{ .path = path } };
        },
        .widget_absent => |args| {
            const path = try mgr.allocator.dupe(u8, args.path);
            return .{ .widget_absent = .{ .path = path } };
        },
        .widget_state => |args| {
            const path = try mgr.allocator.dupe(u8, args.path);
            errdefer mgr.allocator.free(path);
            const field = try mgr.allocator.dupe(u8, args.field);
            errdefer mgr.allocator.free(field);
            const equals: protocol.WidgetStateValue = switch (args.equals) {
                .string => |string| .{ .string = try mgr.allocator.dupe(u8, string) },
                .boolean => |boolean| .{ .boolean = boolean },
                .number => |number| .{ .number = number },
                .null_value => .null_value,
            };
            return .{ .widget_state = .{ .path = path, .field = field, .equals = equals } };
        },
        .panel_settled => |args| {
            const panel = try mgr.allocator.dupe(u8, args.panel);
            return .{ .panel_settled = .{ .panel = panel } };
        },
        else => return cond,
    }
}
