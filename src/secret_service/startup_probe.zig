//! Read-only startup discovery for the session owner and fresh provider.
//! Nothing here claims a service name or activates another application.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const discovery = @import("provider_discovery.zig");
const Probe = @import("provider_probe.zig").Probe;
const startup = @import("startup_gate.zig");
const policy = @import("provider_policy.zig");

fn changed(_: ?*anyopaque) void {}

/// Each probe owns a fresh explicit bus connection and its own bounded loop.
/// No missing/invalid bus or malformed reply is interpreted as absence.
pub fn availability(allocator: std.mem.Allocator, address: []const u8, comptime name: []const u8) policy.Availability {
    const display = wl.Server.create() catch return .unknown;
    defer display.destroy();
    const loop = display.getEventLoop();
    var probe: Probe = .{};
    defer probe.cancel();
    probe.startNamed(allocator, loop, address, name, null, changed);
    const deadline = platform.clock.monotonicMs() + 15_000;
    while (probe.status == .checking) {
        if (platform.clock.monotonicMs() >= deadline) return .unknown;
        loop.dispatch(100) catch return .unknown;
    }
    return discovery.availability(probe.status);
}

/// The fresh provider performs both non-activating discovery passes before
/// consuming the one-shot claim grant. Caller must use DO_NOT_QUEUE, check
/// the primary owner reply, and retire on any ambiguous ownership result.
pub fn prepareClaim(gate: *startup.Gate, settings: startup.Settings, allocator: std.mem.Allocator, address: []const u8, comptime name: []const u8) ?startup.Ticket {
    const ticket = gate.begin(settings) orelse return null;
    if (!gate.observed(ticket, availability(allocator, address, name))) return null;
    if (!gate.rechecked(ticket, availability(allocator, address, name))) return null;
    if (!gate.consume(ticket)) return null;
    return ticket;
}

pub fn claimReply(result: u32) startup.ClaimReply {
    return switch (result) {
        1 => .primary_owner,
        2 => .queued,
        3 => .existing_owner,
        4 => .already_owner,
        else => .unavailable,
    };
}
