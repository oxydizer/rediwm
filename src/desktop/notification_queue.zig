//! Owned notification batches. The caller serializes append and detach.
const std = @import("std");

pub const Queue = struct {
    messages: std.ArrayList([]u8) = .empty,

    pub fn append(self: *Queue, allocator: std.mem.Allocator, message: []const u8) !void {
        const owned = try allocator.dupe(u8, message);
        errdefer allocator.free(owned);
        try self.messages.append(allocator, owned);
    }

    pub fn detach(self: *Queue) Queue {
        const batch = self.*;
        self.* = .{};
        return batch;
    }

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        for (self.messages.items) |message| allocator.free(message);
        self.messages.deinit(allocator);
        self.* = .{};
    }
};

test "notification batches own text and preserve FIFO across detach" {
    const a = std.testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit(a);
    var text = [_]u8{ 'o', 'n', 'e' };
    try queue.append(a, &text);
    text[0] = 'x';
    try queue.append(a, "two");
    var batch = queue.detach();
    defer batch.deinit(a);
    try queue.append(a, "three");
    try std.testing.expectEqual(@as(usize, 2), batch.messages.items.len);
    try std.testing.expectEqualStrings("one", batch.messages.items[0]);
    try std.testing.expectEqualStrings("two", batch.messages.items[1]);
    try std.testing.expectEqualStrings("three", queue.messages.items[0]);
    var next = queue.detach();
    defer next.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), queue.messages.items.len);
    try std.testing.expectEqualStrings("three", next.messages.items[0]);
}

test "notification append allocation failure releases owned text" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var queue: Queue = .{};
            defer queue.deinit(a);
            try queue.append(a, "first");
            try queue.append(a, "second");
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
