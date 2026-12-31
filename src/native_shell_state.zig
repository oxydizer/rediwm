//! Read the native bar's existing layout. No secondary layout, hit targets,
//! rendering, service calls, or app launches are performed by these queries.
const std = @import("std");
const p = @import("ipc/protocol.zig");
const Bar = @import("taskbar/native.zig");
const Item = @import("config").taskbar_items.Item;
const Box = Bar.Box;

pub const Head = struct { name: []const u8, x: i32, y: i32 };

fn rect(head: Head, box: Box) p.RectData {
    return .{ .x = head.x + box.x, .y = head.y + box.y, .width = box.width, .height = box.height };
}

fn nonempty(box: Box) bool {
    return box.width > 0 and box.height > 0;
}

fn localRect(bar: *const Bar, head: Head, box: Box) ?p.RectData {
    if (!nonempty(box)) return null;
    return rect(head, bar.outputBox(box));
}

fn panel(head: Head, box: Box, settled: bool) ?p.PanelStateData {
    if (!nonempty(box)) return null;
    return .{ .state = "open", .is_settled = settled, .box = rect(head, box) };
}

fn itemBox(bar: *const Bar, item: Item) Box {
    return switch (item) {
        .battery => bar.battery_box,
        .wifi => bar.wifi_box,
        .wired => bar.wired_box,
        .volume => bar.volume_box,
        .clock => bar.clock_box,
        .power => bar.power_box,
        .input_source => bar.source_box,
        .transfers => bar.transfer_box,
        .notifications => bar.notice_box,
        .capture => unionBox(unionBox(bar.capture_box, bar.recording_duration_box), unionBox(bar.capture_folder_box, bar.capture_dismiss_box)),
        .start => bar.start_box,
        // Unsupported or modelled as their own distinct lists.
        .desktop_mode, .windows, .tray => .{},
    };
}

fn unionBox(a: Box, b: Box) Box {
    if (!nonempty(a)) return b;
    if (!nonempty(b)) return a;
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .width = @max(a.x + a.width, b.x + b.width) - x, .height = @max(a.y + a.height, b.y + b.height) - y };
}

/// Common panel summary. No allocations or chip scan on get_state.
pub fn summary(bar: *const Bar, head: Head, selected_primary: bool) p.ShellStateData {
    var result: p.ShellStateData = .{};
    if (!bar.visible or !nonempty(bar.box)) return result;
    result.taskbar_count = 1;
    const settled = !bar.dirty;
    if (selected_primary) switch (bar.activeMenu()) {
        .start => {
            if (panel(head, bar.start.box, settled)) |bounds| {
                var data = bounds;
                data.category = @tagName(bar.start.model.category);
                data.selected_index = @intCast(bar.start.model.selected_index);
                data.result_count = bar.start.model.results.len;
                // Start search text is intentionally omitted, as in get_state.
                result.start_menu = data;
            }
        },
        .power_menu => result.power_menu = panel(head, bar.power_menu.box, settled),
        .settings => {
            // The interim embedded Settings panel is distinct from the
            // production external Settings app, which is a regular window.
            if (panel(head, bar.settings.box, settled)) |bounds| {
                var data = bounds;
                data.category = @tagName(bar.settings.page);
                result.control_center = data;
            }
        },
        else => {},
    };
    return result;
}

/// Like Classic, list all visible bars and only the requested output's
/// panels. Clint currently has one bar, attached to head zero.
pub fn detail(bar: *Bar, head: Head, selected_primary: bool, allocator: std.mem.Allocator) !p.ShellDetailResult {
    return detailWithTestSearch(bar, head, selected_primary, false, allocator);
}

pub fn detailWithTestSearch(bar: *Bar, head: Head, selected_primary: bool, include_test_search: bool, allocator: std.mem.Allocator) !p.ShellDetailResult {
    const panels = summary(bar, head, selected_primary);
    var result: p.ShellDetailResult = .{
        .taskbars = &.{},
        .start_menu = panels.start_menu,
        .power_menu = panels.power_menu,
        .control_center = panels.control_center,
        .polkit_dialog = panels.polkit_dialog,
    };
    // Only the private simulated-seat inspector may observe typed search text.
    // The ordinary state summary and live session queries remain redacted.
    if (include_test_search) {
        if (result.start_menu) |*menu_state| {
            const query = bar.start.model.query.items;
            if (query.len != 0) menu_state.search_text = try allocator.dupe(u8, query);
        }
    }
    if (panels.taskbar_count == 0) return result;
    var chips: std.ArrayList(p.TaskbarChipData) = .empty;
    for (bar.chips.items) |chip| {
        const box = localRect(bar, head, chip.box) orelse continue;
        try chips.append(allocator, .{ .window_id = chip.id, .title = chip.title, .box = box, .is_active = chip.active, .is_urgent = chip.attention });
    }

    var items: std.ArrayList(p.TaskbarItemData) = .empty;
    for (bar.sections.order) |item| {
        if (item == .start or item == .windows or item == .tray) continue;
        try items.append(allocator, .{
            .name = @tagName(item),
            .visible = item != .desktop_mode and bar.sections.resolved(item, bar.network_presence),
            .box = localRect(bar, head, itemBox(bar, item)),
        });
    }

    var tray: std.ArrayList(p.TaskbarItemData) = .empty;
    if (bar.tray.service) |*service| {
        for (bar.tray.cells[0..bar.tray.count]) |cell| {
            const entry = service.find(cell.id) orelse continue;
            if (!entry.ready or entry.passive) continue;
            const box = localRect(bar, head, cell.box) orelse continue;
            try tray.append(allocator, .{ .name = entry.service, .visible = true, .box = box });
        }
    }
    const bars = try allocator.alloc(p.TaskbarData, 1);
    bars[0] = .{
        .output = head.name,
        .box = rect(head, bar.box),
        .start_button_box = localRect(bar, head, bar.start_box) orelse .{},
        .right_items = try items.toOwnedSlice(allocator),
        .app_tray = try tray.toOwnedSlice(allocator),
        .tray_menu = if (bar.activeMenu() == .tray and nonempty(bar.tray.menu_box)) rect(head, bar.tray.menu_box) else null,
        .chips = try chips.toOwnedSlice(allocator),
    };
    result.taskbars = bars;
    return result;
}

test "native read IPC shell details use painted bar geometry and head origin" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bar = try a.create(Bar);
    bar.* = .{};
    bar.box = .{ .x = 12, .y = 700, .width = 900, .height = 40 };
    bar.start_box = .{ .x = 4, .y = 2, .width = 32, .height = 32 };
    bar.clock_box = .{ .x = 810, .y = 2, .width = 80, .height = 36 };
    try bar.chips.append(a, .{ .id = 12, .title = "Test", .app_id = "test", .active = true, .minimized = false, .box = .{ .x = 50, .y = 3, .width = 120, .height = 34 } });
    // Hidden or overflowed chips in the existing model have an empty box.
    try bar.chips.append(a, .{ .id = 13, .title = "Hidden", .app_id = "test", .active = false, .minimized = true, .box = .{} });
    bar.start.open = true;
    bar.start.box = .{ .x = 9, .y = 200, .width = 400, .height = 498 };
    bar.visible = true;
    const head: Head = .{ .name = "eDP-1", .x = -1000, .y = 50 };
    const result = try detail(bar, head, true, a);
    try t.expectEqual(@as(usize, 1), result.taskbars.len);
    const data = result.taskbars[0];
    try t.expectEqualStrings("eDP-1", data.output);
    try t.expectEqual(@as(i32, -988), data.box.x);
    try t.expectEqual(@as(i32, 750), data.box.y);
    try t.expectEqual(@as(i32, -984), data.start_button_box.x);
    try t.expectEqual(@as(i32, 752), data.start_button_box.y);
    try t.expectEqual(@as(usize, 1), data.chips.len);
    try t.expect(data.chips[0].is_active and data.chips[0].window_id == 12);
    try t.expectEqual(@as(i32, -938), data.chips[0].box.x);
    const clock = for (data.right_items) |item| {
        if (std.mem.eql(u8, item.name, "clock")) break item;
    } else return error.ClockMissing;
    try t.expect(clock.visible and clock.box.?.x == -178 and clock.box.?.y == 752);
    try t.expect(result.start_menu != null and result.start_menu.?.box.x == -991 and result.start_menu.?.box.y == 250);
    try t.expect(result.start_menu.?.search_text == null and !result.start_menu.?.is_settled);
    try bar.start.model.query.appendSlice(a, "fixture query");
    try t.expect((try detail(bar, head, true, a)).start_menu.?.search_text == null);
    try t.expectEqualStrings("fixture query", (try detailWithTestSearch(bar, head, true, true, a)).start_menu.?.search_text.?);
    try t.expect(summary(bar, head, true).start_menu.?.search_text == null);
    try t.expect((try detailWithTestSearch(bar, head, false, true, a)).start_menu == null);
    bar.dirty = false;
    try t.expect((try detail(bar, head, true, a)).start_menu.?.is_settled);
    const secondary = try detail(bar, head, false, a);
    try t.expect(secondary.start_menu == null and secondary.taskbars.len == 1);
    bar.visible = false;
    const hidden = try detail(bar, head, true, a);
    try t.expect(hidden.start_menu == null and hidden.taskbars.len == 0);
}
