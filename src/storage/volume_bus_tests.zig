const std = @import("std");
const testing = std.testing;
const bus = @import("volume_bus.zig");
const c = @import("c_volumes");
const wire = @import("dbus").wire;

test "automatic calls forbid interaction and manual requests allow polkit" {
    for ([_]bool{ false, true }) |automatic| {
        var body = wire.Writer{ .allocator = testing.allocator };
        defer body.deinit();
        const flags = try bus.commandOptions(&body, automatic);
        try testing.expectEqual(if (automatic) @as(u8, 0) else wire.flag_allow_interactive_authorization, flags);
        var reader = wire.Reader{ .bytes = body.bytes.items };
        var options = try reader.array(8);
        if (automatic) {
            try testing.expectEqualStrings("auth.no_user_interaction", try options.string());
            try testing.expectEqualStrings("b", try options.variant());
            try testing.expect(try options.boolean());
        }
        try options.done();
    }
}
test "rejection, admission failure, revoked automatic mount and allocation-free completions" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 3 });
    var monitor = bus.Monitor{ .input = -1, .output = -1, .loading = false, .allocator = failing.allocator() };
    const handle: *c.vol_monitor = @ptrCast(&monitor);
    try testing.expectEqual(0, c.vol_try_mount(handle, "invalid"));
    try testing.expectEqual(0, c.vol_try_unmount(handle, null));
    try testing.expectEqual(0, c.vol_try_auto_mount(handle, "/a", 1, 1, 1));
    c.vol_set_automatic(handle, 1);
    try testing.expectEqual(0, c.vol_try_auto_mount(handle, "/a", 0, 1, 1));
    try testing.expectEqual(0, c.vol_try_auto_mount(handle, "/a", 1, 0, 1));
    try testing.expectEqual(0, c.vol_try_auto_mount(handle, "/a", 1, 1, 0));
    try testing.expectEqual(1, c.vol_try_auto_mount(handle, "/a", 1, 1, 1));
    c.vol_set_automatic(handle, 0);
    try testing.expectEqual(1, c.vol_try_mount(handle, "/a"));
    try testing.expectEqual(1, c.vol_try_unmount(handle, "/b"));
    try testing.expectEqual(0, c.vol_try_mount(handle, "/c"));
    monitor.process();
    var result: c.vol_result = undefined;
    for ([_][]const u8{ "rediwm.Error.StaleAutomaticMount", "rediwm.Error.Gone", "rediwm.Error.Gone" }, 0..) |code, index| {
        try testing.expectEqual(1, c.vol_next_result(handle, &result));
        try testing.expectEqualStrings(code, std.mem.sliceTo(&result.code, 0));
        try testing.expectEqual(@as(c_int, @intFromBool(index == 2)), result.unmount);
    }
    try testing.expectEqual(0, c.vol_next_result(handle, &result));
}

test "UDisks jobs do not accumulate in the device cache" {
    const ud = @import("udisks.zig");
    var cache: ud.Cache = .{};
    defer cache.clear();
    var body = wire.Writer{ .allocator = testing.allocator };
    defer body.deinit();
    try body.objectPath(ud.root ++ "/jobs/42");
    const interfaces = try body.beginArray(8);
    try body.string(ud.service ++ ".Job");
    const properties = try body.beginArray(8);
    try body.endArray(properties);
    try body.endArray(interfaces);
    var reader = wire.Reader{ .bytes = body.bytes.items };
    try cache.add(&reader);
    try reader.done();
    try testing.expectEqual(0, cache.devices.count());
}
