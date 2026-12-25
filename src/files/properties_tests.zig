const std = @import("std");
const builtin = @import("builtin");
const c = @import("c_gfx");
const app_tests = @import("app_tests.zig");
const dirsize = @import("dirsize.zig");
const io_requests = @import("io_requests.zig");
const ops = @import("ops.zig");
const properties = @import("properties.zig");
const fixtures = @import("../files_tests.zig");
const allocator = std.testing.allocator;

fn path(a: std.mem.Allocator, root: []const u8, name: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root, name }, 0);
}

fn info(file: [:0]const u8) !c.struct_stat {
    var st: c.struct_stat = undefined;
    if (c.lstat(file, &st) != 0) return error.StatFailed;
    return st;
}

fn blocks(files: []const [:0]const u8) !i64 {
    var total: i64 = 0;
    for (files) |file| total += @as(i64, @intCast((try info(file)).st_blocks)) * 512;
    return total;
}

fn waitForSize(job: *dirsize.Job) !void {
    for (0..5000) |_| {
        if (job.isDone()) return;
        _ = c.usleep(1000);
    }
    return error.SizeTimedOut;
}

fn measure(pool: *dirsize.Pool, files: []const []const u8) !properties.State.Totals {
    var state = try properties.State.initSelection(allocator, files);
    defer state.deinit();
    state.sizes = try pool.startSelection(files);
    try waitForSize(state.sizes.?);
    return state.totals();
}

test "Properties keeps single-item fields and snapshots the valid group in listing order" {
    var storage: [256]u8 = undefined;
    const root = try fixtures.makeTestDir(&storage);
    defer ops.deleteRecursive(allocator, root) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try path(a, root, "first");
    const second = try path(a, root, "second");
    const excluded = try path(a, root, "excluded");
    try fixtures.writeTestFile(first, "first");
    try fixtures.writeTestFile(second, "second");
    try fixtures.writeTestFile(excluded, "excluded");

    var app = try app_tests.testApp();
    defer app.deinit();
    try app_tests.testItems(&app, 5);
    const items = app.items.items;
    for (items[1..4]) |*item| item.path = excluded;
    items[0].path = second;
    items[1].missing = true;
    items[2].transfer_ghost = true;
    items[3].transfer_stub = true;
    items[4].path = first;
    app.openSelectedProperties();
    try std.testing.expect(app.dialog == null);

    for (items) |*item| item.selected = true;
    items[4].selected = false;
    app.openSelectedProperties();
    var state = &app.dialog.?.properties.?;
    try std.testing.expectEqualStrings(second, state.path);
    const placed = state.geometry(800, 600);
    try std.testing.expectEqual(properties.Target.close, state.hit(800, 600, placed.box.x + placed.close.x + 1, placed.box.y + placed.close.y + 1));
    try std.testing.expectEqual(properties.Target.open, state.hit(800, 600, placed.box.x + placed.open.x + 1, placed.box.y + placed.open.y + 1));
    const cell = placed.permission(4);
    try std.testing.expectEqual(properties.Target{ .permission = 4 }, state.hit(800, 600, placed.box.x + cell.x + 1, placed.box.y + cell.y + 1));
    try std.testing.expectEqual(properties.Target.none, state.hit(800, 600, 2, 2));
    try std.testing.expectEqual(@as(usize, 0), state.selection.len);
    try std.testing.expectEqual(@as(i64, 6), state.totals().bytes);
    var created_buf: [128]u8 = undefined;
    var modified_buf: [128]u8 = undefined;
    const fields = state.metadataValues(&created_buf, &modified_buf);
    for (fields) |value| try std.testing.expect(value.len != 0);
    try std.testing.expectEqualStrings(root, fields[2]);
    try std.testing.expectEqual(.none, std.meta.activeTag(state.key(c.XKB_KEY_Tab, false, 800, 600)));
    try std.testing.expectEqual(.open, std.meta.activeTag(state.key(c.XKB_KEY_Return, false, 800, 600)));
    try std.testing.expectEqual(@as(usize, 4), state.click(800, 600, placed.box.x + cell.x + 1, placed.box.y + cell.y + 1).permission);
    try std.testing.expectEqual(properties.Target{ .permission = 4 }, state.focus);
    app.closeDialog();

    items[4].selected = true;
    app.history.archive_len = 1;
    app.openSelectedProperties();
    try std.testing.expect(app.dialog == null);
    app.history.archive_len = 0;
    app.openSelectedProperties();
    state = &app.dialog.?.properties.?;
    try std.testing.expectEqual(@as(usize, 2), state.selection.len);
    const grouped = state.geometry(800, 600);
    try std.testing.expectEqual(properties.Target.none, state.hit(800, 600, grouped.box.x + grouped.open.x + 1, grouped.box.y + grouped.open.y + 1));
    try std.testing.expectEqualStrings(second, state.selection[0].target.path);
    try std.testing.expectEqualStrings(first, state.selection[1].target.path);
    try std.testing.expect(state.selection[0].target.path.ptr != second.ptr);
    for (state.metadataValues(&created_buf, &modified_buf)) |value| try std.testing.expectEqualStrings("", value);
    _ = state.key(c.XKB_KEY_Tab, false, 800, 600);
    try std.testing.expectEqual(@as(usize, 0), state.key(c.XKB_KEY_space, false, 800, 600).permission);
    for (0..6) |_| _ = state.key(c.XKB_KEY_Tab, false, 800, 600);
    try std.testing.expectEqual(@as(usize, 2), state.key(c.XKB_KEY_space, false, 800, 600).permission);
    const job = state.sizes.?;
    job.ref();
    defer job.unref();
    app.closeDialog();
    try std.testing.expect(job.canceled.load(.acquire));
    try waitForSize(job);

    app.trash_dir = try allocator.dupe(u8, root);
    try app.history.navigate(root);
    app.openSelectedProperties();
    state = &app.dialog.?.properties.?;
    try std.testing.expect(!state.permissions_allowed);
    _ = state.key(c.XKB_KEY_Tab, false, 800, 600);
    try std.testing.expectEqual(properties.Target.close, state.focus);
}

test "Properties adds multiple roots, sparse and empty files without following links" {
    var storage: [256]u8 = undefined;
    const root = try fixtures.makeTestDir(&storage);
    defer ops.deleteRecursive(allocator, root) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sparse = try path(a, root, "sparse");
    const empty = try path(a, root, "empty");
    const one = try path(a, root, "one");
    const two = try path(a, root, "two");
    const nested = try path(a, one, "nested");
    const data = try path(a, nested, "data");
    const copy_name = try path(a, two, "sparse-hardlink");
    const link = try path(a, one, "link");
    try std.testing.expectEqual(0, c.mkdir(one, 0o700));
    try std.testing.expectEqual(0, c.mkdir(two, 0o700));
    try std.testing.expectEqual(0, c.mkdir(nested, 0o700));
    try fixtures.writeTestFile(sparse, "data");
    const fd = c.open(sparse, c.O_WRONLY | c.O_CLOEXEC);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const sparse_size = 1024 * 1024;
    try std.testing.expectEqual(0, c.ftruncate(fd, sparse_size));
    try fixtures.writeTestFile(empty, "");
    try fixtures.writeTestFile(data, "abc");
    try std.testing.expectEqual(0, c.link(sparse, copy_name));
    try std.testing.expectEqual(0, c.symlink(two, link));
    const pool = try dirsize.Pool.init(allocator);
    defer pool.deinit();

    const files = try measure(pool, &.{ sparse, empty });
    try std.testing.expectEqual(.exact, files.state);
    try std.testing.expectEqual(@as(usize, 2), files.files);
    try std.testing.expectEqual(@as(usize, 0), files.dirs);
    try std.testing.expectEqual(@as(i64, sparse_size), files.bytes);
    try std.testing.expectEqual(try blocks(&.{ sparse, empty }), files.allocated);
    try std.testing.expect(files.allocated < files.bytes);

    const dirs = try measure(pool, &.{ one, two });
    try std.testing.expectEqual(.exact, dirs.state);
    try std.testing.expectEqual(@as(i64, sparse_size + 3), dirs.bytes);
    const directory_blocks = try blocks(&.{ one, two, nested, data, copy_name, link });
    try std.testing.expectEqual(directory_blocks, dirs.allocated);

    const mixed = try measure(pool, &.{ sparse, one, two, empty });
    try std.testing.expectEqual(.exact, mixed.state);
    try std.testing.expectEqual(@as(usize, 4), mixed.files);
    try std.testing.expectEqual(@as(usize, 1), mixed.dirs);
    try std.testing.expectEqual(@as(i64, 2 * sparse_size + 3), mixed.bytes);
    try std.testing.expectEqual(directory_blocks + try blocks(&.{empty}), mixed.allocated);
    const selected_link = try measure(pool, &.{ link, empty });
    try std.testing.expectEqual((try info(link)).st_size, selected_link.bytes);
    try std.testing.expectEqual(@as(usize, 1), selected_link.files);
}

test "Properties keeps the readable totals when a nested folder cannot be opened" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var storage: [256]u8 = undefined;
    const root = try fixtures.makeTestDir(&storage);
    defer ops.deleteRecursive(allocator, root) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try path(a, root, "folder");
    const closed = try path(a, folder, "closed");
    const hidden = try path(a, closed, "hidden");
    const file = try path(a, root, "known");
    try std.testing.expectEqual(0, c.mkdir(folder, 0o700));
    try std.testing.expectEqual(0, c.mkdir(closed, 0o700));
    try fixtures.writeTestFile(hidden, "more data");
    try fixtures.writeTestFile(file, "known");
    try std.testing.expectEqual(0, c.chmod(closed, 0));
    defer _ = c.chmod(closed, 0o700);
    const pool = try dirsize.Pool.init(allocator);
    defer pool.deinit();
    const totals = try measure(pool, &.{ folder, file });
    try std.testing.expectEqual(.partial, totals.state);
    try std.testing.expectEqual(@as(i64, 5), totals.bytes);
}

fn change(items: []properties.Selected, enabled: bool) !usize {
    const targets = try allocator.alloc(properties.PermissionTarget, items.len);
    defer allocator.free(targets);
    for (targets, items) |*target, item| target.* = item.target;
    var owned = try io_requests.create(allocator, .{ .change_permissions = .{ .targets = targets, .bit = 2, .enabled = enabled } });
    defer owned.deinit();
    const reply = io_requests.execute(allocator, std.testing.io, 1, &owned.request) orelse return error.NoReply;
    defer reply.destroy();
    var failures: usize = 0;
    for (items, try reply.data.permissions) |*item, result| {
        item.mode = result.mode;
        failures += @intFromBool(result.failure != null);
    }
    return failures;
}

test "Properties permission batches unify the target bit and preserve special bits" {
    var storage: [256]u8 = undefined;
    const root = try fixtures.makeTestDir(&storage);
    defer ops.deleteRecursive(allocator, root) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try path(a, root, "first");
    const second = try path(a, root, "second");
    try fixtures.writeTestFile(first, "first");
    try fixtures.writeTestFile(second, "second");
    // Nix's build sandbox refuses the setuid and setgid bits.
    if (c.chmod(first, 0o7640) != 0 and std.c._errno().* == @backingInt(std.posix.E.PERM)) return error.SkipZigTest;
    try std.testing.expectEqual(@as(c.mode_t, 0o7640), (try info(first)).st_mode & 0o7777);
    try std.testing.expectEqual(0, c.chmod(second, 0o740));
    var state = try properties.State.initSelection(allocator, &.{ first, second });
    defer state.deinit();
    var mode_buf: [8]u8 = undefined;
    try std.testing.expectEqual(.on, state.permissionState(0));
    try std.testing.expectEqual(.off, state.permissionState(5));
    try std.testing.expectEqual(.mixed, state.permissionState(2));
    try std.testing.expectEqualStrings("??40", state.modeText(&mode_buf));

    try std.testing.expectEqual(@as(usize, 0), try change(state.selection, true));
    try std.testing.expectEqual(.on, state.permissionState(2));
    try std.testing.expectEqualStrings("?740", state.modeText(&mode_buf));
    try std.testing.expectEqual(@as(c.mode_t, 0o7740), (try info(first)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, 0o740), (try info(second)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(usize, 0), try change(state.selection, false));
    try std.testing.expectEqual(.off, state.permissionState(2));
    try std.testing.expectEqual(@as(c.mode_t, 0o7640), (try info(first)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, 0o640), (try info(second)).st_mode & 0o7777);

    const link = try path(a, root, "link");
    const gone = try path(a, root, "gone");
    try std.testing.expectEqual(0, c.symlink(second, link));
    try fixtures.writeTestFile(gone, "gone");
    var partial = try properties.State.initSelection(allocator, &.{ gone, link, first });
    defer partial.deinit();
    try std.testing.expectEqual(0, c.unlink(gone));
    try std.testing.expectEqual(@as(usize, 2), try change(partial.selection, true));
    try std.testing.expectEqual(.mixed, partial.permissionState(2));
    try std.testing.expectEqual(@as(c.mode_t, 0o7740), (try info(first)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, 0o640), (try info(second)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, c.S_IFLNK), (try info(link)).st_mode & c.S_IFMT);
}

test "Properties permission edit reports a non-owner without changing the mode" {
    if (builtin.os.tag != .linux or c.geteuid() == 0) return error.SkipZigTest;
    // Linux exposes this kernel-owned, non-mutable file even in a test sandbox.
    var state = properties.State.init(allocator, "/proc/version", null) catch return error.SkipZigTest;
    defer state.deinit();
    if (state.stat.st_uid == c.geteuid()) return error.SkipZigTest;
    const result = properties.changePermission(state.singleTarget(), state.fd, 2, true);
    try std.testing.expectEqual(@as(?anyerror, error.NotOwner), result.failure);
    try std.testing.expectEqual(@as(?c.mode_t, state.stat.st_mode), result.mode);
    try std.testing.expect(!result.changed);
}

test "Properties rejects replacement files and symlinks but retains pinned inode identity" {
    var storage: [256]u8 = undefined;
    const root = try fixtures.makeTestDir(&storage);
    defer ops.deleteRecursive(allocator, root) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = try path(a, root, "original");
    const moved = try path(a, root, "moved");
    const unrelated = try path(a, root, "unrelated");
    try fixtures.writeTestFile(original, "original");
    try fixtures.writeTestFile(unrelated, "unrelated");
    try std.testing.expectEqual(0, c.chmod(original, 0o600));
    try std.testing.expectEqual(0, c.chmod(unrelated, 0o600));
    var state = try properties.State.init(allocator, original, null);
    defer state.deinit();
    const target = state.singleTarget();
    try std.testing.expectEqual(0, c.rename(original, moved));
    try fixtures.writeTestFile(original, "replacement");
    try std.testing.expectEqual(0, c.chmod(original, 0o600));

    const replaced = properties.changePermission(target, null, 2, true);
    try std.testing.expectEqual(@as(?anyerror, error.Replaced), replaced.failure);
    try std.testing.expect(!replaced.changed);
    try std.testing.expectEqual(@as(c.mode_t, 0o600), (try info(original)).st_mode & 0o7777);

    const pinned = properties.changePermission(target, state.fd, 2, true);
    try std.testing.expectEqual(@as(?anyerror, null), pinned.failure);
    try std.testing.expect(pinned.changed);
    try std.testing.expectEqual(@as(c.mode_t, 0o700), (try info(moved)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, 0o600), (try info(original)).st_mode & 0o7777);

    try std.testing.expectEqual(0, c.unlink(original));
    try std.testing.expectEqual(0, c.symlink(unrelated, original));
    const substituted = properties.changePermission(target, null, 2, true);
    try std.testing.expectEqual(@as(?anyerror, error.Replaced), substituted.failure);
    try std.testing.expect(!substituted.changed);
    try std.testing.expectEqual(@as(c.mode_t, 0o600), (try info(unrelated)).st_mode & 0o7777);
    try std.testing.expectEqual(@as(c.mode_t, c.S_IFLNK), (try info(original)).st_mode & c.S_IFMT);
}

test "Properties shared scanner cancels on close and isolates reopened totals" {
    var storage: [256]u8 = undefined;
    const root = try fixtures.makeTestDir(&storage);
    defer ops.deleteRecursive(allocator, root) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try path(a, root, "first");
    const second = try path(a, root, "second");
    const nested = try path(a, second, "nested");
    const old_file = try path(a, first, "old");
    const new_file = try path(a, nested, "new");
    try std.testing.expectEqual(0, c.mkdir(first, 0o700));
    try std.testing.expectEqual(0, c.mkdir(second, 0o700));
    try std.testing.expectEqual(0, c.mkdir(nested, 0o700));
    try fixtures.writeTestFile(old_file, "old");
    try fixtures.writeTestFile(new_file, "new payload");
    const pool = try dirsize.Pool.init(allocator);
    defer pool.deinit();

    const old_job = blk: {
        var state = try properties.State.init(allocator, first, null);
        defer state.deinit();
        state.startSizes(pool);
        const job = state.sizes orelse return error.MissingSizeJob;
        job.ref();
        break :blk job;
    };
    defer old_job.unref();
    try std.testing.expect(old_job.canceled.load(.acquire));

    var reopened = try properties.State.init(allocator, second, null);
    defer reopened.deinit();
    reopened.startSizes(pool);
    const current = reopened.sizes orelse return error.MissingSizeJob;
    try std.testing.expect(current != old_job);
    reopened.startSizes(pool);
    try std.testing.expect(reopened.sizes.? == current);
    try waitForSize(old_job);
    try waitForSize(current);
    const totals = reopened.totals();
    try std.testing.expectEqual(.exact, totals.state);
    try std.testing.expectEqual(@as(i64, 11), totals.bytes);
    try std.testing.expectEqual(try blocks(&.{ second, nested, new_file }), totals.allocated);
    try std.testing.expectEqual(@as(usize, 1), totals.files);
    try std.testing.expect(reopened.pollSizes());
    try std.testing.expect(!reopened.pollSizes());
    try std.testing.expect(!reopened.sizesRunning());
}
