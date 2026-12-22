//! Noninstalled diagnostic fixture. Only uses an explicitly supplied test bus.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const Probe = @import("secret_service/provider_probe.zig").Probe;

fn changed(_: ?*anyopaque) void {}

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 3 or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus")) return error.ExpectedFixtureBus;
    const address = std.mem.span(args[2]);
    const display = try wl.Server.create();
    defer display.destroy();
    var probe: Probe = .{};
    defer probe.cancel();
    const loop = display.getEventLoop();
    probe.start(init.gpa, loop, address, null, changed);
    const deadline = platform.clock.monotonicMs() + 15000;
    while (probe.status == .checking) {
        if (platform.clock.monotonicMs() >= deadline) return error.ProbeTimeout;
        try loop.dispatch(100);
    }
    var stdout = std.Io.File.stdout().writer(init.io, &.{});
    try stdout.interface.print("{s}\n", .{@tagName(probe.status)});
    try stdout.interface.flush();
}
