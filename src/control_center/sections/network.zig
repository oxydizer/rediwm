//! Live NetworkManager settings. Widget storage belongs to the window;
//! passwords stay in locked, wiped storage, never in the tree's arena.
const i18n = @import("i18n");
const std = @import("std");
const panel = @import("../panel.zig");
const network = @import("../../network/manager.zig");
const secure = @import("../../network/secure_allocator.zig").allocator;
const gpa = @import("../../main.zig").gpa;
const ui = @import("ui");
const W = ui.layout.Widget;
const Allocator = std.mem.Allocator;
const widgets = @import("network_ui.zig");
const text = widgets.text;
const icon = widgets.icon;
const group = widgets.group;
const card = widgets.card;
const divider = widgets.divider;
const status = widgets.status;
const summary = widgets.summary;
const action = widgets.action;
const details = @import("network_details.zig");
const editor = @import("network_editor.zig");
const proxy_card = @import("network_proxy.zig");
const vpn_card = @import("network_vpn.zig");
const firewall = @import("firewall.zig");
const rfkill = @import("platform").rfkill;
const Server = @import("../../Server.zig");
const bluetooth = @import("../../bluetooth.zig");

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    ethernet_path: network.Path = .{},
    ethernet_paths: [16]network.Path = @splat(.{}),
    ethernet_count: usize = 0,
    rows: [256]network.Network = @splat(.{}),
    row_count: usize = 0,
    selected: ?network.Network = null,
    hidden: bool = false,
    security: network.Security = .personal,
    autojoin: bool = true,
    revealed: bool = false,
    password: ui.widgets.secret_input.Input = .{ .storage = @constCast(&[_]u8{}) },
    name_data: ?ui.layout.TextInputData = null,
    name_field: ?*W = null,
    list: ?*W = null,
    focus_name: network.Text(256) = .{},
    focus_requested: bool = false,
    message: []const u8 = "",
    copied: ?usize = null,
    edit: editor.State = .{},
    proxy: proxy_card.State = .{},
    /// A Wi-Fi network's Forget waits for a second click.
    forget_armed: bool = false,
    /// The VPN row whose Remove waits for a second click.
    vpn_forget: ?usize = null,
    /// What the last airplane-mode change did, when it failed.
    airplane_note: []const u8 = "",

    pub fn clearForm(section: *Section) void {
        section.password.clear();
        section.revealed = false;
        section.selected = null;
        section.hidden = false;
        section.message = "";
        if (section.name_field) |field| section.name_data = field.kind.text_input;
        if (section.name_data) |data| gpa.free(data.value);
        if (section.name_field) |field| field.kind.text_input.value = @constCast(&[_]u8{});
        section.name_field = null;
        section.name_data = null;
        section.focus_name = .{};
        section.focus_requested = false;
        section.forget_armed = false;
    }
    pub fn deinit(section: *Section) void {
        section.clearForm();
        section.edit.close();
        section.proxy.deinit();
        if (section.password.storage.len != 0) secure.free(section.password.storage);
        section.arena.deinit();
    }
    pub fn captureFocus(section: *Section) void {
        if (section.focus_requested) return;
        section.focus_name = .{};
        if (ui.input.current.focused) |widget| if (widget.name) |name| section.focus_name.set(name);
    }
};

fn switchWidget(cc: *panel.ControlCenter, name: []const u8, id: usize, on: bool, disabled: bool) W {
    return .{ .name = name, .kind = .{ .toggle = .{ .style = .settings, .on = on, .disabled = disabled, .owner = cc, .id = id, .on_change = switched } } };
}

pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    const saved_scroll = if (section.list) |list| list.kind.scroll_container else ui.layout.ScrollState{};
    if (section.name_field) |field| section.name_data = field.kind.text_input;
    section.name_field = null;
    section.edit.capture();
    section.proxy.capture();
    cc.firewall.capture();
    firewall.start(cc);
    section.list = null;
    _ = section.arena.reset(.retain_capacity);
    // A service/radio change closes the form and wipes any entered secret.
    if (cc.server.network) |manager| {
        if (!manager.available or !manager.enabled or !manager.hardware or manager.device.len == 0) section.clearForm();
        if (section.selected) |selected| {
            const found = for (manager.networks[0..manager.count]) |net| {
                if (network.sameNetwork(selected, net)) break net;
            } else null;
            if (found) |net| {
                section.selected = net;
                if (net.connected) {
                    section.password.clear();
                    section.revealed = false;
                }
            } else section.clearForm();
        }
    } else section.clearForm();
    section.root = tree(section, cc, section.arena.allocator()) catch panel.outOfMemory();
    if (section.list) |list| list.kind.scroll_container = saved_scroll;
}
fn tree(section: *Section, cc: *panel.ControlCenter, a: Allocator) !W {
    if (cc.firewall.managing) return wrapped(cc, a, try firewall.view(cc, a));
    const network_manager = cc.server.network;
    const available = if (network_manager) |manager| manager.available else false;
    const eth = if (network_manager) |manager| details.chosenEthernet(section, manager) else null;
    const connected_wifi: ?*const network.Network = if (network_manager) |manager| for (manager.networks[0..manager.count]) |*net| {
        if (net.connected) break net;
    } else null else null;
    const online = available and network_manager.?.connectivity == 4;
    const internet_state: []const u8 = if (!available) i18n.tr("Unavailable") else switch (network_manager.?.connectivity) {
        2 => i18n.tr("Sign-in required"),
        3 => i18n.tr("Limited access"),
        4 => i18n.tr("Connected"),
        else => if (network_manager.?.state >= 50) i18n.tr("Connected") else i18n.tr("Offline"),
    };
    const internet_detail: []const u8 = if (!available) i18n.tr("NetworkManager unavailable") else switch (network_manager.?.connectivity) {
        2 => i18n.tr("Open a browser to sign in"),
        3 => i18n.tr("No internet access"),
        4 => i18n.tr("You're online."),
        else => if (network_manager.?.state >= 50) i18n.tr("Internet access not verified") else i18n.tr("No internet connection"),
    };
    const wifi_state: []const u8 = if (!available) i18n.tr("Unavailable") else if (!network_manager.?.hardware) i18n.tr("Hardware blocked") else if (!network_manager.?.enabled) i18n.tr("Turned off") else if (network_manager.?.device.len == 0) i18n.tr("No adapter") else if (connected_wifi != null) i18n.tr("Connected") else i18n.tr("Not connected");
    const eth_detail = if (eth) |wired| if (wired.connected() and wired.link.v4.address.len != 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ try details.speed(a, wired.*), details.bareAddress(wired.link.v4.address.slice()) }) else try a.dupe(u8, wired.name.slice()) else i18n.tr("No wired adapter");
    const wifi_detail = if (connected_wifi) |net| try std.fmt.allocPrint(a, "{s} · {s}", .{ network.networkName(net), if (net.strength >= 80) @as([]const u8, i18n.tr("Excellent")) else if (net.strength >= 55) i18n.tr("Good") else i18n.tr("Weak") }) else i18n.tr("Wireless connections");
    const overview_width = panel.contentWidth(cc) - 2 * panel.metrics.card_padding;
    var description_width: f32 = 0;
    for ([_][]const u8{ internet_detail, eth_detail, wifi_detail }) |value| description_width = @max(description_width, ui.measure.textNaturalAtScale(value, .sans, 400, 12, cc.toplevel.render_scale).w);
    const stacked = overview_width < 3 * (@min(description_width, 260) + 74);
    var overview = try card(a, &.{
        try summary(a, .globe, i18n.tr("Internet"), internet_state, internet_detail, online),
        divider(!stacked),
        try summary(a, .ethernet, i18n.tr("Ethernet"), if (eth) |wired| wired.status() else i18n.tr("Unavailable"), eth_detail, if (eth) |wired| wired.connected() else false),
        divider(!stacked),
        try summary(a, .wifi, i18n.tr("Wi-Fi"), wifi_state, wifi_detail, connected_wifi != null),
    });
    overview.name = "network_overview";
    overview.direction = if (stacked) .column else .row;
    overview.@"align" = .stretch;
    for (overview.children) |*child| {
        if (child.kind == .container and stacked) child.width = .{ .percent = 1 };
    }
    overview.grid_span = true;
    var page: std.ArrayList(W) = .empty;
    try page.append(a, overview);
    if (try airplaneRow(cc, a)) |row| try page.append(a, spanning(row));
    if (network_manager) |manager| if (try accessRow(cc, a, manager)) |row| try page.append(a, spanning(row));
    try page.append(a, try ethernetCard(section, cc, a, eth));
    try page.append(a, try wifiCard(section, cc, a));
    try page.append(a, spanning(try wrapped(cc, a, try firewall.overview(cc, a))));
    if (try editor.build(cc, a)) |edit_card| try page.append(a, spanning(edit_card));
    try page.append(a, try vpn_card.build(cc, a));
    try page.append(a, try proxy_card.build(cc, a));
    var grid = panel.pageGrid(page.items);
    // Ethernet status and the Wi-Fi network list are used together. Their
    // controls fit at a smaller width than a general Settings card.
    grid.grid_breakpoint = 740;
    return grid;
}

fn spanning(widget: W) W {
    var result = widget;
    result.grid_span = true;
    return result;
}

/// Wraps the firewall's long lines to the page width.
fn wrapped(cc: *panel.ControlCenter, a: Allocator, widget: W) !W {
    var w = widget;
    const width = @max(80, @as(f32, @floatFromInt(cc.panel_box.width)) - panel.sidebarWidth(cc) - 80);
    try @import("keys.zig").wrap(cc.toplevel.render_scale, a, &w, width);
    return w;
}

/// Airplane mode: every radio blocked by software (`/dev/rfkill`), which
/// NetworkManager and BlueZ both follow. Hidden where there is no rfkill.
fn airplaneRow(cc: *panel.ControlCenter, a: Allocator) !?W {
    // No rfkill, or one we cannot read: there is no switch to offer.
    const state = rfkill.read(rfkill.system) catch return null;
    if (state.count == 0) return null;
    var labels = try group(a, .column, &.{ text(i18n.tr("Airplane mode"), 14, false), text(if (cc.network.airplane_note.len != 0) cc.network.airplane_note else if (state.hardBlocked()) i18n.tr("A hardware switch is blocking a radio.") else i18n.tr("Turns off Wi-Fi, Bluetooth and other radios."), 12, true) });
    labels.width = .{ .flex = 1 };
    labels.gap = 4;
    var toggle = switchWidget(cc, "network_airplane", 2, state.allBlocked(), state.hardBlocked());
    toggle.kind.toggle.disabled = state.hardBlocked();
    var row = try card(a, &.{try group(a, .row, &.{ icon(.power, 26, state.allBlocked()), labels, toggle })});
    row.name = "network_airplane_row";
    return row;
}

/// The Unlock prompt, or a line saying what the last change did.
fn accessRow(cc: *panel.ControlCenter, a: Allocator, manager: *const network.Manager) !?W {
    const locked = manager.access == .locked or manager.unlocking;
    const message: []const u8 = if (manager.unlocking) i18n.tr("Waiting for authentication…") else if (manager.access == .locked) i18n.tr("Unlock to change connection settings.") else if (manager.access == .denied) i18n.tr("Your account is not allowed to change network connections.") else if (cc.network.edit.open) "" else manager.edit_message;
    if (message.len == 0) return null;
    var label = text(message, 13, true);
    label.width = .{ .flex = 1 };
    if (!locked) return try group(a, .row, &.{label});
    var unlock = action(cc, "network_unlock", i18n.tr("Unlock"), 0, unlockClicked, manager.unlocking);
    unlock.kind.button.leading_icon = .lock;
    unlock.width = .auto;
    var row = try group(a, .row, &.{ label, unlock });
    row.name = "network_access";
    return row;
}
fn ethernetCard(section: *Section, cc: *panel.ControlCenter, a: Allocator, eth: ?*const network.Ethernet) !W {
    const network_manager = cc.server.network;
    const subtitle = if (eth) |wired| if (wired.driver.len != 0) try std.fmt.allocPrint(a, "{s} ({s})", .{ wired.name.slice(), wired.driver.slice() }) else try a.dupe(u8, wired.name.slice()) else i18n.tr("No wired adapter found");
    var labels = try group(a, .column, &.{ text(i18n.tr("Ethernet"), 20, false), text(subtitle, 12, true) });
    labels.width = .{ .flex = 1 };
    labels.gap = 4;
    const disabled = if (eth) |wired| !wired.managed or (!wired.carrier and !wired.active()) or network_manager.?.wired_pending != null else true;
    const header = try group(a, .row, &.{ icon(.ethernet, 28, false), labels, switchWidget(cc, "ethernet_enabled", 0, if (eth) |wired| wired.active() else false, disabled) });
    var items: std.ArrayList(W) = .empty;
    try items.append(a, header);
    section.ethernet_count = if (network_manager) |manager| manager.ethernet_count else 0;
    if (section.ethernet_count > 1) {
        const names = try a.alloc([]const u8, section.ethernet_count);
        var selected: usize = 0;
        for (network_manager.?.ethernet[0..section.ethernet_count], 0..) |wired, i| {
            section.ethernet_paths[i] = wired.path;
            names[i] = try a.dupe(u8, wired.name.slice());
            if (std.mem.eql(u8, wired.path.slice(), section.ethernet_path.slice())) selected = i;
        }
        try items.append(a, .{ .name = "ethernet_adapter", .kind = .{ .select = .{ .labels = names, .selected = selected, .owner = cc, .on_change = adapterChanged } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 34 } });
    }
    var rows = try card(a, try details.ethernetRows(cc, a, eth));
    rows.gap = 6;
    try items.append(a, rows);
    if (eth) |wired| {
        var edit = action(cc, "ethernet_edit", i18n.tr("Edit settings…"), 1, editClicked, ethernetProfile(network_manager, wired).len == 0 or cc.network.edit.open);
        edit.kind.button.variant = .secondary;
        edit.width = .auto;
        try items.append(a, edit);
    }
    if (network_manager) |manager| {
        if (manager.wired_message.len > 0) try items.append(a, text(manager.wired_message, 12, true));
    }
    var result = try card(a, items.items);
    result.name = "ethernet_card";
    return result;
}
fn ethernetProfile(network_manager: ?*network.Manager, ethernet: *const network.Ethernet) []const u8 {
    const manager = network_manager orelse return "";
    if (details.profileOf(manager, ethernet.active_connection.slice())) |saved| return saved.path.slice();
    return ethernet.profile.slice();
}

fn wifiCard(section: *Section, cc: *panel.ControlCenter, a: Allocator) !W {
    const network_manager = cc.server.network;
    const available = if (network_manager) |manager| manager.available and manager.hardware and manager.enabled and manager.device.len != 0 else false;
    const busy = if (network_manager) |manager| manager.busy else false;
    var title = text(i18n.tr("Wi-Fi"), 20, false);
    title.width = .{ .flex = 1 };
    var scan = action(cc, "wifi_scan", "", 0, scanClicked, !available or network_manager.?.searching());
    scan.kind.button.icon = .refresh;
    scan.kind.button.variant = .ghost;
    scan.width = .{ .fixed = 30 };
    const header = try group(a, .row, &.{ title, scan, switchWidget(cc, "wifi_enabled", 1, if (network_manager) |manager| manager.enabled else false, if (network_manager) |manager| !manager.available or !manager.hardware or manager.device.len == 0 or manager.busy else true) });
    var items: std.ArrayList(W) = .empty;
    try items.append(a, header);
    try items.append(a, divider(false));
    var rows: std.ArrayList(W) = .empty;
    section.row_count = if (available) network_manager.?.count else 0;
    for (0..section.row_count) |i| {
        section.rows[i] = network_manager.?.networks[i];
        const net = &section.rows[i];
        const selected = if (section.selected) |chosen| network.sameNetwork(chosen, net.*) else false;
        var labels = try group(a, .column, &.{ text(try a.dupe(u8, network.networkName(net)), 15, false), text(network.networkSubtitle(net.*), 12, true) });
        labels.width = .{ .flex = 1 };
        labels.gap = 5;
        var glyph = icon(.wifi, 26, false);
        glyph.kind.icon.color[3] *= 0.45 + @as(f32, @floatFromInt(net.strength)) / 100 * 0.55;
        const children = try a.dupe(W, &.{ glyph, labels, if (net.security != .open) icon(.lock, 14, false) else .{ .kind = .container, .width = .{ .fixed = 14 } }, if (selected or net.connected) icon(if (selected) .chevron_up else .chevron_right, 12, false) else .{ .kind = .container, .width = .{ .fixed = 12 } } });
        try rows.append(a, .{ .name = try std.fmt.allocPrint(a, "wifi_network_{d}", .{i}), .kind = .{ .row = .{ .owner = cc, .id = i, .on_click = networkClicked, .selected = selected or net.connected, .state = if (busy) .disabled else .idle } }, .height = .{ .fixed = 64 }, .width = .{ .percent = 1 }, .padding = ui.layout.Edges.xy(10, 0), .@"align" = .center, .gap = 10, .children = children });
        if (selected) try rows.append(a, try form(section, cc, a));
    }
    if (section.row_count == 0) {
        const message: []const u8 = if (network_manager) |manager| if (!manager.available) i18n.tr("NetworkManager is unavailable") else if (!manager.hardware) i18n.tr("Wi-Fi is disabled by the hardware switch") else if (!manager.enabled) i18n.tr("Wi-Fi is turned off") else if (manager.device.len == 0) i18n.tr("No Wi-Fi adapter found") else if (manager.searching()) i18n.tr("Searching for networks…") else i18n.tr("No networks found. Scan to try again.") else i18n.tr("NetworkManager is unavailable");
        var empty = try group(a, .column, &.{ icon(.wifi, 32, false), text(message, 13, true) });
        empty.padding = ui.layout.Edges.all(16);
        empty.gap = 16;
        try rows.append(a, empty);
    }
    if (available) {
        try rows.append(a, divider(false));
        var hidden = action(cc, "wifi_hidden", i18n.tr("Join Hidden Network"), 0, hiddenClicked, busy);
        hidden.kind.button.variant = .ghost;
        hidden.kind.button.leading_icon = .plus;
        hidden.kind.button.trailing_icon = if (section.hidden) .chevron_up else .chevron_down;
        hidden.width = .{ .percent = 1 };
        hidden.height = .{ .fixed = 44 };
        try rows.append(a, hidden);
        if (section.hidden) try rows.append(a, try form(section, cc, a));
    }
    const list = try a.create(W);
    list.* = try group(a, .column, rows.items);
    list.name = "wifi_networks";
    list.kind = .{ .scroll_container = .{} };
    list.height = .{ .fixed = @max(220, @as(f32, @floatFromInt(cc.panel_box.height)) - 345) };
    list.padding.right = ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width);
    list.gap = 4;
    try items.append(a, list.*);
    const message = if (section.message.len > 0) section.message else if (network_manager) |manager| manager.message else "";
    if (message.len > 0 and available) try items.append(a, text(message, 12, true));
    var result = try card(a, items.items);
    result.name = "wifi_card";
    section.list = &result.children[2];
    return result;
}
fn form(section: *Section, cc: *panel.ControlCenter, a: Allocator) !W {
    if (section.selected) |net| {
        if (net.connected) {
            var shown: std.ArrayList(W) = .empty;
            try shown.append(a, try wifiActions(section, cc, a, net));
            try shown.appendSlice(a, try details.wifiRows(cc, a, net));
            var result = try group(a, .column, shown.items);
            result.gap = 2;
            return result;
        }
        if (net.security == .unsupported and net.saved.len == 0) return group(a, .column, &.{text(i18n.tr("Configure this network with a network tool"), 12, true)});
    }
    var items: std.ArrayList(W) = .empty;
    if (section.hidden) {
        if (section.name_data == null) section.name_data = .{ .placeholder = i18n.tr("Network name (SSID)"), .value = try gpa.dupe(u8, ""), .owner = cc, .on_change = nameChanged };
        const field = try a.create(W);
        field.* = .{ .name = "wifi_ssid", .kind = .{ .text_input = section.name_data.? }, .width = .{ .percent = 1 }, .height = .{ .fixed = 36 } };
        try items.append(a, text(i18n.tr("Network name"), 12, true));
        try items.append(a, field.*);
        try items.append(a, text(i18n.tr("Security"), 12, true));
        try items.append(a, .{ .name = "wifi_security", .kind = .{ .select = .{ .labels = panel.translatedLabels(&.{ i18n.msg("WPA2 / WPA3 Personal"), i18n.msg("WPA3 Personal"), i18n.msg("Open") }), .selected = if (section.security == .personal) 0 else if (section.security == .sae) 1 else 2, .owner = cc, .on_change = securityChanged } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 34 } });
    }
    const net = section.selected orelse network.Network{ .security = section.security };
    if (!section.hidden and net.saved.len != 0) try items.append(a, try wifiActions(section, cc, a, net));
    if (net.security == .personal or net.security == .sae) {
        if (section.password.storage.len == 0) {
            section.password.storage = try secure.alloc(u8, 128);
            @memset(section.password.storage, 0);
        }
        try items.append(a, text(if (net.saved.len != 0) i18n.tr("Password (leave empty to use saved)") else i18n.tr("Password"), 12, true));
        var reveal = action(cc, "wifi_reveal", "", 0, revealClicked, false);
        reveal.kind.button.icon = if (section.revealed) .eye else .eye_off;
        reveal.kind.button.variant = .ghost;
        reveal.width = .{ .fixed = 34 };
        try items.append(a, try group(a, .row, &.{
            .{ .name = "wifi_password", .kind = .{ .secret_input = .{ .placeholder = i18n.tr("Password"), .input = &section.password, .revealed = section.revealed } }, .width = .{ .flex = 1 }, .height = .{ .fixed = 36 } }, reveal,
        }));
    }
    if (net.saved.len == 0) try items.append(a, .{ .name = "wifi_autojoin", .kind = .{ .checkbox = .{ .label = i18n.tr("Connect automatically"), .checked = section.autojoin, .owner = cc, .on_change = autojoinChanged } }, .width = .{ .percent = 1 } });
    var join = action(cc, "wifi_join", i18n.tr("Connect"), 0, joinClicked, cc.server.network.?.busy);
    join.kind.button.variant = .primary;
    var ordered: [2]W = undefined;
    var buttons = try group(a, .row, panel.footerButtons(&.{ .{ .widget = action(cc, "wifi_cancel", i18n.tr("Cancel"), 0, cancelClicked, false), .role = .cancel }, .{ .widget = join, .role = .primary } }, &ordered));
    buttons.justify = .end;
    try items.append(a, buttons);
    var result = try group(a, .column, items.items);
    result.padding = ui.layout.Edges.all(10);
    if (section.hidden) section.name_field = &result.children[1];
    return result;
}
/// Edit, Forget and (for the connected network) Disconnect and auto-connect.
fn wifiActions(section: *Section, cc: *panel.ControlCenter, a: Allocator, net: network.Network) !W {
    const manager = cc.server.network.?;
    const profile = if (net.connected) manager.wifi.profile.slice() else net.saved.slice();
    const saved = network.savedAt(manager, profile);
    const locked = manager.access == .locked or manager.access == .denied or manager.unlocking or manager.edit_busy;
    var items: std.ArrayList(W) = .empty;
    if (saved) |saved_network| {
        var toggle: W = .{ .name = "wifi_autoconnect", .kind = .{ .checkbox = .{ .label = i18n.tr("Connect automatically"), .checked = saved_network.autoconnect, .disabled = locked, .owner = cc, .on_change = autoconnectToggled } }, .width = .{ .percent = 1 } };
        toggle.padding = ui.layout.Edges.xy(0, 6);
        try items.append(a, toggle);
    }
    var buttons: std.ArrayList(W) = .empty;
    if (net.connected) {
        var disconnect = action(cc, "wifi_disconnect", i18n.tr("Disconnect"), 0, disconnectClicked, manager.busy);
        disconnect.kind.button.variant = .secondary;
        try buttons.append(a, disconnect);
    }
    if (profile.len != 0) {
        var edit = action(cc, "wifi_edit", i18n.tr("Edit settings…"), 0, editClicked, section.edit.open);
        edit.kind.button.variant = .secondary;
        try buttons.append(a, edit);
        var forget = action(cc, "wifi_forget", if (section.forget_armed) i18n.tr("Confirm forget") else i18n.tr("Forget"), 0, wifiForgetClicked, locked);
        forget.kind.button.variant = .ghost;
        try buttons.append(a, forget);
    }
    if (buttons.items.len != 0) {
        var row = try group(a, .row, buttons.items);
        row.padding = ui.layout.Edges.xy(0, 6);
        try items.append(a, row);
    }
    return group(a, .column, items.items);
}
fn unlockClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    if (cc.server.network) |manager| manager.unlock();
    cc.refresh();
}
fn disconnectClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    if (cc.server.network) |manager| manager.disconnectWifi();
}
/// Edit for the Wi-Fi network in the list (id 0) or the Ethernet adapter (id 1).
fn editClicked(raw: ?*anyopaque, id: usize) void {
    const cc = owner(raw);
    const manager = cc.server.network orelse return;
    if (id == 1) {
        const eth = details.chosenEthernet(&cc.network, manager) orelse return;
        return editor.open(cc, ethernetProfile(manager, eth));
    }
    const net = cc.network.selected orelse return;
    editor.open(cc, if (net.connected) manager.wifi.profile.slice() else net.saved.slice());
}
fn wifiForgetClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    const section = &cc.network;
    const manager = cc.server.network orelse return;
    const net = section.selected orelse return;
    if (!section.forget_armed) {
        section.forget_armed = true;
        return cc.refresh();
    }
    const profile = if (net.connected) manager.wifi.profile.slice() else net.saved.slice();
    manager.forget(profile);
    section.clearForm();
    cc.refresh();
}
fn autoconnectToggled(raw: ?*anyopaque, _: usize, on: bool) void {
    const cc = owner(raw);
    const manager = cc.server.network orelse return;
    const net = cc.network.selected orelse return;
    manager.setAutoconnect(if (net.connected) manager.wifi.profile.slice() else net.saved.slice(), on);
}
fn owner(raw: ?*anyopaque) *panel.ControlCenter {
    return @ptrCast(@alignCast(raw.?));
}
/// Turning airplane mode on remembers which radios were already blocked, so
/// turning it off puts them back as they were rather than waking them all.
fn airplaneChanged(cc: *panel.ControlCenter, on: bool) void {
    cc.network.airplane_note = "";
    if (on) {
        // BlueZ forgets which adapters were powered once the radios go down, so
        // read them first; the radios are switched off either way.
        const manager = cc.server.bluetooth orelse blk: {
            cc.server.bluetooth = bluetooth.Manager.create(cc.server) catch null;
            break :blk cc.server.bluetooth;
        };
        if (manager) |running| running.capturePower(&cc.server.bluetooth_before, radiosOff) else radiosOff(cc.server);
    } else {
        // A capture that has not answered yet must not switch the radios off
        // again after this.
        if (cc.server.bluetooth) |manager| manager.cancelCapture();
        const failed = i18n.tr("Could not change the radios. Check access to /dev/rfkill.");
        const before = cc.server.rfkill_before;
        cc.server.rfkill_before = null;
        if (before) |snapshot| {
            if (snapshot.allBlocked()) rfkill.blockAll(false) catch {
                cc.network.airplane_note = failed;
            } else rfkill.restore(&snapshot) catch {
                cc.network.airplane_note = failed;
            };
        } else rfkill.blockAll(false) catch {
            cc.network.airplane_note = failed;
        };
        if (cc.server.bluetooth) |manager| manager.restorePower(&cc.server.bluetooth_before);
        cc.server.bluetooth_before = .{};
    }
}
/// Switches the radios off once the adapters that were on are recorded (or
/// straight away when BlueZ cannot answer).
fn radiosOff(server: *Server) void {
    server.rfkill_before = rfkill.read(rfkill.system) catch null;
    var blocked = true;
    rfkill.blockAll(true) catch {
        server.rfkill_before = null;
        blocked = false;
    };
    // The switch is built from the radio state, so repaint either way.
    const cc = server.input.open_control_center orelse return;
    if (!blocked) cc.network.airplane_note = i18n.tr("Could not change the radios. Check access to /dev/rfkill.");
    cc.refresh();
}
fn switched(raw: ?*anyopaque, id: usize, on: bool) void {
    const cc = owner(raw);
    if (id == 2) {
        airplaneChanged(cc, on);
        return cc.refresh();
    }
    const manager = cc.server.network orelse return;
    if (id == 0) {
        cc.network.copied = null;
        manager.setEthernet(cc.network.ethernet_path, on);
    } else {
        cc.network.clearForm();
        if (manager.enabled != on) manager.toggle();
    }
    cc.refresh();
}
fn adapterChanged(raw: ?*anyopaque, _: usize, index: usize) void {
    const cc = owner(raw);
    if (index >= cc.network.ethernet_count) return;
    cc.network.ethernet_path = cc.network.ethernet_paths[index];
    cc.network.copied = null;
    cc.refresh();
}
fn scanClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    if (cc.server.network) |manager| manager.opened();
}
fn requestFocus(section: *Section, name: []const u8) void {
    section.focus_name.set(name);
    section.focus_requested = true;
}
fn networkClicked(raw: ?*anyopaque, index: usize) void {
    const cc = owner(raw);
    const section = &cc.network;
    if (index >= section.row_count) return;
    const net = section.rows[index];
    const was_selected = if (section.selected) |selected| network.sameNetwork(selected, net) else false;
    section.clearForm();
    if (!was_selected) {
        section.selected = net;
        requestFocus(section, if ((net.security == .personal or net.security == .sae) and !net.connected) "wifi_password" else "wifi_join");
    }
    cc.refresh();
}
fn hiddenClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    const hidden = !cc.network.hidden;
    cc.network.clearForm();
    cc.network.hidden = hidden;
    if (hidden) requestFocus(&cc.network, "wifi_ssid");
    cc.refresh();
}
fn cancelClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    cc.network.clearForm();
    cc.refresh();
}
fn nameChanged(_: ?*anyopaque, _: usize, _: []const u8) void {}
fn securityChanged(raw: ?*anyopaque, _: usize, index: usize) void {
    const cc = owner(raw);
    cc.network.security = switch (index) {
        0 => .personal,
        1 => .sae,
        else => .open,
    };
    cc.network.password.clear();
    cc.network.revealed = false;
    cc.refresh();
}
fn autojoinChanged(raw: ?*anyopaque, _: usize, value: bool) void {
    owner(raw).network.autojoin = value;
}
fn revealClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    cc.network.revealed = !cc.network.revealed;
    requestFocus(&cc.network, "wifi_password");
    cc.refresh();
}
fn joinClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    const section = &cc.network;
    const manager = cc.server.network orelse return;
    if (manager.busy) return;
    var net = section.selected orelse network.Network{ .security = section.security };
    if (section.hidden) {
        const value = if (section.name_field) |field| field.kind.text_input.value else "";
        if (value.len > 32) {
            section.message = i18n.tr("Network names must be at most 32 bytes.");
            cc.refresh();
            return;
        }
        net.ssid.set(value);
    }
    if (net.connected) return;
    if (network.joinError(net, section.password.value())) |message| {
        section.message = message;
        cc.refresh();
        return;
    }
    section.message = "";
    manager.join(net, section.password.value(), section.autojoin, section.hidden);
    section.password.clear();
    section.revealed = false;
    cc.refresh();
}
fn findNamed(root: *W, name: []const u8) ?*W {
    if (root.name) |name_value| if (std.mem.eql(u8, name_value, name)) return root;
    for (root.children) |*child| if (findNamed(child, name)) |found| return found;
    return null;
}
pub fn restoreFocus(section: *Section, cc: *panel.ControlCenter) void {
    if (section.focus_name.len == 0) return;
    const widget = findNamed(&cc.root, section.focus_name.slice()) orelse return;
    ui.input.current.focus(&cc.root, widget);
    if (section.focus_requested) {
        if (section.list) |list| {
            var parent = widget.parent;
            while (parent) |ancestor| : (parent = ancestor.parent) {
                if (ancestor == list) {
                    ui.widgets.scroll_container.ensureVisibleChild(list, widget);
                    break;
                }
            }
        }
    }
    section.focus_requested = false;
}
pub fn key(cc: *panel.ControlCenter, k: ui.input.Key) bool {
    if (k == .escape and (cc.network.hidden or cc.network.selected != null)) {
        cancelClicked(cc, 0);
        return true;
    }
    if (k == .enter) if (ui.input.current.focused) |widget| {
        if (widget.kind == .secret_input or widget.kind == .text_input) {
            joinClicked(cc, 0);
            return true;
        }
    };
    return false;
}
