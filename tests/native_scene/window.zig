const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");
const Entry = c.struct_window_configure;
fn entries(s: *c.struct_surface) []const Entry {
    const data: [*]const Entry = @ptrCast(@alignCast(s.serials.data.?));
    return data[0 .. s.serials.size / @sizeOf(Entry)];
}

test "focus preserves latest resize, ack consumes a prefix and commit anchors the opposite corner" {
    var server: c.struct_server = .{};
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    var tree: c.struct_rediwm_tree = .{};
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .base = role, .role = role, .top = h.entries[2].handle(), .map_id = 44 };
    s.root = &s;
    h.entries[1].data = &s;
    defer h.entries[1] = .{};
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    c.window_resize(&s, .{ .width = 90, .height = 70 }, 0, true);
    const first = entries(&s)[0].serial;
    c.window_resize(&s, .{ .x = 5, .y = 10, .width = 80, .height = 60 }, 5, true);
    const second = entries(&s)[1].serial;
    c.window_focus(&server, &s);
    try expect(server.focused_window == 44 and s.last_active == 44 and s.focus_order == 1);
    c.window_focus(&server, &s);
    try expect(server.focus_sequence == 1 and s.focus_order == 1);
    try expect(entries(&s).len == 3 and entries(&s)[2].edges == 5 and entries(&s)[2].box.width == 80);
    const third = entries(&s)[2].serial;
    c.window_ack(null, role, second);
    try expect(s.phase == c.ACKED and entries(&s).len == 1 and entries(&s)[0].serial == third);
    c.window_ack(null, role, first);
    try expect(h.last_error == c.XDG_SURFACE_ERROR_INVALID_SERIAL and s.pending_window.ack.serial == second);
    c.window_geometry(null, role, 2, 3, 70, 51);
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    c.window_apply(&s, &update);
    try expect(tree.node.x == 13 and tree.node.y == 16);
    try expect(c.window_take_configure(&s, third) and s.serials.size == 0);
}

test "floating bounds survive maximize and fullscreen until restore commits" {
    var server: c.struct_server = .{};
    server.heads[0].box = .{ .width = 100, .height = 80 };
    c.wl_list_init(&server.popups);
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = 11;
    tree.node.y = 14;
    const top = h.entries[1].handle();
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .top = top, .role = h.entries[2].handle() };
    s.root = &s;
    s.window.geometry = .{ .x = 1, .y = 2, .width = 40, .height = 30 };
    h.entries[1].data = &s;
    defer h.entries[1] = .{};
    defer c.wl_array_release(&s.serials);
    const ops = &c.window_requests;
    ops.set_maximized.?(null, top);
    ops.set_fullscreen.?(null, top, null);
    try expect(s.restore.x == 12 and s.restore.y == 16 and s.serials.size == 0);
    c.window_configure(&s);
    try expect(!c.window_fullscreen(&s) and c.window_take_configure(&s, entries(&s)[0].serial));
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    update.window.geometry = .{ .width = 100, .height = 80 };
    c.window_apply(&s, &update);
    try expect(c.window_fullscreen(&s));
    update.window.ack = .{};
    c.window_apply(&s, &update);
    try expect(c.window_fullscreen(&s));
    ops.unset_fullscreen.?(null, top);
    ops.unset_maximized.?(null, top);
    try expect(entries(&s).len == 2 and entries(&s)[1].box.width == 40);
    try expect(c.window_take_configure(&s, entries(&s)[1].serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .x = 1, .y = 2, .width = 40, .height = 30 };
    c.window_apply(&s, &update);
    try expect(!c.window_fullscreen(&s) and s.restore.width == 0 and tree.node.x == 11 and tree.node.y == 14);
}

var focused: ?*c.struct_surface = null;
var closed: ?*c.struct_surface = null;
export fn xwm_focus(_: *c.struct_server, target: ?*c.struct_surface) void {
    focused = target;
}
export fn xwm_close(target: *c.struct_surface) void {
    closed = target;
}
test "Xwayland hooks follow the build option, root focus and close" {
    var server: c.struct_server = .{};
    c.wl_list_init(&server.surfaces);
    server.xwm = @ptrCast(&server);
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    var buffer: c.struct_rediwm_buffer = .{ .image = image };
    var root: c.struct_surface = .{ .server = &server, .map_id = 45, .xwindow = @ptrCast(&server), .base = h.entries[1].handle() };
    root.root = &root;
    root.visual.buffer = &buffer;
    var child: c.struct_surface = .{ .server = &server, .root = &root };
    focused = null;
    closed = null;
    c.window_focus(&server, &child);
    c.window_close(&root);
    const enabled = @hasDecl(c, "REDIWM_NATIVE_XWAYLAND");
    try expect((focused == &root) == enabled and (closed == &root) == enabled);
    // A hidden live X window is still closable; a retired or locked one
    // cannot deliver the XWM close hook.
    root.root = null;
    closed = null;
    c.window_close(&root);
    try expect((closed == &root) == enabled and root.map_id == 45 and buffer.image == image);
    closed = null;
    server.locker = &server.guard;
    c.window_close(&root);
    try expect(closed == null);
    server.locker = null;
    root.x_unmanaged = true;
    c.window_close(&root);
    try expect(closed == null);
    root.x_unmanaged = false;
    root.map_id = 0;
    c.window_close(&root);
    try expect(closed == null);
    c.window_focus(&server, null);
    try expect(focused == null);
}

test "polite XDG close does not remove a hidden mapped client or target a retired role" {
    var server: c.struct_server = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    var buffer: c.struct_rediwm_buffer = .{ .image = image };
    var window: c.struct_surface = .{ .server = &server, .map_id = 46, .base = h.entries[1].handle(), .top = h.entries[4].handle(), .minimized = true };
    window.visual.buffer = &buffer;
    h.watch_toplevel = window.top;
    h.toplevel_close_count = 0;
    defer h.watch_toplevel = null;

    // This is the actual xdg_toplevel_send_close path in the socket-free
    // protocol fixture, not a simulated close acknowledgement.
    c.window_close(&window);
    try expect(h.toplevel_close_count == 1);
    try expect(window.map_id == 46 and buffer.image == image and window.top != null);
    server.locker = &server.guard;
    c.window_close(&window);
    try expect(h.toplevel_close_count == 1);
    server.locker = null;
    window.map_id = 0;
    c.window_close(&window);
    try expect(h.toplevel_close_count == 1);
}

test "native compositor mode shortcut shares configure intent and preserves floating restore" {
    var server: c.struct_server = .{ .head_count = 1 };
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[0].usable = .{ .width = 800, .height = 552 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    var tree: c.struct_rediwm_tree = .{};
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .base = role, .role = role, .top = h.entries[2].handle(), .map_id = 44, .phase = c.ACKED };
    s.root = &s;
    s.window.geometry = .{ .x = 2, .y = 3, .width = 320, .height = 240 };
    tree.node.x = 100;
    tree.node.y = 50;
    h.entries[1].data = &s;
    defer h.entries[1] = .{};
    defer c.wl_array_release(&s.serials);
    try expect(c.window_toggle_mode(&s, false));
    try expect(s.maximized and !s.fullscreen and entries(&s)[0].state == c.XDG_TOPLEVEL_STATE_MAXIMIZED);
    try expect(entries(&s)[0].box.height == 552 and s.restore.x == 102 and s.restore.y == 53);
    // Enter and leave fullscreen before any client ack; preserve pending
    // maximize intent and the original floating geometry.
    try expect(c.window_toggle_mode(&s, true));
    try expect(s.fullscreen and entries(&s)[1].state == c.XDG_TOPLEVEL_STATE_FULLSCREEN and entries(&s)[1].box.height == 600);
    try expect(c.window_toggle_mode(&s, true));
    try expect(!s.fullscreen and entries(&s)[2].state == c.XDG_TOPLEVEL_STATE_MAXIMIZED);
    try expect(c.window_toggle_mode(&s, false));
    try expect(!s.maximized and entries(&s)[3].state == 0 and entries(&s)[3].box.width == 320);
    try expect(entries(&s)[3].box.x == 102 and entries(&s)[3].box.y == 53);
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.window_toggle_mode(&s, false) and entries(&s).len == 4);
}

test "native snap steps queue tiled edges, preserve activation and restore through fullscreen and commits" {
    const gap = struct {
        fn get(_: ?*anyopaque) callconv(.c) u32 {
            return 8;
        }
    };
    const host: c.struct_desktop_host = .{ .window_gap = gap.get };
    var server: c.struct_server = .{ .head_count = 1, .desktop_input = &host };
    server.heads[0].box = .{ .x = -100, .y = 20, .width = 801, .height = 601 };
    server.heads[0].usable = .{ .x = -100, .y = 20, .width = 801, .height = 553 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = 100;
    tree.node.y = 50;
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .base = role, .role = role, .top = h.entries[2].handle(), .map_id = 44, .phase = c.ACKED };
    s.root = &s;
    s.window.geometry = .{ .x = 2, .y = 3, .width = 320, .height = 240 };
    h.entries[1].data = &s;
    h.entries[2].version = c.XDG_TOPLEVEL_STATE_TILED_LEFT_SINCE_VERSION;
    h.watch_toplevel = h.entries[2].handle();
    defer {
        h.watch_toplevel = null;
        h.entries[2] = .{};
    }
    defer h.entries[1] = .{};
    defer c.wl_array_release(&s.serials);
    c.wl_list_insert(&server.surfaces, &s.link);
    const l = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    const t = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP;
    const b = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
    try expect(c.window_tile_step(&s, c.SHORTCUT_TILE_LEFT));
    try expect(entries(&s)[0].box.x == -92 and entries(&s)[0].box.y == 28);
    try expect(entries(&s)[0].box.width == 388 and entries(&s)[0].box.height == 537);
    try expect(entries(&s)[0].tiled_edges == l | t | b);
    try expect(std.mem.eql(u32, h.toplevel_states[0..h.toplevel_state_count], &.{ c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_TILED_TOP, c.XDG_TOPLEVEL_STATE_TILED_BOTTOM }));
    try expect(c.window_tile_step(&s, c.SHORTCUT_TILE_UP));
    const quarter = entries(&s)[1];
    try expect(quarter.box.height == 264 and quarter.tiled_edges == l | t);
    c.window_focus(&server, &s);
    try expect(entries(&s)[2].tiled_edges == quarter.tiled_edges);
    try expect(std.mem.eql(u32, h.toplevel_states[0..h.toplevel_state_count], &.{ c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_TILED_TOP, c.XDG_TOPLEVEL_STATE_ACTIVATED }));
    try expect(c.window_take_configure(&s, quarter.serial));
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    update.window.geometry = .{ .width = quarter.box.width, .height = quarter.box.height };
    c.window_apply(&s, &update);
    try expect(s.restore.x == 102 and s.restore.width == 320 and tree.node.x == -92);
    update.window.ack = .{};
    c.window_apply(&s, &update);
    try expect(s.window.ack.tiled_edges == l | t);
    try expect(c.window_toggle_mode(&s, true));
    try expect(entries(&s)[1].state == c.XDG_TOPLEVEL_STATE_FULLSCREEN and entries(&s)[1].tiled_edges == 0);
    try expect(!c.window_tile_step(&s, c.SHORTCUT_TILE_RIGHT));
    try expect(c.window_toggle_mode(&s, true));
    try expect(entries(&s)[2].tiled_edges == quarter.tiled_edges);
    try expect(std.mem.eql(u32, h.toplevel_states[0..h.toplevel_state_count], &.{ c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_TILED_TOP, c.XDG_TOPLEVEL_STATE_ACTIVATED }));
    try expect(c.window_tile_step(&s, c.SHORTCUT_TILE_DOWN));
    try expect(entries(&s)[3].tiled_edges == l | t | b);
    try expect(c.window_tile_step(&s, c.SHORTCUT_TILE_RIGHT));
    const floating = entries(&s)[4];
    try expect(floating.tiled_edges == 0 and floating.box.x == 102 and floating.box.width == 320);
    try expect(c.window_take_configure(&s, floating.serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .x = 2, .y = 3, .width = 320, .height = 240 };
    c.window_apply(&s, &update);
    try expect(s.restore.width == 0 and s.tile == 0 and tree.node.x == 100 and tree.node.y == 50);
    h.entries[2].version = 1;
    try expect(c.window_tile_step(&s, c.SHORTCUT_TILE_LEFT));
    try expect(std.mem.eql(u32, h.toplevel_states[0..h.toplevel_state_count], &.{c.XDG_TOPLEVEL_STATE_ACTIVATED}));
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.window_tile_step(&s, c.SHORTCUT_TILE_RIGHT));
}

test "automatic placement preserves floating bounds across configure, cover and retirement" {
    var server: c.struct_server = .{ .head_count = 1 };
    server.heads[0].box = .{ .width = 800, .height = 600 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = 90;
    tree.node.y = 70;
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .base = h.entries[1].handle(), .role = h.entries[1].handle(), .top = h.entries[2].handle(), .map_id = 7, .phase = c.ACKED };
    s.root = &s;
    s.window.geometry = .{ .width = 320, .height = 240 };
    h.entries[1].data = &s;
    defer h.entries[1] = .{};
    defer c.wl_array_release(&s.serials);
    c.wl_list_insert(&server.surfaces, &s.link);
    const box: c.struct_rediwm_snap = .{ .x = 8, .y = 8, .width = 388, .height = 584 };
    const edge = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    try expect(c.window_auto_place(&s, box, edge));
    try expect(!c.window_auto_place(&s, box, edge) and entries(&s).len == 1);
    try expect(s.restore.x == 90 and s.restore.width == 320);
    c.window_focus(&server, &s);
    try expect(entries(&s)[1].tiled_edges == edge);
    try expect(c.window_take_configure(&s, entries(&s)[1].serial));
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    update.window.geometry = .{ .width = box.width, .height = box.height };
    c.window_apply(&s, &update);
    try expect(tree.node.x == 8 and s.restore.x == 90);
    try expect(c.window_toggle_mode(&s, true));
    const other: c.struct_rediwm_snap = .{ .x = 400, .y = 8, .width = 392, .height = 584 };
    try expect(c.window_auto_place(&s, other, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT));
    try expect(entries(&s).len == 1 and entries(&s)[0].state == c.XDG_TOPLEVEL_STATE_FULLSCREEN);
    try expect(c.window_toggle_mode(&s, true));
    try expect(entries(&s)[1].box.x == 400);
    try expect(c.window_auto_place(&s, .{}, 0));
    const restored = entries(&s)[2];
    try expect(restored.box.x == 90 and restored.box.width == 320 and restored.tiled_edges == 0);
    try expect(c.window_take_configure(&s, restored.serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 320, .height = 240 };
    c.window_apply(&s, &update);
    try expect(s.restore.width == 0 and tree.node.x == 90 and tree.node.y == 70);
}

test "native split policy places real XDG windows per workspace and head, with stable quiet reflow" {
    var server: c.struct_server = .{ .head_count = 2, .workspace_enabled = true, .workspace_id = 1 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].mode.identity = 11;
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[0].usable = .{ .width = 800, .height = 552 };
    server.heads[1].mode.identity = 12;
    server.heads[1].box = .{ .x = 800, .width = 640, .height = 480 };
    var trees: [3]c.struct_rediwm_tree = @splat(.{});
    var windows: [3]c.struct_surface = @splat(.{});
    for (&windows, &trees, 0..) |*s, *tree, i| {
        s.* = .{ .server = &server, .tree = tree, .base = h.entries[1 + i * 2].handle(), .role = h.entries[1 + i * 2].handle(), .top = h.entries[2 + i * 2].handle(), .map_id = i + 1, .workspace_id = 1, .phase = c.ACKED };
        s.root = s;
        s.window.geometry = .{ .width = 320, .height = 240 };
        tree.node.x = @intCast(i * 80 + 30);
        if (i == 2) {
            tree.node.x = 820;
            s.visual.primary = 1;
        }
        c.wl_list_insert(&server.surfaces, &s.link);
    }
    defer for (&windows) |*s| {
        c.wl_array_release(&s.serials);
    };
    defer c.desktop_layout_finish(&server);

    c.desktop_layout_set(&server, true);
    try expect(c.desktop_layout_enabled(&server));
    c.desktop_layout_sync(&server);
    const first = windows[0].automatic_box;
    const second = windows[1].automatic_box;
    try expect(first.x == 8 and first.width == 388 and first.height == 536);
    try expect(second.x == first.x + first.width + 8 and second.width == 388);
    try expect(windows[2].automatic_box.x == 808 and windows[2].automatic_box.width == 624);
    for (&windows) |*s| try expect(entries(s).len == 1);
    c.desktop_layout_sync(&server);
    for (&windows) |*s| try expect(entries(s).len == 1);

    try expect(c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_SWAP_RIGHT));
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, second));
    try expect(c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_SWAP_LEFT));
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, first));
    try expect(c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_ROTATE));
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 784 and windows[0].automatic_box.height < first.height);
    try expect(c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_ROTATE));
    c.desktop_layout_sync(&server);
    try expect(c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_RESIZE_RIGHT));
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width > first.width);
    try expect(c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_RESIZE_LEFT));
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, first));
    try expect(c.desktop_layout_workspace_toggle(&server));
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 0 and windows[2].automatic_box.width == 0);
    try expect(!c.window_layout_action(&windows[0], c.SHORTCUT_LAYOUT_ROTATE));
    try expect(c.desktop_layout_workspace_toggle(&server));
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, first) and std.meta.eql(windows[1].automatic_box, second));

    const second_before_minimize = entries(&windows[1]).len;
    windows[1].minimized = true;
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 784 and entries(&windows[1]).len == second_before_minimize);
    windows[1].minimized = false;
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, first) and std.meta.eql(windows[1].automatic_box, second));
    // Moving one window to another workspace removes it from the split;
    // switching workspaces reconciles the moved window independently.
    windows[1].workspace_id = 2;
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 784);
    server.workspace_id = 2;
    c.desktop_layout_sync(&server);
    try expect(windows[1].automatic_box.width == 784);
    server.locker = @ptrCast(@alignCast(&server));
    c.desktop_layout_set(&server, false);
    c.desktop_layout_sync(&server);
    try expect(windows[1].automatic_box.width == 784);
    server.locker = null;
    c.desktop_layout_sync(&server);
    for (&windows) |*s| {
        try expect(s.automatic_box.width == 0);
        const queued = entries(s);
        try expect(queued[queued.len - 1].box.width == 320 and queued[queued.len - 1].tiled_edges == 0);
    }
    try expect(server.automatic_layout_state == null);
}

test "configured floating rules and explicit native window override share actual split policy" {
    const Rules = struct {
        fn floating(_: ?*anyopaque, id: [*c]const u8) callconv(.c) bool {
            return std.mem.eql(u8, std.mem.span(id), "dialog");
        }
    };
    const host: c.struct_desktop_host = .{ .float_app = Rules.floating };
    var server: c.struct_server = .{ .head_count = 1, .desktop_input = &host, .workspace_enabled = true, .workspace_id = 1 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .width = 800, .height = 600 };
    var tree: c.struct_rediwm_tree = .{};
    var surface: c.struct_surface = .{ .server = &server, .tree = &tree, .base = h.entries[1].handle(), .role = h.entries[1].handle(), .top = h.entries[2].handle(), .map_id = 1, .workspace_id = 1, .phase = c.ACKED };
    var app_id = "dialog".*;
    surface.app_id = &app_id;
    surface.root = &surface;
    surface.window.geometry = .{ .width = 320, .height = 240 };
    c.wl_list_insert(&server.surfaces, &surface.link);
    defer c.wl_array_release(&surface.serials);
    defer c.desktop_layout_finish(&server);
    c.desktop_layout_set(&server, true);
    c.desktop_layout_sync(&server);
    try expect(surface.automatic_box.width == 0 and surface.serials.size == 0);
    // Explicit live rule beats the floating_apps glob; a per-window
    // user override in turn beats that live rule.
    surface.window_rules = c.DESKTOP_RULE_TILE;
    c.desktop_layout_sync(&server);
    try expect(surface.automatic_box.width == 784);
    surface.window_rules = c.DESKTOP_RULE_FLOAT;
    c.desktop_layout_sync(&server);
    try expect(surface.automatic_box.width == 0);
    try expect(c.window_toggle_floating(&surface));
    c.desktop_layout_sync(&server);
    try expect(surface.automatic_override and !surface.automatic_floating and surface.automatic_box.width == 784);
    try expect(c.window_toggle_floating(&surface));
    c.desktop_layout_sync(&server);
    try expect(surface.automatic_floating and surface.automatic_box.width == 0);
    server.locker = @ptrCast(@alignCast(&server));
    try expect(!c.window_toggle_floating(&surface) and surface.automatic_floating);
    server.locker = null;
    c.desktop_layout_set(&server, false);
    c.desktop_layout_sync(&server);
    try expect(!surface.automatic_override and !surface.automatic_floating);
}

test "manual maximize drag follows the latest pointer on a delayed acknowledged client size" {
    var server: c.struct_server = .{ .head_count = 2 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .x = -800, .width = 800, .height = 600 };
    server.heads[0].usable = .{ .x = -800, .width = 800, .height = 560 };
    server.heads[0].mode.identity = 11;
    server.heads[1].box = .{ .width = 640, .height = 480 };
    server.heads[1].mode.identity = 12;
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = -800;
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{
        .server = &server,
        .tree = &tree,
        .base = role,
        .role = role,
        .top = h.entries[2].handle(),
        .map_id = 1,
        .phase = c.ACKED,
        .maximized = true,
        .restore = .{ .x = -600, .y = 80, .width = 400, .height = 300 },
    };
    s.root = &s;
    s.window.geometry = .{ .width = 800, .height = 560 };
    s.window.ack.state = c.XDG_TOPLEVEL_STATE_MAXIMIZED;
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    try expect(c.window_drag_restore_can(&s));
    s.pending_window.ack = .{ .serial = 1, .state = 0 };
    try expect(!c.window_drag_restore_can(&s));
    s.pending_window.ack = .{};
    try expect(c.window_drag_restore_start(&s, -400, 20, 50, 70));
    try expect(!s.maximized and s.drag_restore.pending and tree.node.x == -800);
    try expect(entries(&s).len == 1 and entries(&s)[0].restore_drag != 0 and entries(&s)[0].box.width == 400);
    const first = entries(&s)[0].serial;
    c.window_focus(&server, &s);
    try expect(entries(&s).len == 2 and entries(&s)[1].restore_drag == entries(&s)[0].restore_drag);
    const duplicate = entries(&s)[1].serial;
    c.window_drag_restore_update(&s, 100, 90);
    try expect(tree.node.x == -800 and entries(&s).len == 2);
    c.window_drag_restore_end(&s, false);
    try expect(s.drag_restore.pending and !s.drag_restore.held);
    try expect(c.window_take_configure(&s, first));
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    update.window.geometry = .{ .x = 3, .y = 4, .width = 380, .height = 280 };
    c.window_apply(&s, &update);
    var box = c.window_bounds(&s);
    try expect(box.x == -90 and box.y == 70 and box.width == 380 and !s.drag_restore.pending and s.restore.width == 0);
    // A later ordinary move wins over a previously queued activation reply.
    tree.node.x += 20;
    try expect(c.window_take_configure(&s, duplicate));
    update.window.ack = s.pending_window.ack;
    update.window.geometry.x += 2;
    c.window_apply(&s, &update);
    box = c.window_bounds(&s);
    try expect(box.x == -70 and box.y == 70);
}

test "manual tile restore cancel supersedes stale acknowledgments and returns to original output" {
    var server: c.struct_server = .{ .head_count = 2 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .width = 800, .height = 600 };
    server.heads[0].usable = .{ .width = 800, .height = 560 };
    server.heads[0].mode.identity = 11;
    server.heads[1].box = .{ .x = 800, .width = 640, .height = 480 };
    server.heads[1].mode.identity = 12;
    var tree: c.struct_rediwm_tree = .{};
    const role = h.entries[1].handle();
    const saved: c.struct_rediwm_snap = .{ .x = 100, .y = 80, .width = 300, .height = 240 };
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .base = role, .role = role, .top = h.entries[2].handle(), .map_id = 1, .phase = c.ACKED, .tile = 1, .restore = saved };
    s.root = &s;
    s.window.geometry = .{ .width = 400, .height = 560 };
    const tiled = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT | c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
    s.window.ack.tiled_edges = tiled;
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    s.fullscreen = true;
    try expect(!c.window_drag_restore_can(&s));
    s.fullscreen = false;
    server.locker = @ptrCast(&tree);
    try expect(!c.window_drag_restore_start(&s, 200, 10, 220, 30));
    server.locker = null;
    s.automatic_box = .{ .width = 400, .height = 560 };
    try expect(!c.window_drag_restore_can(&s));
    s.automatic_box = .{};
    try expect(c.window_drag_restore_start(&s, 200, 10, 240, 50));
    const stale = entries(&s)[0].serial;
    // The next motion while the session is locked must cancel, not update
    // the pending anchor; the real seat reset uses the same cancel path.
    server.locker = @ptrCast(&tree);
    c.window_drag_restore_update(&s, 260, 70);
    server.locker = null;
    try expect(s.tile == 1 and !s.drag_restore.pending and std.meta.eql(s.restore, saved));
    const cancel = entries(&s)[1].serial;
    try expect(c.window_take_configure(&s, stale));
    var update: c.struct_update = .{ .window = s.pending_window, .image = @ptrCast(&tree) };
    update.window.geometry = .{ .width = 300, .height = 240 };
    c.window_apply(&s, &update);
    try expect(tree.node.x == 0 and tree.node.y == 0 and s.tile == 1);
    try expect(c.window_take_configure(&s, cancel));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 400, .height = 560 };
    c.window_apply(&s, &update);
    s.pending_window.ack = .{};
    try expect(s.window.ack.tiled_edges == tiled and c.window_drag_restore_can(&s));

    try expect(c.window_drag_restore_start(&s, 200, 10, 850, 70));
    try expect(c.window_take_configure(&s, entries(&s)[0].serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 300, .height = 240 };
    c.window_apply(&s, &update);
    try expect(tree.node.x == 700 and tree.node.y == 60);
    c.window_drag_restore_update(&s, 1000, 90);
    try expect(tree.node.x == 850 and tree.node.y == 80);
    s.visual.primary = 1;
    c.window_drag_restore_end(&s, true);
    try expect(entries(&s)[0].box.x == 0 and entries(&s)[0].box.width == 400 and s.tile == 1);
    try expect(c.window_take_configure(&s, entries(&s)[0].serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 400, .height = 560 };
    c.window_apply(&s, &update);
    try expect(tree.node.x == 0 and tree.node.y == 0 and std.meta.eql(s.restore, saved));

    // A client request for a new cover supersedes the held restore.
    s.pending_window.ack = .{};
    s.visual.primary = 0;
    try expect(c.window_drag_restore_start(&s, 200, 10, 300, 90));
    const superseded = entries(&s)[0].serial;
    h.entries[2].data = &s;
    defer h.entries[2].data = null;
    c.window_requests.set_maximized.?(null, s.top);
    try expect(s.maximized and !s.drag_restore.pending and !s.drag_restore.held and std.meta.eql(s.restore, saved));
    const cover = entries(&s)[1].serial;
    try expect(c.window_take_configure(&s, superseded));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 300, .height = 240 };
    c.window_apply(&s, &update);
    try expect(tree.node.x == 0 and tree.node.y == 0);
    try expect(c.window_take_configure(&s, cover));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 800, .height = 560 };
    c.window_apply(&s, &update);
    try expect(s.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED and tree.node.x == 0 and tree.node.y == 0);
}

test "move seam holds origin snap through resistance and validates topology at actual drop" {
    const Policy = struct {
        var enabled = true;
        fn snap(_: ?*anyopaque) callconv(.c) bool {
            return enabled;
        }
        fn gap(_: ?*anyopaque) callconv(.c) u32 {
            return 8;
        }
    };
    var host: c.struct_desktop_host = .{ .snap_to_edges = Policy.snap, .window_gap = Policy.gap };
    var server: c.struct_server = .{ .head_count = 2, .desktop_input = &host };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .x = -800, .width = 800, .height = 600 };
    server.heads[0].usable = .{ .x = -800, .width = 800, .height = 552 };
    server.heads[0].mode.identity = 11;
    server.heads[1].index = 1;
    server.heads[1].box = .{ .width = 640, .height = 480 };
    server.heads[1].usable = .{ .y = 20, .width = 640, .height = 420 };
    server.heads[1].mode.identity = 12;
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = -500;
    tree.node.y = 40;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    defer _ = c.pixman_image_unref(image);
    var buffer: c.struct_rediwm_buffer = .{ .image = image };
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{
        .server = &server,
        .tree = &tree,
        .base = role,
        .role = role,
        .top = h.entries[2].handle(),
        .map_id = 1,
        .phase = c.ACKED,
    };
    s.root = &s;
    s.visual.buffer = &buffer;
    s.visual.primary = 0; // most of the floating window is still on head 0
    s.window.geometry = .{ .width = 900, .height = 400 };
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    const before = c.window_bounds(&s);
    var lease: c.struct_move_seam_state = .{};
    var x: f64 = undefined;
    var y: f64 = undefined;
    var preview: c.struct_edge_snap = .{};
    c.window_move_seam(&s, &lease, -30, 250, &x, &y);
    try expect(lease.side == 0 and x == -30);
    // A crossing beyond the strip remains free.
    c.window_move_seam(&s, &lease, 20, 250, &x, &y);
    try expect(lease.side == 0 and x == 20 and !c.window_edge_target_move(&s, 20, 250, &lease, &preview));
    // A fast device may skip the 2px origin zone yet cross inside the strip.
    lease = .{};
    c.window_move_seam(&s, &lease, -30, 250, &x, &y);
    c.window_move_seam(&s, &lease, 3, 250, &x, &y);
    try expect(lease.side != 0 and x == -1.0 / 256.0);
    // Reapproach from the origin and hold across the internal seam.
    lease = .{};
    c.window_move_seam(&s, &lease, -30, 250, &x, &y);
    c.window_move_seam(&s, &lease, -1, 250, &x, &y);
    try expect(lease.side != 0 and x == -1);
    try expect(c.window_edge_target_move(&s, -1, 250, &lease, &preview));
    try expect(preview.output_id == 11 and preview.kind == 3 and preview.box.x == -396);
    const first = preview;
    c.window_move_seam(&s, &lease, 5, 250, &x, &y);
    try expect(x == -1.0 / 256.0 and y == 250);
    try expect(c.window_edge_target_move(&s, 5, 250, &lease, &preview) and std.meta.eql(first, preview));
    server.capture_layout_revision += 1;
    try expect(!c.window_edge_drop_move(&s, 5, 250, &lease, &preview, &before));
    try expect(s.tile == 0 and s.serials.size == 0);
    server.capture_layout_revision -= 1;
    // Continuing beyond the strip resumes the actual pointer coordinate.
    c.window_move_seam(&s, &lease, 13, 250, &x, &y);
    try expect(lease.side == 0 and x == 13 and !c.window_edge_target_move(&s, 13, 250, &lease, &preview));
    // Fresh valid preview, release while the hardware point is on neighbor.
    lease = .{};
    c.window_move_seam(&s, &lease, -30, 250, &x, &y);
    c.window_move_seam(&s, &lease, -1, 250, &x, &y);
    c.window_move_seam(&s, &lease, 7, 250, &x, &y);
    try expect(c.window_edge_target_move(&s, 7, 250, &lease, &preview));
    try expect(c.window_edge_drop_move(&s, 7, 250, &lease, &preview, &before));
    try expect(s.tile == 2 and s.manual_snap_output == 11 and std.meta.eql(s.restore, before));
    try expect(entries(&s).len == 1 and std.meta.eql(entries(&s)[0].box, preview.box));
}

test "edge drop pins the pointer output across delayed configure and preserves floating restore" {
    const Policy = struct {
        var enabled = true;
        fn snap(_: ?*anyopaque) callconv(.c) bool {
            return enabled;
        }
        fn gap(_: ?*anyopaque) callconv(.c) u32 {
            return 8;
        }
    };
    var host: c.struct_desktop_host = .{ .snap_to_edges = Policy.snap, .window_gap = Policy.gap };
    var server: c.struct_server = .{ .head_count = 2, .desktop_input = &host };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .x = -800, .width = 800, .height = 600 };
    server.heads[0].usable = .{ .x = -800, .width = 800, .height = 552 };
    server.heads[0].mode.identity = 11;
    server.heads[1].index = 1;
    server.heads[1].box = .{ .width = 640, .height = 480 };
    server.heads[1].usable = .{ .y = 20, .width = 640, .height = 420 };
    server.heads[1].mode.identity = 12;
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = -500;
    tree.node.y = 40;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    defer _ = c.pixman_image_unref(image);
    var buffer: c.struct_rediwm_buffer = .{ .image = image };
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{
        .server = &server,
        .tree = &tree,
        .base = role,
        .role = role,
        .top = h.entries[2].handle(),
        .map_id = 1,
        .phase = c.ACKED,
    };
    s.root = &s;
    s.visual.buffer = &buffer;
    s.visual.primary = 0; // most of the floating window is still on head 0
    s.window.geometry = .{ .width = 900, .height = 400 };
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    const before = c.window_bounds(&s);
    // A completed resize may retain its anchor edges in the applied ack.
    s.window.ack.edges = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    var target: c.struct_edge_snap = .{};
    try expect(!c.window_edge_target(&s, 0.25, 250, &target)); // internal seam
    try expect(c.window_edge_target(&s, 639.75, 250, &target));
    try expect(target.output_id == 12 and target.kind == 3 and target.box.x == 324 and target.box.y == 28 and target.box.width == 308 and target.box.height == 404);
    try expect(s.serials.size == 0 and !s.maximized and s.tile == 0 and std.meta.eql(before, c.window_bounds(&s)));
    Policy.enabled = false;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    Policy.enabled = true;
    s.blocked = true; // an acquired commit has not passed its sample gate
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    s.blocked = false;
    server.automatic_layout = true;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    server.automatic_layout = false;
    server.locker = @ptrCast(&tree);
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    server.locker = null;
    s.owner = &s;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    s.owner = null;
    s.fullscreen = true;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    s.fullscreen = false;
    // Managed X11 windows can snap. An override-redirect surface has
    // no XDG toplevel and must reject even a matching preview.
    const top = s.top;
    s.top = null;
    s.xwayland = true;
    s.xwindow = @ptrCast(&s); // identity only
    s.x_unmanaged = true;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    s.x_unmanaged = false;
    s.xwindow = null;
    s.xwayland = false;
    s.top = top;
    s.window.limits.min_width = 400;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    s.window.limits.min_width = 0;
    s.window.limits.max_width = 18;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    s.window.limits.max_width = 0;
    // A floating move whose size changed after grab start cannot publish
    // stale restore bounds, even with an otherwise matching target.
    var wrong = before;
    wrong.width -= 1;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, &wrong));
    server.head_count = 1;
    try expect(!c.window_edge_drop(&s, 639.75, 250, &target, null));
    server.head_count = 2;
    try expect(c.window_edge_drop(&s, 639.75, 250, &target, null));
    try expect(s.tile == 2 and s.manual_snap_output == 12 and std.meta.eql(s.restore, before));
    try expect(entries(&s).len == 1 and std.meta.eql(entries(&s)[0].box, target.box) and std.meta.eql(before, c.window_bounds(&s)));
    // A mode reconfigure before the client replies must not choose the
    // current largest intersection (head 0), even if head order changed.
    c.window_configure(&s);
    try expect(entries(&s).len == 2 and std.meta.eql(entries(&s)[1].box, target.box));
    try expect(c.window_take_configure(&s, entries(&s)[1].serial));
    var update: c.struct_update = .{ .window = s.pending_window, .image = image };
    update.window.geometry = .{ .width = target.box.width, .height = target.box.height };
    c.window_apply(&s, &update);
    try expect(std.meta.eql(c.window_bounds(&s), target.box));
    s.pending_window.ack = .{};
    server.head_count = 0;
    c.window_configure(&s);
    try expect(s.manual_snap_output == 12 and s.serials.size == 0);
    // When an already accepted snap's head disappears, the existing fallback
    // policy can choose a remaining output, never a stale head slot.
    server.head_count = 1;
    c.window_configure(&s);
    try expect(s.manual_snap_output == 0 and entries(&s)[0].box.x == -396);
}

test "edge drop after acknowledged manual restore preserves selected output on cancel" {
    const Policy = struct {
        fn snap(_: ?*anyopaque) callconv(.c) bool {
            return true;
        }
    };
    var host: c.struct_desktop_host = .{ .snap_to_edges = Policy.snap };
    var server: c.struct_server = .{ .head_count = 2, .desktop_input = &host };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .x = -800, .width = 800, .height = 600 };
    server.heads[0].mode.identity = 11;
    server.heads[1].box = .{ .width = 640, .height = 480 };
    server.heads[1].index = 1;
    server.heads[1].mode.identity = 12;
    const role = h.entries[1].handle();
    var tree: c.struct_rediwm_tree = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    defer _ = c.pixman_image_unref(image);
    var buffer: c.struct_rediwm_buffer = .{ .image = image };
    const before: c.struct_rediwm_snap = .{ .x = 40, .y = 50, .width = 300, .height = 220 };
    var s: c.struct_surface = .{ .server = &server, .tree = &tree, .base = role, .role = role, .top = h.entries[2].handle(), .map_id = 1, .phase = c.ACKED, .maximized = true, .restore = before, .manual_snap_output = 12 };
    s.root = &s;
    s.visual.buffer = &buffer;
    s.window.geometry = .{ .width = 640, .height = 480 };
    s.window.ack.state = c.XDG_TOPLEVEL_STATE_MAXIMIZED;
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    try expect(c.window_drag_restore_start(&s, 100, 20, -799, 250));
    try expect(s.manual_snap_output == 0 and s.drag_restore.original_snap_output == 12);
    var target: c.struct_edge_snap = .{};
    try expect(!c.window_edge_target(&s, -799, 250, &target)); // pending restore
    try expect(c.window_take_configure(&s, entries(&s)[0].serial));
    var update: c.struct_update = .{ .window = s.pending_window, .image = image };
    update.window.geometry = .{ .width = 300, .height = 220 };
    c.window_apply(&s, &update);
    try expect(c.window_edge_target(&s, -799, 250, &target));
    try expect(target.output_id == 11 and target.kind == 2);
    // Cancel does not drop: the original fixed layout and original pin win.
    c.window_drag_restore_end(&s, true);
    try expect(s.maximized and s.manual_snap_output == 12 and entries(&s)[0].box.width == 640);
    try expect(!c.window_edge_drop(&s, -799, 250, &target, null));
    try expect(c.window_take_configure(&s, entries(&s)[0].serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 640, .height = 480 };
    c.window_apply(&s, &update);
    s.pending_window.ack = .{};

    // A second restored drag may actually drop on the other output after
    // the floating buffer is committed. A queued duplicate restore reply
    // must not displace that snap or consume the new restore geometry.
    try expect(c.window_drag_restore_start(&s, 100, 20, -799, 250));
    const floating_serial = entries(&s)[0].serial;
    c.window_focus(&server, &s);
    const duplicate = entries(&s)[1].serial;
    try expect(c.window_take_configure(&s, floating_serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = 300, .height = 220 };
    c.window_apply(&s, &update);
    try expect(c.window_edge_target(&s, -799, 250, &target));
    const floating = c.window_bounds(&s);
    c.window_drag_restore_end(&s, false);
    try expect(c.window_edge_drop(&s, -799, 250, &target, null));
    try expect(s.tile == 1 and s.manual_snap_output == 11 and std.meta.eql(s.restore, floating));
    try expect(c.window_take_configure(&s, duplicate));
    update.window.ack = s.pending_window.ack;
    c.window_apply(&s, &update);
    try expect(std.meta.eql(c.window_bounds(&s), floating) and s.manual_snap_output == 11);
    try expect(c.window_take_configure(&s, entries(&s)[0].serial));
    update.window.ack = s.pending_window.ack;
    update.window.geometry = .{ .width = target.box.width, .height = target.box.height };
    c.window_apply(&s, &update);
    try expect(std.meta.eql(c.window_bounds(&s), target.box) and std.meta.eql(s.restore, floating));
}

test "nested singleton edge snap has stable logical identity and preserves original floating geometry" {
    var backend: c.struct_native_output = .{};
    var server: c.struct_server = .{ .head_count = 1, .backend = &backend };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .width = 501, .height = 300 };
    server.heads[0].usable = .{ .y = 20, .width = 501, .height = 280 };
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = 400;
    tree.node.y = 30;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    defer _ = c.pixman_image_unref(image);
    var buffer: c.struct_rediwm_buffer = .{ .image = image };
    const role = h.entries[1].handle();
    var s: c.struct_surface = .{
        .server = &server,
        .tree = &tree,
        .base = role,
        .role = role,
        .top = h.entries[2].handle(),
        .map_id = 1,
        .phase = c.ACKED,
    };
    s.root = &s;
    s.visual.buffer = &buffer;
    s.window.geometry = .{ .width = 160, .height = 90 };
    c.wl_list_insert(&server.surfaces, &s.link);
    defer c.wl_array_release(&s.serials);
    var target: c.struct_edge_snap = .{};
    // A backend with no connector identity is not implicitly trusted.
    try expect(!c.window_edge_target(&s, 500, 0, &target));
    backend.single_nested_output = true;
    try expect(c.window_edge_target(&s, 250, 0, &target));
    try expect(target.kind == 1 and std.meta.eql(target.box, server.heads[0].usable));
    try expect(c.window_edge_target(&s, 500, 0, &target));
    try expect(target.output_id == std.math.maxInt(u32));
    try expect(target.box.x == 250 and target.box.y == 20 and target.box.width == 251 and target.box.height == 140);
    // No change to the real wl_output mode identity.
    try expect(server.heads[0].mode.identity == 0);
    const origin: c.struct_rediwm_snap = .{ .x = 48, .y = 40, .width = 160, .height = 90 };
    try expect(c.window_edge_drop(&s, 500, 0, &target, &origin));
    const quarter = entries(&s)[0];
    try expect(quarter.tiled_edges == (c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT));
    try expect(std.meta.eql(origin, s.restore) and s.manual_snap_output == target.output_id);
    c.window_configure(&s);
    try expect(std.meta.eql(entries(&s)[1].box, target.box));
}

test "native XDG show_window_menu passes requesting client, seat and exact surface-local anchor" {
    const Recorder = struct {
        var received: bool = false;
        fn show(surface: [*c]c.struct_surface, _: ?*c.struct_wl_client, binding: [*c]c.struct_wl_resource, serial: u32, x: i32, y: i32) callconv(.c) void {
            received = surface.*.map_id == 91 and binding == h.entries[2].handle() and serial == 1234 and x == -7 and y == 12;
        }
    };
    var server: c.struct_server = .{ .show_window_menu = Recorder.show };
    var surface: c.struct_surface = .{ .server = &server, .map_id = 91 };
    h.entries[1].data = &surface;
    defer h.entries[1] = .{};
    Recorder.received = false;
    c.window_requests.show_window_menu.?(null, h.entries[1].handle(), h.entries[2].handle(), 1234, -7, 12);
    try expect(Recorder.received);
    server.show_window_menu = null;
    Recorder.received = false;
    c.window_requests.show_window_menu.?(null, h.entries[1].handle(), h.entries[2].handle(), 1234, -7, 12);
    try expect(!Recorder.received);
}

test "paired half intent retains tiled flags, outer anchors, restore and settled reconfiguration" {
    const Host = struct {
        fn gap(_: ?*anyopaque) callconv(.c) u32 {
            return 8;
        }
    };
    var host: c.struct_desktop_host = .{ .window_gap = Host.gap };
    var server: c.struct_server = .{ .head_count = 1, .desktop_input = &host };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].mode.identity = 17;
    server.heads[0].box = .{ .width = 800, .height = 600 };
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
    defer _ = c.pixman_image_unref(image);
    var trees: [2]c.struct_rediwm_tree = @splat(.{});
    var buffers: [2]c.struct_rediwm_buffer = @splat(.{ .image = image });
    var windows: [2]c.struct_surface = @splat(.{});
    var halves: [2]c.struct_half_placement = @splat(.{});
    for (&windows, &trees, &buffers, 0..) |*s, *tree, *buffer, i| {
        s.* = .{
            .server = &server,
            .tree = tree,
            .base = h.entries[1 + 2 * i].handle(),
            .role = h.entries[1 + 2 * i].handle(),
            .top = h.entries[2 + 2 * i].handle(),
            .map_id = i + 1,
            .phase = c.ACKED,
            .tile = @intCast(i + 1),
            .restore = .{ .x = 40, .y = 50, .width = 300, .height = 220 },
        };
        s.root = s;
        s.visual.buffer = buffer;
        c.wl_list_insert(&server.surfaces, &s.link);
        c.window_configure(s);
        try expect(c.window_take_configure(s, entries(s)[0].serial));
        var update: c.struct_update = .{ .window = s.pending_window, .image = image };
        update.window.geometry = .{ .width = update.window.ack.box.width, .height = update.window.ack.box.height };
        c.window_apply(s, &update);
        s.pending_window.ack = .{};
        try expect(c.window_half_target(s, &halves[i], true));
    }
    defer for (&windows) |*s| c.wl_array_release(&s.serials);
    var left = halves[0].box;
    var right = halves[1].box;
    left.width += 70;
    right.x += 70;
    right.width -= 70;
    h.entries[4].version = c.XDG_TOPLEVEL_STATE_TILED_LEFT_SINCE_VERSION;
    h.watch_toplevel = windows[1].top;
    defer {
        h.watch_toplevel = null;
        h.entries[4] = .{};
    }
    try expect(c.window_half_resize(&windows[0], &halves[0], left, true));
    try expect(c.window_half_resize(&windows[1], &halves[1], right, true));
    try expect(entries(&windows[0])[0].tiled_edges != 0 and entries(&windows[1])[0].tiled_edges != 0);
    try expect(entries(&windows[0])[0].state == c.XDG_TOPLEVEL_STATE_RESIZING);
    try expect(std.mem.indexOfScalar(u32, h.toplevel_states[0..h.toplevel_state_count], c.XDG_TOPLEVEL_STATE_RESIZING) != null);
    try expect(std.mem.indexOfScalar(u32, h.toplevel_states[0..h.toplevel_state_count], c.XDG_TOPLEVEL_STATE_TILED_RIGHT) != null);
    // Preserve old pixels and origin until the respective client's commit.
    try expect(std.meta.eql(c.window_bounds(&windows[1]), halves[1].box));
    var desired: [2]c.struct_rediwm_snap = .{ left, right };
    for (&windows, &halves, &desired) |*s, *half, *box| {
        half.box = box.*;
        try expect(c.window_half_resize(s, half, box.*, false));
        try expect(c.window_take_configure(s, entries(s)[1].serial));
        var update: c.struct_update = .{ .window = s.pending_window, .image = image };
        update.window.geometry = .{ .width = box.width, .height = box.height };
        c.window_apply(s, &update);
        s.pending_window.ack = .{};
        try expect(std.meta.eql(c.window_bounds(s), box.*));
        try expect(c.window_half_target(s, half, true));
        update.window.ack = .{}; // A normal redraw after the acknowledged resize.
        c.window_apply(s, &update);
        try expect(c.window_half_target(s, half, true));
        c.window_configure(s);
        try expect(std.meta.eql(entries(s)[0].box, box.*) and s.restore.width == 300);
    }
    try expect(right.x - (left.x + left.width) == 8);
    // Output geometry changing invalidates the old grab's placement token.
    // A one-pixel change can leave one default half unchanged. The whole
    // output-area fingerprint must still retire BOTH custom intentions.
    server.heads[0].box.width += 1;
    try expect(!c.window_half_resize(&windows[0], &halves[0], left, false));
    c.window_configure(&windows[0]);
    try expect(windows[0].manual_half.output_id == 0);
}

test "fixed-size windows and saved choices float, tiles respect client limits" {
    const Choice = struct {
        fn saved(_: ?*anyopaque, id: [*c]const u8) callconv(.c) c_int {
            return if (id[0] == 'f') 1 else if (id[0] == 't') -1 else 0;
        }
        fn pattern(_: ?*anyopaque, id: [*c]const u8) callconv(.c) bool {
            return id[0] == 't';
        }
    };
    const host: c.struct_desktop_host = .{ .float_choice = Choice.saved, .float_app = Choice.pattern };
    var server: c.struct_server = .{ .head_count = 1, .desktop_input = &host, .workspace_enabled = true, .workspace_id = 1 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .width = 800, .height = 600 };
    var trees: [2]c.struct_rediwm_tree = @splat(.{});
    var windows: [2]c.struct_surface = @splat(.{});
    for (&windows, &trees, 0..) |*s, *tree, i| {
        s.* = .{ .server = &server, .tree = tree, .base = h.entries[1 + i * 2].handle(), .role = h.entries[1 + i * 2].handle(), .top = h.entries[2 + i * 2].handle(), .map_id = i + 1, .workspace_id = 1, .phase = c.ACKED };
        s.root = s;
        s.window.geometry = .{ .width = 320, .height = 240 };
        c.wl_list_insert(&server.surfaces, &s.link);
    }
    defer for (&windows) |*s| c.wl_array_release(&s.serials);
    defer c.desktop_layout_finish(&server);
    c.desktop_layout_set(&server, true);
    // A minimum over half the screen is met, and its neighbor gives way.
    windows[0].window.limits = .{ .min_width = 500 };
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 500 and windows[1].automatic_box.width == 276);
    try expect(entries(&windows[0])[0].box.width == 500);
    // Nor is any Wayland window made narrower than its controls.
    windows[0].window.limits = .{ .min_width = 690 };
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 784 and windows[1].automatic_box.width == 0);
    // A fixed-size window floats, also against an explicit choice.
    windows[0].window.limits = .{ .min_width = 320, .min_height = 240, .max_width = 320, .max_height = 240 };
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 0 and windows[1].automatic_box.width == 784);
    try expect(!c.window_toggle_floating(&windows[0]) and !windows[0].automatic_override);
    windows[0].window.limits = .{};
    // The saved choice counts below a rule and above the patterns.
    var floats = "floats".*;
    var tiles = "tiles".*;
    windows[0].app_id = &floats;
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 0);
    windows[0].window_rules = c.DESKTOP_RULE_TILE;
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 388);
    windows[0].window_rules = 0;
    windows[0].app_id = &tiles;
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 388);
    windows[0].app_id = null;
}

test "a divider drag resizes both tiles from the press, and cancel or a lost tile restores it" {
    const right = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    var server: c.struct_server = .{ .head_count = 1, .workspace_enabled = true, .workspace_id = 1 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.popups);
    server.heads[0].box = .{ .width = 800, .height = 600 };
    var trees: [2]c.struct_rediwm_tree = @splat(.{});
    var windows: [2]c.struct_surface = @splat(.{});
    for (&windows, &trees, 0..) |*s, *tree, i| {
        s.* = .{ .server = &server, .tree = tree, .base = h.entries[1 + i * 2].handle(), .role = h.entries[1 + i * 2].handle(), .top = h.entries[2 + i * 2].handle(), .map_id = i + 1, .workspace_id = 1, .phase = c.ACKED };
        s.root = s;
        s.window.geometry = .{ .width = 320, .height = 240 };
        c.wl_list_insert(&server.surfaces, &s.link);
    }
    defer for (&windows) |*s| c.wl_array_release(&s.serials);
    defer c.desktop_layout_finish(&server);
    try expect(!c.window_divider_begin(&windows[0], right));
    c.desktop_layout_set(&server, true);
    c.desktop_layout_sync(&server);
    const first = windows[0].automatic_box;
    try expect(first.width == 388);
    // No divider on that axis, so nothing is held.
    try expect(!c.window_divider_begin(&windows[0], c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM));
    try expect(c.window_divider_begin(&windows[0], right));
    try expect(c.window_divider_drag(&windows[0], 11, 0));
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, first) and entries(&windows[0]).len == 1);
    // Whole motion since the press, so steps do not add up. Both windows
    // are asked once per pass.
    try expect(c.window_divider_drag(&windows[0], 90, 0));
    try expect(c.window_divider_drag(&windows[0], 40, 0));
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 428 and windows[1].automatic_box.x == 444 and windows[1].automatic_box.width == 348);
    try expect(entries(&windows[0]).len == 2 and entries(&windows[1]).len == 2 and entries(&windows[1])[1].box.width == 348);
    c.window_divider_end(&server, true);
    c.desktop_layout_sync(&server);
    try expect(std.meta.eql(windows[0].automatic_box, first));
    try expect(!c.window_divider_drag(&windows[0], 40, 0));
    // A released drag stays, and stops at the neighbor's minimum.
    windows[1].window.limits.min_width = 300;
    try expect(c.window_divider_begin(&windows[0], right));
    try expect(c.window_divider_drag(&windows[0], 500, 0));
    c.window_divider_end(&server, false);
    c.desktop_layout_sync(&server);
    try expect(windows[0].automatic_box.width == 476 and windows[1].automatic_box.width == 300);
    // A tile that is covered meanwhile ends the drag.
    try expect(c.window_divider_begin(&windows[0], right));
    windows[0].maximized = true;
    try expect(!c.window_divider_drag(&windows[0], 60, 0));
    windows[0].maximized = false;
    c.window_divider_end(&server, true);
}
