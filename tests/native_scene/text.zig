const c = @import("native_scene");
const h = @import("protocols.zig");
const expect = @import("std").testing.expect;
var listener: *const c.struct_zwp_text_input_v3_listener = undefined;
var context: ?*anyopaque = null;
var proxies: usize = 0;
export fn wl_proxy_add_listener(_: ?*c.struct_wl_proxy, table: [*c]?*const fn () callconv(.c) void, data: ?*anyopaque) c_int {
    listener = @ptrCast(@alignCast(table));
    context = data;
    proxies += 1;
    return 0;
}
fn publish(_: [*c]c.struct_server) callconv(.c) bool {
    return true;
}

test "text relay follows client focus, gates parent replies and recreates proxies after lock" {
    h.globals = 0;
    h.events = @splat(0);
    proxies = 0;
    var server: c.struct_server = .{ .publish = publish };
    var seat: c.struct_seat = .{ .server = &server, .parent = @ptrCast(&server) };
    c.wl_list_init(&seat.text.inputs);
    const client: *c.struct_wl_client = @ptrCast(&seat);
    var surface: c.struct_surface = .{ .base = h.entries[4].handle() };
    surface.base.*.client = client;
    seat.focus = &surface;
    h.entries[1].data = &seat;
    c.text_bind_parent(&seat, @ptrCast(&seat), 1);
    h.bindings[0].?(client, &seat, 1, 2);
    h.entries[2].requests(c.struct_zwp_text_input_manager_v3_interface).get_text_input.?(client, h.entries[2].handle(), 3, h.entries[1].handle());
    const r = h.entries[3].handle();
    const requests = h.entries[3].requests(c.struct_zwp_text_input_v3_interface);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_ENTER] == 1);
    requests.enable.?(client, r);
    requests.set_surrounding_text.?(client, r, "abc", 2, 1);
    requests.set_surrounding_text.?(client, r, "bad", -1, 1);
    requests.set_cursor_rectangle.?(client, r, 4, 5, 1, 12);
    try expect(seat.text.active == null);
    requests.commit.?(client, r);
    try expect(seat.text.active != null and proxies == 1);
    listener.commit_string.?(context, null, "ignored");
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 0);
    listener.enter.?(context, null, null);
    listener.commit_string.?(context, null, "ok");
    listener.done.?(context, null, 1);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 1 and h.events[c.ZWP_TEXT_INPUT_V3_DONE] == 1);
    server.locker = @ptrCast(@alignCast(&server));
    c.text_sync(&seat);
    try expect(seat.text.active == null and h.events[c.ZWP_TEXT_INPUT_V3_LEAVE] == 1);
    server.locker = null;
    surface.base.*.client = null;
    c.text_sync(&seat);
    try expect(seat.text.active == null);
    surface.base.*.client = client;
    c.text_sync(&seat);
    try expect(proxies == 2 and seat.text.active != null);
    c.wl_resource_destroy(r);
    try expect(seat.text.active == null and c.wl_list_empty(&seat.text.inputs) != 0);
    c.text_finish(&seat);
    c.wl_resource_destroy(h.entries[2].handle());
    h.entries[1] = .{};
    h.entries[4] = .{};
}

test "direct IME replays real requests and rejects stale focus, locked and sensitive fields" {
    h.globals = 0;
    h.events = @splat(0);
    h.method_events = @splat(0);
    h.grab_events = @splat(0);
    var server: c.struct_server = .{ .publish = publish };
    var seat: c.struct_seat = .{ .server = &server, .active = true, .keymap = -1 };
    c.wl_list_init(&seat.text.inputs);
    const app_client: *c.struct_wl_client = @ptrCast(&seat);
    const ime_client: *c.struct_wl_client = @ptrCast(&server);
    var surface: c.struct_surface = .{ .base = h.entries[4].handle() };
    surface.base.*.client = app_client;
    seat.focus = &surface;
    h.entries[1].data = &seat;
    try expect(c.text_init_direct(&seat));
    try expect(h.globals == 3);
    h.bindings[0].?(app_client, &seat, 1, 2);
    h.entries[2].requests(c.struct_zwp_text_input_manager_v3_interface).get_text_input.?(app_client, h.entries[2].handle(), 3, h.entries[1].handle());
    const input = h.entries[3].handle();
    const input_requests = h.entries[3].requests(c.struct_zwp_text_input_v3_interface);
    h.bindings[1].?(ime_client, &seat, 1, 5);
    h.entries[5].requests(c.struct_zwp_input_method_manager_v2_interface).get_input_method.?(ime_client, h.entries[5].handle(), h.entries[1].handle(), 6);
    const method = h.entries[6].handle();
    const method_requests = h.entries[6].requests(c.struct_zwp_input_method_v2_interface);
    try expect(seat.text.method != null and seat.text.active == null);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_ENTER] == 1);
    input_requests.enable.?(app_client, input);
    input_requests.set_surrounding_text.?(app_client, input, "aéz", 3, 3);
    input_requests.set_surrounding_text.?(app_client, input, "aéz", 2, 2); // invalid UTF-8 boundary
    input_requests.commit.?(app_client, input);
    try expect(seat.text.active != null);
    try expect(h.method_events[c.ZWP_INPUT_METHOD_V2_ACTIVATE] == 1);
    try expect(h.method_events[c.ZWP_INPUT_METHOD_V2_SURROUNDING_TEXT] == 1);
    try expect(h.method_events[c.ZWP_INPUT_METHOD_V2_DONE] == 1);
    method_requests.commit_string.?(ime_client, method, "拼");
    method_requests.set_preedit_string.?(ime_client, method, "字", 3, 3);
    method_requests.delete_surrounding_text.?(ime_client, method, 2, 0);
    method_requests.commit.?(ime_client, method, 0);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 0);
    method_requests.commit_string.?(ime_client, method, "拼");
    method_requests.set_preedit_string.?(ime_client, method, "字", 3, 3);
    method_requests.delete_surrounding_text.?(ime_client, method, 2, 0);
    method_requests.commit.?(ime_client, method, 1);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 1 and h.events[c.ZWP_TEXT_INPUT_V3_PREEDIT_STRING] == 1);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_DELETE_SURROUNDING_TEXT] == 1 and h.events[c.ZWP_TEXT_INPUT_V3_DONE] == 1);

    // The method's keyboard grab consumes only matching, active key events.
    method_requests.grab_keyboard.?(ime_client, method, 7);
    try expect(h.grab_events[c.ZWP_INPUT_METHOD_KEYBOARD_GRAB_V2_REPEAT_INFO] == 1);
    try expect(!seat.text.key_event.?(&seat, 100, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED));
    try expect(seat.text.key_event.?(&seat, 101, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    try expect(seat.text.key_event.?(&seat, 102, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED));
    try expect(h.grab_events[c.ZWP_INPUT_METHOD_KEYBOARD_GRAB_V2_KEY] == 2);
    try expect(seat.text.key_event.?(&seat, 103, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    server.locker = @ptrCast(@alignCast(&server));
    c.text_sync(&seat);
    try expect(seat.text.active == null and h.method_events[c.ZWP_INPUT_METHOD_V2_DEACTIVATE] == 1);
    try expect(h.grab_events[c.ZWP_INPUT_METHOD_KEYBOARD_GRAB_V2_KEY] == 4); // synthetic retirement release
    try expect(!seat.text.key_event.?(&seat, 104, 32, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    try expect(!seat.text.modifiers_event.?(&seat));
    method_requests.commit_string.?(ime_client, method, "stale");
    method_requests.commit.?(ime_client, method, 2);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 1);
    server.locker = null;
    c.text_sync(&seat);
    try expect(seat.text.active == null); // must re-enable after enter
    input_requests.enable.?(app_client, input);
    input_requests.set_content_type.?(app_client, input, c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_SENSITIVE_DATA, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_PASSWORD);
    input_requests.set_surrounding_text.?(app_client, input, "password", 8, 8);
    input_requests.commit.?(app_client, input);
    try expect(seat.text.active == null and h.method_events[c.ZWP_INPUT_METHOD_V2_SURROUNDING_TEXT] == 1);
    try expect(!seat.text.key_event.?(&seat, 105, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    input_requests.disable.?(app_client, input);
    input_requests.commit.?(app_client, input);
    input_requests.enable.?(app_client, input);
    input_requests.set_surrounding_text.?(app_client, input, "new", 3, 3);
    input_requests.commit.?(app_client, input);
    try expect(seat.text.active != null and h.method_events[c.ZWP_INPUT_METHOD_V2_ACTIVATE] == 2);
    method_requests.commit_string.?(ime_client, method, "old focus");
    method_requests.commit.?(ime_client, method, 1);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 1);
    method_requests.commit_string.?(ime_client, method, "new focus");
    method_requests.commit.?(ime_client, method, 3);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 2);
    // Teardown cannot keep a method or grab pointer alive.
    method_requests.destroy.?(ime_client, method);
    try expect(seat.text.method == null and seat.text.active == null);
    input_requests.destroy.?(app_client, input);
    try expect(c.wl_list_empty(&seat.text.inputs) != 0);
    c.text_finish(&seat);
    c.wl_resource_destroy(h.entries[5].handle());
    c.wl_resource_destroy(h.entries[2].handle());
    h.entries[1] = .{};
    h.entries[4] = .{};
}

test "direct IME newest enabled field wins and sensitive newest never falls back" {
    h.globals = 0;
    h.events = @splat(0);
    h.method_events = @splat(0);
    var server: c.struct_server = .{ .publish = publish };
    var seat: c.struct_seat = .{ .server = &server, .active = true };
    c.wl_list_init(&seat.text.inputs);
    const client: *c.struct_wl_client = @ptrCast(&seat);
    const ime: *c.struct_wl_client = @ptrCast(&server);
    var surface: c.struct_surface = .{ .base = h.entries[4].handle() };
    surface.base.*.client = client;
    h.entries[1].data = &seat;
    seat.focus = &surface;
    try expect(c.text_init_direct(&seat));
    h.bindings[0].?(client, &seat, 1, 2);
    const get = h.entries[2].requests(c.struct_zwp_text_input_manager_v3_interface).get_text_input.?;
    get(client, h.entries[2].handle(), 3, h.entries[1].handle());
    get(client, h.entries[2].handle(), 7, h.entries[1].handle());
    const first = h.entries[3].handle();
    const second = h.entries[7].handle();
    const input_requests = h.entries[3].requests(c.struct_zwp_text_input_v3_interface);
    h.bindings[1].?(ime, &seat, 1, 5);
    h.entries[5].requests(c.struct_zwp_input_method_manager_v2_interface).get_input_method.?(ime, h.entries[5].handle(), h.entries[1].handle(), 6);
    const method = h.entries[6].handle();
    const method_requests = h.entries[6].requests(c.struct_zwp_input_method_v2_interface);
    // Enable the later-created object first. Activation, not allocation order,
    // determines the current field.
    input_requests.enable.?(client, second);
    input_requests.set_surrounding_text.?(client, second, "previous", 8, 8);
    input_requests.commit.?(client, second);
    try expect(@as(?*anyopaque, @ptrCast(seat.text.active)) == h.entries[7].data);
    input_requests.enable.?(client, first);
    input_requests.set_content_type.?(client, first, c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_HIDDEN_TEXT, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_PIN);
    input_requests.set_surrounding_text.?(client, first, "1234", 4, 4);
    input_requests.commit.?(client, first);
    try expect(seat.text.active == null);
    try expect(h.method_events[c.ZWP_INPUT_METHOD_V2_SURROUNDING_TEXT] == 1);
    method_requests.commit_string.?(ime, method, "must not reach either field");
    method_requests.commit.?(ime, method, 2);
    try expect(h.events[c.ZWP_TEXT_INPUT_V3_COMMIT_STRING] == 0);
    // An explicit new enable can reselect the previous non-sensitive field.
    input_requests.enable.?(client, second);
    input_requests.commit.?(client, second);
    try expect(@as(?*anyopaque, @ptrCast(seat.text.active)) == h.entries[7].data);
    // A focus leave clears both enable generations and retained surrounding.
    seat.focus = null;
    c.text_sync(&seat);
    seat.focus = &surface;
    c.text_sync(&seat);
    try expect(seat.text.active == null);
    method_requests.destroy.?(ime, method);
    input_requests.destroy.?(client, first);
    input_requests.destroy.?(client, second);
    c.text_finish(&seat);
    c.wl_resource_destroy(h.entries[5].handle());
    c.wl_resource_destroy(h.entries[2].handle());
    h.entries[1] = .{};
    h.entries[4] = .{};
}

extern "c" fn mkstemp([*:0]u8) c_int;
fn mapFile(text: []const u8) !c_int {
    const std = @import("std");
    var name = "/tmp/rediwm-native-ime-map-XXXXXX".*;
    const fd = mkstemp(&name);
    if (fd < 0) return error.TempFile;
    _ = std.c.unlink(&name);
    errdefer _ = std.c.close(fd);
    if (std.c.write(fd, text.ptr, text.len) != @as(isize, @intCast(text.len))) return error.ShortWrite;
    return fd;
}

test "direct IME virtual keyboard accepts only owner and physical map, never leaks to lock or new focus" {
    const std = @import("std");
    h.globals = 0;
    h.events = @splat(0);
    h.method_events = @splat(0);
    h.grab_events = @splat(0);
    h.keyboard_events = @splat(0);
    h.errors = 0;
    const map = "physical-xkb-map\x00";
    const physical = try mapFile(map);
    defer _ = std.c.close(physical);
    var server: c.struct_server = .{ .publish = publish };
    var seat: c.struct_seat = .{ .server = &server, .active = true, .keymap = physical, .size = map.len, .format = c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 };
    c.wl_list_init(&seat.text.inputs);
    c.wl_list_init(&seat.keyboards);
    const app: *c.struct_wl_client = @ptrCast(&seat);
    const ime: *c.struct_wl_client = @ptrCast(&server);
    var surface: c.struct_surface = .{ .base = h.entries[4].handle() };
    surface.base.*.client = app;
    seat.focus = &surface;
    h.entries[1].data = &seat;
    h.entries[10].resource.client = app;
    c.wl_list_insert(&seat.keyboards, &h.entries[10].resource.link);
    try expect(c.text_init_direct(&seat));
    h.bindings[0].?(app, &seat, 1, 2);
    h.entries[2].requests(c.struct_zwp_text_input_manager_v3_interface).get_text_input.?(app, h.entries[2].handle(), 3, h.entries[1].handle());
    const input = h.entries[3].handle();
    const ir = h.entries[3].requests(c.struct_zwp_text_input_v3_interface);
    h.bindings[1].?(ime, &seat, 1, 5);
    h.entries[5].requests(c.struct_zwp_input_method_manager_v2_interface).get_input_method.?(ime, h.entries[5].handle(), h.entries[1].handle(), 6);
    const method = h.entries[6].handle();
    const mr = h.entries[6].requests(c.struct_zwp_input_method_v2_interface);
    ir.enable.?(app, input);
    ir.commit.?(app, input);
    mr.grab_keyboard.?(ime, method, 7);
    try expect(h.grab_events[c.ZWP_INPUT_METHOD_KEYBOARD_GRAB_V2_KEYMAP] == 1);
    h.bindings[2].?(ime, &seat, 1, 8);
    const manager = h.entries[8].handle();
    const create = h.entries[8].requests(c.struct_zwp_virtual_keyboard_manager_v1_interface).create_virtual_keyboard.?;
    create(app, manager, h.entries[1].handle(), 9);
    try expect(h.errors == 1 and h.last_error == c.ZWP_VIRTUAL_KEYBOARD_MANAGER_V1_ERROR_UNAUTHORIZED);
    create(ime, manager, h.entries[1].handle(), 9);
    const keyboard = h.entries[9].handle();
    const kr = h.entries[9].requests(c.struct_zwp_virtual_keyboard_v1_interface);
    kr.key.?(ime, keyboard, 1, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(h.errors == 2 and h.last_error == c.ZWP_VIRTUAL_KEYBOARD_V1_ERROR_NO_KEYMAP);
    var other: [map.len]u8 = undefined;
    @memcpy(&other, map);
    other[0] = 'x';
    const wrong = try mapFile(&other);
    kr.keymap.?(ime, keyboard, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, wrong, map.len);
    kr.key.?(ime, keyboard, 2, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 0);
    const matching = std.c.dup(physical);
    if (matching < 0) return error.Dup;
    kr.keymap.?(ime, keyboard, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, matching, map.len);
    kr.modifiers.?(ime, keyboard, 1, 0, 0, 0);
    kr.key.?(ime, keyboard, 3, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    kr.key.?(ime, keyboard, 4, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 2);
    try expect(h.keyboard_events[c.WL_KEYBOARD_MODIFIERS] == 1);
    try expect(h.grab_events[c.ZWP_INPUT_METHOD_KEYBOARD_GRAB_V2_KEY] == 0);
    kr.key.?(ime, keyboard, 5, 31, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    // Focus moves: a previously held virtual key must not be released or
    // activated on a different surface (the old app received keyboard leave).
    seat.focus = null;
    c.text_sync(&seat);
    kr.key.?(ime, keyboard, 6, 31, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 3);
    seat.focus = &surface;
    c.text_sync(&seat);
    ir.enable.?(app, input);
    ir.commit.?(app, input);
    kr.key.?(ime, keyboard, 7, 32, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 4);
    server.locker = @ptrCast(@alignCast(&server));
    c.text_sync(&seat);
    kr.key.?(ime, keyboard, 8, 33, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    kr.modifiers.?(ime, keyboard, 1, 0, 0, 0);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 4);
    try expect(h.keyboard_events[c.WL_KEYBOARD_MODIFIERS] == 1);
    server.locker = null;
    c.text_sync(&seat);
    ir.enable.?(app, input);
    ir.commit.?(app, input);
    seat.text.keymap_event.?(&seat);
    kr.key.?(ime, keyboard, 9, 34, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 4); // physical map change invalidates old registration
    mr.destroy.?(ime, method);
    kr.key.?(ime, keyboard, 10, 34, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(h.keyboard_events[c.WL_KEYBOARD_KEY] == 4); // inert after method death
    kr.destroy.?(ime, keyboard);
    ir.destroy.?(app, input);
    c.text_finish(&seat);
    c.wl_resource_destroy(h.entries[8].handle());
    c.wl_resource_destroy(h.entries[5].handle());
    c.wl_resource_destroy(h.entries[2].handle());
    c.wl_list_remove(&h.entries[10].resource.link);
    h.entries[10] = .{};
    h.entries[1] = .{};
    h.entries[4] = .{};
}

test "direct IME candidate popup follows real scene geometry and retires on lock, role and owner loss" {
    h.globals = 0;
    h.errors = 0;
    h.events = @splat(0);
    h.method_events = @splat(0);
    h.grab_events = @splat(0);
    const scene = c.rediwm_scene_create(null, null) orelse return error.Scene;
    defer c.rediwm_scene_destroy(scene);
    var server: c.struct_server = .{ .publish = publish, .scene = scene, .head_count = 2 };
    server.heads[0].box = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    server.heads[0].usable = server.heads[0].box;
    server.heads[1].box = .{ .x = 800, .y = 0, .width = 640, .height = 600 };
    server.heads[1].usable = server.heads[1].box;
    var seat: c.struct_seat = .{ .server = &server, .active = true };
    server.seat = &seat;
    c.wl_list_init(&seat.text.inputs);
    const app: *c.struct_wl_client = @ptrCast(&seat);
    const ime: *c.struct_wl_client = @ptrCast(&server);
    var field: c.struct_surface = .{
        .server = &server,
        .base = h.entries[4].handle(),
        .client_width = 300,
        .client_height = 100,
    };
    field.base.*.client = app;
    field.root = &field;
    field.visual.box = .{ .x = 100, .y = 520, .width = 300, .height = 100 };
    field.visual.outputs = 1;
    seat.focus = &field;
    h.entries[1].data = &seat;
    try expect(c.text_init_direct(&seat));
    h.bindings[0].?(app, &seat, 1, 2);
    h.entries[2].requests(c.struct_zwp_text_input_manager_v3_interface).get_text_input.?(app, h.entries[2].handle(), 3, h.entries[1].handle());
    const input = h.entries[3].handle();
    const ir = h.entries[3].requests(c.struct_zwp_text_input_v3_interface);
    h.bindings[1].?(ime, &seat, 1, 5);
    h.entries[5].requests(c.struct_zwp_input_method_manager_v2_interface).get_input_method.?(ime, h.entries[5].handle(), h.entries[1].handle(), 6);
    const method = h.entries[6].handle();
    const mr = h.entries[6].requests(c.struct_zwp_input_method_v2_interface);
    ir.enable.?(app, input);
    ir.set_cursor_rectangle.?(app, input, 30, 60, 4, 16);
    ir.commit.?(app, input);
    var candidate: c.struct_surface = .{ .server = &server, .base = h.entries[11].handle() };
    candidate.base.*.client = ime;
    h.entries[11].data = &candidate;
    candidate.tree = c.rediwm_tree_create(&scene.*.tree) orelse return error.Tree;
    candidate.visual.buffer = c.rediwm_buffer_create_bound(candidate.tree, null, null) orelse return error.Buffer;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 220, 90, null, 0) orelse return error.Image;
    defer _ = c.pixman_image_unref(image);
    c.rediwm_buffer_set_image(candidate.visual.buffer, image);
    c.rediwm_buffer_set_dest_size(candidate.visual.buffer, 220, 90);
    mr.get_input_popup_surface.?(ime, method, 7, candidate.base);
    try expect(candidate.ime_role and candidate.ime_popup != null);
    try expect(server.ime_order.?(&server));
    try expect(candidate.ime_visible and candidate.tree.*.node.enabled);
    try expect(candidate.tree.*.node.x == 130 and candidate.tree.*.node.y == 490);
    try expect(h.grab_events[c.ZWP_INPUT_POPUP_SURFACE_V2_TEXT_INPUT_RECTANGLE] == 1);
    try expect(!server.ime_order.?(&server)); // unchanged caret is quiet
    field.visual.box = .{ .x = 780, .y = 130, .width = 300, .height = 100 };
    ir.set_cursor_rectangle.?(app, input, 80, 20, 4, 16);
    ir.commit.?(app, input);
    try expect(server.ime_order.?(&server));
    try expect(candidate.tree.*.node.x == 860 and candidate.tree.*.node.y == 166);
    try expect(candidate.ime_visible);
    // The popup role is exclusive, even for the same method.
    mr.get_input_popup_surface.?(ime, method, 9, candidate.base);
    try expect(h.errors == 1 and h.last_error == c.ZWP_INPUT_METHOD_V2_ERROR_ROLE);
    // Hide instead of spilling an oversized candidate across output edges.
    c.rediwm_buffer_set_dest_size(candidate.visual.buffer, 1000, 90);
    try expect(server.ime_order.?(&server));
    try expect(!candidate.ime_visible and !candidate.tree.*.node.enabled);
    c.rediwm_buffer_set_dest_size(candidate.visual.buffer, 220, 90);
    try expect(server.ime_order.?(&server));
    try expect(candidate.ime_visible);
    server.locker = @ptrCast(@alignCast(&server));
    c.text_sync(&seat);
    try expect(server.ime_order.?(&server));
    try expect(!candidate.ime_visible and !candidate.tree.*.node.enabled);
    server.locker = null;
    c.text_sync(&seat);
    _ = server.ime_order.?(&server);
    try expect(!candidate.ime_visible);
    ir.enable.?(app, input);
    ir.set_cursor_rectangle.?(app, input, 80, 20, 4, 16);
    ir.commit.?(app, input);
    try expect(server.ime_order.?(&server));
    try expect(candidate.ime_visible);
    // Surface destruction orphans the role; destroying the method afterward
    // cannot dereference the retired surface.
    candidate.ime_popup_gone.?(&candidate);
    try expect(candidate.ime_popup == null and !candidate.ime_visible);
    mr.destroy.?(ime, method);
    try expect(seat.text.method == null and seat.text.active == null);
    ir.destroy.?(app, input);
    c.text_finish(&seat);
    try expect(server.ime_order == null);
    c.wl_resource_destroy(h.entries[5].handle());
    c.wl_resource_destroy(h.entries[2].handle());
    h.entries[1] = .{};
    h.entries[4] = .{};
    h.entries[11] = .{};
}

test "direct shell IME commits only to current epoch, candidate geometry and physical-key echoes stay scoped" {
    const std = @import("std");
    const Fixture = struct {
        field: c.struct_desktop_ime_field = .{ .token = 71, .panel = true, .caret = true, .x = 130, .y = 500, .width = 1, .height = 16 },
        enabled: bool = true,
        applies: usize = 0,
        clears: usize = 0,
        keys: usize = 0,
        last: [16]u8 = @splat(0),
        len: usize = 0,
        fn from(ctx: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn query(ctx: ?*anyopaque, field: [*c]c.struct_desktop_ime_field) callconv(.c) bool {
            const self = from(ctx);
            field.* = self.field;
            return self.enabled;
        }
        fn clear(ctx: ?*anyopaque, token: u64) callconv(.c) void {
            const self = from(ctx);
            self.clears += 1;
            if (self.field.token == token) self.field.interrupted = false;
        }
        fn apply(ctx: ?*anyopaque, token: u64, _: [*c]const u8, _: usize, _: i32, committed: [*c]const u8, len: usize) callconv(.c) void {
            const self = from(ctx);
            std.debug.assert(self.field.token == token);
            self.applies += 1;
            self.len = @min(len, self.last.len);
            @memcpy(self.last[0..self.len], committed[0..self.len]);
        }
        fn offer(_: ?*anyopaque, _: u64, code: u32) callconv(.c) bool {
            return code != 1;
        }
        fn key(ctx: ?*anyopaque, token: u64, code: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {
            const self = from(ctx);
            std.debug.assert(self.field.token == token and code == 30);
            self.keys += 1;
        }
    };
    h.globals = 0;
    h.errors = 0;
    h.events = @splat(0);
    h.method_events = @splat(0);
    h.grab_events = @splat(0);
    var fixture: Fixture = .{};
    const host: c.struct_desktop_host = .{ .context = &fixture, .ime_field = Fixture.query, .ime_clear = Fixture.clear, .ime_apply = Fixture.apply, .ime_offer = Fixture.offer, .ime_key = Fixture.key };
    const map = "physical-xkb-map\x00";
    const physical = try mapFile(map);
    defer _ = std.c.close(physical);
    const scene = c.rediwm_scene_create(null, null) orelse return error.Scene;
    defer c.rediwm_scene_destroy(scene);
    var server: c.struct_server = .{ .publish = publish, .scene = scene, .head_count = 1, .desktop_input = &host };
    server.heads[0].box = .{ .x = -800, .y = 30, .width = 800, .height = 600 };
    server.heads[0].usable = server.heads[0].box;
    var seat: c.struct_seat = .{ .server = &server, .active = true, .desktop_focus = true, .keymap = physical, .format = c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, .size = map.len };
    server.seat = &seat;
    c.wl_list_init(&seat.text.inputs);
    c.wl_list_init(&seat.keyboards);
    const ime: *c.struct_wl_client = @ptrCast(&server);
    h.entries[1].data = &seat;
    try expect(c.text_init_direct(&seat));
    h.bindings[1].?(ime, &seat, 1, 5);
    h.entries[5].requests(c.struct_zwp_input_method_manager_v2_interface).get_input_method.?(ime, h.entries[5].handle(), h.entries[1].handle(), 6);
    const method = h.entries[6].handle();
    const mr = h.entries[6].requests(c.struct_zwp_input_method_v2_interface);
    try expect(seat.text.active == null and seat.text.shell_token == 71 and h.method_events[c.ZWP_INPUT_METHOD_V2_ACTIVATE] == 1);
    try expect(h.method_events[c.ZWP_INPUT_METHOD_V2_SURROUNDING_TEXT] == 0);
    mr.commit_string.?(ime, method, "拼");
    mr.delete_surrounding_text.?(ime, method, 5, 5);
    mr.commit.?(ime, method, 1);
    try expect(fixture.applies == 1 and std.mem.eql(u8, fixture.last[0..fixture.len], "拼"));
    var candidate: c.struct_surface = .{ .server = &server, .base = h.entries[11].handle() };
    candidate.base.*.client = ime;
    h.entries[11].data = &candidate;
    candidate.tree = c.rediwm_tree_create(&scene.*.tree) orelse return error.Tree;
    candidate.visual.buffer = c.rediwm_buffer_create_bound(candidate.tree, null, null) orelse return error.Buffer;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 220, 90, null, 0) orelse return error.Image;
    defer _ = c.pixman_image_unref(image);
    c.rediwm_buffer_set_image(candidate.visual.buffer, image);
    c.rediwm_buffer_set_dest_size(candidate.visual.buffer, 220, 90);
    mr.get_input_popup_surface.?(ime, method, 10, candidate.base);
    try expect(server.ime_order.?(&server));
    try expect(candidate.ime_visible and candidate.tree.*.node.x == -670 and candidate.tree.*.node.y == 440);
    try expect(!server.ime_order.?(&server));
    fixture.field.panel = false;
    server.logical = .{ .x = -850, .y = 0, .width = 850, .height = 700 };
    fixture.field.y = 150;
    try expect(server.ime_order.?(&server));
    try expect(candidate.tree.*.node.x == -720 and candidate.tree.*.node.y == 166);
    mr.grab_keyboard.?(ime, method, 7);
    h.bindings[2].?(ime, &seat, 1, 8);
    const manager = h.entries[8].handle();
    h.entries[8].requests(c.struct_zwp_virtual_keyboard_manager_v1_interface).create_virtual_keyboard.?(ime, manager, h.entries[1].handle(), 9);
    const vk = h.entries[9].handle();
    const kr = h.entries[9].requests(c.struct_zwp_virtual_keyboard_v1_interface);
    const matching = std.c.dup(physical);
    if (matching < 0) return error.Dup;
    kr.keymap.?(ime, vk, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, matching, map.len);
    // A virtual press by itself cannot act on a shell field.
    kr.key.?(ime, vk, 1, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    kr.key.?(ime, vk, 2, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(fixture.keys == 0);
    try expect(!seat.text.key_event.?(&seat, 3, 1, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    try expect(seat.text.key_event.?(&seat, 4, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    kr.key.?(ime, vk, 5, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    kr.key.?(ime, vk, 6, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    kr.key.?(ime, vk, 7, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    kr.key.?(ime, vk, 8, 30, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try expect(fixture.keys == 1);
    fixture.field.token = 72;
    mr.commit_string.?(ime, method, "stale");
    mr.commit.?(ime, method, 1);
    try expect(fixture.applies == 1 and seat.text.shell_token == 72 and fixture.clears == 1);
    // The deactivate/activate pair advances the serial twice.
    mr.commit_string.?(ime, method, "新");
    mr.commit.?(ime, method, 3);
    try expect(fixture.applies == 2);
    kr.key.?(ime, vk, 9, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try expect(fixture.keys == 1);
    fixture.field.interrupted = true;
    mr.commit_string.?(ime, method, "stale");
    mr.commit.?(ime, method, 3);
    try expect(fixture.applies == 2 and !fixture.field.interrupted);
    server.locker = @ptrCast(@alignCast(&server));
    c.text_sync(&seat);
    try expect(seat.text.shell_token == 0 and !candidate.ime_visible);
    mr.commit_string.?(ime, method, "locked");
    mr.commit.?(ime, method, 6);
    try expect(fixture.applies == 2 and !seat.text.key_event.?(&seat, 10, 30, c.WL_KEYBOARD_KEY_STATE_PRESSED));
    kr.destroy.?(ime, vk);
    mr.destroy.?(ime, method);
    c.text_finish(&seat);
    c.wl_resource_destroy(h.entries[8].handle());
    c.wl_resource_destroy(h.entries[5].handle());
    h.entries[1] = .{};
    h.entries[11] = .{};
}
