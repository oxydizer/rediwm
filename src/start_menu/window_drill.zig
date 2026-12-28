//! Open-application state survives result and widget tree rebuilds.
//! Selection indexes window rows first, then the available action rows.
const std = @import("std");

/// The application whose windows are shown; it outlives tree rebuilds.
pub const Drill = struct {
    /// Matched against the results again on every build.
    id_buf: [256]u8 = undefined,
    id_len: usize = 0,
    selected: usize = 0,
    /// Windows asked to close but not gone yet; hidden from the list.
    closing: [16]u64 = @splat(0),

    pub fn id(self: *const Drill) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn isClosing(self: *const Drill, window: u64) bool {
        return std.mem.indexOfScalar(u64, &self.closing, window) != null;
    }

    pub fn markClosing(self: *Drill, window: u64) void {
        for (&self.closing) |*slot| if (slot.* == 0) {
            slot.* = window;
            return;
        };
        self.closing[0] = window;
    }

    pub fn init(result_id: []const u8) ?Drill {
        var drill: Drill = .{ .id_len = result_id.len };
        if (result_id.len > drill.id_buf.len) return null;
        @memcpy(drill.id_buf[0..result_id.len], result_id);
        return drill;
    }

    pub fn resultIndex(self: *const Drill, results: anytype) ?usize {
        for (results, 0..) |result, i| {
            if (result.app_entry != null and std.mem.eql(u8, result.id, self.id())) return i;
        }
        return null;
    }

    pub const Move = enum { previous, next, first, last };

    /// False means the key was consumed without rebuilding the menu.
    pub fn move(self: *Drill, rows: usize, direction: Move) bool {
        if (rows == 0) return false;
        const next: usize = switch (direction) {
            .previous => self.selected -| 1,
            .next => @min(self.selected + 1, rows - 1),
            .first => 0,
            .last => rows - 1,
        };
        if (next == self.selected) return false;
        self.selected = next;
        return true;
    }

    pub const Intent = union(enum) { focus: usize, action: usize };

    pub fn activation(self: *const Drill, windows: usize, actions: usize) ?Intent {
        if (self.selected < windows) return .{ .focus = self.selected };
        const action = self.selected - windows;
        if (action < actions) return .{ .action = action };
        return null;
    }
};

test "selection spans windows and actions without retaining widget references" {
    var drill = Drill.init("editor").?;
    try std.testing.expect(!drill.move(0, .last));
    try std.testing.expect(!drill.move(4, .previous));
    try std.testing.expect(drill.move(4, .next));
    try std.testing.expectEqual(@as(usize, 1), drill.activation(2, 2).?.focus);
    try std.testing.expect(drill.move(4, .last));
    try std.testing.expectEqual(@as(usize, 1), drill.activation(2, 2).?.action);
    try std.testing.expect(drill.activation(1, 2) == null);
}

test "result identity is copied and pending closes retain Classic overflow order" {
    var bytes: [257]u8 = @splat('a');
    try std.testing.expect(Drill.init(&bytes) == null);
    var drill = Drill.init(bytes[0..256]).?;
    bytes[0] = 'b';
    try std.testing.expectEqual(@as(u8, 'a'), drill.id()[0]);
    for (1..18) |i| drill.markClosing(i);
    try std.testing.expect(!drill.isClosing(1));
    try std.testing.expect(drill.isClosing(2) and drill.isClosing(17));
}
