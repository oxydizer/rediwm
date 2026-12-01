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

fn compareApp(old: []const u8, new: []const u8) !App {
    var app = try App.init(io);
    errdefer app.deinit();
    app.w = 1000;
    app.h = 500;
    app.strip_in_titlebar = true;
    const tab = app.current();
    try tab.doc.insert(new);
    tab.doc.move(0, false);
    tab.compare = try @import("compare.zig").Compare.init(std.heap.c_allocator, old, "main (abc1234)");
    return app;
}

/// The row showing new line `text`, by its first bytes.
fn rowOf(app: *App, text: []const u8) !@import("view.zig").Row {
    for (app.rows.items) |row| {
        const seg = row.line.seg;
        if (std.mem.startsWith(u8, app.current().doc.text.items[seg.start..seg.text_end], text)) return row;
    }
    return error.NoRow;
}

test "deleted lines open a gap in the document's pane, so unchanged lines stand level" {
    var app = try compareApp("gone 1\ngone 2\nkept one\nkept two\nmiddle\nkept three\n", "kept one\nkept two\nkept three\n");
    defer app.deinit();
    const pt = app.port();
    pt.clamp();
    pt.visible(&app.rows);
    const first = try rowOf(&app, "kept one");
    const line_h = first.line.textHeight();
    // Two lines gone above it: a gap of their height, and it sits where the
    // old pane has it (third line).
    try std.testing.expectEqual(2 * line_h, first.line.above);
    try std.testing.expectEqual(2 * line_h, first.y + first.line.above);
    // One gone between "kept two" and "kept three".
    const third = try rowOf(&app, "kept three");
    try std.testing.expectEqual(line_h, third.line.above);
    try std.testing.expectEqual(5 * line_h, third.y + third.line.above);
}

test "the diff follows typing, and the header steps between changes and closes" {
    var app = try compareApp("a\nb\nc\nd\ne\n", "a\nB\nc\nd\nE\n");
    defer app.deinit();
    const tab = app.current();
    _ = app.port();
    try std.testing.expectEqual(@as(usize, 2), tab.compare.?.hunks().len);
    // Undo the first change by typing: one change left.
    tab.doc.move(2, false);
    tab.doc.move(3, true);
    try tab.doc.insert("b");
    _ = app.port();
    try std.testing.expectEqual(@as(usize, 1), tab.compare.?.hunks().len);

    const compare_view = @import("compare_view.zig");
    tab.doc.move(0, false);
    compare_view.act(&app, .next);
    try std.testing.expectEqual(@as(usize, 8), tab.doc.cursor);
    compare_view.act(&app, .close);
    try std.testing.expect(tab.compare == null);
}
