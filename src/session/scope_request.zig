//! Shared systemd transient application scope request encoding.
const std = @import("std");
const wire = @import("dbus").wire;

pub const destination = "org.freedesktop.systemd1";
pub const path = "/org/freedesktop/systemd1";
pub const interface = destination ++ ".Manager";
pub const member = "StartTransientUnit";
pub const signature = "ssa(sv)a(sa(sv))";

pub fn writeStart(body: *wire.Writer, unit: []const u8, pid: i32, description: ?[]const u8) !void {
    if (pid <= 0) return error.InvalidPid;
    try body.string(unit);
    try body.string("fail");
    const props = try body.beginArray(8);
    if (description) |text| {
        try body.alignTo(8);
        try body.string("Description");
        try body.variant("s");
        try body.string(text);
    }
    try body.alignTo(8);
    try body.string("PIDs");
    try body.variant("au");
    const pids = try body.beginArray(4);
    try body.uint32(@intCast(pid));
    try body.endArray(pids);
    try body.alignTo(8);
    try body.string("Slice");
    try body.variant("s");
    try body.string("app.slice");
    try body.alignTo(8);
    try body.string("CollectMode");
    try body.variant("s");
    try body.string("inactive-or-failed");
    try body.endArray(props);
    const aux = try body.beginArray(8);
    try body.endArray(aux);
}

test "scope request preserves the terminal and desktop property contracts" {
    for ([_]?[]const u8{ null, "Application launched by RediWM" }) |description| {
        var body: wire.Writer = .{ .allocator = std.testing.allocator };
        defer body.deinit();
        try writeStart(&body, "app-rediwm-files-terminal-42.scope", 42, description);
        var reader: wire.Reader = .{ .bytes = body.bytes.items };
        try std.testing.expectEqualStrings("app-rediwm-files-terminal-42.scope", try reader.string());
        try std.testing.expectEqualStrings("fail", try reader.string());
        var props = try reader.array(8);
        if (description) |text| {
            try props.alignTo(8);
            try std.testing.expectEqualStrings("Description", try props.string());
            try std.testing.expectEqualStrings("s", try props.variant());
            try std.testing.expectEqualStrings(text, try props.string());
        }
        try props.alignTo(8);
        try std.testing.expectEqualStrings("PIDs", try props.string());
        try std.testing.expectEqualStrings("au", try props.variant());
        var pids = try props.array(4);
        try std.testing.expectEqual(@as(u32, 42), try pids.uint32());
        try pids.done();
        try props.alignTo(8);
        try std.testing.expectEqualStrings("Slice", try props.string());
        try std.testing.expectEqualStrings("s", try props.variant());
        try std.testing.expectEqualStrings("app.slice", try props.string());
        try props.alignTo(8);
        try std.testing.expectEqualStrings("CollectMode", try props.string());
        try std.testing.expectEqualStrings("s", try props.variant());
        try std.testing.expectEqualStrings("inactive-or-failed", try props.string());
        try props.done();
        const auxiliary = try reader.array(8);
        try auxiliary.done();
        try reader.done();
    }
}
