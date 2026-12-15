const std = @import("std");
const support = @import("app_tests.zig");
const App = @import("app.zig").App;
const confirmation = @import("app_chooser.zig");
const requests = @import("app_requests.zig");
const io = @import("io_service.zig");
const operations = @import("io_requests.zig");
const c = @import("c_gfx");
const testing = std.testing;

fn submit(app: *App, service: *io.Service, path: []const u8, replacing: bool) !u64 {
    try app.collectChooser(.accept);
    var routed = service.tryReceiveCommand() orelse return error.NoCommand;
    defer routed.command.deinitPayload();
    const check = routed.command.payload.?.data.request.request.chooser;
    try testing.expectEqualStrings(path, check.named.?);
    try testing.expectEqual(replacing, check.overwrite_confirmed);
    return routed.command.submit_tag;
}

fn deliver(app: *App, tag: u64, verdict: operations.ChooserVerdict) !void {
    const reply = try testing.allocator.create(operations.Reply);
    errdefer testing.allocator.destroy(reply);
    reply.* = .{ .allocator = testing.allocator, .tag = tag, .data = .{ .chooser = .{ .verdict = verdict } } };
    if (verdict == .accept) {
        const paths = try testing.allocator.alloc([]u8, 1);
        errdefer testing.allocator.free(paths);
        paths[0] = try testing.allocator.dupe(u8, "/tmp/report.txt");
        reply.data.chooser.paths = paths;
    }
    const handle = app.service.handle.?;
    handle.service.deliverReply(handle.window_id, reply);
    requests.takeReplies(app);
}

test "delayed chooser verdicts lose authority when the filename changes and is restored" {
    var service: io.Service = .{};
    try service.init();
    defer service.deinit();
    var handle = try service.registerWindow();
    defer handle.close();
    var app = try support.testApp();
    defer app.deinit();
    app.service.handle = handle;
    try app.configureChooser(.{ .mode = .save, .current_name = "report.txt" });

    for ([_]operations.ChooserVerdict{ .accept, .navigate, .inaccessible, .confirm_overwrite }) |verdict| {
        const old = try submit(&app, &service, "/tmp/report.txt", false);
        try app.filename.set(app.allocator, "other.txt");
        try app.filename.set(app.allocator, "report.txt");
        try deliver(&app, old, verdict);
        try testing.expect(!app.chooser_done and !confirmation.hasReplace(&app));
        try testing.expect(app.status_notice == null);
        try testing.expectEqualStrings("/tmp", app.history.current);
    }
    const current = try submit(&app, &service, "/tmp/report.txt", false);
    try deliver(&app, current, .accept);
    try testing.expect(app.chooser_done and app.chooser_accepted);
    try testing.expectEqualStrings("/tmp/report.txt", app.chooser_paths.items[0]);
}

test "Replace resubmits the verified destination and cancel fences a delayed acceptance" {
    var service: io.Service = .{};
    try service.init();
    defer service.deinit();
    var handle = try service.registerWindow();
    defer handle.close();
    var app = try support.testApp();
    defer app.deinit();
    app.service.handle = handle;
    try app.configureChooser(.{ .mode = .save, .current_name = "report.txt" });

    try deliver(&app, try submit(&app, &service, "/tmp/report.txt", false), .confirm_overwrite);
    try testing.expect(confirmation.hasReplace(&app));
    const replace = try submit(&app, &service, "/tmp/report.txt", true);
    app.handleKey(c.XKB_KEY_Escape, "");
    try testing.expect(!app.chooser_done and !confirmation.hasReplace(&app));
    try deliver(&app, replace, .accept);
    try testing.expect(!app.chooser_done);

    const before_navigation = try submit(&app, &service, "/tmp/report.txt", false);
    try app.history.navigate("/other");
    app.invalidateChooserSubmission();
    try deliver(&app, before_navigation, .confirm_overwrite);
    try testing.expect(!confirmation.hasReplace(&app));
    try deliver(&app, try submit(&app, &service, "/other/report.txt", false), .confirm_overwrite);
    try testing.expectEqualStrings("/other/report.txt", app.chooser_replace.?.path);

    app.handleKey(c.XKB_KEY_Escape, "");
    const pending = try submit(&app, &service, "/other/report.txt", false);
    app.handleKey(c.XKB_KEY_Escape, "");
    try deliver(&app, pending, .accept);
    try testing.expect(app.chooser_done and !app.chooser_accepted);
}

test "multiple Open keeps committed tokens separate and rejects malformed submission" {
    const multiple = @import("app_chooser_multiple.zig");
    var app = try support.testApp();
    defer app.deinit();
    try app.configureChooser(.{ .mode = .open, .multiple = true });
    try app.filename.set(app.allocator, "one.txt \"a b.txt\" unfin");
    multiple.editorChanged(&app);
    try testing.expectEqual(@as(usize, 2), app.chooser_selection.paths.items.len);
    try testing.expect(app.chooser_selection.contains("/tmp/one.txt"));
    try testing.expect(app.chooser_selection.contains("/tmp/a b.txt"));
    try multiple.acceptToken(&app, "unfinished.txt", false);
    try testing.expectEqualStrings("one.txt \"a b.txt\" unfinished.txt ", app.filename.text.items);
    try testing.expect(app.chooser_selection.contains("/tmp/unfinished.txt"));

    try app.filename.set(app.allocator, "one.txt unfinished.txt ");
    multiple.editorChanged(&app);
    try testing.expect(!app.chooser_selection.contains("/tmp/a b.txt"));
    try app.history.navigate("/other");
    multiple.showAfterNavigation(&app);
    try testing.expectEqualStrings("/tmp/one.txt /tmp/unfinished.txt", app.filename.text.items);
    try multiple.prepareSubmission(&app);
    try testing.expect(app.chooser_selection.contains("/tmp/one.txt"));
    try testing.expect(!app.chooser_selection.contains("/other/one.txt"));

    try app.filename.set(app.allocator, "/tmp/one.txt \"broken");
    multiple.editorChanged(&app);
    try testing.expectError(error.IncompleteToken, app.collectChooser(.accept));
    try testing.expect(!app.chooser_done);
}

test "multiple Open delayed result loses authority after edit and filter changes" {
    const multiple = @import("app_chooser_multiple.zig");
    var service: io.Service = .{};
    try service.init();
    defer service.deinit();
    var handle = try service.registerWindow();
    defer handle.close();
    var app = try support.testApp();
    defer app.deinit();
    app.service.handle = handle;
    try app.configureChooser(.{ .mode = .open, .multiple = true, .filters = &.{
        .{ .name = "One", .rules = &.{} },
        .{ .name = "Two", .rules = &.{} },
    } });
    try app.filename.set(app.allocator, "a.txt b.txt");
    for (0..2) |pass| {
        try app.collectChooser(.accept);
        var routed = service.tryReceiveCommand() orelse return error.NoCommand;
        defer routed.command.deinitPayload();
        const check = routed.command.payload.?.data.request.request.chooser;
        try testing.expect(check.atomic_open);
        try testing.expectEqual(@as(usize, 2), check.selected.len);
        try testing.expectEqualStrings("/tmp/a.txt", check.selected[0]);
        try testing.expectEqualStrings("/tmp/b.txt", check.selected[1]);
        if (pass == 0) {
            try app.filename.set(app.allocator, "a.txt c.txt");
            multiple.editorChanged(&app);
            try app.filename.set(app.allocator, "a.txt b.txt");
            multiple.editorChanged(&app);
        } else app.cycleChooserFilter(false);
        try deliver(&app, routed.command.submit_tag, .accept);
        try testing.expect(!app.chooser_done);
    }
}
