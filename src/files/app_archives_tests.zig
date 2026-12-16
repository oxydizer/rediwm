//! Archive jobs from a window through a running I/O service (stage S4):
//! extraction publishes into the folder, a member opens, and exported
//! members reach the clipboard, a drag or Open With on staging the window
//! holds until it gives it back.
const std = @import("std");
const c = @import("c_gfx");
const App = @import("app.zig").App;
const ops = @import("ops.zig");
const support = @import("io_coordinator_test_support.zig");
const ServiceApp = @import("app_transfers_tests.zig").ServiceApp;
const app_archives = @import("app_archives.zig");
const archive_create = @import("archive_create.zig");
const archive_create_dialog = @import("archive_create_dialog.zig");

const allocator = std.testing.allocator;

/// A zip of `nested/payload.txt` ("payload"), plus `entry-N.txt` files at
/// the top level when `extra` is non-zero.
fn writeArchive(path: []const u8, extra: usize) !void {
    const api = @import("c_archive");
    const writer = api.archive_write_new() orelse return error.OutOfMemory;
    defer _ = api.archive_write_free(writer);
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_set_format_zip(writer));
    const zpath = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(zpath);
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_open_filename(writer, zpath));
    try addEntry(writer, "nested/payload.txt", "payload");
    for (0..extra) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buffer, "entry-{d}.txt", .{index}, 0);
        try addEntry(writer, name, "x");
    }
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_close(writer));
}

fn addEntry(writer: anytype, name: [:0]const u8, contents: []const u8) !void {
    const api = @import("c_archive");
    const entry = api.archive_entry_new() orelse return error.OutOfMemory;
    defer api.archive_entry_free(entry);
    api.archive_entry_set_pathname(entry, name);
    api.archive_entry_set_filetype(entry, c.S_IFREG);
    api.archive_entry_set_perm(entry, 0o644);
    api.archive_entry_set_size(entry, @intCast(contents.len));
    try std.testing.expectEqual(@as(c_int, 0), api.archive_write_header(writer, entry));
    try std.testing.expectEqual(@as(isize, @intCast(contents.len)), api.archive_write_data(writer, contents.ptr, contents.len));
}

fn idle(app: *App) bool {
    return app.service.archives.len == 0 and app.service.request_count == 0;
}

fn expectContents(path: []const u8, expected: []const u8) !void {
    const contents = try support.readFile(allocator, path);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings(expected, contents);
}

fn passwordDialogShown(app: *App) bool {
    return if (app.dialog) |dialog| dialog.kind == .archive_password else false;
}

/// Shows the archive and selects its `name` entry.
fn showArchive(app: *App, archive: []const u8, name: []const u8, is_dir: bool) !void {
    try app.history.navigateLocation(archive, archive.len);
    const path = try std.fmt.allocPrint(app.items_arena.allocator(), "{s}/{s}", .{ archive, name });
    try app.items.append(allocator, .{
        .name = name,
        .path = path,
        .is_dir = is_dir,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 0,
        .icon_name = if (is_dir) "folder" else "text-x-generic",
        .selected = true,
    });
}

test "extracting an archive publishes every top-level entry and its folders" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const archive = try support.join(allocator, temp, "sample.zip");
    defer allocator.free(archive);
    const destination = try support.join(allocator, temp, "destination");
    defer allocator.free(destination);
    // More top-level entries than one listing batch.
    try writeArchive(archive, 300);
    try support.makeDirectory(destination);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    s.app.startExtraction(archive, destination);
    try std.testing.expectEqualStrings("Extracting archive", s.app.status_notice.?);
    try s.until(idle);
    try std.testing.expectEqualStrings("Archive extracted", s.app.status_notice.?);

    const payload = try support.join(allocator, destination, "nested/payload.txt");
    defer allocator.free(payload);
    try expectContents(payload, "payload");
    const last = try support.join(allocator, destination, "entry-299.txt");
    defer allocator.free(last);
    try expectContents(last, "x");

    // Nothing but what the archive holds: the staging folder goes too, on a
    // service worker, just after the job's end.
    for (0..2000) |_| {
        if (try countEntries(destination) == 301) break;
        support.waitBriefly();
    } else return error.StagingLeftBehind;
}

/// How many entries `path` holds.
fn countEntries(path: []const u8) !usize {
    var names: usize = 0;
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| names += 1;
    return names;
}

/// Failed archive attempts hand staging to the coordinator's asynchronous
/// cleanup lane. Wait for that owned cleanup instead of racing the worker.
fn waitForEmptyDirectory(path: []const u8) !void {
    for (0..2000) |_| {
        if (try countEntries(path) == 0) return;
        support.waitBriefly();
    }
    return error.StagingLeftBehind;
}

test "an extraction onto taken names asks, and Skip keeps what was there" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const archive = try support.join(allocator, temp, "sample.zip");
    defer allocator.free(archive);
    const destination = try support.join(allocator, temp, "destination");
    defer allocator.free(destination);
    const taken = try support.join(allocator, destination, "entry-0.txt");
    defer allocator.free(taken);
    try writeArchive(archive, 1);
    try support.makeDirectory(destination);
    try support.writeFile(taken, "mine");

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    s.app.startExtraction(archive, destination);
    try s.until(struct {
        fn shown(app: *App) bool {
            return if (app.dialog) |dialog| dialog.kind == .conflict else false;
        }
    }.shown);
    try std.testing.expectEqualStrings("entry-0.txt", s.app.dialog.?.conflict_name.?);
    s.app.resolveConflictDialog(.skip);
    try s.until(idle);
    try expectContents(taken, "mine");
}

test "an opened archive member keeps its staging until the window gives it back" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const archive = try support.join(allocator, temp, "sample.zip");
    defer allocator.free(archive);
    try writeArchive(archive, 0);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try s.app.history.navigateLocation(archive, archive.len);
    const member = try std.fmt.allocPrint(allocator, "{s}/nested/payload.txt", .{archive});
    defer allocator.free(member);
    s.app.openArchiveMember(member, true);
    try s.until(idle);
    try std.testing.expectEqualStrings("Archive member opened", s.app.status_notice.?);
    try std.testing.expectEqual(@as(usize, 1), s.app.archive_open_with_leases.items.len);
    const opened = s.app.editor_path orelse return error.MemberNotOpened;
    try expectContents(opened, "payload");

    // Given back, the service deletes it.
    const staging = try allocator.dupe(u8, s.app.archive_open_with_leases.items[0].path);
    defer allocator.free(staging);
    var lease = s.app.archive_open_with_leases.pop().?;
    lease.deinit();
    s.app.stepService();
    try support.waitForRemoval(staging);
}

test "copying archive members puts staged paths on the clipboard" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const archive = try support.join(allocator, temp, "sample.zip");
    defer allocator.free(archive);
    try writeArchive(archive, 0);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try showArchive(&s.app, archive, "nested", true);
    // Copy stays available like Ctrl+C and the menu; Cut and Paste do not:
    // the file menu offers exactly Copy, never Cut or Paste.
    var has_copy = false;
    var has_cut = false;
    var has_paste = false;
    for (s.app.fileActions()) |action| switch (action) {
        .copy => has_copy = true,
        .cut => has_cut = true,
        .paste, .paste_into_folder => has_paste = true,
        else => {},
    };
    try std.testing.expect(has_copy);
    try std.testing.expect(!has_cut);
    try std.testing.expect(!has_paste);
    s.app.copySelected();
    try s.until(idle);
    try std.testing.expectEqualStrings("Archive members copied to clipboard", s.app.status_notice.?);
    try std.testing.expectEqual(@as(usize, 1), s.app.clipboard_paths.items.len);
    const staged = s.app.clipboard_paths.items[0];
    try std.testing.expect(!std.mem.startsWith(u8, staged, archive));
    const payload = try support.join(allocator, staged, "payload.txt");
    defer allocator.free(payload);
    try expectContents(payload, "payload");

    // Replacing the clipboard gives the staging back.
    const staging = try allocator.dupe(u8, s.app.clipboard_staging_lease.?.path);
    defer allocator.free(staging);
    s.app.clearClipboard();
    s.app.stepService();
    try support.waitForRemoval(staging);
}

test "a drag of archive members waits for their staging; Open With holds it" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const archive = try support.join(allocator, temp, "sample.zip");
    defer allocator.free(archive);
    try writeArchive(archive, 0);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try showArchive(&s.app, archive, "nested/payload.txt", false);
    const tag = try s.app.startArchiveDragExport();
    try std.testing.expect(@import("app_archives.zig").pending(&s.app, tag));
    try s.until(idle);
    const drag = s.app.takeArchiveDragExport() orelse return error.DragNotReady;
    var owned = drag;
    try std.testing.expectEqual(@as(usize, 1), owned.paths.items.len);
    try expectContents(owned.paths.items[0], "payload");
    owned.deinit();

    try s.app.startArchiveOpenWith();
    try s.until(idle);
    try std.testing.expectEqual(@as(usize, 1), s.app.archive_open_with_leases.items.len);
    if (s.app.dialog) |dialog| try std.testing.expectEqual(@import("app_model.zig").DialogKind.open_with, dialog.kind);
}

test "creating a TAR.GZ archive publishes it through the Files I/O service" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};

    const source = try support.join(allocator, temp, "notes.txt");
    defer allocator.free(source);
    const destination = try support.join(allocator, temp, "destination");
    defer allocator.free(destination);
    try support.writeFile(source, "created through the service");
    try support.makeDirectory(destination);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try std.testing.expect(@import("app_archives.zig").startCreation(
        &s.app,
        destination,
        "bundle.tar.gz",
        &.{source},
        .tar_gz,
        .normal,
    ));
    try s.until(idle);
    try std.testing.expectEqualStrings("Archive created", s.app.status_notice.?);

    const created = try support.join(allocator, destination, "bundle.tar.gz");
    defer allocator.free(created);
    try std.testing.expect(support.pathExists(created));

    var cancel: @import("archive.zig").Cancel = .init(false);
    const index = try @import("archive.zig").Index.read(allocator, created, &cancel);
    defer {
        var owned = index;
        owned.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), index.entries.len);
    try std.testing.expectEqualStrings("notes.txt", index.entries[0].path);
}

test "encrypted extraction prompts only for authentication and retries passwords" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};

    const source = try support.join(allocator, temp, "secret.txt");
    defer allocator.free(source);
    try support.writeFile(source, "service encrypted payload");
    const destination = try support.join(allocator, temp, "destination");
    defer allocator.free(destination);
    try support.makeDirectory(destination);

    var cancel: @import("archive.zig").Cancel = .init(false);
    const encrypted = archive_create.createTemporaryFormatWithPassphrase(
        allocator,
        temp,
        &.{source},
        .zip,
        .normal,
        "correct horse battery staple",
        &cancel,
        null,
    ) catch |err| {
        if (err == error.EncryptionUnavailable) return error.SkipZigTest;
        return err;
    };
    defer allocator.free(encrypted);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try std.testing.expect(app_archives.startExtraction(&s.app, encrypted, destination, &.{}));
    try s.until(passwordDialogShown);
    try waitForEmptyDirectory(destination);
    const first_tag = s.app.dialog.?.archive_password.?.archive_tag;
    try std.testing.expect(app_archives.retryWithPassphrase(
        &s.app,
        first_tag,
        "incorrect password",
    ));
    s.app.closeDialog();

    try s.until(passwordDialogShown);
    try waitForEmptyDirectory(destination);
    try std.testing.expect(s.app.dialog.?.archive_password.?.retrying_wrong_password);
    const second_tag = s.app.dialog.?.archive_password.?.archive_tag;
    try std.testing.expect(app_archives.retryWithPassphrase(
        &s.app,
        second_tag,
        "correct horse battery staple",
    ));
    s.app.closeDialog();
    try s.until(idle);
    try std.testing.expectEqualStrings("Archive extracted", s.app.status_notice.?);

    const extracted = try support.join(allocator, destination, "secret.txt");
    defer allocator.free(extracted);
    try expectContents(extracted, "service encrypted payload");
}

test "ordinary corrupt archive failure does not open the password prompt" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const broken = try support.join(allocator, temp, "broken.zip");
    defer allocator.free(broken);
    const destination = try support.join(allocator, temp, "destination");
    defer allocator.free(destination);
    try support.writeFile(broken, "not an archive");
    try support.makeDirectory(destination);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try std.testing.expect(app_archives.startExtraction(&s.app, broken, destination, &.{}));
    try s.until(idle);
    try std.testing.expect(s.app.dialog == null);
    try std.testing.expectEqualStrings("Could not extract archive", s.app.status_notice.?);
}

test "Create Archive rejects mismatched password confirmation before job submission" {
    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    const password_storage = try allocator.alloc(u8, 128);
    const confirmation_storage = try allocator.alloc(u8, 128);
    const paths = try allocator.alloc([]u8, 0);
    s.app.dialog = .{
        .kind = .create_archive,
        .title = "Create Archive",
        .archive_create = .{
            .allocator = allocator,
            .paths = paths,
            .navigation = s.app.navigation_count,
            .password = .{ .storage = password_storage },
            .password_confirm = .{ .storage = confirmation_storage },
        },
    };
    try s.app.dialog.?.edit.text.appendSlice(allocator, "bundle.zip");
    s.app.dialog.?.edit.cursor = s.app.dialog.?.edit.text.items.len;

    const state = &s.app.dialog.?.archive_create.?;
    try std.testing.expect(state.password.insert("first-secret"));
    try std.testing.expect(state.password_confirm.insert("different-secret"));

    @import("app_archive_create.zig").confirm(&s.app);

    try std.testing.expectEqual(@as(usize, 0), s.app.service.archives.len);
    try std.testing.expectEqualStrings("Passwords do not match", s.app.status_notice.?);
    try std.testing.expectEqual(archive_create_dialog.InputFocus.password_confirm, state.input_focus);
    try std.testing.expectEqualStrings("first-secret", state.password.value());
    try std.testing.expectEqualStrings("different-secret", state.password_confirm.value());
}

test "password-protected ZIP creation keeps the passphrase out of user-facing status" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};

    const source = try support.join(allocator, temp, "secret.txt");
    defer allocator.free(source);
    const destination = try support.join(allocator, temp, "destination");
    defer allocator.free(destination);
    try support.writeFile(source, "service encrypted payload");
    try support.makeDirectory(destination);

    const passphrase = "service-only-archive-secret";
    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try std.testing.expect(app_archives.startCreationWithPassphrase(
        &s.app,
        destination,
        "protected.zip",
        &.{source},
        .zip,
        .normal,
        passphrase,
    ));
    try s.until(idle);
    try std.testing.expectEqualStrings("Archive created", s.app.status_notice.?);
    try std.testing.expect(std.mem.indexOf(u8, s.app.status_notice.?, passphrase) == null);

    const created = try support.join(allocator, destination, "protected.zip");
    defer allocator.free(created);
    try std.testing.expect(support.pathExists(created));

    // ZIP directory metadata is visible, but payload bytes and the password
    // are not stored as plaintext in the published archive.
    const archive_bytes = try support.readFile(allocator, created);
    defer allocator.free(archive_bytes);
    try std.testing.expect(std.mem.indexOf(u8, archive_bytes, passphrase) == null);

    var cancel: @import("archive.zig").Cancel = .init(false);
    const no_password_stage = try @import("archive.zig").temporary(allocator, temp);
    defer {
        ops.deleteRecursive(allocator, no_password_stage) catch {};
        allocator.free(no_password_stage);
    }
    try std.testing.expectError(
        error.EncryptedArchive,
        @import("archive.zig").extract(allocator, created, no_password_stage, null, &cancel),
    );
    try std.testing.expectEqual(@as(usize, 0), try countEntries(no_password_stage));

    const correct_password_stage = try @import("archive.zig").temporary(allocator, temp);
    defer {
        ops.deleteRecursive(allocator, correct_password_stage) catch {};
        allocator.free(correct_password_stage);
    }
    try @import("archive.zig").extractWithPassphrase(
        allocator,
        created,
        correct_password_stage,
        null,
        passphrase,
        &cancel,
    );
    const restored = try support.join(allocator, correct_password_stage, "secret.txt");
    defer allocator.free(restored);
    try expectContents(restored, "service encrypted payload");
}


test "a ZIP folder without an explicit directory entry can prepare a drag" {
    var temp_buffer: [256]u8 = undefined;
    const temp = try support.makeTempDir(&temp_buffer);
    defer ops.deleteRecursive(allocator, temp) catch {};
    const archive = try support.join(allocator, temp, "sample.zip");
    defer allocator.free(archive);
    try writeArchive(archive, 1);

    var s: ServiceApp = .{};
    try s.start();
    defer s.stop();

    try showArchive(&s.app, archive, "nested", true);
    _ = try s.app.startArchiveDragExport();
    try s.until(idle);
    var drag = s.app.takeArchiveDragExport() orelse return error.DragNotReady;
    defer drag.deinit();
    try std.testing.expectEqual(@as(usize, 1), drag.paths.items.len);
    try std.testing.expectEqualStrings("nested", std.fs.path.basename(drag.paths.items[0]));
    const payload = try support.join(allocator, drag.paths.items[0], "payload.txt");
    defer allocator.free(payload);
    try expectContents(payload, "payload");

    const dest = try support.join(allocator, temp, "destination");
    defer allocator.free(dest);
    try support.makeDirectory(dest);
    const staging = try allocator.dupe(u8, drag.staging_lease.?.path);
    defer allocator.free(staging);
    try std.testing.expect(@import("app_transfers.zig").submitStagedCopy(&s.app, drag.paths.items, dest, drag.staging_lease.?.resource_id));
    // Drop completion can release the producer immediately after submit.
    // The transfer must still copy the folder and then clean up staging.
    drag.staging_lease.?.deinit();
    drag.staging_lease = null;
    try s.until(struct {
        fn transferDone(app: *App) bool {
            return app.service.transfers.len == 0;
        }
    }.transferDone);
    try std.testing.expectEqualStrings("Item copied", s.app.status_notice.?);
    const copied = try support.join(allocator, dest, "nested/payload.txt");
    defer allocator.free(copied);
    try expectContents(copied, "payload");
    try support.waitForRemoval(staging);
}
