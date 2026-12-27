//! Managed native Wayland normal-map policy. Applies only at first mapping;
//! explicit user activation/token grants and owner/modal placement are separate.
const c = @import("native_scene");
const Map = @import("window_map_focus.zig").Map;
const workspace = @import("native_workspace.zig");
const rules = @import("native_window_rules.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const Seat = c.struct_seat;
const Surface = c.struct_surface;

fn current(seat: *const Seat) ?*Surface {
    const selected: *Surface = seat.selected orelse return null;
    if (selected.map_id == 0 or selected.tree == null or !isWindow(selected) or !c.window_visible(selected)) return null;
    return selected;
}

fn sameProcess(a: *const Surface, b: *const Surface) bool {
    // Xwayland's Wayland connection is shared across unrelated X11 clients.
    // Only native credential PID equality can identify same-process windows.
    if (a.xwayland or b.xwayland or a.base == null or b.base == null) return false;
    const first = c.wl_resource_get_client(a.base) orelse return false;
    const second = c.wl_resource_get_client(b.base) orelse return false;
    var first_pid: c.pid_t = 0;
    var second_pid: c.pid_t = 0;
    c.wl_client_get_credentials(first, &first_pid, null, null);
    c.wl_client_get_credentials(second, &second_pid, null, null);
    return first_pid > 0 and first_pid == second_pid;
}

fn frontGame(seat: *const Seat, front: *Surface) bool {
    if (seat.focus != front) return false;
    // Like Classic, requested fullscreen protects even before its ack.
    if (front.fullscreen) return true;
    if (front.maximized or front.tile != 0 or front.automatic_box.width != 0 or front.server.*.head_count == 0) return false;
    const bounds = c.window_bounds(front);
    const output = c.output_area(front, true);
    return bounds.width > 0 and bounds.height > 0 and bounds.x == output.x and bounds.y == output.y and
        bounds.width == output.width and bounds.height == output.height;
}

fn behindGame(seat: *const Seat, surface: *Surface, front: ?*Surface) bool {
    const game = front orelse return false;
    if (!frontGame(seat, game) or game == surface or sameProcess(game, surface)) return false;
    var owner: ?*Surface = surface.owner;
    var depth: usize = 0;
    while (owner) |candidate| : (depth += 1) {
        if (candidate == game) return false;
        if (depth == 32) break;
        owner = candidate.owner;
    }
    return true;
}

fn inputAvailable(seat: *Seat) bool {
    const server = seat.server;
    if (!seat.active or seat.keymap < 0 or server.*.locker != null or server.*.pending_focus != 0 or
        seat.buttons != 0 or seat.keys.size != 0 or seat.inhibited or seat.transfer != null or seat.grab.target != null or
        seat.panel_grab or seat.desktop_grab or seat.dismiss_grab or seat.xdg_menu_target != 0 or
        seat.xdg_menu_opener_grab or seat.switcher.count != 0 or seat.switcher_pointer_grab or
        seat.touch.emulating or seat.text.shell_token != 0 or c.popup_grab(server) != null or
        (server.*.layer_count != 0 and c.layer_keyboard(server) != null)) return false;
    const quiet = server.*.map_focus_quiet orelse return false;
    if (!quiet(seat)) return false;
    const host = server.*.desktop_input orelse return false;
    if (host.*.menu_open) |menu_open| if (menu_open(host.*.context)) return false;
    return true;
}

/// Returns false for the old unmanaged/bare-scene path. This adapter never
/// runs seat sync/repaint inside the surface transaction. The next normal
/// scene publication consumes the one pending stable window ID.
pub fn apply(surface: *Surface, first: bool, prior_pending: u64) bool {
    const server = surface.server;
    const seat: *Seat = server.*.seat orelse return false;
    if (server.*.desktop_input == null or surface.top == null or surface.xwayland) return false;

    // A dialog's placement may have supplied an implicit focus request.
    // Preserve a legitimate prior grant, and leave genuine modal ownership
    // to the existing dialog/focus machinery.
    if (prior_pending != 0) server.*.pending_focus = prior_pending;
    if (surface.owner != null and surface.modal) {
        if (workspace.visible(surface)) server.*.desktop_selected = false;
        return true;
    }
    if (server.*.pending_focus == surface.map_id and prior_pending == 0) server.*.pending_focus = 0;

    const previous = current(seat);
    const visible = workspace.visible(surface) and c.window_visible(surface);
    const rule_focus = rules.mapFocus(surface);
    const wants = first and inputAvailable(seat) and (Map{
        .visible = visible,
        .rule_focus = rule_focus,
        .behind_game = rule_focus == null and behindGame(seat, surface, previous),
    }).takesFocus();
    if (wants) {
        // The scene node already exists and is about to become enabled.
        // This only orders the owner group; pinned ordering remains intact.
        c.window_raise(surface);
        server.*.pending_focus = surface.map_id;
        server.*.desktop_selected = false;
    } else if (previous) |selected| {
        // A normally denied unrelated mapping does not cover the selected
        // window. Pinned ordering is reconciled after this placement.
        if (surface.owner == null) {
            const anchor = c.window_owner(selected);
            if (anchor != surface and anchor.*.tree != null and surface.tree.*.node.parent == anchor.*.tree.*.node.parent)
                c.rediwm_node_place_below(&surface.tree.*.node, &anchor.*.tree.*.node);
        }
    } else if (seat.active and seat.keymap >= 0 and server.*.locker == null and server.*.pending_focus == 0 and visible) {
        // Otherwise chooseSelection's fallback would take a forbidden first
        // map solely because no previously selected client exists.
        server.*.desktop_selected = true;
    }
    return true;
}
