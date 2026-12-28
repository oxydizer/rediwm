//! System Information. Only the selected tab is collected until a full export.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const panel = @import("../panel.zig");
const controls = @import("keys.zig");
const parts = @import("network_ui.zig");
const probe = @import("system_probe.zig");
const cache = @import("../../icon_cache.zig");
const Widget = ui.layout.Widget;
const Allocator = std.mem.Allocator;
const CC = panel.ControlCenter;
const gpa = @import("memory").gpa;
const Parsed = std.json.Parsed(probe.Reply);
const tabs = [_]i18n.Message{ i18n.msg("Overview"), i18n.msg("Hardware"), i18n.msg("Graphics"), i18n.msg("Software"), i18n.msg("Compatibility"), i18n.msg("Performance") };
const tab_names = [_][]const u8{ "info_overview", "info_hardware", "info_graphics", "info_software", "info_compatibility", "info_performance" };
const icons = [_][]const u8{ "generic", "desktop", "laptop", "mini-pc", "tablet", "server" };
const page_size = 24;
pub const wide_width = 1010;
const medium_width = panel.metrics.sidebar_narrow_breakpoint;

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    client: probe.Client = .{},
    current: ?Parsed = null,
    tab: probe.Tab = .overview,
    loaded: bool = false,
    format: usize = 0,
    message: []const u8 = "",
    saved: []const u8 = "",
    benchmarks: [3][]const u8 = @splat(""),
    pages: [16]usize = @splat(0),
    image: ?cache.Entry = null,
    image_id: ?usize = null,
    destination: ?usize = null,

    pub fn hide(self: *Section) void {
        self.client.cancel();
        if (self.current) |*value| value.deinit();
        self.current = null;
        self.loaded = false;
        self.destination = null;
        self.message = "";
        gpa.free(self.saved);
        self.saved = "";
        self.pages = @splat(0);
    }

    pub fn deinit(self: *Section) void {
        self.hide();
        if (self.image) |image| cache.gpa.free(image.pixels);
        for (self.benchmarks) |value| gpa.free(value);
        self.arena.deinit();
    }

    fn start(self: *Section, cc: *CC, action: probe.Action, choice: usize) void {
        if (self.client.busy()) return;
        self.message = "";
        gpa.free(self.saved);
        self.saved = "";
        self.client.start(cc, action, choice) catch |err| {
            self.message = if (err == error.MissingHelper or err == error.FileNotFound) i18n.tr("Install rediwm-system-info to view system information.") else i18n.tr("Could not start system diagnostics.");
        };
    }

    pub fn completed(self: *Section, cc: *CC, action: probe.Action, result: ?Parsed) void {
        defer cc.refresh();
        var next = result orelse {
            self.message = if (action == .export_report) i18n.tr("Could not save the report. Check the Downloads folder and available space.") else i18n.tr("The request failed or timed out. Try refreshing.");
            return;
        };
        switch (action) {
            .copy => {
                defer next.deinit();
                cc.copyText(next.value.summary);
                self.message = i18n.tr("Summary copied.");
            },
            .export_report => {
                defer next.deinit();
                self.saved = gpa.dupe(u8, next.value.saved) catch "";
                self.message = i18n.tr("Report saved.");
            },
            else => {
                if (next.value.benchmark.len > 0) {
                    const index = @backingInt(action) - @backingInt(probe.Action.cpu);
                    gpa.free(self.benchmarks[index]);
                    self.benchmarks[index] = gpa.dupe(u8, next.value.benchmark) catch "";
                }
                if (self.current) |*old| old.deinit();
                self.current = next;
            },
        }
    }
};

fn selectTab(raw: ?*anyopaque, index: usize) void {
    const cc = controls.owner(raw);
    const state = &cc.system_info;
    state.client.cancel();
    if (state.current) |*value| value.deinit();
    state.current = null;
    state.tab = @fromBackingInt(@intCast(index));
    state.loaded = false;
    state.pages = @splat(0);
    cc.refresh();
}

fn change(raw: ?*anyopaque, id: usize, index: usize) void {
    const cc = controls.owner(raw);
    if (id == 0) cc.system_info.format = index else cc.system_info.start(cc, .override, index);
    cc.refresh();
}

fn run(raw: ?*anyopaque, index: usize) void {
    const cc = controls.owner(raw);
    cc.system_info.start(cc, @fromBackingInt(@intCast(index)), 0);
    cc.refresh();
}

fn cancel(raw: ?*anyopaque, _: usize) void {
    const cc = controls.owner(raw);
    cc.system_info.client.cancel();
    cc.system_info.message = i18n.tr("Canceled.");
    cc.refresh();
}

fn launch(raw: ?*anyopaque, id: usize) void {
    const cc = controls.owner(raw);
    if (id == 0) {
        var path: [4096]u8 = undefined;
        const monitor = @import("platform").exe.sibling(&path, "rediwm-monitor") orelse return;
        return cc.server.link.launch(&.{monitor});
    }
    const viewer = (cc.system_info.current orelse return).value.log_viewer;
    if (viewer.len > 0) cc.server.link.launch(&.{viewer});
}

fn page(raw: ?*anyopaque, id: usize) void {
    const cc = controls.owner(raw);
    const number = &cc.system_info.pages[id / 2];
    if (id % 2 == 0) number.* -|= 1 else number.* += 1;
    cc.refresh();
}

fn button(cc: *CC, name: []const u8, label: []const u8, action: probe.Action) Widget {
    return controls.button(cc, name, label, @backingInt(action), cc.system_info.client.busy(), run);
}

fn header(cc: *CC, a: Allocator, widgets: *std.ArrayList(Widget)) !void {
    const state = &cc.system_info;
    const busy = state.client.busy();
    const wide = cc.panel_box.width >= wide_width;
    const narrow = cc.panel_box.width < medium_width;
    var title = panel.pageTitle(i18n.tr("System Information"));
    title.kind.text.wrap = true;
    var copy = button(cc, "info_copy", i18n.tr("Copy summary"), .copy);
    var save = button(cc, "info_export", i18n.tr("Export report"), .export_report);
    if (!narrow) {
        copy.kind.button.leading_icon = .copy;
        save.kind.button.leading_icon = .save;
    }
    var tools = try controls.actions(a, &.{ copy, save });
    if (wide) {
        title.width = .{ .flex = 1 };
        tools.width = .{ .fixed = 352 };
        try widgets.append(a, try parts.group(a, .row, &.{ title, tools }));
    } else {
        try widgets.appendSlice(a, &.{ title, tools });
    }
    const columns: usize = if (wide) 6 else if (narrow) 2 else 3;
    var buttons: [tabs.len]Widget = undefined;
    for (tabs, 0..) |tab, index| {
        buttons[index] = controls.button(cc, tab_names[index], tab.get(), index, false, selectTab);
        const selected = index == @backingInt(state.tab);
        buttons[index].kind.button.variant = if (selected) .primary else .ghost;
        buttons[index].kind.button.selected = selected;
        if ((index + 1) % columns == 0) try widgets.append(a, try controls.actions(a, buttons[index + 1 - columns .. index + 1]));
    }
    const format = Widget{ .name = "info_format", .kind = .{ .select = .{
        .owner = cc,
        .selected = state.format,
        .disabled = busy,
        .on_change = change,
        .labels = panel.translatedLabels(&.{ i18n.msg("Plain text"), i18n.msg("Markdown"), i18n.msg("JSON") }),
    } }, .width = .{ .fixed = 138 }, .height = .{ .fixed = panel.metrics.control_height } };
    var refresh = if (busy) controls.button(cc, "info_cancel", i18n.tr("Cancel"), 0, false, cancel) else button(cc, "info_refresh", i18n.tr("Refresh"), .load);
    refresh.width = .{ .fixed = 98 };
    var note = panel.description(if (busy) i18n.tr("Working…") else if (state.message.len > 0) state.message else i18n.tr("Shared reports exclude personal identifiers."));
    if (narrow) try widgets.append(a, note) else note.width = .{ .flex = 1 };
    try widgets.append(a, try parts.group(a, .row, if (narrow) &.{ format, refresh } else &.{ note, format, refresh }));
    if (state.saved.len > 0) try widgets.append(a, panel.description(try a.dupe(u8, state.saved)));
}

fn banner(cc: *CC, a: Allocator, reply: probe.Reply) !Widget {
    const state = &cc.system_info;
    inline for (icons, 0..) |name, index| {
        if (std.mem.eql(u8, reply.icon, name) and state.image_id != index) {
            if (state.image) |image| cache.gpa.free(image.pixels);
            state.image = cache.builtinPng(@embedFile("devices/" ++ name ++ ".png"), 240);
            state.image_id = index;
        }
    }
    const side: f32 = if (cc.panel_box.width < medium_width) 76 else 116;
    const picture = Widget{ .name = "info_device_image", .kind = .{ .image = .{
        .pixels = if (state.image) |image| image.pixels else null,
        .width = 240,
        .height = 240,
        .fallback_icon = .display,
    } }, .width = .{ .fixed = side }, .height = .{ .fixed = side } };
    var name = panel.pageTitle(try a.dupe(u8, reply.name));
    name.kind.text.wrap = true;
    var text = try controls.group(a, &.{ name, panel.settingLabel(try a.dupe(u8, reply.model)), panel.description(try a.dupe(u8, reply.uptime)) });
    text.width = .{ .flex = 1 };
    text.gap = panel.metrics.label_gap;
    const device = Widget{ .name = "info_device", .kind = .{ .select = .{
        .owner = cc,
        .id = 1,
        .on_change = change,
        .disabled = state.client.busy(),
        .labels = panel.translatedLabels(&.{ i18n.msg("Automatic"), i18n.msg("Laptop"), i18n.msg("Desktop"), i18n.msg("Mini PC"), i18n.msg("Tablet"), i18n.msg("Server"), i18n.msg("Virtual machine"), i18n.msg("All-in-one"), i18n.msg("Convertible"), i18n.msg("Detachable"), i18n.msg("Embedded PC") }),
        .selected = reply.device,
    } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = panel.metrics.control_height } };
    var card = if (cc.panel_box.width >= wide_width)
        try controls.card(a, &.{try parts.group(a, .row, &.{ picture, text, device })})
    else
        try controls.card(a, &.{ try parts.group(a, .row, &.{ picture, text }), try panel.allocatedRow(a, i18n.tr("Device type"), device) });
    card.name = "info_banner";
    return card;
}

fn translated(a: Allocator, value: []const u8) ![]const u8 {
    const message = i18n.Message{ .source = value, .key = i18n.hash("", value) };
    return a.dupe(u8, message.get());
}

fn groupCard(cc: *CC, a: Allocator, group: probe.Group, index: usize) !Widget {
    var rows: std.ArrayList(Widget) = .empty;
    const symbols: []const ui.layout.IconId = switch (cc.system_info.tab) {
        .overview => &.{ .settings, .display, .cpu, .grid },
        .hardware => &.{ .cpu, .ram, .drive, .battery, .grid, .usb_stick },
        .graphics => &.{ .cpu, .settings, .grid, .display },
        .software => &.{ .settings, .display, .grid, .folder, .settings },
        .compatibility => &.{.settings},
        .performance => &.{ .power_performance, .stopwatch, .clock },
    };
    var title = panel.sectionTitle(try translated(a, group.title));
    title.kind.text.wrap = true;
    try rows.append(a, try parts.group(a, .row, &.{ parts.icon(symbols[index % symbols.len], 20, true), title }));
    const count = group.rows.len;
    const current = &cc.system_info.pages[index];
    current.* = @min(current.*, (count -| 1) / page_size);
    const first = current.* * page_size;
    if (count > page_size) {
        const previous = controls.button(cc, try std.fmt.allocPrint(a, "info_prev_{d}", .{index}), i18n.tr("Previous"), index * 2, first == 0, page);
        const next = controls.button(cc, try std.fmt.allocPrint(a, "info_next_{d}", .{index}), i18n.tr("Next"), index * 2 + 1, first + page_size >= count, page);
        try rows.append(a, try controls.actions(a, &.{ previous, panel.description(try std.fmt.allocPrint(a, "{d}–{d} / {d}", .{ first + 1, @min(count, first + page_size), count })), next }));
    }
    for (group.rows[first..@min(count, first + page_size)]) |item| {
        try rows.append(a, parts.divider(false));
        var label = panel.description(try translated(a, item.label));
        var value = panel.settingLabel(try a.dupe(u8, item.value));
        label.width = .{ .flex = 2 };
        value.width = .{ .flex = 3 };
        try rows.append(a, try parts.group(a, .row, &.{ label, value }));
    }
    var card = panel.card(try rows.toOwnedSlice(a));
    card.gap = panel.metrics.label_gap + 2;
    card.grid_span = count > 8 or cc.system_info.tab == .compatibility;
    card.name = try std.fmt.allocPrint(a, "info_card_{d}", .{index});
    return card;
}

fn tree(cc: *CC, a: Allocator) !Widget {
    const state = &cc.system_info;
    var widgets: std.ArrayList(Widget) = .empty;
    try header(cc, a, &widgets);
    if (state.current) |current| {
        const reply = current.value;
        if (state.tab == .overview) try widgets.append(a, try banner(cc, a, reply));
        if (state.tab == .performance) {
            try widgets.append(a, panel.description(i18n.tr("Benchmarks run only when requested. Storage tests write a temporary 32 MiB file in the cache folder.")));
            const tests = [_]Widget{ button(cc, "info_cpu", i18n.tr("Test CPU"), .cpu), button(cc, "info_gpu", i18n.tr("Test GPU"), .gpu), button(cc, "info_storage", i18n.tr("Test storage"), .storage) };
            try widgets.append(a, if (cc.panel_box.width < medium_width) try controls.group(a, &tests) else try controls.actions(a, &tests));
        }
        if (reply.groups.len > state.pages.len) return error.TooManyGroups;
        const cards = try a.alloc(Widget, reply.groups.len);
        for (reply.groups, cards, 0..) |group, *card, index| card.* = try groupCard(cc, a, group, index);
        var grid = panel.pageGrid(cards);
        // Read-only cards have no fixed-width controls. Allow two columns
        // as soon as both labels and values fit beside each other.
        grid.grid_breakpoint = 2 * (panel.metrics.label_min_width + panel.metrics.select_width + 2 * panel.metrics.card_padding) + panel.metrics.card_gap;
        try widgets.append(a, grid);
        if (state.tab == .overview) {
            const links = [_]Widget{
                controls.button(cc, "info_monitor", i18n.tr("System Monitor"), 0, !cc.server.link.connected(), launch),
                controls.button(cc, "info_checks", i18n.tr("Run compatibility checks"), @backingInt(probe.Tab.compatibility), false, selectTab),
                controls.button(cc, "info_logs", i18n.tr("View logs"), 1, !cc.server.link.connected(), launch),
            };
            const available = links[0..if (reply.log_viewer.len > 0) @as(usize, 3) else 2];
            try widgets.append(a, if (cc.panel_box.width < medium_width) try controls.group(a, available) else try controls.actions(a, available));
        }
    }
    var result = try controls.group(a, widgets.items);
    result.grid_span = true;
    return result;
}

pub fn build(cc: *CC) void {
    const state = &cc.system_info;
    if (cc.server.locker != null) return;
    if (state.destination != cc.search.destination) {
        state.destination = cc.search.destination;
        if (state.destination) |id| {
            const target = @import("../search_index.zig").entries[id].target;
            for (tab_names, 0..) |name, index| if (std.mem.eql(u8, name, target)) {
                if (index != @backingInt(state.tab)) selectTab(cc, index);
                break;
            };
        }
    }
    if (!state.loaded) {
        state.loaded = true;
        state.start(cc, .load, 0);
    }
    _ = state.arena.reset(.retain_capacity);
    cc.append(tree(cc, state.arena.allocator()) catch panel.outOfMemory());
}
