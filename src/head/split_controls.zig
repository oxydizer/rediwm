//! Apply a split from Settings or IPC. Save and runtime edits share validation.
const std = @import("std");
const Server = @import("../Server.zig");
const Head = @import("../Head.zig");
const config = @import("config");
const split = @import("split.zig");
const gpa = @import("../main.zig").gpa;

pub fn find(server: *Server, name: []const u8) ?*Head {
    var heads = server.heads.iterator(.forward);
    while (heads.next()) |head| {
        if (std.mem.eql(u8, std.mem.span(head.wlr_output.name), name)) return head;
    }
    return if (server.findOutputByName(name)) |output| output.head else null;
}

pub fn apply(server: *Server, patch: config.output_split.Patch) !void {
    const head = find(server, patch.output) orelse return error.UnknownOutput;
    const next = try patch.apply(head.split);
    _ = try split.geometry(head, &next);
    if (!patch.save) {
        try split.apply(head, next);
        head.split_override = next;
        return;
    }
    const previous = head.split;
    var prepared = config.split_save.prepare(gpa, server.io, server.config.path, std.mem.span(head.wlr_output.name), &next, server.environ) catch |err| {
        std.log.scoped(.config).warn("could not stage display split: {}", .{err});
        return error.OutputSaveFailed;
    };
    defer prepared.deinit();
    try split.apply(head, next);
    prepared.publish() catch |err| {
        split.apply(head, previous) catch return error.OutputRollbackFailed;
        std.log.scoped(.config).warn("could not publish display split: {}", .{err});
        return error.OutputSaveFailed;
    };
    head.split_override = null;
    const loaded = prepared.config.?;
    prepared.config = null;
    @import("../config_runtime/watcher.zig").applyLoadedConfig(server, loaded);
}
