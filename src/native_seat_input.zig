// Parent, libinput and emulated touch events share these handlers. Parent
// serials never cross displays; every client event gets a child serial.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const focus = @import("native_seat_focus.zig");
const grab = @import("native_seat_grab.zig");
const border_trace = @import("native_border_input_trace.zig");
const switcher = @import("native_switcher.zig");
const windows = @import("native_seat_windows.zig");
const settled = @import("native_state_note.zig").settled;
const start_tap = @import("input/start_tap.zig");
const installed = @hasDecl(@import("root"), "Host");
const tab_drag = @import("native_tab_drag.zig");
const TabGroup = @import("native_tab_group.zig");
const StartTap = start_tap.Lease(u8); // per-device receipt checked in direct input
const Seat = c.struct_seat;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Pointer = ?*c.struct_wl_pointer;
const Keyboard = ?*c.struct_wl_keyboard;
const Window = ?*c.struct_wl_surface;
const Devices = wl.Resources;

fn from(data: ?*anyopaque) *Seat {
    return @ptrCast(@alignCast(data.?));
}

// A real pointer event ends pointer emulation from touch.
fn interruptTouch(seat: *Seat, pointer: Pointer) void {
    if (pointer != null and seat.touch.emulating) c.touch_interrupt(&seat.touch);
}

fn count(seat: *Seat, pressed: bool) void {
    if (pressed) {
        seat.buttons += 1;
        seat.presses +%= 1;
    } else seat.buttons -|= 1;
    if (seat.buttons == 0) settled(seat.server);
}

pub export fn seat_enter(data: ?*anyopaque, pointer: Pointer, parent_serial: u32, _: Window, x: c.wl_fixed_t, y: c.wl_fixed_t) void {
    const seat = from(data);
    seat.start_tap = 0;
    interruptTouch(seat, pointer);
    seat.cursor.parent_serial = parent_serial;
    seat.cursor.inside = true;
    seat.inside = true;
    seat.x = x;
    seat.y = y;
    focus.sync(seat);
    switcher.motion(seat);
    @import("native_band.zig").nestedHoverChanged(seat);
}

pub export fn seat_leave(data: ?*anyopaque, pointer: Pointer, _: u32, _: Window) void {
    const seat = from(data);
    seat.start_tap = 0;
    interruptTouch(seat, pointer);
    if (seat.server.*.forget_virtual_buttons) |forget| forget(seat);
    seat.cursor.inside = false;
    switcher.dismiss(seat);
    seat.switcher_pointer_grab = false;
    windows.resetMenu(seat);
    c.drag_cancel(seat);
    seat.inside = false;
    grab.end(seat, true);
    seat.press_serial = 0;
    seat.buttons = 0;
    seat.band_buttons = false;
    seat.dismiss_grab = false;
    seat.desktop_grab = false;
    seat.panel_grab = false;
    seat.panel_hover = false;
    _ = c.desktop_panel_motion(seat.server, 0, 0, false);
    focus.hover(seat, null);
    focus.syncResizeCursor(seat);
    c.pointer_sync(seat);
    c.desktop_motion(seat.server, 0, 0, false);
    @import("native_band.zig").nestedHoverChanged(seat);
}

fn sendMotion(seat: *Seat, time: u32) void {
    var pointers = Devices.init(&seat.pointers);
    while (pointers.next()) |resource| {
        if (!wl.owns(resource, seat.hover)) continue;
        const trace = @import("native_relative_trace.zig");
        if (trace.interested(seat)) trace.note(trace.absoluteKind(seat), "event=motion time_ms={d} surface={d} x256={d} y256={d}", .{
            time, trace.surfaceId(seat.hover), seat.sx, seat.sy,
        });
        c.wl_pointer_send_motion(resource, time, seat.sx, seat.sy);
        focus.sendFrame(resource);
    }
}

// A stationary pointer can move in surface coordinates after a configure.
// The same target gets no enter event to carry those new coordinates.
pub fn sceneChanged(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    c.idle_sync(seat);
    const previous = seat.hover;
    const sx = seat.sx;
    const sy = seat.sy;
    focus.sync(seat);
    if (previous != null and previous == seat.hover and seat.grab.target == null and seat.transfer == null and
        seat.protocols.active == null and (sx != seat.sx or sy != seat.sy)) sendMotion(seat, c.frame_time_ms());
}

fn moveIcon(seat: *Seat, dx: c_int, dy: c_int) void {
    const icon: *Surface = seat.server.*.drag_icon orelse return;
    const node = &icon.tree.*.node;
    c.rediwm_node_set_position(node, c.rediwm_node_coordinate(@as(i64, node.x) + dx), c.rediwm_node_coordinate(@as(i64, node.y) + dy));
    @import("native_repaint_origin.zig").emit(seat.server, .seat_input_move_icon);
}

pub export fn seat_motion(data: ?*anyopaque, pointer: Pointer, time: u32, wanted_x: c.wl_fixed_t, wanted_y: c.wl_fixed_t) void {
    const seat = from(data);
    const physical_grid = pointer != null or seat.grid_physical_motion;
    seat.grid_physical_motion = false;
    c.idle_activity(seat);
    interruptTouch(seat, pointer);
    if (wanted_x != seat.x or wanted_y != seat.y) seat.start_tap = 0;
    var x = wanted_x;
    var y = wanted_y;
    if (!c.pointer_constrain(seat, &x, &y)) return;
    const dx = c.wl_fixed_to_int(x) - c.wl_fixed_to_int(seat.x);
    const dy = c.wl_fixed_to_int(y) - c.wl_fixed_to_int(seat.y);
    const stationary_real_grab = seat.grab.target != null and seat.grab.interactive and x == seat.x and y == seat.y;
    const grid_travel = seat.xdg_grid and physical_grid and (x != seat.x or y != seat.y);
    seat.x = x;
    seat.y = y;
    if (stationary_real_grab) return;
    if (seat.transfer != null) {
        c.drag_motion(seat, time);
        if (comptime installed) tab_drag.contentDragged(seat);
        return moveIcon(seat, dx, dy);
    }
    if (seat.grab.target != null) {
        if (seat.gather_motion and grab.gathers(seat)) {
            seat.motion_waiting = true;
            return;
        }
        return grab.update(seat);
    }
    if (comptime installed) if (tab_drag.motion(seat)) return;
    if (grid_travel and seat.buttons == 0 and !seat.touch.emulating and windows.gridMotion(seat, false)) {
        focus.sync(seat);
        return;
    }
    const previous = seat.hover;
    focus.sync(seat);
    switcher.motion(seat);
    @import("native_band.zig").nestedHoverChanged(seat);
    // Xwayland can otherwise apply the previous window's relative delta
    // after the absolute enter when moving across two of its surfaces.
    if (seat.hover == null or (previous != seat.hover and !seat.hover.*.xwayland)) return;
    sendMotion(seat, time);
}

// Shell-owned presses: a drag, a popup dismissal or a panel.
fn shellButton(seat: *Seat, code: u32, pressed: bool, nested: bool) bool {
    if (switcher.active(seat) or seat.switcher_pointer_grab) {
        // Validate a new press before incrementing the held-button count:
        // the opener lease requires no buttons. A valid card click sets
        // the release fence itself before any activation/repick.
        if (pressed and !seat.switcher_pointer_grab) switcher.press(seat, code);
        count(seat, pressed);
        seat.switcher_pointer_grab = seat.buttons != 0;
        if (!switcher.closing(seat)) switcher.dismiss(seat);
        focus.sync(seat);
        return true;
    }
    // If the menu became invalid between motion and button delivery, this
    // click still belongs to its retirement, not a newly exposed client.
    if (seat.xdg_menu_target != 0 and !windows.syncXdgMenu(seat)) seat.xdg_menu_opener_grab = true;
    if (seat.xdg_menu_opener_grab) {
        count(seat, pressed);
        seat.xdg_menu_opener_grab = seat.buttons != 0;
        if (seat.buttons == 0) seat.panel_grab = false;
        focus.sync(seat);
        return true;
    }
    if (seat.transfer != null) {
        count(seat, pressed);
        if (seat.buttons == 0) c.drag_release(seat);
        focus.sync(seat);
        return true;
    }
    const popup = focus.grabRoot(seat);
    if (seat.dismiss_grab or (popup != null and pressed and seat.buttons == 0 and seat.hover == null)) {
        count(seat, pressed);
        seat.dismiss_grab = seat.buttons != 0;
        if (popup) |dismissed| c.popup_dismiss(dismissed);
        focus.sync(seat);
        return true;
    }
    if (seat.panel_grab or (pressed and seat.buttons == 0 and seat.panel_hover)) {
        const physical = seat.notification_hardware and !seat.touch.emulating;
        // Only a completed physical primary panel gesture can mint a token.
        // Any chord, non-physical event or ownership retirement cancels it.
        if (pressed) seat.notification_press = physical and code == 0x110 and seat.buttons == 0;
        seat.notification_dispatch = !pressed and physical and code == 0x110 and seat.buttons == 1 and seat.notification_press;
        if (!pressed or !physical) seat.notification_press = false;
        defer seat.notification_dispatch = false;
        count(seat, pressed);
        seat.panel_grab = seat.buttons != 0;
        const host = focus.hostOf(seat).?;
        if (seat.xdg_grid) {
            if ((!seat.notification_hardware and !nested) or seat.touch.emulating or
                (pressed and seat.buttons != 1) or (!pressed and seat.buttons != 0))
            {
                windows.dismissXdgMenu(seat);
                focus.sync(seat);
                return true;
            }
            seat.grid_dispatch = !pressed and code == 0x110;
        }
        defer seat.grid_dispatch = false;
        const id = host.panel_button.?(host.context, code, pressed);
        if (id != 0) {
            if (code == 0x112) {
                if (pressed) windows.closeChip(seat, id);
            } else windows.toggle(seat, id);
        }
        c.desktop_changed(seat.server);
        focus.sync(seat);
        return true;
    }
    return false;
}

// The first press selects what is under the pointer before delivery. Return
// the managed activation target, but raise only after the original recipient
// gets its press and serial; a scene reorder must not repick that press.
fn selectPressed(seat: *Seat) ?*Surface {
    const server = seat.server;
    seat.desktop_grab = server.*.locker == null and server.*.desktop_input != null and seat.inside and seat.hover == null;
    if (!seat.desktop_grab and (seat.hover == null or !focus.selectable(seat.hover.*.root))) return null;
    server.*.desktop_selected = seat.desktop_grab;
    const clicked = seat.hover;
    seat.selected = if (clicked) |surface| surface.*.root else null;
    focus.sync(seat);
    if (server.*.locker != null or c.popup_grab(server) != null or seat.grab.target != null or
        (server.*.layer_count != 0 and c.layer_keyboard(server) != null)) return null;
    if (clicked == null or seat.hover != clicked or clicked.*.popup.parent != null) return null;
    const root: *Surface = clicked.*.root orelse return null;
    if (!@import("native_surface_role.zig").isWindow(root) or root.map_id == 0 or root.lock_head != null or
        !focus.mapped(root) or !c.window_visible(root)) return null;
    const target: *Surface = c.window_modal(root);
    if (seat.selected != root and seat.selected != target) return null;
    return target;
}

// One authorization path for the scene pick, the resize cue and press.
// This candidate can retire a *lower* pointer focus only for outer reach.
pub fn bandCandidate(seat: *Seat) ?grab.band.Hit {
    if (comptime !@hasDecl(@import("root"), "Host") and !@hasDecl(@import("root"), "seat_band_fixture")) return null;
    const server: *Server = seat.server;
    if (!seat.active or !seat.inside or seat.buttons != 0 or seat.grab.target != null or
        seat.touch.emulating or seat.transfer != null or seat.panel_hover or seat.panel_grab or seat.desktop_grab or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or seat.switcher_pointer_grab or
        seat.dismiss_grab or seat.protocols.active != null or server.locker != null or c.popup_grab(server) != null) return null;
    if (focus.hostOf(seat)) |host| if (host.menu_open != null and host.menu_open.?(host.context)) return null;
    if (server.layer_count != 0 and c.layer_keyboard(server) != null) return null;
    const target = grab.band.hit(server, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return null;
    if (target.outer_reach and (!focus.mapped(target.surface) or c.window_modal(target.surface) != target.surface or !grab.acceptsBandResize(target))) return null;
    return target;
}

// A cue or press wins only after the pointer focus transition has run.
// A live client (including IME) keeps its cursor and press authority.
pub fn bandTarget(seat: *Seat) ?grab.band.Hit {
    if (seat.hover != null) return null;
    return bandCandidate(seat);
}

// Classic's Super gestures precede client pointer delivery. Only a
// selectable, visible actual window under the pointer may be moved. Preserve
// lock, popup, shell and constraints. Native currently exposes idle (not
// keyboard-shortcuts) inhibition; conservatively use the same inhibit
// guard as the existing native window-menu route.
fn superGrabTarget(seat: *Seat) ?*Surface {
    const server: *Server = seat.server;
    if (!seat.active or !seat.inside or seat.buttons != 0 or seat.grab.target != null or
        seat.shortcuts_active != null or seat.touch.emulating or seat.transfer != null or seat.panel_hover or seat.panel_grab or seat.desktop_grab or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or seat.switcher_pointer_grab or
        seat.dismiss_grab or seat.protocols.active != null or server.locker != null or c.popup_grab(server) != null) return null;
    const host = focus.hostOf(seat) orelse return null;
    if (host.menu_open != null and host.menu_open.?(host.context)) return null;
    if (host.move_modifier == null or !host.move_modifier.?(host.context)) return null;
    if (server.layer_count != 0 and c.layer_keyboard(server) != null) return null;
    const clicked: *Surface = seat.hover orelse return null;
    if (clicked.popup.parent != null) return null;
    const target: *Surface = clicked.root orelse return null;
    if (!@import("native_surface_role.zig").isWindow(target) or target.map_id == 0 or target.lock_head != null or
        !focus.selectable(target) or !focus.mapped(target) or !c.window_visible(target) or c.window_modal(target) != target) return null;
    return target;
}

pub export fn seat_button(data: ?*anyopaque, pointer: Pointer, _: u32, time: u32, code: u32, state: u32) void {
    const seat = from(data);
    const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
    if (seat.server.*.other_button) |real| if (!real(seat, pressed)) return;
    const trace_before = border_trace.clickBefore(seat, seat.notification_hardware or pointer != null);
    var receipt: border_trace.Receipt = .{};
    defer border_trace.clickAfter(seat, trace_before, time, code, pressed, receipt);
    const pair = @import("native_pair_presentation.zig");
    const had_presentation = pair.active(seat.server);
    defer if (comptime @hasDecl(@import("root"), "Host")) {
        if (had_presentation and !pair.active(seat.server)) @import("native_repaint_origin.zig").emit(seat.server, .seat_grab_move_to);
    };
    if (!seat.panel_grab or !seat.notification_hardware or seat.server.*.locker != null) seat.notification_press = false;
    if (seat.cursor.local) @import("native_cursor_trace.zig").button(code, pressed, seat.cursor.revision, seat.cursor.image != null, seat.cursor.hidden, seat.cursor.x, seat.cursor.y);
    // Keep the visual hit in step with held button ownership even if this
    // dispatch had no client, grab or window action to request a frame.
    defer @import("native_band.zig").inputHoverChanged(seat);
    c.idle_activity(seat);
    interruptTouch(seat, pointer);
    // An IME role may retire between pointer motion and the next button.
    // Drop its stale hit before accepting a new press or any held release.
    if (seat.hover != null and seat.hover.*.root != null and seat.hover.*.root.*.ime_role and !seat.hover.*.root.*.ime_visible) focus.sync(seat);
    if (pressed) {
        seat.start_tap = 0;
        windows.clearMenuSerial(seat);
        if (comptime installed) TabGroup.noteInput(seat.hover);
    }
    // Ownership survives Escape, unmap and lock, even if the grab no
    // longer has a target. Ending the grab may synchronously repick a
    // different client. Never issue a button or input serial to it.
    if (seat.band_buttons) {
        if (trace_before != null) receipt.route = .band_held;
        if (trace_before != null) receipt.target = border_trace.id(seat.grab.target);
        const own: u32 = if (seat.grab.rim_button != 0) seat.grab.rim_button else 0x110;
        if (seat.grab.target != null and (pressed or code != own)) grab.band.mark(seat.grab.target, null);
        const click = seat.grab.target != null and !pressed and code == 0x110 and seat.buttons == 1 and !seat.touch.emulating and
            (if (seat.grab.grid_nested) pointer != null else seat.notification_hardware);
        if (!click and seat.grab.magnet_source != 0) grab.end(seat, true);
        if (!click) seat.grab.grid_id = 0;
        count(seat, pressed);
        if (seat.buttons == 0) {
            seat.band_buttons = false;
            const grid_id = seat.grab.grid_id;
            const revision = seat.grab.grid_revision;
            if (comptime installed) tab_drag.release(seat);
            grab.end(seat, false);
            focus.sync(seat);
            if (grid_id != 0) windows.showGrid(seat, grid_id, revision);
        }
        return;
    }
    if (shellButton(seat, code, pressed, pointer != null)) {
        if (trace_before != null) receipt.route = .shell;
        return;
    }
    if (comptime @hasDecl(@import("root"), "Host")) {
        if (pressed and seat.active and seat.inside and seat.buttons == 0 and seat.hover == null and seat.grab.target == null and !seat.touch.emulating) {
            var sx: c.wl_fixed_t = 0;
            var sy: c.wl_fixed_t = 0;
            if (c.scene_view_at(seat.server, seat.x, seat.y, &sx, &sy)) |view| {
                if (@import("native_band.zig").stagedNonClient(view)) {
                    if (trace_before != null) receipt.route = .staged_band;
                    seat.band_buttons = true;
                    seat.press_serial = 0;
                    count(seat, true);
                    return;
                }
            }
        }
    }
    if (pressed) if (bandTarget(seat)) |target| band_press: {
        // Exposed reach retains the desktop's non-left actions. When
        // covering a lower client, consume a non-left press as a no-op
        // rather than activating that client or a hidden desktop action.
        if (target.outer_reach and code != 0x110) {
            var sx: c.wl_fixed_t = undefined;
            var sy: c.wl_fixed_t = undefined;
            if (c.surface_at(seat.server, seat.x, seat.y, &sx, &sy) == null) break :band_press;
        }
        if (trace_before != null) receipt.route = if (target.title != null) .title else if (target.resize_edges != 0) .border_resize else .border_segment;
        if (trace_before != null) receipt.target = border_trace.id(target.surface);
        seat.band_buttons = true;
        seat.press_serial = 0;
        count(seat, true);
        // The titlebar's icon also answers a right press, as in Classic.
        // On tabs, a right press opens the menu of the leading button and a
        // middle press closes a tab.
        const icon_menu = if (target.title) |part| switch (part) {
            .icon => code == 0x111,
            .tab => code == 0x111 or code == 0x112,
            else => false,
        } else false;
        // On a segment of the rim both buttons act, as in Classic.
        const segment = code == 0x111 and target.title == null and target.resize_edges == 0;
        if ((code == 0x110 or icon_menu or segment) and focus.mapped(target.surface) and c.window_modal(target.surface) == target.surface) {
            if (comptime installed) if (code == 0x110 and (pointer != null or seat.notification_hardware) and
                @import("native_magnet.zig").begin(seat, target.surface, target.resize_edges, pointer != null)) return;
            grab.beginBand(seat, target, code);
        }
        return;
    };
    // Direct hardware dispatch marks the press. Nested dispatch supplies
    // the parent pointer. Private test clicks have neither provenance.
    const divider_press = code == 0x111 and (pointer != null or seat.notification_hardware);
    if (pressed and (code == 0x110 or divider_press)) {
        if (superGrabTarget(seat)) |target| {
            if (code == 0x110) {
                const grid = (pointer != null or seat.notification_hardware) and target.owner == null and windows.gridEnabled(seat);
                const grid_id = if (grid) target.map_id else 0;
                const revision = seat.server.*.capture_layout_revision;
                if (grab.beginSuperMove(seat, target)) {
                    if (grid and seat.grab.target == target) {
                        seat.grab.grid_id = grid_id;
                        seat.grab.grid_revision = revision;
                        seat.grab.grid_nested = pointer != null;
                    }
                    if (trace_before != null) receipt.route = .super_move;
                    if (trace_before != null) receipt.target = border_trace.id(target);
                    return;
                }
            } else if (grab.beginSuperDivider(seat, target)) {
                if (trace_before != null) receipt.route = .super_divider;
                if (trace_before != null) receipt.target = border_trace.id(target);
                return;
            }
        }
    }
    const completed_press = seat.menu_press_serial;
    var raise: ?*Surface = null;
    if (pressed) {
        if (seat.buttons == 0) raise = selectPressed(seat);
    } else if (seat.buttons == 0) {
        if (trace_before != null) receipt.route = .unmatched_release;
        return;
    }
    if (trace_before != null) receipt.route = .client;
    count(seat, pressed);
    if (seat.buttons == 0) {
        seat.press_serial = 0;
        seat.menu_press_serial = 0;
        grab.end(seat, false);
    }
    if (seat.desktop_grab) {
        if (trace_before != null) receipt.route = .desktop;
        const host = focus.hostOf(seat).?;
        host.button.?(host.context, code, pressed);
        c.desktop_changed(seat.server);
        if (seat.buttons == 0) seat.desktop_grab = false;
    }
    const event = focus.nextSerial(seat);
    if (pressed and seat.buttons == 1 and seat.hover != null) {
        seat.press_serial = event;
        if (!seat.touch.emulating) seat.menu_press_serial = event;
        seat.press_x = seat.x;
        seat.press_y = seat.y;
    }
    if (trace_before != null) {
        receipt.wire_target = border_trace.id(seat.hover);
        receipt.wire_serial = event;
        receipt.wire_sx256 = seat.sx;
        receipt.wire_sy256 = seat.sy;
    }
    var pointers = Devices.init(&seat.pointers);
    while (pointers.next()) |resource| {
        if (!wl.owns(resource, seat.hover)) continue;
        c.remember_input(seat, resource, event);
        if (!pressed and seat.buttons == 0 and completed_press != 0 and !seat.touch.emulating and
            seat.hover != null and seat.focus != null and seat.hover.*.root == seat.focus and seat.focus.*.map_id != 0)
        {
            seat.menu_release_target = seat.focus.*.map_id;
            seat.menu_release_serial = event;
            seat.menu_release_press_serial = completed_press;
        }
        c.wl_pointer_send_button(resource, event, time, code, state);
        if (trace_before != null) receipt.wire_count +|= 1;
        focus.sendFrame(resource);
    }
    if (raise) |target| {
        c.window_raise(target);
        windows.repaintActivation(seat);
    }
    focus.sync(seat);
}

// Forced retirement is not a normal release. In particular do not activate a
// panel button, commit a snap/drop, or deliver a release to a replacement
// pointer client. The pointer leave retires the old client's implicit grab.
pub export fn seat_cancel_test_button(seat: *Seat) void {
    if (seat.buttons == 1) seat_cancel_buttons(seat);
}

/// The same for all that are down, which are one source's.
pub export fn seat_cancel_buttons(seat: *Seat) void {
    if (seat.buttons == 0) return;
    seat.buttons = 0;
    seat.band_buttons = false;
    seat.press_serial = 0;
    windows.resetMenu(seat);
    switcher.dismiss(seat);
    seat.switcher_pointer_grab = false;
    seat.dismiss_grab = false;
    seat.desktop_grab = false;
    seat.panel_grab = false;
    seat.panel_hover = false;
    c.drag_cancel(seat);
    grab.end(seat, true);
    focus.hover(seat, null);
    _ = c.desktop_panel_motion(seat.server, 0, 0, false);
    c.desktop_motion(seat.server, 0, 0, false);
    settled(seat.server);
}

// No held-button state escapes an atomic fixture click. Press and release
// use the real seat path, including client serials, grabs and panel actions.
pub export fn seat_test_click(seat: *Seat, time: u32, code: u32) bool {
    const server = seat.server;
    if (!seat.active or !seat.inside or seat.buttons != 0 or seat.grab.target != null or
        c.touch_active(&seat.touch) or server.*.locker != null or server.*.capture_suspended or server.*.failed != 0 or
        server.*.reset_input == null or code < 0x110 or code > 0x117) return false;
    const epoch = server.*.capture_epoch;
    seat_button(seat, null, 0, time, code, c.WL_POINTER_BUTTON_STATE_PRESSED);
    if (seat.buttons != 1 or !seat.active or !seat.inside or server.*.locker != null or server.*.capture_suspended or
        server.*.capture_epoch != epoch or server.*.failed != 0)
    {
        // Lock and reset normally retire the press themselves. If the
        // synchronous dispatch revoked it otherwise, retire without
        // delivering a release to a replacement client or lock surface.
        if (seat.buttons != 0) if (server.*.reset_input) |reset| reset(seat);
        return false;
    }
    seat_button(seat, null, 0, time, code, c.WL_POINTER_BUTTON_STATE_RELEASED);
    if (seat.buttons != 0) {
        if (server.*.reset_input) |reset| reset(seat);
        return false;
    }
    return server.*.failed == 0;
}

fn keymapChanged(data: ?*anyopaque, _: Keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    const seat = from(data);
    seat.start_tap = 0;
    switcher.dismiss(seat); // A new modifier map cannot accept the old lease.
    if (seat.keymap >= 0) _ = std.c.close(seat.keymap);
    seat.keymap = fd;
    seat.format = format;
    seat.size = size;
    c.seat_desktop_ready(seat);
    if (seat.text.keymap_event) |update| update(seat);
    var keyboards = Devices.init(&seat.keyboards);
    while (keyboards.next()) |resource| c.wl_keyboard_send_keymap(resource, format, fd, size);
    focus.sync(seat);
}

fn keyboardIn(data: ?*anyopaque, _: Keyboard, _: u32, _: Window, held: [*c]c.struct_wl_array) callconv(.c) void {
    const seat = from(data);
    seat.start_tap = 0;
    seat.gesture_keys = @splat(0);
    if (c.wl_array_copy(&seat.keys, held) < 0) return;
    for (heldKeys(seat)) |code| _ = setGestureKey(seat, code, true);
    seat.active = true;
    if (seat.server.*.clipboard_access_changed) |notify| notify(seat);
    focus.sync(seat);
    @import("native_band.zig").nestedHoverChanged(seat);
}

pub fn keyboardOut(data: ?*anyopaque, _: Keyboard, _: u32, _: Window) callconv(.c) void {
    const seat = from(data);
    seat.start_tap = 0;
    seat.gesture_keys = @splat(0);
    seat.active = false;
    @import("native_state_note.zig").windows(seat.server);
    if (seat.server.*.clipboard_access_changed) |notify| notify(seat);
    switcher.dismiss(seat);
    seat.switcher_keys = @splat(0);
    // Keyboard loss does not release physical pointer buttons. Preserve
    // the menu's consumed pointer grab until its real final release.
    windows.dismissXdgMenu(seat);
    windows.clearMenuSerial(seat);
    seat.xdg_menu_keys = @splat(0);
    if (seat.server.*.locker != null and seat.server.*.locker.*.origin == c.LOCK_POLKIT) {
        if (focus.hostOf(seat)) |host| if (host.polkit_cancel) |cancel| cancel(host.context);
    } else if (seat.server.*.locker != null) if (focus.hostOf(seat)) |host| if (host.guard_clear) |clear| clear(host.context);
    c.drag_cancel(seat);
    if (focus.grabRoot(seat)) |popup| c.popup_dismiss(popup);
    seat.consumed_escape = false;
    grab.end(seat, true);
    seat.keys.size = 0;
    seat.depressed = 0;
    seat.latched = 0;
    seat.locked = 0;
    seat.group = 0;
    focus.focus(seat, null);
    @import("native_band.zig").nestedHoverChanged(seat);
}

fn heldKeys(seat: *Seat) []u32 {
    if (seat.keys.size == 0) return &.{};
    const keys: [*]u32 = @ptrCast(@alignCast(seat.keys.data.?));
    return keys[0 .. seat.keys.size / @sizeOf(u32)];
}

// False when a release has no matching press.
fn release(seat: *Seat, code: u32) bool {
    const keys = heldKeys(seat);
    const index = std.mem.findScalar(u32, keys, code) orelse return false;
    keys[index] = keys[keys.len - 1];
    seat.keys.size -= @sizeOf(u32);
    if (seat.keys.size == 0) settled(seat.server);
    return true;
}

// Forced private lease retirement: never run the shortcut, switcher, menu
// or lock key handlers. A client only receives releases for keys it knew
// through its press or keyboard.enter. The IME owns its own held-key list.
pub fn cancelTestKey(seat: *Seat, time: u32, code: u32, route: bool) void {
    const recorded = release(seat, code);
    if (!route or !seat.active or seat.server.*.locker != null) return;
    if (seat.text.key_event) |key_event| if (key_event(seat, time, code, c.WL_KEYBOARD_KEY_STATE_RELEASED)) return;
    if (seat.desktop_focus) {
        if (focus.hostOf(seat)) |host| host.key.?(host.context, code, false);
        return;
    }
    if (!recorded) return;
    const event = focus.nextSerial(seat);
    var keyboards = Devices.init(&seat.keyboards);
    while (keyboards.next()) |resource| {
        if (wl.owns(resource, seat.focus)) c.wl_keyboard_send_key(resource, event, time, code, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    }
}

// Escape cancels a grab or drag. Its release is swallowed with it.
fn escape(seat: *Seat, pressed: bool) bool {
    if (comptime installed) if (pressed and tab_drag.held()) {
        tab_drag.cancel(seat.server);
        seat.consumed_escape = true;
        return true;
    };
    if (seat.grab.target == null and seat.transfer == null and !seat.consumed_escape) return false;
    seat.consumed_escape = pressed;
    if (pressed) {
        const pair = @import("native_pair_presentation.zig");
        const had_presentation = pair.active(seat.server);
        c.drag_cancel(seat);
        grab.end(seat, true);
        if (comptime @hasDecl(@import("root"), "Host")) if (had_presentation and !pair.active(seat.server)) {
            @import("native_repaint_origin.zig").emit(seat.server, .seat_grab_move_to);
        };
    }
    return true;
}

// Keep shell-only presses out of wl_keyboard.enter and suppress their
// matching releases even when dismissal restores the child immediately.
fn shellKey(seat: *Seat, host: *const c.struct_desktop_host, time: u32, code: u32) bool {
    if (host.audio_key) |audio_key| if (audio_key(host.context, code)) return true;
    var shortcut = host.shortcut.?(host.context, code);
    // A virtual machine or remote desktop gets every shortcut but System
    // Monitor and the end of an application's own tabs (`restore_shortcuts`
    // came before). A shell menu still takes its own keys.
    const inhibited = seat.shortcuts_active != null;
    if (shortcut == c.SHORTCUT_RESTORE or (inhibited and shortcut != c.SHORTCUT_MONITOR and
        shortcut != c.SHORTCUT_TAB_NEXT and shortcut != c.SHORTCUT_TAB_PREVIOUS)) shortcut = c.SHORTCUT_NONE;
    if (shortcut == c.SHORTCUT_NOOP) return true;
    if (shortcut == c.SHORTCUT_LOCK) {
        c.lock_local(seat.server);
        return true;
    }
    // Capture shortcuts are shell-owned, but cannot steal an active drag,
    // popup grab or layer's keyboard focus. A full output screenshot may
    // include an already-open ordinary shell menu.
    if (shortcut == c.SHORTCUT_SCREENSHOT_OUTPUT or shortcut == c.SHORTCUT_SCREENSHOT_REGION or shortcut == c.SHORTCUT_RECORD_SCREEN) {
        const allow_open = seat.buttons == 0 and seat.grab.target == null and seat.transfer == null and
            c.popup_grab(seat.server) == null and (seat.focus == null or seat.focus.*.root.*.layer == null);
        const server: *Server = seat.server;
        const x = c.wl_fixed_to_double(seat.x);
        const y = c.wl_fixed_to_double(seat.y);
        var head: u32 = 0;
        for (server.heads[0..server.head_count]) |*output| {
            if (c.rediwm_snap_contains(output.box, x, y)) {
                head = output.index;
                break;
            }
        }
        // An already-active recording must be stoppable even while an
        // unrelated client holds a grab. Opening a picker remains guarded.
        const handled = if (shortcut == c.SHORTCUT_RECORD_SCREEN)
            if (host.recording_toggle) |toggle| toggle(host.context, head, allow_open) else false
        else if (allow_open)
            if (host.capture_open) |open| open(host.context, head, shortcut == c.SHORTCUT_SCREENSHOT_REGION) else false
        else
            false;
        if (handled) {
            focus.sync(seat);
            c.desktop_changed(server);
            return true;
        }
    }
    // Playback is a fallback, never an override of an existing shell
    // shortcut, popup grab, drag or focused layer's own key handling.
    if (shortcut == c.SHORTCUT_NONE and !inhibited and seat.buttons == 0 and c.popup_grab(seat.server) == null and
        (seat.focus == null or seat.focus.*.root.*.layer == null))
    {
        if (host.media_key) |media_key| if (media_key(host.context, code)) return true;
    }
    if (shortcut == c.SHORTCUT_SPAWN or shortcut == c.SHORTCUT_CUSTOM_COMMAND or shortcut == c.SHORTCUT_MONITOR) {
        if (seat.buttons != 0 or seat.grab.target != null or seat.transfer != null or c.popup_grab(seat.server) != null or
            (seat.focus != null and seat.focus.*.root.*.layer != null)) return false;
        const launch = host.launch_shortcut orelse return false;
        if (!launch(host.context, code, shortcut)) return false;
        if (shortcut == c.SHORTCUT_MONITOR) _ = c.shortcuts_revoke(seat);
        focus.sync(seat);
        c.desktop_changed(seat.server);
        return true;
    }
    const select_ws = shortcut >= c.SHORTCUT_WORKSPACE_SELECT_BASE and shortcut < c.SHORTCUT_WORKSPACE_SELECT_BASE + c.NATIVE_WORKSPACE_COUNT;
    const move_ws = shortcut >= c.SHORTCUT_WORKSPACE_MOVE_BASE and shortcut < c.SHORTCUT_WORKSPACE_MOVE_BASE + c.NATIVE_WORKSPACE_COUNT;
    if (select_ws or move_ws or shortcut == c.SHORTCUT_WORKSPACE_NEXT or shortcut == c.SHORTCUT_WORKSPACE_PREV) {
        if (seat.buttons != 0 or seat.grab.target != null or seat.transfer != null or c.popup_grab(seat.server) != null or
            (seat.focus != null and seat.focus.*.root.*.layer != null)) return false;
        // The shell clears its menus and pending text paste. The seat alone
        // changes workspace/window state, never a stored UI pointer.
        if (host.shell_shortcut) |prepare| {
            if (!prepare(host.context, shortcut)) return false;
        } else if (host.menu_open.?(host.context)) return false;
        _ = if (select_ws)
            c.desktop_workspace_select(seat.server, @intCast(shortcut - c.SHORTCUT_WORKSPACE_SELECT_BASE + 1))
        else if (move_ws)
            c.desktop_workspace_move(seat.server, @intCast(shortcut - c.SHORTCUT_WORKSPACE_MOVE_BASE + 1))
        else
            c.desktop_workspace_cycle(seat.server, shortcut == c.SHORTCUT_WORKSPACE_NEXT);
        focus.sync(seat);
        c.desktop_changed(seat.server);
        // A valid configured workspace key with no selected window is still
        // a shell-only press, with a paired swallowed release.
        return true;
    }
    if (shortcut == c.SHORTCUT_START or shortcut == c.SHORTCUT_POWER or shortcut == c.SHORTCUT_LAYOUT_MODE) {
        if (seat.buttons != 0 or seat.grab.target != null or seat.transfer != null or c.popup_grab(seat.server) != null or
            (seat.focus != null and seat.focus.*.root.*.layer != null)) return false;
        const action = host.shell_shortcut orelse return false;
        if (!action(host.context, shortcut)) return false;
        focus.sync(seat);
        c.desktop_changed(seat.server);
        return true;
    }
    if (host.menu_open.?(host.context)) {
        if (seat.text.key_event) |route| if (route(seat, time, code, c.WL_KEYBOARD_KEY_STATE_PRESSED)) return true;
        {
            // Shell-consumed keys are never appended to the client-held
            // array. Grant only this actual callback a clean Enter lease,
            // not a stale held client Enter or a deferred/repeated action.
            seat.launcher_enter_dispatch = seat.keys.size == 0 and (code == 28 or code == 96);
            defer seat.launcher_enter_dispatch = false;
            host.key.?(host.context, code, true);
        }
        c.desktop_changed(seat.server);
        return true;
    }
    if (seat.buttons != 0 or seat.grab.target != null or seat.transfer != null or c.popup_grab(seat.server) != null or
        (seat.focus != null and seat.focus.*.root.*.layer != null)) return false;
    switch (shortcut) {
        c.SHORTCUT_EMOJI => {
            const target = focus.emojiTarget(seat) orelse return false;
            const open = host.emoji_open orelse return false;
            if (!open(host.context, &target)) return false;
            focus.sync(seat);
            c.desktop_changed(seat.server);
        },
        c.SHORTCUT_NEXT, c.SHORTCUT_PREVIOUS => {
            if (switcher.step(seat, shortcut == c.SHORTCUT_PREVIOUS)) {
                switcher.markKey(seat, code);
            } else {
                windows.cycle(seat, if (shortcut == c.SHORTCUT_PREVIOUS) .backward else .forward);
            }
        },
        c.SHORTCUT_CLOSE => c.window_close(seat.selected),
        c.SHORTCUT_LAYOUT_FLOAT => return c.window_toggle_floating(seat.selected),
        c.SHORTCUT_ALWAYS_FLOAT_APP, c.SHORTCUT_ALWAYS_TILE_APP, c.SHORTCUT_FORGET_APP => windows.shortcutAppChoice(seat, shortcut),
        c.SHORTCUT_TAB_NEXT, c.SHORTCUT_TAB_PREVIOUS => if (comptime installed) TabGroup.stepTab(seat.focus.*.root, shortcut == c.SHORTCUT_TAB_NEXT),
        c.SHORTCUT_LAYOUT_WORKSPACE => return c.desktop_layout_workspace_toggle(seat.server),
        c.SHORTCUT_LAYOUT_ROTATE, c.SHORTCUT_LAYOUT_SWAP_LEFT, c.SHORTCUT_LAYOUT_SWAP_RIGHT, c.SHORTCUT_LAYOUT_SWAP_UP, c.SHORTCUT_LAYOUT_SWAP_DOWN, c.SHORTCUT_LAYOUT_RESIZE_LEFT, c.SHORTCUT_LAYOUT_RESIZE_RIGHT, c.SHORTCUT_LAYOUT_RESIZE_UP, c.SHORTCUT_LAYOUT_RESIZE_DOWN => return c.window_layout_action(seat.selected, shortcut),
        c.SHORTCUT_SHOW_DESKTOP => return c.desktop_show_desktop(seat.server),
        c.SHORTCUT_MAXIMIZE => return c.window_toggle_mode(seat.selected, false),
        c.SHORTCUT_FULLSCREEN => return c.window_toggle_mode(seat.selected, true),
        c.SHORTCUT_TILE_LEFT, c.SHORTCUT_TILE_RIGHT, c.SHORTCUT_TILE_UP, c.SHORTCUT_TILE_DOWN => return c.window_tile_step(seat.selected, shortcut),
        c.SHORTCUT_FOCUS_LEFT => return windows.directional(seat, .left),
        c.SHORTCUT_FOCUS_RIGHT => return windows.directional(seat, .right),
        c.SHORTCUT_FOCUS_UP => return windows.directional(seat, .up),
        c.SHORTCUT_FOCUS_DOWN => return windows.directional(seat, .down),
        else => return false,
    }
    return true;
}

fn tapAllowed(seat: *Seat) bool {
    const server = seat.server;
    return seat.active and seat.shortcuts_active == null and c.desktop_in_front(server) and seat.buttons == 0 and
        seat.grab.target == null and seat.transfer == null and !seat.panel_grab and !seat.desktop_grab and !seat.dismiss_grab and
        seat.xdg_menu_target == 0 and !seat.xdg_menu_opener_grab and !switcher.active(seat) and !seat.switcher_pointer_grab and
        !c.touch_active(&seat.touch) and c.popup_grab(server) == null and
        (seat.focus == null or seat.focus.*.root.*.layer == null) and
        (server.*.layer_count == 0 or c.layer_keyboard(server) == null);
}

fn setGestureKey(seat: *Seat, code: u32, pressed: bool) bool {
    if (code >= seat.gesture_keys.len * 64) return false;
    const mask = @as(u64, 1) << @as(u6, @truncate(code));
    const word = &seat.gesture_keys[code / 64];
    const changed = (word.* & mask != 0) != pressed;
    if (pressed) word.* |= mask else word.* &= ~mask;
    return changed;
}

fn gesturesEmpty(seat: *const Seat) bool {
    for (seat.gesture_keys) |word| if (word != 0) return false;
    return true;
}

fn keyChanged(data: ?*anyopaque, keyboard: Keyboard, _: u32, time: u32, code: u32, state: u32) callconv(.c) void {
    const seat = from(data);
    seat_physical_key(seat, time, code, state, !seat.xdg_grid or keyboard != null);
}

// For direct input, the caller additionally validates identity and all
// physical keyboards before libinput's seat-wide duplicate collapse.
// For a nested parent the compositor receives only its aggregate key stream.
pub export fn seat_physical_key(seat: *Seat, time: u32, code: u32, state: u32, genuine: bool) void {
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    // Keep the C ABI field compact; logical ownership is the single
    // aggregate seat after direct input verifies device identity.
    var stored: ?StartTap = if (seat.start_tap == 0) null else .{ .owner = 0, .code = seat.start_tap - 1 };
    const pending = StartTap.take(&stored);
    const empty_before = gesturesEmpty(seat);
    const was_allowed = (pending != null or (pressed and empty_before and seat.depressed == 0 and seat.latched == 0)) and tapAllowed(seat);
    const previous_focus = seat.focus;
    const previous_desktop = seat.desktop_focus;
    seat.start_tap = 0;
    const transition = setGestureKey(seat, code, pressed);
    const real = genuine and transition and code < seat.gesture_keys.len * 64;
    const receipt: start_tap.PressReceipt = .{
        .pressed = pressed,
        .genuine = real,
        .lone = empty_before,
        .unmodified = seat.depressed == 0 and seat.latched == 0,
        .permitted = was_allowed,
    };
    if (receipt.physicalAllowed()) {
        if (focus.hostOf(seat)) |host| if (host.super_tap) |tap| {
            if (StartTap.arm(0, code, receipt, tap(host.context, code, true))) |lease| seat.start_tap = lease.code + 1;
        };
    }
    dispatchKey(seat, time, code, state, real);
    if (StartTap.matchesRelease(pending, 0, code, pressed, real) and
        was_allowed and gesturesEmpty(seat) and tapAllowed(seat) and previous_focus == seat.focus and previous_desktop == seat.desktop_focus)
    {
        if (focus.hostOf(seat)) |host| if (host.super_tap) |tap| {
            if (tap(host.context, code, false)) {
                focus.sync(seat);
                c.desktop_changed(seat.server);
            }
        };
    }
}

fn dispatchKey(seat: *Seat, time: u32, code: u32, state: u32, real: bool) void {
    c.idle_activity(seat);
    if (!seat.active) return;
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    if (pressed) c.desktop_peek_end(seat.server);
    if (c.lock_key(seat.server, code, pressed)) return;
    // Ahead of every menu and grab, so that no client can keep the user in.
    if (pressed and seat.shortcuts_active != null) if (focus.hostOf(seat)) |host| {
        if (host.shortcut.?(host.context, code) == c.SHORTCUT_RESTORE and c.shortcuts_revoke(seat)) return;
    };
    if (pressed and switcher.closing(seat)) switcher.dismiss(seat);
    if (pressed and switcher.active(seat)) {
        windows.clearMenuSerial(seat);
        if (std.mem.indexOfScalar(u32, heldKeys(seat), code) != null) return;
        switcher.markKey(seat, code);
        const valid_switcher = switcher.valid(seat);
        if (!valid_switcher) {
            // This is input dispatch, not a pending repaint. Retire the stale
            // scene leaf and restore pointer routing before handling the key.
            switcher.dismiss(seat);
            focus.sync(seat);
        }
        if (seat.server.*.locker != null) return;
        const shell = focus.hostOf(seat) orelse return;
        // Dedicated hardware/media controls and the Monitor escape hatch
        // still work when their press discovers an invalid switcher lease.
        if (shell.audio_key) |audio_key| if (audio_key(shell.context, code)) return;
        const shortcut = shell.shortcut.?(shell.context, code);
        if (shortcut == c.SHORTCUT_MONITOR) {
            switcher.dismiss(seat);
            _ = shellKey(seat, shell, time, code);
            return;
        }
        if (shortcut == c.SHORTCUT_NONE and seat.buttons == 0 and c.popup_grab(seat.server) == null and
            (seat.focus == null or seat.focus.*.root.*.layer == null))
        {
            if (shell.media_key) |media_key| if (media_key(shell.context, code)) return;
        }
        if (shortcut == c.SHORTCUT_LOCK) {
            switcher.dismiss(seat);
            c.lock_local(seat.server);
            return;
        }
        if (!valid_switcher) return; // Never redirect an ordinary retiring overlay key.
        // Configured cycling wins over navigation, as in Classic. The
        // physical key was already marked above, including unknown symbols.
        if (shortcut == c.SHORTCUT_PREVIOUS or shortcut == c.SHORTCUT_NEXT) {
            _ = switcher.step(seat, shortcut == c.SHORTCUT_PREVIOUS);
        } else if (shell.switcher_navigation) |navigation| {
            const action = navigation(shell.context, code);
            const circular = seat.switcher.circle != null;
            if (circular and action & (c.SWITCHER_ABOVE | c.SWITCHER_ABOVE_REVERSE) != 0) switcher.member(seat, action & c.SWITCHER_ABOVE_REVERSE != 0);
            switch (action & c.SWITCHER_ACTION_MASK) {
                c.SWITCHER_DISMISS => switcher.userDismiss(seat),
                c.SWITCHER_ACCEPT => switcher.accept(seat),
                c.SWITCHER_UP => switcher.member(seat, true),
                c.SWITCHER_DOWN => switcher.member(seat, false),
                c.SWITCHER_LEFT => {
                    if (!circular) _ = switcher.step(seat, true);
                },
                c.SWITCHER_RIGHT => {
                    if (!circular) _ = switcher.step(seat, false);
                },
                else => {},
            }
        }
        focus.sync(seat);
        return;
    } else if (!pressed and switcher.takeKey(seat, code)) return;
    if (pressed) {
        windows.clearMenuSerial(seat);
        if (windows.syncXdgMenu(seat)) {
            // Keep prior child-held keys intact, and swallow only our own
            // menu presses/releases. No unrelated desktop shortcut or IME
            // may steal focus while this trusted popup owns new input.
            if (std.mem.indexOfScalar(u32, heldKeys(seat), code) != null) return;
            windows.markMenuKey(seat, code);
            const shell = focus.hostOf(seat).?;
            if (shell.shortcut.?(shell.context, code) == c.SHORTCUT_LOCK) {
                windows.dismissXdgMenu(seat);
                c.lock_local(seat.server);
                return;
            }
            if (seat.xdg_grid and (!real or seat.buttons != 0)) return;
            seat.grid_dispatch = seat.xdg_grid;
            defer seat.grid_dispatch = false;
            if (!seat.xdg_menu_opener_grab) shell.key.?(shell.context, code, true);
            focus.sync(seat);
            c.desktop_changed(seat.server);
            return;
        }
    } else if (windows.takeMenuKey(seat, code)) {
        if (windows.syncXdgMenu(seat)) {
            const shell = focus.hostOf(seat).?;
            shell.key.?(shell.context, code, false);
        }
        return;
    }
    const evdev_escape = 1;
    if (code == evdev_escape and escape(seat, pressed)) return;
    const host = if (seat.server.*.locker != null) null else focus.hostOf(seat);
    if (pressed) {
        if (comptime installed) TabGroup.noteInput(seat.focus);
        if (host) |shell| if (shellKey(seat, shell, time, code)) return;
        if (seat.text.key_event) |route| if (route(seat, time, code, state)) return;
        const held: *u32 = @ptrCast(@alignCast(c.wl_array_add(&seat.keys, @sizeOf(u32)) orelse return));
        held.* = code;
    } else {
        if (seat.text.key_event) |route| if (route(seat, time, code, state)) return;
        if (!release(seat, code) and !seat.desktop_focus) return;
    }
    if (host) |shell| if (seat.desktop_focus) {
        shell.key.?(shell.context, code, pressed);
        return c.desktop_changed(seat.server);
    };
    const event = focus.nextSerial(seat);
    var keyboards = Devices.init(&seat.keyboards);
    while (keyboards.next()) |resource| {
        if (!wl.owns(resource, seat.focus)) continue;
        c.remember_input(seat, resource, event);
        c.wl_keyboard_send_key(resource, event, time, code, state);
    }
}

fn modifiersChanged(data: ?*anyopaque, _: Keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const seat = from(data);
    if (latched != seat.latched or locked != seat.locked or group != seat.group) seat.start_tap = 0;
    seat.depressed = depressed;
    seat.latched = latched;
    seat.locked = locked;
    seat.group = group;
    if (seat.server.*.locker != null and seat.server.*.locker.*.origin == c.LOCK_POLKIT) return;
    focus.desktopModifiers(seat);
    const accept_switcher = switcher.sync(seat) and !switcher.triggerHeld(seat);
    defer if (accept_switcher) switcher.accept(seat);
    if (seat.text.modifiers_event) |route| if (route(seat)) return;
    const event = focus.nextSerial(seat);
    var keyboards = Devices.init(&seat.keyboards);
    while (keyboards.next()) |resource| {
        if (wl.owns(resource, seat.focus)) focus.sendModifiers(seat, resource, event);
    }
}

fn repeatChanged(data: ?*anyopaque, _: Keyboard, rate: i32, delay: i32) callconv(.c) void {
    const seat = from(data);
    seat.rate = rate;
    seat.delay = delay;
    if (seat.text.repeat_event) |update| update(seat);
    if (focus.hostOf(seat)) |host| host.repeat.?(host.context, rate, delay);
    var keyboards = Devices.init(&seat.keyboards);
    while (keyboards.next()) |resource| {
        if (c.wl_resource_get_version(resource) >= c.WL_KEYBOARD_REPEAT_INFO_SINCE_VERSION)
            c.wl_keyboard_send_repeat_info(resource, rate, delay);
    }
}

pub export const seat_keyboard_events: c.struct_wl_keyboard_listener = .{
    .keymap = keymapChanged,
    .enter = keyboardIn,
    .leave = keyboardOut,
    .key = keyChanged,
    .modifiers = modifiersChanged,
    .repeat_info = repeatChanged,
};
