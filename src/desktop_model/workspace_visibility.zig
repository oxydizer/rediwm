//! Read-only workspace visibility and lifecycle focus repair. The host
//! supplies the output and pane queries and owns the focus transaction.
const std = @import("std");

pub fn onWorkspace(top: anytype, slot_count: usize, comptime Host: type) bool {
    if (Host.hidden(top)) return false;
    if (!Host.active(top)) return true;
    if (top.workspace_id == 0 or top.workspace_id > slot_count) return false;
    const output = Host.assigned(top) orelse return false;
    return output.isLogicallyEnabled() and (output.workspace_id == top.workspace_id or
        (Host.panoramaOutput(top) != output and output.workspace_id == Host.owner(top.workspace_id)) or
        Host.sidePane(top));
}

/// A minimized or hidden ancestor hides its dialogs. The 33rd node also
/// fails closed, including cycles in a client's parent chain.
pub fn withOwners(top: anytype, comptime visible: anytype) bool {
    var next: ?@TypeOf(top) = top;
    var depth: usize = 0;
    while (next) |ancestor| : (depth += 1) {
        if (depth == 32 or ancestor.minimized or !visible(ancestor)) return false;
        next = ancestor.parentWindow();
    }
    return true;
}

/// A zero workspace skips the remembered lookup but still filters the scan.
/// Only null permits a fallback on any workspace.
pub fn fallback(comptime Item: type, list: anytype, workspace: ?u8, context: anytype, comptime remembered: anytype, comptime visible: anytype) ?Item {
    if (workspace) |id| if (id != 0) {
        if (remembered(context, id)) |top| {
            if (top.workspace_id == id and !top.rail.parked and visible(top)) return top;
        }
    };
    var tops = list.iterator(.forward);
    while (tops.next()) |top| {
        if (top.rail.parked or !visible(top)) continue;
        if (workspace) |id| if (top.workspace_id != id) continue;
        return top;
    }
    return null;
}

test "owner visibility includes the 32nd node and rejects deeper chains" {
    const Node = struct {
        minimized: bool = false,
        parent: ?*@This() = null,

        pub fn parentWindow(self: *@This()) ?*@This() {
            return self.parent;
        }

        fn shown(_: *@This()) bool {
            return true;
        }
    };
    var nodes: [33]Node = @splat(.{});
    for (1..nodes.len) |i| nodes[i].parent = &nodes[i - 1];
    try std.testing.expect(withOwners(&nodes[31], Node.shown));
    try std.testing.expect(!withOwners(&nodes[32], Node.shown));
    nodes[0].minimized = true;
    try std.testing.expect(!withOwners(&nodes[1], Node.shown));
}
