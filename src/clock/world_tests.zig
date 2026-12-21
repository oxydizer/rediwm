const std = @import("std");
const testing = std.testing;
const world = @import("world.zig");
const Zone = @import("timezone.zig").Zone;
const format = @import("ui").value_format;

test "the reference clocks share one instant and change day relative to the local zone" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const entry = try std.fmt.allocPrintSentinel(testing.allocator, "XDG_STATE_HOME={s}", .{root}, 0);
    defer testing.allocator.free(entry);
    const entries = [_:null]?[*:0]const u8{entry.ptr};
    const env = std.process.Environ{ .block = .{ .slice = &entries } };
    var places = try world.World.init(testing.io, env);
    defer places.deinit();
    try testing.expectEqual(1, places.rows().len);
    try places.remove(0);
    var empty = try world.World.init(testing.io, env);
    defer empty.deinit();
    try testing.expectEqual(0, empty.rows().len);
    const cases = [_]struct { needle: []const u8, time: []const u8, offset: []const u8 }{
        .{ .needle = "sán francisco", .time = "06:50", .offset = "UTC-08:00" },
        .{ .needle = "America/New_York", .time = "09:50", .offset = "UTC-05:00" },
        .{ .needle = "London", .time = "14:50", .offset = "UTC+00:00" },
        .{ .needle = "Berlin", .time = "15:50", .offset = "UTC+01:00" },
        .{ .needle = "Singapore", .time = "22:50", .offset = "UTC+08:00" },
        .{ .needle = "Sydney", .time = "01:50", .offset = "UTC+11:00" },
        .{ .needle = "Kathmandu", .time = "20:35", .offset = "UTC+05:45" },
    };
    var matches: [4]world.Place = undefined;
    for (cases, 0..) |case, i| {
        try testing.expect(places.search(case.needle, &matches) != 0);
        try testing.expectEqual(i, try places.add(matches[0]));
    }
    try testing.expectEqual(4, places.search("United States", &matches));
    try testing.expect(places.search("United Kingdom", &matches) > 0);
    try testing.expect(places.search("Britain", &matches) > 0);
    try testing.expectEqual(1, places.search("America/New_York", matches[0..1]));
    try testing.expectEqualStrings("New York", matches[0].city);
    try testing.expect(places.search("America/Los_Angeles", &matches) > 1);
    try testing.expectEqualStrings("Los Angeles", matches[0].city);
    try testing.expectEqual(cases.len, try places.add(matches[0]));
    try testing.expectEqual(cases.len, try places.add(matches[0]));
    try places.remove(cases.len);
    try testing.expect(places.canUndo());
    try testing.expectEqual(cases.len, try places.undo());
    try places.remove(cases.len);
    try places.move(0, 1);
    try places.move(1, 0);

    const previous = format.time_format;
    defer format.time_format = previous;
    format.time_format = "%H:%M";
    var restored = try world.World.init(testing.io, env);
    defer restored.deinit();
    restored.local.deinit();
    restored.local = Zone.init("Europe/London").?;
    const reference = 1_765_551_000; // 12 Dec 2025 14:50 UTC
    restored.updateAt(reference);
    try testing.expectEqual(cases.len, restored.rows().len);
    for (restored.rows(), cases, 0..) |row, case, i| {
        try testing.expectEqualStrings(case.time, row.time);
        try testing.expectEqualStrings(case.offset, row.offset);
        try testing.expectEqual(i == 5, row.other_day);
        try testing.expectEqual(try std.fmt.parseInt(u8, case.time[0..2], 10), row.hour);
        try testing.expectEqual(try std.fmt.parseInt(u8, case.time[3..], 10), row.minute);
    }
    restored.local.deinit();
    restored.local = Zone.init("Pacific/Auckland").?;
    restored.updateAt(reference);
    for (restored.rows(), cases, 0..) |row, case, i| {
        try testing.expectEqualStrings(case.time, row.time);
        try testing.expectEqual(i != 5, row.other_day);
    }
    format.time_format = "%l:%M %p";
    restored.updateAt(1_765_497_600);
    try testing.expectEqualStrings("12:00 AM", restored.rows()[2].time);
    restored.updateAt(1_765_540_800);
    try testing.expectEqualStrings("12:00 PM", restored.rows()[2].time);

    // A second window cannot overwrite work saved while it showed an empty
    // list. After the conflict it can retry with its own catalog intact.
    try testing.expectEqual(1, empty.search("UTC", matches[0..1]));
    try testing.expectError(error.PlacesChanged, empty.add(matches[0]));
    try testing.expectEqual(cases.len, empty.rows().len);
    try testing.expectEqualStrings("San Francisco", empty.rows()[0].city);
    try testing.expectEqual(cases.len, try empty.add(matches[0]));
    try empty.remove(cases.len);
    try places.move(0, 1);
    try testing.expectError(error.PlacesChanged, empty.undo());
    try testing.expect(!empty.canUndo());
    try testing.expectEqualStrings("New York", empty.rows()[0].city);
    try testing.expectError(error.PlacesChanged, restored.remove(0));
    try testing.expectEqualStrings("New York", restored.rows()[0].city);

    try directory.dir.writeFile(testing.io, .{ .sub_path = "rediwm/clock/places.json", .data = "{\"version\":1,\"places\":[{\"id\":\"bad\",\"zone\":\"../bad\"}]}" });
    var corrupt = try world.World.init(testing.io, env);
    defer corrupt.deinit();
    try testing.expect(corrupt.load_failed);
    try testing.expectEqual(1, corrupt.rows().len);
    corrupt.regionChanged();
    try directory.dir.writeFile(testing.io, .{ .sub_path = "rediwm/clock/places.json", .data =
        \\{"version":1,"places":[{"id":"Unknown/Location","zone":"Unknown/Location"}]}
    });
    var unavailable = try world.World.init(testing.io, env);
    defer unavailable.deinit();
    try testing.expect(!unavailable.load_failed and !unavailable.rows()[0].available);
    try unavailable.remove(0);
    try testing.expectEqual(0, unavailable.rows().len);
}

test "New York alarms advance through a gap and choose the first occurrence in a fold" {
    const zone = Zone.init("America/New_York").?;
    defer zone.deinit();
    const march_0230 = 1_772_937_000;
    const march_0700_utc = 1_772_953_200;
    try testing.expectEqual(march_0700_utc, zone.resolve(march_0230));
    const november_0130 = 1_793_496_600;
    const november_0530_utc = 1_793_511_000;
    try testing.expectEqual(november_0530_utc, zone.resolve(november_0130));
    try testing.expectEqual(-4 * 3600, zone.offset(november_0530_utc));
    try testing.expectEqual(-5 * 3600, zone.offset(november_0530_utc + 3600));
}

test "world clocks follow recurring DST beyond the final TZif transition" {
    const new_york = Zone.init("America/New_York").?;
    defer new_york.deinit();
    const auckland = Zone.init("Pacific/Auckland").?;
    defer auckland.deinit();
    const january_2050 = 2524608000;
    const july_2050 = 2540246400;
    try testing.expectEqual(-5 * 3600, new_york.offset(january_2050));
    try testing.expectEqual(-4 * 3600, new_york.offset(july_2050));
    try testing.expectEqual(13 * 3600, auckland.offset(january_2050));
    try testing.expectEqual(12 * 3600, auckland.offset(july_2050));
    // 02:30 on March 8, 2026 does not exist. Ring at 03:00.
    const spring_transition = 1772953200;
    try testing.expectEqual(spring_transition, new_york.resolve(spring_transition - 4 * 3600 - 1800));
}
