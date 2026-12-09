//! Bounded ownership for superseded tooltip buffers.
const std = @import("std");

pub const ReleaseAction = enum { none, frame, wake_tooltip };

/// Frame buffers keep the normal outstanding-frame accounting. A tooltip
/// release instead wakes rendering when an update was deferred.
pub fn releaseAction(counts_frame: bool, tooltip_pending: bool) ReleaseAction {
    if (counts_frame) return .frame;
    if (tooltip_pending) return .wake_tooltip;
    return .none;
}

/// Owns buffers detached from a surface until the compositor releases them.
pub fn Queue(comptime BufferType: type, comptime capacity: usize) type {
    return struct {
        items: std.ArrayList(*BufferType) = .empty,

        pub fn retire(self: *@This(), allocator: std.mem.Allocator, buffer: *BufferType) bool {
            if (!buffer.busy) {
                buffer.destroy();
                return true;
            }
            if (self.items.items.len >= capacity) return false;
            self.items.append(allocator, buffer) catch return false;
            return true;
        }

        /// Destroy released buffers; retain every buffer still owned by Wayland.
        pub fn reap(self: *@This()) void {
            var i: usize = 0;
            while (i < self.items.items.len) {
                const buffer = self.items.items[i];
                if (buffer.busy) {
                    i += 1;
                } else {
                    _ = self.items.swapRemove(i);
                    buffer.destroy();
                }
            }
        }

        /// Called only after the tooltip surface/client is being torn down.
        pub fn destroyActive(buffer: ?*BufferType) void {
            if (buffer) |owned| owned.destroy();
        }

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.items.items) |buffer| buffer.destroy();
            self.items.deinit(allocator);
            // ArrayList.deinit releases its allocation but does not reset the
            // list's slice. Clear it so post-teardown state is safely empty.
            self.items = .empty;
        }
    };
}

test "hiding a tooltip retires its busy buffer until release" {
    const FakeBuffer = struct {
        busy: bool = true,
        destroyed: bool = false,
        fn destroy(self: *@This()) void { self.destroyed = true; }
    };
    var queue: Queue(FakeBuffer, 2) = .{};
    defer queue.deinit(std.testing.allocator);
    var first: FakeBuffer = .{};
    var second: FakeBuffer = .{};
    var third: FakeBuffer = .{};

    try std.testing.expect(queue.retire(std.testing.allocator, &first));
    try std.testing.expect(queue.retire(std.testing.allocator, &second));
    try std.testing.expect(!queue.retire(std.testing.allocator, &third));
    try std.testing.expectEqual(@as(usize, 2), queue.items.items.len);
    try std.testing.expect(!first.destroyed and !second.destroyed and !third.destroyed);

    first.busy = false;
    queue.reap();
    try std.testing.expect(first.destroyed);
    try std.testing.expectEqual(@as(usize, 1), queue.items.items.len);
    try std.testing.expect(queue.retire(std.testing.allocator, &third));
    try std.testing.expectEqual(@as(usize, 2), queue.items.items.len);
}

test "idle tooltip buffers are destroyed immediately" {
    const FakeBuffer = struct {
        busy: bool = false,
        destroyed: bool = false,
        fn destroy(self: *@This()) void { self.destroyed = true; }
    };
    var queue: Queue(FakeBuffer, 2) = .{};
    defer queue.deinit(std.testing.allocator);
    var buffer: FakeBuffer = .{};

    try std.testing.expect(queue.retire(std.testing.allocator, &buffer));
    try std.testing.expect(buffer.destroyed);
    try std.testing.expectEqual(@as(usize, 0), queue.items.items.len);
}

test "release wakes only a deferred tooltip, not ordinary frame accounting" {
    try std.testing.expectEqual(ReleaseAction.wake_tooltip, releaseAction(false, true));
    try std.testing.expectEqual(ReleaseAction.none, releaseAction(false, false));
    try std.testing.expectEqual(ReleaseAction.frame, releaseAction(true, true));
}

test "client teardown destroys every outstanding retired tooltip buffer" {
    const FakeBuffer = struct {
        busy: bool = true,
        destroyed: bool = false,
        fn destroy(self: *@This()) void { self.destroyed = true; }
    };
    var queue: Queue(FakeBuffer, 2) = .{};
    var active: FakeBuffer = .{};
    var first: FakeBuffer = .{};
    var second: FakeBuffer = .{};
    try std.testing.expect(queue.retire(std.testing.allocator, &first));
    try std.testing.expect(queue.retire(std.testing.allocator, &second));

    Queue(FakeBuffer, 2).destroyActive(&active);
    queue.deinit(std.testing.allocator);
    try std.testing.expect(active.destroyed);
    try std.testing.expect(first.destroyed);
    try std.testing.expect(second.destroyed);
    try std.testing.expectEqual(@as(usize, 0), queue.items.items.len);
}
