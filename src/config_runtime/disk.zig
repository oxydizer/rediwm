//! Compositor-specific owner for the shared configuration disk lane.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../service_host.zig").Server;
const Io = std.Io;
pub const Disk = @import("disk_lane.zig").For(Server);

test "exclusive stages run in order without blocking the submitting thread" {
    const io = std.testing.io;
    var server: Server = undefined;
    server.io = io;
    server.environ = .empty;
    server.wl_server = try wl.Server.create();
    defer server.wl_server.destroy();
    const disk = try Disk.create(&server);
    defer disk.destroy();
    const State = struct {
        disk: *Disk,
        entered: Io.Event = .unset,
        gate: Io.Event = .unset,
        order: [4]u8 = undefined,
        count: usize = 0,
        err: ?anyerror = null,
    };
    const Task = struct {
        state: *State,
        phase: u8,
        lease: ?u64 = null,
        pub fn run(task: *@This(), worker_io: Io) void {
            if (task.phase == 1) {
                task.state.entered.set(worker_io);
                task.state.gate.waitUncancelable(worker_io);
            }
        }
        pub fn complete(task: *@This(), _: *Server) void {
            const state = task.state;
            std.debug.assert(!state.disk.idle());
            state.order[state.count] = task.phase;
            state.count += 1;
            if (task.phase == 2) {
                state.disk.submitExclusive(task.lease.?, @This(), .{ .state = state, .phase = 3, .lease = task.lease }) catch |err| {
                    state.err = err;
                    state.disk.endExclusive(task.lease.?);
                };
            } else if (task.phase == 3) state.disk.endExclusive(task.lease.?);
        }
        pub fn deinit(_: *@This()) void {}
    };
    var state: State = .{ .disk = disk };
    defer state.gate.set(io);
    try disk.submit(Task, .{ .state = &state, .phase = 1 });
    state.entered.waitUncancelable(io);
    try std.testing.expect(!disk.idle());
    const lease = try disk.beginExclusive();
    try disk.submitExclusive(lease, Task, .{ .state = &state, .phase = 2, .lease = lease });
    try disk.submit(Task, .{ .state = &state, .phase = 4 });
    try std.testing.expectEqual(@as(usize, 0), state.count);
    state.gate.set(io);
    const loop = server.wl_server.getEventLoop();
    var i: usize = 0;
    while (state.count < 4 and i < 100) : (i += 1) try loop.dispatch(25);
    if (state.err) |err| return err;
    try std.testing.expectEqual(@as(usize, 4), state.count);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &state.order);
    try std.testing.expect(disk.idle());
}
