//! Tile moves are staged until release. Split and strip resizes are live,
//! with an owned tree or strip snapshot for cancellation; gestures retain
//! IDs, never borrowed nodes. A drag near the end of a scrolling display
//! scrolls its strip.
const std = @import("std");
const Input = @import("Input.zig");
const Top = @import("Toplevel.zig");
const panorama = @import("world/panorama.zig");
const layout = @import("auto_layout.zig");
const scroll = @import("scroll_layout.zig");
const seam_resize = @import("scroll_resize_seam.zig");
const seam_visual = @import("toplevel/resize_seam_visual.zig");
const SeamShapes = seam_visual.Shapes;
const scroll_motion = @import("scroll_motion.zig");
const tiling = @import("auto_tiling.zig");
const tile_drag = @import("desktop_model").tile_drag;
const unsnap_px = @import("snap.zig").unsnap_px;
const gpa = @import("main.zig").gpa;
const wlr = @import("wlroots");
const Self = @This();

id: u64,
workspace: u8,
kind: tile_drag.Kind,
button: u32,
start_x: f64,
start_y: f64,
last_x: f64,
last_y: f64,
moved: bool = false,
horizontal: ?layout.Split = null,
vertical: ?layout.Split = null,
snapshot: ?layout.Tree = null,
/// A strip resize: the seam or edges the pointer holds, and the strip to
/// restore on Escape.
strip: ?StripResize = null,
undo_snapshot: ?*@import("layout_undo.zig").Snapshot = null,
drop: ?tiling.Drop = null,

const StripResize = struct {
    snapshot: scroll.Strip,
    seam: ?seam_resize.Seam = null,
    edges: tile_drag.StripEdges = .{},
};

pub fn seamAt(input: *const Input, top: *Top) ?seam_resize.Seam {
    if (top.workspace_id == 0 or !seam_visual.tradesSpace(top) or
        !@import("scroll_tiling.zig").scrolling(input.server, top.workspace_id)) return null;
    const strip = &input.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const point = panorama.worldFor(top, input.cursor.x, input.cursor.y);
    return seam_resize.pick(strip, SeamShapes{ .server = input.server, .workspace = top.workspace_id }, tiling.key(top), @intFromFloat(@floor(point.x)), @intFromFloat(@floor(point.y)));
}

pub fn isSeam(grab: *const Self) bool {
    return if (grab.strip) |strip| strip.seam != null else false;
}

pub fn beginSeam(input: *Input, top: *Top, edges: wlr.Edges, button: u32) bool {
    const seam = seamAt(input, top) orelse return false;
    return beginWithSeam(input, top, edges, button, seam);
}

pub fn begin(input: *Input, top: *Top, edges: ?wlr.Edges, button: u32) bool {
    return beginWithSeam(input, top, edges, button, null);
}

fn beginWithSeam(input: *Input, top: *Top, edges: ?wlr.Edges, button: u32, seam: ?seam_resize.Seam) bool {
    if (!input.server.world.workspaces.active or top.auto_target == null or top.minimized or top.fullscreen or top.maximized) return false;
    if (input.tiling_grab != null) input.finishTilingGrab(false);
    if (input.resize_session != null) input.cancelResize();
    input.server.world.workspaces.tiler.flushNow(input.server);
    if (top.auto_target == null) return false;
    const tree = &input.server.world.workspaces.tiler.trees[top.workspace_id - 1];
    var session: Self = .{ .id = top.id, .workspace = top.workspace_id, .kind = if (edges != null) .resize else .move, .button = button, .start_x = input.cursor.x, .start_y = input.cursor.y, .last_x = input.cursor.x, .last_y = input.cursor.y };
    if (edges) |grabbed| {
        if (input.server.world.workspaces.layoutOf(top.workspace_id) == .scrolling) {
            const strip = &input.server.world.workspaces.tiler.strips[top.workspace_id - 1];
            var resize = if (seam != null)
                StripResize{ .snapshot = .{}, .seam = seamAt(input, top) orelse return true }
            else
                StripResize{ .snapshot = .{}, .edges = tile_drag.StripEdges.hold(strip, tiling.key(top), grabbed.toModel()) orelse return true };
            resize.snapshot = strip.clone(gpa) catch return true;
            session.strip = resize;
            session.undo_snapshot = @import("layout_undo.zig").capture(input.server, &.{top.workspace_id});
        } else {
            const held = tile_drag.Splits.hold(tree, tiling.key(top), grabbed.toModel()) orelse return true;
            session.horizontal = held.horizontal;
            session.vertical = held.vertical;
            session.snapshot = tree.clone(gpa) catch return true;
            session.undo_snapshot = @import("layout_undo.zig").capture(input.server, &.{top.workspace_id});
        }
    }
    top.pending_restore = null;
    input.tiling_grab = session;
    input.grabbed_toplevel = top;
    input.cursor_mode = if (edges != null) .resize else .move;
    if (edges != null) top.wakeCornerAccents();
    input.move_snap.preview.hide();
    input.setHover(null, null);
    input.seat.pointerClearFocus();
    input.pointer_constraints.sync();
    const travel = if (session.strip) |strip|
        strip.edges.travel(input.server.world.workspaces.tiler.strips[top.workspace_id - 1].direction == .horizontal)
    else
        session.splits().travel();
    input.setNamedCursor(if (edges == null or session.isSeam()) "grabbing" else travel.cursorName());
    return true;
}

fn splits(session: *const Self) tile_drag.Splits {
    return .{ .horizontal = session.horizontal, .vertical = session.vertical };
}

/// A live strip resize from where it started.
fn resizeStrip(input: *Input, session: *Self, top: *Top, dx: f64, dy: f64) void {
    const resize = session.strip.?;
    const strip = &input.server.world.workspaces.tiler.strips[session.workspace - 1];
    const delta: tile_drag.StripDelta = .from(strip.direction == .horizontal, dx, dy);
    if (resize.seam) |seam| {
        // Either can be maximized meanwhile, by a client or a shortcut.
        for ([_]scroll.Key{ seam.first, seam.second }) |member| {
            const tile = @import("scroll_tiling.zig").windowFor(input.server, session.workspace, member) orelse return;
            if (!seam_visual.tradesSpace(tile)) return;
        }
        if (seam_resize.resize(strip, &resize.snapshot, seam, if (seam.along) delta.along else delta.across)) {
            input.server.world.workspaces.tiler.schedule(input.server);
        }
        return;
    }
    resize.edges.drag(strip, tiling.key(top), delta);
    input.server.world.workspaces.tiler.schedule(input.server);
}

pub fn motion(input: *Input) void {
    const session = &(input.tiling_grab orelse return);
    if (input.cursor.x == session.last_x and input.cursor.y == session.last_y) return;
    session.last_x = input.cursor.x;
    session.last_y = input.cursor.y;
    const top = input.server.findToplevelById(session.id) orelse {
        input.finishTilingGrab(false);
        return;
    };
    const pane: panorama.Pane = if (session.kind == .resize) panorama.membership(top) else .none;
    const from = panorama.sourcePoint(input.server, pane, session.start_x, session.start_y);
    const to = panorama.sourcePoint(input.server, pane, input.cursor.x, input.cursor.y);
    const scale = if (@import("hybrid_zones.zig").forWindow(top)) |zone_view| zone_view.scale else 1;
    const dx = (to.x - from.x) / scale;
    const dy = (to.y - from.y) / scale;
    if (!session.moved and !tile_drag.passes(dx, dy, unsnap_px)) return;
    session.moved = true;
    input.title_press = null;
    if (session.kind == .resize and session.strip != null) return resizeStrip(input, session, top, dx, dy);
    if (session.kind == .resize) {
        const tree = &input.server.world.workspaces.tiler.trees[session.workspace - 1];
        session.splits().drag(tree, tiling.key(top), dx, dy);
        input.server.world.workspaces.tiler.schedule(input.server);
        return;
    }
    const pointer = dropPoint(top);
    if (pointer) |at| scroll_motion.dragEdge(input.server, at.x, at.y) else scroll_motion.stopEdges(input.server);
    updatePreview(input, session, top, false);
}

/// Membership/constraint changes can move a target even if the pointer is still.
pub fn refreshPreview(input: *Input) void {
    const session = &(input.tiling_grab orelse return);
    if (session.kind != .move or !session.moved) return;
    const top = input.server.findToplevelById(session.id) orelse return;
    updatePreview(input, session, top, true);
}

fn dropPoint(top: *const Top) ?@import("camera.zig").Vec {
    const input = &top.server.input;
    const x = input.cursor.x;
    const y = input.cursor.y;
    const pane = panorama.membership(top);
    if (pane != .none and panorama.overMat(top.server, x, y)) {
        if (panorama.paneAt(top.server, x, y) != pane) return null;
        return panorama.sourcePoint(top.server, pane, x, y);
    }
    return .{ .x = x, .y = y };
}

fn updatePreview(input: *Input, session: *Self, top: *Top, force: bool) void {
    if (panorama.dropPreview(top)) {
        session.drop = null;
        return;
    }
    const drop = if (dropPoint(top)) |at| tiling.dropAt(top, at.x, at.y) else null;
    if (!force and std.meta.eql(drop, session.drop) and (drop == null or input.server.world.workspaces.tiles(drop.?.workspace))) return;
    session.drop = drop;
    input.move_snap.preview.hide();
    const target = drop orelse return;
    var prepared = (tiling.prepareDrop(top, target) catch return) orelse return;
    defer prepared.deinit();
    input.move_snap.preview.show(input.server.overlay_tree, panorama.layoutBoxFor(top, prepared.rect));
    input.server.scheduleFrames();
}

pub fn finish(input: *Input, commit: bool) void {
    if (commit and input.server.world.workspaces.tiler.idle != null) {
        const pending = input.tiling_grab orelse return;
        // The final motion and release can arrive in the same input batch.
        // Apply the queued split while the grab still identifies the preview.
        if (tile_drag.flushesBeforeRelease(pending.kind, pending.moved, pending.strip != null, pending.isSeam())) input.server.world.workspaces.tiler.flushNow(input.server);
    }
    var session = input.tiling_grab orelse return;
    input.tiling_grab = null;
    input.cursor_mode = .passthrough;
    input.grabbed_toplevel = null;
    input.move_snap.preview.hide();
    scroll_motion.stopEdges(input.server);
    defer {
        if (session.snapshot) |*tree| tree.deinit(gpa);
        if (session.strip) |*resize| resize.snapshot.deinit(gpa);
        if (session.undo_snapshot) |snapshot| snapshot.destroy();
        input.setDefaultCursor();
        input.pointer_constraints.sync();
        input.server.scheduleFrames();
    }
    if (!commit) {
        if (session.snapshot) |tree| {
            const current = &input.server.world.workspaces.tiler.trees[session.workspace - 1];
            current.deinit(gpa);
            current.* = tree;
            session.snapshot = null;
            // Reconcile live membership: a closed window must never reappear.
            input.server.world.workspaces.tiler.schedule(input.server);
        }
        if (session.strip) |*resize| {
            const current = &input.server.world.workspaces.tiler.strips[session.workspace - 1];
            current.deinit(gpa);
            current.* = resize.snapshot;
            resize.snapshot = .{};
            input.server.world.workspaces.tiler.schedule(input.server);
        }
        return;
    }
    if (!session.moved) return;
    if (session.kind == .resize) {
        @import("layout_undo.zig").record(input.server, session.undo_snapshot);
        session.undo_snapshot = null;
        return;
    }
    const top = input.server.findToplevelById(session.id) orelse return;
    if (panorama.drop(top, null)) return;
    const point = dropPoint(top) orelse return;
    const drop = tiling.dropAt(top, point.x, point.y) orelse return;
    var prepared = (tiling.prepareDrop(top, drop) catch return) orelse return;
    defer prepared.deinit();
    const floating = !input.server.world.workspaces.tiles(drop.workspace);
    tiling.commitDrop(top, drop, &prepared);
    if (floating) {
        top.clearAutoTile(true);
        top.setPosition(prepared.rect.x, prepared.rect.y);
    }
}
