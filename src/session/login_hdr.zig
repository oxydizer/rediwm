//! Collects display evidence on the event loop. Only the worker touches disk.
const std = @import("std");
const Server = @import("../Server.zig");
const publication = @import("login_appearance_writer.zig");
const log = std.log.scoped(.compositor);

/// Start before compositor scheduling elevation. The worker reads any prior
/// publication and keeps it for connectors without fresh evidence.
pub fn start(server: *Server) void {
    const dir = server.login_appearance_dir orelse return;
    server.login_appearance_writer = publication.Writer.create(server.io, dir) catch |err| {
        log.warn("could not start login appearance writer: {s}", .{@errorName(err)});
        return;
    };
}

pub fn deinit(server: *Server) void {
    // Teardown still owns all outputs here. Capture the last idle snapshot
    // before draining so a direct logout/restart does not discard it.
    flushPending(server);
    if (server.login_appearance_writer) |writer| writer.destroy();
    server.login_appearance_writer = null;
}

/// Keep evidence collection outside the output commit itself.
pub fn queue(server: *Server) void {
    if (server.greeter_mode or server.login_appearance_dir == null or server.login_hdr_idle != null) return;
    server.login_hdr_idle = server.wl_server.getEventLoop().addIdle(*Server, flush, server) catch |err| {
        log.warn("could not queue login display settings: {s}", .{@errorName(err)});
        return;
    };
}

/// Logout may need the queued evidence before the next idle turn.
pub fn flushPending(server: *Server) void {
    const source = server.login_hdr_idle orelse return;
    source.remove();
    flush(server);
}

pub fn drained(server: *Server) bool {
    return if (server.login_appearance_writer) |writer| writer.drained() else true;
}

fn flush(server: *Server) void {
    server.login_hdr_idle = null;
    publish(server) catch |err| log.warn("could not queue login display settings: {s}", .{@errorName(err)});
}

fn publish(server: *Server) !void {
    const writer = server.login_appearance_writer orelse return;
    var snapshot: publication.HdrSnapshot = .{};
    errdefer snapshot.deinit();
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output|
        try snapshot.addOutput(std.mem.span(output.wlr_output.name), output.hdr.evidence);
    try snapshot.setConfigs(server.config.outputs);
    try writer.queueHdr(&snapshot);
}
