//! Ownership boundary for the shared Files Properties widget.
//! Requests may outlive the Desktop dialog. Only the host consumes replies;
//! workers never borrow dialog state.
const std = @import("std");
const properties = @import("../files/properties.zig");
const icons = @import("../icon_cache.zig");

pub const MetadataRequest = struct {
    allocator: std.mem.Allocator,
    generation: u64,
    paths: [][]const u8,
    preview: ?icons.Entry,

    pub fn init(a: std.mem.Allocator, generation: u64, paths: []const []const u8, preview: ?icons.Entry) !MetadataRequest {
        if (paths.len == 0) return error.EmptySelection;
        const owned = try a.alloc([]const u8, paths.len);
        errdefer a.free(owned);
        var count: usize = 0;
        errdefer for (owned[0..count]) |path| a.free(path);
        for (paths, owned) |path, *dest| {
            dest.* = try a.dupe(u8, path);
            count += 1;
        }
        const image: ?icons.Entry = if (preview) |im|
            .{ .pixels = try a.dupe(u32, im.pixels), .size = im.size }
        else
            null;
        return .{ .allocator = a, .generation = generation, .paths = owned, .preview = image };
    }

    pub fn deinit(self: *MetadataRequest) void {
        for (self.paths) |path| self.allocator.free(path);
        self.allocator.free(self.paths);
        if (self.preview) |im| self.allocator.free(im.pixels);
        self.* = undefined;
    }

    /// Worker only. The returned state owns its own paths and preview.
    pub fn execute(self: *const MetadataRequest) MetadataReply {
        return .{
            .generation = self.generation,
            .result = if (self.paths.len == 1)
                properties.State.init(self.allocator, self.paths[0], self.preview)
            else
                properties.State.initSelection(self.allocator, self.paths),
        };
    }
};

pub const MetadataReply = struct {
    generation: u64,
    result: anyerror!properties.State,

    /// A stale reply retains ownership until deinit.
    pub fn take(self: *MetadataReply, generation: u64) !properties.State {
        if (self.generation != generation) return error.StaleReply;
        const state = try self.result;
        self.result = error.Taken;
        return state;
    }

    pub fn deinit(self: *MetadataReply) void {
        if (self.result) |*state| state.deinit() else |_| {}
        self.result = error.Taken;
    }
};

test "metadata request owns its selection independently" {
    const a = std.testing.allocator;
    var path = [_]u8{ 'a', 'b' };
    var request = try MetadataRequest.init(a, 7, &.{&path}, null);
    defer request.deinit();
    path[0] = 'z';
    try std.testing.expectEqualStrings("ab", request.paths[0]);
    try std.testing.expectEqual(@as(u64, 7), request.generation);
}

test "metadata request rejects empty selection" {
    try std.testing.expectError(error.EmptySelection, MetadataRequest.init(std.testing.allocator, 1, &.{}, null));
}

test "stale metadata reply cannot be consumed by a newer dialog" {
    var reply: MetadataReply = .{ .generation = 1, .result = error.StatFailed };
    defer reply.deinit();
    try std.testing.expectError(error.StaleReply, reply.take(2));
    try std.testing.expectError(error.StatFailed, reply.take(1));
}
