//! Best-effort application scope placement before the terminal child execs.
//! A bounded native D-Bus transaction replaces the previous GIO dependency.
const std = @import("std");
const placement = @import("session/scope_placement.zig");

export fn rediwm_terminal_place_scope() void {
    const environ: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const address = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
    placement.place(address, "files-terminal", std.c.getpid()) catch {};
}

test {
    _ = @import("session/scope_request.zig");
}
