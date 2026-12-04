//! Bluetooth device list and details, using the shared settings widgets.
const i18n = @import("i18n");
const std = @import("std");
const ui = @import("ui");
const panel = @import("../panel.zig");
const bt = @import("../../bluetooth.zig");
const gpa = @import("../../main.zig").gpa;
const W = ui.layout.Widget;
const A = std.mem.Allocator;
const eq = std.mem.eql;

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    adapter_path: bt.Path = .{},
    selected: bt.Path = .{},
    rows: [256]bt.Path = @splat(.{}),
    adapter_paths: [16]bt.Path = @splat(.{}),
    search: ?*W = null,
    search_data: ?ui.layout.TextInputData = null,
    pin: ?*W = null,
    pin_data: ?ui.layout.TextInputData = null,
    list: ?*W = null,
    focus_name: bt.Path = .{},
    nearby: bool = false,
    forgetting: bool = false,
    pub fn capture(section: *Section) void {
        section.focus_name = .{};
        if (ui.input.current.focused) |w| if (w.name) |name| section.focus_name.set(name);
    }
    fn saveFields(section: *Section) void {
        if (section.search) |w| section.search_data = w.kind.text_input;
        if (section.pin) |w| section.pin_data = w.kind.text_input;
        section.search = null;
        section.pin = null;
    }
    pub fn clearPin(section: *Section) void {
        if (section.pin) |w| section.pin_data = w.kind.text_input;
        if (section.pin_data) |pin_data| {
            @memset(pin_data.value, 0);
            gpa.free(pin_data.value);
        }
        if (section.pin) |w| w.kind.text_input.value = @constCast(&[_]u8{});
        section.pin_data = null;
        section.pin = null;
    }
    pub fn deinit(section: *Section) void {
        section.saveFields();
        section.clearPin();
        if (section.search_data) |search_data| gpa.free(search_data.value);
        section.arena.deinit();
    }
};
fn text(value: []const u8, size: f32, dim: bool) W {
    const palette = panel.palette();
    return .{ .kind = .{ .text = .{ .content = value, .font_size = size, .weight = if (dim) 400 else 600, .color = if (dim) palette.dim else palette.fg } } };
}
fn icon(id: ui.layout.IconId, size: f32) W {
    return .{ .kind = .{ .icon = .{ .id = id, .color = panel.palette().fg } }, .width = .{ .fixed = size }, .height = .{ .fixed = size } };
}
fn group(a: A, dir: ui.layout.Direction, items: []const W) !W {
    return .{ .kind = .container, .direction = dir, .gap = 10, .@"align" = if (dir == .row) .center else .stretch, .width = .{ .percent = 1 }, .children = try a.dupe(W, items) };
}
fn card(a: A, items: []const W) !W {
    var w = try group(a, .column, items);
    const palette = panel.palette();
    w.kind = .{ .rect = .{ .color = palette.app_item, .radius = palette.settings_card_radius, .border_width = 1, .border_color = palette.app_item_border, .relief = palette.settings_card_relief } };
    w.padding = ui.layout.Edges.all(14);
    w.gap = 14;
    return w;
}
fn button(cc: *panel.ControlCenter, name: []const u8, label: []const u8, id: usize, disabled: bool) W {
    return .{ .name = name, .kind = .{ .button = .{ .label = label, .owner = cc, .id = id, .on_click = clicked, .state = if (disabled) .disabled else .idle } }, .height = .{ .fixed = 34 } };
}
fn toggle(cc: *panel.ControlCenter, name: []const u8, id: usize, on: bool, disabled: bool) W {
    return .{ .name = name, .kind = .{ .toggle = .{ .style = .settings, .on = on, .disabled = disabled, .owner = cc, .id = id, .on_change = switched } } };
}
fn glyph(device: *const bt.Device) ui.layout.IconId {
    const value = device.icon.slice();
    if (std.mem.indexOf(u8, value, "keyboard") != null) return .keyboard;
    if (std.mem.indexOf(u8, value, "mouse") != null) return .mouse;
    if (std.mem.indexOf(u8, value, "audio") != null or device.audio) return .headphones;
    if (eq(u8, value, "computer")) return .display;
    return .bluetooth;
}
fn status(a: A, value: []const u8, connected: bool) !W {
    const palette = panel.palette();
    return group(a, .row, &.{
        .{ .kind = .{ .rect = .{ .color = if (connected) palette.status_connected else palette.dim, .radius = 4 } }, .width = .{ .fixed = 7 }, .height = .{ .fixed = 7 } }, text(value, 13, true),
    });
}
fn currentAdapter(section: *Section, manager: *bt.Manager) ?*const bt.Adapter {
    if (manager.adapter(section.adapter_path)) |found| return found;
    if (manager.adapter_count == 0) return null;
    section.adapter_path = manager.adapters[0].path;
    return &manager.adapters[0];
}
pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    const saved = if (section.list) |list| list.kind.scroll_container else ui.layout.ScrollState{};
    section.saveFields();
    section.list = null;
    if (cc.server.bluetooth) |manager| {
        if (manager.prompt != .pin and manager.prompt != .passkey) section.clearPin();
        if (manager.find(section.selected) == null) {
            section.selected = .{};
            section.forgetting = false;
        }
    }
    _ = section.arena.reset(.retain_capacity);
    section.root = tree(section, cc, section.arena.allocator()) catch panel.outOfMemory();
    if (section.list) |list| list.kind.scroll_container = saved;
}
fn tree(section: *Section, cc: *panel.ControlCenter, a: A) !W {
    const maybe_manager = cc.server.bluetooth;
    const chosen = if (maybe_manager) |manager| currentAdapter(section, manager) else null;
    const enabled = if (chosen) |adapter| adapter.powered else false;
    const busy = if (maybe_manager) |manager| manager.busy else false;
    const scanning = if (maybe_manager) |manager| manager.scan_path.len > 0 else false;
    var radio_label = try group(a, .column, &.{ text(i18n.tr("Bluetooth"), 24, false), text(i18n.tr("Connect and manage your Bluetooth devices."), 13, true) });
    radio_label.width = .{ .flex = 1 };
    radio_label.gap = 6;
    var pair = button(cc, "bluetooth_scan", if (scanning) i18n.tr("Stop Searching") else i18n.tr("Pair New Device"), 0, !enabled or busy);
    pair.kind.button.variant = .primary;
    pair.kind.button.leading_icon = if (scanning) .close else .plus;
    var controls = try group(a, .row, &.{ radio_label, toggle(cc, "bluetooth_enabled", 0, enabled, chosen == null or busy), pair });
    if (cc.panel_box.width < 900) {
        controls.direction = .column;
        controls.@"align" = .stretch;
    }
    var children: std.ArrayList(W) = .empty;
    try children.append(a, controls);
    if (maybe_manager) |manager| if (manager.adapter_count > 1) {
        const labels = try a.alloc([]const u8, manager.adapter_count);
        var selected: usize = 0;
        for (manager.adapters[0..manager.adapter_count], 0..) |adapter, i| {
            section.adapter_paths[i] = adapter.path;
            labels[i] = try a.dupe(u8, if (adapter.name.len > 0) adapter.name.slice() else adapter.path.slice());
            if (eq(u8, adapter.path.slice(), section.adapter_path.slice())) selected = i;
        }
        try children.append(a, .{ .name = "bluetooth_adapter", .kind = .{ .select = .{ .labels = labels, .selected = selected, .owner = cc, .on_change = adapterChanged } }, .height = .{ .fixed = 34 }, .width = .{ .percent = 1 } });
    };
    const stacked = cc.panel_box.width < 1000;
    var devices = try deviceList(section, cc, a, enabled);
    devices.width = if (stacked) .{ .percent = 1 } else .{ .flex = 1 };
    var details = try deviceDetails(section, cc, a);
    details.width = if (stacked) .{ .percent = 1 } else .{ .flex = 1.25 };
    var columns = try group(a, if (stacked) .column else .row, &.{ devices, details });
    columns.@"align" = .start;
    columns.gap = 16;
    try children.append(a, columns);
    if (maybe_manager) |manager| if (manager.message.len > 0) try children.append(a, text(manager.message, 13, true));
    return group(a, .column, children.items);
}
fn deviceList(section: *Section, cc: *panel.ControlCenter, a: A, enabled: bool) !W {
    const maybe_manager = cc.server.bluetooth;
    if (section.search_data == null) section.search_data = .{ .placeholder = i18n.tr("Search devices…"), .value = try gpa.dupe(u8, ""), .field = .{ .leading_icon = .search }, .owner = cc, .on_change = searchChanged };
    var items: std.ArrayList(W) = .empty;
    try items.append(a, panel.sectionTitle(if (section.nearby) i18n.tr("Available Devices") else i18n.tr("Paired Devices")));
    try items.append(a, .{ .name = "bluetooth_search", .kind = .{ .text_input = section.search_data.? }, .height = .{ .fixed = 36 }, .width = .{ .percent = 1 } });
    if (section.nearby) try items.append(a, button(cc, "bluetooth_paired", i18n.tr("Show Paired Devices"), 1, false));
    var rows: std.ArrayList(W) = .empty;
    var count: usize = 0;
    if (maybe_manager) |manager| for (manager.devices[0..manager.count]) |*device| {
        if (!eq(u8, device.adapter.slice(), section.adapter_path.slice()) or (!section.nearby and !device.paired)) continue;
        if (section.search_data.?.value.len > 0 and std.ascii.findIgnoreCase(device.title(), section.search_data.?.value) == null and std.ascii.findIgnoreCase(device.address.slice(), section.search_data.?.value) == null) continue;
        const selected = eq(u8, device.path.slice(), section.selected.slice());
        section.rows[count] = device.path;
        const state = if (device.connected) i18n.tr("Connected") else if (device.blocked) i18n.tr("Blocked") else if (device.paired) i18n.tr("Not connected") else i18n.tr("Ready to pair");
        const subtitle = if (device.battery) |pct| try std.fmt.allocPrint(a, "{s} · {d}%", .{ state, pct }) else state;
        var labels = try group(a, .column, &.{ text(try a.dupe(u8, device.title()), 14, false), try status(a, subtitle, device.connected) });
        labels.width = .{ .flex = 1 };
        labels.gap = 5;
        try rows.append(a, .{ .name = try std.fmt.allocPrint(a, "bluetooth_device_{d}", .{count}), .kind = .{ .row = .{ .selected = selected, .owner = cc, .id = count, .on_click = selectedDevice } }, .height = .{ .fixed = 66 }, .width = .{ .percent = 1 }, .padding = ui.layout.Edges.xy(10, 0), .@"align" = .center, .gap = 12, .children = try a.dupe(W, &.{ icon(glyph(device), 26), labels, icon(.chevron_right, 12) }) });
        count += 1;
    };
    if (count == 0) {
        const message: []const u8 = if (maybe_manager == null or !maybe_manager.?.available) i18n.tr("Bluetooth service is unavailable") else if (maybe_manager.?.adapter_count == 0) i18n.tr("No Bluetooth adapter found") else if (!enabled) i18n.tr("Bluetooth is turned off") else if (section.search_data.?.value.len > 0) i18n.tr("No matching devices") else if (section.nearby) i18n.tr("Put your device in pairing mode. Nearby devices appear here.") else i18n.tr("No paired devices. Choose Pair New Device to get started.");
        try rows.append(a, text(message, 13, true));
    }
    var list = try group(a, .column, rows.items);
    list.name = "bluetooth_devices";
    list.kind = .{ .scroll_container = .{} };
    list.height = .{ .fixed = if (cc.panel_box.width < 1000) 220 else @max(240, @as(f32, @floatFromInt(cc.panel_box.height)) - 270) };
    list.padding.right = ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width);
    list.gap = 4;
    try items.append(a, list);
    var result = try card(a, items.items);
    result.name = "bluetooth_list";
    section.search = &result.children[1];
    section.list = &result.children[result.children.len - 1];
    return result;
}
fn setting(cc: *panel.ControlCenter, a: A, title: []const u8, description: []const u8, name: []const u8, id: usize, on: bool, disabled: bool) !W {
    var labels = try group(a, .column, &.{ text(title, 14, false), text(description, 12, true) });
    labels.width = .{ .flex = 1 };
    labels.gap = 4;
    return group(a, .row, &.{ labels, toggle(cc, name, id, on, disabled) });
}
fn deviceDetails(section: *Section, cc: *panel.ControlCenter, a: A) !W {
    const maybe_manager = cc.server.bluetooth;
    const device = if (maybe_manager) |manager| manager.find(section.selected) else null;
    if (device == null) {
        const available_width = @as(f32, @floatFromInt(cc.panel_box.width)) - panel.sidebarWidth(cc) - 100;
        const description_width = if (cc.panel_box.width < 1000) available_width else (available_width - 16) * 1.25 / 2.25 - 32;
        return card(a, &.{ icon(.bluetooth, 48), panel.sectionTitle(i18n.tr("Select a device")), try panel.paragraph(cc.toplevel.render_scale, a, i18n.tr("View its connection, battery and device settings."), description_width, 13, true) });
    }
    const dev = device.?;
    const manager = maybe_manager.?;
    const adapter = manager.adapter(dev.adapter);
    const disabled = manager.busy or adapter == null or !adapter.?.powered;
    var name = try group(a, .column, &.{ text(try a.dupe(u8, dev.title()), 20, false), text(try a.dupe(u8, dev.address.slice()), 12, true), try status(a, if (dev.connected) i18n.tr("Connected") else i18n.tr("Not connected"), dev.connected) });
    name.width = .{ .flex = 1 };
    name.gap = 7;
    var badge: W = .{ .kind = .container, .width = .{ .fixed = 0 } };
    if (dev.battery) |percent| badge = .{ .name = "bluetooth_battery", .kind = .{ .battery = .{ .percent = percent } } };
    const header = try group(a, .row, &.{ icon(glyph(dev), 52), name });
    var items: std.ArrayList(W) = .empty;
    try items.append(a, header);
    if (dev.battery != null) try items.append(a, badge);
    if (dev.rssi) |rssi| try items.append(a, try card(a, &.{ panel.sectionTitle(i18n.tr("Connection")), text(try i18n.allocPrint(a, i18n.tr("Last reported signal: {signal} dBm"), .{ .signal = rssi }), 13, true) }));
    if (manager.pairing != null and eq(u8, manager.pairing.?.slice(), dev.path.slice())) {
        try items.append(a, try pairing(section, cc, a));
    } else {
        var connect = button(cc, "bluetooth_connect", if (!dev.paired) i18n.tr("Pair Device") else if (dev.connected) i18n.tr("Disconnect") else i18n.tr("Connect"), 2, disabled or dev.blocked or (!dev.paired and !manager.agent_ready));
        connect.kind.button.variant = .primary;
        try items.append(a, connect);
    }
    var profiles: std.ArrayList(W) = .empty;
    try profiles.append(a, panel.sectionTitle(i18n.tr("Profiles")));
    if (dev.audio) try profiles.append(a, try group(a, .row, &.{ icon(.music, 20), text(i18n.tr("Audio (A2DP) · High quality audio"), 13, true) }));
    if (dev.microphone) try profiles.append(a, try group(a, .row, &.{ icon(.mic_outline, 20), text(i18n.tr("Headset · Audio and microphone"), 13, true) }));
    if (dev.input) try profiles.append(a, try group(a, .row, &.{ icon(.keyboard, 20), text(i18n.tr("Input · Keyboard, mouse or controller"), 13, true) }));
    if (profiles.items.len == 1) try profiles.append(a, text(if (dev.paired) i18n.tr("No supported profiles reported") else i18n.tr("Profiles appear after pairing"), 12, true));
    if (dev.audio or dev.microphone) try profiles.append(a, button(cc, "bluetooth_audio", i18n.tr("Audio Settings"), 3, false));
    try items.append(a, try card(a, profiles.items));
    try items.append(a, try card(a, &.{ panel.sectionTitle(i18n.tr("Device Settings")), try setting(cc, a, i18n.tr("Trusted Device"), i18n.tr("Allow connections from this device without asking."), "bluetooth_trusted", 1, dev.trusted, manager.busy or !dev.paired), try setting(cc, a, i18n.tr("Blocked"), i18n.tr("Prevent this device from connecting."), "bluetooth_blocked", 2, dev.blocked, manager.busy) }));
    if (section.forgetting) {
        try items.append(a, text(i18n.tr("Forget this device? Pair it again to reconnect."), 13, true));
        try items.append(a, try group(a, .row, &.{ button(cc, "bluetooth_forget_confirm", i18n.tr("Forget Device"), 5, manager.busy), button(cc, "bluetooth_forget_cancel", i18n.tr("Cancel"), 6, false) }));
    } else try items.append(a, button(cc, "bluetooth_forget", i18n.tr("Forget Device"), 4, manager.busy));
    var result = try card(a, items.items);
    result.name = "bluetooth_details";
    return result;
}
fn pairing(section: *Section, cc: *panel.ControlCenter, a: A) !W {
    const manager = cc.server.bluetooth.?;
    var items: std.ArrayList(W) = .empty;
    try items.append(a, panel.sectionTitle(i18n.tr("Pairing")));
    switch (manager.prompt) {
        .none => try items.append(a, text(i18n.tr("Waiting for the device…"), 13, true)),
        .confirm => {
            try items.append(a, text(i18n.tr("Does this code match the code on your device?"), 13, true));
            try items.append(a, text(try a.dupe(u8, manager.code.slice()), 24, false));
        },
        .authorize => try items.append(a, text(i18n.tr("Allow pairing with this device?"), 13, true)),
        .display => {
            try items.append(a, text(i18n.tr("Enter this code on your device, then press Enter."), 13, true));
            try items.append(a, text(try a.dupe(u8, manager.code.slice()), 24, false));
        },
        .pin, .passkey => {
            if (section.pin_data == null) {
                section.pin_data = .{ .placeholder = i18n.tr("Pairing code"), .value = try gpa.dupe(u8, ""), .owner = cc, .on_change = pinChanged };
                section.focus_name.set("bluetooth_pin");
            }
            try items.append(a, text(if (manager.prompt == .pin) i18n.tr("Enter the device's PIN") else i18n.tr("Enter the device's six-digit passkey"), 13, true));
            try items.append(a, .{ .name = "bluetooth_pin", .kind = .{ .text_input = section.pin_data.? }, .width = .{ .percent = 1 }, .height = .{ .fixed = 36 } });
        },
    }
    if (manager.reply != null) try items.append(a, button(cc, "bluetooth_pair_accept", i18n.tr("Confirm Pairing"), 7, false));
    try items.append(a, button(cc, "bluetooth_pair_cancel", i18n.tr("Cancel Pairing"), 8, false));
    var result = try card(a, items.items);
    result.name = "bluetooth_pairing";
    for (result.children) |*w| if (w.kind == .text_input) {
        section.pin = w;
    };
    return result;
}
fn clicked(owner: ?*anyopaque, id: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner.?));
    const section = &cc.bluetooth;
    const manager = cc.server.bluetooth orelse return;
    switch (id) {
        0 => {
            section.nearby = true;
            if (manager.scan_path.len > 0) manager.stopScan() else manager.scan(section.adapter_path);
        },
        1 => {
            section.nearby = false;
            manager.stopScan();
        },
        2 => {
            const device = manager.find(section.selected) orelse return;
            manager.deviceAction(device.path, if (!device.paired) "Pair" else if (device.connected) "Disconnect" else "Connect");
        },
        3 => cc.pending_page = .audio,
        4 => section.forgetting = true,
        5 => {
            manager.remove(section.selected);
            section.forgetting = false;
        },
        6 => section.forgetting = false,
        7 => {
            const value = if (section.pin) |field| field.kind.text_input.value else "";
            manager.respond(true, value);
        },
        8 => {
            manager.cancelPair();
            section.clearPin();
        },
        else => {},
    }
    cc.refresh();
}
fn switched(owner: ?*anyopaque, id: usize, on: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner.?));
    const manager = cc.server.bluetooth orelse return;
    if (id == 0) {
        if (!on) manager.closed();
        manager.set(cc.bluetooth.adapter_path, "org.bluez.Adapter1", "Powered", on);
    } else manager.set(cc.bluetooth.selected, "org.bluez.Device1", if (id == 1) "Trusted" else "Blocked", on);
    cc.refresh();
}
fn selectedDevice(owner: ?*anyopaque, id: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner.?));
    const manager = cc.server.bluetooth orelse return;
    if (manager.pairing != null) manager.cancelPair();
    cc.bluetooth.clearPin();
    cc.bluetooth.selected = cc.bluetooth.rows[id];
    cc.bluetooth.forgetting = false;
    cc.refresh();
}
fn adapterChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner.?));
    if (cc.server.bluetooth) |manager| manager.closed();
    cc.bluetooth.adapter_path = cc.bluetooth.adapter_paths[index];
    cc.bluetooth.selected = .{};
    cc.bluetooth.forgetting = false;
    cc.refresh();
}
fn searchChanged(owner: ?*anyopaque, _: usize, _: []const u8) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner.?));
    cc.refresh();
}
fn pinChanged(_: ?*anyopaque, _: usize, _: []const u8) void {}
fn findNamed(root: *W, name: []const u8) ?*W {
    if (root.name) |name_value| if (eq(u8, name_value, name)) return root;
    for (root.children) |*child| if (findNamed(child, name)) |w| return w;
    return null;
}
pub fn restoreFocus(section: *Section, cc: *panel.ControlCenter) void {
    if (section.focus_name.len > 0) if (findNamed(&cc.root, section.focus_name.slice())) |w| {
        ui.input.current.focus(&cc.root, w);
        return;
    };
    if (section.pin) |w| ui.input.current.focus(&cc.root, w);
}
pub fn key(cc: *panel.ControlCenter, k: ui.input.Key) bool {
    if (k == .escape) {
        if (cc.server.bluetooth) |manager| if (manager.pairing != null) {
            clicked(cc, 8);
            return true;
        };
        if (cc.bluetooth.forgetting) {
            clicked(cc, 6);
            return true;
        }
    }
    if (k == .enter) if (ui.input.current.focused == cc.bluetooth.pin and cc.bluetooth.pin != null) {
        clicked(cc, 7);
        return true;
    };
    return false;
}
