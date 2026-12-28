//! Shared IPC audio snapshot. Only the caller's existing audio manager is
//! read, under its publication lock; no service is started by this query.
const std = @import("std");
const protocol = @import("protocol.zig");

pub fn makeAudioStateData(mgr: anytype, allocator: std.mem.Allocator) !protocol.AudioStateData {
    mgr.lock();
    defer mgr.unlock();

    var master_volume: f32 = 0;
    var master_muted = false;
    var default_sink: []const u8 = "";
    for (mgr.sinks.items) |sink| {
        if (!sink.is_default) continue;
        master_volume = sink.volume;
        master_muted = sink.muted;
        default_sink = try allocator.dupe(u8, sink.description);
    }

    var streams = std.ArrayList(protocol.SinkInputData).empty;
    for (mgr.sink_inputs.items) |sink_input| {
        try streams.append(allocator, .{
            .index = sink_input.index,
            .name = try allocator.dupe(u8, sink_input.name),
            .app_id = try allocator.dupe(u8, sink_input.app_id),
            .pid = sink_input.pid,
            .volume = sink_input.volume,
            .muted = sink_input.muted,
        });
    }

    return .{
        .master_volume = master_volume,
        .master_muted = master_muted,
        .default_sink = default_sink,
        .streams = try streams.toOwnedSlice(allocator),
    };
}

test "native audio service shared IPC snapshot owns strings and releases manager lock" {
    const Sink = struct { is_default: bool, volume: f32, muted: bool, description: []const u8 };
    const Stream = struct { index: u32, name: []const u8, app_id: []const u8, pid: u32, volume: f32, muted: bool };
    const Manager = struct {
        sinks: struct { items: []const Sink },
        sink_inputs: struct { items: []const Stream },
        locked: bool = false,
        fn lock(self: *@This()) void {
            std.debug.assert(!self.locked);
            self.locked = true;
        }
        fn unlock(self: *@This()) void {
            std.debug.assert(self.locked);
            self.locked = false;
        }
    };
    var name = [_]u8{ 'a', 'p', 'p' };
    const streams = [_]Stream{.{ .index = 9, .name = &name, .app_id = "fixture", .pid = 17, .volume = 0.4, .muted = false }};
    const sinks = [_]Sink{
        .{ .is_default = false, .volume = 1, .muted = false, .description = "not default" },
        .{ .is_default = true, .volume = 0.5, .muted = true, .description = "fixture sink" },
    };
    var manager: Manager = .{ .sinks = .{ .items = &sinks }, .sink_inputs = .{ .items = &streams } };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try makeAudioStateData(&manager, arena.allocator());
    try std.testing.expect(!manager.locked);
    try std.testing.expectEqual(@as(f32, 0.5), result.master_volume);
    try std.testing.expect(result.master_muted);
    try std.testing.expectEqualStrings("fixture sink", result.default_sink);
    name[0] = 'X';
    try std.testing.expectEqualStrings("app", result.streams[0].name);
    try std.testing.expectEqual(@as(u32, 17), result.streams[0].pid);
    manager.sinks.items = &.{};
    manager.sink_inputs.items = &.{};
    const empty = try makeAudioStateData(&manager, arena.allocator());
    try std.testing.expect(!manager.locked);
    try std.testing.expectEqualStrings("", empty.default_sink);
    try std.testing.expectEqual(@as(usize, 0), empty.streams.len);
}
