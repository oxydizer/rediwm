const std = @import("std");
const Taskbar = @import("../Taskbar.zig");
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const IconService = @import("../icon_service.zig").IconService;
const sn = @import("../node.zig");

pub fn allocationFailures(reconcile: fn (*Taskbar, i64, std.mem.Allocator) bool) !void {
    for (0..2) |fail_index| try failedReconcile(reconcile, fail_index);
}

fn failedReconcile(reconcile: fn (*Taskbar, i64, std.mem.Allocator) bool, fail_index: usize) !void {
    const a = std.testing.allocator;
    const fixture = try sn.TestScene.create();
    defer fixture.destroy();
    var svc: IconService = .{
        .allocator = a,
        .pixel_allocator = a,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);
    var server: Server = undefined;
    server.config.compositor = .{};
    server.world.toplevels.init();
    server.world.workspaces.active = false;
    server.icon_service = &svc;

    var live: Toplevel = undefined;
    live.server = &server;
    live.live_rules = .{};
    live.tab_group = null;
    server.world.toplevels.append(&live);
    var closed: Toplevel = undefined;

    const key = try a.dupe(u8, "16:app");
    const pixels = try a.dupe(u32, &.{0xffaabbcc});
    IconService.testing.publish(&svc, key, .{ .ready = .{ .pixels = pixels, .size = 1 } }, 0);
    const icon = svc.request("app", 16).ready;

    var bar: Taskbar = undefined;
    var output: @import("wlroots").Output = undefined;
    output.data = null;
    bar.wlr_output = &output;
    bar.server = &server;
    bar.network_presence = .{};
    bar.hover_target = .{ .chip = &closed };
    bar.chips = .empty;
    defer bar.chips.deinit(a);
    try bar.chips.ensureTotalCapacity(a, 2);

    const live_node = try fixture.nodes.tree.createSceneBuffer(null);
    const closed_node = try fixture.nodes.tree.createSceneBuffer(null);
    svc.acquire(icon.id);
    svc.acquire(icon.id);
    bar.chips.appendAssumeCapacity(.{ .toplevel = &live, .buffer_node = live_node, .icon = icon, .target_x = 0 });
    bar.chips.appendAssumeCapacity(.{ .toplevel = &closed, .buffer_node = closed_node, .icon = icon, .target_x = 0 });

    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = fail_index });
    try std.testing.expect(reconcile(&bar, 0, failing.allocator()));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 1), bar.chips.items.len);
    try std.testing.expectEqual(&live, bar.chips.items[0].toplevel);
    var nodes = fixture.nodes.tree.children.iterator(.forward);
    try std.testing.expectEqual(&live_node.node, nodes.next().?);
    try std.testing.expect(nodes.next() == null);
    try std.testing.expect(bar.hover_target == .none);
    try std.testing.expectEqual(@as(usize, 0), svc.unpinned_bytes);
    svc.release(icon.id);
    try std.testing.expectEqual(@as(usize, 4), svc.unpinned_bytes);
}
