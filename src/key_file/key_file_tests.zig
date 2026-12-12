const std = @import("std");
const testing = std.testing;
const ini = @import("mod.zig");

test "raw INI edits preserve comments, CRLF, unrelated sections and final bytes" {
    const a = testing.allocator;
    const content = "global = value # literal\r\n; ignored=1\r\n[Settings]\r\n key = first\r\n# keep\r\n[Other]\r\nkey=other\r\n[Settings]\r\nkey=last=x\r\nempty=";
    try testing.expectEqualStrings("value # literal", ini.get(content, "", "global").?);
    try testing.expectEqualStrings("last=x", ini.get(content, "Settings", "key").?);
    try testing.expectEqualStrings("", ini.get(content, "Settings", "empty").?);
    try testing.expect(ini.get(content, "", "ignored") == null);
    const edited = try ini.set(a, content, "Settings", "key", .{ .raw = "new" });
    defer a.free(edited);
    try testing.expectEqualStrings("global = value # literal\r\n; ignored=1\r\n[Settings]\r\nkey=new\r\n# keep\r\n[Other]\r\nkey=other\r\n[Settings]\r\nempty=", edited);
    const removed = try ini.set(a, edited, "Settings", "key", null);
    defer a.free(removed);
    try testing.expectEqualStrings("other", ini.get(removed, "Other", "key").?);
    try testing.expect(ini.get(removed, "Settings", "key") == null);
    const created = try ini.set(a, "[Settings]", "Settings", "name", .{ .string = " X " });
    defer a.free(created);
    try testing.expectEqualStrings("[Settings]\nname=\\sX\\s\n", created);
}

test "writer rejects structural injection and handles string and list escapes separately" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidSection, ini.set(a, "", "Bad]\n[Other", "x", .{ .raw = "yes" }));
    try testing.expectError(error.InvalidKey, ini.set(a, "", "Group", "x=y", .{ .raw = "yes" }));
    try testing.expectError(error.InvalidValue, ini.set(a, "", "Group", "x", .{ .raw = "bad\nkey=value" }));
    try testing.expectError(error.InvalidValue, ini.set(a, "", "Group", "x", .{ .string = "bad\x00text" }));
    var writer = ini.Writer.init(a);
    defer writer.deinit();
    const name = " a ; b\\c\t\n\r  ";
    const words = [_][]const u8{ "a;b", "slash\\", "x\\;y", "", " two words ", "" };
    try writer.section(ini.DesktopEntry.section);
    try writer.put("Type", .{ .raw = "Application" });
    try writer.put("Name", .{ .string = name });
    try writer.put("Keywords", .{ .list = &words });
    const data = try writer.toOwnedSlice();
    defer a.free(data);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const entry = (try ini.DesktopEntry.application(arena.allocator(), data, .{})).?;
    try testing.expectEqualStrings(name, entry.name.?);
    var list = entry.keywords;
    for (words) |word| try testing.expectEqualStrings(word, (try list.next(arena.allocator())).?);
    try testing.expect(list.nextRaw() == null);
    try testing.expectEqualStrings("a\\q\\", try ini.unescape(arena.allocator(), "a\\q\\"));
}

test "locale fallback ignores other territories, modifiers and non-localisable keys" {
    const content =
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Default
        \\Name[sr]=Language
        \\Name[sr@latin]=Modifier
        \\Name[sr_RS]=Country
        \\Name[sr_RS@latin]=Exact
        \\GenericName[fr]=Wrong
        \\Comment[fr]=Wrong
        \\Comment[sr@latin]=Read\sfiles
        \\Icon[sr]=local
        \\Icon=base
        \\Keywords[sr]=one\;two;three
        \\Keywords=other;
        \\Exec=viewer %F
        \\Exec[sr]=wrong
        \\OnlyShowIn=RediWM;
        \\MimeType=text/plain;image/png;
        \\[Desktop Action Other]
        \\Name=Other
        \\Exec=wrong
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "sr_RS.UTF-8@latin", "sr-RS@other", "sr_ME@latin", "sr", "en" }, [_][]const u8{ "Exact", "Country", "Modifier", "Language", "Default" }) |locale, expected| {
        const entry = (try ini.DesktopEntry.application(a, content, .parse(locale))).?;
        try testing.expectEqualStrings(expected, entry.name.?);
        try testing.expect(entry.generic_name == null);
        try testing.expectEqualStrings("viewer %F", entry.exec.?);
        try testing.expect(entry.visibleIn("Other:rediwm"));
        try testing.expect(!entry.visibleIn("Other"));
    }
    const entry = (try ini.DesktopEntry.application(a, content, .parse("sr_RS@latin"))).?;
    try testing.expectEqualStrings("Read files", entry.comment.?);
    try testing.expectEqualStrings("local", entry.icon.?);
    var words = entry.keywords;
    try testing.expectEqualStrings("one;two", (try words.next(a)).?);
    try testing.expectEqualStrings("three", (try words.next(a)).?);
    var types = entry.mime_types;
    try testing.expectEqualStrings("text/plain", types.nextRaw().?);
    try testing.expectEqualStrings("image/png", types.nextRaw().?);
    try testing.expect((try ini.DesktopEntry.application(a, "[Desktop Entry]\nType=Application\nName[it]=Solo\n", .{})) == null);
    try testing.expect((try ini.DesktopEntry.application(a, "[Desktop Entry]\nType=Application\n[bad\nName=Wrong", .{})) == null);
}

test "mimeapps groups preserve ordered IDs and unrelated types" {
    const a = testing.allocator;
    const file: ini.MimeApps = .{ .content =
        \\[Default Applications]
        \\text/plain=first.desktop;fallback.desktop
        \\image/jpeg=photos.desktop;
        \\[Added Associations]
        \\text/plain=extra.desktop;
        \\[Removed Associations]
        \\text/plain=old.desktop;
    };
    var defaults = file.ids(.defaults, "text/plain");
    try testing.expectEqualStrings("first.desktop", defaults.nextRaw().?);
    try testing.expectEqualStrings("fallback.desktop", defaults.nextRaw().?);
    try testing.expect(defaults.nextRaw() == null);
    const changed = try file.set(a, .defaults, "text/plain", &.{ "new.desktop", "first.desktop" });
    defer a.free(changed);
    const result: ini.MimeApps = .{ .content = changed };
    try testing.expectEqualStrings("new.desktop;first.desktop;", result.ids(.defaults, "text/plain").raw);
    try testing.expectEqualStrings("photos.desktop;", result.ids(.defaults, "image/jpeg").raw);
    try testing.expectEqualStrings("extra.desktop;", result.ids(.added, "text/plain").raw);
    try testing.expectEqualStrings("old.desktop;", result.ids(.removed, "text/plain").raw);
    const removed = try result.set(a, .added, "text/plain", &.{});
    defer a.free(removed);
    var additions = (ini.MimeApps{ .content = removed }).entries(.added);
    try testing.expect(additions.next() == null);
}

test "the first available MIME choice wins, even if the bundled app lacks a desktop file" {
    const installed = struct {
        fn check(id: []const u8) bool {
            return std.mem.eql(u8, id, "vim.desktop");
        }
    }.check;
    const bundled = "rediwm-editor.desktop";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "gone.desktop;", "gone.desktop;rediwm-editor.desktop;", "rediwm-editor.desktop;vim.desktop" }) |raw| {
        try testing.expectEqualStrings(bundled, (try ini.MimeApps.preferred(a, .{ .raw = raw }, bundled, installed)).?);
    }
    const file: ini.MimeApps = .{ .content = "[Default Applications]\ntext/plain=gone.desktop;; vim.desktop;other.desktop;" };
    try testing.expectEqualStrings("vim.desktop", (try ini.MimeApps.preferred(a, file.ids(.defaults, "text/plain"), bundled, installed)).?);
    try testing.expect(try ini.MimeApps.preferred(a, file.ids(.defaults, "image/png"), null, installed) == null);
}
