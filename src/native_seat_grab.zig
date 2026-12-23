// Interactive move and resize. Native client-side decorations are already
// part of the logical client box, so there are no frame insets.
const c = @import("native_scene");
const resize = @import("resize.zig");
const focus = @import("native_seat_focus.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;

fn moveTo(surface: *Surface, box: Box) void {
    const geometry = surface.window.geometry;
    c.rediwm_node_set_position(
        &surface.tree.*.node,
        c.rediwm_node_coordinate(@as(i64, box.x) - geometry.x),
        c.rediwm_node_coordinate(@as(i64, box.y) - geometry.y),
    );
    c.repaint(surface.server);
}

fn offset(base: c_int, delta: i64) c_int {
    return c.rediwm_node_coordinate(base + delta);
}

fn capped(limit: i32) i32 {
    return if (limit == 0 or limit > c.MAX_SIDE) c.MAX_SIDE else limit;
}

fn resized(initial: Box, edges: u32, limits: c.struct_size_limits, dx: f64, dy: f64) Box {
    const snapshot = resize.createSnapshot(0, 0, 0, 0, initial.width, initial.height, 0, 0, 0, .{
        .top = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0,
        .bottom = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM != 0,
        .left = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0,
        .right = edges & c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT != 0,
    });
    const size = resize.computeDesiredClientSize(snapshot, dx, dy, .{
        .min_width = limits.min_width,
        .min_height = limits.min_height,
        .max_width = capped(limits.max_width),
        .max_height = capped(limits.max_height),
    });
    const moved = resize.computeFramePosition(snapshot, size.width, size.height);
    return .{
        .x = offset(initial.x, moved.x),
        .y = offset(initial.y, moved.y),
        .width = size.width,
        .height = size.height,
    };
}

pub fn update(seat: *Seat) void {
    const grab = &seat.grab;
    const surface: *Surface = grab.target;
    const dx = c.wl_fixed_to_double(seat.x) - c.wl_fixed_to_double(seat.press_x);
    const dy = c.wl_fixed_to_double(seat.y) - c.wl_fixed_to_double(seat.press_y);
    if (grab.edges == 0) {
        var box = grab.initial;
        box.x = offset(box.x, @intFromFloat(@round(dx)));
        box.y = offset(box.y, @intFromFloat(@round(dy)));
        return moveTo(surface, box);
    }
    const box = resized(grab.initial, grab.edges, surface.window.limits, dx, dy);
    if (box.width == grab.requested.width and box.height == grab.requested.height) return;
    grab.requested = box;
    c.window_resize(surface, box, grab.edges, true);
}

pub fn end(seat: *Seat, cancel: bool) void {
    const grab = seat.grab;
    seat.grab = .{};
    if (grab.target == null) return;
    if (grab.edges != 0)
        c.window_resize(grab.target, if (cancel) grab.initial else grab.requested, grab.edges, false)
    else if (cancel) moveTo(grab.target, grab.initial);
}

fn fixedLayout(surface: *const Surface) bool {
    const state = surface.window.ack.state;
    return surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0 or surface.window.ack.tiled_edges != 0 or
        state == c.XDG_TOPLEVEL_STATE_MAXIMIZED or state == c.XDG_TOPLEVEL_STATE_FULLSCREEN;
}

pub fn begin(raw: [*c]Surface, binding: [*c]c.struct_wl_resource, event: u32, edges: u32) callconv(.c) void {
    const surface: *Surface = raw;
    const seat: *Seat = surface.server.*.seat;
    if (fixedLayout(surface)) return;
    if (c.wl_resource_get_user_data(binding) != @as(?*anyopaque, seat) or seat.buttons == 0 or event != seat.press_serial or
        seat.hover == null or seat.hover.*.root != raw or !focus.mapped(surface)) return;
    const box = c.window_bounds(surface);
    if (box.width < 1 or box.height < 1 or box.width > c.MAX_SIDE or box.height > c.MAX_SIDE) return;
    seat.press_serial = 0;
    seat.grab = .{ .target = surface, .initial = box, .edges = edges };
    focus.hover(seat, null);
    c.pointer_sync(seat);
    c.window_raise(surface);
    if (edges != 0) c.repaint(surface.server);
    update(seat);
}
