// QA-only fragment: append to app_search.zig in a disposable candidate worktree.
// Uses the existing module's private cleanup and consistency helpers.
test "QA live search projection retains surviving selection across removal and replay" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session = try service.createSession();
    var lease = try service.begin(session);
    defer lease.release();

    var app = App{
        .allocator = allocator,
        .io = std.testing.io,
        .environ = undefined,
        .theme_cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/root" },
        .home_dir = "/root",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .search_session_id = session,
        .recursive_generation = lease.generation,
        .recursive_search_active = true,
        .recursive_root = try allocator.dupe(u8, "/root"),
        .recursive_query = try allocator.dupe(u8, "needle"),
    };
    defer app.items_arena.deinit();
    defer app.items.deinit(app.listingAllocator());
    defer clearResults(&app);
    defer clearIdentity(&app);
    defer app.search.text.deinit(allocator);
    try app.search.text.appendSlice(allocator, "needle");

    const Feed = struct {
        fn add(target: *App, retained: @import("search_sessions.zig").SessionLease, dir: []const u8, name: []const u8, inode: u64) !void {
            var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = target.allocator };
            const path = try allocator.dupeSentinel(u8, dir, 0);
            errdefer allocator.free(path);
            const owned_name = try allocator.dupe(u8, name);
            errdefer allocator.free(owned_name);
            try batch.entries.append(allocator, .{
                .name = owned_name,
                .kind = .other,
                .metadata = .{ .device_id = 1, .inode_id = inode, .mode = 0o100644 },
            });
            acceptResult(target, .{
                .allocator = allocator,
                .lease = retained.retain(),
                .batch = batch,
                .directory_path = path,
                .directory_device_id = 1,
                .directory_inode_id = inode + 100,
                .directory_identity_valid = true,
                .complete = true,
            });
        }

        fn expectPaths(target: *const App, expected: []const []const u8) !void {
            try std.testing.expectEqual(expected.len, target.items.items.len);
            for (expected) |path| {
                var count: usize = 0;
                for (target.items.items) |row| {
                    if (std.mem.eql(u8, row.path, path)) count += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), count);
            }
            try std.testing.expect(resultIndexConsistent(target));
            try std.testing.expect(!target.recursive_search_failed);
        }
    };

    const other_session = try service.createSession();
    var other_lease = try service.begin(other_session);
    defer other_lease.release();
    try Feed.add(&app, other_lease, "/root", "needle-foreign.txt", 99);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);

    try Feed.add(&app, lease, "/root/alpha", "needle-one.txt", 1);
    try Feed.add(&app, lease, "/root/alphabet", "needle-two.txt", 2);
    try Feed.add(&app, lease, "/root", "needle-root.txt", 3);
    app.rebuildView();
    try Feed.expectPaths(&app, &.{ "/root/alpha/needle-one.txt", "/root/alphabet/needle-two.txt", "/root/needle-root.txt" });
    for (app.items.items, 0..) |*row, i| {
        if (std.mem.eql(u8, row.path, "/root/alphabet/needle-two.txt")) {
            row.selected = true;
            app.focused_index = i;
            app.selection_anchor = i;
        }
    }

    try std.testing.expectEqual(@as(usize, 1), pruneConfirmedRemoval(&app, "/root/alpha", true));
    app.rebuildView();
    try Feed.expectPaths(&app, &.{ "/root/alphabet/needle-two.txt", "/root/needle-root.txt" });
    for (app.items.items) |row| {
        try std.testing.expectEqual(std.mem.eql(u8, row.path, "/root/alphabet/needle-two.txt"), row.selected);
    }

    for (0..2) |_| try Feed.add(&app, lease, "/root/renamed", "needle-one.txt", 1);
    app.rebuildView();
    try Feed.expectPaths(&app, &.{ "/root/renamed/needle-one.txt", "/root/alphabet/needle-two.txt", "/root/needle-root.txt" });
    for (app.items.items) |row| {
        try std.testing.expectEqual(std.mem.eql(u8, row.path, "/root/alphabet/needle-two.txt"), row.selected);
    }

    // Independent cursor control: remove before, at and after the next
    // pending position. No validation worker is needed for compaction.
    try Feed.add(&app, lease, "/root", "needle-extra.txt", 7);
    try Feed.add(&app, lease, "/root", "needle-last.txt", 8);
    try std.testing.expectEqual(@as(usize, 5), app.recursive_results.items.len);
    app.mutation_reconcile_cursor = 2;
    const after = try allocator.dupe(u8, app.recursive_results.items[4].path);
    defer allocator.free(after);
    try std.testing.expectEqual(@as(usize, 1), pruneConfirmedRemoval(&app, after, false));
    try std.testing.expectEqual(@as(usize, 2), app.mutation_reconcile_cursor);
    const at = try allocator.dupe(u8, app.recursive_results.items[2].path);
    defer allocator.free(at);
    try std.testing.expectEqual(@as(usize, 1), pruneConfirmedRemoval(&app, at, false));
    try std.testing.expectEqual(@as(usize, 2), app.mutation_reconcile_cursor);
    const pending = try allocator.dupe(u8, app.recursive_results.items[2].path);
    defer allocator.free(pending);
    const before = try allocator.dupe(u8, app.recursive_results.items[0].path);
    defer allocator.free(before);
    try std.testing.expectEqual(@as(usize, 1), pruneConfirmedRemoval(&app, before, false));
    try std.testing.expectEqual(@as(usize, 1), app.mutation_reconcile_cursor);
    try std.testing.expectEqualStrings(pending, app.recursive_results.items[1].path);
    try std.testing.expect(resultIndexConsistent(&app));

    // Simulate the application-side generation transition; the actual query
    // dispatch and cancellation path requires a separate integration test.
    var next = try service.begin(session);
    defer next.release();
    clearResults(&app);
    app.recursive_generation = next.generation;
    allocator.free(app.recursive_query.?);
    app.recursive_query = null;
    app.recursive_query = try allocator.dupe(u8, "other");
    app.search.text.clearRetainingCapacity();
    try app.search.text.appendSlice(allocator, "other");
    try Feed.add(&app, lease, "/root", "other-stale.txt", 4);
    try Feed.add(&app, next, "/root", "needle-nonmatch.txt", 5);
    try Feed.add(&app, next, "/root", "other-current.txt", 6);
    app.rebuildView();
    try Feed.expectPaths(&app, &.{"/root/other-current.txt"});
    try std.testing.expect(!app.items.items[0].selected);
}
