const std = @import("std");
const completion = @import("chooser_completion.zig");
const Editor = @import("editor.zig").Editor;
const testing = std.testing;

test "chooser completion round trips literal names through multiple token grammar" {
    for ([_][]const u8{ "a,b", "two words", "tab\there", "a\"b", "a\\b", "./Café/東京" }) |path| {
        const formatted = try completion.formatToken(testing.allocator, path, 100);
        defer testing.allocator.free(formatted);
        var cursor: usize = 0;
        const token = (try completion.nextToken(formatted, &cursor, false)).?;
        try testing.expectEqual(formatted.len, cursor);
        if (std.mem.eql(u8, path, "a,b")) try testing.expectEqualStrings(path, formatted);
        const decoded = try completion.decodeToken(testing.allocator, formatted, token);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(path, decoded);
        try testing.expect((try completion.nextToken(formatted, &cursor, false)) == null);
    }

    const text = "one,two\t\"three four\" raw\\path";
    var cursor: usize = 0;
    for ([_][]const u8{ "one,two", "three four", "raw\\path" }) |expected| {
        const token = (try completion.nextToken(text, &cursor, false)).?;
        const decoded = try completion.decodeToken(testing.allocator, text, token);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(expected, decoded);
    }
    try testing.expect((try completion.nextToken(text, &cursor, false)) == null);
}

test "chooser completion distinguishes unfinished editing from invalid submission" {
    for ([_][]const u8{ "\"open", "\"trailing\\" }) |text| {
        var cursor: usize = 0;
        try testing.expectError(error.IncompleteToken, completion.nextToken(text, &cursor, false));
        try testing.expectEqual(@as(usize, 0), cursor);
        const token = (try completion.nextToken(text, &cursor, true)).?;
        try testing.expect(token.incomplete);
        try testing.expectEqual(text.len, cursor);
        const decoded = try completion.decodeToken(testing.allocator, text, token);
        defer testing.allocator.free(decoded);
        const end = text.len - @intFromBool(text[text.len - 1] == '\\');
        try testing.expectEqualStrings(text[1..end], decoded);
    }
    const malformed = [_]struct { text: []const u8, err: anyerror }{
        .{ .text = "\"bad\\q\"", .err = error.InvalidEscape },
        .{ .text = "\"closed\"tail", .err = error.InvalidQuote },
        .{ .text = "raw\"quote", .err = error.InvalidQuote },
    };
    for (malformed) |entry| {
        for ([_]bool{ false, true }) |editing| {
            var cursor: usize = 0;
            try testing.expectError(entry.err, completion.nextToken(entry.text, &cursor, editing));
            try testing.expectEqual(@as(usize, 0), cursor);
        }
    }
    var cursor: usize = 0;
    try testing.expectError(error.EmptyToken, completion.nextToken("\"\"", &cursor, false));
    try testing.expectError(error.InvalidText, completion.nextToken("bad\nname", &cursor, false));
}

test "chooser completion assigns caret boundaries and replaces only its token" {
    const text = "aa  \"b é\" cc";
    for ([_]struct { caret: usize, span: completion.Span }{
        .{ .caret = 2, .span = .{ .start = 0, .end = 2 } },
        .{ .caret = 3, .span = .{ .start = 3, .end = 3 } },
        .{ .caret = 4, .span = .{ .start = 4, .end = 10 } },
        .{ .caret = 10, .span = .{ .start = 4, .end = 10 } },
        .{ .caret = 11, .span = .{ .start = 11, .end = 13 } },
    }) |entry| {
        const token = try completion.activeToken(text, entry.caret, .multiple);
        try testing.expectEqual(entry.span, token.span);
    }
    try testing.expectError(error.InvalidCaret, completion.activeToken(text, 8, .multiple));

    const replaced = try completion.replaceActive(testing.allocator, text, 6, .multiple, "new name", 40);
    defer testing.allocator.free(replaced.text);
    try testing.expectEqualStrings("aa  \"new name\" cc", replaced.text);
    try testing.expectEqual(@as(usize, 14), replaced.caret);

    const inserted = try completion.replaceActive(testing.allocator, "aa  bb", 3, .multiple, "c,d", 40);
    defer testing.allocator.free(inserted.text);
    try testing.expectEqualStrings("aa c,d bb", inserted.text);
    try testing.expectEqual(@as(usize, 6), inserted.caret);

    const unfinished = try completion.replaceActive(testing.allocator, "aa \"incomplete", 10, .multiple, "new name", 40);
    defer testing.allocator.free(unfinished.text);
    try testing.expectEqualStrings("aa \"new name\"", unfinished.text);
}

test "chooser completion single paths are literal and enforce editor limits" {
    const original = "dir/a,b \" café\\name";
    const token = try completion.activeToken(original, 2, .single);
    try testing.expectEqual(completion.Span{ .start = 0, .end = original.len }, token.span);
    const decoded = try completion.decodeToken(testing.allocator, original, token);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(original, decoded);

    const literal = "x, y\\\"z";
    const edit = try completion.replaceActive(testing.allocator, original, 0, .single, literal, literal.len);
    defer testing.allocator.free(edit.text);
    try testing.expectEqualStrings(literal, edit.text);
    try testing.expectEqual(literal.len, edit.caret);

    const limit = (Editor{}).limit;
    const at_limit: [(Editor{}).limit]u8 = @splat('a');
    const fits = try completion.replaceActive(testing.allocator, "", 0, .single, &at_limit, limit);
    defer testing.allocator.free(fits.text);
    try testing.expectEqual(limit, fits.text.len);
    try testing.expectError(error.TextTooLong, completion.replaceActive(testing.allocator, "", 0, .single, &at_limit, limit - 1));
    try testing.expectError(error.TextTooLong, completion.formatToken(testing.allocator, "a b", 4));
    try testing.expectError(error.TextTooLong, completion.replaceActive(testing.allocator, "keep old", 8, .multiple, "a b", 9));
}

test "chooser completion ghost suffix requires a literal extension at an unselected end" {
    try testing.expectEqualStrings("fé/", completion.ghostSuffix("ca", "café/", 2, 2, 6).?);
    try testing.expect(completion.ghostSuffix("ca", "café/", 2, 2, 5) == null);
    try testing.expect(completion.ghostSuffix("CA", "café/", 2, 2, 20) == null);
    try testing.expect(completion.ghostSuffix("ca", "café/", 2, 1, 20) == null);
    try testing.expect(completion.ghostSuffix("ca", "café/", 1, 1, 20) == null);
    try testing.expect(completion.ghostSuffix("ca", "ca", 2, 2, 20) == null);
    try testing.expect(completion.ghostSuffix("ca", "ca\n", 2, 2, 20) == null);
}

test "chooser completion ranks match classes and checks later boundaries" {
    const names = [_][]const u8{ "cat", "CAT", "catch", "xcat-cat.txt", "xcat", "cl-a-t" };
    const kinds = [_]completion.Kind{ .exact, .equivalent, .prefix, .boundary, .substring, .fuzzy };
    var ranked: completion.Results = .{};
    for (0..names.len) |index| {
        const name = names[names.len - 1 - index];
        ranked.consider(.{ .name = name, .key = name }, "cat", .{}, 100);
    }
    try testing.expectEqual(names.len, ranked.slice().len);
    for (ranked.slice(), names, kinds) |result, name, kind| {
        try testing.expectEqualStrings(name, result.candidate.name);
        try testing.expectEqual(kind, result.score.kind);
    }
    try testing.expectEqual(completion.Span{ .start = 5, .end = 8 }, ranked.slice()[3].score.span);
    try testing.expectEqual(completion.Kind.equivalent, completion.match("I", "ı", .{ .turkish = true }).?.kind);
}

test "chooser completion highlights original Unicode bytes and merges folded expansion spans" {
    var spans: [8]completion.Span = undefined;
    const sharp_s = completion.match("Straße!", "STRASSE", .{}).?;
    try testing.expectEqual(completion.Kind.prefix, sharp_s.kind);
    try testing.expectEqualSlices(completion.Span, &.{.{ .start = 0, .end = 7 }}, try completion.highlights("Straße!", "STRASSE", .{}, sharp_s, &spans));

    const decomposed = "cafe\u{301}";
    const accent = completion.match(decomposed, "CAFÉ", .{}).?;
    try testing.expectEqual(completion.Kind.equivalent, accent.kind);
    try testing.expectEqualSlices(completion.Span, &.{.{ .start = 0, .end = decomposed.len }}, try completion.highlights(decomposed, "CAFÉ", .{}, accent, &spans));

    const fuzzy_name = "ß--x-s";
    const fuzzy = completion.match(fuzzy_name, "sss", .{}).?;
    try testing.expectEqual(completion.Kind.fuzzy, fuzzy.kind);
    try testing.expectEqualSlices(completion.Span, &.{ .{ .start = 0, .end = 2 }, .{ .start = 6, .end = 7 } }, try completion.highlights(fuzzy_name, "sss", .{}, fuzzy, &spans));
    try testing.expectError(error.NoSpaceLeft, completion.highlights(fuzzy_name, "sss", .{}, fuzzy, spans[0..1]));
    try testing.expectEqual(completion.Kind.substring, completion.match("æ", "e", .{}).?.kind);
}

test "chooser completion top fourteen is deterministic and uses collation ties" {
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p" };
    var forward: completion.Results = .{};
    var reverse: completion.Results = .{};
    for (names, 0..) |name, index| {
        forward.consider(.{ .name = name, .key = names[names.len - 1 - index] }, "", .{}, 1);
        reverse.consider(.{ .name = names[names.len - 1 - index], .key = name }, "", .{}, 1);
    }
    try testing.expectEqual(@as(usize, 14), forward.slice().len);
    try testing.expectEqual(forward.slice().len, reverse.slice().len);
    for (forward.slice(), reverse.slice(), 0..) |left, right, index| {
        try testing.expectEqualStrings(names[names.len - 1 - index], left.candidate.name);
        try testing.expectEqualStrings(left.candidate.name, right.candidate.name);
    }

    var ties: completion.Results = .{};
    ties.consider(.{ .name = "alpha", .key = "same", .path = "/z/alpha" }, "", .{}, 10);
    ties.consider(.{ .name = "alpha", .key = "same", .path = "/a/alpha" }, "", .{}, 10);
    ties.consider(.{ .name = "Alpha", .key = "same", .path = "/z/Alpha" }, "", .{}, 10);
    try testing.expectEqualStrings("Alpha", ties.slice()[0].candidate.name);
    try testing.expectEqualStrings("/a/alpha", ties.slice()[1].candidate.path);
}

test "chooser completion excludes uninsertable names and budgets the directory slash" {
    var ranked: completion.Results = .{};
    for ([_][]const u8{ "", ".", "..", "a/b", "\xff", "a\rb", "a\nb", "a\x00b", "long" }) |name| {
        ranked.consider(.{ .name = name, .key = name }, "", .{}, 3);
    }
    ranked.consider(.{ .name = "dir", .key = "", .is_dir = true }, "", .{}, 3);
    try testing.expectEqual(@as(usize, 0), ranked.slice().len);
    ranked.consider(.{ .name = "dir", .key = "", .is_dir = true }, "", .{}, 4);
    try testing.expectEqual(@as(usize, 1), ranked.slice().len);
}

fn editWithAllocator(allocator: std.mem.Allocator) !void {
    const original = "first mid last";
    var input = original[0..original.len].*;
    const edit = completion.replaceActive(allocator, &input, 7, .multiple, "new \"path\\here", 100) catch |err| {
        try testing.expectEqualStrings(original, &input);
        return err;
    };
    defer allocator.free(edit.text);
    var cursor: usize = 6;
    const token = (try completion.nextToken(edit.text, &cursor, false)).?;
    const decoded = try completion.decodeToken(allocator, edit.text, token);
    defer allocator.free(decoded);
    try testing.expectEqualStrings("new \"path\\here", decoded);
    try testing.expectEqualStrings(original, &input);
}

test "chooser completion allocation failures leave input intact and free temporary buffers" {
    try testing.checkAllAllocationFailures(testing.allocator, editWithAllocator, .{});
}
