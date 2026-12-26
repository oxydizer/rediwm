//! Git operations through the window: Git View's context menu, the commit
//! dialog, the branch-switch question and "Initialize Git repository". In
//! unit tests requests run inline (`app_requests.send`), so these drive real
//! repositories in temporary folders. Skipped without `git`.

const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const app_git = @import("app_git.zig");
const worker_mod = @import("worker.zig");
const testApp = @import("app_tests.zig").testApp;
const FileAction = @import("app_model.zig").FileAction;

const mem = std.testing.allocator;
const io = std.testing.io;

/// A folder under /tmp (not under the checkout, which is a repository).
const Folder = struct {
    buf: [64]u8,
    len: usize,

    fn make() !Folder {
        var f: Folder = .{ .buf = undefined, .len = 0 };
        const template = "/tmp/rediwm-files-app-git-XXXXXX";
        @memcpy(f.buf[0..template.len], template);
        f.buf[template.len] = 0;
        if (c.mkdtemp(@ptrCast(&f.buf)) == null) return error.SkipZigTest;
        f.len = template.len;
        return f;
    }
    fn path(self: *const Folder) []const u8 {
        return self.buf[0..self.len];
    }
    fn deinit(self: *Folder) void {
        std.Io.Dir.cwd().deleteTree(io, self.path()) catch {};
    }
    fn file(self: *const Folder, name: []const u8, data: []const u8) !void {
        var dir = try std.Io.Dir.cwd().openDir(io, self.path(), .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = name, .data = data });
    }
    fn exists(self: *const Folder, name: []const u8) bool {
        var dir = std.Io.Dir.cwd().openDir(io, self.path(), .{}) catch return false;
        defer dir.close(io);
        dir.access(io, name, .{}) catch return false;
        return true;
    }
    /// `git -C <folder> args...`, its output. Fails the test when git does.
    fn git(self: *const Folder, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(mem);
        try argv.appendSlice(mem, &.{ "git", "-C", self.path() });
        try argv.appendSlice(mem, args);
        var env = try std.testing.environ.createMap(mem);
        defer env.deinit();
        const result = std.process.run(mem, io, .{ .argv = argv.items, .environ_map = &env }) catch return error.SkipZigTest;
        defer mem.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            mem.free(result.stdout);
            return error.GitFailed;
        }
        return result.stdout;
    }
    fn run(self: *const Folder, args: []const []const u8) !void {
        mem.free(try self.git(args));
    }
};

/// A repository with `a.txt` and `b.txt` committed on `main`.
fn repository() !Folder {
    var f = try Folder.make();
    errdefer f.deinit();
    try f.run(&.{ "init", "--quiet", "-b", "main" });
    try f.run(&.{ "config", "user.name", "Files Test" });
    try f.run(&.{ "config", "user.email", "files@example.invalid" });
    try f.run(&.{ "config", "commit.gpgsign", "false" });
    try f.file("a.txt", "a\n");
    try f.file("b.txt", "b\n");
    try f.run(&.{ "add", "." });
    try f.run(&.{ "commit", "--quiet", "-m", "initial" });
    return f;
}

/// An App showing `folder` as a repository in Git View, with one row per
/// name, all modified.
fn gitView(app: *App, snap: *worker_mod.Snapshot, folder: *const Folder, names: []const []const u8) !void {
    app.environ = std.testing.environ;
    // A finished operation refreshes the listing through the window's worker.
    app.worker = try worker_mod.Worker.init(mem, io, std.process.Environ.empty, "/");
    snap.* = .{ .arena = undefined, .request_id = 1, .dir = folder.path(), .items = &.{} };
    app.snapshot = snap;
    // Owned by the App, which frees it.
    const result = try worker_mod.GitResult.create(1, folder.path());
    result.state = .repository;
    result.repository = .{ .root = folder.path(), .directory = folder.path(), .branch = "main", .branches = &.{"main"} };
    app.git_result = result;
    app.list_view = true;
    app.git_view = true;
    const arena = app.items_arena.allocator();
    for (names) |name| {
        const path = try std.fs.path.join(arena, &.{ folder.path(), name });
        try app.items.append(app.allocator, .{ .name = name, .label = name, .path = path, .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "", .git_status = .modified, .git_lines = .{ .added = 1, .removed = 1 } });
    }
}

fn typeText(app: *App, text: []const u8) void {
    for (text) |byte| {
        if (byte == '\n') {
            app_git.commitDialogKey(app, c.XKB_KEY_Return, "");
        } else {
            app_git.commitDialogKey(app, byte, &.{byte});
        }
    }
}

test "Git View's menu commits the selected file from the dialog" {
    var folder = try repository();
    defer folder.deinit();
    try folder.file("a.txt", "a2\n");
    try folder.file("b.txt", "b2\n");
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = undefined;
    try gitView(&app, &snap, &folder, &.{ "a.txt", "b.txt" });
    defer app.worker.deinit();
    defer app.snapshot = null;
    app.items.items[0].selected = true;

    // Version control first; no cut, copy, paste, rename or trash.
    const actions = app.fileActions();
    try std.testing.expectEqualSlices(FileAction, &.{ .commit_selected, .view_changes, .open, .properties }, actions);
    app.openMenu(.file, 0, 0);
    try std.testing.expect(!app.menuSeparatorBefore(1));
    try std.testing.expect(app.menuSeparatorBefore(2));
    app.dismissMenu();

    app.items.items[0].label = "nested/a.txt";
    try std.testing.expectEqualSlices(FileAction, &.{ .commit_selected, .view_changes, .open_containing_folder, .open, .properties }, app.fileActions());
    app.items.items[0].label = "";

    app_git.openCommitDialog(&app);
    const dlg = &app.dialog.?;
    try std.testing.expectEqual(@as(usize, 1), dlg.git_commit.?.files.len);
    try std.testing.expectEqualStrings("a.txt", dlg.git_commit.?.files[0].path);
    try std.testing.expect(!dlg.git_commit.?.canCommit());
    // The message field is the input method's target.
    try std.testing.expectEqual(&dlg.git_commit.?.message, app.activeEditor().?);

    typeText(&app, "Fix a\nMore detail");
    try std.testing.expectEqualStrings("Fix a\nMore detail", dlg.git_commit.?.message.text.items);
    try std.testing.expect(dlg.git_commit.?.canCommit());
    // Up moves to the first line, keeping the column as far as it goes.
    app_git.commitDialogKey(&app, c.XKB_KEY_Up, "");
    try std.testing.expect(dlg.git_commit.?.message.cursor <= 5);

    // Composing over a selection shows in its place and edits nothing.
    const edit = &dlg.git_commit.?.message;
    edit.anchor = 6;
    edit.cursor = 10;
    var ime: @import("ime.zig").Ime = .{ .app = &app };
    defer ime.commit_text.deinit(app.allocator);
    defer ime.preedit_text.deinit(app.allocator);
    const advertise = struct {
        fn advertise(of: *@import("ime.zig").Ime, field: *@import("editor.zig").Editor) void {
            of.editor = field;
            of.field_dialog = .git_commit;
            of.revision = of.app.edit_revision;
            of.cursor = field.cursor;
            of.anchor = field.anchor;
        }
    }.advertise;
    advertise(&ime, edit);
    ime.has_preedit = true;
    try ime.preedit_text.appendSlice(app.allocator, "geng");
    const anchor_rect = app_git.caretRect(&app).?;
    ime.applyEditor();
    try std.testing.expectEqualStrings("Fix a\nMore detail", edit.text.items);
    try std.testing.expectEqual([2]usize{ 6, 10 }, edit.selection());
    try std.testing.expectEqualStrings("geng", app.preedit.items);
    // The candidate window needs no move, so no new state for the method.
    try std.testing.expectEqual(anchor_rect, app_git.caretRect(&app).?);

    // Canceling leaves the selection too.
    ime.preedit_text.clearRetainingCapacity();
    ime.applyEditor();
    try std.testing.expect(app.preedit_editor == null);
    try std.testing.expectEqual([2]usize{ 6, 10 }, edit.selection());

    // A press past the composition lands on the text shown: "geng |detail".
    try ime.preedit_text.appendSlice(app.allocator, "gengduogengduo");
    ime.applyEditor();
    var plain = @import("ui").text.measureWidthF("gengduogengduo ", .manrope, @import("ui").cairo.textSize(), 1) catch unreachable;
    plain += 1;
    app_git.commitDialogClick(&app, anchor_rect.x + plain, anchor_rect.y + anchor_rect.h / 2);
    try std.testing.expectEqual([2]usize{ 11, 11 }, edit.selection());
    try std.testing.expect(app.preedit_editor == null and app.ime_reset_requested);
    app.ime_reset_requested = false;

    // Committing replaces the selection.
    edit.anchor = 6;
    edit.cursor = 10;
    advertise(&ime, edit);
    ime.preedit_text.clearRetainingCapacity();
    ime.has_commit = true;
    try ime.commit_text.appendSlice(app.allocator, "更多");
    ime.applyEditor();
    try std.testing.expectEqualStrings("Fix a\n更多 detail", edit.text.items);
    try edit.set(app.allocator, "Fix a\nMore detail");

    // Ctrl+Enter commits.
    app.ctrl = true;
    app_git.commitDialogKey(&app, c.XKB_KEY_Return, "");
    app.ctrl = false;
    try std.testing.expect(app.dialog == null);
    const message = try folder.git(&.{ "log", "-1", "--format=%B" });
    defer mem.free(message);
    try std.testing.expectEqualStrings("Fix a\nMore detail\n\n", message);
    const status = try folder.git(&.{ "status", "--porcelain" });
    defer mem.free(status);
    try std.testing.expectEqualStrings(" M b.txt\n", status);
}

test "a failed commit keeps the dialog and the message" {
    var folder = try repository();
    defer folder.deinit();
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = undefined;
    // a.txt is listed but has no changes: nothing to commit.
    try gitView(&app, &snap, &folder, &.{"a.txt"});
    defer app.worker.deinit();
    defer app.snapshot = null;
    app.items.items[0].selected = true;
    app_git.openCommitDialog(&app);
    typeText(&app, "Nothing");
    app_git.commit(&app);
    const state = &app.dialog.?.git_commit.?;
    try std.testing.expect(state.errorText() != null);
    try std.testing.expect(!state.busy);
    try std.testing.expectEqualStrings("Nothing", state.message.text.items);
    app.closeDialog();
}

test "switching branches with changed files asks first" {
    var folder = try repository();
    defer folder.deinit();
    try folder.run(&.{ "branch", "topic" });
    try folder.file("a.txt", "changed\n");
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = undefined;
    try gitView(&app, &snap, &folder, &.{});
    defer app.worker.deinit();
    defer app.snapshot = null;

    app_git.switchBranch(&app, "topic", false);
    try std.testing.expect(app.dialog != null and app.dialog.?.kind == .git_switch);
    try std.testing.expectEqual(@as(usize, 1), app.dialog.?.git_changed);
    var buf: [200]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, app_git.switchMessage(&app, &buf), "topic") != null);
    const before = try folder.git(&.{ "branch", "--show-current" });
    defer mem.free(before);
    try std.testing.expectEqualStrings("main\n", before);

    app.confirmDialog();
    try std.testing.expect(app.dialog == null);
    const after = try folder.git(&.{ "branch", "--show-current" });
    defer mem.free(after);
    try std.testing.expectEqualStrings("topic\n", after);
}

test "New Branch creates and switches; Initialize makes a repository" {
    var folder = try repository();
    defer folder.deinit();
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = undefined;
    try gitView(&app, &snap, &folder, &.{});
    defer app.worker.deinit();
    app_git.createBranch(&app, "feature/x");
    const current = try folder.git(&.{ "branch", "--show-current" });
    defer mem.free(current);
    try std.testing.expectEqualStrings("feature/x\n", current);
    app.snapshot = null;

    var plain = try Folder.make();
    defer plain.deinit();
    app.history.deinit();
    app.history = try @import("history.zig").History.init(mem, plain.path());
    var ordinary: worker_mod.Snapshot = .{ .arena = undefined, .request_id = 2, .dir = app.history.current, .items = &.{} };
    app.snapshot = &ordinary;
    defer app.snapshot = null;
    if (app.git_result) |g| g.destroy();
    var ordinary_git: worker_mod.GitResult = .{ .arena = undefined, .request_id = 2, .dir = app.history.current, .state = .none, .writable_local = true };
    app.git_result = &ordinary_git;
    defer app.git_result = null;
    try std.testing.expectEqual(.ordinary, app.gitState());
    app_git.initRepository(&app);
    try std.testing.expect(plain.exists(".git/HEAD"));
}

test "the commit window moves by its title bar and Close cancels" {
    var folder = try repository();
    defer folder.deinit();
    try folder.file("a.txt", "a2\n");
    var app = try testApp();
    defer app.deinit();
    app.w = 960;
    app.h = 540;
    var snap: worker_mod.Snapshot = undefined;
    try gitView(&app, &snap, &folder, &.{"a.txt"});
    defer app.worker.deinit();
    defer app.snapshot = null;
    app.items.items[0].selected = true;
    app_git.openCommitDialog(&app);
    typeText(&app, "Draft");
    const commit_dialog = @import("git_commit_dialog.zig");
    const state = &app.dialog.?.git_commit.?;
    const before = commit_dialog.geometry(app.w, app.h, state.files.len, state.placement);

    // Drag the title bar.
    const gx = before.panel.x + 60;
    const gy = before.panel.y + before.titlebar / 2;
    app.handleMotion(gx, gy);
    app.handleButton(0x110, true);
    app.handleMotion(gx - 100, gy + 40);
    app.handleButton(0x110, false);
    const after = commit_dialog.geometry(app.w, app.h, state.files.len, state.placement);
    try std.testing.expectEqual(before.panel.x - 100, after.panel.x);
    try std.testing.expectEqual(before.panel.y + 40, after.panel.y);
    try std.testing.expect(app.dialog != null);
    try std.testing.expectEqualStrings("Draft", state.message.text.items);

    // Clicks land on the moved field.
    app.handleMotion(after.field.x + 4, after.field.y + 4);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(app.dialog != null);

    // Close in the title bar closes it without committing.
    app.handleMotion(after.close.x + after.close.w / 2, after.close.y + after.close.h / 2);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(app.dialog == null);
    const status = try folder.git(&.{ "status", "--porcelain" });
    defer mem.free(status);
    try std.testing.expectEqualStrings(" M a.txt\n", status);
}

test "View changes gives the editor the file and its committed text" {
    var folder = try repository();
    defer folder.deinit();
    try folder.file("a.txt", "a changed\n");
    var app = try testApp();
    defer app.deinit();
    var snap: worker_mod.Snapshot = undefined;
    try gitView(&app, &snap, &folder, &.{"a.txt"});
    defer app.worker.deinit();
    defer app.snapshot = null;
    app.items.items[0].selected = true;

    // Row 1 of Git View's menu, as a click would run it.
    app.openMenu(.file, 0, 0);
    try std.testing.expectEqual(FileAction.view_changes, app.fileActions()[1]);
    app.runMenu(1);
    const compare = app.editor_compare orelse return error.NoCompare;
    try std.testing.expectEqualStrings(app.items.items[0].path, app.editor_path.?);
    try std.testing.expect(std.mem.startsWith(u8, compare.label, "main ("));
    const old = try std.Io.Dir.cwd().readFileAlloc(io, compare.file, mem, .limited(1024));
    defer mem.free(old);
    try std.testing.expectEqualStrings("a\n", old);
    // The window removes the copy if the editor never starts (`deinit`).
}
