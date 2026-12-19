//! The camera: world bounds, applying and sampling it, revealing and navigating to windows, reset, snapping and the per-frame tick.

const std = @import("std");
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const events = @import("../ipc/events.zig");
const camera_mod = @import("../camera.zig");
const anim = @import("ui").anim;
const World = @import("../World.zig");

/// Compute and store camera bounds from the combined output layout rectangle.
pub fn initBounds(world: *World, layout_x: i32, layout_y: i32, layout_w: i32, layout_h: i32) void {
    const scale = if (world.workspaces.mode == .canvas) camera_mod.zoomAtIndex(camera_mod.desktop_steps.len - 1) else 1;
    world.bounds = camera_mod.computeBounds(layout_x, layout_y, layout_w, layout_h, 1 / scale);
}

/// A smaller canvas (including one restored on a smaller output) must still
/// leave a draggable part of each floating frame reachable.
pub fn keepWindowsReachable(world: *World) void {
    const bounds = world.bounds;
    if (world.workspaces.mode != .canvas or bounds.width <= 0 or bounds.height <= 0) return;
    const left = bounds.origin_x - bounds.max_x;
    const right = bounds.origin_x + bounds.width + bounds.max_x;
    const upper = bounds.origin_y - bounds.max_y;
    const bottom = bounds.origin_y + bounds.height + bounds.max_y;
    const input = &world.server.input;
    var iterator = world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (!top.in_world or top.backend_gone or top.closing or top.layout() != .floating or top.isFullscreen()) continue;
        // A display arrangement publishes heads individually. Carry owns
        // these positions until the complete layout is ready.
        if (top.output_arrangement_pending or input.grabbed_toplevel == top or top.isResizing()) continue;
        const strip: f64 = 96;
        const width = @max(1, @as(f64, @floatFromInt(top.chrome_width)) * top.zoom_scale);
        const height = @max(1, @as(f64, @floatFromInt(top.chrome_height)) * top.zoom_scale);
        const visible = @min(strip, width, right - left);
        const x: i32 = @intFromFloat(@round(std.math.clamp(@as(f64, @floatFromInt(top.x)), left - width + visible, right - visible)));
        const y: i32 = @intFromFloat(@round(std.math.clamp(@as(f64, @floatFromInt(top.y)), upper, bottom - @min(strip, height, bottom - upper))));
        if (x != top.x or y != top.y) top.setPosition(x, y);
    }
}

/// Project the world without changing source nodes or client geometry.
pub fn applyCamera(world: *World) void {
    if (world.workspaces.mode != .canvas) world.camera = .{ .focus_zoom = 1 };
    if (!world.allowsOverscroll()) {
        world.camera.clamp(world.bounds);
    }
    // Input updates the authoritative camera immediately. Presentation is
    // synchronized at the output frame (or before a hit test that needs it),
    // so high-rate pan events do not repeatedly walk and damage the scene.
    world.camera_event_pending = true;
    world.server.scheduleFrames();
    if (world.server.idle) |idle| {
        idle.recheckInhibitors();
    }
}

pub fn allowsOverscroll(world: *const World) bool {
    return world.overview.active() or world.panning or world.pan_x.active() or world.pan_y.active();
}

/// Hold backdrops while the camera moves or this output's strip glides.
pub fn holdingGlass(world: *const World, output: *@import("../Output.zig")) bool {
    return world.edge_pan.moving or (world.overview.active() and world.overview.spread.active()) or world.panning or world.pinching or world.pan_x.active() or world.pan_y.active() or world.zoom_anim.active() or
        @import("../scroll_tiling.zig").moving(world.server, output.workspace_id);
}

/// Analytic camera at `now_ms`, for IPC. Presentation still uses `world.camera`
/// as written by the last tick / gesture.
pub fn sampledCamera(world: *const World, now_ms: i64) camera_mod.Camera {
    var cam = world.camera;
    if (world.panning or world.pinching) return cam;
    if (world.zoom_anim.active()) {
        const zoom: f64 = camera_mod.clampZoom(world.zoom_anim.value(now_ms));
        cam.zoom_value = zoom;
        if (world.zoom_keeps_anchor) {
            cam.placeZoom(world.bounds, zoom, world.zoom_world, world.zoom_anchor);
        }
    }
    if (!world.zoom_keeps_anchor) {
        if (world.pan_x.active()) cam.offset_x = world.pan_x.value(now_ms);
        if (world.pan_y.active()) cam.offset_y = world.pan_y.value(now_ms);
    }
    return cam;
}

/// At most one camera event per output frame, even with high-rate input.
pub fn flushCameraEvent(world: *World) void {
    if (!world.camera_event_pending) return;
    world.camera_event_pending = false;
    // Panning moves windows between outputs without moving them in the world.
    var iterator = world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| toplevel.syncForeign();
    const offset = camera_mod.appliedOffset(world.camera);
    if (world.server.ipc) |ipc| {
        const max_xi: i32 = @intFromFloat(@round(world.bounds.max_x));
        const max_yi: i32 = @intFromFloat(@round(world.bounds.max_y));
        events.onCameraChanged(ipc, offset.x, offset.y, max_xi, max_yi, world.camera.targetPercent());
    }
}

/// Minimize on a repeated taskbar click only after the frame is in view.
pub fn isWindowVisible(world: *World, toplevel: *Toplevel, output: *@import("../Output.zig"), policy: camera_mod.RevealPolicy) bool {
    if (!toplevel.frame_tree.node.enabled or toplevel.chrome_width <= 0 or toplevel.chrome_height <= 0) return false;
    if (world.workspaces.mode == .classic) return @import("../workspaces.zig").classicWindowReachable(toplevel, output);
    if (policy == .fully_visible and (world.pan_x.active() or world.pan_y.active())) return false;
    return world.windowFocusOffset(toplevel, output, world.camera, toplevel.worldScale(), policy) == null;
}

/// Reveal `toplevel` on `output` if it is currently offscreen.
pub fn revealIfOffscreen(world: *World, toplevel: *Toplevel, output: *@import("../Output.zig")) void {
    world.workspaces.reveal(toplevel);
    if (@import("../hybrid_zones.zig").settings(&world.workspaces, toplevel.workspace_id) != null) return @import("../hybrid_zones.zig").reveal(toplevel);
    if (world.workspaces.mode != .canvas) return @import("../workspaces.zig").keepClassicWindowVisible(toplevel);
    if (world.windowFocusOffset(toplevel, output, world.camera, toplevel.worldScale(), .mostly_visible)) |offset| {
        world.springPan(offset.x, offset.y, .camera_reveal);
    }
}

pub fn windowFocusOffset(world: *World, toplevel: *Toplevel, output: *@import("../Output.zig"), cam: camera_mod.Camera, scale: f64, policy: camera_mod.RevealPolicy) ?camera_mod.Vec {
    const usable = output.usableBox();
    return camera_mod.focusOffset(cam, world.bounds, .{ .x = @floatFromInt(toplevel.x), .y = @floatFromInt(toplevel.y) }, .{ .x = @as(f64, @floatFromInt(toplevel.chrome_width)) * scale, .y = @as(f64, @floatFromInt(toplevel.chrome_height)) * scale }, .{ .x = @floatFromInt(usable.x), .y = @floatFromInt(usable.y) }, .{ .x = @floatFromInt(usable.width), .y = @floatFromInt(usable.height) }, policy);
}

/// Explicit navigation (Alt+Tab and directional focus).
/// Plain pointer focus does not change the zoom beneath the pointer.
pub fn navigateTo(world: *World, toplevel: *Toplevel, output: *@import("../Output.zig")) void {
    navigate(world, toplevel, output, .mostly_visible);
}

pub fn navigateFromTaskbar(world: *World, toplevel: *Toplevel, output: *@import("../Output.zig")) void {
    navigate(world, toplevel, output, .fully_visible);
}

fn navigate(world: *World, toplevel: *Toplevel, output: *@import("../Output.zig"), policy: camera_mod.RevealPolicy) void {
    world.workspaces.reveal(toplevel);
    if (@import("../hybrid_zones.zig").settings(&world.workspaces, toplevel.workspace_id) != null) return @import("../hybrid_zones.zig").reveal(toplevel);
    if (world.workspaces.mode != .canvas) return @import("../workspaces.zig").keepClassicWindowVisible(toplevel);
    if (!toplevel.in_world or toplevel.minimized) return;
    const mode = world.server.config.compositor.focus_zoom;
    const floating = toplevel.layout() == .floating and !toplevel.isFullscreen();
    toplevel.setZoomBoost(mode == .boost and floating);
    const raw = @as(f64, @floatFromInt(camera_mod.zoom_levels[toplevel.zoom_index])) / 100;
    const changing_camera = mode == .camera and floating and @abs(world.camera.zoom() - camera_mod.clampZoom(1 / raw)) > 1e-6;
    if (mode == .camera and floating) {
        const usable = output.usableBox();
        world.setZoomTarget(1 / raw, 0, @as(f64, @floatFromInt(usable.x)) + @as(f64, @floatFromInt(usable.width)) / 2, @as(f64, @floatFromInt(usable.y)) + @as(f64, @floatFromInt(usable.height)) / 2);
    }
    var destination = world.camera;
    destination.zoom_value = destination.targetZoom();
    // A second taskbar selection can arrive before the previous pan settles.
    if (policy == .fully_visible) {
        if (world.pan_x.active()) destination.offset_x = world.pan_x.to;
        if (world.pan_y.active()) destination.offset_y = world.pan_y.to;
    }
    const scale = if (mode == .boost and floating) 1 / destination.zoom() else raw;
    if (world.windowFocusOffset(toplevel, output, destination, scale, if (changing_camera) .center else policy)) |offset| {
        world.springPan(offset.x, offset.y, .camera_reveal);
    }
}

pub fn refreshFocusZoom(world: *World) void {
    var iterator = world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| toplevel.setZoomBoost(false);
    if (world.server.config.compositor.focus_zoom != .camera and world.camera.focus_zoom != null) {
        world.setZoom(0, world.server.input.cursor.x, world.server.input.cursor.y);
    }
    world.server.scheduleFrames();
}

/// Scroll the camera to bring `toplevel`'s frame into the output's usable area.
/// `output` is used for the usable-area box.
pub fn reveal(
    world: *World,
    toplevel: *Toplevel,
    output: *@import("../Output.zig"),
) void {
    if (world.windowFocusOffset(toplevel, output, world.camera, toplevel.worldScale(), .center)) |offset| {
        world.springPan(offset.x, offset.y, .camera_reveal);
    }
}

/// Reset the camera to the origin and 100%, springing independently on each axis.
pub fn resetCamera(world: *World) void {
    if (world.workspaces.mode != .canvas) return;
    world.mini_map.show(world.server, world.server.input.cursor.x, world.server.input.cursor.y);
    // Record for undo before modifying camera state.
    {
        const cam = world.camera;
        if (cam.offset_x != 0 or cam.offset_y != 0 or cam.zoom_index != 0 or cam.focus_zoom != null) {
            const undo_ms = Server.undoNowMs();
            world.server.undo.record(.{
                .kind = .camera_zoom,
                .press_seq = world.server.undo.press_seq,
                .at_ms = undo_ms,
                .camera = .{ .offset_x = cam.offset_x, .offset_y = cam.offset_y, .zoom_index = cam.zoom_index, .focus_zoom = cam.focus_zoom },
            }, undo_ms);
        }
    }
    const now_ms = anim.nowMs();
    world.panning = false;
    world.pinching = false;
    world.zoom_keeps_anchor = false;
    world.camera.zoom_index = 0;
    world.camera.focus_zoom = null;
    world.syncPanAnims();
    if (!world.zoom_anim.active()) {
        world.zoom_anim = .{ .from = @floatCast(world.camera.zoom_value), .to = @floatCast(world.camera.zoom_value) };
    }
    world.zoom_anim.retargetTo(now_ms, 1, anim.curveFor(.camera_zoom));
    world.pan_target = .camera_reveal;
    world.pan_x.retargetTo(now_ms, 0, anim.curveFor(.camera_reveal));
    world.pan_y.retargetTo(now_ms, 0, anim.curveFor(.camera_reveal));
    if ((world.zoom_anim.settled(now_ms) or !world.zoom_anim.active()) and
        (world.pan_x.settled(now_ms) or !world.pan_x.active()) and
        (world.pan_y.settled(now_ms) or !world.pan_y.active()))
    {
        world.camera = .{};
        world.zoom_anim.cancel(1);
        world.pan_x.cancel(0);
        world.pan_y.cancel(0);
        world.applyCamera();
    } else {
        _ = world.tickCamera(now_ms);
    }
    world.server.input.processCursorMotion(0);
    world.showZoom(world.server.input.cursor.x, world.server.input.cursor.y);
}

pub fn snapCamera(world: *World) void {
    const x: f32 = @floatCast(world.camera.offset_x);
    const y: f32 = @floatCast(world.camera.offset_y);
    const zoom = world.camera.targetZoom();
    world.panning = false;
    world.pinching = false;
    world.zoom_keeps_anchor = false;
    world.camera.zoom_value = zoom;
    world.pan_x.cancel(x);
    world.pan_y.cancel(y);
    world.zoom_anim.cancel(@floatCast(zoom));
}

pub fn tickCamera(world: *World, now_ms: i64) bool {
    var animating = false;
    var moved = false;

    if (!world.pinching and world.zoom_anim.active()) {
        _ = world.zoom_anim.sampleChanged(now_ms, 0.001);
        const target_z = world.camera.targetZoom();
        const settled = world.zoom_anim.settled(now_ms);
        const zoom: f64 = if (settled) target_z else camera_mod.clampZoom(world.zoom_anim.value(now_ms));
        if (world.camera.zoom_value != zoom) {
            world.camera.zoom_value = zoom;
            moved = true;
        }
        if (world.zoom_keeps_anchor) {
            world.camera.placeZoom(world.bounds, zoom, world.zoom_world, world.zoom_anchor);
            if (world.panning) {
                world.pan_raw_x = world.camera.offset_x;
                world.pan_raw_y = world.camera.offset_y;
            }
            moved = true;
        }
        if (settled) {
            world.zoom_anim.cancel(@floatCast(target_z));
            world.camera.zoom_value = target_z;
            world.zoom_keeps_anchor = false;
        } else {
            animating = true;
        }
    }

    if (!world.panning and !world.zoom_keeps_anchor) {
        const pan_x_live = world.pan_x.active();
        const pan_y_live = world.pan_y.active();
        if (tickPanAxis(&world.pan_x, &world.camera.offset_x, now_ms, true, world.bounds, world.camera.zoom(), !world.overview.active())) {
            animating = true;
        }
        if (tickPanAxis(&world.pan_y, &world.camera.offset_y, now_ms, false, world.bounds, world.camera.zoom(), !world.overview.active())) {
            animating = true;
        }
        if (pan_x_live or pan_y_live) moved = true;
    }

    if (moved or animating) {
        world.applyCamera();
        if (!animating) world.server.input.processCursorMotion(0);
    }
    return animating;
}

pub fn tickPanAxis(
    animation: *anim.Anim,
    dest: *f64,
    now_ms: i64,
    is_x: bool,
    bounds: camera_mod.Bounds,
    zoom: f64,
    constrain: bool,
) bool {
    if (!animation.active()) return false;
    _ = animation.sampleChanged(now_ms, anim.quantum_px);
    const limits = camera_mod.offsetLimits(bounds, zoom);
    const low = if (is_x) limits.lo_x else limits.lo_y;
    const high = if (is_x) limits.hi_x else limits.hi_y;
    var value: f64 = animation.value(now_ms);
    if (animation.curve == .decay) {
        if (value < low) {
            animation.retargetWith(now_ms, @floatCast(low), anim.curveFor(.camera_pan), animation.velocity(now_ms));
            value = animation.value(now_ms);
        } else if (value > high) {
            animation.retargetWith(now_ms, @floatCast(high), anim.curveFor(.camera_pan), animation.velocity(now_ms));
            value = animation.value(now_ms);
        }
    }
    dest.* = value;
    if (animation.settled(now_ms)) {
        const rest: f64 = animation.to;
        dest.* = if (!constrain) rest else if (rest < low) low else if (rest > high) high else rest;
        animation.cancel(@floatCast(dest.*));
        return false;
    }
    return true;
}

/// Re-apply rubber-band against current bounds after a layout change mid-drag.
pub fn rebindPan(world: *World) void {
    if (!world.panning) return;
    _ = camera_mod.applyMotionRubber(&world.camera, 0, 0, world.bounds, &world.pan_raw_x, &world.pan_raw_y);
}
