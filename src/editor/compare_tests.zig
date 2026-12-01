//! Opening a file side by side with another version: the handoff from Files
//! (a private copy it names `rediwm-files-compare-*`) is read and removed,
//! a file named by hand is only read, and the compare reaches the file's tab
//! once it has loaded.

const std = @import("std");
const c = @import("../files/c.zig").api;
const App = @import("app.zig").App;

const io = std.testing.io;

fn write(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
}

fn exists(path: []const u8) bool {
    const z = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.c_allocator.free(z);
    return c.access(z, c.F_OK) == 0;
}

test "a file opens beside its other version, and Files' copy is removed once read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try write(tmp.dir, "notes.txt", "one\ntwo changed\nthree\n");
    try write(tmp.dir, "rediwm-files-compare-test", "one\ntwo\nthree\n");
    try write(tmp.dir, "by-hand.txt", "one\n");
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/notes.txt", .{root});
    defer std.testing.allocator.free(path);
    const handoff = try std.fmt.allocPrint(std.testing.allocator, "{s}/rediwm-files-compare-test", .{root});
    defer std.testing.allocator.free(handoff);
    const by_hand = try std.fmt.allocPrint(std.testing.allocator, "{s}/by-hand.txt", .{root});
    defer std.testing.allocator.free(by_hand);

    var app = try App.init(io);
    defer app.deinit();
    app.openComparing(path, handoff, "main (abc1234)");
    try std.testing.expect(!exists(handoff));

    // The load runs on the editor's operation thread.
    var tries: usize = 0;
    while (app.current().path == null) : (tries += 1) {
        if (tries > 400) return error.NeverLoaded;
        app.sync();
        _ = c.usleep(5_000);
    }
    const tab = app.current();
    const cmp = tab.compare orelse return error.NoCompare;
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", cmp.old);
    try std.testing.expectEqualStrings("main (abc1234)", cmp.label);
    cmp.refresh(tab.doc.text.items, tab.doc.revision);
    try std.testing.expectEqual(@as(usize, 1), cmp.hunks().len);
    try std.testing.expectEqual(@as(usize, 0), app.pending_compares.items.len);

    // The same file again, compared by hand with another: its tab takes the
    // new compare, and a file not from Files stays where it is.
    app.openComparing(path, by_hand, "by hand");
    try std.testing.expectEqualStrings("one\n", app.current().compare.?.old);
    try std.testing.expect(exists(by_hand));
}
