const std = @import("std");
const t = std.testing;
const rules = @import("rules.zig");
const draft = @import("draft.zig");
const files = @import("files.zig");

test "volume, local time and coordinates are bounded" {
    try t.expectEqual(35, try rules.volume("35"));
    for ([_][]const u8{ "", "-1", "1_0", "101", "256" }) |bad| try t.expectError(error.InvalidVolume, rules.volume(bad));
    try t.expectEqual(1439, try rules.timeOfDay("23:59"));
    try t.expectError(error.InvalidTime, rules.timeOfDay("24:00"));
    try t.expectError(error.InvalidTime, rules.timeOfDay("12:60"));
    for ([_][]const u8{ "0,181", "-91,0", "nan,0", "0,inf" }) |bad| try t.expectError(error.InvalidCoordinates, rules.coordinates(bad));
}

test "reordering preserves the block, settings and stable identity" {
    var model: draft.Draft = .{};
    try model.load(draft.recipes[0]);
    const id = model.blocks[1].id;
    model.move(1, 0);
    try t.expectEqual(0, model.index(id).?);
    try t.expectEqualStrings("35", model.blocks[0].value.get());
    model.move(0, 2);
    model.remove(0);
    try t.expectEqual(1, model.index(id).?);
    try t.expectEqual(rules.Kind.volume, model.blocks[1].kind);
}

test "temporary and hidden downloads are excluded" {
    for ([_][]const u8{ "", ".tmp", "asset.part", "x.crdownload", "note.txt~" }) |name| try t.expect(!files.complete(name, false));
    try t.expect(files.complete("note.txt", false));
    try t.expect(files.complete("Screenshot.png", true));
    try t.expect(!files.complete("Screenshot.webp", true));
}

test "solar timer resolves the next descending crossing and skips polar day" {
    const schedule = @import("schedule.zig");
    const solar = @import("../night_light/solar.zig");
    var rule = draft.recipes[4];
    rule.match = "0,0";
    const now = 1718928000;
    const deadline = try schedule.next(rule, now);
    try t.expect(deadline.trigger and deadline.epoch > now and deadline.epoch < now + 86400);
    try t.expect(solar.elevation(deadline.epoch - 1, 0, 0) > -0.833);
    try t.expect(solar.elevation(deadline.epoch, 0, 0) <= -0.833);
    rule.match = "90,0";
    try t.expect(!(try schedule.next(rule, now)).trigger);
}

test "local time ranges include the start, exclude the end and wrap at midnight" {
    const conditions = @import("conditions.zig");
    const overnight = try conditions.range("22:00-06:00");
    try t.expect(overnight.contains(22 * 60));
    try t.expect(overnight.contains(0));
    try t.expect(!overnight.contains(6 * 60));
    const daytime = try conditions.range("09:30-17:00");
    try t.expect(daytime.contains(12 * 60));
    try t.expect(!daytime.contains(23 * 60));
    for ([_][]const u8{ "00:00-00:00", "09:00-24:00", "09:00", "09:00/18:00" }) |bad|
        try t.expectError(error.InvalidTimeRange, conditions.range(bad));
}

test "removing the first condition keeps the remaining identity and resets its join" {
    var model: draft.Draft = .{};
    try model.addFilter(.{ .kind = .weekday, .value = "Saturday" });
    try model.addFilter(.{ .kind = .weekday, .value = "Sunday", .join = .any });
    const sunday = model.filters_list[1].id;
    model.removeFilter(0);
    try t.expectEqual(0, model.filterIndex(sunday).?);
    try t.expectEqual(.all, model.filters_list[0].join);
    try t.expectEqualStrings("Sunday", model.filters_list[0].value.get());
}

test "app launch cycles are rejected even when windows open after a long delay" {
    var flows = [_]rules.Rule{
        .{ .name = "First", .enabled = true, .trigger = .application, .match = "editor", .actions = &.{.{ .kind = .launch, .value = "/bin/viewer --delay 10" }} },
        .{ .name = "Second", .enabled = true, .trigger = .application, .match = "viewer", .actions = &.{.{ .kind = .launch, .value = "editor.desktop" }} },
    };
    const book = rules.Book{ .workflows = &flows };
    try t.expectError(error.RecursiveWorkflow, book.validate(t.environ));
    flows[1].enabled = false;
    try book.validate(t.environ);
    flows[0].match = "viewer";
    try t.expectError(error.RecursiveWorkflow, book.validate(t.environ));
}
