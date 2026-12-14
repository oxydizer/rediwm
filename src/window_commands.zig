//! Window commands shared by keyboard tiling, the control band and the window
//! grid (docs/plans/border-window-controls.md): one runner records undo,
//! snaps into a scrolling strip and keeps workspace transactions, whichever
//! input asked for the change.

const Server = @import("Server.zig");
const Toplevel = @import("Toplevel.zig");
const snap = @import("snap.zig");
const auto_tiling = @import("auto_tiling.zig");
const layout_undo = @import("layout_undo.zig");
const undo = @import("undo.zig");

/// Puts `toplevel` in `target` from wherever it is, as one undoable step.
pub fn setLayout(server: *Server, toplevel: *Toplevel, target: snap.Layout) void {
    if (!toplevel.in_world or toplevel.minimized) return;
    var transaction: ?layout_undo.Transaction = if (server.world.workspaces.active)
        layout_undo.Transaction.begin(server, &.{toplevel.workspace_id})
    else
        null;
    defer if (transaction) |*change| change.finish();
    const before = toplevel.layout();
    if (target == .tiled and auto_tiling.snapsIntoStrip(toplevel, toplevel.workspace_id)) {
        var prepared = (auto_tiling.prepareStripSnap(toplevel, toplevel.workspace_id, target.tiled) catch return) orelse return;
        defer prepared.deinit();
        auto_tiling.commitStripSnap(toplevel, &prepared, null);
        return;
    }
    const geom = toplevel.clientGeometry();
    const window: undo.WindowState = .{
        .id = toplevel.id,
        .x = toplevel.x,
        .y = toplevel.y,
        .width = geom.width,
        .height = geom.height,
        .zoom_index = toplevel.zoom_index,
        .layout = before,
    };
    toplevel.applyLayout(target);
    if (!toplevel.layout().eql(before)) {
        const undo_ms = Server.undoNowMs();
        server.undo.record(.{ .kind = .resize, .press_seq = server.undo.press_seq, .at_ms = undo_ms, .window = window }, undo_ms);
    }
}
