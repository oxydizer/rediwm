//! Selection bookkeeping for primary workspaces. Hosts resolve live connectors
//! and provide the geometry of a newly allocated slot.
const std = @import("std");

pub fn nativeSelection(output: anytype) u8 {
    return if (output.borrowed_from_workspace != 0) output.borrowed_from_workspace else output.workspace_id;
}

/// Return a displaced slot before assigning unselected outputs.
pub fn reconnect(slot: anytype, id: usize, output: anytype, shown: bool) void {
    if (slot.output) |old| if (old.workspace_id == id) {
        old.workspace_id = 0;
    };
    slot.output = output;
    slot.displaced = null;
    if (shown) {
        output.workspace_id = @intCast(id);
        output.borrowed_from_workspace = 0;
    }
}

/// The remembered id addresses the full slot table. Only primaries compete
/// for a new selection.
pub fn assign(slots: anytype, comptime count: usize, output: anytype, comptime initialize: anytype) void {
    const previous = output.borrowed_from_workspace;
    output.borrowed_from_workspace = 0;
    if (previous != 0 and slots[previous - 1].output == output and slots[previous - 1].displaced == null) {
        output.workspace_id = previous;
        return;
    }
    for (slots[0..count], 1..) |slot, id| {
        if (slot.output != output or slot.displaced != null) continue;
        output.workspace_id = @intCast(id);
        break;
    }
    if (output.workspace_id != 0) return;
    for (slots[0..count], 0..) |*slot, index| {
        if (slot.exists) continue;
        initialize(slot, output);
        output.workspace_id = @intCast(index + 1);
        break;
    }
    if (output.workspace_id != 0) return;
    // All slots exist. Show a hidden workspace, retaining any connector
    // it is waiting for. Keep each other display's selection intact.
    for (slots[0..count], 1..) |*slot, id| {
        if (slot.output) |old| if (old.workspace_id == id or old.borrowed_from_workspace == id) continue;
        slot.output = output;
        output.workspace_id = @intCast(id);
        break;
    }
}

pub fn select(slots: anytype, id: u8, output: anytype) u8 {
    const slot = &slots[id - 1];
    const previous = output.workspace_id;
    if (slot.displaced == null) {
        output.borrowed_from_workspace = 0;
    } else if (previous != 0 and slots[previous - 1].displaced == null) {
        output.borrowed_from_workspace = previous;
    }
    output.workspace_id = id;
    return previous;
}

test "borrowing twice preserves the original selection until reconnect" {
    const Head = struct { workspace_id: u8, borrowed_from_workspace: u8 = 0 };
    const Slot = struct { output: ?*Head, displaced: ?bool = null };
    var a = Head{ .workspace_id = 1 };
    var b = Head{ .workspace_id = 0 };
    var slots = [_]Slot{ .{ .output = &a }, .{ .output = &a, .displaced = true }, .{ .output = &a, .displaced = true } };
    try std.testing.expectEqual(1, select(&slots, 2, &a));
    try std.testing.expectEqual(2, select(&slots, 3, &a));
    try std.testing.expectEqual(1, nativeSelection(&a));
    reconnect(&slots[2], 3, &b, true);
    try std.testing.expectEqual(0, a.workspace_id);
    try std.testing.expectEqual(1, nativeSelection(&a));
    try std.testing.expectEqual(3, b.workspace_id);
}
