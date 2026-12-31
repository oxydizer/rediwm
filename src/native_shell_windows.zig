// What the desktop App learns about client windows.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const order = @import("native_chip_order.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;

export fn desktop_newest_window(server: *const Server) u64 {
    return server.newest_window;
}

export fn desktop_windows_changed(server: *Server) void {
    if (server.desktop_input == null or server.publish == null) return;
    @import("native_state_note.zig").windows(server);
    server.windows_revision += 1;
    c.desktop_changed(server);
}

// Whether a launch has produced a window mapped after `after`.
export fn desktop_window_appeared(server: *Server, pid: i32, app_id: [*c]const u8, length: usize, after: u64) bool {
    var app_match = false;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.base == null or !isWindow(surface) or surface.map_id <= after) continue;
        // An invisible workspace still owns a real mapped image. A window
        // hidden by any other reason keeps the previous completion policy.
        if (surface.root == null and (workspace.visible(surface) or surface.visual.buffer.*.image == null)) continue;
        var owner: c.pid_t = undefined;
        c.wl_client_get_credentials(c.wl_resource_get_client(surface.base), &owner, null, null);
        // App IDs are self-reported and only complete launch feedback.
        if (pid > 0 and owner == pid) {
            // The user asked for it: a game in front does not hold it back.
            if (workspace.visible(surface)) {
                @import("native_pending_focus.zig").grant(server, surface.map_id);
                c.window_raise(surface);
            }
            return true;
        }
        if (length != 0 and surface.app_id != null and std.mem.eql(u8, std.mem.span(surface.app_id), app_id[0..length])) app_match = true;
    }
    return app_match;
}

// Dialogs count as their owner, which is what the taskbar shows.
fn activeWindow(server: *Server) u64 {
    const focused = server.focused_window;
    if (focused == 0) return 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id == focused) return c.window_owner(surface).*.map_id;
    }
    return focused;
}

pub fn listed(surface: *const Surface) bool {
    return surface.base != null and isWindow(surface) and workspace.visible(surface) and surface.owner == null and
        surface.map_id != 0 and surface.visual.buffer.*.image != null;
}

// A dialog has no chip of its own: it asks on that of its owner.
fn asks(owner: *Surface) bool {
    if (owner.attention) return true;
    var surfaces = wl.Surfaces.init(&owner.server.*.surfaces);
    while (surfaces.next()) |surface| if (surface.attention and c.window_owner(surface) == owner) return true;
    return false;
}

fn describe(surface: *Surface, active: u64) c.struct_desktop_window {
    return .{
        .id = surface.map_id,
        .active = surface.map_id == active,
        .minimized = surface.minimized,
        .attention = asks(surface),
        .title = if (surface.title != null) surface.title else "",
        .app_id = if (surface.app_id != null) surface.app_id else "",
    };
}

// Allocation failure must not break the count/fill contract. Keep the
// smallest creation IDs in the output itself, without allocating or touching
// entries outside the written range. Chip order can recover on the next call.
fn fillCreationOrder(server: *Server, out: []c.struct_desktop_window, active: u64) void {
    var written: usize = 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (listed(surface)) @import("taskbar/window_list.zig").insertCreationOrder(c.struct_desktop_window, out, &written, describe(surface, active));
    }
    std.debug.assert(written == out.len);
}

// Returns the full count, also when it exceeds the capacity. In chip order.
export fn desktop_windows(server: *Server, out: [*c]c.struct_desktop_window, capacity: usize) usize {
    var count: usize = 0;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| count += @intFromBool(listed(surface));
    if (capacity == 0 or count == 0) return count;
    const active = activeWindow(server);
    const output = out[0..@min(count, capacity)];
    const alloc = std.heap.c_allocator;
    const windows = alloc.alloc(order.Window, count) catch {
        fillCreationOrder(server, output, active);
        return count;
    };
    defer alloc.free(windows);
    const sorted = alloc.alloc(*order.Window, count) catch {
        fillCreationOrder(server, output, active);
        return count;
    };
    defer alloc.free(sorted);
    var index: usize = 0;
    surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (listed(surface)) {
        windows[index] = .{ .id = surface.map_id, .surface = surface };
        sorted[index] = &windows[index];
        index += 1;
    };
    if (comptime @hasDecl(@import("root"), "Host")) order.sort(server, sorted);
    for (sorted[0..output.len], output) |window, *row| row.* = describe(window.surface, active);
    return count;
}

// Snapshot does not request a frame or schedule an event source.
export fn desktop_benchmark_idle(server: *Server, result: *c.struct_desktop_idle_sample) bool {
    if (server.locker != null or server.capture_suspended or server.publish == null) return false;
    const sample = server.idle_probe orelse return false;
    if (desktop_windows(server, null, 0) != 0 or c.wl_list_empty(&server.captures) == 0) return false;
    return sample(server, result);
}

// Called exclusively through the harness-owned connected IPC capability.
// Do not expose arbitrary window IDs, commands or keyboard injection.
export fn desktop_benchmark_glx(server: *Server, move: bool, measure: bool, request_ns: u64, x: c_int, y: c_int, out: *c.struct_desktop_capture_window) bool {
    if (server.locker != null or server.capture_suspended or server.publish == null) return false;
    var found: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!listed(surface) or surface.minimized or !surface.xwayland or surface.title == null or
            !std.ascii.eqlIgnoreCase(std.mem.span(surface.title), "glxgears")) continue;
        if (found != null) return false;
        found = surface;
    }
    const surface = found orelse return false;
    if (surface.maximized or surface.fullscreen or surface.tile != 0 or surface.automatic_box.width != 0 or surface.tree == null) return false;
    var box = c.window_bounds(surface);
    if (move) {
        const area = server.logical;
        if (x < area.x or y < area.y or @as(i64, x) + box.width > @as(i64, area.x) + area.width or @as(i64, y) + box.height > @as(i64, area.y) + area.height) return false;
        if (measure) {
            const probe = server.move_probe orelse return false;
            if (!probe(server, box.x != x or box.y != y, request_ns)) return false;
        }
        const geometry = surface.window.geometry;
        c.rediwm_node_set_position(&surface.tree.*.node, c.rediwm_node_coordinate(@as(i64, x) - geometry.x), c.rediwm_node_coordinate(@as(i64, y) - geometry.y));
        @import("native_repaint_origin.zig").emit(server, .shell_windows_desktop_benchmark_glx);
        box = c.window_bounds(surface);
    }
    out.* = .{ .id = surface.map_id, .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    return true;
}

// Fixed test fixture only; token is held by the connected host, not sent by
// the benchmark client. Unknown windows, grabs, layouts or timestamps fail.
export fn desktop_benchmark_drag(server: *Server, token: *u64, action: c_uint, request_ns: u64, x: c_int, y: c_int, out: *c.struct_desktop_capture_window) bool {
    const profile = std.c.getenv("REDIWM_NATIVE_DRAG_GPU_TIMING");
    const measuring = profile != null and std.mem.eql(u8, std.mem.span(profile.?), "1");
    if (action == 3) {
        if (measuring and token.* != 0) {
            if (@hasDecl(c, "gles_resize_timer_stop")) c.gles_resize_timer_stop(server);
        }
        if (token.* != 0) {
            if (server.benchmark_grab) |end_grab| _ = end_grab(server, null, token.*, action, 0, 0);
        }
        token.* = 0;
        out.* = .{};
        return true;
    }
    if (action > 3 or server.locker != null or server.capture_suspended or server.publish == null or
        server.head_count != 1 or server.heads[0].mode.scale != c.SCALE_UNIT or c.wl_list_empty(&server.captures) == 0) return false;
    const probe = server.move_probe orelse return false;
    const command = server.benchmark_grab orelse return false;
    var found: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!listed(surface) or surface.minimized or !surface.xwayland or surface.title == null or
            !std.mem.eql(u8, std.mem.span(surface.title), "clint-overlay-benchmark")) continue;
        if (found != null) return false;
        found = surface;
    }
    const surface = found orelse return false;
    var box = c.window_bounds(surface);
    if (surface.tree == null or box.width != 320 or box.height != 240) return false;
    if (action != 0) {
        const area = server.logical;
        if (x < area.x or y < area.y or @as(i64, x) + box.width > @as(i64, area.x) + area.width or
            @as(i64, y) + box.height > @as(i64, area.y) + area.height or x < 0 or y < 0 or x > c.MAX_SIDE or y > c.MAX_SIDE) return false;
        if (action == 1) {
            if (token.* != 0) return false;
            if (measuring) {
                const started = if (@hasDecl(c, "gles_resize_timer_start")) c.gles_resize_timer_start(server) else false;
                if (!started) std.debug.print("clint-resize-gpu supported=0\n", .{});
            }
            if (!command(server, surface, surface.map_id, action, x, y)) {
                if (measuring) if (@hasDecl(c, "gles_resize_timer_stop")) c.gles_resize_timer_stop(server);
                return false;
            }
            token.* = surface.map_id;
        } else {
            if (token.* != surface.map_id or !probe(server, box.x != x or box.y != y, request_ns) or
                !command(server, surface, token.*, action, x, y)) return false;
        }
        box = c.window_bounds(surface);
        if (box.x != x or box.y != y) return false;
    }
    out.* = .{ .id = surface.map_id, .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    return true;
}

// A different fixed fixture, using real xdg configure/commit semantics.
// Action 2 is a requested size, not a claim that the client has committed it.
export fn desktop_benchmark_resize(server: *Server, token: *u64, action: c_uint, width: c_int, height: c_int, out: *c.struct_desktop_capture_window) bool {
    if (action == 3) {
        if (@hasDecl(c, "gles_resize_timer_stop")) c.gles_resize_timer_stop(server);
        return desktop_benchmark_drag(server, token, 3, 0, 0, 0, out);
    }
    if (action > 2 or server.locker != null or server.capture_suspended or server.publish == null or
        server.head_count != 1 or server.heads[0].mode.scale != c.SCALE_UNIT or c.wl_list_empty(&server.captures) == 0 or server.move_probe == null) return false;
    const command = server.benchmark_grab orelse return false;
    var found: ?*Surface = null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!listed(surface) or surface.minimized or surface.xwayland or surface.top == null or surface.title == null or surface.app_id == null or
            !std.mem.eql(u8, std.mem.span(surface.title), "clint-resize-benchmark") or !std.mem.eql(u8, std.mem.span(surface.app_id), "clint-resize-benchmark")) continue;
        if (found != null) return false;
        found = surface;
    }
    const surface = found orelse return false;
    if (surface.tree == null) return false;
    var box = c.window_bounds(surface);
    if (box.width < 320 or box.width > 560 or box.height < 240 or box.height > 360) return false;
    if (action != 0) {
        const area = server.logical;
        if (area.x != 0 or area.y != 0 or area.width < 800 or area.height < 600 or
            width < 320 or width > 560 or height < 240 or height > 360) return false;
        if (action == 1) {
            if (token.* != 0 or width != 320 or height != 240 or box.width != 320 or box.height != 240) return false;
            const profile = std.c.getenv("REDIWM_NATIVE_RESIZE_GPU_TIMING");
            if (profile != null and std.mem.eql(u8, std.mem.span(profile.?), "1")) {
                const started = if (@hasDecl(c, "gles_resize_timer_start")) c.gles_resize_timer_start(server) else false;
                if (!started) std.debug.print("clint-resize-gpu supported=0\n", .{});
            }
            if (!command(server, surface, surface.map_id, 4, width, height)) {
                if (@hasDecl(c, "gles_resize_timer_stop")) c.gles_resize_timer_stop(server);
                return false;
            }
            token.* = surface.map_id;
        } else {
            if (token.* != surface.map_id or !command(server, surface, token.*, 5, width, height)) return false;
        }
        box = c.window_bounds(surface);
        if (box.x != 128 or box.y != 128) return false;
    }
    out.* = .{ .id = surface.map_id, .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    return true;
}
