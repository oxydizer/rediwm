const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Search = struct {
    query: []const u8,
    scope: @import("search_scope.zig").Scope,
    field_focused: bool,
    filters: @import("search_filters.zig").State = .{},
};

pub const View = struct {
    scroll: i32 = 0,
    selected: std.ArrayList([]const u8) = .empty,
    focus: ?[]const u8 = null,
    anchor: ?[]const u8 = null,
    search: ?Search = null,
    /// Full item path to reveal when entering this containing folder.
    reveal: ?[]const u8 = null,

    pub fn deinit(self: *View, a: Allocator) void {
        for (self.selected.items) |path| a.free(path);
        self.selected.deinit(a);
        if (self.focus) |path| a.free(path);
        if (self.anchor) |path| a.free(path);
        if (self.search) |*search| {
            a.free(search.query);
            search.filters.deinit(a);
        }
        if (self.reveal) |path| a.free(path);
        self.* = .{};
    }
};

pub const History = struct {
    pub const max_entries = 128;

    const Entry = struct {
        path: []const u8,
        archive_len: usize,
        torrent: bool,
        view: View,

        fn deinit(self: *Entry, allocator: Allocator) void {
            allocator.free(self.path);
            self.view.deinit(allocator);
        }
    };
    allocator: Allocator,
    current: []const u8,
    /// Prefix of current naming the archive; zero means a real directory.
    archive_len: usize = 0,
    /// The prefix names a torrent (`app_torrent_browse.zig`), not an archive.
    torrent: bool = false,
    view: View = .{},
    back_stack: std.ArrayList(Entry) = .empty,
    forward_stack: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: Allocator, initial_path: []const u8) !History {
        return .{ .allocator = allocator, .current = try allocator.dupe(u8, initial_path) };
    }
    fn clear(self: *History, stack: *std.ArrayList(Entry)) void {
        for (stack.items) |*entry| entry.deinit(self.allocator);
        stack.clearRetainingCapacity();
    }
    pub fn deinit(self: *History) void {
        self.allocator.free(self.current);
        self.view.deinit(self.allocator);
        self.clear(&self.back_stack);
        self.back_stack.deinit(self.allocator);
        self.clear(&self.forward_stack);
        self.forward_stack.deinit(self.allocator);
    }
    pub fn canBack(self: *const History) bool {
        return self.back_stack.items.len > 0;
    }
    pub fn canForward(self: *const History) bool {
        return self.forward_stack.items.len > 0;
    }
    pub fn canUp(self: *const History) bool {
        return !@import("recent.zig").isLocation(self.current) and !std.mem.eql(u8, self.current, "/");
    }
    pub fn navigate(self: *History, new_path: []const u8) !void {
        const archive_len = if (self.archive_len > 0 and new_path.len >= self.archive_len and
            std.mem.eql(u8, self.current[0..self.archive_len], new_path[0..self.archive_len]) and
            (new_path.len == self.archive_len or new_path[self.archive_len] == '/')) self.archive_len else 0;
        return self.navigateTo(new_path, archive_len, archive_len > 0 and self.torrent);
    }
    pub fn navigateLocation(self: *History, new_path: []const u8, archive_len: usize) !void {
        return self.navigateTo(new_path, archive_len, false);
    }
    /// Into the torrent `path` names, at its top.
    pub fn navigateTorrent(self: *History, path: []const u8) !void {
        return self.navigateTo(path, path.len, true);
    }
    fn navigateTo(self: *History, new_path: []const u8, archive_len: usize, torrent: bool) !void {
        if (std.mem.eql(u8, self.current, new_path) and self.archive_len == archive_len and
            self.torrent == torrent and self.view.search == null) return;
        const owned = try self.allocator.dupe(u8, new_path);
        errdefer self.allocator.free(owned);
        try self.back_stack.append(self.allocator, .{ .path = self.current, .archive_len = self.archive_len, .torrent = self.torrent, .view = self.view });
        if (self.back_stack.items.len > max_entries) {
            var oldest = self.back_stack.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
        self.clear(&self.forward_stack);
        self.current = owned;
        self.archive_len = archive_len;
        self.torrent = torrent;
        self.view = .{};
    }
    fn step(self: *History, from: *std.ArrayList(Entry), to: *std.ArrayList(Entry)) !?[]const u8 {
        if (from.items.len == 0) return null;
        try to.append(self.allocator, .{ .path = self.current, .archive_len = self.archive_len, .torrent = self.torrent, .view = self.view });
        const entry = from.pop().?;
        self.current = entry.path;
        self.archive_len = entry.archive_len;
        self.torrent = entry.torrent;
        self.view = entry.view;
        return self.current;
    }
    pub fn back(self: *History) !?[]const u8 {
        return self.step(&self.back_stack, &self.forward_stack);
    }
    pub fn forward(self: *History) !?[]const u8 {
        return self.step(&self.forward_stack, &self.back_stack);
    }
    pub fn up(self: *History) !?[]const u8 {
        if (!self.canUp()) return null;
        try self.navigate(std.fs.path.dirname(self.current) orelse "/");
        return self.current;
    }
    pub fn home(self: *History, home_dir: []const u8) !?[]const u8 {
        if (std.mem.eql(u8, self.current, home_dir)) return null;
        try self.navigate(home_dir);
        return self.current;
    }
};

test "search and directory history can share a path" {
    const allocator = std.testing.allocator;
    var history = try History.init(allocator, "/root");
    defer history.deinit();
    history.view.search = .{ .query = try allocator.dupe(u8, "needle"), .scope = .recursive, .field_focused = false };
    history.view.focus = try allocator.dupe(u8, "/root/nested/needle");
    history.view.scroll = 64;
    try history.navigate("/root");

    for (0..3) |_| {
        try std.testing.expectEqualStrings("/root", (try history.back()).?);
        try std.testing.expectEqualStrings("needle", history.view.search.?.query);
        try std.testing.expectEqual(.recursive, history.view.search.?.scope);
        try std.testing.expectEqualStrings("/root/nested/needle", history.view.focus.?);
        try std.testing.expectEqual(64, history.view.scroll);
        try std.testing.expectEqualStrings("/root", (try history.forward()).?);
        try std.testing.expect(history.view.search == null);
    }
}

test "history evicts old searches and frees truncated forward entries" {
    const allocator = std.testing.allocator;
    var history = try History.init(allocator, "/root");
    defer history.deinit();
    for (0..History.max_entries + 4) |_| {
        history.view.search = .{ .query = try allocator.dupe(u8, "needle"), .scope = .current_folder, .field_focused = false };
        try history.navigate("/root");
    }
    try std.testing.expectEqual(History.max_entries, history.back_stack.items.len);
    for (0..History.max_entries) |_| {
        _ = try history.back();
        try std.testing.expect(history.view.search != null);
    }
    try std.testing.expect(!history.canBack());
    try history.navigate("/other");
    try std.testing.expect(!history.canForward());
}

test "failed navigation keeps the current search and forward entry" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();
    var history = try History.init(allocator, "/root");
    defer history.deinit();
    history.view.search = .{ .query = try allocator.dupe(u8, "needle"), .scope = .recursive, .field_focused = true };
    try history.navigate("/other");
    _ = try history.back();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, history.navigate("/new"));
    try std.testing.expectEqualStrings("/root", history.current);
    try std.testing.expectEqualStrings("needle", history.view.search.?.query);
    try std.testing.expect(history.canForward());
}

test "history owns and restores a filter-only search" {
    const allocator = std.testing.allocator;
    var history = try History.init(allocator, "/root");
    defer history.deinit();
    history.view.search = .{ .query = try allocator.dupe(u8, ""), .scope = .recursive, .field_focused = true };
    try history.view.search.?.filters.putLocation(allocator, "/elsewhere");
    history.view.search.?.filters.putSize(.{ .min_bytes = 1024 });

    try history.navigate("/other");
    try std.testing.expect(history.view.search == null);
    _ = try history.back();
    const restored = history.view.search.?;
    try std.testing.expectEqualStrings("", restored.query);
    try std.testing.expectEqualStrings("/elsewhere", restored.filters.location.?);
    try std.testing.expectEqualSlices(@import("search_filters.zig").Kind, &.{ .location, .size }, restored.filters.kinds());
    _ = try history.forward();
    try std.testing.expect(history.view.search == null);
}
