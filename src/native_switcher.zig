//! Held-modifier native linear switcher. The seat owns stable map IDs,
//! not surface pointers, and uses the ordinary window activation path.
//! The shell paints bounded labels/icons synchronously, never client pixels.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const focus = @import("native_seat_focus.zig");
const windows = @import("native_seat_windows.zig");
const workspace = @import("native_workspace.zig");
const layout = @import("switcher/linear_layout.zig");
const headArea = @import("native_output_geometry.zig").usableArea;
const Origin = @import("native_repaint_origin.zig");
const Seat = c.struct_seat;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Switcher = c.struct_native_switcher;
const Box = c.struct_rediwm_snap;

pub fn active(seat: *const Seat) bool {
    return seat.switcher.count != 0;
}

pub fn triggerHeld(seat: *Seat) bool {
    const host = focus.hostOf(seat) orelse return false;
    const modifiers = host.switcher_modifiers orelse return false;
    return modifiers(host.context) & seat.switcher.trigger != 0;
}

fn find(server: *Server, id: u64) ?*Surface {
    if (id == 0) return null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |s| if (s.map_id == id and windows.present(s)) return s;
    return null;
}

fn allowed(seat: *Seat) bool {
    const server: *Server = seat.server;
    const host = focus.hostOf(seat) orelse return false;
    return seat.active and seat.keymap >= 0 and seat.buttons == 0 and seat.transfer == null and
        seat.grab.target == null and seat.xdg_menu_target == 0 and !seat.xdg_menu_opener_grab and
        !seat.panel_grab and !seat.desktop_grab and !seat.dismiss_grab and !seat.switcher_pointer_grab and
        !c.touch_active(&seat.touch) and seat.text.shell_token == 0 and server.locker == null and server.pending_focus == 0 and
        c.popup_grab(server) == null and (server.layer_count == 0 or c.layer_keyboard(server) == null) and
        !host.menu_open.?(host.context) and host.switcher_paint != null and host.switcher_modifiers != null;
}

fn workFits(area: Box, work: Box) bool {
    return work.width > 0 and work.height > 0 and work.x >= area.x and work.y >= area.y and
        @as(i64, work.x) + work.width <= @as(i64, area.x) + area.width and
        @as(i64, work.y) + work.height <= @as(i64, area.y) + area.height;
}

fn chooseHead(seat: *Seat) ?u32 {
    const server: *Server = seat.server;
    const x = c.wl_fixed_to_double(seat.x);
    const y = c.wl_fixed_to_double(seat.y);
    var first: ?u32 = null;
    for (server.heads[0..server.head_count], 0..) |*head, i| {
        if (head.global == null or !workFits(head.box, headArea(server, head))) continue;
        if (first == null) first = @intCast(i);
        if (seat.inside and c.rediwm_snap_contains(head.box, x, y)) return @intCast(i);
    }
    return first;
}

pub fn valid(raw: [*c]Seat) callconv(.c) bool {
    const seat: *Seat = raw orelse return false;
    const server: *Server = seat.server;
    const state = &seat.switcher;
    if (!active(seat) or !allowed(seat) or state.count > state.ids.len or state.selected >= state.count or
        state.workspace != workspace.active(server) or state.layout_revision != server.capture_layout_revision or
        state.head >= server.head_count) return false;
    const head = &server.heads[state.head];
    if (head.global == null or head.mode.scale != state.scale or !std.meta.eql(head.box, state.area) or
        !std.meta.eql(headArea(server, head), state.work)) return false;
    if (state.origin_id != 0) {
        const original = find(server, state.origin_id) orelse return false;
        if (seat.selected != original or seat.focus != original or original.minimized or
            !c.window_visible(original) or c.window_modal(original) != original) return false;
    } else if (seat.selected != null or seat.focus != null or server.desktop_selected != state.origin_desktop) return false;
    // Like Classic, retire if any member vanishes, rather than moving an
    // already selected card to a different client. No work when inactive.
    for (state.ids[0..state.count]) |id| if (find(server, id) == null) return false;
    return true;
}

pub fn cancel(seat: *Seat) bool {
    if (!active(seat)) return false;
    seat.server.*.switcher_tick = null;
    seat.switcher = .{};
    c.desktop_switcher_hide(seat.server);
    return true;
}

pub fn dismiss(seat: *Seat) void {
    if (cancel(seat)) Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
}

pub fn reset(seat: *Seat) void {
    _ = cancel(seat);
    seat.switcher_pointer_grab = false;
    seat.switcher_keys = @splat(0);
}

// A scene/focus update already has repaint authority. Retire without
// scheduling a second frame from within the pending repaint.
pub fn sync(seat: *Seat) bool {
    if (!active(seat)) return false;
    if (valid(seat)) return true;
    _ = cancel(seat);
    return false;
}

pub fn markKey(seat: *Seat, code: u32) void {
    if (code < 768) seat.switcher_keys[code / 64] |= @as(u64, 1) << @intCast(code % 64);
}

pub fn takeKey(seat: *Seat, code: u32) bool {
    if (code >= 768) return false;
    const mask = @as(u64, 1) << @intCast(code % 64);
    const word = &seat.switcher_keys[code / 64];
    const taken = word.* & mask != 0;
    word.* &= ~mask;
    return taken;
}

const Rank = struct { id: u64, order: u64 };
fn before(a: Rank, b: Rank) bool {
    if (a.order != b.order) return a.order > b.order;
    return a.id > b.id;
}

fn collect(server: *Server, state: *Switcher) bool {
    var ranks: [c.NATIVE_SWITCHER_MAX_WINDOWS]Rank = undefined;
    var count: usize = 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |s| {
        if (!windows.present(s)) continue;
        // Never silently truncate and make an existing window unreachable.
        if (count == ranks.len) return false;
        const rank: Rank = .{ .id = s.map_id, .order = s.focus_order };
        var i = count;
        while (i > 0 and before(rank, ranks[i - 1])) : (i -= 1) ranks[i] = ranks[i - 1];
        ranks[i] = rank;
        count += 1;
    }
    if (count < 2) return false;
    state.count = @intCast(count);
    for (ranks[0..count], 0..) |rank, i| state.ids[i] = rank.id;
    return true;
}

const Painted = struct { viewport: layout.Sliding, box: Box };

fn presented(state: *const Switcher) ?Painted {
    if (state.work.height < layout.panel_height or state.work.width < layout.card_width + 4 * layout.margin) return null;
    const viewport = layout.sampled(layout.surfaceWidth(state.work.width), state.count, state.offset) orelse return null;
    return .{ .viewport = viewport, .box = .{
        .x = state.work.x + @divTrunc(state.work.width - viewport.width, 2),
        .y = state.work.y + @divTrunc(state.work.height - viewport.height, 2),
        .width = viewport.width,
        .height = viewport.height,
    } };
}

fn draw(seat: *Seat) bool {
    const state = &seat.switcher;
    const painted = presented(state) orelse return false;
    const viewport = painted.viewport;
    const box = painted.box;
    var rows: [c.NATIVE_SWITCHER_MAX_WINDOWS]c.struct_desktop_window = undefined;
    for (0..viewport.count) |row| {
        const index = viewport.first + row;
        const window = find(seat.server, state.ids[index]) orelse return false;
        rows[row] = .{
            .id = window.map_id,
            .title = if (window.title != null) window.title else "",
            .app_id = if (window.app_id != null) window.app_id else "",
            .active = index == state.selected,
            .switcher_offset = state.offset,
            .minimized = window.minimized,
        };
    }
    return c.desktop_switcher_draw(seat.server, box, &rows, viewport.count, state.count, state.selected);
}

fn sample(seat: *Seat, opening: bool) void {
    const state = &seat.switcher;
    const server: *Server = seat.server;
    server.switcher_tick = null;
    state.offset = @intCast(state.selected * layout.stride);
    const host = focus.hostOf(seat) orelse return;
    const read = host.switcher_sample orelse return;
    var moving = false;
    const offset = read(host.context, state.selected, opening, &moving);
    state.offset = std.math.clamp(offset, 0, @as(i32, @intCast((state.count - 1) * layout.stride)));
    if (moving) server.switcher_tick = tick;
}

// Called only by the existing shell animation step. The seat keeps the
// exact rounded draw offset for pointer hits until the next changed frame.
fn tick(raw: [*c]Seat) callconv(.c) bool {
    const seat: *Seat = raw orelse return false;
    if (!valid(seat)) return cancel(seat);
    const old = seat.switcher.offset;
    sample(seat, false);
    if (old == seat.switcher.offset) return false;
    if (!draw(seat)) _ = cancel(seat);
    return true;
}

fn advance(state: *Switcher, reverse: bool) void {
    state.selected = if (reverse) (state.selected + state.count - 1) % state.count else (state.selected + 1) % state.count;
}

// False means the host cannot provide a held visual gesture: retain the
// pre-existing direct focus-cycle action for that configured shortcut.
pub fn step(seat: *Seat, reverse: bool) bool {
    if (active(seat)) {
        if (!valid(seat)) {
            dismiss(seat);
            return true;
        }
        if (!triggerHeld(seat)) return true;
        advance(&seat.switcher, reverse);
        sample(seat, false);
        if (seat.server.*.switcher_tick != null) c.desktop_changed(seat.server);
        if (!draw(seat)) dismiss(seat) else Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
        return true;
    }
    // Preserve legacy direct-cycle shortcuts on hosts without a visual
    // switcher and when there is no physical Alt/Ctrl opening modifier.
    const host = focus.hostOf(seat) orelse return false;
    if (host.switcher_paint == null) return false;
    const modifiers = host.switcher_modifiers orelse return false;
    const mods = modifiers(host.context);
    const trigger: u32 = if (mods & c.SWITCHER_ALT != 0) c.SWITCHER_ALT else if (mods & c.SWITCHER_CTRL != 0) c.SWITCHER_CTRL else return false;
    // An existing touch sequence belongs to its original child until its
    // final up/cancel. Do not fall back to an immediate focus cycle either.
    if (c.touch_active(&seat.touch)) return true;
    if (!allowed(seat)) return false;
    const server: *Server = seat.server;
    const head_index = chooseHead(seat) orelse return false;
    const head = &server.heads[head_index];
    const work = headArea(server, head);
    if (work.height < layout.panel_height or work.width < layout.card_width + 4 * layout.margin) return false;
    var state: Switcher = .{
        .trigger = trigger,
        .workspace = workspace.active(server),
        .layout_revision = server.capture_layout_revision,
        .head = head_index,
        .scale = head.mode.scale,
        .area = head.box,
        .work = work,
        .origin_desktop = server.desktop_selected,
    };
    if (!collect(server, &state)) return false;
    if (seat.selected) |original| {
        if (seat.focus != original or original.*.map_id == 0 or original.*.minimized) return false;
        state.origin_id = original.*.map_id;
        const initial = std.mem.indexOfScalar(u64, state.ids[0..state.count], state.origin_id) orelse return false;
        state.selected = @intCast(initial);
        advance(&state, reverse);
    } else {
        if (seat.focus != null) return false;
        state.selected = if (reverse) state.count - 1 else 0;
    }
    seat.switcher = state;
    sample(seat, true);
    if (!valid(seat) or !draw(seat)) {
        _ = cancel(seat);
        return false;
    }
    windows.clearMenuSerial(seat);
    seat.press_serial = 0;
    // The switcher owns pointer interaction, but keyboard focus is not
    // changed until accepting a still-valid selected map ID.
    focus.hover(seat, null);
    focus.sync(seat);
    Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
    return true;
}

/// A left press can select only the currently painted viewport, with a live
/// frozen map-ID lease. Reuse the actual draw geometry, not a second layout.
/// The caller owns both button edges and never sends either to a client.
pub fn press(seat: *Seat, code: u32) void {
    if (!active(seat)) return;
    const target = pointerTarget(seat, code);
    // Install the release fence for hits and misses before either activation
    // or retirement can repick pointer focus.
    seat.switcher_pointer_grab = true;
    seat.press_serial = 0;
    if (target) |window| acceptTarget(seat, window) else dismiss(seat);
}

fn pointerTarget(seat: *Seat, code: u32) ?*Surface {
    if (code != 0x110 or !seat.inside or !valid(seat)) return null;
    const painted = presented(&seat.switcher) orelse return null;
    const x = c.wl_fixed_to_double(seat.x) - @as(f64, @floatFromInt(painted.box.x));
    const y = c.wl_fixed_to_double(seat.y) - @as(f64, @floatFromInt(painted.box.y));
    const index = painted.viewport.pick(x, y) orelse return null;
    return find(seat.server, seat.switcher.ids[index]);
}

pub fn accept(seat: *Seat) void {
    if (!active(seat)) return;
    if (!valid(seat)) return dismiss(seat);
    const id = seat.switcher.ids[seat.switcher.selected];
    const target = find(seat.server, id) orelse return dismiss(seat);
    acceptTarget(seat, target);
}

fn acceptTarget(seat: *Seat, target: *Surface) void {
    _ = cancel(seat);
    if (seat.selected == target) {
        Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
    } else {
        c.seat_activate_window(seat, target);
    }
    focus.sync(seat);
}
