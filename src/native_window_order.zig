//! The order of last use, as Classic's list of windows has it: for Alt-Tab,
//! Start and the launcher.
const std = @import("std");

pub const Rank = struct {
    id: u64,
    /// The higher, the later it had the focus, or was minimized.
    focus_order: u64 = 0,
    minimized: bool = false,

    /// The last one used comes first, and the last one minimized is last.
    pub fn before(a: Rank, b: Rank) bool {
        if (a.minimized != b.minimized) return b.minimized;
        if (a.focus_order != b.focus_order) return (a.focus_order > b.focus_order) != a.minimized;
        return a.id > b.id;
    }
};

test "windows in use come first, the last one minimized last" {
    var ranks = [_]Rank{
        .{ .id = 1, .focus_order = 9, .minimized = true },
        .{ .id = 2, .focus_order = 3 },
        .{ .id = 3, .focus_order = 8 },
        .{ .id = 4, .focus_order = 5, .minimized = true },
        .{ .id = 5, .focus_order = 3 },
    };
    std.sort.insertion(Rank, &ranks, {}, struct {
        fn before(_: void, a: Rank, b: Rank) bool {
            return a.before(b);
        }
    }.before);
    for (ranks, [_]u64{ 3, 5, 2, 4, 1 }) |rank, id| try std.testing.expectEqual(id, rank.id);
}
