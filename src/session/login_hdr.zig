//! Publishes the desktop session's display modes and HDR evidence (`output/hdr_login.zig`) to
//! its login appearance snapshot, where the greeter reads it. Only a real
//! desktop session with a provisioned snapshot directory publishes.

const std = @import("std");
const Server = @import("../Server.zig");
const login_appearance = @import("login_appearance.zig");
const hdr_login = @import("../output/hdr_login.zig");
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.compositor);

/// At startup: the last publication, which stands for every connector
/// until this session has evidence for it.
pub fn start(server: *Server) void {
    const dir = server.login_appearance_dir orelse return;
    server.login_hdr_published = login_appearance.loadOutputs(gpa, dir);
}

pub fn deinit(server: *Server) void {
    if (server.login_hdr_idle) |source| source.remove();
    server.login_hdr_idle = null;
    if (server.login_hdr_published) |*list| list.deinit();
    server.login_hdr_published = null;
}

/// Coalesces changes (evidence from several outputs' commits, a settings
/// change) into one write once the event loop is idle: never in a commit.
pub fn queue(server: *Server) void {
    if (server.greeter_mode or server.login_appearance_dir == null or server.login_hdr_idle != null) return;
    server.login_hdr_idle = server.wl_server.getEventLoop().addIdle(*Server, flush, server) catch |err| {
        log.warn("could not queue login display settings: {s}", .{@errorName(err)});
        return;
    };
}

fn flush(server: *Server) void {
    server.login_hdr_idle = null;
    publish(server) catch |err| log.warn("could not save login display settings: {s}", .{@errorName(err)});
}

fn publish(server: *Server) !void {
    const dir = server.login_appearance_dir orelse return;
    var present: std.ArrayList(hdr_login.Present) = .empty;
    defer present.deinit(gpa);
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| try present.append(gpa, .{ .name = std.mem.span(output.wlr_output.name), .evidence = output.hdr.evidence });
    const carried: []const hdr_login.LoginOutput = if (server.login_hdr_published) |list| list.entries else &.{};
    const entries = try hdr_login.collect(gpa, present.items, carried, server.config.outputs);
    defer gpa.free(entries);
    try login_appearance.saveOutputs(gpa, dir, entries);

    // What was just written is the previous publication from now on: an
    // output unplugged later keeps this session's evidence, not an older one.
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const copy = try arena.allocator().alloc(hdr_login.LoginOutput, entries.len);
    for (copy, entries) |*kept, entry| {
        kept.* = entry;
        kept.name = try arena.allocator().dupe(u8, entry.name);
    }
    if (server.login_hdr_published) |*old| old.deinit();
    server.login_hdr_published = .{ .arena = arena, .entries = copy };
}
