//! Settings → General. Only bundled apps with a silent, clean reset have a row.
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
    const labels = panel.translatedLabels(&.{ i18n.msg("Never"), i18n.msg("Automatic"), i18n.msg("Always ready") });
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
    if (cc.default_apps.warm_error) {
        children[4] = panel.description(i18n.tr("Could not save the warm application setting."));
    } else if (retained) {
        children[4] = .{ .name = "release_warm_apps", .kind = .{ .button = .{ .label = i18n.tr("Release warm apps"), .owner = cc, .on_click = release } }, .height = .{ .fixed = 32 } };
    } else return panel.card(children[0..4]);
    return panel.card(children);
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
