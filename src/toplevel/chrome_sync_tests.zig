const std = @import("std");
const chrome = @import("../chrome.zig");
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const IconService = @import("../icon_service.zig").IconService;
const sn = @import("../node.zig");

pub fn publicationFailure(publish: fn (*Toplevel, chrome.TitlebarMemo, anyerror!*chrome.ChromeBuffer) anyerror!void) !void {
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
    for ([_][]const u8{ "1:previous", "1:next" }, [_]u32{ 0xff123456, 0xffabcdef }) |name, color| {
        const key = try a.dupe(u8, name);
        const pixels = try a.dupe(u32, &.{color});
        IconService.testing.publish(&svc, key, .{ .ready = .{ .pixels = pixels, .size = 1 } }, 0);
    }
    const old = svc.request("previous", 1).ready;
    const new = svc.request("next", 1).ready;
    const old_memo = chrome.TitlebarMemo.capture(160, null, .{ .icon = old });
    const new_memo = chrome.TitlebarMemo.capture(160, null, .{ .icon = new });

    var server: Server = undefined;
    server.icon_service = &svc;
    var top: Toplevel = undefined;
    top.server = &server;
    top.last_titlebar = old_memo;
    top.cached_titlebar = null;
    top.titlebar_buffer = try fixture.nodes.tree.createSceneBuffer(null);
    svc.acquire(old.id);
    svc.acquire(old.id); // Another consumer shares it.
    defer svc.release(old.id);
    defer top.releaseIcon();
    defer top.clearChromeCache();

    try std.testing.expectError(error.OutOfMemory, publish(&top, new_memo, error.OutOfMemory));
    try std.testing.expectEqual(old.id, top.last_titlebar.?.icon.?.id);
    try std.testing.expectEqual(@as(u32, 2), svc.published.get("1:previous").?.refcount);
    try std.testing.expectEqual(@as(u32, 0), svc.published.get("1:next").?.refcount);

    try publish(&top, new_memo, chrome.ChromeBuffer.create(160, .{ .icon = new }));
    try std.testing.expectEqual(new.id, top.last_titlebar.?.icon.?.id);
    try std.testing.expectEqual(@as(u32, 1), svc.published.get("1:previous").?.refcount);
    try std.testing.expectEqual(@as(u32, 1), svc.published.get("1:next").?.refcount);
}
