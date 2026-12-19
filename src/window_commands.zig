//! Window commands shared by keyboard tiling, the control band and the window
//! grid (docs/plans/border-window-controls.md): one runner records undo,
//! snaps into a scrolling strip and keeps workspace transactions, whichever
//! input asked for the change.

const Server = @import("Server.zig");
const Toplevel = @import("Toplevel.zig");
const snap = @import("snap.zig");
const auto_tiling = @import("auto_tiling.zig");
const scroll_tiling = @import("scroll_tiling.zig");
const layout_undo = @import("layout_undo.zig");
const undo = @import("undo.zig");
const Slot = @import("ui").window_chrome.Slot;
const wlr = @import("wlroots");
const panorama = @import("world/panorama.zig");
const swaps = @import("window_command_swaps.zig");

/// What a control band segment (or a window grid cell) does.
pub const Command = union(enum) {
    layout: snap.Layout,
    screen_tile: snap.Tile,
    restore_strip_column,
    swap: swaps.Swap,
    minimize,
    restore,
};

/// What `slot` does to `toplevel` now: its tile or maximize, or Restore
/// (`.floating`) when the window is already there. `.bottom` toggles minimize.
/// A minimized window only accepts Restore from that same bottom segment.
/// A side or corner can swap with an occupied neighbor in a horizontal strip.
/// Null when the slot does nothing for this window: a dialog or a
/// fixed-size window cannot tile or maximize, and a scrolling strip snap
/// that would not land on the tile's side (a lone window becomes the first
/// column, on the left; a quarter with no neighbor stays a full column).
pub fn forSlot(toplevel: *Toplevel, slot: Slot) ?Command {
    return resolveSlot(toplevel, slot, false);
}

pub fn forBorderSlot(toplevel: *Toplevel, slot: Slot) ?Command {
    return resolveSlot(toplevel, slot, true);
}

fn resolveSlot(toplevel: *Toplevel, slot: Slot, border: bool) ?Command {
    if (toplevel.minimized) return if (slot == .bottom) .restore else null;
    const wanted: snap.Layout = switch (slot) {
        .bottom => return .minimize,
        .center => return null,
        .top => .maximized,
        .left => .{ .tiled = .left },
        .right => .{ .tiled = .right },
        .top_left => .{ .tiled = .top_left },
        .top_right => .{ .tiled = .top_right },
        .bottom_left => .{ .tiled = .bottom_left },
        .bottom_right => .{ .tiled = .bottom_right },
    };
    // A repeated quarter restores a former strip column, not floating
    // geometry. Do this before swap resolution can claim the same corner.
    if (toplevel.layout() == .automatic and wanted == .tiled and toplevel.strip_slot == wanted.tiled and
        toplevel.strip_column_return != null)
    {
        return if (canTile(toplevel) and auto_tiling.stripColumnRestorePreview(toplevel) != null) .restore_strip_column else null;
    }
    if (swaps.resolve(toplevel, slot, border)) |result| return switch (result) {
        .ready => |swap| .{ .swap = swap },
        .unavailable => null,
    };
    if (!canTile(toplevel)) return null;
    if (toplevel.layout().eql(wanted)) return .{ .layout = .floating };
    // Snapped into a scrolling strip by this segment: it reports `.automatic`.
    if (toplevel.layout() == .automatic and wanted == .tiled and toplevel.strip_slot == wanted.tiled) return .{ .layout = .floating };
    if (wanted == .tiled and snapsWithinStrip(toplevel.server, toplevel)) {
        const tile = wanted.tiled;
        // A quarter offered by these controls respects an explicit Float.
        // Keep the window outside the strip instead of looking for a partner.
        if (toplevel.layout() == .floating and (toplevel.auto_float_override orelse false) and
            tile != .left and tile != .right) return .{ .screen_tile = tile };
        if (!auto_tiling.stripSnapFits(toplevel, toplevel.workspace_id, tile)) return null;
    }
    return .{ .layout = wanted };
}

/// Whether a tile for `toplevel` is a snap within its workspace's scrolling
/// strip (a strip member moves within it, a floating window joins it)
/// rather than a rectangle of the screen.
fn snapsWithinStrip(server: *Server, toplevel: *Toplevel) bool {
    const in_strip = toplevel.layout() == .automatic and scroll_tiling.scrolling(server, toplevel.workspace_id);
    return in_strip or auto_tiling.snapsIntoStrip(toplevel, toplevel.workspace_id);
}

pub fn run(server: *Server, toplevel: *Toplevel, command: Command) void {
    switch (command) {
        .layout => |target| setLayout(server, toplevel, target),
        .screen_tile => |tile| setLayoutRouted(server, toplevel, .{ .tiled = tile }, false),
        .swap => |swap| swaps.run(toplevel, swap),
        .restore_strip_column => auto_tiling.restoreStripColumn(toplevel),
        .minimize => toplevel.minimize(),
        .restore => toplevel.restore(),
    }
}

/// Where `command` would put `toplevel`, in layout coordinates, for the
/// window grid's preview. Read from the same state and rectangles the move
/// uses. Null when nothing lands anywhere (minimize) or the result is the
/// strip's to work out (leaving a maximize inside a scrolling strip).
pub fn landing(server: *Server, toplevel: *Toplevel, command: Command) ?wlr.Box {
    if (!toplevel.in_world or toplevel.minimized or toplevel.isFullscreen()) return null;
    const target = switch (command) {
        .minimize, .restore => return null,
        .swap => |swap| return swap.box,
        .restore_strip_column => return auto_tiling.stripColumnRestorePreview(toplevel),
        .screen_tile => |tile| return tileBox(toplevel, tile),
        .layout => |layout| layout,
    };
    return switch (target) {
        .automatic => null,
        .maximized => maximizedBox(toplevel),
        .tiled => |tile| tileLanding(server, toplevel, tile),
        .floating => if (toplevel.maximized) maximizeLeaving(toplevel) else if (toplevel.tile != null)
            frameBox(toplevel, toplevel.tile_restore orelse return null)
        else if (toplevel.auto_target != null)
            frameBox(toplevel, toplevel.auto_restore orelse return null)
        else
            null,
    };
}

/// Where Float/Tile would put the window, as `toggleFloating` decides.
/// Null on a tiling workspace, where the tree places it.
pub fn toggleFloatingLanding(server: *Server, toplevel: *Toplevel) ?wlr.Box {
    if (server.world.workspaces.active and server.world.workspaces.tiles(toplevel.workspace_id)) return null;
    if (toplevel.layout() != .floating) return landing(server, toplevel, .{ .layout = .floating });
    return landing(server, toplevel, .{ .layout = toplevel.last_layout orelse return null });
}

/// The output `toplevel` would fill as fullscreen.
pub fn fullscreenBox(server: *Server, toplevel: *Toplevel) ?wlr.Box {
    const output = toplevel.currentOutput() orelse return null;
    var box: wlr.Box = undefined;
    server.output_layout.getBox(output.wlr_output, &box);
    return panorama.fullscreenBox(toplevel, output, box);
}

/// The window's frame as drawn now.
pub fn currentBox(toplevel: *Toplevel) wlr.Box {
    const client = toplevel.clientGeometry();
    return frameBox(toplevel, .{ .x = toplevel.x, .y = toplevel.y, .width = client.width, .height = client.height });
}

fn maximizedBox(toplevel: *Toplevel) ?wlr.Box {
    const output = toplevel.currentOutput() orelse return null;
    return panorama.layoutBoxFor(toplevel, panorama.maximizeFor(toplevel, output));
}

fn maximizeLeaving(toplevel: *Toplevel) ?wlr.Box {
    if (toplevel.scroll_cover) return null;
    // As setMaximized(false): back to the tile it was maximized from.
    if (toplevel.maximize_from) |tile| if (tileBox(toplevel, tile)) |box| return box;
    return frameBox(toplevel, toplevel.maximize_restore orelse return null);
}

fn tileLanding(server: *Server, toplevel: *Toplevel, tile: snap.Tile) ?wlr.Box {
    if (snapsWithinStrip(server, toplevel)) return auto_tiling.stripSnapPreview(toplevel, toplevel.workspace_id, tile);
    return tileBox(toplevel, tile);
}

/// The tile's rectangle as `Toplevel.setTiledOn` computes it.
fn tileBox(toplevel: *Toplevel, tile: snap.Tile) ?wlr.Box {
    const output = toplevel.currentOutput() orelse return null;
    const usable = if (@import("hybrid_zones.zig").forWindow(toplevel)) |zone_view| zone_view.logical else output.usableBox();
    if (usable.width <= 0 or usable.height <= 0) return null;
    return panorama.layoutBoxFor(toplevel, snap.tileRect(usable, tile, toplevel.server.config.compositor.windowGap()));
}

/// The frame around client geometry `geometry` (world coordinates, client
/// size), in layout coordinates.
fn frameBox(toplevel: *Toplevel, geometry: Toplevel.RestoreGeometry) wlr.Box {
    const scale = toplevel.zoom();
    const width = @as(f64, @floatFromInt(geometry.width + 2 * toplevel.borderWidth())) * scale;
    const height = @as(f64, @floatFromInt(geometry.height + toplevel.titlebarHeight() + toplevel.footerHeight())) * scale;
    const world = &toplevel.server.world;
    const top_left = world.toLayout(@floatFromInt(geometry.x), @floatFromInt(geometry.y));
    const bottom_right = world.toLayout(@as(f64, @floatFromInt(geometry.x)) + width, @as(f64, @floatFromInt(geometry.y)) + height);
    const x: i32 = @intFromFloat(@round(top_left.x));
    const y: i32 = @intFromFloat(@round(top_left.y));
    return panorama.layoutBoxFor(toplevel, .{
        .x = x,
        .y = y,
        .width = @as(i32, @intFromFloat(@round(bottom_right.x))) - x,
        .height = @as(i32, @intFromFloat(@round(bottom_right.y))) - y,
    });
}

/// Whether `toggleFloating` would do anything.
pub fn canToggleFloating(server: *Server, toplevel: *Toplevel) bool {
    if (server.world.workspaces.active and server.world.workspaces.tiles(toplevel.workspace_id)) return auto_tiling.canToggleFloating(toplevel);
    return canTile(toplevel) and (toplevel.layout() != .floating or toplevel.last_layout != null);
}

/// Floating ↔ tiled: Super+Ctrl+V on a tiling workspace; elsewhere between
/// floating and the layout last left this way.
pub fn toggleFloating(server: *Server, toplevel: *Toplevel) void {
    if (server.world.workspaces.active and server.world.workspaces.tiles(toplevel.workspace_id)) {
        auto_tiling.execute(server, toplevel, .toggle_floating);
        return;
    }
    const now = toplevel.layout();
    if (now != .floating) {
        toplevel.last_layout = now;
        setLayout(server, toplevel, .floating);
    } else if (toplevel.last_layout) |previous| {
        toplevel.last_layout = null;
        setLayout(server, toplevel, previous);
    }
}

/// Whether the window can take a tile or maximize: not a dialog, not fixed-size.
pub fn canTile(toplevel: *Toplevel) bool {
    if (toplevel.currentIdentity().dialog) return false;
    const limits = toplevel.sizeConstraints();
    const fixed = limits.min_width > 0 and limits.min_height > 0 and limits.min_width == limits.max_width and limits.min_height == limits.max_height;
    return !fixed;
}

/// Puts `toplevel` in `target` from wherever it is, as one undoable step.
pub fn setLayout(server: *Server, toplevel: *Toplevel, target: snap.Layout) void {
    setLayoutRouted(server, toplevel, target, true);
}

fn setLayoutRouted(server: *Server, toplevel: *Toplevel, target: snap.Layout, allow_strip_snap: bool) void {
    if (!toplevel.in_world or toplevel.minimized) return;
    var transaction: ?layout_undo.Transaction = if (server.world.workspaces.active)
        layout_undo.Transaction.begin(server, &.{toplevel.workspace_id})
    else
        null;
    defer if (transaction) |*change| change.finish();
    const before = toplevel.layout();
    if (allow_strip_snap and target == .tiled and snapsWithinStrip(server, toplevel)) {
        var prepared = (auto_tiling.prepareStripSnap(toplevel, toplevel.workspace_id, target.tiled) catch return) orelse return;
        defer prepared.deinit();
        // Where restoring leaves the strip for: the floating geometry, as a
        // drag into the strip records it (`MoveSnap.origin`).
        const origin = if (before == .maximized) toplevel.maximize_restore orelse toplevel.floatingGeometry() else toplevel.floatingGeometry();
        auto_tiling.commitStripSnap(toplevel, &prepared, origin, target.tiled);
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
