//! The tab that follows the pointer while it is dragged out of its window,
//! painted as in Classic (`tab_ghost.zig`), above everything. No input ever
//! reaches it.
const c = @import("native_scene");
const ui = @import("ui");
const titlebar = @import("native_titlebar.zig");
const tile = ui.widgets.title_tabs_paint;

var view: c.struct_scene_view = .{};

/// Shows `owner`'s dragged tab at the pointer, making its picture first if
/// needed.
pub fn follow(owner: *c.struct_surface, title: []const u8, scale: f32, x: f64, y: f64) void {
    const server: *c.struct_server = owner.server;
    if (view.buffer == null and !create(owner, title, scale)) return hide(server);
    const at = tile.tilePosition(x, y);
    c.rediwm_node_set_position(&view.buffer.*.node, at[0], at[1]);
    @import("native_repaint_origin.zig").emit(server, .seat_input_move_icon);
}

pub fn hide(server: *c.struct_server) void {
    if (view.buffer == null) return;
    server.tab_ghost = null;
    c.rediwm_node_destroy(&view.buffer.*.node);
    view = .{};
    @import("native_repaint_origin.zig").emit(server, .drag_end_grab);
}

fn create(owner: *c.struct_surface, title: []const u8, scale: f32) bool {
    const server: *c.struct_server = owner.server;
    const width: i32 = @round(tile.tile_width * scale);
    const height: i32 = @round(tile.tile_height * scale);
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    // 32-bit rows have no padding.
    const pixels = c.pixman_image_get_data(image)[0..@intCast(width * height)];
    var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    const icon: ?ui.paint.Image = if (titlebar.appIcon(owner, titlebar.iconPixels(scale, 1))) |found|
        .{ .pixels = found.pixels, .width = found.size, .height = found.size }
    else
        null;
    const side = (ui.window_chrome.Metrics{ .density = 1 }).iconSize();
    tile.paintTile(&renderer, title, icon, @floatFromInt(side));
    view.passive = true;
    view.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null) orelse return false;
    view.buffer.*.node.data = &view;
    c.replace_image(&view, image);
    c.rediwm_buffer_set_source(view.buffer, .{ .width = @floatFromInt(width), .height = @floatFromInt(height) });
    c.rediwm_buffer_set_filter(view.buffer, c.REDIWM_FILTER_BILINEAR);
    c.rediwm_buffer_set_dest_size(view.buffer, tile.tile_width, tile.tile_height);
    server.tab_ghost = &view;
    return true;
}
