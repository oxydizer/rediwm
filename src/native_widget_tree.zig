//! IPC inspection of already-retained native shell controls. No layout,
//! rendering, input, timers or client inspection requests are performed here.
const std = @import("std");
const ui = @import("ui");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const walker = @import("ipc/widget_tree.zig");
const Bar = @import("taskbar/native.zig");
const A = std.mem.Allocator;
const Nodes = std.ArrayList(p.WidgetNodeData);
const Box = Bar.Box;

const Retained = struct {
    root: *ui.layout.Widget,
    focused: ?*const ui.layout.Widget,
    box: Box,
    factor: f32 = 1,
};

fn resolve(bar: *Bar, panel: []const u8) !Retained {
    const active = bar.activeMenu();
    // Classic exposes the emoji picker under start_menu as well.
    if (std.mem.eql(u8, panel, "start_menu") or std.mem.eql(u8, panel, "launcher") or std.mem.eql(u8, panel, "emoji_picker")) {
        if (active == .emoji and !std.mem.eql(u8, panel, "launcher")) {
            const menu = &bar.emoji;
            if (menu.rebuild) return error.Busy;
            return .{ .root = if (menu.root) |*root| root else return error.Busy, .focused = menu.dispatch.focused, .box = menu.box, .factor = menu.factor };
        }
        if (active != .start or std.mem.eql(u8, panel, "emoji_picker") or
            (std.mem.eql(u8, panel, "launcher") and bar.start.mode != .launcher)) return error.PanelNotOpen;
        const menu = &bar.start;
        if (menu.rebuild or menu.tree_generation != menu.painted_generation) return error.Busy;
        return .{ .root = if (menu.root) |*root| root else return error.Busy, .focused = menu.dispatcher.focused, .box = menu.box };
    }
    if (std.mem.eql(u8, panel, "power_menu")) {
        if (active != .power_menu) return error.PanelNotOpen;
        const menu = &bar.power_menu;
        return .{ .root = &menu.root, .focused = if (menu.focus) |index| &menu.cards[index] else menu.dispatch.focused, .box = menu.box, .factor = menu.factor };
    }
    if (std.mem.eql(u8, panel, "volume_popup")) {
        if (active != .volume) return error.PanelNotOpen;
        const menu = &bar.volume;
        if (menu.layout_dirty) return error.Busy;
        const tree = menu.tree orelse return error.Busy;
        return .{ .root = &tree.root, .focused = menu.dispatcher.focused, .box = menu.box, .factor = menu.factor };
    }
    // Settings and other regular clients have no compositor-owned widget
    // model. Unported custom-painted popups are not synthetic retained trees.
    return error.Unsupported;
}

fn applied(scene: *c.struct_server, box: Box, kind: c.enum_desktop_scene_hit_kind) ?c.struct_rediwm_snap {
    if (scene.head_count == 0 or box.width <= 0 or box.height <= 0) return null;
    const head = scene.heads[0].box;
    var link: *c.struct_wl_list = scene.stack.prev;
    while (link != &scene.stack) : (link = link.prev) {
        const view: *c.struct_scene_view = @fieldParentPtr("link", link);
        if (view.outputs == 0 or c.desktop_scene_hit_kind(scene, view) != kind) continue;
        const b = view.box;
        if (b.x == @as(i64, head.x) + box.x and b.y == @as(i64, head.y) + box.y and b.width == box.width and b.height == box.height) return b;
    }
    return null;
}

fn project(box: p.RectData, origin: c.struct_rediwm_snap, factor: f32) p.RectData {
    const x: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(box.x)) * factor));
    const y: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(box.y)) * factor));
    const right: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(box.x + box.width)) * factor));
    const bottom: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(box.y + box.height)) * factor));
    return .{ .x = origin.x + x, .y = origin.y + y, .width = right - x, .height = bottom - y };
}

fn walk(retained: Retained, bounds: c.struct_rediwm_snap, nodes: *Nodes, a: A, panel: []const u8) !void {
    if (!std.math.isFinite(retained.factor) or retained.factor <= 0) return error.Busy;
    // Include the actual fitted panel viewport before walking scroll clips.
    try walker.walkRetained(retained.root, nodes, a, panel, null, bounds.x, bounds.y, .{
        .x = 0,
        .y = 0,
        .width = @as(f32, @floatFromInt(bounds.width)) / retained.factor,
        .height = @as(f32, @floatFromInt(bounds.height)) / retained.factor,
    }, retained.focused);
    for (nodes.items) |*node| {
        node.global_box = project(node.box, bounds, retained.factor);
        // Native power navigation owns focus outside Dispatcher; the
        // retained row itself remains selected only by its model.
        if (retained.focused) |focused| {
            if (node.id == @intFromPtr(focused)) node.is_focused = true;
        }
    }
}

fn rect(b: Box) p.RectData {
    return .{ .x = b.x, .y = b.y, .width = b.width, .height = b.height };
}

fn control(nodes: *Nodes, a: A, bounds: c.struct_rediwm_snap, box: Box, role: []const u8, name: []const u8, semantic: ?[]const u8, label: ?[]const u8, focused: bool, disabled: bool) !void {
    if (box.width <= 0 or box.height <= 0) return;
    try nodes.append(a, .{
        .id = nodes.items.len + 1,
        .parent_index = 0,
        .role = role,
        .name = name,
        .path = try std.fmt.allocPrint(a, "taskbar/{s}", .{name}),
        .semantic_id = semantic,
        .label = label,
        .box = rect(box),
        .global_box = project(rect(box), bounds, 1),
        .is_focused = focused,
        .is_disabled = disabled,
    });
}

/// Same control boxes already consumed by native_bar_input.targetAt and
/// native app tray targetAt. Report only actual present controls.
fn taskbar(bar: *const Bar, bounds: c.struct_rediwm_snap, nodes: *Nodes, a: A) !void {
    try nodes.append(a, .{
        .id = 1,
        .role = "taskbar",
        .name = "taskbar",
        .path = "taskbar",
        .box = .{ .x = 0, .y = 0, .width = bounds.width, .height = bounds.height },
        .global_box = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height },
    });
    try control(nodes, a, bounds, bar.start_box, "button", "start", "btn_Start", "Start", false, false);
    try control(nodes, a, bounds, bar.clock_box, "text", "clock", "clock", "Clock", false, false);
    try control(nodes, a, bounds, bar.volume_box, "button", "tray/0", "tray_volume", "Volume", false, false);
    try control(nodes, a, bounds, bar.wifi_box, "button", "tray/1", "tray_network", "Wi-Fi", false, false);
    try control(nodes, a, bounds, bar.wired_box, "button", "wired", "tray_wired", "Ethernet", false, false);
    try control(nodes, a, bounds, bar.battery_box, "button", "battery", "tray_battery", "Battery", false, false);
    try control(nodes, a, bounds, bar.source_box, "button", "input_source", "tray_input_source", if (bar.sources.model) |model| model.activeLabel() else null, false, false);
    try control(nodes, a, bounds, bar.notice_box, "button", "notifications", "tray_notifications", "Notifications", false, false);
    try control(nodes, a, bounds, bar.transfer_box, "button", "transfers", "tray_transfers", null, false, false);
    try control(nodes, a, bounds, bar.power_box, "button", "power", "btn_Power", "Power", false, false);
    try control(nodes, a, bounds, bar.capture_box, "button", "capture", "capture_indicator", null, false, bar.recording_status == .saving);
    try control(nodes, a, bounds, bar.capture_folder_box, "button", "capture_folder", "capture_folder", null, false, false);
    try control(nodes, a, bounds, bar.capture_dismiss_box, "button", "capture_dismiss", "capture_dismiss", null, false, false);
    for (bar.chips.items) |chip| {
        const name = try std.fmt.allocPrint(a, "window/{d}", .{chip.id});
        const semantic = try std.fmt.allocPrint(a, "chip_{d}", .{chip.id});
        try control(nodes, a, bounds, chip.box, "chip", name, semantic, chip.title, chip.active, false);
    }
    for (bar.tray.cells[0..bar.tray.count], 0..) |cell, index| {
        const name = try std.fmt.allocPrint(a, "tray/{d}", .{index + 2});
        try control(nodes, a, bounds, cell.box, "button", name, null, null, false, false);
    }
}

/// The buttons Clint painted in a window's titlebar; none if it has no titlebar.
fn titlebarControls(scene: *c.struct_server, nodes: *Nodes, a: A, id: u64) !void {
    if (scene.locker != null) return error.SessionLocked;
    const band = @import("native_band.zig");
    var surfaces = @import("native_resource.zig").Surfaces.init(&scene.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != id or surface.root != surface) continue;
        const frame = band.displayedFrame(surface) orelse return;
        var storage: [3]band.Control = undefined;
        for (band.controls(surface, &storage)) |item| {
            const name = @tagName(item.kind);
            try nodes.append(a, .{
                .id = nodes.items.len + 1,
                .role = "button",
                .name = name,
                .path = try std.fmt.allocPrint(a, "window/{d}/{s}", .{ id, name }),
                .box = .{ .x = item.box.x - frame.box.x, .y = item.box.y - frame.box.y, .width = item.box.width, .height = item.box.height },
                .global_box = .{ .x = item.box.x, .y = item.box.y, .width = item.box.width, .height = item.box.height },
            });
        }
        var tabs: band.TabStorage = undefined;
        const shown = band.strip(surface, &tabs) orelse return;
        const layout = shown.layout;
        for (shown.strip.tabs[layout.first..][0..layout.count], 0..) |tab, i| {
            try titlebarPart(nodes, a, id, shown.frame, try std.fmt.allocPrint(a, "tab/{d}", .{tab.id}), tab.title, layout.tab(i), tab.active);
            try titlebarPart(nodes, a, id, shown.frame, try std.fmt.allocPrint(a, "tab/{d}/close", .{tab.id}), "Close tab", layout.close(i), false);
        }
        if (layout.leading) |part| try titlebarPart(nodes, a, id, shown.frame, "tab_leading", "App menu", part, false);
        try titlebarPart(nodes, a, id, shown.frame, "tab_new", "New tab", layout.plus, false);
        if (layout.previous) |part| try titlebarPart(nodes, a, id, shown.frame, "tab_previous", "Previous tab", part, false);
        if (layout.next) |part| try titlebarPart(nodes, a, id, shown.frame, "tab_next", "Next tab", part, false);
        return;
    }
    return error.UnknownWindow;
}

fn titlebarPart(nodes: *Nodes, a: A, id: u64, frame: c.struct_rediwm_snap, name: []const u8, label: []const u8, part: anytype, selected: bool) !void {
    const box: p.RectData = .{ .x = @intFromFloat(@round(part.x)), .y = @intFromFloat(@round(part.y)), .width = @intFromFloat(@round(part.w)), .height = @intFromFloat(@round(part.h)) };
    try nodes.append(a, .{
        .id = nodes.items.len + 1,
        .role = "button",
        .name = name,
        .path = try std.fmt.allocPrint(a, "window/{d}/{s}", .{ id, name }),
        .label = try a.dupe(u8, label),
        .box = box,
        .global_box = .{ .x = frame.x + box.x, .y = frame.y + box.y, .width = box.width, .height = box.height },
        .is_focused = selected,
    });
}

const Ready = union(enum) {
    taskbar: c.struct_rediwm_snap,
    menu: struct { view: Retained, bounds: c.struct_rediwm_snap },
};

fn ready(scene: *c.struct_server, bar: *Bar, panel: []const u8) !Ready {
    if (scene.locker != null) return error.SessionLocked;
    if (scene.head_count == 0) return error.NoOutput;
    if (std.mem.eql(u8, panel, "taskbar")) {
        if (!bar.visible) return error.PanelNotOpen;
        if (bar.dirty) return error.Busy;
        return .{ .taskbar = applied(scene, bar.box, c.DESKTOP_HIT_PANEL) orelse return error.Busy };
    }
    const view = try resolve(bar, panel);
    if (bar.dirty or !bar.menuVisible()) return error.Busy;
    const bounds = applied(scene, view.box, c.DESKTOP_HIT_MENU) orelse return error.Busy;
    return .{ .menu = .{ .view = view, .bounds = bounds } };
}

/// Same paint/revision/scene validity as the actual retained query, but no
/// widget enumeration or text measurement for a panel-settled predicate.
pub fn settled(scene: *c.struct_server, bar: *Bar, panel: []const u8) !void {
    _ = try ready(scene, bar, panel);
}

pub fn query(scene: *c.struct_server, bar: *Bar, a: A, panel: []const u8) !p.Response {
    var nodes: Nodes = .empty;
    if (std.mem.startsWith(u8, panel, "window/")) {
        try titlebarControls(scene, &nodes, a, std.fmt.parseInt(u64, panel["window/".len..], 10) catch return error.Unsupported);
        return .{ .ok = .{ .widget_tree = .{ .panel = panel, .widgets = nodes.items } } };
    }
    switch (try ready(scene, bar, panel)) {
        .taskbar => |bounds| try taskbar(bar, bounds, &nodes, a),
        .menu => |menu| try walk(menu.view, menu.bounds, &nodes, a, panel),
    }
    return .{ .ok = .{ .widget_tree = .{ .panel = panel, .widgets = nodes.items } } };
}

test "native retained power tree uses real layout, focus and fitted global geometry" {
    var bar: Bar = .{};
    try std.testing.expectError(error.PanelNotOpen, resolve(&bar, "power_menu"));
    try std.testing.expectError(error.Unsupported, resolve(&bar, "control_center"));
    try std.testing.expectError(error.Unsupported, resolve(&bar, "window/7"));
    bar.power_menu.show();
    defer bar.power_menu.dismiss();
    bar.power_menu.layout(.{ .width = 640, .height = 380 });
    const menu = &bar.power_menu;
    const pixels = try std.testing.allocator.alloc(u32, @intCast(menu.box.width * menu.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(menu.paint(pixels.ptr));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var nodes: Nodes = .empty;
    menu.focus = 4; // the actual retained Quit card
    const retained = try resolve(&bar, "power_menu");
    const origin: c.struct_rediwm_snap = .{ .x = menu.box.x + 100, .y = menu.box.y + 30, .width = menu.box.width, .height = menu.box.height };
    try walk(retained, origin, &nodes, a, "power_menu");
    var count: usize = 0;
    var focused_count: usize = 0;
    for (nodes.items) |node| {
        if (!std.mem.eql(u8, node.role, "row")) continue;
        const expected = project(node.box, origin, menu.factor);
        try std.testing.expectEqual(expected, node.global_box.?);
        try std.testing.expect(node.parent_index != null and node.visible);
        count += 1;
        if (node.is_focused) focused_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), count);
    try std.testing.expectEqual(@as(usize, 1), focused_count);
}

test "taskbar widget rectangles agree with real hit lookup and ignore absent controls" {
    var bar: Bar = .{};
    bar.box = .{ .x = 40, .y = 500, .width = 640, .height = 42 };
    bar.clock_box = .{ .x = 480, .y = 0, .width = 100, .height = 42 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var nodes: Nodes = .empty;
    try taskbar(&bar, .{ .x = 140, .y = 550, .width = 640, .height = 42 }, &nodes, arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), nodes.items.len);
    const clock = nodes.items[1];
    try std.testing.expectEqualStrings("taskbar/clock", clock.path.?);
    try std.testing.expectEqual(@as(i32, 620), clock.global_box.?.x);
    try std.testing.expectEqual(Bar.clock_id, @import("taskbar/native_bar_input.zig").targetAt(&bar, 550, 520));
}
