const std = @import("std");
const kinetic = @import("app_kit/touchpad_momentum.zig");
const model = @import("files/touchpad_viewport.zig");

fn scope(tracker: *model.Tracker, view: model.View, x: f64, y: f64, offset: i32, excluded: model.Exclusions) ?kinetic.Scope {
    if (!view.admits(x, y, offset, excluded)) {
        _ = tracker.observe(null);
        return null;
    }
    return .{ .viewport = 1, .generation = tracker.observe(view).?, .x = x, .y = y, .offset = @floatFromInt(offset) };
}

fn gesture(client: *kinetic.Client, tracker: *model.Tracker, x: f64, excluded: model.Exclusions) !i32 {
    const ms = std.time.ns_per_ms;
    var offset: i32 = 100;
    for (0..8) |i| {
        const time: u64 = 1000 + @as(u64, @intCast(i)) * 10;
        client.axisSource(true);
        client.axisTime(@truncate(time));
        const before = scope(tracker, model.fixture, x, 300, offset, excluded);
        offset += 5;
        const after = scope(tracker, model.fixture, x, 300, offset, excluded);
        client.axis(false, 5, if (before != null and after != null) .{ .before = before.?, .after = after.? } else null);
        client.frame((time + 2) * ms, after);
        try std.testing.expect(!client.coasting());
    }
    client.axisSource(true);
    client.axisTime(1080);
    client.stop(false);
    client.frame(1082 * ms, scope(tracker, model.fixture, x, 300, offset, excluded));
    return offset;
}

test "Files main viewport real ABI coast rounds once and excludes non-content gestures" {
    const path = std.c.getenv("REDIWM_NATIVE_TOUCHPAD_PHYSICS") orelse return error.SkipZigTest;
    var client: kinetic.Client = .{};
    defer client.deinit();
    client.global(std.mem.span(path), 1, kinetic.marker_interface, 1);
    try std.testing.expect(client.enabled());
    var tracker: model.Tracker = .{};
    var offset = try gesture(&client, &tracker, 400, .{});
    const release_offset = offset;
    try std.testing.expect(client.coasting());
    var p: model.Pixels = .{};
    var total: f64 = 0;
    var count: usize = 0;
    while (client.coasting() and count < 256) : (count += 1) {
        const delta = client.tick(client.gesture.next_ns, scope(&tracker, model.fixture, 400, 300, offset, .{})) orelse return error.MissingCoastTick;
        total += delta;
        offset = model.applyStep(offset, model.fixture.max_y, p.take(delta, !client.coasting())).offset;
        client.advance(scope(&tracker, model.fixture, 400, 300, offset, .{}));
    }
    try std.testing.expect(!client.coasting());
    try std.testing.expect(offset > release_offset);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@round(total))), offset - release_offset);
    try std.testing.expectEqual(@as(?i64, null), client.timeoutMs(0));
    for ([_]struct { x: f64, exclude: model.Exclusions }{
        .{ .x = 207, .exclude = .{} },
        .{ .x = 400, .exclude = .{ .drag = true } },
        .{ .x = 400, .exclude = .{ .selection = true } },
        .{ .x = 400, .exclude = .{ .preview = true } },
    }) |blocked| {
        client.globalRemove(1);
        client.global(std.mem.span(path), 1, kinetic.marker_interface, 1);
        _ = tracker.observe(null);
        try std.testing.expectEqual(@as(i32, 140), try gesture(&client, &tracker, blocked.x, blocked.exclude));
        try std.testing.expect(!client.coasting());
    }
}

test "Files real ABI refuses old content lease at a new revision" {
    const path = std.c.getenv("REDIWM_NATIVE_TOUCHPAD_PHYSICS") orelse return error.SkipZigTest;
    var client: kinetic.Client = .{};
    defer client.deinit();
    client.global(std.mem.span(path), 1, kinetic.marker_interface, 1);
    var tracker: model.Tracker = .{};
    const offset = try gesture(&client, &tracker, 400, .{});
    try std.testing.expect(client.coasting());
    var changed = model.fixture;
    changed.revision += 1;
    try std.testing.expectEqual(@as(?f64, null), client.tick(client.gesture.next_ns, scope(&tracker, changed, 400, 300, offset, .{})));
    try std.testing.expect(!client.coasting());
}
