const std = @import("std");
const testing = std.testing;
const journal = @import("journal.zig");
const filters = @import("filters.zig");

test "fragmented journal stream keeps complete multi-line records across a bad line" {
    var stream = try journal.Journal.init(testing.io);
    defer stream.deinit();
    try stream.feed("bad\n{\"__REALTIME_TIMESTAMP\":\"1000000\",\"_TRANSPORT\":\"kernel\",\"MESSAGE\":\"disk");
    try testing.expectEqual(0, stream.count);
    try stream.feed("\\nfailed\",\"PRIORITY\":\"3\"}\n");
    try testing.expectEqual(1, stream.skipped);
    const entry = stream.get(0).?;
    try testing.expectEqual(.kernel, entry.source);
    try testing.expectEqual(.err, entry.level);
    try testing.expectEqualStrings("disk\nfailed", entry.message);
}

test "filter source, owner, process, time and regex together" {
    const entry = try journal.Entry.parse(
        \\{"__REALTIME_TIMESTAMP":"3000000","_UID":"1000","_SYSTEMD_USER_UNIT":"app-editor.scope","_COMM":"editor","MESSAGE":[83,97,118,101,100],"PRIORITY":"4"}
    , 10, 1000);
    defer entry.deinit();
    try testing.expect(entry.matches(.personal) and entry.matches(.applications));
    var filter: filters.Filter = .{ .source = .applications, .process = "editor", .level = .warning, .range = .hour, .query = "^sav(ed|ing)$", .regex = true };
    var pattern = try filters.Regex.init(filter.query);
    defer pattern.deinit();
    try testing.expect(filter.accepts(&entry, 3603, &pattern));
    try testing.expect(!filter.accepts(&entry, 3604, &pattern));
    filter.process = "other";
    try testing.expect(!filter.accepts(&entry, 4, &pattern));
    try testing.expectError(error.InvalidRegex, filters.Regex.init("["));
}

test "update and compositor diagnostics are separate from general service output" {
    const updates = try journal.Entry.parse(
        \\{"__REALTIME_TIMESTAMP":"3000000","_SYSTEMD_UNIT":"packagekit.service","MESSAGE":"Installed"}
    , 1, 1000);
    defer updates.deinit();
    try testing.expect(updates.matches(.updates));
    const compositor = try journal.Entry.parse(
        \\{"__REALTIME_TIMESTAMP":"3000000","_COMM":"rediwm","MESSAGE":"render"}
    , 2, 1000);
    defer compositor.deinit();
    try testing.expect(compositor.matches(.rediwm));
}

test "private export masks common credentials and identifiers without altering the original" {
    const entry = try journal.Entry.parse(
        \\{"__REALTIME_TIMESTAMP":"1000000","_COMM":"client","MESSAGE":"GET https://joe:abc@host/ token=abcd password=\"hello world\" /home/alex/dir 10.2.3.4 user@example.org Authorization: Bearer abc123"}
    , 5, 1000);
    defer entry.deinit();
    var pattern = try filters.redactor();
    defer pattern.deinit();
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    try filters.writeEntry(&output.writer, &entry, &pattern);
    try testing.expect(std.mem.indexOf(u8, output.written(), "GET") != null);
    for ([_][]const u8{ "joe", "abc", "hello", "world", "alex", "10.2", "example", "Bearer" }) |value| try testing.expect(std.mem.indexOf(u8, output.written(), value) == null);
    try testing.expect(std.mem.indexOf(u8, entry.message, "hello world") != null);
}

test "package timestamps honor the logged time zone" {
    const parse = @import("local.zig").packageTime;
    try testing.expectEqual(@as(?i64, 0), parse("[1970-01-01T13:00:00+1300] [ALPM] installed example"));
    try testing.expectEqual(@as(?i64, null), parse("no time"));
}

test "quoted credential fields are each masked even without a preceding header" {
    var pattern = try filters.redactor();
    defer pattern.deinit();
    for ([_][]const u8{
        "{\"Authorization\":\"Basic TEST_AUTH\"}",
        "{\"Cookie\" : \"sessionid=TEST_COOKIE; another=TEST_MORE\"}",
        "{\"Set-Cookie\":\"sessionid=TEST_SET; HttpOnly\"}",
    }) |message| {
        const entry = try journal.Entry.fromText(0, 1, "client", message, false);
        defer entry.deinit();
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        try filters.writeEntry(&output.writer, &entry, &pattern);
        try testing.expect(std.mem.indexOf(u8, output.written(), "TEST_") == null);
        try testing.expect(std.mem.indexOf(u8, output.written(), "[redacted]") != null);
    }
}

test "session log follows a missing parent and a gap during rotation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const name = "state/session.log";
    var stream = try journal.Journal.init(testing.io);
    defer stream.deinit();
    var logs = @import("local.zig").Logs{ .tails = .{
        .{ .path = try std.fs.path.join(std.heap.c_allocator, &.{ root, name }), .kind = .session },
        .{ .path = null, .kind = .pacman },
        .{ .path = null, .kind = .dpkg },
    } };
    defer logs.deinit();
    logs.start(&stream, true);
    try tmp.dir.createDir(testing.io, "state", .default_dir);
    try testing.expect(!logs.drain(&stream));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "first\n" });
    try testing.expect(logs.drain(&stream));
    try tmp.dir.rename(name, tmp.dir, "state/old", testing.io);
    // Consume the rename before the replacement exists.
    try testing.expect(!logs.drain(&stream));
    const replacement = try tmp.dir.createFile(testing.io, name, .{});
    defer replacement.close(testing.io);
    try replacement.writeStreamingAll(testing.io, "second\n");
    try testing.expect(logs.drain(&stream));
    try replacement.writeStreamingAll(testing.io, "third\n");
    try testing.expect(logs.drain(&stream));
    try testing.expectEqual(3, stream.count);
    try testing.expectEqualStrings("second", stream.get(1).?.message);
    try testing.expectEqualStrings("third", stream.get(2).?.message);
}
