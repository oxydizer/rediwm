const policy = @import("desktop_model").magnetic;
const log = @import("std").log.scoped(.magnetic);
const Input = @import("../Input.zig");
const Top = @import("../Toplevel.zig");
const snap = @import("../snap.zig");
const wl = @import("wayland").server.wl;
const Box = @import("wlroots").Box;

pub const State = struct {
    timer: ?*wl.EventSource = null,
    candidate: ?u64 = null,
    waiting: bool = false,
    joined: bool = false,
    previous_height: ?i32 = null,
    x: f64 = 0,
    y: f64 = 0,
};

fn eligible(top: *Top) bool {
    return top.backend == .xdg and top.in_world and top.isMapped() and !top.closing and
        !top.minimized and !top.rail.parked and !top.isMaximized() and !top.isFullscreen() and
        top.auto_target == null and !top.isModal() and top.parentWindow() == null and
        top.server.world.modalHolder(top) == top and @import("../window_visibility.zig").visible(top) and
        top.zoom() == 1 and @import("../hybrid_zones.zig").forWindow(top) == null;
}

pub fn canArm(input: *Input, top: *Top, edges: @import("../resize.zig").Edges) bool {
    return input.server.world.workspaces.mode == .classic and !edges.top and !edges.bottom and
        edges.left != edges.right and top.tile == (if (edges.right) snap.Tile.left else snap.Tile.right) and
        top.tile_target != null and eligible(top);
}

pub fn arm(input: *Input) void {
    const session = &input.resize_session.?;
    const timer = input.server.wl_server.getEventLoop().addTimer(*Input, expired, input) catch {
        session.toplevel.leaveLayout();
        return;
    };
    session.magnet = .{ .timer = timer, .waiting = true, .x = input.cursor.x, .y = input.cursor.y };
    timer.timerUpdate(policy.preview_ms) catch {
        log.warn("cannot schedule preview", .{});
        stop(input);
        return;
    };
    log.debug("waiting on window {d}", .{session.toplevel.id});
}

pub fn stop(input: *Input) void {
    const session = &(input.resize_session orelse return);
    const state = &session.magnet;
    if (state.timer) |timer| timer.remove();
    state.timer = null;
    if (state.candidate != null) {
        input.move_snap.preview.hide();
        input.setBorderGlowTarget(null);
        state.candidate = null;
    }
}

/// Ignore pointer noise while holding an inner edge. Keep the original
/// resize snapshot so crossing the threshold applies the entire drag.
pub fn holding(input: *Input) bool {
    const session = &(input.resize_session orelse return false);
    const state = &session.magnet;
    if (!state.waiting) return false;
    const dx = input.cursor.x - state.x;
    const dy = input.cursor.y - state.y;
    if (state.timer != null and dx * dx + dy * dy < snap.click_slop_px * snap.click_slop_px) return true;
    if (dx == 0 and dy == 0) return true;
    log.debug("ordinary resize after motion ({d:.1}, {d:.1})", .{ dx, dy });
    stop(input);
    state.waiting = false;
    session.toplevel.leaveLayout();
    return false;
}

fn fits(top: *Top, rect: Box) bool {
    const limits = top.sizeConstraints();
    const width = rect.width - top.horizontalFrame();
    const height = rect.height - top.titlebarHeight() - top.footerHeight();
    return width >= @max(limits.min_width, limits.control_min_width) and height >= limits.min_height and
        (limits.max_width == 0 or width <= limits.max_width) and
        (limits.max_height == 0 or height <= limits.max_height);
}

fn select(top: *Top, frozen: ?u64, rect: Box, side: snap.Tile) ?*Top {
    const output = top.currentOutput() orelse return null;
    var best: ?*Top = null;
    var best_rank: ?policy.Rank = null;
    var iterator = top.server.world.toplevels.iterator(.forward);
    while (iterator.next()) |other| {
        if (other == top or !other.in_world or other.workspace_id != top.workspace_id or other.currentOutput() != output) continue;
        if (other.tile == side) return null;
        if (frozen != null and frozen != other.id) continue;
        if (other.tile != null or !eligible(other) or !fits(other, rect)) continue;
        const geom = other.clientGeometry();
        const frame = other.chromeSizeForClient(geom.width, geom.height);
        const pos = top.server.world.toLayout(@floatFromInt(other.x), @floatFromInt(other.y));
        const x: i64 = @intFromFloat(pos.x);
        const y: i64 = @intFromFloat(pos.y);
        const score = policy.rank(rect, side == .right, x, y, frame.w, frame.h) orelse continue;
        if (score.betterThan(best_rank)) {
            best = other;
            best_rank = score;
        }
    }
    return best;
}

fn expired(input: *Input) c_int {
    const session = &(input.resize_session orelse return 0);
    const state = &session.magnet;
    var rearmed = false;
    defer if (!rearmed) stop(input);
    const top = session.toplevel;
    if (!canArm(input, top, session.edges) or input.cursor_mode != .resize) {
        log.debug("anchor no longer eligible", .{});
        return 0;
    }
    const output = top.currentOutput() orelse return 0;
    const usable = output.usableBox();
    const gap = input.server.config.compositor.windowGap();
    const own = snap.tileRect(usable, top.tile.?, gap);
    const frame = top.chromeSizeForClient(session.snapshot.initial_client_width, session.snapshot.initial_client_height);
    const pos = input.server.world.toLayout(@floatFromInt(top.x), @floatFromInt(top.y));
    // A client can still report its old height after the work area changes.
    // The inner edge must line up exactly. Reconcile height only on join.
    if (!fits(top, own) or frame.w != own.width or pos.x != @as(f64, @floatFromInt(own.x)) or pos.y != @as(f64, @floatFromInt(own.y))) {
        log.debug("anchor differs from half: {d}x{d} vs {d}x{d}", .{ frame.w, frame.h, own.width, own.height });
        return 0;
    }
    const side: snap.Tile = if (session.edges.right) .right else .left;
    const rect = snap.tileRect(usable, side, gap);
    const peer = select(top, state.candidate, rect, side) orelse {
        log.debug("no eligible floating peer", .{});
        return 0;
    };
    if (state.candidate == null) {
        log.debug("preview window {d}", .{peer.id});
        state.candidate = peer.id;
        input.move_snap.preview.show(input.server.overlay_tree, rect);
        @import("hover.zig").setBorderGlowPair(input, top, peer);
        const edge = if (side == .right) peer.x else peer.x + peer.chromeSizeForClient(peer.clientGeometry().width, peer.clientGeometry().height).w - 1;
        const probe = input.server.world.toLayout(@floatFromInt(edge), @floatFromInt(peer.y));
        peer.setGlow(peer.glowProbe(probe.x, probe.y + @as(f64, @floatFromInt(peer.clientGeometry().height)) / 2));
        state.timer.?.timerUpdate(policy.dock_ms) catch return 0;
        rearmed = true;
        return 0;
    }
    peer.setTiledOn(output, side);
    if (peer.tile != side or peer.tile_target == null) return 0;
    peer.setPosition(peer.tile_target.?.x, peer.tile_target.?.y);
    peer.finishSizeAnimation();
    @import("../effects/window_move.zig").cancelFor(input.server, top.id);
    state.waiting = false;
    state.joined = true;
    // Classic records a single window. Include the peer even if the
    // pointer is released before moving the new divider.
    if (input.server.undo.pending) |*change| {
        if (change.kind == .resize and change.window != null and change.window.?.id == top.id)
            change.docked_peer = peer.id;
    }
    log.debug("joined window {d}", .{peer.id});
    session.peer = @import("grabs.zig").peerSession(input, top, peer, session.edges, true);
    const height = own.height - top.titlebarHeight() - top.footerHeight();
    if (session.snapshot.initial_client_height != height or top.tile_target.?.height != height) {
        state.previous_height = session.snapshot.initial_client_height;
        top.tile_target.?.height = height;
        session.snapshot.initial_client_height = height;
        session.latest_desired_size.height = height;
        session.dirty = true;
        @import("../toplevel/paired_resize.zig").present(top, session.latest_desired_size);
    }
    peer.setResizing(true);
    const target = peer.tile_target.?;
    session.peer.?.outstanding_configure = peer.requestSize(target.width, target.height);
    @import("../toplevel/paired_resize.zig").present(peer, session.peer.?.latest_desired_size);
    return 0;
}
