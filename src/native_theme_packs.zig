//! `theme.list` on Clint. The shared discovery (`config/theme_pack.zig`) runs
//! on the config lane, which looks up the active pack with it at every config
//! read already. Nothing is kept between requests, so each one sees the packs
//! as they are.
const std = @import("std");
const config = @import("config");
const Host = @import("native_desktop.zig").Host;
const Ipc = @import("ipc/native_server.zig");
const protocol = @import("ipc/protocol.zig");
const a = std.heap.c_allocator;

/// Saves and config reads wait for the same lane.
const max_waiting = 4;

/// Answered with `respond`, once the lane has looked.
pub fn request(context: *anyopaque, caller: Ipc.Caller) !void {
    const self = Host.from(context);
    if (self.preferences == null) return error.Unavailable;
    if (self.theme_lists_waiting >= max_waiting) return error.Busy;
    try self.ensureCaptureDisk();
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const path = try arena.allocator().dupe(u8, self.config_reload.path);
    const owned = try caller.own(arena.allocator());
    try self.capture_disk.?.submit(List, .{ .arena = arena, .env = self.env, .path = path, .caller = owned });
    self.theme_lists_waiting += 1;
}

const List = struct {
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ,
    path: []const u8,
    caller: Ipc.Caller,
    result: anyerror![]config.theme_pack.Pack = error.NotFinished,

    pub fn run(self: *List, io: std.Io) void {
        self.result = config.theme_pack.list(self.arena.allocator(), io, self.env, self.path);
    }

    pub fn complete(self: *List, host: *Host) void {
        host.theme_lists_waiting -= 1;
        const ipc = host.ipc orelse return;
        ipc.respond(self.caller, self.response(host) catch |err| .{ .err = @errorName(err) });
    }

    /// `active` is what is shown now: a preview's pack, or the one that stands
    /// in for a missing pack, as in Classic.
    fn response(self: *List, host: *Host) !protocol.Response {
        const packs = try self.result;
        const prefs = if (host.preferences) |*value| value else return error.Unavailable;
        const Row = @typeInfo(@FieldType(@FieldType(protocol.ResponsePayload, "theme_packs"), "packs")).pointer.child;
        const rows = try self.arena.allocator().alloc(Row, packs.len);
        for (packs, rows) |pack, *row| row.* = .{ .id = pack.id, .name = pack.name, .version = pack.version, .user_installed = pack.user_installed };
        return .{ .ok = .{ .theme_packs = .{ .active = prefs.theme_base, .packs = rows } } };
    }

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }
};
