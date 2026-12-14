//! Settings → General. Managed retention and user-selected prelaunch.
const std = @import("std");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const W = @import("ui").layout.Widget;
const policy = @import("../../warm_policy.zig");
const Warm = @import("../../warm_apps.zig");
const gpa = @import("../../main.zig").gpa;

pub fn build(cc: *panel.ControlCenter) W {
    return card(cc, cc.default_apps.arena.allocator()) catch panel.outOfMemory();
}

fn card(cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const children = try a.alloc(W, 5);
    children[0] = panel.sectionTitle(i18n.tr("Warm applications"));
    children[1] = panel.description(i18n.tr("Keep apps in memory for faster opening. Automatic learns from your launches. Close resets the window. Ctrl+Q quits the app."));
    const labels = modeLabels();
    var retained = false;
    inline for (std.enums.values(Warm.App), 0..) |app, index| {
        const slot = &cc.server.warm_apps.slots[index];
        const title = if (app == .calculator) i18n.tr("Calculator") else i18n.tr("System Monitor");
        const row = try a.create([2]W);
        row.* = .{
            panel.rowText(try a.create([2]W), title, try status(a, cc, slot)),
            .{ .name = "warm_" ++ @tagName(app), .kind = .{ .select = .{
                .labels = labels,
                .selected = @backingInt(app.mode(cc.server)),
                .owner = cc,
                .id = index,
                .on_change = changed,
            } } },
        };
        children[index + 2] = panel.settingRow(row);
        if (slot.state == .ready or slot.state == .warming) retained = true;
    }
    var rows: std.ArrayList(W) = .empty;
    try rows.appendSlice(a, children[0..4]);
    if (try additional(cc, a, &rows)) retained = true;
    if (cc.default_apps.warm_error) {
        children[4] = panel.description(i18n.tr("Could not save the warm application setting."));
    } else if (retained) {
        children[4] = .{ .name = "release_warm_apps", .kind = .{ .button = .{ .label = i18n.tr("Release warm apps"), .owner = cc, .on_click = release } }, .height = .{ .fixed = 32 } };
    } else return panel.card(rows.items);
    try rows.append(a, children[4]);
    return panel.card(rows.items);
}

fn status(a: std.mem.Allocator, cc: *panel.ControlCenter, slot: *const Warm.Slot) ![]const u8 {
    if (slot.mode == .never) return i18n.tr("Start normally");
    return switch (slot.state) {
        .warming => i18n.tr("Preparing"),
        .opening => i18n.tr("Opening"),
        .active => i18n.tr("Open"),
        .retiring => i18n.tr("Releasing"),
        .ready => try i18n.allocPrint(a, i18n.tr("Ready · {memory} MiB PSS"), .{ .memory = @max(1, slot.pss / policy.mib) }),
        .cold => if (slot.suppressed)
            i18n.tr("Paused until you open the app")
        else if (!slot.app.installed(cc.server))
            i18n.tr("Bundled launcher unavailable")
        else if (slot.mode == .automatic and cc.server.warm_apps.usage.scores[@backingInt(slot.app)] < policy.learning_threshold)
            i18n.tr("Learning from launches")
        else
            i18n.tr("Waiting for available resources"),
    };
}

fn changed(owner: ?*anyopaque, id: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (index >= std.enums.values(policy.Mode).len) return;
    const mode: policy.Mode = @fromBackingInt(@intCast(index));
    const server = cc.server;
    inline for (std.enums.values(Warm.App), 0..) |app, app_index| {
        if (id == app_index) {
            const key = "warm_" ++ @tagName(app);
            @import("config").setting_save.saveCompositor(gpa, server.io, server.config.path, key, mode) catch {
                cc.default_apps.warm_error = true;
                cc.refresh();
                return;
            };
            cc.default_apps.warm_error = false;
            @field(server.config.compositor, key) = mode;
            server.warm_apps.reconcile(server);
            cc.refresh();
        }
    }
}

fn release(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    cc.server.warm_apps.releaseHidden();
}

const Extra = @import("../../prelaunch.zig");
const apps = @import("../../start_menu/applications.zig");

fn firefox(entry: *const apps.AppEntry) bool {
    return std.ascii.eqlIgnoreCase(entry.id, "firefox.desktop") or
        std.ascii.eqlIgnoreCase(entry.id, "org.mozilla.firefox.desktop") or
        std.ascii.eqlIgnoreCase(entry.name, "Firefox");
}

fn additional(cc: *panel.ControlCenter, a: std.mem.Allocator, rows: *std.ArrayList(W)) !bool {
    const snap = cc.server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    const extra = &cc.server.warm_apps.external;
    const section = &cc.default_apps;
    var labels: std.ArrayList([]const u8) = .empty;
    var choices: std.ArrayList([]const u8) = .empty;
    var listed: std.ArrayList([]const u8) = .empty;
    try labels.append(a, i18n.tr("Add application…"));
    try rows.append(a, panel.sectionTitle(i18n.tr("Background prelaunch")));
    try rows.append(a, panel.description(i18n.tr("Always ready starts a fresh copy in the background after the app exits. Automatic prelaunches once per login.")));
    var retained = false;
    for (snap.entries) |*entry| {
        if (!Extra.eligible(entry)) continue;
        const id = try a.dupe(u8, entry.id);
        const name = try a.dupe(u8, entry.name);
        const selected = extra.find(id);
        if (selected == null and !firefox(entry)) {
            try labels.append(a, name);
            try choices.append(a, id);
            continue;
        }
        if (selected) |item| if (item.hidden()) {
            retained = true;
        };
        try rows.append(a, try externalRow(a, cc, name, id, selected, listed.items.len));
        try listed.append(a, id);
    }
    for (extra.entries.items) |item| {
        if (item.mode == .never) continue;
        const found = for (listed.items) |id| {
            if (std.mem.eql(u8, id, item.id)) break true;
        } else false;
        if (found) continue;
        const id = try a.dupe(u8, item.id);
        try rows.append(a, try externalRow(a, cc, id, id, item, listed.items.len));
        try listed.append(a, id);
    }
    section.warm_choices = choices.items;
    section.warm_listed = listed.items;
    if (choices.items.len > 0) try rows.append(a, .{
        .name = "warm_add_app",
        .kind = .{ .select = .{
            .labels = labels.items,
            .selected = 0,
            .disabled = extra.entries.items.len >= Extra.capacity or snap.provisional,
            .owner = cc,
            .on_change = addApp,
        } },
        .width = .{ .percent = 1 },
    });
    return retained;
}

fn externalRow(a: std.mem.Allocator, cc: *panel.ControlCenter, name: []const u8, id: []const u8, item: ?*Extra.Entry, index: usize) !W {
    const row = try a.create([2]W);
    const detail = if (item) |selected| switch (selected.phase) {
        .queued => if (selected.mode == .automatic and selected.score < policy.learning_threshold)
            i18n.tr("Learning from launches")
        else
            i18n.tr("Waiting to start"),
        .starting, .checking => i18n.tr("Preparing"),
        .opening => i18n.tr("Opening"),
        .parked => if (selected.pss) |bytes|
            try i18n.allocPrint(a, i18n.tr("Prelaunched · {memory} MiB PSS"), .{ .memory = @max(1, bytes / policy.mib) })
        else
            i18n.tr("Prelaunched"),
        .active => i18n.tr("Running"),
        .released => i18n.tr("Next prelaunch at login"),
        .skipped => i18n.tr("Skipped this login"),
    } else i18n.tr("Start normally");
    row.* = .{
        panel.rowText(try a.create([2]W), name, detail),
        .{ .name = try std.fmt.allocPrint(a, "warm_prelaunch_{s}", .{id}), .kind = .{ .select = .{
            .labels = modeLabels(),
            .selected = if (item) |selected| @backingInt(selected.mode) else 0,
            .owner = cc,
            .id = index,
            .on_change = changeApp,
        } } },
    };
    return panel.settingRow(row);
}

fn modeLabels() []const []const u8 {
    return panel.translatedLabels(&.{ i18n.msg("Never"), i18n.msg("Automatic"), i18n.msg("Always ready") });
}

fn addApp(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const ids = cc.default_apps.warm_choices;
    if (index == 0 or index > ids.len) return;
    saveApp(cc, ids[index - 1], .always_ready);
}

fn changeApp(owner: ?*anyopaque, index: usize, choice: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const ids = cc.default_apps.warm_listed;
    if (index >= ids.len or choice >= std.enums.values(policy.Mode).len) return;
    saveApp(cc, ids[index], @fromBackingInt(@intCast(choice)));
}

fn saveApp(cc: *panel.ControlCenter, id: []const u8, mode: policy.Mode) void {
    defer cc.refresh();
    cc.default_apps.warm_error = true;
    const server = cc.server;
    const a = server.config.arena.allocator();
    const old = server.config.compositor.warm_prelaunch_apps;
    const values = a.alloc([]const u8, old.len + 1) catch return;
    var count: usize = 0;
    for (old) |raw| {
        if (std.mem.eql(u8, Extra.Choice.parse(raw).id, id)) continue;
        values[count] = raw;
        count += 1;
    }
    if (mode != .never) {
        const selection: Extra.Choice = .{ .id = id, .mode = mode };
        values[count] = selection.encode(a) catch return;
        count += 1;
    }
    @import("config").setting_save.saveCompositor(gpa, server.io, server.config.path, "warm_prelaunch_apps", values[0..count]) catch return;
    cc.default_apps.warm_error = false;
    server.config.compositor.warm_prelaunch_apps = values[0..count];
    server.warm_apps.reconcile(server);
}
