const std = @import("std");
const wl = @import("wayland").server.wl;
const discovery = @import("secret_service/provider_discovery.zig");
const Probe = @import("secret_service/provider_probe.zig").Probe;

test "missing and unsupported bus addresses fail closed; cancellation is silent" {
    const display = try wl.Server.create();
    defer display.destroy();
    const Callback = struct {
        fn notify(raw: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    };
    var count: usize = 0;
    var probe: Probe = .{};
    defer probe.cancel();
    probe.start(std.testing.allocator, display.getEventLoop(), null, &count, Callback.notify);
    try std.testing.expectEqual(discovery.Status.unavailable, probe.status);
    try std.testing.expectEqual(@as(usize, 1), count);
    probe.cancel();
    try std.testing.expectEqual(discovery.Status.idle, probe.status);
    try std.testing.expectEqual(@as(usize, 1), count);
    probe.start(std.testing.allocator, display.getEventLoop(), "tcp:host=localhost", &count, Callback.notify);
    try std.testing.expectEqual(discovery.Status.unavailable, probe.status);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(probe.connection == null);
}
