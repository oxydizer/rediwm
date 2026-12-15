//! Ranked advisory candidates from one directory, on the Files service worker.
const std = @import("std");
const chooser = @import("chooser.zig");
const engine = @import("chooser_completion.zig");
const collation = @import("collation.zig");

pub const Query = struct {
    directory: []const u8,
    basename: []const u8,
    locale: []const u8,
    filter: ?chooser.Filter = null,
    show_hidden: bool = false,
    turkish: bool = false,
    limit: usize,
};

/// Copies the query into the owning request arena.
pub fn clone(allocator: std.mem.Allocator, query: Query) !Query {
    var copy = query;
    copy.directory = try allocator.dupe(u8, query.directory);
    copy.basename = try allocator.dupe(u8, query.basename);
    copy.locale = try allocator.dupe(u8, query.locale);
    if (query.filter) |filter| {
        const rules = try allocator.dupe(chooser.Rule, filter.rules);
        for (rules) |*rule| rule.value = try allocator.dupe(u8, rule.value);
        copy.filter = .{ .name = try allocator.dupe(u8, filter.name), .rules = rules };
    }
    return copy;
}

pub const Scan = struct {
    allocator: std.mem.Allocator,
    results: engine.Results = .{},

    pub fn deinit(self: *Scan) void {
        for (self.results.slice()) |entry| self.free(entry.candidate);
        self.results = .{};
    }

    fn free(self: *Scan, candidate: engine.Candidate) void {
        self.allocator.free(candidate.name);
        self.allocator.free(candidate.key);
    }

    fn consider(self: *Scan, locale: *const collation.Locale, query: Query, name: []const u8, directory: bool) !void {
        const owned = try self.allocator.dupe(u8, name);
        const key = locale.key(self.allocator, name) catch |err| {
            self.allocator.free(owned);
            return err;
        };
        const candidate: engine.Candidate = .{ .name = owned, .key = key, .is_dir = directory };
        const tail = if (self.results.len == engine.Results.capacity)
            self.results.items[engine.Results.capacity - 1].candidate
        else
            null;
        self.results.consider(candidate, query.basename, .{ .turkish = query.turkish }, query.limit);
        for (self.results.slice()) |entry| {
            if (entry.candidate.name.ptr != owned.ptr) continue;
            if (tail) |evicted| self.free(evicted);
            return;
        }
        self.free(candidate);
    }
};

pub fn scan(allocator: std.mem.Allocator, io: std.Io, query: Query) !Scan {
    var directory = try std.Io.Dir.cwd().openDir(io, query.directory, .{ .iterate = true });
    defer directory.close(io);
    const hidden: ?[]u8 = if (query.show_hidden) null else directory.readFileAlloc(io, ".hidden", allocator, .limited(1 << 20)) catch null;
    defer if (hidden) |contents| allocator.free(contents);

    var locale = collation.Locale.init(query.locale) orelse collation.Locale.init("C").?;
    defer locale.deinit();
    var result: Scan = .{ .allocator = allocator };
    errdefer result.deinit();
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (!query.show_hidden and (std.mem.startsWith(u8, entry.name, ".") or
            @import("worker_scan.zig").isHiddenEntry(hidden orelse "", entry.name))) continue;
        const kind = switch (entry.kind) {
            .sym_link, .unknown => (directory.statFile(io, entry.name, .{}) catch continue).kind,
            else => entry.kind,
        };
        const is_dir = kind == .directory;
        if (!is_dir) if (query.filter) |filter| {
            if (!chooser.matches(filter, entry.name, .live)) continue;
        };
        try result.consider(&locale, query, entry.name, is_dir);
    }
    return result;
}
