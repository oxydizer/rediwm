//! Synchronous snapshots. Both hosts keep ownership of live strings until
//! serialization finishes. No subscription, frame request or input authority.
const std = @import("std");
const p = @import("protocol.zig");

pub fn answer(host: anytype, a: std.mem.Allocator, request: p.Request) !p.Response {
    return .{ .ok = switch (request) {
        .version => .{ .version = "0.1.0" },
        .windows => .{ .windows = try host.windows(a) },
        .focused_window => .{ .focused_window = try host.focused() },
        .outputs => .{ .outputs = try host.outputs(a) },
        .workspaces => .{ .workspaces = try host.workspaces(a) },
        else => return error.Unsupported,
    } };
}
