//! Desktop snapshots and applied native scene geometry.

const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const Desktop = @import("native_ipc.zig");
const query = Desktop.query;
const barWidget = Desktop.barWidget;
const settingsState = Desktop.settingsState;
const matches = Desktop.matches;
const runtimeRenderer = Desktop.runtimeRenderer;

test "native read IPC scene snapshots follow head removal and fractional scale" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.surfaces);
    c.wl_list_init(&scene.transactions);
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    scene.head_count = 1;
    const head = &scene.heads[0];
    @memcpy(head.mode.name[0..4], "TEST");
    head.mode.scale = 150;
    head.mode.width = 1500;
    head.mode.height = 900;
    head.mode.refresh_mhz = 59940;
    head.box = .{ .x = -1200, .width = 1200, .height = 720 };
    const items = (try query(host, a, .outputs)).ok.outputs;
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectEqualStrings("TEST", items[0].name);
    try t.expect(items[0].is_focused and items[0].x == -1200 and items[0].scale == 1.25);
    try t.expect(items[0].buffer_width == 1500 and items[0].logical_width == 1200);
    host.bar.visible = true;
    host.bar.box = .{ .x = 10, .y = 680, .width = 800, .height = 40 };
    const detail = (try query(host, a, .{ .get_shell_state = .{} })).ok.shell_state;
    try t.expect(detail.taskbars.len == 1 and detail.taskbars[0].box.x == -1190);
    try t.expectEqualStrings("TEST", detail.taskbars[0].output);
    try t.expectEqualStrings("UnknownOutput: missing", (try query(host, a, .{ .get_shell_state = .{ .output = "missing" } })).err);
    scene.head_count = 0;
    try t.expectEqualStrings("NoOutput", (try query(host, a, .{ .get_shell_state = .{} })).err);
    try t.expect((try query(host, a, .outputs)).ok.outputs.len == 0);
    try t.expect((try query(host, a, .focused_window)).ok.focused_window == null);
    const slots = (try query(host, a, .workspaces)).ok.workspaces;
    try t.expect(slots.len == 1 and slots[0].output == null and !slots[0].is_visible);

    // A mapped X window on a hidden workspace. The opaque XWM marker
    // identifies the role only. There is no X server or peer PID.
    var resource: c.struct_wl_resource = undefined;
    var tree: c.struct_rediwm_tree = .{};
    var buffer: c.struct_rediwm_buffer = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 8, 8, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    buffer.image = image;
    var identity = "sample.app".*;
    var surface: c.struct_surface = .{
        .base = &resource,
        .xwayland = true,
        .xwindow = @ptrCast(&resource),
        .app_id = &identity,
        .map_id = 10,
        .server = scene,
        .workspace_id = 2,
        .tree = &tree,
    };
    surface.visual.buffer = &buffer;
    surface.window.geometry = .{ .width = 8, .height = 8 };
    tree.node.x = -12;
    buffer.src_box = .{ .x = 2, .y = 1, .width = 4, .height = 6 };
    buffer.dst_width = 8;
    buffer.dst_height = 8;
    buffer.transform = c.WL_OUTPUT_TRANSFORM_90;
    surface.committed_buffer_scale = 2;
    surface.pending_scale = 3;
    surface.pending_transform = c.WL_OUTPUT_TRANSFORM_180;
    surface.debug_configure_serial = 99;
    surface.debug_applied_ack_serial = 98;
    surface.pending_window.ack.serial = 99;
    surface.color = .{ .tagged = true, .transfer = c.TRANSFER_PQ, .wide = true };
    scene.workspace_enabled = true;
    c.wl_list_insert(&scene.surfaces, &surface.link);
    scene.focused_window = surface.map_id;
    const debug = (try query(host, a, .{ .get_window_debug = .{ .id = 10 } })).ok.window_debug;
    try t.expect(debug.client_box.x == -12 and debug.chrome_box.width == 8);
    try t.expect(debug.buffer_width == 8 and debug.buffer_height == 8 and debug.buffer_scale == 2);
    try t.expect(debug.source_box.x == 2 and debug.source_box.height == 6);
    try t.expectEqualStrings("90", debug.buffer_transform);
    try t.expect(debug.configure_serial == 99 and debug.ack_serial == 98 and debug.outputs.len == 0);
    try t.expectEqualStrings("st2084_pq", debug.surface_colors[0].transfer.?);
    try t.expectEqualStrings("bt2020", debug.surface_colors[0].primaries.?);
    try t.expectEqualStrings("UnknownWindow: 404", (try query(host, a, .{ .get_window_debug = .{ .id = 404 } })).err);
    surface.xwayland = false;
    surface.top = &resource;
    const settled: p.WaitCondition = .{ .window_geometry_settled = .{ .id = 10 } };
    try t.expect(!matches(host, settled)); // pending configure/ACK
    surface.pending_window.ack = .{};
    surface.debug_applied_ack_serial = 99;
    try t.expect(matches(host, settled));
    var update: c.struct_update = .{ .owner = &surface, .image = image, .width = 6, .height = 8 };
    update.window.geometry = surface.window.geometry;
    c.wl_list_insert(&scene.transactions, &update.queue);
    try t.expect(!matches(host, settled)); // actual queued size change
    update.width = buffer.dst_width;
    update.height = buffer.dst_height;
    try t.expect(matches(host, settled)); // unchanged-size content queue
    c.wl_list_remove(&update.queue);
    surface.drag_restore.pending = true;
    try t.expect(!matches(host, settled));
    surface.drag_restore.pending = false;
    surface.xwayland = true;
    surface.top = null;

    try t.expect((try query(host, a, .focused_window)).ok.focused_window == null);
    const wins = (try query(host, a, .windows)).ok.windows;
    try t.expectEqual(@as(usize, 1), wins.len);
    try t.expectEqualStrings("sample.app", wins[0].app_id.?);
    try t.expect(wins[0].workspace_id == 2 and wins[0].pid == null and !wins[0].is_focused);
    var seat: c.struct_seat = .{};
    scene.seat = &seat;
    try t.expect(matches(host, .{ .window_focused = .{} }));
    try t.expect(matches(host, .{ .window_mapped = .{ .app_id = "sample.app" } }));
    try t.expect(!matches(host, .{ .window_mapped = .{ .title = "different" } }));
    try t.expect(matches(host, .{ .window_mapped = .{ .id = 10, .title = "different" } }));
    try t.expect(!matches(host, .{ .window_closed = .{ .id = 10 } }));
    surface.root = &surface;
    seat.focus = &surface;
    try t.expect(!matches(host, .{ .window_focused = .{ .id = 10 } }));
    scene.workspace_id = 2;
    try t.expect(matches(host, .{ .window_focused = .{ .id = 10 } }));
    try t.expect((try query(host, a, .focused_window)).ok.focused_window.?.id == surface.map_id);
    // Unmap can precede focus bookkeeping.
    buffer.image = null;
    try t.expectEqualStrings("UnknownWindow: 10", (try query(host, a, .{ .get_window_debug = .{ .id = 10 } })).err);
    try t.expect(matches(host, .{ .window_closed = .{ .id = 10 } }));
    try t.expect(!matches(host, .{ .window_focused = .{ .id = 10 } }));
    try t.expect((try query(host, a, .windows)).ok.windows.len == 0);
    try t.expect((try query(host, a, .focused_window)).ok.focused_window == null);
}

test "native read IPC hit picks applied overlapping surfaces and logical output origin" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.stack);
    scene.head_count = 2;
    scene.heads[0].box = .{ .width = 800, .height = 600 };
    @memcpy(scene.heads[0].mode.name[0..1], "A");
    scene.heads[1].box = .{ .x = -900, .y = -100, .width = 800, .height = 600 };
    scene.heads[1].mode.scale = 150;
    @memcpy(scene.heads[1].mode.name[0..1], "B");
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    var marker: c.struct_wl_resource = undefined;
    var buffer: c.struct_rediwm_buffer = .{};
    const point: p.Request = .{ .hit_test = .{ .x = 110, .y = 110, .output = "B" } };
    var lower: c.struct_surface = .{ .server = scene, .top = &marker, .map_id = 10, .workspace_id = 1 };
    var upper: c.struct_surface = .{ .server = scene, .top = &marker, .map_id = 20, .workspace_id = 1 };
    const box: c.struct_rediwm_snap = .{ .x = -800, .y = 0, .width = 100, .height = 100 };
    for ([_]*c.struct_surface{ &lower, &upper }) |surface| {
        surface.root = surface;
        surface.visual = .{
            .surface = surface,
            .buffer = &buffer,
            .box = box,
            .outputs = 2,
            .item = .{ .width = 100, .height = 100 },
        };
        c.wl_list_insert(scene.stack.prev, &surface.visual.link);
    }
    var hit = (try query(host, a, point)).ok.hit_test;
    try t.expectEqual(@as(?u64, 20), hit.window_id);
    try t.expectEqualStrings("window", hit.target_type);
    try t.expect(hit.layout_x == -790 and hit.layout_y == 10 and hit.local_x == 10 and hit.local_y == 10);
    try t.expectEqualStrings("B", hit.output.?);
    var seat: c.struct_seat = .{ .inside = true, .x = c.wl_fixed_from_double(-790), .y = c.wl_fixed_from_double(10) };
    scene.seat = &seat;
    try t.expectEqualStrings("B", (try query(host, a, .{ .hit_test = .{ .x = 110, .y = 110 } })).ok.hit_test.output.?);
    // Exactly on the right edge is outside this half-open client box.
    try t.expectEqualStrings("none", (try query(host, a, .{ .hit_test = .{ .x = 200, .y = 110, .output = "B" } })).ok.hit_test.target_type);

    // The production scene picker declines noninteractive OSD leaves.
    var overlay: c.struct_scene_view = .{ .outputs = 2, .box = box };
    c.wl_list_insert(scene.stack.prev, &overlay.link);
    scene.osd_view = &overlay;
    try t.expectEqual(@as(?u64, 20), (try query(host, a, point)).ok.hit_test.window_id);
    // An unknown compositor-owned leaf must not expose the window behind it.
    scene.osd_view = null;
    try t.expectError(error.UnsupportedHitTarget, query(host, a, point));
    c.wl_list_remove(&overlay.link);
    // A hidden workspace no longer receives input, even if its old leaf
    // is present in the retained stack.
    scene.workspace_enabled = true;
    upper.workspace_id = 2;
    try t.expectEqual(@as(?u64, 10), (try query(host, a, point)).ok.hit_test.window_id);
    // The actual per-buffer region predicate declines the upper leaf.
    upper.workspace_id = 1;
    var reject_buffer: c.struct_rediwm_buffer = .{
        .point_accepts_input = struct {
            fn reject(_: [*c]c.struct_rediwm_buffer, _: [*c]f64, _: [*c]f64) callconv(.c) bool {
                return false;
            }
        }.reject,
    };
    upper.visual.buffer = &reject_buffer;
    try t.expectEqual(@as(?u64, 10), (try query(host, a, point)).ok.hit_test.window_id);
    // A genuine layer surface is separate from managed windows.
    upper.visual.buffer = &buffer;
    upper.top = null;
    var layer: c.struct_layer = .{};
    upper.layer = &layer;
    hit = (try query(host, a, point)).ok.hit_test;
    try t.expectEqualStrings("layer", hit.target_type);
    try t.expect(hit.window_id == null);
    const outside = (try query(host, a, .{ .hit_test = .{ .x = std.math.maxInt(i32), .y = 0, .output = "B" } })).ok.hit_test;
    try t.expectEqualStrings("none", outside.target_type);
    try t.expectEqualStrings("UnknownOutput: absent", (try query(host, a, .{ .hit_test = .{ .x = 0, .y = 0, .output = "absent" } })).err);
    var locker: c.struct_lock = .{};
    scene.locker = &locker;
    try t.expectError(error.SessionLocked, query(host, a, point));
}

test "native read IPC taskbar target uses actual input geometry without hover update" {
    const t = std.testing;
    const Bar = @import("taskbar/native.zig");
    const bar = try t.allocator.create(Bar);
    defer t.allocator.destroy(bar);
    bar.* = .{};
    bar.box = .{ .x = 20, .y = 500, .width = 700, .height = 40 };
    bar.clock_box = .{ .x = 600, .width = 80, .height = 40 };
    bar.battery_box = .{ .x = 540, .width = 40, .height = 40 };
    bar.hover = Bar.battery_id;
    bar.dirty = false;
    const targetAt = @import("taskbar/native_bar_input.zig").targetAt;
    try t.expectEqualStrings("clock", barWidget(targetAt(bar, 630, 520)));
    try t.expectEqualStrings("battery", barWidget(targetAt(bar, 570, 520)));
    try t.expectEqualStrings("none", barWidget(targetAt(bar, 630, 499)));
    try t.expectEqual(Bar.battery_id, bar.hover);
    try t.expect(!bar.dirty);
}

test "native read IPC Settings waits and shell state track actual mapped toplevel" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.surfaces);
    c.wl_list_init(&scene.transactions);
    scene.head_count = 1;
    @memcpy(scene.heads[0].mode.name[0..4], "TEST");
    scene.heads[0].box = .{ .x = -1200, .width = 1200, .height = 720 };
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    try t.expect(!matches(host, .control_center_opened));
    try t.expect(matches(host, .control_center_closed));
    try t.expect((try query(host, a, .{ .get_shell_state = .{} })).ok.shell_state.control_center == null);

    var resource: c.struct_wl_resource = undefined;
    var tree: c.struct_rediwm_tree = .{};
    var buffer: c.struct_rediwm_buffer = .{};
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 16, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    buffer.image = image;
    var identity = "rediwm-settings".*;
    var surface: c.struct_surface = .{
        .base = &resource,
        .top = &resource,
        .app_id = &identity,
        .map_id = 8,
        .server = scene,
        .tree = &tree,
        .debug_configure_serial = 7,
        .debug_applied_ack_serial = 7,
    };
    surface.visual.buffer = &buffer;
    surface.window.geometry = .{ .width = 960, .height = 672 };
    tree.node.x = -1000;
    tree.node.y = 16;
    c.wl_list_insert(&scene.surfaces, &surface.link);
    defer c.wl_list_remove(&surface.link);

    try t.expect(matches(host, .control_center_opened));
    try t.expect(!matches(host, .control_center_closed));
    // Set the theme input explicitly: a configured titlebar height changes
    // the body in logical pixels, not the outer box.
    const theme = @import("ui").theme;
    const saved_chrome_height = theme.global.chrome_height;
    defer theme.global.chrome_height = saved_chrome_height;
    for ([_]i32{ 32, 46, 64 }) |height| {
        theme.global.chrome_height = @floatFromInt(height);
        const state = (try query(host, a, .{ .get_shell_state = .{} })).ok.shell_state.control_center.?;
        try t.expectEqualStrings("open", state.state);
        try t.expectEqual(p.RectData{ .x = -1000, .y = 16 + height, .width = 960, .height = 672 - height }, state.box);
        try t.expect(state.is_settled);
    }
    surface.pending_window.ack.serial = 9;
    try t.expect(!settingsState(scene).?.is_settled);
    surface.pending_window.ack.serial = 0;
    surface.minimized = true;
    try t.expectEqualStrings("minimized", settingsState(scene).?.state);
    // A committed, mapped window with some other app ID is not Settings.
    var foreign = "not-settings".*;
    surface.app_id = &foreign;
    try t.expect(!matches(host, .control_center_opened));
    try t.expect(matches(host, .control_center_closed));
    surface.app_id = &identity;
    buffer.image = null;
    try t.expect(matches(host, .control_center_closed));
}

test "runtime renderer distinguishes actual graphics readiness from saved settings" {
    const t = std.testing;
    const gpu = runtimeRenderer("vulkan", true);
    try t.expectEqualStrings("vulkan", gpu.active);
    try t.expect(!gpu.fallback);
    const failed = runtimeRenderer("gles2", false);
    try t.expectEqualStrings("pixman", failed.active);
    try t.expect(failed.fallback);
    const software = runtimeRenderer("pixman", false);
    try t.expectEqualStrings("pixman", software.active);
    try t.expect(!software.fallback);
}

test "native read IPC theme reports the current applied tokens and refuses a partial look handoff" {
    const t = std.testing;
    const theme = @import("ui").theme;
    const previous = theme.global;
    defer theme.global = previous;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    host.preferences = .{ .arena = .init(a), .compositor = .{ .dark_mode = true } };
    defer host.preferences.?.deinit();
    // The native compositor actually renders these tokens; never substitute
    // a raw saved theme or undo the application's currently applied palette.
    theme.global.radius_lg = 7.25;
    theme.global.accent = .{ 0.2, 0.3, 0.4, 0.5 };
    const result = (try query(host, a, .get_theme)).ok.theme;
    try t.expect(result.dark_mode and result.path == null);
    for (result.tokens.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "radius_lg")) try t.expectEqual(@as(?f32, 7.25), entry.number);
        if (std.mem.eql(u8, entry.name, "accent")) try t.expectEqual(theme.global.accent, entry.color.?);
    }
    host.config_reload.look_stale = true;
    try t.expectError(error.Unavailable, query(host, a, .get_theme));
    scene.locker = &scene.guard;
    try t.expectError(error.SessionLocked, query(host, a, .get_theme));
}

test "native read IPC layers report committed logical bounds, namespace and lifecycle" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try a.create(c.struct_server);
    scene.* = std.mem.zeroes(c.struct_server);
    c.wl_list_init(&scene.surfaces);
    scene.head_count = 1;
    @memcpy(scene.heads[0].mode.name[0..5], "eDP-1");
    const host = try a.create(Host);
    host.* = .{ .io = t.io, .env = .empty, .socket = "fixture", .managed_seat = false, .server = scene };
    var namespace = "test-layer".*;
    var layer: c.struct_layer = .{
        .head = &scene.heads[0],
        .namespace_name = &namespace,
        .namespace_len = namespace.len,
        .initial_level = c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
        .pending = .{
            .level = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
            .keyboard = c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE,
            .request = .{ .zone = 99 },
        },
        .configured = .{ .x = 50, .y = 60, .width = 999, .height = 999 },
    };
    var tree: c.struct_rediwm_tree = .{};
    tree.node.x = -10;
    tree.node.y = 20;
    var buffer: c.struct_rediwm_buffer = .{ .dst_width = 60, .dst_height = 40 };
    var surface: c.struct_surface = .{ .server = scene, .tree = &tree, .layer = &layer };
    surface.visual.buffer = &buffer;
    c.wl_list_insert(&scene.surfaces, &surface.link);
    var rows = (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces;
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expectEqualStrings("test-layer", rows[0].namespace);
    try t.expectEqualStrings("bottom", rows[0].layer);
    try t.expect(!rows[0].mapped and rows[0].box.width == 0 and rows[0].exclusive_zone == 0);
    try t.expect(!rows[0].keyboard_interactive);

    // A committed scaled buffer, with a different still-pending request.
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 120, 80, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    buffer.image = image;
    tree.node.enabled = true;
    layer.current = .{ .initialized = true, .level = c.ZWLR_LAYER_SHELL_V1_LAYER_TOP, .request = .{ .zone = 40 } };
    rows = (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces;
    try t.expectEqualStrings("top", rows[0].layer);
    try t.expectEqualStrings("eDP-1", rows[0].output);
    try t.expect(rows[0].mapped and !rows[0].keyboard_interactive and rows[0].exclusive_zone == 40);
    try t.expectEqual(@as(i32, -10), rows[0].box.x);
    try t.expectEqual(@as(i32, 20), rows[0].box.y);
    try t.expectEqual(@as(i32, 60), rows[0].box.width);
    try t.expectEqual(@as(i32, 40), rows[0].box.height);
    layer.head = null;
    tree.node.enabled = false;
    rows = (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces;
    try t.expectEqualStrings("none", rows[0].output);
    try t.expect(!rows[0].mapped);
    scene.locker = &scene.guard;
    try t.expectError(error.SessionLocked, query(host, a, .get_layer_surfaces));
    scene.locker = null;
    c.wl_list_remove(&surface.link);
    try t.expectEqual(@as(usize, 0), (try query(host, a, .get_layer_surfaces)).ok.layer_surfaces.surfaces.len);
}
