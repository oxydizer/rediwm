//! Focused ZIP creation tests.
const std = @import("std");
const c = @import("c.zig").api;
const a = @import("c_archive");
const archive = @import("archive.zig");
const create = @import("archive_create.zig");
const ops = @import("ops.zig");
const files_tests = @import("../files_tests.zig");

const allocator = std.testing.allocator;

fn path(parent: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ parent, name });
}

fn unlink(pathname: []const u8) void {
    const z = allocator.dupeSentinel(u8, pathname, 0) catch return;
    defer allocator.free(z);
    _ = c.unlink(z);
}

fn countPrivate(parent: []const u8) !usize {
    const z = try allocator.dupeSentinel(u8, parent, 0);
    defer allocator.free(z);
    const dir = c.opendir(z) orelse return error.OpenDirectoryFailed;
    defer _ = c.closedir(dir);
    var count: usize = 0;
    while (true) {
        std.c._errno().* = 0;
        const item = c.readdir(dir) orelse {
            if (std.c._errno().* != 0) return error.ReadDirectoryFailed;
            break;
        };
        const name = std.mem.span(
            @as([*:0]const u8, @ptrCast(&item.*.d_name)),
        );
        if (std.mem.startsWith(u8, name, ".rediwm-create-")) count += 1;
    }
    return count;
}

fn countEntries(parent: []const u8) !usize {
    const z = try allocator.dupeSentinel(u8, parent, 0);
    defer allocator.free(z);
    const dir = c.opendir(z) orelse return error.OpenDirectoryFailed;
    defer _ = c.closedir(dir);
    var count: usize = 0;
    while (true) {
        std.c._errno().* = 0;
        const item = c.readdir(dir) orelse {
            if (std.c._errno().* != 0) return error.ReadDirectoryFailed;
            break;
        };
        const name = std.mem.span(
            @as([*:0]const u8, @ptrCast(&item.*.d_name)),
        );
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        count += 1;
    }
    return count;
}

fn verifyMembers(
    filename: []const u8,
    expected: []const []const u8,
) !void {
    const reader = a.archive_read_new() orelse return error.OutOfMemory;
    defer _ = a.archive_read_free(reader);
    try std.testing.expectEqual(
        @as(c_int, a.ARCHIVE_OK),
        a.archive_read_support_format_zip(reader),
    );
    try std.testing.expectEqual(
        @as(c_int, a.ARCHIVE_OK),
        a.archive_read_support_filter_none(reader),
    );
    const z = try allocator.dupeSentinel(u8, filename, 0);
    defer allocator.free(z);
    try std.testing.expectEqual(
        @as(c_int, a.ARCHIVE_OK),
        a.archive_read_open_filename(reader, z, 65536),
    );

    var found: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var keys = found.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        found.deinit(allocator);
    }
    while (true) {
        var entry: ?*a.struct_archive_entry = null;
        const result = a.archive_read_next_header(reader, &entry);
        if (result == a.ARCHIVE_EOF) break;
        try std.testing.expectEqual(@as(c_int, a.ARCHIVE_OK), result);
        const name = std.mem.span(a.archive_entry_pathname(entry).?);
        try std.testing.expect(!found.contains(name));
        const owned_name = try allocator.dupe(u8, name);
        found.put(allocator, owned_name, {}) catch |err| {
            allocator.free(owned_name);
            return err;
        };
        try std.testing.expectEqual(
            @as(c_int, a.ARCHIVE_OK),
            a.archive_read_data_skip(reader),
        );
    }
    try std.testing.expectEqual(expected.len, found.count());
    for (expected) |name| {
        if (!found.contains(name)) {
            std.debug.print("Missing ZIP member: {s}\n", .{name});
            var keys = found.keyIterator();
            while (keys.next()) |key| {
                std.debug.print("Actual ZIP member: {s}\n", .{key.*});
            }
            return error.TestUnexpectedResult;
        }
    }
}

test "ZIP creation rejects oversized passphrases before opening sources" {
    const passphrase = try allocator.alloc(u8, 4097);
    defer allocator.free(passphrase);
    @memset(passphrase, 'x');
    var cancel: archive.Cancel = .init(false);

    try std.testing.expectError(
        error.InvalidPassphrase,
        create.createTemporaryFormatWithPassphrase(
            allocator,
            "/tmp",
            &.{"/tmp/missing-source"},
            .zip,
            .normal,
            passphrase,
            &cancel,
            null,
        ),
    );
}

test "ZIP creation preserves paths, empty directories and file contents" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};
    try ops.createFolder(allocator, root, "folder");
    const folder = try path(root, "folder");
    defer allocator.free(folder);
    try ops.createFolder(allocator, folder, "empty");
    try ops.createFolder(allocator, folder, "nested");
    const nested = try path(folder, "nested");
    defer allocator.free(nested);

    const nested_file = try path(nested, "Café.txt");
    defer allocator.free(nested_file);
    try files_tests.writeTestFile(nested_file, "Hello from ZIP");
    const root_file = try path(root, "notes.txt");
    defer allocator.free(root_file);
    try files_tests.writeTestFile(root_file, "notes");

    var cancel: archive.Cancel = .init(false);
    var progress: create.Progress = .{};
    for ([_]create.Compression{ .store, .fast, .normal, .best }) |level| {
        const filename = try create.createTemporary(
            allocator,
            root,
            &.{ folder, root_file },
            level,
            &cancel,
            &progress,
        );
        defer {
            unlink(filename);
            allocator.free(filename);
        }
        try verifyMembers(filename, &.{
            "folder/",
            "folder/empty/",
            "folder/nested/",
            "folder/nested/Café.txt",
            "notes.txt",
        });

        const stage = try archive.temporary(allocator, root);
        defer {
            ops.deleteRecursive(allocator, stage) catch {};
            allocator.free(stage);
        }
        try archive.extract(allocator, filename, stage, null, &cancel);
        const restored = try path(stage, "folder/nested/Café.txt");
        defer allocator.free(restored);
        var content: [64]u8 = undefined;
        try std.testing.expectEqualStrings(
            "Hello from ZIP",
            try files_tests.readTestFile(restored, &content),
        );
    }
    try std.testing.expectEqual(
        @as(u64, 5 * 4),
        progress.entries_completed.load(.acquire),
    );
    try std.testing.expectEqual(
        @as(u64, ("Hello from ZIP".len + "notes".len) * 4),
        progress.bytes_processed.load(.acquire),
    );
}

test "AES-256 ZIP creation indexes metadata and extracts only with the right password" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};

    const note = try path(root, "secret.txt");
    defer allocator.free(note);
    try files_tests.writeTestFile(note, "confidential archive contents");

    var cancel: archive.Cancel = .init(false);
    const filename = create.createTemporaryFormatWithPassphrase(
        allocator,
        root,
        &.{note},
        .zip,
        .normal,
        "correct horse battery staple",
        &cancel,
        null,
    ) catch |err| {
        if (err == error.EncryptionUnavailable) return error.SkipZigTest;
        return err;
    };
    defer {
        unlink(filename);
        allocator.free(filename);
    }

    // Directory metadata remains browseable without revealing file contents.
    const index = try archive.Index.read(allocator, filename, &cancel);
    defer {
        var owned = index;
        owned.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), index.entries.len);
    try std.testing.expectEqualStrings("secret.txt", index.entries[0].path);

    const no_password_stage = try archive.temporary(allocator, root);
    defer {
        ops.deleteRecursive(allocator, no_password_stage) catch {};
        allocator.free(no_password_stage);
    }
    try std.testing.expectError(
        error.EncryptedArchive,
        archive.extract(allocator, filename, no_password_stage, null, &cancel),
    );
    try std.testing.expectEqual(@as(usize, 0), try countEntries(no_password_stage));

    const wrong_password_stage = try archive.temporary(allocator, root);
    defer {
        ops.deleteRecursive(allocator, wrong_password_stage) catch {};
        allocator.free(wrong_password_stage);
    }
    try std.testing.expectError(
        error.InvalidPassphrase,
        archive.extractWithPassphrase(
            allocator,
            filename,
            wrong_password_stage,
            null,
            "incorrect password",
            &cancel,
        ),
    );
    // A failed authentication attempt must not leave even an empty member
    // or partially written plaintext behind in the caller-owned staging dir.
    try std.testing.expectEqual(@as(usize, 0), try countEntries(wrong_password_stage));

    const restored_stage = try archive.temporary(allocator, root);
    defer {
        ops.deleteRecursive(allocator, restored_stage) catch {};
        allocator.free(restored_stage);
    }
    try archive.extractWithPassphrase(
        allocator,
        filename,
        restored_stage,
        null,
        "correct horse battery staple",
        &cancel,
    );
    const restored = try path(restored_stage, "secret.txt");
    defer allocator.free(restored);
    var bytes: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "confidential archive contents",
        try files_tests.readTestFile(restored, &bytes),
    );
}

test "ZIP stores symbolic links without following their targets" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};

    const target = try path(root, "target.txt");
    defer allocator.free(target);
    try files_tests.writeTestFile(target, "target");
    const link = try path(root, "link.txt");
    defer allocator.free(link);
    const link_z = try allocator.dupeSentinel(u8, link, 0);
    defer allocator.free(link_z);
    try std.testing.expectEqual(@as(c_int, 0), c.symlink("target.txt", link_z));

    var cancel: archive.Cancel = .init(false);
    const filename = try create.createTemporary(
        allocator,
        root,
        &.{link},
        .normal,
        &cancel,
        null,
    );
    defer {
        unlink(filename);
        allocator.free(filename);
    }
    try verifyMembers(filename, &.{"link.txt"});
    const index = try archive.Index.read(allocator, filename, &cancel);
    defer {
        var owned = index;
        owned.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), index.entries.len);
    try std.testing.expect(index.entries[0].link);
}

test "ZIP rejects duplicate roots and a destination inside selected folder" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};
    try ops.createFolder(allocator, root, "one");
    try ops.createFolder(allocator, root, "output");
    const one = try path(root, "one");
    defer allocator.free(one);
    const output = try path(root, "output");
    defer allocator.free(output);
    const note = try path(root, "note.txt");
    defer allocator.free(note);
    try files_tests.writeTestFile(note, "hello");

    var cancel: archive.Cancel = .init(false);
    try std.testing.expectError(
        error.DuplicateArchiveMember,
        create.createTemporary(
            allocator,
            output,
            &.{ note, note },
            .normal,
            &cancel,
            null,
        ),
    );
    try std.testing.expectError(
        error.ArchiveDestinationInsideSource,
        create.createTemporary(
            allocator,
            output,
            &.{root},
            .normal,
            &cancel,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countPrivate(output));
}

test "ZIP cancellation and missing sources leave no temporary archive" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};
    const note = try path(root, "note.txt");
    defer allocator.free(note);
    try files_tests.writeTestFile(note, "hello");
    const missing = try path(root, "missing.txt");
    defer allocator.free(missing);

    var cancel: archive.Cancel = .init(true);
    try std.testing.expectError(
        error.Cancelled,
        create.createTemporary(
            allocator,
            root,
            &.{note},
            .normal,
            &cancel,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countPrivate(root));

    try std.testing.expectError(
        error.Cancelled,
        create.createTemporaryFormatWithPassphrase(
            allocator,
            root,
            &.{note},
            .zip,
            .normal,
            "archive-cancellation-secret",
            &cancel,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countPrivate(root));

    cancel.store(false, .release);
    try std.testing.expectError(
        error.StatFailed,
        create.createTemporary(
            allocator,
            root,
            &.{missing},
            .normal,
            &cancel,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countPrivate(root));
}

test "ZIP rejects absolute and escaping symlink targets" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};

    var cancel: archive.Cancel = .init(false);
    const link = try path(root, "unsafe-link");
    defer allocator.free(link);
    const link_z = try allocator.dupeSentinel(u8, link, 0);
    defer allocator.free(link_z);

    for ([_][:0]const u8{
        "/etc/passwd",
        "../outside.txt",
        "a\\b",
        "x:y",
    }) |target| {
        try std.testing.expectEqual(
            @as(c_int, 0),
            c.symlink(target, link_z),
        );
        try std.testing.expectError(
            error.UnsafeArchivePath,
            create.createTemporary(
                allocator,
                root,
                &.{link},
                .normal,
                &cancel,
                null,
            ),
        );
        unlink(link);
        try std.testing.expectEqual(
            @as(usize, 0),
            try countPrivate(root),
        );
    }
}

test "ZIP rejects symbolic link cycles before returning an archive" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};

    const first = try path(root, "first");
    defer allocator.free(first);
    const second = try path(root, "second");
    defer allocator.free(second);
    const first_z = try allocator.dupeSentinel(u8, first, 0);
    defer allocator.free(first_z);
    const second_z = try allocator.dupeSentinel(u8, second, 0);
    defer allocator.free(second_z);

    try std.testing.expectEqual(
        @as(c_int, 0),
        c.symlink("second", first_z),
    );
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.symlink("first", second_z),
    );

    var cancel: archive.Cancel = .init(false);
    try std.testing.expectError(
        error.UnsafeArchivePath,
        create.createTemporary(
            allocator,
            root,
            &.{ first, second },
            .normal,
            &cancel,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countPrivate(root));
}

test "ZIP rejects output directory aliases inside a selected folder" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};

    try ops.createFolder(allocator, root, "source");
    const source = try path(root, "source");
    defer allocator.free(source);
    try ops.createFolder(allocator, source, "output");
    const output = try path(source, "output");
    defer allocator.free(output);

    const alias = try path(root, "alias");
    defer allocator.free(alias);
    const alias_z = try allocator.dupeSentinel(u8, alias, 0);
    defer allocator.free(alias_z);
    const output_z = try allocator.dupeSentinel(u8, output, 0);
    defer allocator.free(output_z);
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.symlink(output_z, alias_z),
    );

    var cancel: archive.Cancel = .init(false);
    try std.testing.expectError(
        error.ArchiveDestinationInsideSource,
        create.createTemporary(
            allocator,
            alias,
            &.{source},
            .normal,
            &cancel,
            null,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), try countPrivate(output));
}

test "TAR.GZ creation writes a readable gzip-compressed tar archive" {
    var buf: [256]u8 = undefined;
    const root = try files_tests.makeTestDir(&buf);
    defer ops.deleteRecursive(allocator, root) catch {};

    const source = try path(root, "notes.txt");
    defer allocator.free(source);
    try files_tests.writeTestFile(source, "TAR.GZ payload");

    var cancel: archive.Cancel = .init(false);
    const filename = try create.createTemporaryFormat(
        allocator,
        root,
        &.{source},
        .tar_gz,
        .best,
        &cancel,
        null,
    );
    defer {
        unlink(filename);
        allocator.free(filename);
    }

    const index = try archive.Index.read(allocator, filename, &cancel);
    defer {
        var owned = index;
        owned.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), index.entries.len);
    try std.testing.expectEqualStrings("notes.txt", index.entries[0].path);
    try std.testing.expectEqual(@as(i64, "TAR.GZ payload".len), index.entries[0].bytes);

    const stage = try archive.temporary(allocator, root);
    defer {
        ops.deleteRecursive(allocator, stage) catch {};
        allocator.free(stage);
    }
    try archive.extract(allocator, filename, stage, null, &cancel);
    const restored = try path(stage, "notes.txt");
    defer allocator.free(restored);
    var content: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "TAR.GZ payload",
        try files_tests.readTestFile(restored, &content),
    );
}
