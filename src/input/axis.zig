//! Input scroll axes.

const std = @import("std");
const Input = @import("../Input.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const control_center = @import("../control_center/panel.zig");
const ui_scroll = @import("ui").widgets.scroll_container;
const Pointer = @import("../Pointer.zig");
const libinput = @import("../libinput.zig");
const Toplevel = @import("../Toplevel.zig");
const chrome = @import("../chrome.zig");
const resize = @import("../resize.zig");
const scene_data = @import("../scene_data.zig");
const scroll_motion = @import("../scroll_motion.zig");

pub fn cursorAxis(
    listener: *wl.Listener(*wlr.Pointer.event.Axis),
    event: *wlr.Pointer.event.Axis,
) void {
    const input: *Input = @fieldParentPtr("cursor_axis", listener);
    if (input.blockedVirtual(&event.pointer.base)) return;
    var relative_direction = event.relative_direction;
    var pointer_it = input.pointers.iterator(.forward);
    while (pointer_it.next()) |pointer| {
        if (pointer.device != &event.pointer.base) continue;
        if (libinput.getNaturalScroll(pointer.device)) |natural_scroll| {
            relative_direction = if (natural_scroll) .inverted else .identical;
        }
        break;
    }
    if (input.zoom_device != &event.pointer.base) {
        input.zoom_scroll.reset();
        input.wheel_debounce = .{ .{}, .{} };
    }
    input.zoom_device = &event.pointer.base;
    var delta = event.delta;
    var delta_discrete = event.delta_discrete;
    if (event.source == .wheel and delta_discrete != 0) {
        const debounce = &input.wheel_debounce[@intCast(@backingInt(event.orientation))];
        const notch = debounce.feed(event.time_msec, delta, delta_discrete, input.server.config.input.wheel_debounce_ms) orelse return;
        delta = notch.delta;
        delta_discrete = notch.discrete;
    }
    input.processAxis(event.time_msec, event.orientation, delta, delta_discrete, event.source, relative_direction);
}

/// Two fingers over empty strip move it, as they pan the canvas; over a
/// window they stay the client's. Lifting them (a zero delta) settles it.
fn stripFinger(input: *Input, hit: scene_data.Hit, orientation: wl.Pointer.Axis, delta: f64, delta_discrete: i32) bool {
    const server = input.server;
    if (!server.world.workspaces.active) return false;
    if (input.finger_strip == 0) {
        if (hit != .none or delta == 0 or input.cursor_mode != .passthrough or input.resize_session != null) return false;
        const id = scroll_motion.workspaceAt(server, input.cursor.x, input.cursor.y) orelse return false;
        input.finger_strip = id;
        scroll_motion.begin(server, id, .finger);
    }
    const id = input.finger_strip;
    if (delta == 0 and delta_discrete == 0) {
        input.finger_strip = 0;
        scroll_motion.end(server, id, false);
        return true;
    }
    const dx: f64 = if (orientation == .horizontal_scroll) delta else 0;
    const dy: f64 = if (orientation == .vertical_scroll) delta else 0;
    scroll_motion.scrollBy(server, id, scroll_motion.along(server, id, dx, dy) * server.config.input.pan_speed);
    return true;
}

pub fn processAxis(
    input: *Input,
    time_msec: u32,
    orientation: wl.Pointer.Axis,
    delta: f64,
    delta_discrete: i32,
    source: wl.Pointer.AxisSource,
    relative_direction: wl.Pointer.AxisRelativeDirection,
) void {
    if (delta != 0 or delta_discrete != 0) input.start_key = null;
    if (input.server.idle) |idle| idle.notifyActivity(.pointer);
    if (input.server.locker) |lock| {
        if (lock.client) |client| if (input.server.polkit_dialog == null) client.axis(time_msec, orientation, delta, delta_discrete, source, relative_direction);
        return;
    }
    if (input.server.polkit_dialog != null or input.server.screenshot_selector.output != null) return;
    if (input.server.world.mini_map.dragging) return;
    if (input.server.switcher.active()) return;
    if (input.server.world.overview.active()) {
        // Wheel zooms the preview under the pointer (wheel up enlarges).
        if (orientation == .vertical_scroll) {
            const steps = input.zoom_scroll.feed(delta_discrete, delta, @intCast(@backingInt(source)));
            if (steps != 0) input.server.world.overview.zoom(&input.server.world, steps, input.cursor.x, input.cursor.y);
        }
        return;
    }
    if (input.window_menu.node != null) {
        if (orientation == .vertical_scroll) input.window_menu.scroll(ui_scroll.axisDeltaPx(delta, delta_discrete));
        return;
    }
    if (input.server.tray) |tray| {
        if (tray.menu_item != 0) {
            tray.menuScroll(delta);
            return;
        }
    }
    if (input.isDesktopZoomHeld() and orientation == .vertical_scroll and input.active_buttons == 0 and input.cursor_mode == .passthrough) {
        const zones = @import("../hybrid_zones.zig");
        if (@import("../Output.zig").atLayout(input.server, input.cursor.x, input.cursor.y)) |out| if (zones.at(out, input.cursor.x, input.cursor.y)) |id| {
            if (zones.edit(&input.server.world.workspaces, id)) |zone| {
                const steps = input.zoom_scroll.feed(delta_discrete, delta, @intCast(@backingInt(source)));
                if (steps != 0) {
                    zone.zoom = @intCast(std.math.clamp(@as(i64, zone.zoom) - 5 * @as(i64, steps), 50, 150));
                    zones.changed(input.server, id);
                }
                return;
            }
        };
    }
    if (input.server.world.workspaces.active and input.isSuperHeld()) {
        // On a strip, Super+Shift+wheel and Super+horizontal wheel step
        // through its columns (or rows); Super+wheel still cycles workspaces.
        const strip = scroll_motion.workspaceAt(input.server, input.cursor.x, input.cursor.y);
        const columns = strip != null and (orientation == .horizontal_scroll or input.isShiftHeld());
        if (orientation == .vertical_scroll or columns) {
            const steps = input.zoom_scroll.feed(delta_discrete, delta, @intCast(@backingInt(source)));
            if (steps != 0) {
                if (columns) @import("../scroll_tiling.zig").stepColumns(input.server, strip.?, steps) else input.server.world.workspaces.cycle(input.server, steps > 0);
            }
        }
        return;
    }
    const scroll_hit = scene_data.hitTest(input.server, input.cursor.x, input.cursor.y);
    if (scroll_hit == .volume_popup) {
        const hit = scroll_hit.volume_popup;
        if (orientation == .vertical_scroll) hit.popup.scroll(hit.sx, hit.sy, delta, delta_discrete, input.isShiftHeld());
        return;
    }
    if (scroll_hit == .taskbar) {
        const hit = scroll_hit.taskbar;
        if (hit.bar.appTrayAt(hit.sx, hit.sy)) |index| {
            input.taskbar_focus_scroll.reset();
            if (input.server.tray) |tray| tray.scroll(index, if (delta_discrete != 0) delta_discrete else @intFromFloat(delta), orientation == .horizontal_scroll);
            return;
        }
    } else {
        input.taskbar_focus_scroll.reset();
    }
    if (scroll_hit == .chrome and !input.isAltHeld() and !input.isDesktopZoomHeld()) {
        const res = scroll_hit.chrome;
        if (res.toplevel.tabAt(res.sx, res.sy) != .none) {
            if (delta != 0) res.toplevel.stepTab(delta > 0);
            return;
        }
    }
    if (scroll_hit == .chrome and source == .wheel and orientation == .vertical_scroll and
        input.server.config.input.titlebar_scroll_window_actions and
        input.active_buttons == 0 and input.cursor_mode == .passthrough and input.resize_session == null and
        !input.isAltHeld() and !input.isSuperHeld() and !input.isDesktopZoomHeld())
    {
        const hit = scroll_hit.chrome;
        const window = hit.toplevel;
        if (window.in_world and !window.minimized and !window.fullscreen and !window.rail.parked and
            hit.sy >= 0 and window.onTitle(hit.sx, hit.sy) and
            (!window.verticalChrome() or window.railLayout().action(hit.sx, hit.sy) == .none) and
            window.controlAt(hit.sx, hit.sy) == null and !window.iconAt(hit.sx, hit.sy))
        {
            const motion = if (delta_discrete != 0) @as(f64, @floatFromInt(delta_discrete)) else delta;
            // Follow the wheel's physical direction even if client scrolling is inverted.
            const direction = if (relative_direction == .inverted) -motion else motion;
            switch (input.titlebar_wheel.action(time_msec, direction, window.maximized)) {
                .maximize => window.setMaximized(true),
                .restore => window.setMaximized(false),
                .minimize => window.minimize(),
                .none => {},
            }
            return;
        }
    }
    const canvas = input.server.world.workspaces.mode == .canvas and input.server.world.panorama.output == null;
    const desktop_zoom = input.isDesktopZoomHeld();
    const target: ?*Toplevel = if (!canvas or desktop_zoom) null else switch (scroll_hit) {
        .surface => |res| if (input.isAltHeld()) res.toplevel else null,
        .chrome => |res| if (input.isAltHeld() or res.toplevel.onTitle(res.sx, res.sy)) res.toplevel else null,
        else => null,
    };
    const target_id = if (target) |window| window.id else 0;
    if (input.zoom_target_id != target_id) input.zoom_scroll.reset();
    input.zoom_target_id = target_id;
    if (canvas and (target != null or input.isAltHeld())) {
        if (orientation != .vertical_scroll) return;
        if (!input.canZoom()) {
            input.zoom_scroll.reset();
            return;
        }
        // Discrete steps still, but World.setZoom / Toplevel.setZoomAnimated
        // retarget a spring so repeated wheel ticks stay continuous.
        const steps = input.zoom_scroll.feed(delta_discrete, delta, @intCast(@backingInt(source)));
        if (steps != 0) {
            const index = if (target) |window| window.zoom_index else input.server.world.camera.zoom_index;
            const current: i32 = @intCast(index);
            const max_index: i32 = @intCast(@import("../camera.zig").zoom_levels.len - 1);
            const next: usize = @intCast(std.math.clamp(current + steps, 0, max_index));
            if (next == 0 or next == @as(usize, @intCast(max_index))) input.zoom_scroll.reset();
            if (target) |window| {
                if (next != index) {
                    window.setZoomAnimated(next, input.cursor.x, input.cursor.y);
                } else {
                    @import("../osd.zig").showWindowZoom(window, input.cursor.x, input.cursor.y);
                }
            } else {
                input.server.world.stepZoom(steps, input.cursor.x, input.cursor.y);
            }
        }
        return;
    }
    input.zoom_scroll.reset();
    if (input.cursor_mode == .resize or input.cursor_mode == .pan) return;
    if (source == .finger and input.finger_strip == 0 and input.server.world.workspaces.active and
        @import("../zone_gesture.zig").fingerAxis(input, scroll_hit, if (orientation == .horizontal_scroll) delta else 0, if (orientation == .vertical_scroll) delta else 0)) return;
    if (source == .finger and stripFinger(input, scroll_hit, orientation, delta, delta_discrete)) return;
    // Two-finger touchpad motion over empty desktop is a camera pan, matching
    // the middle-drag rubber-band/fling model. Mouse wheels stay no-ops here.
    const desktop_finger = canvas and source == .finger and (scroll_hit == .none or input.finger_pan);
    if (desktop_finger and input.cursor_mode == .passthrough and input.resize_session == null) {
        if (delta == 0 and delta_discrete == 0) {
            if (input.finger_pan) {
                input.finger_pan = false;
                input.server.world.endPanGesture();
                input.server.scheduleFrames();
            }
            return;
        }
        const zoom = input.server.world.camera.zoom();
        const pan_speed = input.server.config.input.pan_speed;
        if (orientation == .vertical_scroll) {
            input.server.world.panBy(0, -delta * pan_speed / zoom);
        } else {
            input.server.world.panBy(-delta * pan_speed / zoom, 0);
        }
        input.finger_pan = true;
        return;
    }
    // Detented wheel clicks glide in shell panels; touchpads are already smooth.
    const notch = source == .wheel and delta_discrete != 0;
    switch (scroll_hit) {
        .desktop => |hit| {
            if (orientation == .vertical_scroll) hit.desktop.scroll(delta);
            return;
        },
        .wifi_popup => |hit| {
            if (orientation == .vertical_scroll) hit.popup.scrollWheel(ui_scroll.axisDeltaPx(delta, delta_discrete));
            return;
        },
        .transfers_popup => |hit| {
            if (orientation == .vertical_scroll) hit.popup.scrollWheel(ui_scroll.axisDeltaPx(delta, delta_discrete));
            return;
        },
        .mini_map, .zone_control => return,
        .control_center => |hit| {
            if (orientation == .vertical_scroll) {
                control_center.scrollWheel(hit.cc, hit.sx, hit.sy, ui_scroll.axisDeltaPx(delta, delta_discrete), notch);
            }
            return;
        },
        .start_menu => |hit| {
            if (orientation == .vertical_scroll) {
                hit.menu.scrollWheel(hit.sx, hit.sy, ui_scroll.axisDeltaPx(delta, delta_discrete), notch);
            }
            return;
        },
        .dock => |hit| {
            hit.dock.scroll(ui_scroll.axisDeltaPx(delta, delta_discrete));
            return;
        },
        .taskbar => |hit| {
            if (orientation == .vertical_scroll) {
                const delta_px = ui_scroll.axisDeltaPx(delta, delta_discrete);
                if (!hit.bar.scrollRows(hit.sy, delta_px) and !hit.bar.scrollVolume(hit.sx, hit.sy, delta_px, notch)) {
                    const steps = input.taskbar_focus_scroll.feed(
                        delta_discrete,
                        delta,
                        @intCast(@backingInt(source)),
                    );
                    if (!hit.bar.scrollFocus(steps)) {
                        var remaining = steps;
                        while (remaining > 0) : (remaining -= 1) {
                            input.server.world.cycleFocus();
                        }
                        while (remaining < 0) : (remaining += 1) {
                            input.server.world.cycleFocusPrev();
                        }
                    }
                }
            } else {
                input.taskbar_focus_scroll.reset();
            }
            return;
        },
        else => {},
    }
    if (notch) return input.client_wheel.forward(time_msec, orientation, delta, delta_discrete, relative_direction);
    input.seat.pointerNotifyAxis(
        time_msec,
        orientation,
        delta,
        delta_discrete,
        source,
        relative_direction,
    );
}
