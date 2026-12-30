//! Held-modifier native switcher. The seat owns stable map IDs,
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
    return seat.active and seat.keymap >= 0 and (seat.buttons == 0 or (closing(seat) and seat.switcher_pointer_grab)) and seat.transfer == null and
        seat.grab.target == null and seat.xdg_menu_target == 0 and !seat.xdg_menu_opener_grab and
        !seat.panel_grab and !seat.desktop_grab and !seat.dismiss_grab and (!seat.switcher_pointer_grab or closing(seat)) and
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
    if (closing(seat) and circle(state).?.handoff != 0) {
        const target = find(server, circle(state).?.handoff) orelse return false;
        if (seat.selected != target or target.minimized or !c.window_visible(target) or c.window_modal(target) != target) return false;
        if (seat.focus != target and (seat.focus == null and state.origin_id != 0 or seat.focus != null and seat.focus.*.map_id != state.origin_id)) return false;
    } else if (state.origin_id != 0) {
        const original = find(server, state.origin_id) orelse return false;
        if (seat.selected != original or seat.focus != original or original.minimized or
            !c.window_visible(original) or c.window_modal(original) != original) return false;
    } else if (seat.selected != null or seat.focus != null or server.desktop_selected != state.origin_desktop) return false;
    // Like Classic, retire if any member vanishes, rather than moving an
    // already selected card to a different client. No work when inactive.
    for (state.ids[0..state.count]) |id| if (find(server, id) == null) return false;
    return true;
}

pub fn closing(seat: *Seat) bool {
    const ring = circle(&seat.switcher) orelse return false;
    return ring.closing;
}

// Permit only the activation already chosen by this ending gesture.
pub fn handoff(seat: *Seat, target: ?*Surface) bool {
    return target != null and closing(seat) and seat.selected == target.? and circle(&seat.switcher).?.handoff == target.?.map_id and valid(seat);
}

fn beginClose(seat: *Seat, target: ?*Surface) bool {
    const ring = circle(&seat.switcher) orelse return false;
    if (ring.closing or seat.switcher.circle_stale) return false;
    const host = focus.hostOf(seat) orelse return false;
    const style = host.switcher_circle orelse return false;
    var now: i64 = 0;
    var base: [4]f32 = undefined;
    var accent: [4]f32 = undefined;
    var bg = false;
    if (!style(host.context, &now, &base, &accent, &bg)) return false;
    ring.appear.retargetTo(now, 0, @import("ui").anim.curveFor(.switcher_close));
    if (ring.appear.settled(now)) return false;
    ring.closing = true;
    ring.hovered = null;
    if (target) |window| {
        ring.handoff = window.map_id;
        seat.switcher.selected = @intCast(std.mem.indexOfScalar(u64, seat.switcher.ids[0..seat.switcher.count], window.map_id) orelse return false);
    }
    seat.server.*.switcher_tick = tick;
    c.desktop_changed(seat.server);
    return true;
}

pub fn userDismiss(seat: *Seat) void {
    if (!beginClose(seat, null)) dismiss(seat);
}

fn hovered(seat: *Seat, ring: *Circle) ?usize {
    if (!seat.inside or ring.closing) return null;
    return ring.pick(c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y));
}

// One normal shell sample after a pending icon request completes. No
// stored title, client pointer, polling timer or independent animation.
export fn desktop_switcher_icon_ready(server: *Server) void {
    const seat: *Seat = server.seat orelse return;
    if (seat.switcher.flow != null) c.desktop_switcher_label_changed(server);
    if ((seat.switcher.circle == null and seat.switcher.flow == null) or closing(seat) or server.switcher_tick != null) return;
    server.switcher_tick = tick;
    c.desktop_changed(server);
}

pub fn motion(seat: *Seat) void {
    if (flow(&seat.switcher)) |row| {
        if (row.pick(seat) != row.hovered and seat.server.*.switcher_tick == null) {
            seat.server.*.switcher_tick = tick;
            c.desktop_changed(seat.server);
        }
        return;
    }
    const ring = circle(&seat.switcher) orelse return;
    if (ring.closing or hovered(seat, ring) == ring.hovered) return;
    seat.server.*.switcher_tick = tick;
    c.desktop_changed(seat.server);
}

pub fn cancel(seat: *Seat) bool {
    if (!active(seat)) return false;
    seat.server.*.switcher_tick = null;
    releaseFlow(seat);
    releaseCircle(seat);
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

const flow_layout = @import("switcher/cover_flow_layout.zig");
const anim = @import("ui").anim;
const Flow = struct {
    scroll: anim.Anim = .{},
    appear: anim.Anim = .{},
    /// The last row that was drawn, and what it drew.
    staged: Quads = .{},
    /// The row in the last frame, in the frame the display was given, and on
    /// the display: the pointer sees no other than that.
    drawn: Quads = .{},
    submitted: Quads = .{},
    shown: Quads = .{},
    hovered: ?usize = null,
    content: u64 = 0,
    renderer: ?*c.struct_graphics,

    const Quads = struct { at: [64]flow_layout.Quad = undefined, count: usize = 0 };

    fn pick(self: *const Flow, seat: *Seat) ?usize {
        return pickIn(&self.shown, seat);
    }

    fn pickIn(quads: *const Quads, seat: *Seat) ?usize {
        if (!seat.inside) return null;
        var best: flow_layout.Hit = .{};
        for (quads.at[0..quads.count], 0..) |q, i| best.consider(i, q, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y));
        return best.index;
    }
};

fn flow(state: *Switcher) ?*Flow {
    return @ptrCast(@alignCast(state.flow));
}

fn releaseFlow(seat: *Seat) void {
    if (flow(&seat.switcher)) |row| alloc.destroy(row);
    seat.switcher.flow = null;
    const server: *Server = seat.server;
    server.switcher_refresh = null;
    server.switcher_frame = null;
    server.switcher_lost = null;
}

/// What the row's windows show now, by the revisions and places of their
/// surfaces.
fn contentOf(server: *Server, state: *const Switcher) u64 {
    var hash = std.hash.Wyhash.init(0);
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |s| {
        if (s.tree == null or s.visual.buffer == null) continue;
        var root: *Surface = s;
        while (root.parent != null and root.subsurface != null) root = root.parent;
        if (root.map_id == 0 or std.mem.indexOfScalar(u64, state.ids[0..state.count], root.map_id) == null) continue;
        const b = s.visual.buffer;
        const node = &s.tree.*.node;
        std.hash.autoHash(&hash, .{ @intFromPtr(s), s.visual.image_serial, node.x, node.y, node.enabled, b.*.node.x, b.*.node.y, b.*.dst_width, b.*.dst_height });
    }
    return hash.final();
}

// Before the scene is collected: a window drew something new, moved a part or
// closed one. The row never shows the old picture beside the new one.
fn refresh(raw: [*c]Seat) callconv(.c) void {
    const seat: *Seat = raw;
    const row = flow(&seat.switcher) orelse return;
    if (row.content == contentOf(seat.server, &seat.switcher)) return;
    if (!drawFlow(seat, false, false)) _ = fallback(seat);
}

fn advanced(raw: [*c]Seat, stage: c.enum_row_stage, head: c_uint) callconv(.c) void {
    const state = &@as(*Seat, raw).switcher;
    const row = flow(state) orelse return;
    if (stage == c.ROW_DRAWN) {
        row.drawn = row.staged;
    } else if (head == state.head) {
        if (stage == c.ROW_SUBMITTED) row.submitted = row.drawn else row.shown = row.submitted;
    }
}

fn lost(raw: [*c]Seat) callconv(.c) void {
    _ = fallback(raw);
}

fn flowReady(server: *Server, row: *Flow) bool {
    return server.switcher_row != null and server.graphics != null and server.graphics == row.renderer and
        !server.capture_suspended and server.guard_view == null and server.locker == null and server.failed == 0;
}

// Only Cover Flow follows the scrolling strip in Classic. Query the real
// strip on the chosen head and the live native chip snapshot. Do not change
// the existing native member/owner/minimized policy, or manufacture saved
// chip positions. A dialog keeps its map ID and gets its owner's strip key.
fn orderScrollingFlow(server: *Server, state: *Switcher) void {
    // Only the whole desktop has a layout; the seat alone is tested without one.
    if (comptime !@hasDecl(@import("root"), "Host")) return;
    const layouts = @import("native_auto_layout.zig");
    if (!server.workspace_enabled or !server.automatic_layout or
        layouts.kindOf(server, state.workspace) != .scrolling) return;
    const strip = layouts.stripOf(server, state.workspace, server.heads[state.head].mode.identity) orelse return;
    const order = @import("switcher/cover_flow_order.zig");
    var records: [64]order.Window = undefined;
    var items: [64]*order.Window = undefined;
    var live: [64]c.struct_desktop_window = undefined;
    var chips: [64]u64 = undefined;
    const chip_count = c.desktop_windows(server, &live, live.len);
    if (state.count > records.len or chip_count > live.len) return;
    for (live[0..chip_count], 0..) |chip, i| chips[i] = chip.id;
    for (state.ids[0..state.count], 0..) |id, i| {
        const window = find(server, id) orelse return;
        const owner = workspace.owner(window);
        records[i] = .{ .id = id, .strip_key = .{ .id = if (owner.tile_key != 0) owner.tile_key else owner.map_id } };
        items[i] = &records[i];
    }
    const selected = order.reorder(items[0..state.count], strip, chips[0..chip_count], state.ids[state.selected]) orelse return;
    for (items[0..state.count], 0..) |item, i| state.ids[i] = item.id;
    state.selected = @intCast(selected);
}

fn drawFlow(seat: *Seat, opening: bool, reverse: bool) bool {
    const state = &seat.switcher;
    const server: *Server = seat.server;
    const present = server.switcher_row orelse return false;
    const host = focus.hostOf(seat) orelse return false;
    const style = host.switcher_flow orelse return false;
    const work = state.work;
    if (work.width < 480 or work.height < 360 or state.count > 64) return false;
    var now: i64 = 0;
    var frame: c.struct_native_card_row = .{};
    var accent: [4]f32 = undefined;
    var radius: f32 = 0;
    if (!style(host.context, &now, &frame.backing, &frame.shade, &accent, &radius)) return false;
    if (opening) {
        orderScrollingFlow(server, state);
        const row = alloc.create(Flow) catch return false;
        row.* = .{ .renderer = server.graphics, .scroll = .{ .to = @floatFromInt(state.selected) } };
        state.flow = row;
        row.appear.pulseTo(now, 0, 1, anim.curveFor(.switcher_open));
        state.selected = @intCast(flow_layout.next(state.selected, state.count, reverse));
    }
    const row = flow(state) orelse return false;
    if (!flowReady(server, row)) return false;
    const target: f32 = @floatFromInt(state.selected);
    if (row.scroll.to != target) row.scroll.retargetTo(now, target, anim.curveFor(.switcher_scroll));
    const pos: f64 = row.scroll.value(now);
    const fade = std.math.clamp(row.appear.value(now), 0, 1);
    frame.selected = state.selected;
    frame.shade[3] *= fade;
    for (0..3) |i| {
        frame.shade[i] *= frame.shade[3];
        frame.backing[i] *= frame.backing[3];
    }
    const stage = flow_layout.stage(.{ .x = @floatFromInt(work.x), .y = @floatFromInt(work.y), .width = @floatFromInt(work.width), .height = @floatFromInt(work.height) });
    var sizes: [64]flow_layout.Size = undefined;
    for (state.ids[0..state.count], 0..) |id, i| {
        const window = find(server, id) orelse return false;
        const size = @import("native_preview.zig").contentSize(window) orelse return false;
        sizes[i] = flow_layout.previewSize(stage, true, size.width, size.height);
        frame.ids[i] = id;
    }
    const bracket = flow_layout.focusBracket(state.count, pos) orelse return false;
    const width = bracket.blend(sizes[bracket.below].width, sizes[bracket.above].width);
    var depths: [64]f32 = undefined;
    var pending = row.*;
    pending.staged.count = state.count;
    pending.content = contentOf(server, state);
    const scale = @as(f64, @floatFromInt(state.scale)) / c.SCALE_UNIT;
    var projected: c.struct_card_projection = undefined;
    for (sizes[0..state.count], 0..) |size, i| {
        const q = flow_layout.place(stage, @as(f64, @floatFromInt(i)) - pos, size, width);
        const quad = &pending.staged.at[i];
        quad.* = q;
        quad.opacity *= fade;
        if (quad.opacity <= 0) continue;
        frame.cards[i] = .{
            .left = q.left, .right = q.right, .left_top = q.left_top, .right_top = q.right_top,
            .left_bottom = q.left_bottom, .right_bottom = q.right_bottom,
            .width = @intFromFloat(@max(1, @round(size.width))), .height = @intFromFloat(@max(1, @round(size.height))),
            .vanish = q.vanish, .radius = radius, .opacity = quad.opacity, .accent = accent,
            .reflection = flow_layout.reflection, .reflection_gap = flow_layout.reflection_gap, .reflection_depth = flow_layout.reflection_depth,
        };
        // Too thin to draw, as in Classic: no card and no hit.
        if (!c.project_card(&frame.cards[i], scale, &projected)) {
            quad.opacity = 0;
            continue;
        }
        depths[i] = q.depth;
        c.card_insert(&frame.order, &depths, frame.used, @intCast(i));
        frame.used += 1;
    }
    pending.hovered = Flow.pickIn(&pending.staged, seat);
    if (pending.hovered) |i| if (i != state.selected) {
        frame.cards[i].strength = 1;
    };
    const chosen = find(server, state.ids[state.selected]) orelse return false;
    const label: c.struct_desktop_window = .{ .id = chosen.map_id, .title = chosen.title, .app_id = chosen.app_id, .active = true };
    frame.label = &label;
    frame.label_area = flow_layout.labelBox(Box, stage, work);
    frame.area = work;
    frame.head = state.head;
    if (!present(server, &frame)) return false;
    row.* = pending;
    server.switcher_refresh = refresh;
    server.switcher_frame = advanced;
    server.switcher_lost = lost;
    server.switcher_tick = if (!row.scroll.settled(now) or !row.appear.settled(now)) tick else null;
    server.switcher_fallback = fallback;
    return true;
}

const Circle = @import("native_circle.zig");
const alloc = std.heap.c_allocator;
fn circle(state: *Switcher) ?*Circle {
    return @ptrCast(@alignCast(state.circle));
}

fn releaseCircle(seat: *Seat) void {
    if (circle(&seat.switcher)) |ring| alloc.destroy(ring);
    seat.switcher.circle = null;
    seat.server.*.switcher_fallback = null;
}

fn fallback(raw: [*c]Seat) callconv(.c) bool {
    const seat: *Seat = raw;
    if (seat.switcher.circle == null and seat.switcher.flow == null) return false;
    if (closing(seat)) {
        _ = cancel(seat);
        return false;
    }
    releaseFlow(seat);
    releaseCircle(seat);
    sample(seat, true);
    if (draw(seat)) return true;
    _ = cancel(seat);
    return false;
}

fn drawCircle(seat: *Seat, opening: bool, reverse: bool, selecting: bool) bool {
    const state = &seat.switcher;
    const server: *Server = seat.server;
    const host = focus.hostOf(seat) orelse return false;
    const style = host.switcher_circle orelse return false;
    if (server.graphics == null or server.polar_ready == null or server.capture_suspended or server.guard_view != null) return false;
    var now: i64 = 0;
    var base: [4]f32 = undefined;
    var accent: [4]f32 = undefined;
    var bg = false;
    if (!style(host.context, &now, &base, &accent, &bg)) return false;
    if (opening) {
        if (@import("switcher/layout.zig").diameter(state.work.width, state.work.height) < 360) return false;
        var apps: [c.NATIVE_SWITCHER_MAX_WINDOWS][]const u8 = undefined;
        for (state.ids[0..state.count], 0..) |id, i| {
            const s = find(server, id) orelse return false;
            apps[i] = if (s.app_id != null) std.mem.span(s.app_id) else "";
        }
        const ring = alloc.create(Circle) catch return false;
        state.circle = ring;
        ring.* = Circle.init(state.work, apps[0..state.count], now);
        if (state.origin_id != 0) state.selected = ring.next(state.selected, reverse, false);
    }
    const ring = circle(state).?;
    if (selecting) ring.select(state.selected, now);
    if (ring.closing and ring.appear.settled(now)) return false;
    const sliding = ring.sample(now);
    const moving = ring.updateHover(now, hovered(seat, ring), state.selected) or sliding;
    var rows: [c.NATIVE_SWITCHER_MAX_WINDOWS]c.struct_desktop_window = undefined;
    var specs: [c.NATIVE_SWITCHER_MAX_WINDOWS]c.struct_desktop_sector = undefined;
    for (ring.visible[0..ring.used], 0..) |v, i| {
        const window = find(server, state.ids[v.index]) orelse return false;
        const s = v.placement.sector;
        const selected = v.index == state.selected;
        const card = ring.cards[v.index];
        const intensity: f32 = if (selected) 1 else std.math.clamp(card.hover.value(now), 0, 1);
        var color: [4]f32 = undefined;
        for (&color, base, accent) |*component, a, b| component.* = a + (b - a) * intensity;
        for (color[0..3]) |*channel| channel.* *= color[3];
        specs[i] = .{
            .member = @intCast(card.member),
            .members = @intCast(ring.groups[card.group].count),
            .groups = @intCast(ring.count),
            .page = @intCast(ring.current.? / @import("switcher/layout.zig").page_size),
            .hub = (ring.hovered orelse state.selected) == v.index,
            .workspace = if (server.workspace_enabled) workspace.slot(window) else 0,
            .head = state.head,
            .arrow = ring.arrow.value(now),
            .fade = @import("switcher/layout.zig").hubFade(ring.appear.value(now)),
            .intensity = intensity,
            .x = s.x,
            .y = s.y,
            .width = s.width,
            .height = s.height,
            .arc = .{ .center = s.arc.center, .radii = s.arc.radii, .axis = s.arc.axis, .half_angle = s.arc.half_angle },
            .border_color = color,
            .background = bg,
        };
        rows[i] = .{ .id = window.map_id, .title = window.title, .app_id = window.app_id, .active = selected, .sector = &specs[i] };
    }
    if (ring.used == 0 or !c.desktop_switcher_draw(server, ring.box, &rows, ring.used, state.count, state.selected)) return false;
    server.switcher_tick = if (moving) tick else null;
    server.switcher_fallback = fallback;
    return true;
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
    if (!valid(seat)) {
        const changed = cancel(seat);
        if (changed) focus.sync(seat);
        return changed;
    }
    if (seat.switcher.flow != null) {
        if (!drawFlow(seat, false, false) and !fallback(seat)) focus.sync(seat);
        return true;
    }
    if (seat.switcher.circle != null) {
        if (!drawCircle(seat, false, false, false) and !fallback(seat)) focus.sync(seat);
        return true;
    }
    const old = seat.switcher.offset;
    sample(seat, false);
    if (old == seat.switcher.offset) return false;
    if (!draw(seat)) _ = cancel(seat);
    return true;
}

pub fn member(seat: *Seat, reverse: bool) void {
    if (seat.switcher.circle != null and !closing(seat) and valid(seat) and triggerHeld(seat)) stepCircle(seat, reverse, true);
}

fn stepCircle(seat: *Seat, reverse: bool, within: bool) void {
    const state = &seat.switcher;
    const next = circle(state).?.next(state.selected, reverse, within);
    if (next == state.selected) return;
    state.selected = next;
    if (!drawCircle(seat, false, false, true)) _ = fallback(seat);
    if (seat.server.*.switcher_tick != null) c.desktop_changed(seat.server);
    Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
}

fn advance(state: *Switcher, reverse: bool) void {
    state.selected = if (reverse) (state.selected + state.count - 1) % state.count else (state.selected + 1) % state.count;
}

// False means the host cannot provide a held visual gesture: retain the
// pre-existing direct focus-cycle action for that configured shortcut.
pub fn step(seat: *Seat, reverse: bool) bool {
    if (closing(seat)) _ = cancel(seat);
    if (active(seat)) {
        if (!valid(seat)) {
            dismiss(seat);
            return true;
        }
        if (!triggerHeld(seat)) return true;
        if (seat.switcher.circle != null) {
            stepCircle(seat, reverse, false);
            return true;
        }
        if (seat.switcher.flow != null) {
            seat.switcher.selected = @intCast(flow_layout.next(seat.switcher.selected, seat.switcher.count, reverse));
            if (!drawFlow(seat, false, false)) _ = fallback(seat);
            if (seat.server.*.switcher_tick != null) c.desktop_changed(seat.server);
            Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
            return true;
        }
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
    } else {
        if (seat.focus != null) return false;
        state.selected = if (reverse) state.count - 1 else 0;
    }
    seat.switcher = state;
    if (!valid(seat)) {
        _ = cancel(seat);
        return false;
    }
    if (!drawFlow(seat, true, reverse)) {
        releaseFlow(seat);
        // An unsuccessful Cover Flow opening must leave the original MRU
        // snapshot intact for the linear/circular fallback.
        seat.switcher.ids = state.ids;
        seat.switcher.selected = state.selected;
    }
    if (seat.switcher.flow == null and !drawCircle(seat, true, reverse, true)) {
        releaseCircle(seat);
        seat.switcher.selected = state.selected;
        if (state.origin_id != 0) advance(&seat.switcher, reverse);
        sample(seat, true);
        if (!draw(seat)) {
            _ = cancel(seat);
            return false;
        }
    }
    if (server.switcher_tick != null) c.desktop_changed(server);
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
    if (closing(seat)) return;
    const can_close = current(seat);
    const target = pointerTarget(seat, code);
    // Install the release fence for hits and misses before either activation
    // or retirement can repick pointer focus.
    seat.switcher_pointer_grab = true;
    seat.press_serial = 0;
    if (target) |window| acceptTarget(seat, window) else if (can_close) userDismiss(seat) else dismiss(seat);
}

// A disappearing child can invalidate a card before its map ID goes away.
// The shell clears the stale fence only after rebinding the complete deck.
fn current(seat: *Seat) bool {
    const server: *Server = seat.server;
    if (flow(&seat.switcher)) |row| return valid(seat) and flowReady(server,row);
    return valid(seat) and (seat.switcher.circle == null or (!seat.switcher.circle_stale and server.graphics != null and server.polar_ready != null and !server.capture_suspended and server.guard_view == null));
}

fn pointerTarget(seat: *Seat, code: u32) ?*Surface {
    if (code != 0x110 or !seat.inside or !current(seat)) return null;
    if (flow(&seat.switcher)) |row| return find(seat.server,seat.switcher.ids[row.pick(seat) orelse return null]);
    if (circle(&seat.switcher)) |ring| {
        const index = ring.pick(c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return null;
        return find(seat.server, seat.switcher.ids[index]);
    }
    const painted = presented(&seat.switcher) orelse return null;
    const x = c.wl_fixed_to_double(seat.x) - @as(f64, @floatFromInt(painted.box.x));
    const y = c.wl_fixed_to_double(seat.y) - @as(f64, @floatFromInt(painted.box.y));
    const index = painted.viewport.pick(x, y) orelse return null;
    return find(seat.server, seat.switcher.ids[index]);
}

pub fn accept(seat: *Seat) void {
    if (closing(seat)) return;
    if (!active(seat)) return;
    if (!current(seat)) return dismiss(seat);
    const id = seat.switcher.ids[seat.switcher.selected];
    const target = find(seat.server, id) orelse return dismiss(seat);
    acceptTarget(seat, target);
}

fn acceptTarget(seat: *Seat, target: *Surface) void {
    if (!beginClose(seat, target)) _ = cancel(seat);
    if (seat.selected == target) {
        Origin.emitDetail(seat.server, .seat_windows_seat_activate_window, Origin.detailBit(.desktop));
    } else {
        c.seat_activate_window(seat, target);
    }
    focus.sync(seat);
}
