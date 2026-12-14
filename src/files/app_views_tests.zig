//! Files Git and Transfers view tests, and per-folder views.

const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const worker_mod = @import("worker.zig");
const ViewItem = @import("app_model.zig").ViewItem;
const app_tests = @import("app_tests.zig");
const testApp = app_tests.testApp;
const testItems = app_tests.testItems;

test "Git layout has two columns, scrollable sidebar and display-only deleted rows" {
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var git_result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .state = .repository, .repository = .{ .root = "/repo", .directory = "/repo", .branch = "main" } };
    app.git_result = &git_result;
    defer app.git_result = null;
    app.list_view = true;
    try std.testing.expectEqual(@as(usize, 2), app.columnLabels().len);
    try std.testing.expectEqualStrings("Git", app.columnLabels()[1]);
    try std.testing.expectEqual(@as(f64, 164), app.listColumn(1).w);
    try std.testing.expectEqual(@as(f64, 0), app.listColumn(2).w);
    const boundary = app.listColumn(0);
    const boundary_x = boundary.x + boundary.w;
    const boundary_y = boundary.y + 10;
    try std.testing.expectEqual(@as(?usize, 0), app.columnBoundary(boundary_x, boundary_y));
    const sort = app.sort_mode;
    app.handleMotion(boundary_x, boundary_y);
    app.handleButton(0x110, true);
    app.handleMotion(boundary_x - 40, boundary_y + 100);
    try std.testing.expectApproxEqAbs(@as(f64, 164), app.listColumn(1).w, 0.001);
    try std.testing.expectEqualStrings("col-resize", std.mem.span(app.pointerCursor(boundary_x - 40, boundary_y + 100)));
    app.handleMotion(boundary_x + 1000, boundary_y);
    try std.testing.expectApproxEqAbs(@as(f64, 164), app.listColumn(1).w, 0.001);
    app.handleButton(0x110, false);
    try std.testing.expect(app.column_resize == null);
    try std.testing.expectEqual(sort, app.sort_mode);
    app.resize(360, 300);
    const widths = app.listWidths();
    try std.testing.expect(widths[0] >= 96 and widths[1] >= 64);
    try std.testing.expect(widths[0] + widths[1] > @as(f64, @floatFromInt(app.cellWidth() - 20)));
    try std.testing.expect(app.horizontalScrollbar() != null);
    app.resize(960, 540);
    app.sortByColumn(1);
    try std.testing.expectEqual(sort, app.sort_mode);
    // Turning Git View off presents the repository as an ordinary folder.
    const gone: worker_mod.Item = .{ .name = "gone.txt", .path = "/repo/gone.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "", .git_status = .deleted, .missing = true };
    try std.testing.expect(app.matches(gone));
    app.git_view = false;
    try std.testing.expect(app.repository() == null and app.inRepository());
    try std.testing.expectEqual(@as(usize, 5), app.columnLabels().len);
    // The Git card describes the repository in File View too.
    try std.testing.expect(app.gitSidebarHeight() > 0);
    try std.testing.expect(!app.matches(gone));
    app.git_view = true;
    // Changed files list flat; search matches the path shown, and full paths can be turned off.
    const nested: worker_mod.Item = .{ .name = "omega.txt", .label = "zdir/inner/omega.txt", .path = "/repo/zdir/inner/omega.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 6, .mtime = 1, .icon_name = "", .git_status = .untracked };
    try app.search.text.appendSlice(app.allocator, "zdir");
    try std.testing.expect(app.matches(nested));
    app.full_paths = false;
    try std.testing.expect(!app.matches(nested));
    app.full_paths = true;
    app.changed_only = false;
    try std.testing.expect(!app.matches(nested));
    app.changed_only = true;
    app.search.text.clearRetainingCapacity();
    // Git's body follows its shared accordion header geometry.
    app.sidebar_expanded[@backingInt(@import("app_model.zig").SidebarSection.git)] = true;
    const git_geometry = app.sidebarLayout().cards[@backingInt(@import("app_model.zig").SidebarSection.git)];
    try std.testing.expect(git_geometry.visible and git_geometry.expanded);
    try std.testing.expectEqual(
        @as(f64, @floatFromInt(git_geometry.y + git_geometry.header_height)),
        app.gitCard().y,
    );
    // The repository row, then its one branch; no "New branch" row.
    try std.testing.expectEqual(@as(usize, 2), app.gitRowCount());
    const card = app.gitCard();
    for (0..app.gitRowCount()) |i| {
        const row = app.gitRowRect(i);
        try std.testing.expect(row.y >= card.y and row.y + row.h <= card.y + card.h);
        // Hits come from the painted rect: its middle and both edges.
        try std.testing.expectEqual(@as(?usize, i), app.gitRowAt(row.x + row.w / 2, row.y + row.h / 2));
        try std.testing.expectEqual(@as(?usize, i), app.gitRowAt(row.x + 1, row.y));
        try std.testing.expectEqual(@as(?usize, i), app.gitRowAt(row.x + row.w - 1, row.y + row.h - 0.5));
        // The light stays inside the row it belongs to.
        const light = app.gitRowLight(i);
        try std.testing.expect(light.y >= row.y and light.y + light.h <= row.y + row.h);
    }
    const last = app.gitRowRect(app.gitRowCount() - 1);
    try std.testing.expectEqual(@as(?usize, null), app.gitRowAt(last.x + 4, last.y + last.h + 4.5));
    // A collapsed card has no rows to hit.
    app.sidebar_expanded[@backingInt(@import("app_model.zig").SidebarSection.git)] = false;
    try std.testing.expectEqual(@as(?usize, null), app.gitRowAt(last.x + 4, last.y + 4));
    app.sidebar_expanded[@backingInt(@import("app_model.zig").SidebarSection.git)] = true;
    try testItems(&app, 1);
    app.items.items[0].missing = true;
    app.items.items[0].selected = true;
    app.focused_index = 0;
    app.copySelected();
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_paths.items.len);
    app.openRenameDialog();
    try std.testing.expect(app.dialog == null);
    app.openTrashConfirmDialog();
    try std.testing.expect(app.dialog == null);
    app.previewSelected();
    try std.testing.expect(app.editor_path == null);
}

test "Git View is a Details mode chosen from the View menu" {
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var git_result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .state = .repository, .repository = .{ .root = "/repo", .directory = "/repo", .branch = "main" } };
    app.git_result = &git_result;
    defer app.git_result = null;

    // The grid shows a repository's files; there is no forced list view.
    app.list_view = false;
    app.git_view = true;
    try std.testing.expect(app.inRepository() and app.repository() == null);
    try std.testing.expect(app.gitSidebarHeight() > 0);
    app.runHeader(.list);
    try std.testing.expect(app.list_view and app.repository() != null);
    app.runHeader(.grid);
    try std.testing.expect(!app.list_view and app.repository() == null);

    // Choosing either Details mode from the menu shows Details.
    app.openDetailsMenu();
    try std.testing.expectEqual(@as(?@import("app_model.zig").MenuKind, .details), app.menu);
    try std.testing.expectEqual(@as(usize, 2), app.menuLabels().len);
    try std.testing.expectEqualStrings("File View", app.menuLabels()[0]);
    try std.testing.expectEqualStrings("Git View", app.menuLabels()[1]);
    app.runMenu(0);
    try std.testing.expect(app.list_view and !app.git_view and app.repository() == null);
    try std.testing.expectEqual(@as(usize, 5), app.columnLabels().len);
    app.runHeader(.grid);
    app.openDetailsMenu();
    app.runMenu(1);
    try std.testing.expect(app.list_view and app.git_view and app.repository() != null);
    try std.testing.expectEqual(@as(usize, 2), app.columnLabels().len);

    // New Branch is in the New menu inside a repository, after the creators.
    app.openMenu(.new, 0, 0);
    const new_labels = app.menuLabels();
    try std.testing.expectEqualStrings("New Branch…", new_labels[new_labels.len - 1]);
    try std.testing.expect(app.menuSeparatorBefore(new_labels.len - 1));
    app.dismissMenu();
}

test "View menu offers to initialize only writable local folders outside repositories" {
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = app.history.current, .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var git_result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = app.history.current };
    app.git_result = &git_result;
    defer app.git_result = null;
    app.list_view = true;

    // An ordinary folder that may not be written: File View only.
    git_result.state = .none;
    git_result.writable_local = false;
    app.openDetailsMenu();
    try std.testing.expectEqual(@as(usize, 1), app.menuLabels().len);
    app.dismissMenu();
    // A repository Files will not query is never offered a nested one.
    git_result.state = .unavailable;
    git_result.writable_local = true;
    app.openDetailsMenu();
    try std.testing.expectEqual(@as(usize, 1), app.menuLabels().len);
    app.dismissMenu();
    // A writable local folder: the row is there, set apart, and offered
    // (`app_git_tests.zig` runs it on a real folder).
    git_result.state = .none;
    app.openDetailsMenu();
    try std.testing.expectEqual(@as(usize, 2), app.menuLabels().len);
    try std.testing.expectEqualStrings("Initialize Git repository", app.menuLabels()[1]);
    try std.testing.expect(app.menuSeparatorBefore(1));
    try std.testing.expect(!app.menuDisabled(1));
    app.dismissMenu();
    // No New Branch outside a repository.
    app.openMenu(.new, 0, 0);
    for (app.menuLabels()) |label| try std.testing.expect(!std.mem.eql(u8, label, "New Branch…"));
    app.dismissMenu();
}

test "Details AutoFit measures rows outside the viewport" {
    var app = try testApp();
    defer app.deinit();

    app.list_view = true;
    app.resize(960, 540);
    try testItems(&app, 30);

    const long_name = try app.items_arena.allocator().dupe(
        u8,
        "a-very-long-filename-that-is-deliberately-outside-the-visible-viewport.txt",
    );
    app.items.items[29].name = long_name;

    const before = app.listWidths()[0];
    const size_width_before = app.listWidths()[1];
    app.autoFitColumn(0);
    const after = app.listWidths()[0];

    try std.testing.expect(after > before);
    try std.testing.expectApproxEqAbs(
        size_width_before,
        app.listWidths()[1],
        0.001,
    );
}

test "Details separator double-click activates AutoFit" {
    var app = try testApp();
    defer app.deinit();

    app.list_view = true;
    app.resize(960, 540);
    try testItems(&app, 3);

    app.items.items[2].name = try app.items_arena.allocator().dupe(
        u8,
        "a-long-filename-for-the-autofit-double-click-regression.txt",
    );

    const boundary = app.listColumn(0);
    const x = boundary.x + boundary.w;
    const y = boundary.y + 10;
    const before = app.listWidths()[0];

    app.handleMotion(x, y);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);

    app.handleMotion(x, y);
    app.handleButton(0x110, true);

    try std.testing.expect(app.listWidths()[0] > before);
    try std.testing.expect(app.column_click == null);

    app.handleButton(0x110, false);
}

pub fn inlineTransferFixture() @import("torrents.zig").Transfer {
    return .{
        .id = "abc",
        .name = "bundle",
        .source = "/Downloads/bundle.torrent",
        .download_directory = "/Downloads",
        .destination = "/Downloads",
        .storage = "/Downloads/.rediwm-partials/abc",
        .pending = false,
        .metadata = true,
        .paused = false,
        .finished = false,
        .published = false,
        .progress = 420000,
        .download_rate = 100,
        .upload_rate = 50,
        .total = 1000,
        .done = 420,
        .ratio = 1,
        .limit = 1024,
        .@"error" = "",
        .files = &.{},
        .peers = 4,
        .known_peers = 8,
        .seeds = 2,
    };
}

test "folder transfer rows match full paths, avoid duplicates and exclude staging from file operations" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/Downloads" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    defer app.items.deinit(allocator);
    var transfers = [_]@import("torrents.zig").Transfer{inlineTransferFixture()};
    app.torrents.snapshot = .{ .arena = undefined, .value = .{ .transfers = &transfers } };
    const old = std.StringHashMap(ViewItem).init(allocator);
    app.appendTorrentRows(arena.allocator(), &old);
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expect(app.items.items[0].transfer_stub and app.items.items[0].missing);
    try std.testing.expectEqualStrings("abc", app.torrentForItem(0).?.id);
    app.list_view = true;
    try std.testing.expect(app.inlineTorrentWidth(0) > 0);
    try std.testing.expect(app.sizeButtonRect(0) == null);
    app.items.items[0].selected = true;
    app.copySelected();
    app.openRenameDialog();
    app.openTrashConfirmDialog();
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_paths.items.len);
    try std.testing.expect(app.dialog == null);
    // Activating it opens its files as a folder (app_torrent_browse_tests).

    app.items.items[0].transfer_stub = false;
    app.items.items[0].missing = false;
    app.items.items[0].path = "/Downloads/bundle.torrent";
    app.appendTorrentRows(arena.allocator(), &old);
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    app.items.items[0].path = "/Elsewhere/bundle.torrent";
    try std.testing.expect(app.torrentForItem(0) == null);
    transfers[0].published = true;
    transfers[0].destination = "/Downloads/bundle.download";
    app.items.items[0].path = "/Downloads/bundle.download/file.bin";
    try std.testing.expect(app.torrentForItem(0) != null);
    app.items.items[0].path = "/Downloads/bundle.download-other/file.bin";
    try std.testing.expect(app.torrentForItem(0) == null);
}

test "torrent ETA uses remaining selected bytes and is unknown while paused or stalled" {
    const eta = @import("torrents.zig").etaSeconds;
    var transfer = inlineTransferFixture();
    try std.testing.expectEqual(@as(?i64, 6), eta(transfer));
    transfer.download_rate = 0;
    try std.testing.expect(eta(transfer) == null);
    transfer.download_rate = 100;
    transfer.paused = true;
    try std.testing.expect(eta(transfer) == null);
    transfer.finished = true;
    try std.testing.expectEqual(@as(?i64, 0), eta(transfer));
    transfer.@"error" = "Destination already exists";
    transfer.paused = false;
    try std.testing.expect(eta(transfer) == null and transfer.toggle() == .@"resume");
    transfer.deletion_phase = "failed";
    try std.testing.expect(transfer.toggle() == .disabled);
    transfer.deletion_phase = "none";
    transfer.pending = true;
    try std.testing.expect(transfer.toggle() == .disabled);
    transfer.can_resume = true;
    try std.testing.expect(transfer.toggle() == .@"resume");
    transfer.@"error" = "";
    try std.testing.expect(transfer.toggle() == .choose);
    try std.testing.expect(eta(transfer) == null);
}

test "each folder keeps its own view and untouched folders follow the defaults" {
    const folder_views = @import("folder_views.zig");
    var app = try testApp();
    defer app.deinit();
    var store: folder_views.Store = undefined;
    try store.start(std.testing.io, null);
    defer store.deinit();
    app.folder_views = &store;

    app.applyFolderView();
    app.list_view = true;
    app.recordFolderView();
    try std.testing.expectEqual(folder_views.View{ .list = true }, store.get("/tmp"));

    try app.history.navigate("/tmp/a");
    app.applyFolderView();
    try std.testing.expect(!app.list_view and app.folders_first);
    app.setSort(.size);
    app.folders_first = false;
    app.recordFolderView();

    try app.history.navigate("/tmp");
    app.applyFolderView();
    try std.testing.expect(app.list_view and app.folders_first);
    try std.testing.expectEqual(@import("app_model.zig").Sort.name, app.sort_mode);

    // A new default reaches folders that never chose; a choice equal to the
    // default is no longer kept, so the folder follows the default again.
    app.default_folders_first = false;
    app.applyFolderView();
    try std.testing.expect(!app.folders_first);
    try app.history.navigate("/tmp/a");
    app.applyFolderView();
    try std.testing.expect(!app.folders_first);
    try std.testing.expectEqual(@import("app_model.zig").Sort.size, app.sort_mode);
    app.recordFolderView();
    try std.testing.expectEqual(folder_views.View{ .sort = 2 }, store.get("/tmp/a"));
    try std.testing.expect(!app.folderViewIsDefault());
}

test "New Branch creates and switches from the grid, outside Git View" {
    if (!@import("install_paths").git_integration) return error.SkipZigTest;
    const io = std.testing.io;
    var buf: [64]u8 = undefined;
    const template = "/tmp/rediwm-files-new-branch-XXXXXX";
    @memcpy(buf[0..template.len], template);
    buf[template.len] = 0;
    if (c.mkdtemp(@ptrCast(&buf)) == null) return error.SkipZigTest;
    const dir = buf[0..template.len];
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const git = struct {
        fn run(d: []const u8, args: []const []const u8) ![]u8 {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(std.testing.allocator);
            try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=Files Test", "-c", "user.email=files@example.invalid", "-c", "commit.gpgsign=false", "-C", d });
            try argv.appendSlice(std.testing.allocator, args);
            var env = try std.testing.environ.createMap(std.testing.allocator);
            defer env.deinit();
            const result = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .environ_map = &env }) catch return error.SkipZigTest;
            std.testing.allocator.free(result.stderr);
            return result.stdout;
        }
    }.run;
    std.testing.allocator.free(try git(dir, &.{ "init", "--quiet", "-b", "main" }));
    std.testing.allocator.free(try git(dir, &.{ "commit", "--quiet", "--allow-empty", "-m", "initial" }));

    var app = try testApp();
    defer app.deinit();
    app.environ = std.testing.environ;
    // Creating the branch refreshes the listing through the window's worker.
    app.worker = try worker_mod.Worker.init(std.testing.allocator, io, std.process.Environ.empty, "/");
    defer app.worker.deinit();
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = dir, .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var git_result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = dir, .state = .repository, .repository = .{ .root = dir, .directory = dir, .branch = "main", .branches = &.{"main"} } };
    app.git_result = &git_result;
    defer app.git_result = null;
    // The grid: Git View is a Details mode, so it is not showing.
    app.list_view = false;
    try std.testing.expect(app.repository() == null);

    app.openNewBranchDialog();
    try app.dialog.?.edit.text.appendSlice(app.allocator, "topic");
    app.confirmDialog();
    try std.testing.expect(app.dialog == null);
    const current = try git(dir, &.{ "branch", "--show-current" });
    defer std.testing.allocator.free(current);
    try std.testing.expectEqualStrings("topic\n", current);
}

test "the Sort menu carries the retired Filter rows" {
    var app = try testApp();
    defer app.deinit();
    app.w = 960;
    app.worker = try worker_mod.Worker.init(std.testing.allocator, std.testing.io, std.process.Environ.empty, "/");
    defer app.worker.deinit();
    app.openMenu(.sort, 400, 40);
    // Eight sort options, Reset Folder View, then Folders only and Show
    // hidden files; the repository-only filter rows stay out of an
    // ordinary folder, and separators bracket Reset and the filter block.
    try std.testing.expectEqual(@as(usize, 11), app.menuLabels().len);
    try std.testing.expect(app.menuSeparatorBefore(8) and app.menuSeparatorBefore(9));
    try std.testing.expect(!app.menuDisabled(9) and !app.menuDisabled(10));
    // Folders only filters the view; the menu closes behind the dispatch.
    try std.testing.expect(!app.folders_only);
    app.runMenu(9);
    try std.testing.expect(app.folders_only and app.menu == null);
    // Show hidden files reaches the listing through its worker request.
    app.openMenu(.sort, 400, 40);
    app.runMenu(10);
    try std.testing.expect(app.show_hidden);
    // In a repository the menu adds the changed-files and full-path rows,
    // which dispatch like the retired Filter menu did.
    var snap: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .items = &.{} };
    app.snapshot = &snap;
    defer app.snapshot = null;
    var git_result: worker_mod.GitResult = .{ .arena = undefined, .request_id = 1, .dir = "/repo", .state = .repository, .repository = .{ .root = "/repo", .directory = "/repo", .branch = "main" } };
    app.git_result = &git_result;
    defer app.git_result = null;
    app.list_view = true;
    app.git_view = true;
    app.openMenu(.sort, 400, 40);
    try std.testing.expectEqual(@as(usize, 13), app.menuLabels().len);
    try std.testing.expect(app.full_paths and app.changed_only);
    app.runMenu(12);
    try std.testing.expect(!app.full_paths);
    app.openMenu(.sort, 400, 40);
    app.runMenu(11);
    try std.testing.expect(!app.changed_only);
}
