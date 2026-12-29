// Startup, the headless output and teardown shared by every native backend.
const std = @import("std");
const c = @import("native_scene");
const callbacks = @import("native_callbacks.zig");
const surfaces = @import("native_surface.zig");
const renderer = @import("native_render.zig").renderer;
const Server = c.struct_server;
const Backend = c.struct_native_output;

fn from(data: ?*anyopaque) *Server {
    return @ptrCast(@alignCast(data.?));
}

// The headless output is a file of pixels, replaced atomically.
fn publishFile(server: [*c]Server) callconv(.c) bool {
    const pixels: [*]const u8 = @ptrCast(c.pixman_image_get_data(server.*.output));
    const size = c.WIDTH * c.HEIGHT * @sizeOf(u32);
    const temporary: [*:0]const u8 = @ptrCast(&server.*.temporary);
    const fd = std.c.open(temporary, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o666));
    if (fd < 0) return false;
    const written = writeAll(fd, pixels[0..size]);
    if (std.c.close(fd) == 0 and written and std.c.rename(temporary, @ptrCast(&server.*.path)) == 0) {
        c.snapshot_presented(server);
        return true;
    }
    _ = std.c.unlink(temporary);
    return false;
}

fn writeAll(fd: c_int, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        const count = std.c.write(fd, rest.ptr, rest.len);
        if (count < 0 and std.c.errno(count) == .INTR) continue;
        if (count <= 0) return false;
        rest = rest[@intCast(count)..];
    }
    return true;
}

fn headlessTick(data: ?*anyopaque) callconv(.c) c_int {
    callbacks.frame_ready(from(data));
    return 0;
}

// Round up to the next 60 Hz boundary. A callback-only commit neither
// republishes the image nor starts a recurring timer.
fn requestTick(server: [*c]Server) callconv(.c) bool {
    const ticks_per_second = 60;
    const ms_per_second = 1000;
    const phase = (c.frame_time_ms() % ms_per_second) * ticks_per_second % ms_per_second;
    const delay = (ms_per_second - phase + ticks_per_second - 1) / ticks_per_second;
    return c.wl_event_source_timer_update(server.*.frame_timer, @intCast(delay)) == 0;
}

fn stop(_: c_int, data: ?*anyopaque) callconv(.c) c_int {
    c.wl_display_terminate(@ptrCast(data));
    return 0;
}

export fn desktop_session_quit(server: *Server) void {
    c.wl_display_terminate(server.display);
}

export fn desktop_session_failed(server: *Server) void {
    server.failed = 1;
    c.wl_display_terminate(server.display);
}

export fn ready(server: *Server) void {
    if (server.awaiting_x11) return;
    if (server.desktop_input != null) if (server.desktop_input.*.session_ready) |announce| {
        if (!announce(server.desktop_input.*.context)) desktop_session_failed(server);
        return;
    };
    var line: [128]u8 = undefined;
    _ = writeAll(1, std.fmt.bufPrint(&line, "ready {s}\n", .{std.mem.span(server.socket)}) catch return);
}

fn validName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "native-") or name.len == "native-".len or name.len > 80) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

fn privateRuntime() ?[*:0]const u8 {
    const path = std.c.getenv("XDG_RUNTIME_DIR") orelse return null;
    var info: c.struct_stat = undefined;
    if (path[0] != '/' or c.stat(path, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFDIR) return null;
    return if (info.st_uid == std.c.getuid() and info.st_mode & 0o077 == 0) path else null;
}

fn exists(path: [*:0]const u8) bool {
    var info: c.struct_stat = undefined;
    return c.lstat(path, &info) == 0;
}

fn initTabs(server: *Server) bool {
    // The standalone servers have no titlebar to show them in.
    return if (comptime @hasDecl(@import("root"), "Host")) @import("native_titlebar_tabs.zig").init(server) else true;
}

fn initProtocols(server: *Server, headless: bool) bool {
    const initial: c.struct_output_mode = .{ .width = c.WIDTH, .height = c.HEIGHT };
    return c.wl_display_init_shm(server.display) == 0 and
        (!headless or c.init_presentation(server, c.CLOCK_MONOTONIC)) and
        c.scale_init(server) and c.color_init(server) and c.layer_init(server) and c.init_dialogs(server) and c.init_decorations(server) and c.init_system_bell(server) and initTabs(server) and c.init_xdg_foreign(server) and
        c.init_viewporter(server) and c.init_subcompositor(server) and c.init_pixels(server) and
        c.output_layout(server, &initial, 1) and surfaces.init(server) and
        (server.socket == null or c.wl_display_add_socket(server.display, server.socket) == 0);
}

fn initScene(server: *Server) bool {
    server.scene = c.rediwm_scene_create(null, server);
    if (server.scene == null) return false;
    server.scene.*.buffer_damaged = c.image_changed;
    return true;
}

fn serve(server: *Server, backend: ?*const Backend) void {
    server.graphics = renderer.start(server);
    if (backend) |output| {
        if (!output.start.?(server)) {
            std.debug.print("cannot start {s} output\n", .{std.mem.span(output.model)});
            server.failed = 1;
        }
    } else {
        @import("native_repaint_origin.zig").emit(server, .server_serve);
        if (server.failed == 0) ready(server);
    }
    if (server.failed == 0) c.wl_display_run(server.display);
    server.publish = null; // Suppress repaints while destroying clients.
    c.wl_display_destroy_clients(server.display);
    c.desktop_capture_cancel(server, 0);
    c.desktop_finish(server);
    c.desktop_layout_finish(server);
    if (comptime @hasDecl(@import("root"), "Host")) @import("native_layout_undo.zig").finish(server);
    @import("native_chip_order.zig").finish(server);
    // Release the compositor-owned preview image while graphics is alive.
    @import("native_snap_preview.zig").snap_preview_finish(server);
    if (backend) |output| output.finish.?(server) else _ = std.c.unlink(@ptrCast(&server.path));
    renderer.finish(server.graphics);
}

/// Without a `socket` nobody can ever connect: the login screen, which draws
/// and listens for itself.
pub export fn run_server(socket: ?[*:0]const u8, backend: ?*const Backend) c_int {
    const relative_trace = @import("native_relative_trace.zig");
    relative_trace.configure();
    defer relative_trace.report();
    const runtime = privateRuntime();
    // The headless backend's file is named after its socket.
    const name: []const u8 = if (socket) |given| std.mem.span(given) else if (backend != null) "native-private" else "";
    if (runtime == null or !validName(name)) {
        std.debug.print("require a private XDG_RUNTIME_DIR and socket name native-NAME\n", .{});
        return 2;
    }
    _ = c.umask(0o077);
    if (std.c.chdir(runtime.?) != 0 or (socket != null and exists(socket.?))) {
        std.debug.print("runtime unavailable or socket already exists\n", .{});
        return 1;
    }
    var server: Server = .{ .socket = socket, .backend = backend, .publish = if (backend == null) publishFile else null };
    // The name is at most 80 bytes.
    _ = std.fmt.bufPrintSentinel(&server.path, "{s}.argb", .{name}, 0) catch unreachable;
    _ = std.fmt.bufPrintSentinel(&server.temporary, "{s}.tmp", .{name}, 0) catch unreachable;
    if (backend == null and exists(@ptrCast(&server.path))) return 1;
    c.wl_array_init(&server.draws);
    c.wl_array_init(&server.draw_history);
    for ([_]*c.struct_wl_list{ &server.captures, &server.surfaces, &server.popups, &server.stack, &server.transactions, &server.output_bindings }) |list| c.wl_list_init(list);
    server.display = c.wl_display_create() orelse return 1;
    const loop = c.wl_display_get_event_loop(server.display);
    const signals = [_]?*c.struct_wl_event_source{
        c.wl_event_loop_add_signal(loop, @intCast(@backingInt(std.c.SIG.TERM)), stop, server.display),
        c.wl_event_loop_add_signal(loop, @intCast(@backingInt(std.c.SIG.INT)), stop, server.display),
    };
    if (backend == null) {
        server.request_frame = requestTick;
        server.frame_timer = c.wl_event_loop_add_timer(loop, headlessTick, &server);
    }
    if (initScene(&server) and (backend != null or server.frame_timer != null) and signals[0] != null and signals[1] != null and
        initProtocols(&server, backend == null))
    {
        serve(&server, backend);
    } else {
        std.debug.print("cannot initialize native output\n", .{});
        server.failed = 1;
    }
    for ([_]?*c.struct_wl_event_source{ server.render_idle, server.pacing_timer, server.frame_timer, signals[1], signals[0] }) |source| {
        if (source) |live| _ = c.wl_event_source_remove(live);
    }
    c.rediwm_scene_destroy(server.scene);
    c.wl_array_release(&server.draws);
    c.wl_array_release(&server.draw_history);
    c.wl_display_destroy(server.display);
    if (server.output) |output| _ = c.pixman_image_unref(output);
    return server.failed;
}
