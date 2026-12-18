//! Input pointer motion: layout mapping, warping, passthrough and grab motion.

const std = @import("std");
const Input = @import("../Input.zig");
const Toplevel = @import("../Toplevel.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const control_center = @import("../control_center/panel.zig");
const ui_input = @import("ui").input;
const Pointer = @import("../Pointer.zig");
const chrome = @import("../chrome.zig");
const Output = @import("../Output.zig");
const geometry = @import("../geometry.zig");
const resize = @import("../resize.zig");
const snap = @import("../snap.zig");
const scene_data = @import("../scene_data.zig");
const panorama = @import("../world/panorama.zig");
const applyPanCursorDelta = Input.applyPanCursorDelta;
const beginMiddlePanAfterThreshold = Input.beginMiddlePanAfterThreshold;

pub fn cursorMotion(
    listener: *wl.Listener(*wlr.Pointer.event.Motion),
    event: *wlr.Pointer.event.Motion,
) void {
    const input: *Input = @fieldParentPtr("cursor_motion", listener);
    if (input.blockedVirtual(&event.pointer.base)) return;
    @import("../startup.zig").markFirstInput();
    if (input.server.idle) |idle| idle.notifyActivity(.pointer);

    var dx = event.delta_x;
    var dy = event.delta_y;
    const mult = input.accelMultiplier(dx, dy);
    dx *= mult;
    dy *= mult;
    if (dx != 0 or dy != 0) input.start_key = null;

    if (input.server.locker != null or input.server.polkit_dialog != null) {
        input.cursor.move(&event.pointer.base, dx, dy);
        input.lockClientMotion(event.time_msec);
        return;
    }

    if (input.cursor_mode == .passthrough and input.resize_session == null and input.grabbed_toplevel == null) {
        if (input.server.screenshot_selector.output == null and input.isPanModifierHeld() and input.active_buttons == 0 and !input.server.world.mini_map.dragging and !input.cursorOverTaskbar()) {
            const inhibited = if (input.pan_session) |sess| sess.inhibited and sess.trigger == .super_key else false;
            if (!inhibited) {
                input.startPan(.super_key, &event.pointer.base);
            }
        }
    }

    if (input.cursor_mode == .pan) {
        if (input.pan_session) |*sess| if (!sess.inhibited) {
            const prev_x = input.cursor.x;
            const prev_y = input.cursor.y;
            input.cursor.move(&event.pointer.base, dx, dy);
            const actual_dx = input.cursor.x - prev_x;
            const actual_dy = input.cursor.y - prev_y;

            if (actual_dx != 0 or actual_dy != 0) {
                if (!beginMiddlePanAfterThreshold(sess, input.cursor.x, input.cursor.y)) return;
                // Rubber-band past Bounds instead of warping the cursor back:
                // interior pans stay 1:1; overscroll follows with falling gain.
                applyPanCursorDelta(input, actual_dx, actual_dy);
            }
            return;
        };
    }

    const allowed = input.pointer_constraints.clientMotion(event.time_msec, dx, dy, event.unaccel_dx, event.unaccel_dy) orelse return;
    input.cursor.move(&event.pointer.base, allowed.dx, allowed.dy);
    input.processCursorMotion(event.time_msec);
    input.pointer_constraints.sync();
    input.server.world.edge_pan.motion(input);
}

pub fn cursorMotionAbsolute(
    listener: *wl.Listener(*wlr.Pointer.event.MotionAbsolute),
    event: *wlr.Pointer.event.MotionAbsolute,
) void {
    const input: *Input = @fieldParentPtr("cursor_motion_absolute", listener);
    if (input.blockedVirtual(&event.pointer.base)) return;
    if (input.server.idle) |idle| idle.notifyActivity(.pointer);
    var x: f64 = undefined;
    var y: f64 = undefined;
    input.cursor.absoluteToLayoutCoords(&event.pointer.base, event.x, event.y, &x, &y);
    input.layoutMotion(&event.pointer.base, x, y, event.time_msec);
}

/// Absolute pointer motion to a layout point: pointer devices, and touch and
/// tablet input emulating a pointer. The caller sends the pointer frame.
pub fn layoutMotion(input: *Input, device: ?*wlr.InputDevice, x: f64, y: f64, time_msec: u32) void {
    if (x != input.cursor.x or y != input.cursor.y) input.start_key = null;
    @import("../startup.zig").markFirstInput();
    if (input.server.locker != null or input.server.polkit_dialog != null) {
        _ = input.cursor.warpClosest(device, x, y);
        input.lockClientMotion(time_msec);
        return;
    }

    if (input.cursor_mode == .passthrough and input.resize_session == null and input.grabbed_toplevel == null) {
        if (input.server.screenshot_selector.output == null and input.isPanModifierHeld() and input.active_buttons == 0 and !input.server.world.mini_map.dragging and !input.cursorOverTaskbar()) {
            const inhibited = if (input.pan_session) |sess| sess.inhibited and sess.trigger == .super_key else false;
            if (!inhibited) {
                input.startPan(.super_key, device);
            }
        }
    }

    const prev_x = input.cursor.x;
    const prev_y = input.cursor.y;
    if (input.cursor_mode == .pan) {
        _ = input.cursor.warpClosest(device, x, y);
        if (input.pan_session) |*sess| if (!sess.inhibited) {
            const dx = input.cursor.x - prev_x;
            const dy = input.cursor.y - prev_y;
            if (dx != 0 or dy != 0) {
                if (!beginMiddlePanAfterThreshold(sess, input.cursor.x, input.cursor.y)) return;
                applyPanCursorDelta(input, dx, dy);
            }
            return;
        };
        input.processCursorMotion(time_msec);
        return;
    }
    // Absolute devices (tablets, nested backends) still drive relative
    // listeners and constraints, with the layout delta as both deltas.
    const constrained = input.pointer_constraints.active != null;
    const allowed = input.pointer_constraints.clientMotion(time_msec, x - prev_x, y - prev_y, x - prev_x, y - prev_y) orelse return;
    if (constrained) {
        input.cursor.move(device, allowed.dx, allowed.dy);
    } else {
        _ = input.cursor.warpClosest(device, x, y);
    }
    input.processCursorMotion(time_msec);
    input.pointer_constraints.sync();
    input.server.world.edge_pan.motion(input);
}

/// Synthetic absolute motion follows the same pan policy as physical motion.
/// Coordinates are in the output layout, before the world camera transform.
pub fn warpCursor(input: *Input, x: f64, y: f64, time_msec: u32) void {
    if (input.server.locker != null or input.server.polkit_dialog != null) return;
    if (x != input.cursor.x or y != input.cursor.y) input.start_key = null;
    if (input.server.idle) |idle| idle.notifyActivity(.pointer);
    if (input.cursor_mode == .passthrough and input.resize_session == null and
        input.grabbed_toplevel == null and input.active_buttons == 0 and !input.server.world.mini_map.dragging and input.server.screenshot_selector.output == null and
        input.isPanModifierHeld() and !input.cursorOverTaskbar())
    {
        input.startPan(.super_key, null);
    }
    const previous_x = input.cursor.x;
    const previous_y = input.cursor.y;
    if (input.cursor_mode != .pan) {
        const constrained = input.pointer_constraints.active != null;
        const allowed = input.pointer_constraints.clientMotion(time_msec, x - previous_x, y - previous_y, x - previous_x, y - previous_y) orelse {
            input.seat.pointerNotifyFrame();
            return;
        };
        if (constrained) {
            input.cursor.move(null, allowed.dx, allowed.dy);
        } else {
            _ = input.cursor.warp(null, x, y);
        }
        input.processCursorMotion(time_msec);
        input.seat.pointerNotifyFrame();
        input.pointer_constraints.sync();
        input.server.world.edge_pan.motion(input);
        return;
    }
    _ = input.cursor.warp(null, x, y);
    if (input.pan_session) |*session| {
        if (!session.inhibited) {
            const dx = input.cursor.x - previous_x;
            const dy = input.cursor.y - previous_y;
            if (!beginMiddlePanAfterThreshold(session, input.cursor.x, input.cursor.y)) return;
            applyPanCursorDelta(input, dx, dy);
        }
    }
}

/// A client's pointer drag carrying a list of files is under way.
fn draggingFiles(input: *const Input) bool {
    const drag = input.seat.drag orelse return false;
    const source = drag.source orelse return false;
    return drag.grab_type == .keyboard_pointer and @import("../desktop_drop.zig").offersUriList(source);
}

/// An auto-hiding dock shows when the pointer reaches its edge. Moving or
/// resizing a window, or holding a button for a client (a selection dragged to
/// the edge), must not raise it; dragging an app from the start menu does, and
/// so does dragging files from a client, which can be dropped on the Trash.
pub fn updateDockReveal(input: *Input) void {
    const engaged = input.cursor_mode == .passthrough and (input.active_buttons == 0 or input.dock_drag.active() or draggingFiles(input));
    var iterator = input.server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        output.dock.pointerAt(input.cursor.x, input.cursor.y, engaged);
        if (output.taskbar) |bar| bar.pointerAt(input.cursor.x, input.cursor.y, engaged);
    }
}

fn updateWidgetProximity(input: *Input) void {
    if (input.open_start_menu) |menu| {
        const local = menu.projector.localPoint(menu.buffer_node, input.cursor.x, input.cursor.y);
        if (ui_input.updateButtonProximity(&menu.root, @floatCast(local.x), @floatCast(local.y), .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(menu.panel_box.width),
            .h = @floatFromInt(menu.panel_box.height),
        })) {
            menu.requestWidgetRepaint();
        }
    }

    // Mapping the window can move the camera (and so the cursor) before its
    // first layout has built `root`.
    if (input.open_control_center) |cc| {
        if (cc.built_page != null) {
            const local = cc.localPoint(input.cursor.x, input.cursor.y);
            if (ui_input.updateButtonProximity(&cc.root, @floatCast(local.x), @floatCast(local.y), .{
                .x = 0,
                .y = 0,
                .w = @floatFromInt(cc.panel_box.width),
                .h = @floatFromInt(cc.panel_box.height),
            })) {
                cc.requestWidgetRepaint();
            }
        }
    }

    if (input.open_power_menu) |menu| {
        const local = scene_data.toNodeLocal(&menu.buffer_node.node, input.cursor.x, input.cursor.y);
        if (ui_input.updateButtonProximity(&menu.root, @floatCast(local.x), @floatCast(local.y), .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(menu.panel_box.width),
            .h = @floatFromInt(menu.panel_box.height),
        })) {
            menu.requestWidgetRepaint();
        }
    }
}

pub fn processCursorMotion(input: *Input, time_msec: u32) void {
    @import("hypr_cursor.zig").noteScale(input);
    processMotion(input, time_msec, input.server.config.compositor.focus_follows_mouse);
}

/// Restore pointer focus and the cursor after an overlay releases input.
pub fn refreshPointer(input: *Input) void {
    processMotion(input, 0, false);
}

fn processMotion(input: *Input, time_msec: u32, focus_follows_mouse: bool) void {
    if (input.server.locker != null or input.server.polkit_dialog != null) return;
    if (input.server.world.overview.active()) {
        input.server.world.overview.motion(&input.server.world, input.cursor.x, input.cursor.y);
        return;
    }
    if (input.server.switcher.active()) {
        input.server.switcher.motion(input.cursor.x, input.cursor.y);
        return;
    }
    if (@import("../zone_headers.zig").drag(input.server, false, false)) return;
    updateWidgetProximity(input);
    defer input.updateGrabBorderGlow();
    input.positionDragIcon();
    input.drag_dodge.motion();
    input.drag_tab_hover.motion();
    input.drag_taskbar_hover.motion();
    input.updateDockReveal();
    if (input.server.screenshot_selector.output != null) {
        input.server.screenshot_selector.motion(input.cursor.x, input.cursor.y);
        return;
    }
    if (input.window_menu.node != null) {
        input.window_menu.motion(input.cursor.x, input.cursor.y);
        input.seat.pointerClearFocus();
        return;
    }
    if (input.window_grid.isOpen()) {
        input.window_grid.motion(input.cursor.x, input.cursor.y);
        input.seat.pointerClearFocus();
        return;
    }
    if (input.server.tray) |tray| {
        if (tray.menu_item != 0) {
            tray.menuMotion(input.cursor.x, input.cursor.y);
            input.seat.pointerClearFocus();
            return;
        }
    }
    if (input.tiling_grab != null) {
        @import("../tiling_grab.zig").motion(input);
        return;
    }
    switch (input.cursor_mode) {
        .passthrough => passthroughMotion(input, time_msec, focus_follows_mouse),
        .move => input.processMove(),
        .resize => input.processResize(),
        .pan => {}, // handled in cursorMotion / cursorMotionAbsolute
    }
}

/// Over chrome that is not a resize edge: the rail's width handle, else the arrow.
fn railOrDefaultCursor(input: *Input, toplevel: *Toplevel) void {
    if (toplevel.rail.hover == .resize) input.setNamedCursor("ew-resize") else input.setDefaultCursor();
}

fn passthroughMotion(input: *Input, time_msec: u32, focus_follows_mouse: bool) void {
    if (input.rail_drag) |top| return @import("../toplevel/rail.zig").dragMotion(top);
    if (input.grid_press) |press| {
        const dx = input.cursor.x - press.x;
        const dy = input.cursor.y - press.y;
        if (dx * dx + dy * dy < snap.click_slop_px * snap.click_slop_px) return;
        // Not a click: Super+drag moves the window, as before the grid.
        input.grid_press = null;
        input.startMoveFrom(press.toplevel, press.x, press.y, false);
        if (input.cursor_mode == .move) processMove(input);
        return;
    }
    if (input.band_press) |press| {
        const dx = input.cursor.x - press.x;
        const dy = input.cursor.y - press.y;
        if (dx * dx + dy * dy < snap.click_slop_px * snap.click_slop_px) return;
        input.band_press = null;
        press.toplevel.setBandPressed(null);
        // A tile's rim is a control, not a move handle. Traveling past
        // click slop cancels the rim action as well, even if released over it.
        if (press.toplevel.tile != null or press.toplevel.auto_target != null) return;
        // Focus a floating window only when the rim press becomes a move.
        if (!press.toplevel.rail.parked and @import("../workspaces.zig").visible(press.toplevel))
            input.server.world.focus(press.toplevel);
        const below_title = switch (press.slot) {
            .left, .right, .bottom_left, .bottom, .bottom_right => true,
            .top_left, .top, .top_right, .center => false,
        };
        input.startMoveFrom(press.toplevel, press.x, press.y, below_title);
        if (input.cursor_mode == .move) {
            input.setNamedCursor("grabbing");
            processMove(input);
        }
        return;
    }
    if (input.tab_drag) |toplevel| {
        const local = toplevel.frameLocal(input.cursor.x, input.cursor.y);
        const dragging = toplevel.tabMotion(local.x, local.y);
        if (toplevel.tab_drag.pressed()) {
            @import("tab_drop.zig").update(input, toplevel);
        } else {
            @import("tab_drop.zig").clear(input);
            input.tab_drag = null;
        }
        if (dragging) input.setNamedCursor("grabbing");
        return;
    }
    if (input.taskbar_drag) |*session| {
        if (!session.dragging and @import("../taskbar/pointer.zig").dragThresholdCrossed(
            session.press_x,
            session.press_y,
            input.cursor.x,
            input.cursor.y,
        )) {
            session.dragging = true;
        }
        if (session.dragging) {
            input.setNamedCursor("grabbing");
            // Taskbar coordinates are in layout space. The drag remains
            // associated with its original bar even after leaving its bounds.
            const bar = session.bar;
            const axis = if (bar.position.vertical()) input.cursor.y - @as(f64, @floatFromInt(bar.box.y)) else input.cursor.x - @as(f64, @floatFromInt(bar.box.x));
            _ = bar.dragMove(session.window_id, axis);
        }
        return;
    }
    if (input.dock_drag.motion(input)) return;
    if (@import("../volume_popup.zig").routeMotion(input)) return;
    // Shell controls keep receiving motion until release, just like a client's
    // implicit grab. A scrollbar drag may leave the whole window or panel.
    if (input.open_control_center) |cc| {
        if (cc.pointer_down) {
            const local = cc.localPoint(input.cursor.x, input.cursor.y);
            control_center.pointerMotion(cc, local.x, local.y);
            if (cc.appearance.item_drag != null) input.setNamedCursor("grabbing") else input.setShellCursor(ui_input.current.overText());
            input.seat.pointerClearFocus();
            return;
        }
    }
    if (input.open_start_menu) |menu| {
        if (menu.dispatcher.scroll_drag != null) {
            const local = scene_data.toNodeLocal(&menu.buffer_node.node, input.cursor.x, input.cursor.y);
            menu.pointerMotion(local.x, local.y);
            input.setDefaultCursor();
            input.seat.pointerClearFocus();
            return;
        }
    }
    if (input.server.world.mini_map.dragging) {
        input.server.world.mini_map.motion(input.cursor.x, input.cursor.y);
        input.setNamedCursor("grabbing");
        input.seat.pointerClearFocus();
        return;
    }
    if (input.desktop_grab) desktop: {
        if (input.server.desktop) |desktop| {
            // An icon drag that reaches anything but the desktop becomes a
            // Wayland drag (`desktop/embedded_drag.zig`); this motion then
            // goes to the seat's drag grab like any other.
            if (desktop.app.dragging and input.seat.drag == null) switch (scene_data.hitTest(input.server, input.cursor.x, input.cursor.y)) {
                .desktop, .none => {},
                else => if (desktop.handOver()) {
                    input.desktop_grab = false;
                    break :desktop;
                },
            };
            const local = desktop.localPoint(input.cursor.x, input.cursor.y);
            desktop.pointerMotion(local.x, local.y);
            return;
        }
        input.desktop_grab = false;
    }
    // An implicit layer grab keeps surface-local coordinates even when the
    // pointer crosses a normal window or the taskbar during icon selection.
    if (input.active_buttons > 0 and input.seat.drag == null) {
        if (input.seat.pointer_state.focused_surface) |focused| {
            if (wlr.InputPopupSurfaceV2.tryFromWlrSurface(focused.getRootSurface()) != null) {
                if (input.server.text_input) |relay| {
                    if (relay.popupPoint(focused, input.cursor.x, input.cursor.y)) |point| {
                        input.seat.pointerNotifyMotion(time_msec, point.x, point.y);
                        return;
                    }
                }
            }
            if (wlr.LayerSurfaceV1.tryFromWlrSurface(focused.getRootSurface())) |layer| {
                if (layer.data) |data| {
                    const owner: *@import("../LayerSurface.zig") = @ptrCast(@alignCast(data));
                    const local = owner.localPoint(input.cursor.x, input.cursor.y);
                    input.seat.pointerNotifyMotion(time_msec, local.x, local.y);
                    return;
                }
            }
            // Same idea for ordinary client content (toplevels and
            // override-redirect popups): once a button is held, the pointer
            // stays implicitly grabbed by whatever surface it went down on,
            // even past the surface's own bounds or into another window.
            // Re-hit-testing here would silently re-enter a different
            // surface mid-gesture, invalidating the seat's pointer grab
            // serial before the client can recognize a drag-and-drop
            // gesture or extend a text selection past its own edge - this
            // was confirmed to break wl_data_device.start_drag entirely,
            // independent of Xwayland (reproduces with two native Wayland
            // clients). Extrapolate from the last real hit's surface-local/
            // world correspondence rather than the surface's geometry
            // directly, since it may be a subsurface we don't otherwise
            // track the position of.
            const world = @import("targets.zig").pointerGrabWorld(input, input.cursor.x, input.cursor.y);
            const local_x = input.pointer_grab_local_x + (world.x - input.pointer_grab_world_x) / input.pointer_grab_world_scale;
            const local_y = input.pointer_grab_local_y + (world.y - input.pointer_grab_world_y) / input.pointer_grab_world_scale;
            if (input.server.xwayland) |xwayland| if (xwayland.pointer_queue.grabMotion(xwayland, local_x, local_y, time_msec)) return;
            input.seat.pointerNotifyMotion(time_msec, local_x, local_y);
            return;
        }
    }
    if (input.pointer_constraints.holdsFocus()) return;
    const hit = scene_data.hitTest(input.server, input.cursor.x, input.cursor.y);
    input.server.world.panorama.pointerHover(switch (hit) {
        .none, .surface, .chrome, .control_center, .xwayland_unmanaged => true,
        else => false,
    });
    if (input.server.xwayland) |xwayland| switch (hit) {
        .surface, .input_popup, .layer, .xwayland_unmanaged => {},
        else => _ = xwayland.pointer_queue.leave(time_msec),
    };
    input.updateBorderGlow(hit);
    if (hit != .toast) {
        input.clearToastHover();
    }
    var dock_it = input.server.outputs.iterator(.forward);
    while (dock_it.next()) |out| {
        if (hit != .dock or hit.dock.dock != &out.dock) out.dock.leave();
    }
    input.server.world.mini_map.hover(hit == .mini_map);
    if (hit != .power_menu) {
        if (input.open_power_menu) |menu| menu.pointerMotion(-1, -1);
    }
    if (hit != .control_center) {
        if (input.open_control_center) |cc| control_center.pointerLeave(cc);
    }
    if (hit != .start_menu) {
        if (input.open_start_menu) |menu| menu.pointerLeave();
    }
    if (hit != .desktop) {
        if (input.server.desktop) |desktop| desktop.pointerLeave();
    }
    if (hit != .taskbar_preview and hit != .taskbar) @import("../taskbar/preview.zig").pointerAway(input.server);
    if (hit != .battery_popup) {
        if (input.open_battery) |popup| popup.pointerLeave();
    }
    if (hit != .calendar) {
        if (input.open_calendar) |calendar| calendar.pointerLeave();
    }
    if (hit != .wifi_popup) {
        if (input.open_wifi) |popup| popup.pointerLeave();
    }
    if (hit != .transfers_popup) {
        if (input.open_transfers) |popup| popup.pointerLeave();
    }
    switch (hit) {
        .taskbar_preview => |preview| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setDefaultCursor();
            input.seat.pointerClearFocus();
            // After the taskbar's leave: the preview keeps itself open.
            if (input.server.taskbar_preview == preview) preview.pointerOver();
        },
        .mini_map => {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setNamedCursor("grab");
            input.seat.pointerClearFocus();
        },
        .input_popup => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            // Clear any compositor resize/menu cursor before a new client enter.
            if (input.seat.pointer_state.focused_surface != res.surface) input.setDefaultCursor();
            otherClientMotion(input, res.surface, res.sx, res.sy, time_msec);
        },
        .toast => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setToastHover(res.toast);
            res.toast.pointerMotion(res.sx, res.sy);
            input.setDefaultCursor();
            input.seat.pointerClearFocus();
        },
        .dock => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            res.dock.motion(res.sx, res.sy);
            input.setDefaultCursor();
            if (input.seat.drag != null) {
                // The grab-aware clear: a drag must leave the client it was over,
                // or a release here would still drop on it.
                input.seat.pointerNotifyClearFocus();
                input.trash_drop.hover(res.dock.trashAt(res.sx, res.sy));
            } else input.seat.pointerClearFocus();
        },
        .taskbar => |res| {
            input.hovered_resize_edges = null;
            if (input.hovered_taskbar) |previous| {
                if (previous != res.bar) previous.pointerLeave();
            }
            input.hovered_taskbar = res.bar;
            res.bar.pointerMotion(res.sx, res.sy);
            input.setHover(null, null);
            if (input.taskbar_drag) |session| {
                if (session.dragging) {
                    input.setNamedCursor("grabbing");
                } else {
                    input.setDefaultCursor();
                }
            } else {
                input.setDefaultCursor();
            }
            // As over the dock: a drag must leave the client it was over, or a
            // release on the taskbar would still drop on it.
            if (input.seat.drag != null) input.seat.pointerNotifyClearFocus() else input.seat.pointerClearFocus();
        },
        .chrome => |hit_chrome| {
            input.clearTaskbarHover();
            const toplevel = hit_chrome.toplevel;
            const chrome_hit = toplevel.chromeHitAt(hit_chrome.sx, hit_chrome.sy);
            const resize_seam = chrome_hit == .resize and @import("../tiling_grab.zig").seamAt(input, toplevel) != null;
            if (focus_follows_mouse and chrome_hit != .band and !resize_seam and !toplevel.rail.parked) {
                input.server.world.focus(toplevel);
            }
            toplevel.hoverTab(hit_chrome.sx, hit_chrome.sy);
            switch (chrome_hit) {
                .resize => |edges| {
                    input.hovered_resize_edges = edges;
                    input.setHover(toplevel, null);
                    input.setNamedCursor(if (resize_seam) "grab" else edges.cursorName());
                },
                .control => |kind| {
                    input.hovered_resize_edges = null;
                    input.setHover(toplevel, kind);
                    railOrDefaultCursor(input, toplevel);
                },
                .band => |slot| {
                    input.hovered_resize_edges = null;
                    @import("hover.zig").setBandHover(input, toplevel, slot);
                    // A segment that does something on click points; one that
                    // can only be dragged (no command for this window now)
                    // offers the hand. Only this cursor is set, never the
                    // default in between, so wlroots keeps the same image.
                    input.setNamedCursor(if (toplevel.band_hover_disabled) "grab" else "pointer");
                },
                .tab, .icon, .title, .frame => {
                    input.hovered_resize_edges = null;
                    input.setHover(toplevel, null);
                    railOrDefaultCursor(input, toplevel);
                },
            }
            input.seat.pointerClearFocus();
        },
        .wifi_popup => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setDefaultCursor();
            res.popup.motion(res.sx, res.sy);
            input.seat.pointerClearFocus();
        },
        .transfers_popup => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setDefaultCursor();
            res.popup.motion(res.sx, res.sy);
            input.seat.pointerClearFocus();
        },
        .battery_popup => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setDefaultCursor();
            res.popup.pointerMotion(res.sx, res.sy);
            input.seat.pointerClearFocus();
        },
        .calendar => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setDefaultCursor();
            res.calendar.pointerMotion(res.sx, res.sy);
            input.seat.pointerClearFocus();
        },
        .volume_popup => {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            input.setDefaultCursor();
            input.seat.pointerClearFocus();
        },
        .control_center => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            control_center.pointerMotion(res.cc, res.sx, res.sy);
            if (control_center.overDraggable(res.cc, res.sx, res.sy)) input.setNamedCursor("grab") else input.setShellCursor(ui_input.current.overText());
            input.seat.pointerClearFocus();
        },
        .start_menu => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            res.menu.pointerMotion(res.sx, res.sy);
            input.setShellCursor(res.menu.dispatcher.overText());
            input.seat.pointerClearFocus();
        },
        .power_menu => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            res.menu.pointerMotion(res.sx, res.sy);
            input.setDefaultCursor();
            input.seat.pointerClearFocus();
        },
        .surface => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(res.toplevel, null);
            @import("../toplevel/rail.zig").surfaceMotion(res.toplevel);
            if (focus_follows_mouse) {
                input.server.world.focusSurface(res.toplevel, res.surface);
            }
            // Clear any compositor resize/menu cursor before a new client enter.
            if (input.seat.pointer_state.focused_surface != res.surface) input.setDefaultCursor();
            const routed = if (input.server.xwayland) |xwayland| switch (res.toplevel.backend) {
                .xwayland => xwayland.pointer_queue.motion(xwayland, res.toplevel, res.sx, res.sy, time_msec),
                else => xwayland.pointer_queue.otherMotion(xwayland, res.surface, res.sx, res.sy, time_msec),
            } else false;
            if (!routed) {
                input.seat.pointerNotifyEnter(res.surface, res.sx, res.sy);
                input.seat.pointerNotifyMotion(time_msec, res.sx, res.sy);
            }
            const scale = res.toplevel.worldScale() * @import("../hybrid_zones.zig").scaleFor(res.toplevel) / res.toplevel.surfaceScale();
            input.rememberPointerGrab(@import("../world/panorama.zig").membership(res.toplevel), res.sx, res.sy, scale);
        },
        .layer => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            // Clear any compositor resize/menu cursor before a new client enter.
            if (input.seat.pointer_state.focused_surface != res.surface) input.setDefaultCursor();
            otherClientMotion(input, res.surface, res.sx, res.sy, time_msec);
        },
        .xwayland_unmanaged => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            // Clear any compositor resize/menu cursor before a new client enter.
            if (input.seat.pointer_state.focused_surface != res.surface) input.setDefaultCursor();
            otherClientMotion(input, res.surface, res.sx, res.sy, time_msec);
            input.rememberPointerGrab(res.owner.paneMembership(), res.sx, res.sy, res.owner.zoneScale() / input.server.xwaylandScale());
        },
        .desktop => |res| {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            // Defer focus clearing to the active pointer grab so wlroots
            // updates its DnD drag focus as well as ordinary pointer focus.
            input.seat.pointerNotifyClearFocus();
            res.desktop.pointerMotion(res.x, res.y);
            if (input.seat.drag != null) res.desktop.dragHover();
        },
        .zone_control, .none => {
            input.hovered_resize_edges = null;
            input.clearTaskbarHover();
            input.setHover(null, null);
            const cursor = if (hit == .zone_control) hit.zone_control.resizeCursor() else null;
            if (cursor) |name| input.setNamedCursor(name) else input.setDefaultCursor();
            input.seat.pointerClearFocus();
        },
    }
}

pub fn processMove(input: *Input) void {
    const toplevel = input.grabbed_toplevel orelse {
        input.clearGrab();
        return;
    };
    // A press that turns into a drag doesn't start a double-click.
    if (input.title_press) |press| {
        if (@abs(input.cursor.x - press.x) > snap.double_click_px or @abs(input.cursor.y - press.y) > snap.double_click_px) input.title_press = null;
    }
    if (input.move_snap.unsnap_from) |from| {
        if (@abs(input.cursor.x - from.x) < snap.unsnap_px and @abs(input.cursor.y - from.y) < snap.unsnap_px) return;
        input.move_snap.unsnap_from = null;
        input.floatGrabbed(toplevel);
    }
    if (@import("../hybrid_zones.zig").preview(toplevel)) return;
    const from = panorama.membership(toplevel);
    const in_panorama = from != .none and panorama.overMat(input.server, input.cursor.x, input.cursor.y);
    if (in_panorama) {
        if (panorama.dropPreview(toplevel)) return;
        input.move_snap.preview.hide();
        if (panorama.paneAt(input.server, input.cursor.x, input.cursor.y) != from) return;
    }
    defer input.updateSnapTarget(toplevel);
    const point = panorama.worldFor(toplevel, input.cursor.x, input.cursor.y);
    var pos = geometry.Vec2.toI32(.{
        .x = point.x - input.grab_x,
        .y = point.y - input.grab_y,
    });
    // A bar reserved along the top edge stops the frame at its lower edge, so
    // the titlebar can't be dragged out of reach behind it.
    if (topBarLimit(input)) |limit| {
        const layout = input.server.world.toLayout(@floatFromInt(pos.x), @floatFromInt(pos.y));
        if (layout.y < limit) pos.y = @intFromFloat(@round(input.server.world.toWorld(layout.x, limit).y));
    }
    toplevel.setPosition(pos.x, pos.y);
    // Over another window's strip it would join that window's tab group.
    @import("window_drop.zig").update(input, toplevel);
}

/// Layout y a dragged frame's top may not pass: the usable area's top on the
/// output under the cursor, unless another output lies above it.
fn topBarLimit(input: *Input) ?f64 {
    const output = Output.atLayout(input.server, input.cursor.x, input.cursor.y) orelse return null;
    var full: wlr.Box = undefined;
    input.server.output_layout.getBox(output.wlr_output, &full);
    const usable = output.usableBox();
    if (usable.y <= full.y) return null;
    if (Output.atLayout(input.server, input.cursor.x, @as(f64, @floatFromInt(full.y)) - 1) != null) return null;
    return @floatFromInt(usable.y);
}

pub fn processResize(input: *Input) void {
    const session = &(input.resize_session orelse {
        input.cursor_mode = .passthrough;
        return;
    });
    if (session.settling) return;

    const toplevel = session.toplevel;
    const cursor_world = panorama.worldFor(toplevel, input.cursor.x, input.cursor.y);
    const cursor_x = cursor_world.x / toplevel.worldScale();
    const cursor_y = cursor_world.y / toplevel.worldScale();
    const active_constraints = toplevel.sizeConstraints();

    // Each participant measures the same pointer in its own unscaled
    // client space. Their snapshots select opposite edges, so the shared
    // boundary moves in opposite directions while both outer edges stay put.
    var desired = resize.computeDesiredClientSize(
        session.snapshot,
        cursor_x,
        cursor_y,
        active_constraints,
    );
    var peer_desired: ?resize.ClientSize = null;
    if (session.peer) |peer| {
        if (resize.computeCoupledHorizontalClientSizes(
            session.snapshot,
            peer.snapshot,
            cursor_x,
            active_constraints,
            peer.toplevel.sizeConstraints(),
            .{ .active = toplevel.worldScale(), .peer = peer.toplevel.worldScale() },
        )) |coupled| {
            desired = coupled.active;
            peer_desired = coupled.peer;
        } else {
            peer_desired = resize.computeDesiredClientSize(
                peer.snapshot,
                cursor_world.x / peer.toplevel.worldScale(),
                cursor_world.y / peer.toplevel.worldScale(),
                peer.toplevel.sizeConstraints(),
            );
        }
    }
    var changed = false;
    if (desired.width != session.latest_desired_size.width or desired.height != session.latest_desired_size.height) {
        session.latest_desired_size = desired;
        session.dirty = true;
        changed = true;
    }
    @import("../effects/window_move.zig").resizeMotion(toplevel, cursor_world);

    if (session.peer) |*peer| {
        const next_size = peer_desired.?;
        if (next_size.width != peer.latest_desired_size.width or
            next_size.height != peer.latest_desired_size.height)
        {
            peer.latest_desired_size = next_size;
            peer.dirty = true;
            changed = true;
        }
    }

    if (changed) {
        if (session.pacing_output) |out| {
            out.wlr_output.scheduleFrame();
        } else {
            input.server.scheduleFrames();
        }
    }
}

fn otherClientMotion(input: *Input, surface: *wlr.Surface, sx: f64, sy: f64, time: u32) void {
    if (input.server.xwayland) |xwayland| if (xwayland.pointer_queue.otherMotion(xwayland, surface, sx, sy, time)) return;
    input.seat.pointerNotifyEnter(surface, sx, sy);
    input.seat.pointerNotifyMotion(time, sx, sy);
}
