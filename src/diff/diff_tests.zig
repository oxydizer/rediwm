const std = @import("std");
const lines = @import("lines.zig");
const words = @import("words.zig");
const unified = @import("unified.zig");
const myers = @import("myers.zig");

const gpa = std.testing.allocator;

/// Checks that `d` describes `a` -> `b`: unchanged lines pair up equal, in
/// order, and the hunks cover everything else exactly once.
fn expectValid(d: lines.Diff, a: []const u8, b: []const u8) !void {
    var ai: usize = 0;
    var bi: usize = 0;
    for (d.hunks, 0..) |h, n| {
        try std.testing.expect(h.a_len + h.b_len > 0);
        try std.testing.expect(h.a >= ai and h.b >= bi);
        try std.testing.expectEqual(h.a - ai, h.b - bi);
        if (n > 0) try std.testing.expect(h.a > ai);
        while (ai < h.a) : ({
            ai += 1;
            bi += 1;
        }) try std.testing.expectEqualStrings(d.a_lines[ai].bytes(a), d.b_lines[bi].bytes(b));
        ai += h.a_len;
        bi += h.b_len;
    }
    try std.testing.expectEqual(d.a_lines.len - ai, d.b_lines.len - bi);
    while (ai < d.a_lines.len) : ({
        ai += 1;
        bi += 1;
    }) try std.testing.expectEqualStrings(d.a_lines[ai].bytes(a), d.b_lines[bi].bytes(b));
}

/// Edits of a minimal difference: lines in either text minus twice the
/// longest common subsequence, by dynamic programming.
fn minimalEdits(a: []const lines.Line, at: []const u8, b: []const lines.Line, bt: []const u8) !usize {
    const row = try gpa.alloc(usize, b.len + 1);
    defer gpa.free(row);
    @memset(row, 0);
    for (a) |la| {
        var diag: usize = 0;
        for (b, 0..) |lb, j| {
            const up = row[j + 1];
            row[j + 1] = if (std.mem.eql(u8, la.bytes(at), lb.bytes(bt))) diag + 1 else @max(row[j], up);
            diag = up;
        }
    }
    return a.len + b.len - 2 * row[b.len];
}

fn randomText(random: std.Random, buf: *std.ArrayList(u8), max_lines: usize, alphabet: usize) !void {
    buf.clearRetainingCapacity();
    const n = random.uintLessThan(usize, max_lines + 1);
    for (0..n) |_| {
        try buf.append(gpa, 'a' + random.uintLessThan(u8, @intCast(alphabet)));
        try buf.append(gpa, '\n');
    }
    // Sometimes no final line break.
    if (buf.items.len > 0 and random.boolean()) _ = buf.pop();
}

test "random texts: every result is valid, and minimal without a cost limit" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1ff);
    const random = prng.random();
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    for (0..3000) |round| {
        try randomText(random, &a, 40, 2 + round % 6);
        try randomText(random, &b, 40, 2 + round % 6);
        for ([_]bool{ false, true }) |slide| {
            var d = try lines.diff(gpa, a.items, b.items, .{ .max_cost = std.math.maxInt(usize), .slide = slide });
            defer d.deinit(gpa);
            try expectValid(d, a.items, b.items);
            try std.testing.expect(d.minimal);
            const s = d.stat();
            try std.testing.expectEqual(try minimalEdits(d.a_lines, a.items, d.b_lines, b.items), s.added + s.removed);
        }
    }
}

test "random texts: the cost limit gives up minimality, never validity" {
    var prng = std.Random.DefaultPrng.init(0xc057);
    const random = prng.random();
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    var approximate: usize = 0;
    for (0..2000) |round| {
        try randomText(random, &a, 120, 2 + round % 10);
        try randomText(random, &b, 120, 2 + round % 10);
        var d = try lines.diff(gpa, a.items, b.items, .{ .max_cost = 1 + round % 4 });
        defer d.deinit(gpa);
        try expectValid(d, a.items, b.items);
        if (!d.minimal) approximate += 1;
    }
    // The heuristic really ran.
    try std.testing.expect(approximate > 100);
}

test "texts with a shared middle and edits at both ends" {
    const same = comptime blk: {
        var text: []const u8 = "";
        for (0..50) |_| text = text ++ "same\n";
        break :blk text;
    };
    const a = "head\n" ++ same ++ "tail\n";
    const b = "HEAD\n" ++ same ++ "tail\nmore\n";
    var d = try lines.diff(gpa, a, b, .{});
    defer d.deinit(gpa);
    try expectValid(d, a, b);
    try std.testing.expectEqual(@as(usize, 2), d.hunks.len);
    try std.testing.expectEqual(lines.Hunk{ .a = 0, .a_len = 1, .b = 0, .b_len = 1 }, d.hunks[0]);
    try std.testing.expectEqual(lines.Kind.changed, d.hunks[0].kind());
    try std.testing.expectEqual(lines.Hunk{ .a = 52, .a_len = 0, .b = 52, .b_len = 1 }, d.hunks[1]);
    try std.testing.expectEqual(lines.Kind.added, d.hunks[1].kind());
}

test "empty texts, a missing final line break and CRLF lines" {
    {
        var d = try lines.diff(gpa, "", "", .{});
        defer d.deinit(gpa);
        try std.testing.expect(d.identical());
    }
    {
        var d = try lines.diff(gpa, "", "one\ntwo", .{});
        defer d.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), d.hunks.len);
        try std.testing.expectEqual(lines.Kind.added, d.hunks[0].kind());
        try std.testing.expectEqualStrings("two", d.b_lines[1].content("one\ntwo"));
        try std.testing.expect(!d.b_lines[1].hasBreak("one\ntwo"));
    }
    {
        // Adding the final line break changes that line, as in Git.
        var d = try lines.diff(gpa, "x\ny", "x\ny\n", .{});
        defer d.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), d.hunks.len);
        try std.testing.expectEqual(lines.Hunk{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }, d.hunks[0]);
    }
    {
        const a = "a\r\nb\r\n";
        var d = try lines.diff(gpa, a, "a\r\nc\r\n", .{});
        defer d.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), d.hunks.len);
        try std.testing.expectEqualStrings("b", d.a_lines[1].content(a));
    }
}

test "an added function takes the blank line after it, not the one before" {
    const a =
        \\fn one() {
        \\}
        \\
        \\fn three() {
        \\}
        \\
    ;
    const b =
        \\fn one() {
        \\}
        \\
        \\fn two() {
        \\}
        \\
        \\fn three() {
        \\}
        \\
    ;
    var d = try lines.diff(gpa, a, b, .{});
    defer d.deinit(gpa);
    try expectValid(d, a, b);
    try std.testing.expectEqual(@as(usize, 1), d.hunks.len);
    // "fn two() {", "}", "" — starting at line 3 (0-based).
    try std.testing.expectEqual(lines.Hunk{ .a = 3, .a_len = 0, .b = 3, .b_len = 3 }, d.hunks[0]);
}

test "a closing brace added inside a block slides down to the end" {
    const a = "if (x) {\n  a();\n}\n";
    const b = "if (x) {\n  a();\n}\nif (y) {\n  a();\n}\n";
    var d = try lines.diff(gpa, a, b, .{});
    defer d.deinit(gpa);
    try expectValid(d, a, b);
    try std.testing.expectEqual(@as(usize, 1), d.hunks.len);
    try std.testing.expectEqual(lines.Hunk{ .a = 3, .a_len = 0, .b = 3, .b_len = 3 }, d.hunks[0]);
}

test "unified output matches git's format" {
    const a = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n";
    const b = "1\n2\nthree\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\nsixteen";
    var d = try lines.diff(gpa, a, b, .{});
    defer d.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try unified.write(gpa, &out.writer, d, a, b, 3, .{ .a = "a/n", .b = "b/n" });
    try std.testing.expectEqualStrings(
        \\--- a/n
        \\+++ b/n
        \\@@ -1,6 +1,6 @@
        \\ 1
        \\ 2
        \\-3
        \\+three
        \\ 4
        \\ 5
        \\ 6
        \\@@ -13,3 +13,4 @@
        \\ 13
        \\ 14
        \\ 15
        \\+sixteen
        \\\ No newline at end of file
        \\
    , out.written());

    // Hunks six lines apart share one group with three lines of context.
    const close = "1\n2\nthree\n4\n5\n6\n7\n8\nnine\n10\n";
    var d2 = try lines.diff(gpa, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", close, .{});
    defer d2.deinit(gpa);
    const gs = try unified.groups(gpa, d2, 3);
    defer gpa.free(gs);
    try std.testing.expectEqual(@as(usize, 1), gs.len);
    try std.testing.expectEqual(unified.Group{ .first = 0, .end = 2, .a = 0, .a_len = 10, .b = 0, .b_len = 10 }, gs[0]);
    // Pure insertion at the top names line 0.
    var d3 = try lines.diff(gpa, "x\n", "new\nx\n", .{});
    defer d3.deinit(gpa);
    var out3: std.Io.Writer.Allocating = .init(gpa);
    defer out3.deinit();
    try unified.write(gpa, &out3.writer, d3, "x\n", "new\nx\n", 0, null);
    try std.testing.expectEqualStrings("@@ -0,0 +1 @@\n+new\n", out3.written());
}

test "changed words inside a line" {
    const a = "let total = price * count;";
    const b = "let total = price * quantity + tax;";
    var w = try words.diff(gpa, a, b, .{});
    defer w.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), w.a.len);
    try std.testing.expectEqualStrings("count", a[w.a[0].start..][0..w.a[0].len]);
    try std.testing.expectEqual(@as(usize, 1), w.b.len);
    try std.testing.expectEqualStrings("quantity + tax", b[w.b[0].start..][0..w.b[0].len]);

    // UTF-8 letters stay whole.
    const u = "naïve café";
    const v = "naïve cafés";
    var w2 = try words.diff(gpa, u, v, .{});
    defer w2.deinit(gpa);
    try std.testing.expectEqualStrings("café", u[w2.a[0].start..][0..w2.a[0].len]);
    try std.testing.expectEqualStrings("cafés", v[w2.b[0].start..][0..w2.b[0].len]);

    // Too long: one span each.
    var w3 = try words.diff(gpa, "a b c", "a x c", .{ .max_tokens = 2 });
    defer w3.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), w3.a[0].len);
}

test "a set cancel flag stops a large comparison" {
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    // Lines both sides share, in different orders, so the core has work.
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..5000) |_| {
        try a.print(gpa, "{d}\n", .{random.uintLessThan(u32, 50)});
        try b.print(gpa, "{d}\n", .{random.uintLessThan(u32, 50)});
    }
    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, lines.diff(gpa, a.items, b.items, .{ .max_cost = std.math.maxInt(usize), .cancel = &cancel }));
}

test "a large file with scattered edits stays fast and minimal" {
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    var edits: usize = 0;
    for (0..200_000) |i| {
        try a.print(gpa, "line {d}\n", .{i});
        if (random.uintLessThan(u32, 1000) == 0) {
            try b.print(gpa, "edited {d}\n", .{i});
            edits += 2;
        } else try b.print(gpa, "line {d}\n", .{i});
    }
    var d = try lines.diff(gpa, a.items, b.items, .{});
    defer d.deinit(gpa);
    try expectValid(d, a.items, b.items);
    const s = d.stat();
    try std.testing.expectEqual(edits, s.added + s.removed);
}

test "the core reports minimality" {
    const ids_a = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const ids_b = [_]u32{ 8, 7, 6, 5, 4, 3, 2, 1 };
    var ca: [8]bool = @splat(false);
    var cb: [8]bool = @splat(false);
    try std.testing.expect(try myers.compare(gpa, &ids_a, &ids_b, &ca, &cb, .{ .max_cost = std.math.maxInt(usize) }));
    @memset(&ca, false);
    @memset(&cb, false);
    try std.testing.expect(!try myers.compare(gpa, &ids_a, &ids_b, &ca, &cb, .{ .max_cost = 1 }));
}
