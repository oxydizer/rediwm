//! Bounded launcher history: pinned IDs in the order they were pinned, then
//! the most recently launched. Stored independently of the catalog so
//! refreshes never retain app pointers. Pins are never evicted; a launch that
//! finds no room for itself is simply not remembered.
const std = @import("std");
const Server = @import("../Server.zig");

pub const History = struct {
    const Entry = struct {
        bytes: [512]u8 = undefined,
        len: usize = 0,
        pinned: bool = false,
        fn id(entry: *const Entry) []const u8 {
            return entry.bytes[0..entry.len];
        }
    };
    /// Pins have no limit of their own: they share this with the recents.
    pub const capacity = 128;
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    loaded: bool = false,

    pub fn load(h: *History, server: *Server) void {
        if (server.greeter_mode) return;
        h.loadFor(server.io, server.environ);
    }

    /// Shared persisted launcher format, without requiring a compositor Server.
    pub fn loadFor(h: *History, io: std.Io, env: std.process.Environ) void {
        if (h.loaded) return;
        h.loaded = true;
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const dir = (@import("../window_sizes.zig").resolveStateDir(a, env) catch return) orelse return;
        const path = std.fmt.allocPrint(a, "{s}/launcher", .{dir}) catch return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(capacity * 515)) catch return;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len < 3 or line[1] != '\t' or (line[0] != 'P' and line[0] != 'R')) continue;
            const app_id = line[2..];
            if (!valid(app_id) or h.index(app_id) != null or h.len == h.entries.len) continue;
            var entry: Entry = .{ .len = app_id.len, .pinned = line[0] == 'P' };
            @memcpy(entry.bytes[0..app_id.len], app_id);
            h.entries[h.len] = entry;
            h.len += 1;
        }
    }

    fn valid(app_id: []const u8) bool {
        return app_id.len > 0 and app_id.len <= 512 and std.mem.indexOfAny(u8, app_id, "\n\r\t\x00") == null;
    }

    fn index(h: *const History, app_id: []const u8) ?usize {
        for (h.entries[0..h.len], 0..) |*entry, i| {
            if (std.mem.eql(u8, entry.id(), app_id)) return i;
        }
        return null;
    }

    pub fn pinned(h: *const History, app_id: []const u8) bool {
        return if (h.index(app_id)) |i| h.entries[i].pinned else false;
    }

    /// Prefer pins only within equal relevance scores. Search already orders
    /// results by score; preserve its deterministic order within each group.
    pub fn prioritize(h: *const History, results: []@import("search.zig").SearchResult) void {
        var next: usize = 0;
        for (0..results.len) |i| {
            const result = results[i];
            if (i == 0 or result.score != results[i - 1].score) next = i;
            if (result.app_entry == null or !h.pinned(result.id)) continue;
            std.mem.copyBackwards(@import("search.zig").SearchResult, results[next + 1 .. i + 1], results[next..i]);
            results[next] = result;
            next += 1;
        }
    }

    pub fn remember(h: *History, app_id: []const u8) void {
        if (!valid(app_id)) return;
        const pin = h.pinned(app_id);
        // A pin keeps its place: launching it must not reorder the grid.
        if (pin) return;
        const at = h.index(app_id) orelse blk: {
            if (h.len < h.entries.len) {
                h.len += 1;
                break :blk h.len - 1;
            }
            // Never evict a pin to make room for a launch.
            var i = h.len;
            while (i > 0) {
                i -= 1;
                if (!h.entries[i].pinned) break :blk i;
            }
            return;
        };
        std.mem.copyBackwards(Entry, h.entries[1 .. at + 1], h.entries[0..at]);
        h.entries[0] = .{ .len = app_id.len, .pinned = pin };
        @memcpy(h.entries[0].bytes[0..app_id.len], app_id);
    }

    pub fn launched(h: *History, server: *Server, app_id: []const u8) void {
        if (server.greeter_mode) return;
        h.remember(app_id);
        h.save(server);
    }

    pub fn pinCount(h: *const History) usize {
        var count: usize = 0;
        for (h.entries[0..h.len]) |entry| {
            if (entry.pinned) count += 1;
        }
        return count;
    }

    pub fn togglePin(h: *History, server: *Server, app_id: []const u8) void {
        if (server.greeter_mode) return;
        if (h.toggle(app_id)) h.save(server);
    }

    pub fn toggle(h: *History, app_id: []const u8) bool {
        if (!valid(app_id)) return false;
        if (h.index(app_id) == null) h.remember(app_id);
        const i = h.index(app_id) orelse return false;
        h.toggleAt(i);
        return true;
    }

    /// Pins and recents share one list; each keeps its own order in it. A new
    /// pin goes last among the pins, an unpinned app becomes the most recent.
    fn toggleAt(h: *History, i: usize) void {
        var entry = h.entries[i];
        entry.pinned = !entry.pinned;
        std.mem.copyForwards(Entry, h.entries[i .. h.len - 1], h.entries[i + 1 .. h.len]);
        h.len -= 1;
        const at = if (entry.pinned) h.len else 0;
        std.mem.copyBackwards(Entry, h.entries[at + 1 .. h.len + 1], h.entries[at..h.len]);
        h.entries[at] = entry;
        h.len += 1;
    }

    /// Drops an unpinned app from the recents until it is launched again.
    pub fn forget(h: *History, server: *Server, app_id: []const u8) void {
        if (server.greeter_mode) return;
        if (h.forgetEntry(app_id)) h.save(server);
    }

    pub fn forgetEntry(h: *History, app_id: []const u8) bool {
        const i = h.index(app_id) orelse return false;
        if (h.entries[i].pinned) return false;
        std.mem.copyForwards(Entry, h.entries[i .. h.len - 1], h.entries[i + 1 .. h.len]);
        h.len -= 1;
        return true;
    }

    pub fn isEmpty(h: *const History) bool {
        return h.len == 0;
    }

    /// Indices into `results` of the pinned (or the other) entries, in
    /// history order; at most `out.len`.
    pub fn resolve(h: *const History, results: anytype, pin: bool, out: []usize) usize {
        var count: usize = 0;
        for (h.entries[0..h.len]) |*entry| {
            if (entry.pinned != pin) continue;
            if (count == out.len) break;
            for (results, 0..) |result, i| {
                if (result.app_entry != null and std.mem.eql(u8, result.id, entry.id())) {
                    out[count] = i;
                    count += 1;
                    break;
                }
            }
        }
        return count;
    }

    fn save(h: *const History, server: *Server) void {
        h.saveFor(server.io, server.environ, &server.desktop_state_writes);
    }

    pub fn saveFor(h: *const History, io: std.Io, env: std.process.Environ, writer: *@import("../compositor_state_writes.zig").Writer) void {
        h.queueSaveFor(io, env, writer) catch |err| std.log.warn("queue launcher history: {s}", .{@errorName(err)});
    }

    fn queueSaveFor(h: *const History, io: std.Io, env: std.process.Environ, writer: *@import("../compositor_state_writes.zig").Writer) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const dir = (try @import("../window_sizes.zig").resolveStateDir(a, env)) orelse return error.NoStateDirectory;
        const path = try std.fmt.allocPrint(a, "{s}/launcher", .{dir});
        var bytes: std.ArrayList(u8) = .empty;
        for (h.entries[0..h.len]) |*entry| {
            try bytes.appendSlice(a, if (entry.pinned) "P\t" else "R\t");
            try bytes.appendSlice(a, entry.id());
            try bytes.append(a, '\n');
        }
        try writer.queueLauncher(io, arena, path, bytes.items);
    }
};

test "launcher history deduplicates launches and preserves pins when full" {
    var history: History = .{};
    history.remember("pinned.desktop");
    history.entries[0].pinned = true;
    var buf: [32]u8 = undefined;
    for (0..40) |i| history.remember(try std.fmt.bufPrint(&buf, "app-{d}.desktop", .{i}));
    for (40..History.capacity + 10) |i| history.remember(try std.fmt.bufPrint(&buf, "app-{d}.desktop", .{i}));
    try std.testing.expectEqual(@as(usize, History.capacity), history.len);
    try std.testing.expect(history.pinned("pinned.desktop"));
    history.remember("app-39.desktop");
    try std.testing.expectEqual(@as(usize, History.capacity), history.len);
    try std.testing.expectEqualStrings("app-39.desktop", history.entries[0].id());
}

test "pins keep the order they were made in and are not limited to five" {
    var history: History = .{};
    var buf: [32]u8 = undefined;
    for (0..8) |i| history.remember(try std.fmt.bufPrint(&buf, "app-{d}.desktop", .{i}));
    // Most recent first: app-7 .. app-0. Pin app-2, then app-5, then six more.
    for ([_]usize{ 2, 5, 0, 1, 3, 4, 6, 7 }) |n| {
        const i = history.index(try std.fmt.bufPrint(&buf, "app-{d}.desktop", .{n})).?;
        history.toggleAt(i);
    }
    try std.testing.expectEqual(@as(usize, 8), history.pinCount());
    try std.testing.expectEqualStrings("app-2.desktop", history.entries[0].id());
    try std.testing.expectEqualStrings("app-5.desktop", history.entries[1].id());
    try std.testing.expectEqualStrings("app-7.desktop", history.entries[7].id());
    // Launching a pin leaves it where it is.
    history.remember("app-6.desktop");
    try std.testing.expectEqualStrings("app-6.desktop", history.entries[6].id());
    // Unpinned, it becomes the most recent of the rest.
    history.remember("other.desktop");
    history.toggleAt(history.index("app-5.desktop").?);
    try std.testing.expectEqualStrings("app-5.desktop", history.entries[0].id());
    try std.testing.expectEqualStrings("other.desktop", history.entries[1].id());
    try std.testing.expect(!history.pinned("app-5.desktop"));
    const Result = struct { id: []const u8, app_entry: ?*const u8 = &0 };
    const results = [_]Result{ .{ .id = "other.desktop" }, .{ .id = "app-2.desktop" }, .{ .id = "app-5.desktop" }, .{ .id = "app-0.desktop" } };
    var out: [4]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{ 1, 3 }, out[0..history.resolve(&results, true, &out)]);
    try std.testing.expectEqualSlices(usize, &.{ 2, 0 }, out[0..history.resolve(&results, false, &out)]);
}

test "launcher model ranks relevance above pins and preserves stable ties and home order" {
    const Model = @import("model.zig").Model;
    const AppEntry = @import("applications.zig").AppEntry;
    var history: History = .{};
    // Files is pinned but its hidden comment is a much weaker match.
    // Deliberately pin the equal-score applications in reverse search order.
    for ([_][]const u8{ "files.desktop", "local-z.desktop", "local-b.desktop" }) |id| {
        history.remember(id);
        history.toggleAt(history.index(id).?);
    }
    const apps = [_]AppEntry{
        .{ .id = "files.desktop", .desktop_file_path = "", .name = "RediWM Files", .generic_name = "File Manager", .comment = "Manage local files", .exec = "files" },
        .{ .id = "local-z.desktop", .desktop_file_path = "", .name = "Local Z", .exec = "z" },
        .{ .id = "localsend.desktop", .desktop_file_path = "", .name = "LocalSend", .exec = "localsend" },
        .{ .id = "local-b.desktop", .desktop_file_path = "", .name = "Local B", .exec = "b" },
        .{ .id = "local-a.desktop", .desktop_file_path = "", .name = "Local A", .exec = "a" },
        .{ .id = "local-c.desktop", .desktop_file_path = "", .name = "Local C", .exec = "c" },
    };
    var model = Model.init(std.testing.allocator);
    defer model.deinit();
    model.history = &history;
    // Isolate the reported Files vs LocalSend behavior first.
    const reported = [_]AppEntry{ apps[0], apps[2] };
    try model.setQuery("local", &reported);
    try std.testing.expectEqualStrings("localsend.desktop", model.selectedResult().?.id);
    try std.testing.expect(model.results[0].score > model.results[1].score);
    try std.testing.expectEqualStrings("File Manager", model.results[1].description);

    // Equal scores promote pins without changing their original search order.
    try model.setQuery("local", &apps);
    try std.testing.expectEqual(@as(usize, 6), model.results.len);
    const expected = [_][]const u8{ "local-b.desktop", "local-z.desktop", "local-a.desktop", "local-c.desktop", "localsend.desktop", "files.desktop" };
    for (expected, model.results) |id, result| try std.testing.expectEqualStrings(id, result.id);

    // Empty search retains normal catalog order. Home resolves its pins
    // independently in the order they were pinned, not relevance order.
    try model.setQuery("", &apps);
    try std.testing.expectEqualStrings("local-a.desktop", model.results[0].id);
    var indices: [History.capacity]usize = undefined;
    const count = history.resolve(model.results, true, &indices);
    try std.testing.expectEqual(@as(usize, 3), count);
    for ([_][]const u8{ "files.desktop", "local-z.desktop", "local-b.desktop" }, indices[0..count]) |id, i| {
        try std.testing.expectEqualStrings(id, model.results[i].id);
    }
}
