const std = @import("std");
const App = @import("app.zig").App;
const support = @import("app_tests.zig");
const popup = @import("app_chooser_completion.zig");
const chooser = @import("chooser.zig");
const confirmation = @import("app_chooser.zig");
const requests = @import("app_requests.zig");
const service_mod = @import("io_service.zig");
const operations = @import("io_requests.zig");
const Snapshot = @import("worker.zig").Snapshot;
const Item = @import("worker.zig").Item;
const clock = @import("platform").clock;
const c = @import("c_gfx");
const testing = std.testing;

fn snapshot(app: *const App, count: usize) !*Snapshot {
    const new = try std.heap.c_allocator.create(Snapshot);
    new.* = .{
        .dir = "",
        .request_id = app.active_request_id,
        .items = &.{},
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    errdefer new.destroy();
    const mem = new.arena.allocator();
    new.dir = try mem.dupe(u8, app.history.current);
    new.items = try mem.alloc(Item, count);
    return new;
}

fn item(listing: *Snapshot, index: usize, name: []const u8, directory: bool) !void {
    const mem = listing.arena.allocator();
    listing.items[index] = .{
        .name = try mem.dupe(u8, name),
        .path = try std.fs.path.join(mem, &.{ listing.dir, name }),
        .bytes = 0,
        .mtime = 0,
        .is_dir = directory,
        .is_symlink = false,
        .is_broken = false,
        .icon_name = "",
    };
}

fn setup(app: *App, options: chooser.Options, names: []const []const u8) !void {
    try app.configureChooser(options);
    const listing = try snapshot(app, names.len);
    errdefer listing.destroy();
    for (names, 0..) |name, index| try item(listing, index, name, false);
    app.snapshot = listing;
    app.focus = .filename;
    popup.setWindowFocus(app, true);
}

test "completion geometry clamps to app bounds and maps clipped rows once" {
    const geometry = popup.arrange(.{ .x = 103, .y = 184, .w = 90, .h = 32 }, 194, 76, 28, 14, 20).?;
    try testing.expect(geometry.box.x >= 0 and geometry.box.x + geometry.box.w <= 194);
    try testing.expect(geometry.box.y >= 76 and geometry.box.y + geometry.box.h < 184);
    try testing.expectEqual(@as(usize, 2), geometry.count);
    try testing.expectEqual(@as(usize, 12), geometry.first);
    try testing.expectEqual(geometry.row(0).y + geometry.row_height, geometry.row(1).y);
    try testing.expect(popup.arrange(.{ .x = 10, .y = 100, .w = 75, .h = 32 }, 110, 80, 32, 14, 0) == null);
}

test "completion ranks admitted snapshot rows, applies filters and drops borrowed results before replacement" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{
        .mode = .open,
        .filters = &.{.{ .name = "Text", .rules = &.{.{ .kind = 0, .value = "*.txt" }} }},
    }, &.{ "apricot.txt", "apple.png", "apps", "ap-broken.txt" });
    app.snapshot.?.items[2].is_dir = true;
    app.snapshot.?.items[3].is_broken = true;
    app.pasteText("ap");
    popup.sync(&app);
    try testing.expectEqual(@as(usize, 2), app.chooser_completion.results.len);

    const replacement = try snapshot(&app, 1);
    item(replacement, 0, "aperture.txt", false) catch |err| {
        replacement.destroy();
        return err;
    };
    @import("app_listing.zig").applySnapshot(&app, replacement);
    try testing.expectEqual(@as(usize, 0), app.chooser_completion.results.len);
    popup.sync(&app);
    try testing.expectEqualStrings("aperture.txt", app.chooser_completion.results.slice()[0].candidate.name);

    app.active_request_id += 1;
    popup.sync(&app);
    try testing.expect(popup.layout(&app) == null);
    try testing.expectEqual(@as(usize, 0), app.chooser_completion.results.len);
}

test "completion keyboard routes empty suggestions, traversal, caret and IME" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{ .mode = .save }, &.{ "alpha.txt", "alpine.txt" });

    try testing.expect(app.keyRepeats(c.XKB_KEY_Down, ""));
    app.handleKey(c.XKB_KEY_Up, "");
    try testing.expectEqual(@as(usize, 1), app.chooser_completion.highlight);
    try testing.expect(popup.layout(&app) != null and popup.ghost(&app).suffix.len == 0);
    app.handleKey(c.XKB_KEY_Down, "");
    try testing.expectEqual(@as(usize, 0), app.chooser_completion.highlight);
    app.handleKey(c.XKB_KEY_Escape, "");
    try testing.expect(!app.chooser_done and popup.layout(&app) == null);

    app.pasteText("alp");
    popup.sync(&app);
    try testing.expectEqualStrings("ha.txt", popup.ghost(&app).suffix);
    app.handleKey(c.XKB_KEY_Left, "");
    try testing.expectEqual(@as(usize, 2), app.filename.cursor);
    try testing.expectEqualStrings("", popup.ghost(&app).suffix);
    app.handleKey(c.XKB_KEY_Right, "");
    try testing.expectEqualStrings("alp", app.filename.text.items);
    app.handleKey(c.XKB_KEY_Right, "");
    try testing.expectEqualStrings("alpha.txt", app.filename.text.items);
    try testing.expect(popup.layout(&app) == null);

    try app.filename.set(app.allocator, "al");
    popup.sync(&app);
    app.preedit_editor = &app.filename;
    try app.preedit.appendSlice(app.allocator, "p");
    try testing.expect(popup.ghost(&app).suffix.len == 0);
    popup.sync(&app);
    try testing.expect(popup.layout(&app) == null);
    app.preedit_editor = null;
    app.preedit.clearRetainingCapacity();
    app.pasteText("p");
    popup.sync(&app);
    try testing.expect(popup.layout(&app) != null);
    popup.setWindowFocus(&app, false);
    popup.setWindowFocus(&app, true);
    popup.sync(&app);
    try testing.expect(popup.layout(&app) == null);

    app.handleKey(c.XKB_KEY_Down, "");
    app.shift = true;
    app.handleKey(c.XKB_KEY_ISO_Left_Tab, "");
    try testing.expectEqual(@as(@TypeOf(app.focus), .file_view), app.focus);
    try testing.expect(popup.layout(&app) == null);
    try testing.expectEqualStrings("alp", app.filename.text.items);
    app.focus = .filename;
    app.setChooserName("no-match");
    app.handleKey(c.XKB_KEY_Up, "");
    app.handleKey(c.XKB_KEY_Escape, "");
    try testing.expect(app.chooser_done);
}

test "current chooser validation suppresses completion until a new edit" {
    var service: service_mod.Service = .{};
    try service.init();
    defer service.deinit();
    var handle = try service.registerWindow();
    defer handle.close();
    var app = try support.testApp();
    defer app.deinit();
    app.service.handle = handle;
    try setup(&app, .{ .mode = .save }, &.{ "alpha.txt", "alpine.txt" });

    app.pasteText("al");
    popup.sync(&app);
    try testing.expect(popup.layout(&app) != null);
    app.handleKey(c.XKB_KEY_Return, "");
    var submitted = service.tryReceiveCommand() orelse return error.NoChooserRequest;
    defer submitted.command.deinitPayload();
    try testing.expect(confirmation.waitingForSubmission(&app));
    try testing.expectEqualStrings("alpha.txt", app.filename.text.items);

    for ([_]u32{ c.XKB_KEY_Up, c.XKB_KEY_Down }) |sym| {
        try testing.expect(!app.keyRepeats(sym, ""));
        app.handleKey(sym, "");
        popup.sync(&app);
        try testing.expect(!app.chooser_completion.requested and popup.layout(&app) == null);
        try testing.expectEqualStrings("", popup.ghost(&app).suffix);
        try testing.expectEqual(@as(@TypeOf(app.focus), .filename), app.focus);
    }

    app.handleKey(c.XKB_KEY_BackSpace, "");
    try testing.expectEqualStrings("alpha.tx", app.filename.text.items);
    try testing.expect(!confirmation.waitingForSubmission(&app));
    popup.sync(&app);
    try testing.expectEqualStrings("t", popup.ghost(&app).suffix);

    const reply = try testing.allocator.create(operations.Reply);
    reply.* = .{
        .allocator = testing.allocator,
        .tag = submitted.command.submit_tag,
        .data = .{ .chooser = .{ .verdict = .confirm_overwrite } },
    };
    service.deliverReply(handle.window_id, reply);
    requests.takeReplies(&app);
    try testing.expect(!confirmation.hasReplace(&app));
    try testing.expect(popup.layout(&app) != null);

    app.handleKey(c.XKB_KEY_Return, "");
    var fresh = service.tryReceiveCommand() orelse return error.NoChooserRequest;
    defer fresh.command.deinitPayload();
    try testing.expect(confirmation.waitingForSubmission(&app));
    app.handleKey(c.XKB_KEY_Escape, "");
    try testing.expect(app.chooser_done and !app.chooser_accepted);
}

test "Save directory completion cannot save or replace a stale directory suggestion" {
    const ops = @import("ops.zig");
    var temp_buffer: [256]u8 = undefined;
    const directory = try @import("io_coordinator_test_support.zig").makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(testing.allocator, directory) catch {};
    var service: service_mod.Service = .{};
    try service.init();
    defer service.deinit();
    var handle = try service.registerWindow();
    defer handle.close();
    var app = try support.testApp();
    defer app.deinit();
    try app.history.navigate(directory);
    app.service.handle = handle;
    try setup(&app, .{ .mode = .save }, &.{"Nested"});
    app.snapshot.?.items[0].is_dir = true;

    for ([_]bool{ false, true }) |replaced_with_file| {
        if (replaced_with_file) try ops.createFile(testing.allocator, directory, "Nested");
        app.setChooserName("");
        app.pasteText("Ne");
        popup.sync(&app);
        app.handleKey(c.XKB_KEY_Return, "");
        var submitted = service.tryReceiveCommand() orelse return error.NoChooserRequest;
        defer submitted.command.deinitPayload();
        const request = &submitted.command.payload.?.data.request.request;
        try testing.expectEqual(operations.ChooserCheck.Mode.navigate, request.chooser.mode);
        const reply = operations.execute(testing.allocator, testing.io, submitted.command.submit_tag, request) orelse
            return error.NoChooserReply;
        const verdict = reply.data.chooser.verdict;
        service.deliverReply(handle.window_id, reply);
        requests.takeReplies(&app);
        try testing.expectEqual(operations.ChooserVerdict.inaccessible, verdict);
        try testing.expect(!app.chooser_done and !confirmation.hasReplace(&app));
        try testing.expectEqualStrings(directory, app.history.current);
    }
}

test "completion consumes matching pointer release, owns wheel and forwards an outside click" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{ .mode = .save, .filters = &.{.{ .name = "All", .rules = &.{.{ .kind = 0, .value = "*" }} }} }, &.{ "alpha0", "alpha1", "alpha2", "alpha3", "alpha4", "alpha5", "alpha6", "alpha7", "alpha8" });
    app.h = 300;
    app.pasteText("a");
    popup.sync(&app);
    const geometry = popup.layout(&app).?;
    try testing.expect(geometry.max_first > 0);
    const row = geometry.row(0);
    app.handleMotion(row.x + 4, row.y + 8);
    try testing.expectEqual(@as(usize, 0), app.hoverKey());
    app.handleWheel(100, 1000);
    try testing.expect(app.chooser_completion.first_row > 0);
    try testing.expectEqual(@as(i32, 0), app.scroll_y);
    const expected = app.chooser_completion.results.items[app.chooser_completion.first_row].candidate.name;
    app.handleButton(0x110, true);
    try testing.expectEqualStrings(expected, app.filename.text.items);
    try testing.expect(popup.layout(&app) == null);
    app.text_dragging = true;
    app.handleButton(0x110, false);
    try testing.expect(app.text_dragging);
    app.text_dragging = false;

    try app.filename.set(app.allocator, "al");
    popup.sync(&app);
    const filter = app.chooserRect(3);
    app.handleMotion(filter.x + 4, filter.y + 4);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try testing.expectEqual(@as(@TypeOf(app.menu), .chooser_filter), app.menu);
    try testing.expect(popup.layout(&app) == null);
}

test "chooser ghost painting leaves text, caret and clipboard untouched" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{ .mode = .save }, &.{"alpha.txt"});
    app.pasteText("al");
    popup.sync(&app);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, app.w, app.h).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    app.renderEditor(cr, &app.filename, app.chooserRect(0), true, false);
    popup.render(&app, cr);
    try testing.expectEqualStrings("al", app.filename.text.items);
    try testing.expectEqual(@as(usize, 2), app.filename.cursor);
    app.ctrl = true;
    app.handleKey(c.XKB_KEY_a, "");
    try testing.expectEqualStrings("", popup.ghost(&app).suffix);
    app.handleKey(c.XKB_KEY_c, "");
    try testing.expectEqualStrings("al", app.clipboard_text.items);
}

test "completion ranks 100000 rows across bounded turns and coalesces rapid revisions" {
    var app = try support.testApp();
    defer app.deinit();
    try app.configureChooser(.{ .mode = .save });
    popup.setWindowFocus(&app, true);
    const listing = try snapshot(&app, 100_000);
    app.snapshot = listing;
    for (0..listing.items.len) |index| {
        var name_buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "image-{d}-résumé.png", .{index});
        try item(listing, index, name, false);
    }
    var peak_ns: u64 = 0;
    for (0..16) |index| {
        var query_buffer: [32]u8 = undefined;
        const query = try std.fmt.bufPrint(&query_buffer, "image-{d}", .{index});
        try app.filename.set(app.allocator, query);
        const start = clock.monotonicNs();
        popup.sync(&app);
        peak_ns = @max(peak_ns, clock.monotonicNs() - start);
    }
    try app.filename.set(app.allocator, "image-99999-résumé.png");
    const start = clock.monotonicNs();
    var slices: usize = 0;
    while (!app.chooser_completion.complete or app.filename.text_revision != app.chooser_completion.revision) : (slices += 1) {
        const slice_start = clock.monotonicNs();
        popup.sync(&app);
        peak_ns = @max(peak_ns, clock.monotonicNs() - slice_start);
    }
    try testing.expect(slices > 1);
    try testing.expectEqualStrings(app.filename.text.items, app.chooser_completion.results.items[0].candidate.name);
    std.debug.print("\nchooser ranking (100000 rows, 16 rapid revisions): peak turn {d} us, latest result {d} us across {d} turns (no poll waits)\n", .{ peak_ns / std.time.ns_per_us, (clock.monotonicNs() - start) / std.time.ns_per_us, slices });
}

test "off-directory completion preserves filename focus and the typed prefix" {
    const ops = @import("ops.zig");
    var buffer: [256]u8 = undefined;
    const root = try @import("io_coordinator_test_support.zig").makeTempDir(&buffer);
    defer ops.deleteRecursive(testing.allocator, root) catch {};
    try ops.createFolder(testing.allocator, root, "Nested");
    const nested = try std.fs.path.join(testing.allocator, &.{ root, "Nested" });
    defer testing.allocator.free(nested);
    try ops.createFile(testing.allocator, nested, "report.txt");
    try ops.createFile(testing.allocator, nested, "result.png");

    var app = try support.testApp();
    defer app.deinit();
    try app.history.navigate(root);
    try setup(&app, .{ .mode = .save }, &.{});
    app.pasteText("Nested/rep");
    popup.sync(&app);

    try testing.expect(app.chooser_completion.complete);
    // Fuzzy matching may also return result.png after the stronger prefix match.
    try testing.expect(app.chooser_completion.results.len >= 1);
    try testing.expectEqualStrings("report.txt", app.chooser_completion.results.items[0].candidate.name);
    try testing.expectEqualStrings("ort.txt", popup.ghost(&app).suffix);
    try testing.expectEqual(@as(@TypeOf(app.focus), .filename), app.focus);
    app.handleKey(c.XKB_KEY_Tab, "");
    try testing.expectEqualStrings("Nested/report.txt", app.filename.text.items);
    try testing.expectEqual(@as(@TypeOf(app.focus), .filename), app.focus);
}

test "off-directory completion rejects a delayed reply after editing" {
    const ops = @import("ops.zig");
    var buffer: [256]u8 = undefined;
    const root = try @import("io_coordinator_test_support.zig").makeTempDir(&buffer);
    defer ops.deleteRecursive(testing.allocator, root) catch {};
    try ops.createFolder(testing.allocator, root, "Nested");
    const nested = try std.fs.path.join(testing.allocator, &.{ root, "Nested" });
    defer testing.allocator.free(nested);
    try ops.createFile(testing.allocator, nested, "report.txt");

    var service: service_mod.Service = .{};
    try service.init();
    defer service.deinit();
    var handle = try service.registerWindow();
    defer handle.close();
    var app = try support.testApp();
    defer app.deinit();
    try app.history.navigate(root);
    app.service.handle = handle;
    try setup(&app, .{ .mode = .save }, &.{});
    app.pasteText("Nested/rep");
    popup.sync(&app);
    try testing.expect(app.chooser_completion.remote_pending);

    var first = service.tryReceiveCommand() orelse return error.NoCompletionRequest;
    defer first.command.deinitPayload();
    const reply = operations.execute(testing.allocator, testing.io, first.command.submit_tag, &first.command.payload.?.data.request.request) orelse
        return error.NoCompletionReply;
    app.setChooserName("Nested/new");
    service.deliverReply(handle.window_id, reply);
    requests.takeReplies(&app);
    try testing.expect(!app.chooser_completion.complete);
    try testing.expectEqual(@as(usize, 0), app.chooser_completion.results.len);
    try testing.expect(popup.layout(&app) == null);

    app.handleKey(c.XKB_KEY_Down, "");
    try testing.expect(app.chooser_completion.remote_pending);
    try testing.expectEqual(@as(@TypeOf(app.focus), .filename), app.focus);

    // A registered service window cannot close while a command remains
    // queued; explicitly retire this second request before teardown.
    var second = service.tryReceiveCommand() orelse return error.NoCompletionRequest;
    defer second.command.deinitPayload();
    service.failReply(handle.window_id, second.command.submit_tag);
    requests.takeReplies(&app);
}

test "off-directory scan ignores hidden entries and applies filters to files only" {
    const ops = @import("ops.zig");
    var buffer: [256]u8 = undefined;
    const root = try @import("io_coordinator_test_support.zig").makeTempDir(&buffer);
    defer ops.deleteRecursive(testing.allocator, root) catch {};
    try ops.createFolder(testing.allocator, root, "Visible");
    try ops.createFile(testing.allocator, root, "report.txt");
    try ops.createFile(testing.allocator, root, "picture.png");
    try ops.createFile(testing.allocator, root, ".secret.txt");

    const io_completion = @import("io_chooser_completion.zig");
    var scan = try io_completion.scan(testing.allocator, testing.io, .{
        .directory = root,
        .basename = "",
        .locale = "C",
        .filter = .{ .name = "Text", .rules = &.{.{ .kind = 0, .value = "*.txt" }} },
        .limit = 4096,
    });
    defer scan.deinit();

    try testing.expectEqual(@as(usize, 2), scan.results.len);
    var saw_directory = false;
    var saw_text = false;
    for (scan.results.slice()) |result| {
        if (std.mem.eql(u8, result.candidate.name, "Visible")) saw_directory = result.candidate.is_dir;
        if (std.mem.eql(u8, result.candidate.name, "report.txt")) saw_text = !result.candidate.is_dir;
    }
    try testing.expect(saw_directory and saw_text);
}

test "explicit chooser paths preserve symlink traversal before dot dot" {
    const ops = @import("ops.zig");
    const libc = @import("c");
    var buffer: [256]u8 = undefined;
    const root = try @import("io_coordinator_test_support.zig").makeTempDir(&buffer);
    defer ops.deleteRecursive(testing.allocator, root) catch {};

    try ops.createFolder(testing.allocator, root, "Real");
    const real = try std.fs.path.join(testing.allocator, &.{ root, "Real" });
    defer testing.allocator.free(real);
    try ops.createFolder(testing.allocator, real, "Nested");
    const target = try std.fs.path.join(testing.allocator, &.{ real, "Nested" });
    defer testing.allocator.free(target);
    try ops.createFile(testing.allocator, real, "report.txt");
    try ops.createFile(testing.allocator, root, "report.txt");
    const alias = try std.fs.path.join(testing.allocator, &.{ root, "Alias" });
    defer testing.allocator.free(alias);
    const target_z = try testing.allocator.dupeSentinel(u8, target, 0);
    defer testing.allocator.free(target_z);
    const alias_z = try testing.allocator.dupeSentinel(u8, alias, 0);
    defer testing.allocator.free(alias_z);
    try testing.expectEqual(@as(c_int, 0), libc.symlink(target_z.ptr, alias_z.ptr));

    const typed = try std.fmt.allocPrint(testing.allocator, "{s}/Alias/../report.txt", .{root});
    defer testing.allocator.free(typed);
    const request: operations.Request = .{ .chooser = .{
        .mode = .open,
        .parent = root,
        .named = typed,
        .resolve_path = true,
    } };
    const reply = operations.execute(testing.allocator, testing.io, 42, &request) orelse return error.NoChooserReply;
    defer reply.destroy();
    try testing.expectEqual(operations.ChooserVerdict.accept, reply.data.chooser.verdict);
    try testing.expectEqual(@as(usize, 1), reply.data.chooser.paths.len);
    const expected = try std.fs.path.join(testing.allocator, &.{ real, "report.txt" });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, reply.data.chooser.paths[0]);
}

test "path completion re-arms after navigation and filter changes" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{ .mode = .save, .filters = &.{
        .{ .name = "Text", .rules = &.{.{ .kind = 0, .value = "*.txt" }} },
        .{ .name = "All", .rules = &.{.{ .kind = 0, .value = "*" }} },
    } }, &.{"report.txt"});

    app.pasteText("rep");
    popup.sync(&app);
    try testing.expect(app.chooser_completion.complete);

    app.navigation_count +%= 1;
    popup.sync(&app);
    try testing.expect(app.chooser_completion.requested);
    try testing.expect(app.chooser_completion.complete);

    app.chooser.?.filter_index = 1;
    popup.sync(&app);
    try testing.expect(app.chooser_completion.requested);
    try testing.expect(app.chooser_completion.complete);
    try testing.expectEqualStrings("report.txt", app.chooser_completion.results.items[0].candidate.name);
}

test "multiple Open popup highlights without committing and completes only the active token" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{ .mode = .open, .multiple = true }, &.{ "alpha.txt", "alpine.txt", "beta.txt" });
    app.pasteText("beta.txt al");
    popup.sync(&app);
    try testing.expect(popup.layout(&app) != null);
    try testing.expectEqual(@as(usize, 1), app.chooser_selection.paths.items.len);
    app.handleKey(c.XKB_KEY_Down, "");
    try testing.expectEqual(@as(usize, 1), app.chooser_selection.paths.items.len);
    app.handleKey(c.XKB_KEY_Tab, "");
    try testing.expectEqualStrings("beta.txt alpine.txt ", app.filename.text.items);
    try testing.expectEqual(@as(usize, 2), app.chooser_selection.paths.items.len);
    try testing.expectEqual(.filename, app.focus);

    try app.filename.set(app.allocator, "al beta.txt");
    app.filename.move(2, false);
    popup.sync(&app);
    try testing.expect(popup.layout(&app) != null);
    app.handleKey(c.XKB_KEY_Tab, "");
    try testing.expectEqualStrings("alpha.txt beta.txt", app.filename.text.items);
    try testing.expect(app.chooser_selection.contains("/tmp/alpha.txt"));
    try testing.expect(app.chooser_selection.contains("/tmp/beta.txt"));
}

test "multiple Open Ctrl and Shift selection stays in sync with the filename" {
    var app = try support.testApp();
    defer app.deinit();
    try setup(&app, .{ .mode = .open, .multiple = true }, &.{ "alpha.txt", "beta.txt", "gamma.txt" });
    app.rebuildView();
    app.focus = .file_view;
    app.selectIndex(0);
    try testing.expectEqualStrings("alpha.txt", app.filename.text.items);
    app.shift = true;
    app.selectIndex(2);
    app.shift = false;
    try testing.expectEqualStrings("alpha.txt beta.txt gamma.txt", app.filename.text.items);

    const y: f64 = @floatFromInt(app.viewTop() + app.itemInset() + app.rowHeight() + @divTrunc(app.rowHeight(), 2));
    const x: f64 = @floatFromInt(app.sidebarWidth() + app.itemLeftInset() + 70);
    try testing.expectEqual(@as(?usize, 1), app.itemAt(x, y));
    app.ctrl = true;
    app.handleMotion(x, y);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    app.ctrl = false;
    try testing.expectEqualStrings("alpha.txt gamma.txt", app.filename.text.items);
    try testing.expect(!app.items.items[1].selected);
}
