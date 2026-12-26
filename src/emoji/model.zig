//! Immutable Unicode catalog and bounded, session-local picker preferences.
const std = @import("std");

pub const Category = enum { recent, favorites, smileys, people, animals, food, travel, activities, objects, symbols, flags };
// Presentation order is explicit and shared by the view and its dispatch.
pub const categories = [_]Category{ .recent, .favorites, .smileys, .people, .animals, .food, .travel, .activities, .objects, .symbols, .flags };
pub const Entry = struct {
    id: usize,
    category: Category,
    glyph: []const u8,
    name: []const u8,

    pub fn hasTone(self: Entry) bool {
        // U+1F3FB to U+1F3FF in UTF-8.
        return std.mem.indexOf(u8, self.glyph, "\xf0\x9f\x8f\xbb") != null or
            std.mem.indexOf(u8, self.glyph, "\xf0\x9f\x8f\xbc") != null or
            std.mem.indexOf(u8, self.glyph, "\xf0\x9f\x8f\xbd") != null or
            std.mem.indexOf(u8, self.glyph, "\xf0\x9f\x8f\xbe") != null or
            std.mem.indexOf(u8, self.glyph, "\xf0\x9f\x8f\xbf") != null;
    }
};

const data = @embedFile("catalog.tsv");
const offsets = blk: {
    @setEvalBranchQuota(2_000_000);
    var count: usize = 1;
    for (data) |byte| if (byte == '\n') {
        count += 1;
    };
    var result: [count]usize = undefined;
    result[0] = 0;
    var index: usize = 1;
    for (data, 0..) |byte, i| if (byte == '\n') {
        result[index] = i + 1;
        index += 1;
    };
    break :blk result;
};

fn parse(line: []const u8, id: usize) Entry {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const category = std.meta.stringToEnum(Category, fields.next().?) orelse unreachable;
    return .{ .id = id, .category = category, .glyph = fields.next().?, .name = fields.next().? };
}
pub const Iterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar) = std.mem.splitScalar(u8, data, '\n'),
    id: usize = 0,

    pub fn next(self: *Iterator) ?Entry {
        const line = self.lines.next() orelse return null;
        if (line.len == 0) return null;
        self.id += 1;
        return parse(line, self.id);
    }
};

pub fn get(id: usize) ?Entry {
    if (id == 0 or id >= offsets.len) return null;
    return parse(data[offsets[id - 1] .. offsets[id] - 1], id);
}

pub const History = struct {
    recent: [24]usize = @splat(0),
    favorite: [24]usize = @splat(0),

    fn insert(list: *[24]usize, id: usize) void {
        const end = std.mem.indexOfScalar(usize, list, id) orelse list.len - 1;
        std.mem.copyBackwards(usize, list[1 .. end + 1], list[0..end]);
        list[0] = id;
    }

    pub fn remember(self: *History, id: usize) void {
        if (get(id) != null) insert(&self.recent, id);
    }

    pub fn isFavorite(self: *const History, id: usize) bool {
        return id != 0 and std.mem.indexOfScalar(usize, &self.favorite, id) != null;
    }

    pub fn toggleFavorite(self: *History, id: usize) void {
        if (get(id) == null) return;
        if (std.mem.indexOfScalar(usize, &self.favorite, id)) |index| {
            std.mem.copyForwards(usize, self.favorite[index .. self.favorite.len - 1], self.favorite[index + 1 ..]);
            self.favorite[self.favorite.len - 1] = 0;
        } else insert(&self.favorite, id);
    }
};

pub fn matches(entry: Entry, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |word| {
        if (std.ascii.findIgnoreCase(entry.name, word) == null and std.mem.indexOf(u8, entry.glyph, word) == null) return false;
    }
    return true;
}

pub const page_size = 72;
pub const Result = struct {
    ids: [page_size]usize = undefined,
    len: usize = 0,
    total: usize = 0,
    page: usize = 0,

    pub fn visible(self: *const Result) []const usize {
        return self.ids[0..self.len];
    }

    fn add(self: *Result, id: usize, first: usize) void {
        if (self.total >= first and self.len < page_size) {
            self.ids[self.len] = id;
            self.len += 1;
        }
        self.total += 1;
    }
};

pub fn filter(history: *const History, category: Category, raw_query: []const u8, tones: bool, page: usize) Result {
    const query = std.mem.trim(u8, raw_query, " \t");
    const first = page *| page_size;
    var result: Result = .{ .page = page };
    if (query.len == 0 and (category == .recent or category == .favorites)) {
        const list = if (category == .recent) &history.recent else &history.favorite;
        for (list) |id| {
            if (id != 0) result.add(id, first);
        }
    } else {
        var iterator: Iterator = .{};
        while (iterator.next()) |entry| {
            if (query.len == 0) {
                if (entry.category != category or (!tones and entry.hasTone())) continue;
            } else {
                if (!matches(entry, query)) continue;
                // A specific skin-tone search exposes the matching variants.
                if (!tones and entry.hasTone() and std.ascii.findIgnoreCase(query, "tone") == null and std.mem.indexOf(u8, query, "\xf0\x9f\x8f") == null) continue;
            }
            result.add(entry.id, first);
        }
    }
    if (result.len == 0 and page > 0) return filter(history, category, raw_query, tones, if (result.total == 0) 0 else (result.total - 1) / page_size);
    return result;
}

test "catalog is valid and searchable including ZWJ families and skin tones" {
    var it: Iterator = .{};
    var count: usize = 0;
    while (it.next()) |entry| {
        count += 1;
        try std.testing.expectEqual(count, entry.id);
        try std.testing.expect(std.unicode.utf8ValidateSlice(entry.glyph));
        try std.testing.expect(entry.name.len != 0);
    }
    try std.testing.expect(count > 3700);
    const history: History = .{};
    const smile = filter(&history, .smileys, "GRINNING face", false, 0);
    try std.testing.expect(smile.len > 0);
    try std.testing.expectEqualStrings("😀", get(smile.ids[0]).?.glyph);
    const hands = filter(&history, .people, "thumbs up dark skin tone", false, 0);
    try std.testing.expect(hands.len > 0);
    try std.testing.expect(get(hands.ids[0]).?.hasTone());
    try std.testing.expect(filter(&history, .people, "family", true, 0).total > 0);
}

test "paging bounds, history promotion and favorite removal" {
    var history: History = .{};
    const first = filter(&history, .people, "", false, 0);
    const second = filter(&history, .people, "", false, 1);
    try std.testing.expectEqual(page_size, first.len);
    try std.testing.expect(second.len > 0);
    try std.testing.expect(first.ids[0] != second.ids[0]);
    for (first.visible()) |id| history.remember(id);
    history.remember(first.ids[0]);
    const recent = filter(&history, .recent, "", false, 0);
    try std.testing.expectEqual(@as(usize, 24), recent.len);
    try std.testing.expectEqual(first.ids[0], recent.ids[0]);
    history.toggleFavorite(first.ids[0]);
    try std.testing.expect(history.isFavorite(first.ids[0]));
    history.toggleFavorite(first.ids[0]);
    try std.testing.expectEqual(@as(usize, 0), filter(&history, .favorites, "", false, 0).total);
    try std.testing.expectEqual(@as(usize, 0), filter(&history, .flags, "nonsense qqq", false, 100).page);
}

pub fn Picker(comptime Field: type) type {
    return struct {
        focus_generation: u64 = 0,
        shell_field: ?Field = null,
        category: Category = .smileys,
        tones: bool = false,
        query: [256]u8 = undefined,
        length: usize = 0,
        selected: usize = 0,
        column_count: usize = 1,
        result: Result = .{},
        navigating: bool = false,
        secondary_id: usize = 0,

        pub fn text(self: *const @This()) []const u8 {
            return self.query[0..self.length];
        }

        pub fn setQuery(self: *@This(), value: []const u8) void {
            var len = @min(value.len, self.query.len);
            while (len > 0 and len < value.len and value[len] & 0xc0 == 0x80) len -= 1;
            @memcpy(self.query[0..len], value[0..len]);
            self.length = len;
            self.result.page = 0;
            self.selected = 0;
            self.navigating = false;
        }

        pub fn move(self: *@This(), history: *const History, delta: isize) void {
            const result = &self.result;
            if (result.len == 0) return;
            const index = std.mem.indexOfScalar(usize, result.visible(), self.selected) orelse 0;
            const at = @as(isize, @intCast(index)) + delta;
            if (at < 0 and result.page > 0) {
                result.page -= 1;
                self.update(history);
                self.selected = result.ids[result.len - 1];
            } else if (at >= result.len and (result.page + 1) * page_size < result.total) {
                result.page += 1;
                self.update(history);
                self.selected = result.ids[0];
            } else {
                const safe = std.math.clamp(at, 0, @as(isize, @intCast(result.len - 1)));
                self.selected = result.ids[@intCast(safe)];
            }
            self.navigating = true;
        }

        pub fn turnPage(self: *@This(), next: bool) bool {
            if (next) {
                if ((self.result.page + 1) * page_size >= self.result.total) return false;
                self.result.page += 1;
            } else {
                if (self.result.page == 0) return false;
                self.result.page -= 1;
            }
            self.selected = 0;
            return true;
        }

        pub fn update(self: *@This(), history: *const History) void {
            self.result = filter(history, self.category, self.text(), self.tones, self.result.page);
            if (std.mem.indexOfScalar(usize, self.result.visible(), self.selected) == null) {
                self.selected = if (self.result.len > 0) self.result.ids[0] else 0;
            }
        }
    };
}
