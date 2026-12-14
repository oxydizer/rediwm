//! Git apart from the listing: the worker publishes a folder before its Git
//! scan, a rescan keeps the window's Git result, a scan that is cancelled or
//! runs out of time never says "not a repository", and the window merges a
//! result for the folder on screen and drops any other.

const std = @import("std");
const c = @import("c_gfx");
const git = @import("git.zig");
const worker_mod = @import("worker.zig");
const app_listing = @import("app_listing.zig");
const testApp = @import("app_tests.zig").testApp;

const mem = std.testing.allocator;
const io = std.testing.io;

/// A repository under /tmp with a committed `a.txt`, then `a.txt` changed
/// and `gone.txt` deleted.
const Repo = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn make() !Repo {
        var r: Repo = .{};
        const template = "/tmp/rediwm-files-git-thread-XXXXXX";
        @memcpy(r.buf[0..template.len], template);
        r.buf[template.len] = 0;
        if (c.mkdtemp(@ptrCast(&r.buf)) == null) return error.SkipZigTest;
        r.len = template.len;
        try r.sh("git init -q -b main && git -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false commit -q --allow-empty -m i && " ++
            "echo a > a.txt && echo g > gone.txt && git add . && git -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false commit -q -m files && " ++
            "echo b >> a.txt && rm gone.txt");
        return r;
    }
    fn path(self: *const Repo) []const u8 {
        return self.buf[0..self.len];
    }
    fn deinit(self: *Repo) void {
        std.Io.Dir.cwd().deleteTree(io, self.path()) catch {};
    }
    fn sh(self: *const Repo, script: []const u8) !void {
        var env = try std.testing.environ.createMap(mem);
        defer env.deinit();
        const result = std.process.run(mem, io, .{ .argv = &.{ "sh", "-c", script }, .cwd = .{ .path = self.path() }, .environ_map = &env }) catch return error.SkipZigTest;
        mem.free(result.stdout);
        mem.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.SkipZigTest;
    }
};

fn waitSnapshot(w: *worker_mod.Worker) !*worker_mod.Snapshot {
    for (0..200) |_| {
        if (w.takeSnapshot()) |s| return s;
        _ = c.usleep(20_000);
    }
    return error.NoSnapshot;
}

fn waitGit(w: *worker_mod.Worker) !*worker_mod.GitResult {
    for (0..400) |_| {
        if (w.takeGit()) |g| return g;
        _ = c.usleep(20_000);
    }
    return error.NoGitResult;
}

test "a repository's listing comes first, with a provisional Git result, and the scan follows" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    var repo = try Repo.make();
    defer repo.deinit();
    const w = try worker_mod.Worker.init(std.heap.c_allocator, io, std.testing.environ, repo.path());
    defer w.deinit();

    const listing = try waitSnapshot(w);
    defer listing.destroy();
    // The provisional result names the root found by `.git`, with nothing
    // from Git yet, so the window keeps its Git layout meanwhile.
    const first = listing.git orelse return error.NoProvisionalResult;
    try std.testing.expectEqual(worker_mod.GitState.loading, first.state);
    try std.testing.expectEqualStrings(repo.path(), first.repository.?.root);
    try std.testing.expectEqual(@as(usize, 0), first.repository.?.changes.len);

    const result = try waitGit(w);
    defer result.destroy();
    try std.testing.expectEqual(worker_mod.GitState.repository, result.state);
    try std.testing.expectEqualStrings("main", result.repository.?.branch);
    try std.testing.expectEqual(git.Status.modified, result.repository.?.status("a.txt"));
    try std.testing.expectEqual(@as(usize, 1), result.missing.len);
    try std.testing.expectEqualStrings("gone.txt", result.missing[0].name);
    try std.testing.expect(result.missing[0].name_key != null);

    // A rescan of the same folder carries no Git result: the window keeps
    // the one it has until the next scan answers. (A scan from before the
    // change may still land first.)
    try repo.sh("echo c > new.txt");
    const rescan = try waitSnapshot(w);
    defer rescan.destroy();
    try std.testing.expect(rescan.git == null);
    for (0..10) |_| {
        const again = try waitGit(w);
        defer again.destroy();
        if (again.repository.?.status("new.txt") == .untracked) break;
    } else return error.NewFileNotSeen;
}

test "an empty parent .git never starts a Git scan" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;

    var template = "/tmp/rediwm-files-empty-parent-XXXXXX".*;
    const made = c.mkdtemp(&template) orelse return error.SkipZigTest;
    const root = std.mem.span(made);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    try dir.createDirPath(io, ".git");
    try dir.createDirPath(io, "plain");

    const child = try std.fmt.allocPrint(mem, "{s}/plain", .{root});
    defer mem.free(child);
    const w = try worker_mod.Worker.init(std.heap.c_allocator, io, std.testing.environ, child);
    defer w.deinit();

    const listing = try waitSnapshot(w);
    defer listing.destroy();
    try std.testing.expectEqual(worker_mod.GitState.none, listing.git.?.state);
    _ = c.usleep(200_000);
    try std.testing.expect(w.takeGit() == null);
}

test "an ordinary folder gets its Git answer with the listing, and no scan" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    const template = "/tmp/rediwm-files-no-git-XXXXXX";
    @memcpy(buf[0..template.len], template);
    buf[template.len] = 0;
    if (c.mkdtemp(@ptrCast(&buf)) == null) return error.SkipZigTest;
    const dir = buf[0..template.len];
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const w = try worker_mod.Worker.init(std.heap.c_allocator, io, std.testing.environ, dir);
    defer w.deinit();
    const listing = try waitSnapshot(w);
    defer listing.destroy();
    try std.testing.expectEqual(worker_mod.GitState.none, listing.git.?.state);
    _ = c.usleep(200_000);
    try std.testing.expect(w.takeGit() == null);
}

test "a cancelled or late scan is never taken for a folder outside Git" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    var repo = try Repo.make();
    defer repo.deinit();
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const always = struct {
        fn yes(_: *anyopaque) bool {
            return true;
        }
    }.yes;
    var context: u8 = 0;
    try std.testing.expectError(error.Cancelled, git.detectWithin(arena.allocator(), io, std.testing.environ, repo.path(), &.{ .context = &context, .cancelled = always }));
    // Out of time: `unavailable`, so nothing offers to create a repository.
    const late = try git.detectWithin(arena.allocator(), io, std.testing.environ, repo.path(), &.{ .deadline_ms = git.nowMs() - 1 });
    try std.testing.expectEqual(git.Found{ .unavailable = .slow }, late);
}

test "an unavailable repository says why" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    var repo = try Repo.make();
    defer repo.deinit();
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const a = arena.allocator();

    // Owned by someone else: Git itself refuses it. Needs root to set up.
    const z = try a.dupeSentinel(u8, repo.path(), 0);
    if (c.chown(z, 65534, 65534) == 0) {
        try std.testing.expectEqual(git.Found{ .unavailable = .ownership }, git.detect(a, io, std.testing.environ, repo.path()));
        _ = c.chown(z, c.getuid(), c.getgid());
    }

    // Its own configuration names a program.
    try repo.sh("git config filter.x.clean cat");
    try std.testing.expectEqual(git.Found{ .unavailable = .untrusted }, git.detect(a, io, std.testing.environ, repo.path()));
}

test "an unavailable repository's card names it and the reason, and offers nothing else" {
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = app.history.current, .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = app.history.current, .state = .unavailable, .unavailable = .untrusted, .root = "/repo" };
    app.git_result = &result;
    defer app.git_result = null;
    app.list_view = true;
    app.git_view = true;

    const sidebar = @import("app_git_sidebar.zig");
    try std.testing.expect(sidebar.gitCardShown(&app));
    try std.testing.expect(app.foundRepository() == null);
    try std.testing.expect(app.repository() == null);
    try std.testing.expectEqual(@as(usize, 2), app.gitRowCount());
    try std.testing.expectEqual(sidebar.GitRow.reason, sidebar.gitRowKind(&app, 1));
    // Clicking the reason explains it in the status bar.
    app.openGitRow(1);
    try std.testing.expectEqualStrings(git.Unavailable.untrusted.explanation(), app.status_notice.?);
    // No New Branch, and no offer to create a repository inside it.
    app.openMenu(.new, 0, 0);
    for (app.menuLabels()) |label| try std.testing.expect(!std.mem.eql(u8, label, "New Branch…"));
    app.dismissMenu();
    try std.testing.expectEqual(.unavailable, app.gitState());
}

test "a provisional repository has its row and no blank branch" {
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = app.history.current, .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = app.history.current, .state = .loading, .repository = .{ .root = "/repo", .directory = "/repo/sub" } };
    app.git_result = &result;
    defer app.git_result = null;
    try std.testing.expectEqual(@as(usize, 1), app.gitRowCount());
    try std.testing.expectEqual(.repository, app.gitState());
}

test "the window merges a Git result for the folder on screen and drops others" {
    var app = try testApp();
    defer app.deinit();
    try app.history.navigate("/repo");
    var items = [_]worker_mod.Item{.{ .name = "a.txt", .path = "/repo/a.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 1, .mtime = 0, .icon_name = "" }};
    const snap = try std.heap.c_allocator.create(worker_mod.Snapshot);
    snap.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator), .request_id = app.active_request_id, .dir = "/repo", .items = &items };
    app_listing.applySnapshot(&app, snap);
    try std.testing.expect(app.git_result == null);

    // Another folder's result, or an earlier request's, is dropped.
    const other = try worker_mod.GitResult.create(app.active_request_id, "/elsewhere");
    app_listing.applyGit(&app, other);
    try std.testing.expect(app.git_result == null);
    const stale = try worker_mod.GitResult.create(app.active_request_id -% 1, "/repo");
    app_listing.applyGit(&app, stale);
    try std.testing.expect(app.git_result == null);

    // The folder's own: statuses join the listing by name, a deleted file is
    // a row, and one the listing has again is not listed twice.
    const result = try worker_mod.GitResult.create(app.active_request_id, "/repo");
    const a = result.arena.allocator();
    result.state = .repository;
    var repo: git.Repository = .{ .root = "/repo", .directory = "/repo", .branch = "main" };
    repo.changes = try a.dupe(git.Change, &.{ .{ .path = "a.txt", .status = .modified }, .{ .path = "gone.txt", .status = .deleted } });
    try repo.index(a);
    result.repository = repo;
    result.missing = try a.dupe(worker_mod.Item, &.{
        .{ .name = "gone.txt", .path = "/repo/gone.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "", .git_status = .deleted, .missing = true },
        .{ .name = "a.txt", .path = "/repo/a.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "", .git_status = .deleted, .missing = true },
    });
    app.list_view = true;
    app.git_view = true;
    // The whole folder, not just the changed files Git View starts with.
    app.changed_only = false;
    app_listing.applyGit(&app, result);
    try std.testing.expectEqual(result, app.git_result.?);
    try std.testing.expectEqual(@as(usize, 2), app.items.items.len);
    for (app.items.items) |item| {
        if (std.mem.eql(u8, item.name, "a.txt")) {
            try std.testing.expectEqual(git.Status.modified, item.git_status);
            try std.testing.expect(!item.missing);
        } else {
            try std.testing.expectEqualStrings("gone.txt", item.name);
            try std.testing.expect(item.missing);
        }
    }

    // A rescan of the folder keeps the result; entering another drops it.
    const rescan = try std.heap.c_allocator.create(worker_mod.Snapshot);
    rescan.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator), .request_id = app.active_request_id, .dir = "/repo", .items = &items };
    app_listing.applySnapshot(&app, rescan);
    try std.testing.expectEqual(result, app.git_result.?);
    // A snapshot for a directory not reached by navigation is ignored:
    // it must not evict the current folder's Git result.
    const next = try std.heap.c_allocator.create(worker_mod.Snapshot);
    next.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator), .request_id = app.active_request_id, .dir = "/other", .items = &.{} };
    app_listing.applySnapshot(&app, next);
    try std.testing.expectEqual(result, app.git_result.?);
    try std.testing.expectEqualStrings("/repo", app.snapshot.?.dir);
}

test "untracked line counts stop at their budget, statuses do not" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    var repo = try Repo.make();
    defer repo.deinit();
    const extra = git.untracked_budget.files + 5;
    var script_buf: [128]u8 = undefined;
    try repo.sh(try std.fmt.bufPrint(&script_buf, "mkdir many && i=0; while [ $i -lt {d} ]; do echo x > many/$i; i=$((i+1)); done", .{extra}));
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const found = git.detect(arena.allocator(), io, std.testing.environ, repo.path());
    var untracked: usize = 0;
    var counted: usize = 0;
    for (found.repository.changes) |change| {
        if (change.status != .untracked) continue;
        untracked += 1;
        if (change.lines != null) counted += 1;
    }
    try std.testing.expectEqual(extra, untracked);
    try std.testing.expectEqual(git.untracked_budget.files, counted);
}

test "while Git View waits for a folder's listing, nothing of File View shows" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    var app = try testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    app.list_view = true;
    app.git_view = true;
    app.loading = true;
    // Entered a folder: its listing has not arrived, and the window still
    // holds the last folder's (ordinary) Git result.
    var previous: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = "/elsewhere", .state = .none };
    app.git_result = &previous;
    defer app.git_result = null;
    try std.testing.expect(app.awaitingGitView());

    const pixelAt = struct {
        fn at(window: *@import("app.zig").App, x: usize, y: usize) !u32 {
            const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 960, 540);
            defer c.cairo_surface_destroy(surf);
            const cr = c.cairo_create(surf).?;
            window.render(cr);
            c.cairo_destroy(cr);
            c.cairo_surface_flush(surf);
            const data: [*]const u32 = @ptrCast(@alignCast(c.cairo_image_surface_get_data(surf)));
            const stride: usize = @intCast(@divExact(c.cairo_image_surface_get_stride(surf), 4));
            return data[y * stride + x];
        }
    }.at;
    // Inside the Name column, below its header: the plain background, where
    // File View would tint the sorted column.
    const x: usize = @intCast(app.sidebarWidth() + 40);
    const waiting = try pixelAt(&app, x, 300);
    const background = try pixelAt(&app, 940, 300);
    try std.testing.expectEqual(background, waiting);

    // Once an ordinary folder's listing is there, File View shows as before.
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = app.history.current, .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    try std.testing.expect(!app.awaitingGitView());
    try std.testing.expect(try pixelAt(&app, x, 300) != background);
}
