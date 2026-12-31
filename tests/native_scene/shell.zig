// Replays the desktop adapter on the real scene graph: App steps, panel and
// menu, the lock prompt, stacking and window queries. The expected hash was
// recorded from the original desktop.c at 49a3a2cd. Two differences since:
// animations wait for a shown frame, and a hidden empty menu follows its box.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const Decoration = @import("battery_decoration");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const recorded: u64 = 17008208880763967297;

const calls = trace.Log(enum { start, stop, step, panel_step, paint, panel_paint, menu_paint, guard_paint, motion, panel_motion, visibility, foreign, arrange, image, repaint, terminate, security, timer, idle, remove, window, node, state });
const log = calls.log;

var server: Server = undefined;
var guard: c.struct_lock = undefined;
var surfaces: [4]Surface = undefined;
var images: [4]c.struct_rediwm_buffer = undefined;
var layer: c.struct_layer = undefined;
var word: u64 align(16) = 0;
// What the App answers next.
var panel: c.struct_panel_box = .{};
var delays: [2]c_int = .{ 0, 0 };
var dirty = false;
var bar_dirty = false;
var paint_fails = false;
var menu_open = false;
var selection_retired = false;
var retirement_calls: usize = 0;
var repick_during_repaint = false;
var last_timer_delay: c_int = 0;
var observed_site: u32 = 0;
var observed_detail: u32 = 0;
var observed_calls: usize = 0;
var panel_probe: bool = false;
// A controlled battery producer uses the exact native decoration policy in
// the real shell event-loop adapter; the production Bar has its own tests.
const BatteryFixture = struct {
    mode: ?Decoration.Mode = null,
    connected: bool = false,
    state_dirty: bool = false,
    now: i64 = 0,
    sweep: struct {
        active: bool = false,
        pub fn sampleChanged(self: *@This(), _: i64, _: f32) bool {
            return self.active;
        }
        pub fn settled(self: *const @This(), _: i64) bool {
            return !self.active;
        }
    } = .{},
    pub fn update(self: *@This(), previous: bool, next: bool, _: i64) void {
        self.sweep.active = next and !previous;
    }
    fn change(self: *@This(), connected: bool) void {
        self.state_dirty = self.connected != connected;
        if (self.state_dirty) Decoration.update(self.mode.?, self, self.connected, connected, self.now);
        self.connected = connected;
    }
};
var battery_fixture: BatteryFixture = .{};

const App = struct {
    fn start(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        log(.start, .{});
        return 0;
    }
    fn stop(_: ?*anyopaque) callconv(.c) void {
        // The selection callback still has a live desktop owner here.
        std.debug.assert(selection_retired);
        selection_retired = false;
        log(.stop, .{});
    }
    fn step(_: ?*anyopaque, width: c_int, height: c_int, wake: bool, delay: [*c]c_int) callconv(.c) bool {
        log(.step, .{ width, height, wake, delay.* });
        delay.* = delays[0];
        return dirty;
    }
    fn panelStep(_: ?*anyopaque, width: c_int, height: c_int, revision: u64, box: [*c]c.struct_panel_box, delay: [*c]c_int) callconv(.c) bool {
        log(.panel_step, .{ width, height, revision, delay.* });
        panel_probe = box.*.repaint_probe;
        box.* = panel;
        delay.* = delays[1];
        if (battery_fixture.mode) |mode| {
            const was_dirty = battery_fixture.state_dirty;
            battery_fixture.state_dirty = false;
            const result = Decoration.step(mode, &battery_fixture, battery_fixture.now, 0.01, delay);
            if (result.dirty and panel_probe) box.*.repaint_detail |= 1 << 16; // panel_battery_shimmer
            return was_dirty or result.dirty;
        }
        return bar_dirty;
    }
    fn paint(_: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        log(.paint, .{pixels[0]});
        return !paint_fails;
    }
    fn panelPaint(_: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        log(.panel_paint, .{pixels[0]});
        return !paint_fails;
    }
    fn menuPaint(_: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        log(.menu_paint, .{pixels[0]});
        return !paint_fails;
    }
    fn guardPaint(_: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int) callconv(.c) bool {
        log(.guard_paint, .{ pixels[0], width, height });
        return !paint_fails;
    }
    fn motion(_: ?*anyopaque, x: f64, y: f64, inside: bool) callconv(.c) void {
        log(.motion, .{ x, y, inside });
    }
    fn panelMotion(_: ?*anyopaque, x: f64, y: f64, inside: bool, changed: [*c]bool) callconv(.c) bool {
        log(.panel_motion, .{ x, y, inside, changed.* });
        changed.* = x > 20;
        return y > 20;
    }
    fn visibility(_: ?*anyopaque, visible: bool) callconv(.c) void {
        log(.visibility, .{visible});
    }
    fn menuOpen(_: ?*anyopaque) callconv(.c) bool {
        return menu_open;
    }
    fn retireClipboard(_: ?*anyopaque) callconv(.c) void {
        std.debug.assert(server.desktop_input != null);
        std.debug.assert(!selection_retired);
        selection_retired = true;
        retirement_calls += 1;
    }
    const host: c.struct_desktop_host = .{
        .clipboard_retire = retireClipboard,
        .xwayland_fd = -1,
        .start = start,
        .stop = stop,
        .step = step,
        .paint = paint,
        .panel_step = panelStep,
        .panel_paint = panelPaint,
        .menu_paint = menuPaint,
        .guard_paint = guardPaint,
        .motion = motion,
        .panel_motion = panelMotion,
        .panel_visibility = visibility,
        .menu_open = menuOpen,
    };
};

export fn foreign_sync(_: *Server) void {
    log(.foreign, .{});
}
export fn layer_arrange(_: *Server, force: bool) void {
    log(.arrange, .{ server.work_area.x, server.work_area.width, force });
}
var switcher_pixel: u32 = 0;
var hub_pixel: u32 = 0;
var physical_pixels: ?*u32 = null;
var physical_view: ?*c.struct_scene_view = null;
export fn replace_image(view: *c.struct_scene_view, image: ?*c.pixman_image_t) void {
    log(.image, .{ c.pixman_image_get_width(image), c.pixman_image_get_height(image), view.buffer.*.node.x });
    if (physical_pixels) |pixels| if (@intFromPtr(pixels) == @intFromPtr(c.pixman_image_get_data(image))) {
        physical_view = view;
        physical_pixels = null;
    };
    if (c.pixman_image_get_width(image) == 450 and c.pixman_image_get_height(image) == 450) hub_pixel = c.pixman_image_get_data(image)[0];
    if (c.pixman_image_get_width(image) == 256 and c.pixman_image_get_height(image) == 284) switcher_pixel = c.pixman_image_get_data(image)[0];
}
export fn repaint(s: *Server) void {
    if (s.causal_origin) |observe| {
        const site = s.causal_origin_site;
        const detail = s.causal_origin_detail;
        s.causal_origin_site = 0;
        s.causal_origin_detail = 0;
        if (s.publish != null and s.failed == 0) observe(s, site, detail);
    }
    log(.repaint, .{});
    if (repick_during_repaint) _ = c.desktop_panel_motion(s, 25, 25, true);
}
export fn wl_display_terminate(_: ?*c.struct_wl_display) void {
    log(.terminate, .{});
}
export fn security_init(_: *Server) bool {
    return true;
}
export fn security_finish(_: *Server) void {
    log(.security, .{});
}
export fn foreign_manager_init(_: *Server) bool {
    return true;
}
export fn workspace_manager_init(_: *Server) bool {
    return true;
}
export fn foreign_init(_: *Server) bool {
    return true;
}
export fn lock_init(_: *Server) bool {
    return true;
}
export fn capture_init(_: *Server) bool {
    return true;
}
// Newer than the recording, and only ever with the pending focus it logs.
export fn window_raise(surface: *Surface) void {
    std.debug.assert(surface.map_id != 0 and surface.server.*.pending_focus == surface.map_id);
}
export fn window_owner(surface: *Surface) *Surface {
    return if (surface.owner != null) surface.owner else surface;
}
// Other native window collaborators are normally linked from native_window
// and native_dialog. The isolated shell object also queries them for picking.
export fn window_visible(surface: ?*Surface) bool {
    const s = surface orelse return false;
    return !s.minimized and s.base != null and s.top != null and s.visual.buffer.*.image != null;
}
// The linked native_window names these for requests of clients and for popups,
// which no step here makes. Reaching one is a failure, not a no-op.
export fn window_parent(_: ?*c.struct_wl_client, _: ?*c.struct_wl_resource, _: ?*c.struct_wl_resource) void {
    @panic("the shell replay sets no parent");
}
export fn window_refresh(_: *Server) void {
    @panic("the shell replay changes no window state");
}
export fn popup_placement(_: *Surface) Box {
    @panic("the shell replay has no popup");
}
export fn popup_close_children(_: *Surface) void {
    @panic("the shell replay has no popup");
}
export fn scale_membership(_: ?*Surface, _: u32) void {
    @panic("the shell replay moves no surface between outputs");
}
// Every replayed owner follows the same acknowledged state, even when
// random stacking changes which one covers the primary panel.
fn setFullscreen(active: bool) void {
    for (&surfaces) |*surface| {
        surface.window.ack.state = if (active) c.XDG_TOPLEVEL_STATE_FULLSCREEN else 0;
    }
}

fn setOtherOutput(other: bool) void {
    for (&surfaces) |*surface| {
        surface.fullscreen_head = if (other) &server.heads[1] else null;
    }
}

// Independent shared-edge expectation for the real output_pixels path.
fn expectedPixels(head: *const c.struct_output_head, logical: Box) Box {
    const dx = @as(f64, @floatFromInt(head.pixels.width)) / @as(f64, @floatFromInt(head.box.width));
    const dy = @as(f64, @floatFromInt(head.pixels.height)) / @as(f64, @floatFromInt(head.box.height));
    const x = @as(f64, @floatFromInt(logical.x - head.box.x));
    const y = @as(f64, @floatFromInt(logical.y - head.box.y));
    var box = c.rediwm_edges_snap(.{ .x1 = x * dx, .y1 = y * dy, .x2 = (x + @as(f64, @floatFromInt(logical.width))) * dx, .y2 = (y + @as(f64, @floatFromInt(logical.height))) * dy });
    box.x += head.pixels.x;
    box.y += head.pixels.y;
    return box;
}
export fn wl_client_get_credentials(client: ?*const c.struct_wl_client, pid: *c.pid_t, _: ?*c.uid_t, _: ?*c.gid_t) void {
    pid.* = @intCast(@intFromPtr(client) >> 4);
}

const Source = struct { word: u64 = 0, data: ?*anyopaque = null };
var sources: [3]Source = undefined;
var timer: c.wl_event_loop_timer_func_t = null;
var worker: c.wl_event_loop_fd_func_t = null;
var idle: c.wl_event_loop_idle_func_t = null;
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return null;
}
export fn wl_event_loop_add_timer(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_timer_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    timer = callback;
    sources[0].data = data;
    return @ptrCast(&sources[0]);
}
export fn wl_event_loop_add_fd(_: ?*c.struct_wl_event_loop, _: c_int, _: u32, callback: c.wl_event_loop_fd_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    worker = callback;
    sources[1].data = data;
    return @ptrCast(&sources[1]);
}
export fn wl_event_loop_add_idle(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_idle_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.idle, .{});
    idle = callback;
    sources[2].data = data;
    return @ptrCast(&sources[2]);
}
export fn wl_event_source_timer_update(_: ?*c.struct_wl_event_source, delay: c_int) c_int {
    last_timer_delay = delay;
    log(.timer, .{delay});
    return 0;
}
export fn wl_event_source_remove(source: ?*c.struct_wl_event_source) c_int {
    const index = (@intFromPtr(source) - @intFromPtr(&sources)) / @sizeOf(Source);
    log(.remove, .{index});
    if (index == 2) idle = null;
    return 0;
}

fn publish(_: [*c]Server) callconv(.c) bool {
    return true;
}

fn setup() !void {
    try setupWithHost(&App.host);
}

fn setupWithHost(host: *const c.struct_desktop_host) !void {
    trace.reset();
    idle = null;
    server = .{ .publish = publish, .head_count = 1, .scene = c.rediwm_scene_create(null, null) };
    try expect(server.scene != null);
    server.heads[0].box = .{ .width = 32, .height = 24 };
    server.logical = .{ .width = 40, .height = 24 };
    c.wl_list_init(&server.surfaces);
    c.wl_list_init(&server.stack);
    layer = .{};
    for (&surfaces, &images, 0..) |*surface, *image, i| {
        surface.* = .{ .server = &server, .root = surface, .map_id = i + 1 };
        surface.tree = c.rediwm_tree_create(&server.scene.*.tree);
        surface.tree.*.node.data = surface;
        // The image is an identity token. Give window_bounds explicit
        // geometry so it never queries Pixman for the token's dimensions.
        surface.window.geometry = .{ .width = 1, .height = 1 };
        image.* = .{ .image = @ptrCast(&word) };
        surface.visual.buffer = image;
        surface.top = &trace.slots[i].resource;
        surface.base = surface.top;
        // The client's address stands for its process id.
        trace.slots[i].resource.client = @ptrFromInt((100 + i / 2) << 4);
        c.wl_list_insert(server.surfaces.prev, &surface.link);
    }
    surfaces[1].owner = &surfaces[0];
    surfaces[0].app_id = @constCast("editor");
    surfaces[2].app_id = @constCast("files");
    surfaces[2].title = @constCast("Home");
    try expect(c.desktop_configure(&server, null) and server.desktop == null);
    c.desktop_changed(&server);
    c.desktop_motion(&server, 1, 1, true);
    try expect(c.desktop_configure(&server, host));
}

fn record() void {
    // Bottom to top, compositor nodes and client trees alike.
    var link = server.scene.*.tree.children.next;
    while (link != &server.scene.*.tree.children) : (link = link.*.next) {
        const node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, link));
        const client: usize = for (&surfaces, 0..) |*surface, i| {
            if (node.data == @as(?*anyopaque, @ptrCast(surface))) break i;
        } else 9;
        log(.node, .{ client, node.type, node.enabled, node.x, node.y });
    }
    log(.state, .{ server.guard_view != null, server.failed, server.windows_revision, server.pending_focus, server.work_area.x, server.work_area.width });
}

fn queries(random: std.Random) void {
    var out: [4]c.struct_desktop_window = undefined;
    const capacity = random.uintLessThan(usize, 5);
    server.focused_window = random.uintLessThan(u64, 6);
    server.newest_window = random.int(u8);
    const count = c.desktop_windows(&server, &out, capacity);
    log(.window, .{ count, c.desktop_newest_window(&server) });
    for (out[0..@min(count, capacity)]) |window| {
        log(.window, .{ window.id, window.active, window.minimized, std.mem.span(window.title).len, std.mem.span(window.app_id).len });
    }
    const wanted = ([_][]const u8{ "files", "file", "", "editor" })[random.uintLessThan(usize, 4)];
    const pid: i32 = if (random.boolean()) 99 + random.uintLessThan(u31, 4) else 0;
    log(.window, .{c.desktop_window_appeared(&server, pid, wanted.ptr, wanted.len, random.uintLessThan(u64, 5))});
}

fn change(random: std.Random) void {
    const surface = &surfaces[random.uintLessThan(usize, surfaces.len)];
    switch (random.uintLessThan(u32, 16)) {
        0 => panel = .{
            .x = random.int(i4),
            .width = random.uintLessThan(u31, 3) * 16,
            .height = 6,
            .menu_y = 8,
            .menu_width = random.uintLessThan(u31, 2) * 8,
            .menu_height = 8,
            .work_x = random.int(u1),
            .work_width = 30,
            .work_height = 20,
        },
        1 => delays = .{ random.int(u2), random.int(u2) },
        2 => dirty = random.boolean(),
        3 => bar_dirty = random.boolean(),
        4 => paint_fails = random.uintLessThan(u32, 6) == 0,
        5 => menu_open = random.boolean(),
        6 => setFullscreen(random.boolean()),
        7 => setOtherOutput(random.uintLessThan(u32, 3) == 0),
        8, 9 => {
            guard = .{ .origin = if (random.uintLessThan(u32, 4) == 0) c.LOCK_CLIENT else c.LOCK_BUILTIN };
            server.locker = if (random.boolean()) &guard else null;
        },
        10 => {
            server.heads[0].box.x = random.int(u3);
            server.logical.x = random.int(i3);
        },
        11 => server.layer_count = random.int(u1),
        12 => c.rediwm_node_set_enabled(&surface.tree.*.node, random.boolean()),
        13 => c.rediwm_node_raise_to_top(&surface.tree.*.node),
        14 => switch (random.uintLessThan(u32, 6)) {
            0 => surface.drag_role = random.boolean(),
            1 => surface.layer = if (random.boolean()) &layer else null,
            2 => surface.x_unmanaged = random.boolean(),
            3 => surface.top = if (random.boolean()) surface.base else null,
            4 => surface.minimized = random.boolean(),
            else => surface.visual.buffer.*.image = if (random.boolean()) @ptrCast(&word) else null,
        },
        else => {
            server.publish = if (random.uintLessThan(u32, 4) == 0) null else publish;
            server.head_count = if (random.uintLessThan(u32, 6) == 0) 0 else 1;
            server.failed = 0;
        },
    }
}

fn advance(random: std.Random) void {
    switch (random.uintLessThan(u32, 16)) {
        0...6 => change(random),
        7 => _ = timer.?(sources[0].data),
        8 => _ = worker.?(0, 1, sources[1].data),
        9 => if (idle) |ready| {
            idle = null;
            ready(sources[2].data);
        },
        10 => c.desktop_motion(&server, @floatFromInt(random.int(u2)), 3, random.boolean()),
        11 => log(.state, .{c.desktop_panel_motion(&server, @floatFromInt(random.int(u6)), @floatFromInt(random.int(u6)), random.boolean())}),
        12 => c.desktop_windows_changed(&server),
        13 => c.desktop_guard_changed(&server),
        14 => queries(random),
        else => {
            log(.state, .{c.desktop_configure(&server, &App.host)});
        },
    }
    c.desktop_order(&server);
}

test "the desktop adapter replays the recorded steps, painting and stacking" {
    try setup();
    // A pinned secondary area, independent of the live head-count churn.
    server.heads[1].box = .{ .x = 640, .width = 32, .height = 24 };
    var prng = std.Random.DefaultPrng.init(541);
    for (0..60_000) |_| {
        advance(prng.random());
        record();
    }
    c.desktop_finish(&server);
    c.desktop_finish(&server);
    try expect(server.desktop == null and server.desktop_input == null);
    try expect(retirement_calls > 0 and !selection_retired);
    // Only the client trees remain in the scene.
    try expect(c.wl_list_length(&server.scene.*.tree.children) == surfaces.len);
    c.rediwm_node_destroy(&server.scene.*.tree.node);
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

test "trusted picker selects a visible stable window, never an obscured or stale source" {
    const Helper = struct {
        fn open(_: ?*anyopaque) callconv(.c) bool {
            return true;
        }
    };
    var host = App.host;
    host.capture_picker_open = Helper.open;
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    selection_retired = false;
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 24, .work_width = 32, .work_height = 18 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    server.capture_layout_revision = 5;
    for (surfaces[0..2]) |*surface| {
        surface.window.geometry = .{ .x = 4, .y = 5, .width = 16, .height = 12 };
        surface.visual.box = surface.window.geometry;
        surface.visual.surface = surface;
        surface.visual.outputs = 1;
        c.wl_list_insert(server.stack.prev, &surface.visual.link);
    }
    var selected: c.struct_desktop_capture_window = .{};
    try expect(c.desktop_capture_window_at(&server, 0, 5, 7, 7, &selected));
    try expect(selected.id == 2 and selected.width == 16 and selected.height == 12);
    try expect(!c.desktop_capture_window_at(&server, 0, 4, 7, 7, &selected));
    surfaces[1].minimized = true;
    try expect(!c.desktop_capture_window_at(&server, 0, 5, 7, 7, &selected));
    surfaces[1].visual.outputs = 0;
    try expect(c.desktop_capture_window_at(&server, 0, 5, 7, 7, &selected));
    try expect(selected.id == 1);
    var blocker: c.struct_scene_view = .{ .box = .{ .x = 5, .y = 6, .width = 8, .height = 8 }, .outputs = 1 };
    c.wl_list_insert(server.stack.prev, &blocker.link);
    try expect(!c.desktop_capture_window_at(&server, 0, 5, 7, 7, &selected));
    c.wl_list_remove(&blocker.link);
    guard = .{};
    server.locker = &guard;
    try expect(!c.desktop_capture_window_at(&server, 0, 5, 7, 7, &selected));
}

test "capture picker scene and pointer use the chosen output origin independently of taskbar" {
    const Helper = struct {
        var active = false;
        var x: f64 = 0;
        var y: f64 = 0;
        var inside = false;
        fn open(_: ?*anyopaque) callconv(.c) bool {
            return active;
        }
        fn head(_: ?*anyopaque) callconv(.c) u32 {
            return 1;
        }
        fn motion(_: ?*anyopaque, px: f64, py: f64, on_output: bool, changed: [*c]bool) callconv(.c) bool {
            x = px;
            y = py;
            inside = on_output;
            changed.* = false;
            return true;
        }
    };
    var host = App.host;
    host.capture_picker_open = Helper.open;
    host.capture_picker_head = Helper.head;
    host.panel_motion = Helper.motion;
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    selection_retired = false;
    menu_open = true;
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 24, .work_width = 32, .work_height = 18 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    server.head_count = 2;
    server.heads[1].global = @ptrCast(&word);
    server.heads[1].index = 1;
    server.heads[1].box = .{ .x = -50, .y = -20, .width = 50, .height = 40 };
    panel.menu_width = 50;
    panel.menu_height = 40;
    Helper.active = true;
    try expect(c.desktop_configure(&server, &host));
    c.desktop_order(&server);
    const menu_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, server.scene.*.tree.children.prev));
    try expect(menu_node.enabled and menu_node.x == -50 and menu_node.y == -20);
    try expect(c.desktop_panel_motion(&server, -40, -13, true));
    try expect(Helper.inside and Helper.x == 10 and Helper.y == 7);
    Helper.active = false;
    // A new notification could make menu_visible true before its pixels
    // replace the old capture selector. Retirement must hide the old node.
    menu_open = true;
    c.desktop_capture_picker_retire(&server);
    c.desktop_order(&server);
    try expect(!menu_node.enabled);
    try expect(c.desktop_configure(&server, &host));
    c.desktop_order(&server);
    try expect(menu_node.enabled);
    menu_open = false;
    c.desktop_order(&server);
    try expect(!menu_node.enabled);
    try expect(c.desktop_panel_motion(&server, 10, 7, true));
    try expect(Helper.x == 10 and Helper.y == 7);
}

test "repaint-induced pointer changes yield to input before the next shell dispatch" {
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    selection_retired = false;
    delays = .{ 50, 25 };
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 18, .work_width = 32, .work_height = 18 };
    try setup();
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    defer repick_during_repaint = false;

    // A button press queues the shell; the repaint's focus sync reports
    // a second change. Old code appended a fresh idle indefinitely.
    c.desktop_changed(&server);
    const ready = idle.?;
    idle = null;
    repick_during_repaint = true;
    ready(sources[2].data);
    try expect(idle == null);
    try std.testing.expectEqual(@as(c_int, 1), last_timer_delay);

    // The next real event-loop turn may now deliver the matching release.
    // The following dispatch consumes the retained damage without spinning.
    repick_during_repaint = false;
    bar_dirty = false;
    dirty = false;
    _ = timer.?(sources[0].data);
    try expect(idle == null);
    try std.testing.expectEqual(@as(c_int, 25), last_timer_delay);
}

test "private drag capability refuses unknown and ambiguous windows and retires its token" {
    const Helper = struct {
        fn measure(_: [*c]Server, _: bool, request_ns: u64) callconv(.c) bool {
            return request_ns != 0;
        }

        fn drag(_: [*c]Server, surface: [*c]Surface, id: u64, action: c_uint, x: c_int, y: c_int) callconv(.c) bool {
            if (action == 3) return id != 0;
            if (surface == null or surface.*.map_id != id) return false;
            c.rediwm_node_set_position(&surface.*.tree.*.node, x, y);
            return true;
        }
    };
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    selection_retired = false;
    try setup();
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    c.wl_list_init(&server.captures);
    server.heads[0].mode.scale = c.SCALE_UNIT;
    server.logical = .{ .width = 1920, .height = 1200 };
    var token: u64 = 0;
    var box: c.struct_desktop_capture_window = .{};
    try expect(!c.desktop_benchmark_drag(&server, &token, 0, 0, 0, 0, &box));
    server.move_probe = Helper.measure;
    server.benchmark_grab = Helper.drag;
    try expect(!c.desktop_benchmark_drag(&server, &token, 0, 0, 0, 0, &box));
    surfaces[0].xwayland = true;
    surfaces[0].title = @constCast("clint-overlay-benchmark");
    surfaces[0].window.geometry = .{ .width = 320, .height = 240 };
    try expect(c.desktop_benchmark_drag(&server, &token, 0, 0, 0, 0, &box));
    try expect(box.id == surfaces[0].map_id and token == 0);
    try expect(!c.desktop_benchmark_drag(&server, &token, 2, 1, 32, 32, &box));
    try expect(c.desktop_benchmark_drag(&server, &token, 1, 0, 32, 32, &box));
    try expect(token == surfaces[0].map_id);
    try expect(!c.desktop_benchmark_drag(&server, &token, 1, 0, 32, 32, &box));
    try expect(!c.desktop_benchmark_drag(&server, &token, 2, 1, 1900, 32, &box));
    try expect(!c.desktop_benchmark_drag(&server, &token, 2, 0, 64, 32, &box));
    try expect(c.desktop_benchmark_drag(&server, &token, 2, 1, 64, 32, &box));
    try expect(box.x == 64);
    surfaces[2].xwayland = true;
    surfaces[2].title = @constCast("clint-overlay-benchmark");
    surfaces[2].window.geometry = .{ .width = 320, .height = 240 };
    try expect(!c.desktop_benchmark_drag(&server, &token, 0, 0, 0, 0, &box));
    try expect(c.desktop_benchmark_drag(&server, &token, 3, 0, 0, 0, &box));
    try expect(token == 0);
}

test "private resize capability selects only one native fixture and bounds its logical grab" {
    const Helper = struct {
        fn measure(_: [*c]Server, _: bool, _: u64) callconv(.c) bool {
            return true;
        }
        fn drag(_: [*c]Server, surface: [*c]Surface, id: u64, action: c_uint, width: c_int, height: c_int) callconv(.c) bool {
            if (action == 3) return id != 0;
            if (surface == null or surface.*.map_id != id or (action != 4 and action != 5)) return false;
            c.rediwm_node_set_position(&surface.*.tree.*.node, 128, 128);
            surface.*.window.geometry = .{ .width = width, .height = height };
            return true;
        }
    };
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    selection_retired = false;
    try setup();
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    c.wl_list_init(&server.captures);
    server.heads[0].mode.scale = c.SCALE_UNIT;
    server.logical = .{ .width = 1920, .height = 1200 };
    var token: u64 = 0;
    var box: c.struct_desktop_capture_window = .{};
    server.move_probe = Helper.measure;
    server.benchmark_grab = Helper.drag;
    surfaces[0].title = @constCast("clint-resize-benchmark");
    surfaces[0].window.geometry = .{ .width = 320, .height = 240 };
    try expect(!c.desktop_benchmark_resize(&server, &token, 0, 0, 0, &box));
    surfaces[0].app_id = @constCast("clint-resize-benchmark");
    try expect(c.desktop_benchmark_resize(&server, &token, 0, 0, 0, &box));
    try expect(!c.desktop_benchmark_resize(&server, &token, 2, 560, 360, &box));
    try expect(c.desktop_benchmark_resize(&server, &token, 1, 320, 240, &box));
    try expect(token == surfaces[0].map_id and box.x == 128 and box.y == 128);
    try expect(!c.desktop_benchmark_resize(&server, &token, 2, 561, 360, &box));
    try expect(!c.desktop_benchmark_resize(&server, &token, 1, 320, 240, &box));
    try expect(c.desktop_benchmark_resize(&server, &token, 2, 560, 360, &box));
    try expect(box.width == 560 and box.height == 360);
    surfaces[2].title = @constCast("clint-resize-benchmark");
    surfaces[2].app_id = @constCast("clint-resize-benchmark");
    surfaces[2].window.geometry = .{ .width = 320, .height = 240 };
    try expect(!c.desktop_benchmark_resize(&server, &token, 0, 0, 0, &box));
    try expect(c.desktop_benchmark_resize(&server, &token, 3, 0, 0, &box));
    try expect(token == 0);
}

test "actual shell deadline worker and idle dispatch retain dirty-view and producer detail" {
    const Observe = struct {
        fn origin(_: [*c]Server, site: u32, detail: u32) callconv(.c) void {
            observed_site = site;
            observed_detail = detail;
            observed_calls += 1;
        }
    };
    paint_fails = false;
    dirty = false;
    bar_dirty = true;
    selection_retired = false;
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 18, .work_width = 32, .work_height = 18 };
    try setup();
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    observed_calls = 0;
    server.causal_origin = Observe.origin;
    // The fixture supplies actual panel-detail bits from its host step.
    // IDs and masks are the public diagnostic dictionary in native_repaint_origin.
    panel.repaint_detail = 1 << 5; // panel_clock
    _ = timer.?(sources[0].data);
    try expect(panel_probe);
    try std.testing.expectEqual(@as(u32, 42), observed_site); // shell_deadline
    try std.testing.expectEqual(@as(u32, (1 << 5) | 1), observed_detail);
    panel.repaint_detail = 0;
    bar_dirty = false;
    dirty = true;
    _ = worker.?(0, 1, sources[1].data);
    try std.testing.expectEqual(@as(u32, 43), observed_site); // shell_worker
    try std.testing.expectEqual(@as(u32, 2), observed_detail);
    c.desktop_changed(&server);
    const ready = idle.?;
    idle = null;
    ready(sources[2].data);
    try std.testing.expectEqual(@as(u32, 44), observed_site); // shell_idle
    try std.testing.expectEqual(@as(usize, 3), observed_calls);
    dirty = false;
    _ = timer.?(sources[0].data);
    try std.testing.expectEqual(@as(usize, 3), observed_calls);
    server.causal_origin = null;
    dirty = true;
    _ = timer.?(sources[0].data);
    try expect(!panel_probe);
    try std.testing.expectEqual(@as(usize, 3), observed_calls);
    try std.testing.expectEqual(@as(u32, 0), server.causal_origin_site);
}

test "native shell battery state publishes once but static decoration owns no short timer or repaint" {
    const Observe = struct {
        fn origin(_: [*c]Server, site: u32, detail: u32) callconv(.c) void {
            observed_site = site;
            observed_detail = detail;
            observed_calls += 1;
        }
    };
    paint_fails = false;
    dirty = false;
    bar_dirty = false;
    selection_retired = false;
    delays = .{ 60_000, 60_000 };
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 18, .work_width = 32, .work_height = 18 };
    battery_fixture = .{ .mode = .static };
    defer battery_fixture = .{};
    try setup();
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    observed_calls = 0;
    server.causal_origin = Observe.origin;

    // An actual charging transition is ordinary state damage.
    battery_fixture.change(true);
    _ = worker.?(0, 1, sources[1].data);
    try std.testing.expectEqual(@as(usize, 1), observed_calls);
    try std.testing.expectEqual(@as(c_int, 60_000), last_timer_delay);
    // Other already-needed dispatches must not acquire decoration damage
    // or shorten their own deadline. The policy never sampled the sweep.
    for (0..80) |index| {
        battery_fixture.now = @as(i64, @intCast(index)) * 16;
        _ = timer.?(sources[0].data);
        try std.testing.expectEqual(@as(usize, 1), observed_calls);
        try std.testing.expectEqual(@as(c_int, 60_000), last_timer_delay);
    }
    // Unplug remains visible, while the decorative clock stays inactive.
    battery_fixture.change(false);
    _ = worker.?(0, 1, sources[1].data);
    try std.testing.expectEqual(@as(usize, 2), observed_calls);
    try std.testing.expectEqual(@as(c_int, 60_000), last_timer_delay);
    battery_fixture.mode = .legacy;
    battery_fixture.change(true);
    _ = worker.?(0, 1, sources[1].data);
    try std.testing.expectEqual(@as(usize, 3), observed_calls);
    try std.testing.expectEqual(@as(c_int, 100), last_timer_delay);
    // No frame came: the sweep goes on by the timer.
    _ = timer.?(sources[0].data);
    try std.testing.expectEqual(@as(usize, 4), observed_calls);
    try std.testing.expectEqual(@as(c_int, 16), last_timer_delay);
}

test "one XDG menu popup follows secondary output and remains above a covered primary panel" {
    const Helper = struct {
        var active = false;
        var px: f64 = 0;
        var py: f64 = 0;
        var inside = false;
        fn head(_: ?*anyopaque, out: [*c]u32) callconv(.c) u64 {
            out.* = 1;
            return if (active) 7 else 0;
        }
        fn motion(_: ?*anyopaque, x: f64, y: f64, on_output: bool, changed: [*c]bool) callconv(.c) bool {
            px = x;
            py = y;
            inside = on_output;
            changed.* = false;
            return true;
        }
    };
    var host = App.host;
    host.xdg_window_menu = Helper.head;
    host.panel_motion = Helper.motion;
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    menu_open = true;
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 24, .work_width = 32, .work_height = 18 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    server.head_count = 2;
    server.heads[1].global = @ptrCast(&word);
    server.heads[1].index = 1;
    server.heads[1].box = .{ .x = -50, .y = -20, .width = 50, .height = 40 };
    panel.menu_width = 50;
    panel.menu_height = 40;
    Helper.active = true;
    try expect(c.desktop_configure(&server, &host));
    c.desktop_order(&server);
    const node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, server.scene.*.tree.children.prev));
    try expect(node.enabled and node.x == -50 and node.y == -20);
    const panel_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, node.link.prev));
    try expect(panel_node.enabled);
    setFullscreen(true);
    c.desktop_order(&server);
    try expect(node.enabled and !panel_node.enabled);
    try expect(c.desktop_panel_motion(&server, -40, -13, true));
    try expect(Helper.inside and Helper.px == 10 and Helper.py == 7);
    server.locker = &server.guard;
    c.desktop_order(&server);
    try expect(!node.enabled);
    server.locker = null;
    Helper.active = false;
    setFullscreen(false);
    menu_open = false;
}

test "native switcher scene follows secondary origin above fullscreen and retires on lock" {
    const Fixture = struct {
        var active = true;
        var paint_count: usize = 0;
        fn valid(_: [*c]c.struct_seat) callconv(.c) bool {
            return active;
        }
        fn paint(_: ?*anyopaque, rows: [*c]const c.struct_desktop_window, count: usize, total: usize, selected: usize, width: i32, height: i32, pixels: [*c]u32) callconv(.c) bool {
            if (rows[0].sector != null and width == 360 and height == 360) {
                @memset(pixels[0 .. 360 * 360], 0);
                return true;
            }
            if (count != 1 or total != 3 or selected != 2 or width != 256 or height != 284 or rows[0].id != 7 or !rows[0].active) return false;
            paint_count += 1;
            @memset(pixels[0 .. 256 * 284], 0xff336699);
            return true;
        }
    };
    var host = App.host;
    host.switcher_paint = Fixture.paint;
    host.switcher_hub = struct {
        fn paint(_: ?*anyopaque, rows: [*c]const c.struct_desktop_window, count: usize, width: c_int, raw: [*c]u32, w: c_int, h: c_int, scale: f32) callconv(.c) bool {
            if (count != 1 or rows[0].id != 7 or width != 360 or w != 450 or h != 450 or scale != 1.25) return false;
            @memset(raw[0 .. 450 * 450], 0xffaa7733);
            return true;
        }
    }.paint;
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    menu_open = false;
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 24, .work_width = 32, .work_height = 18 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    server.head_count = 2;
    server.heads[1].global = @ptrCast(&word);
    server.heads[1].index = 1;
    server.heads[1].box = .{ .x = -600, .width = 600, .height = 400 };
    // Real seat storage is required for the preview's active-seat gate.
    var seat: c.struct_seat = .{ .active = true };
    server.seat = &seat;
    defer server.seat = null;
    server.switcher_valid = Fixture.valid;
    Fixture.active = true;
    Fixture.paint_count = 0;
    switcher_pixel = 0;
    const row: c.struct_desktop_window = .{ .id = 7, .active = true, .switcher_offset = 488 };
    try expect(c.desktop_switcher_draw(&server, .{ .x = -428, .y = 58, .width = 256, .height = 284 }, &row, 1, 3, 2));
    c.desktop_order(&server);
    const node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, server.scene.*.tree.children.prev));
    try expect(node.enabled and node.x == -428 and node.y == 58 and Fixture.paint_count == 1 and switcher_pixel == 0xff336699);
    // Unlike the other fake shell windows, this root has a real retained
    // committed image and an actual scene node. It is minimized and its
    // normal scene tree is disabled, so no screenshot could find its pixels.
    var root: Surface = .{ .server = &server, .map_id = 7, .base = surfaces[0].base, .top = surfaces[0].top, .minimized = true };
    root.tree = c.rediwm_tree_create(&server.scene.*.tree) orelse return error.OutOfMemory;
    c.wl_list_init(&root.children);
    c.wl_list_insert(server.surfaces.prev, &root.link);
    var root_alive = true;
    defer if (root_alive) {
        c.wl_list_remove(&root.link);
        c.rediwm_node_destroy(&root.tree.*.node);
    };
    root.visual.buffer = c.rediwm_buffer_create_bound(root.tree, null, null) orelse return error.OutOfMemory;
    const content = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 200, 100, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(content);
    c.pixman_image_get_data(content)[0] = 0xff123456;
    c.rediwm_buffer_set_image(root.visual.buffer, content);
    c.rediwm_buffer_set_source(root.visual.buffer, .{ .width = 200, .height = 100 });
    c.rediwm_buffer_set_dest_size(root.visual.buffer, 200, 100);
    var child: Surface = .{ .server = &server, .base = root.base, .subsurface = root.base, .parent = &root };
    c.wl_list_init(&child.children);
    child.tree = c.rediwm_tree_create(root.tree) orelse return error.OutOfMemory;
    c.wl_list_insert(root.children.prev, &child.pending_link);
    child.visual.buffer = c.rediwm_buffer_create_bound(child.tree, null, null) orelse return error.OutOfMemory;
    const child_content = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 80, 30, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(child_content);
    c.rediwm_buffer_set_image(child.visual.buffer, child_content);
    c.rediwm_buffer_set_source(child.visual.buffer, .{ .width = 80, .height = 30 });
    c.rediwm_buffer_set_dest_size(child.visual.buffer, 80, 30);
    c.rediwm_node_set_position(&child.tree.*.node, -20, 10);
    c.rediwm_node_set_enabled(&root.tree.*.node, false);
    c.desktop_order(&server);
    const preview_root_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, server.scene.*.tree.children.prev));
    const preview_root: *c.struct_rediwm_tree = c.rediwm_tree_from_node(preview_root_node) orelse return error.NoPreviewTree;
    const leaf: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, preview_root.children.next));
    const child_leaf: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, preview_root.children.prev));
    const child_live: *c.struct_scene_view = @ptrCast(@alignCast(child_leaf.data.?));
    const live: *c.struct_scene_view = @ptrCast(@alignCast(leaf.data.?));
    try expect(live.preview_layer and live.preview_source == &root and live.surface == null);
    try expect(leaf.enabled and live.buffer.*.image == content and live.buffer.*.dst_width == 208 and live.buffer.*.dst_height == 104);
    try expect(!root.tree.*.node.enabled and c.pixman_image_get_data(live.buffer.*.image)[0] == 0xff123456);
    try expect(child_leaf != leaf and child_live.preview_source == &child and child_live.surface == null);
    try expect(child_live.buffer.*.image == child_content and child_live.buffer.*.src_box.x == 20 and child_live.buffer.*.src_box.width == 60);
    try expect(child_leaf.x == leaf.x and child_leaf.y == leaf.y + 10);
    const next_content = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 200, 100, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(next_content);
    c.rediwm_buffer_set_image(root.visual.buffer, next_content);
    root.visual.image_serial += 1;
    c.desktop_order(&server);
    try expect(live.buffer.*.image == next_content);
    server.capture_suspended = true;
    c.desktop_order(&server);
    try expect(!preview_root.node.enabled and !leaf.enabled and live.buffer.*.image == null and live.preview_source == null);
    try expect(!child_leaf.enabled and child_live.buffer.*.image == null and child_live.preview_source == null);
    server.capture_suspended = false;
    c.desktop_order(&server);
    try expect(leaf.enabled and live.buffer.*.image == next_content);
    const Gate = struct {
        var refused: ?*c.pixman_image_t = null;
        fn ready(_: [*c]Server, image: ?*c.pixman_image_t) callconv(.c) bool {
            return image != refused;
        }
    };
    server.heads[1].pixels = .{ .width = 750, .height = 500 };
    const sector: c.struct_desktop_sector = .{ .head = 1, .fade = 0.75, .x = 120, .y = 36, .width = 120, .height = 100, .arc = .{ .center = .{ 60, 144 }, .radii = .{ 65, 144 }, .axis = .{ 0, -1 }, .half_angle = .{ 0.8, 0.6 } }, .border_color = .{ 0, 1, 0, 1 } };
    var circular = row;
    circular.sector = &sector;
    const ring_box: c.struct_rediwm_snap = .{ .x = -480, .y = 20, .width = 360, .height = 360 };
    try expect(!c.desktop_switcher_draw(&server, ring_box, &circular, 1, 3, 2));
    server.graphics = @ptrCast(&word);
    server.polar_ready = Gate.ready;
    try expect(c.desktop_switcher_draw(&server, ring_box, &circular, 1, 3, 2));
    c.desktop_order(&server);
    try expect(leaf.enabled and live.shell_clip.*.sector_texture_height > 0 and live.shell_clip.*.border == 2 and leaf.x == -360);
    try expect(child_leaf.x == leaf.x and child_leaf.y == leaf.y and child_live.buffer.*.dst_width == 120 and child_live.buffer.*.sector_rect[2] > 0);
    const hub_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, server.scene.*.tree.children.prev));
    const hub_view: *c.struct_scene_view = @ptrCast(@alignCast(hub_node.data.?));
    try expect(hub_node.enabled and hub_view.physical_raster and hub_view.buffer.*.opacity == 0.75 and hub_pixel == 0xffaa7733);
    Gate.refused = child_content;
    c.desktop_order(&server);
    try expect(!leaf.enabled and !child_leaf.enabled and live.preview_source == null and child_live.preview_source == null and live.shell_clip == null);
    try expect(!hub_node.enabled);
    server.graphics = null;
    server.polar_ready = null;
    Fixture.paint_count = 0;
    try expect(c.desktop_switcher_draw(&server, .{ .x = -428, .y = 58, .width = 256, .height = 284 }, &row, 1, 3, 2));
    c.desktop_order(&server);
    try expect(leaf.enabled and live.shell_clip == null and child_live.buffer.*.sector_rect[2] == 0);
    // Source destruction retires the binding even before another order pass.
    c.wl_list_remove(&root.link);
    c.rediwm_node_destroy(&root.tree.*.node);
    root_alive = false;
    try expect(!leaf.enabled and live.buffer.*.image == null and live.preview_source == null);
    try expect(!child_leaf.enabled and child_live.buffer.*.image == null and child_live.preview_source == null);
    setFullscreen(true);
    c.desktop_order(&server);
    try expect(node.enabled and Fixture.paint_count == 1);
    server.locker = &server.guard;
    c.desktop_order(&server);
    try expect(!node.enabled);
    server.locker = null;
    Fixture.active = false;
    c.desktop_order(&server);
    try expect(!node.enabled and Fixture.paint_count == 1);
    setFullscreen(false);
}

test "physical Start raster tracks output scale without moving logical geometry or starting idle paint" {
    const Probe = struct {
        var paints: usize = 0;
        var width: i32 = 0;
        var height: i32 = 0;
        var scale: f32 = 0;
        var px: f64 = 0;
        var py: f64 = 0;
        var inside = false;
        fn paint(_: ?*anyopaque, pixels: [*c]u32, w: c_int, h: c_int, density: f32) callconv(.c) bool {
            paints += 1;
            width = w;
            height = h;
            scale = density;
            physical_pixels = @ptrCast(pixels);
            return true;
        }
        fn motion(_: ?*anyopaque, x: f64, y: f64, on_output: bool, changed: [*c]bool) callconv(.c) bool {
            px = x;
            py = y;
            inside = on_output;
            changed.* = false;
            return on_output;
        }
    };
    var host = App.host;
    host.menu_paint_physical = Probe.paint;
    host.panel_motion = Probe.motion;
    paint_fails = false;
    bar_dirty = true;
    dirty = false;
    menu_open = true;
    delays = .{ 60_000, 60_000 };
    panel = .{ .width = 32, .height = 6, .menu_x = 3, .menu_y = 2, .menu_width = 17, .menu_height = 13, .work_width = 32, .work_height = 18, .menu_physical_raster = true };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    defer {
        physical_pixels = null;
        physical_view = null;
        menu_open = false;
        setFullscreen(false);
        panel.menu_physical_raster = false;
    }
    server.heads[0].box.x = -40;
    server.heads[0].box.y = 10;
    // Scale-only changes can occur even if the logical menu dimensions and
    // the retained taskbar do not change. The shell repaints only the menu.
    bar_dirty = false;
    const original = Box{ .x = -37, .y = 12, .width = 17, .height = 13 };
    const initial = Probe.paints;
    const panel_paints = calls.count(.panel_paint);
    for ([_]i32{ 32, 40, 48 }) |pixels| {
        server.heads[0].pixels = .{ .x = 80, .y = 0, .width = pixels, .height = @divTrunc(pixels * 3, 4) };
        const before = Probe.paints;
        _ = timer.?(sources[0].data);
        try expect(Probe.paints == before + 1);
        const menu = physical_view orelse return error.TestUnexpectedResult;
        const buffer: *c.struct_rediwm_buffer = menu.buffer;
        const expected = expectedPixels(&server.heads[0], original);
        try expect(Probe.width == expected.width and Probe.height == expected.height);
        try expect(Probe.scale == @min(@as(f32, @floatFromInt(expected.width)) / 17, @as(f32, @floatFromInt(expected.height)) / 13));
        try expect(menu.physical_raster and buffer.node.x == original.x and buffer.node.y == original.y);
        try expect(buffer.dst_width == original.width and buffer.dst_height == original.height);
        try expect(buffer.src_box.width == @as(f64, @floatFromInt(expected.width)) and buffer.src_box.height == @as(f64, @floatFromInt(expected.height)));
        try expect(calls.count(.panel_paint) == panel_paints);
        c.desktop_order(&server);
        try expect(buffer.node.enabled);
        try expect(c.desktop_panel_motion(&server, -35, 15, true));
        try expect(Probe.inside and Probe.px == 5 and Probe.py == 5);
        _ = timer.?(sources[0].data);
        try expect(Probe.paints == before + 1 and calls.count(.panel_paint) == panel_paints and last_timer_delay == 60_000);
    }
    try expect(Probe.paints == initial + 3);
    const menu = physical_view.?;
    setFullscreen(true);
    c.desktop_order(&server);
    try expect(!menu.buffer.*.node.enabled);
    // No dense raster leaks into ordinary menu painting.
    setFullscreen(false);
    panel.menu_physical_raster = false;
    const before = Probe.paints;
    _ = timer.?(sources[0].data);
    try expect(Probe.paints == before and !menu.physical_raster);
    try expect(menu.buffer.*.dst_width == 17 and menu.buffer.*.src_box.width == 17);
}

fn viewsThat(comptime are: enum { passive, blurred }) usize {
    var count: usize = 0;
    var link = server.scene.*.tree.children.next;
    while (link != &server.scene.*.tree.children) : (link = link.*.next) {
        const node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, link));
        if (node.type != c.REDIWM_NODE_BUFFER) continue;
        const view: *c.struct_scene_view = @ptrCast(@alignCast(node.data orelse continue));
        count += @intFromBool(if (are == .passive) view.passive else view.backdrop.sigma > 0);
    }
    return count;
}

test "shown frames of the primary display drive shell animations, the timer only without them" {
    paint_fails = false;
    dirty = false;
    bar_dirty = false;
    menu_open = true;
    selection_retired = false;
    delays = .{ 0, 0 };
    panel = .{ .width = 32, .height = 6, .menu_x = 4, .menu_y = 8, .menu_width = 16, .menu_height = 10, .work_width = 32, .work_height = 18 };
    try setup();
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    defer menu_open = false;
    // The menu is painted once, a whole slide away and invisible.
    bar_dirty = true;
    delays[1] = 16;
    panel.menu_dy = 20;
    panel.menu_fade = 1;
    _ = worker.?(0, 1, sources[1].data);
    bar_dirty = false;
    const paints = calls.count(.menu_paint);
    const repaints = calls.count(.repaint);
    // The display owes a frame although no pixel may have changed.
    try expect(server.frame_pending & 1 == 1 and last_timer_delay == 100);
    // Another display is not the clock.
    c.desktop_animation_presented(&server, 1);
    try expect(idle == null);
    for (1..11) |frame| {
        panel.menu_dy = @intCast(20 - 2 * frame);
        panel.menu_fade = 1 - @as(f32, @floatFromInt(frame)) / 10;
        if (frame == 10) delays[1] = 0;
        server.frame_pending = 0;
        c.desktop_animation_presented(&server, 0);
        const ready = idle orelse return error.TestUnexpectedResult;
        idle = null;
        ready(sources[2].data);
        try expect(calls.count(.repaint) == repaints + frame);
        try expect(server.frame_pending == @intFromBool(frame != 10));
        try std.testing.expectEqual(@as(c_int, if (frame == 10) 0 else 100), last_timer_delay);
    }
    // On its way out the picture is kept, with the blur behind it, and lets
    // clicks through.
    panel.menu_backdrop = .{ .sigma = 24, .saturation = 1.6, .radius = 8 };
    _ = worker.?(0, 1, sources[1].data);
    try expect(viewsThat(.blurred) == 1);
    panel.menu_backdrop = .{};
    panel.menu_retained = true;
    bar_dirty = true;
    _ = worker.?(0, 1, sources[1].data);
    bar_dirty = false;
    try expect(viewsThat(.passive) == 1 and viewsThat(.blurred) == 1);
    panel.menu_retained = false;
    _ = worker.?(0, 1, sources[1].data);
    try expect(viewsThat(.passive) == 0 and viewsThat(.blurred) == 0);
    // Only the finished picture moved, and nothing goes on after the end.
    try expect(calls.count(.menu_paint) == paints);
    c.desktop_animation_presented(&server, 0);
    try expect(idle == null);
    // A frame that never comes leaves the timer in charge until one does.
    delays[1] = 16;
    panel.menu_fade = 0.5;
    _ = worker.?(0, 1, sources[1].data);
    try std.testing.expectEqual(@as(c_int, 100), last_timer_delay);
    panel.menu_fade = 0.4;
    _ = timer.?(sources[0].data);
    try std.testing.expectEqual(@as(c_int, 16), last_timer_delay);
    panel.menu_fade = 0.3;
    c.desktop_animation_presented(&server, 0);
    const ready = idle orelse return error.TestUnexpectedResult;
    idle = null;
    ready(sources[2].data);
    try std.testing.expectEqual(@as(c_int, 100), last_timer_delay);
    // A step that changed nothing owes no frame.
    _ = timer.?(sources[0].data);
    try std.testing.expectEqual(@as(c_int, 16), last_timer_delay);
}

test "physical panel raster follows output density and keeps work area and input logical" {
    const Probe = struct {
        var paints: usize = 0;
        var width: i32 = 0;
        var height: i32 = 0;
        var scale: f32 = 0;
        var px: f64 = 0;
        var py: f64 = 0;
        fn paint(_: ?*anyopaque, pixels: [*c]u32, w: c_int, h: c_int, density: f32) callconv(.c) bool {
            paints += 1;
            width = w;
            height = h;
            scale = density;
            physical_pixels = @ptrCast(pixels);
            return true;
        }
        fn motion(_: ?*anyopaque, x: f64, y: f64, inside: bool, changed: [*c]bool) callconv(.c) bool {
            px = x;
            py = y;
            changed.* = false;
            return inside;
        }
    };
    var host = App.host;
    host.panel_paint_physical = Probe.paint;
    host.panel_motion = Probe.motion;
    paint_fails = false;
    bar_dirty = true;
    dirty = false;
    menu_open = false;
    delays = .{ 60_000, 60_000 };
    panel = .{ .x = 2, .y = 19, .width = 28, .height = 5, .work_width = 32, .work_height = 19 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    defer {
        physical_pixels = null;
        physical_view = null;
        setFullscreen(false);
    }
    server.heads[0].box.x = -40;
    server.heads[0].box.y = 10;
    bar_dirty = false;
    const logical = Box{ .x = -38, .y = 29, .width = 28, .height = 5 };
    const menu_paints = calls.count(.menu_paint);
    for ([_]i32{ 32, 40, 48, 32 }) |pixels| {
        server.heads[0].pixels = .{ .x = 80, .width = pixels, .height = @divTrunc(pixels * 3, 4) };
        const before = Probe.paints;
        _ = timer.?(sources[0].data);
        try expect(Probe.paints == before + 1);
        const view = physical_view orelse return error.TestUnexpectedResult;
        const buffer: *c.struct_rediwm_buffer = view.buffer;
        const expected = expectedPixels(&server.heads[0], logical);
        try expect(Probe.width == expected.width and Probe.height == expected.height);
        try expect(Probe.scale == @as(f32, @floatFromInt(expected.width)) / 28);
        try expect(view.physical_raster and buffer.node.x == logical.x and buffer.node.y == logical.y);
        try expect(buffer.dst_width == logical.width and buffer.dst_height == logical.height);
        try expect(buffer.src_box.width == @as(f64, @floatFromInt(expected.width)) and buffer.src_box.height == @as(f64, @floatFromInt(expected.height)));
        try expect(std.meta.eql(server.work_area, Box{ .x = -40, .y = 10, .width = 32, .height = 19 }));
        c.desktop_order(&server);
        try expect(buffer.node.enabled);
        try expect(c.desktop_panel_motion(&server, -30, 31, true));
        try expect(Probe.px == 10 and Probe.py == 21);
        _ = timer.?(sources[0].data);
        try expect(Probe.paints == before + 1 and calls.count(.menu_paint) == menu_paints and last_timer_delay == 60_000);
    }
}

test "Start preview deck borrows retained content only inside a visible painted menu slot" {
    const Fixture = struct {
        var calls_count: usize = 0;
        var invalid_only = false;
        var cut = false;
        fn cards(_: ?*anyopaque, x: c_int, y: c_int, width: c_int, height: c_int, out: [*c]c.struct_desktop_preview_card, capacity: usize) callconv(.c) usize {
            if (x != 3 or y != 2 or width != 17 or height != 13 or capacity < 2) return 0;
            calls_count += 1;
            out[0] = .{ .id = 7, .x = 2, .y = 3, .width = 10, .height = 6, .shown = .{ .x = 2, .y = 3, .width = 10, .height = 6 } };
            if (cut) out[0].shown = .{ .x = 2, .y = 6, .width = 10, .height = 3 };
            out[1] = .{ .id = 7, .x = 15, .y = 3, .width = 10, .height = 6, .shown = .{ .x = 15, .y = 3, .width = 10, .height = 6 } };
            if (invalid_only) {
                out[0] = out[1];
                return 1;
            }
            return 2;
        }
    };
    var host = App.host;
    host.menu_preview_cards = Fixture.cards;
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    menu_open = true;
    delays = .{ 60_000, 60_000 };
    panel = .{ .width = 32, .height = 6, .menu_x = 3, .menu_y = 2, .menu_width = 17, .menu_height = 13, .work_width = 32, .work_height = 18 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    defer menu_open = false;
    var seat: c.struct_seat = .{ .active = true, .desktop_focus = true };
    server.seat = &seat;
    defer server.seat = null;
    var root: Surface = .{ .server = &server, .map_id = 7, .base = surfaces[0].base, .top = surfaces[0].top, .minimized = true };
    root.tree = c.rediwm_tree_create(&server.scene.*.tree) orelse return error.OutOfMemory;
    c.wl_list_init(&root.children);
    c.wl_list_insert(server.surfaces.prev, &root.link);
    defer {
        c.wl_list_remove(&root.link);
        c.rediwm_node_destroy(&root.tree.*.node);
    }
    root.visual.buffer = c.rediwm_buffer_create_bound(root.tree, null, null) orelse return error.OutOfMemory;
    const content = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 200, 100, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(content);
    c.rediwm_buffer_set_image(root.visual.buffer, content);
    c.rediwm_buffer_set_source(root.visual.buffer, .{ .width = 200, .height = 100 });
    c.rediwm_buffer_set_dest_size(root.visual.buffer, 200, 100);
    c.rediwm_node_set_enabled(&root.tree.*.node, false);
    Fixture.calls_count = 0;
    Fixture.invalid_only = false;
    c.desktop_order(&server);
    const preview_root_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, server.scene.*.tree.children.prev));
    const preview_root: *c.struct_rediwm_tree = c.rediwm_tree_from_node(preview_root_node) orelse return error.NoPreviewTree;
    const leaf: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, preview_root.children.next));
    const live: *c.struct_scene_view = @ptrCast(@alignCast(leaf.data.?));
    try expect(Fixture.calls_count == 1 and preview_root.children.next == preview_root.children.prev);
    try expect(live.preview_layer and live.preview_source == &root and live.surface == null and live.buffer.*.image == content);
    try expect(leaf.x == 5 and leaf.y == 5 and live.buffer.*.dst_width == 10 and live.buffer.*.dst_height == 5);
    try expect(!root.tree.*.node.enabled);
    const timer_before = last_timer_delay;
    Fixture.invalid_only = true;
    c.desktop_order(&server);
    try expect(!preview_root.node.enabled and !leaf.enabled and live.buffer.*.image == null);
    Fixture.invalid_only = false;
    c.desktop_order(&server);
    try expect(leaf.enabled and live.buffer.*.image == content);
    // A card scrolled partly out of the list keeps its place and scale.
    Fixture.cut = true;
    c.desktop_order(&server);
    try expect(leaf.enabled and leaf.x == 5 and leaf.y == 8 and live.buffer.*.dst_width == 10 and live.buffer.*.dst_height == 2);
    try expect(live.buffer.*.src_box.y == 60 and live.buffer.*.src_box.height == 40 and live.buffer.*.src_box.width == 200);
    Fixture.cut = false;
    c.desktop_order(&server);
    try expect(leaf.y == 5 and live.buffer.*.dst_height == 5);
    const before_protected = Fixture.calls_count;
    server.capture_suspended = true;
    c.desktop_order(&server);
    try expect(Fixture.calls_count == before_protected and !preview_root.node.enabled and live.buffer.*.image == null);
    server.capture_suspended = false;
    c.desktop_order(&server);
    try expect(leaf.enabled);
    menu_open = false;
    c.desktop_order(&server);
    try expect(!preview_root.node.enabled and !leaf.enabled and live.preview_source == null);
    try expect(last_timer_delay == timer_before);
}

test "a taskbar preview puts the window's retained picture over its panel and leaves nothing behind" {
    const Fixture = struct {
        var box: c.struct_osd_box = .{};
        var allowed = true;
        var paints: usize = 0;
        var changed = true;
        fn step(_: ?*anyopaque, out: [*c]c.struct_osd_box, delay: [*c]c_int) callconv(.c) bool {
            out.* = box;
            delay.* = 70;
            defer changed = false;
            return changed;
        }
        fn paint(_: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, _: f32) callconv(.c) bool {
            paints += 1;
            @memset(pixels[0..@intCast(width * height)], 0xff112233);
            return true;
        }
        fn startCards(_: ?*anyopaque, _: c_int, _: c_int, _: c_int, _: c_int, out: [*c]c.struct_desktop_preview_card, capacity: usize) callconv(.c) usize {
            if (!menu_open or capacity == 0) return 0;
            out[0] = .{ .id = 7, .x = 2, .y = 2, .width = 10, .height = 5, .shown = .{ .x = 2, .y = 2, .width = 10, .height = 5 } };
            return 1;
        }
        fn card(_: ?*anyopaque, out: [*c]c.struct_desktop_preview_card) callconv(.c) bool {
            out.* = .{ .id = 7, .x = box.x + 1, .y = box.y + 1, .width = box.width - 2, .height = box.height - 2 };
            return allowed;
        }
    };
    var host = App.host;
    host.menu_preview_cards = Fixture.startCards;
    host.chip_preview_step = Fixture.step;
    host.chip_preview_paint = Fixture.paint;
    host.chip_preview_card = Fixture.card;
    Fixture.box = .{ .x = 4, .y = 3, .width = 12, .height = 7 };
    Fixture.paints = 0;
    Fixture.changed = true;
    Fixture.allowed = true;
    paint_fails = false;
    bar_dirty = true;
    dirty = true;
    menu_open = false;
    delays = .{ 60_000, 60_000 };
    panel = .{ .width = 32, .height = 6, .menu_width = 32, .menu_height = 24, .work_width = 32, .work_height = 18 };
    try setupWithHost(&host);
    defer c.rediwm_node_destroy(&server.scene.*.tree.node);
    defer c.desktop_finish(&server);
    var seat: c.struct_seat = .{ .active = true };
    server.seat = &seat;
    defer server.seat = null;
    // The preview's deadline rides on the shell's one timer.
    try expect(Fixture.paints == 1 and last_timer_delay == 70);
    var root: Surface = .{ .server = &server, .map_id = 7, .base = surfaces[0].base, .top = surfaces[0].top, .minimized = true };
    root.tree = c.rediwm_tree_create(&server.scene.*.tree) orelse return error.OutOfMemory;
    c.wl_list_init(&root.children);
    c.wl_list_insert(server.surfaces.prev, &root.link);
    var alive = true;
    defer if (alive) {
        c.wl_list_remove(&root.link);
        c.rediwm_node_destroy(&root.tree.*.node);
    };
    root.visual.buffer = c.rediwm_buffer_create_bound(root.tree, null, null) orelse return error.OutOfMemory;
    const content = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 200, 100, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(content);
    c.rediwm_buffer_set_image(root.visual.buffer, content);
    c.rediwm_buffer_set_source(root.visual.buffer, .{ .width = 200, .height = 100 });
    c.rediwm_buffer_set_dest_size(root.visual.buffer, 200, 100);
    c.rediwm_node_set_enabled(&root.tree.*.node, false);
    c.desktop_order(&server);
    const children = &server.scene.*.tree.children;
    const deck_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, children.prev));
    const panel_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, deck_node.link.prev));
    const deck = c.rediwm_tree_from_node(deck_node) orelse return error.NoPreviewTree;
    const leaf: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, deck.*.children.next));
    const live: *c.struct_scene_view = @ptrCast(@alignCast(leaf.data.?));
    try expect(panel_node.enabled and panel_node.x == 4 and panel_node.y == 3);
    try expect(live.preview_layer and live.preview_source == &root and live.buffer.*.image == content);
    // Twice as wide as high, centered in the 10 by 5 card.
    try expect(leaf.x == 5 and leaf.y == 4 and live.buffer.*.dst_width == 10 and live.buffer.*.dst_height == 5);
    try expect(!root.tree.*.node.enabled);
    // Even a stale chip callback offering the same window cannot
    // borrow its content while Start owns the menu.
    menu_open = true;
    defer menu_open = false;
    seat.desktop_focus = true;
    c.desktop_order(&server);
    try expect(!panel_node.enabled and !deck_node.enabled and live.preview_source == null and live.buffer.*.image == null);
    const start_node: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, children.prev));
    const start_deck = c.rediwm_tree_from_node(start_node) orelse return error.NoPreviewTree;
    const start_leaf: *c.struct_rediwm_node = @fieldParentPtr("link", @as(*c.struct_wl_list, start_deck.*.children.next));
    const start_live: *c.struct_scene_view = @ptrCast(@alignCast(start_leaf.data.?));
    try expect(start_node.enabled and start_live.preview_source == &root and start_live.buffer.*.image == content);
    menu_open = false;
    seat.desktop_focus = false;
    c.desktop_order(&server);
    try expect(!start_node.enabled and start_live.preview_source == null and start_live.buffer.*.image == null);
    try expect(panel_node.enabled and deck_node.enabled and live.preview_source == &root);
    // Refused at a scene pass: the panel goes with the picture.
    Fixture.allowed = false;
    c.desktop_order(&server);
    try expect(!panel_node.enabled and !deck_node.enabled and live.preview_source == null and live.buffer.*.image == null);
    Fixture.allowed = true;
    c.desktop_order(&server);
    try expect(panel_node.enabled and live.buffer.*.image == content);
    server.capture_suspended = true;
    c.desktop_order(&server);
    try expect(!panel_node.enabled and live.preview_source == null);
    server.capture_suspended = false;
    // A window that is gone leaves no empty panel.
    c.wl_list_remove(&root.link);
    c.rediwm_node_destroy(&root.tree.*.node);
    alive = false;
    c.desktop_order(&server);
    try expect(!panel_node.enabled and !deck_node.enabled and Fixture.paints == 1);
}
