// One window on a parent compositor. Its client objects live on the child
// server's single event loop.
const c = @import("native_scene");
const std = @import("std");
const frame = @import("native_nested_frame.zig");
const Slot = @import("native_nested_shm.zig").Slot;
const Server = c.struct_server;
const Seat = c.struct_seat;

pub const gpu = @hasDecl(c, "gpu_render");
const Dma = if (gpu) @import("native_nested_dma.zig").Output else struct {
    pub fn cancel(_: *@This(), _: ?*c.struct_wl_buffer) void {}
    pub fn draw(_: *@This(), _: *Server) ?*c.struct_wl_buffer {
        return null;
    }
};

pub const Nested = struct {
    parent: [*:0]const u8,
    host: ?*const c.struct_desktop_host,
    server: *Server = undefined,
    seat: *Seat = undefined,
    batches: c.struct_wl_list = .{},
    frame_receipts: usize = 0,
    display: ?*c.struct_wl_display = null,
    source: ?*c.struct_wl_event_source = null,
    registry: ?*c.struct_wl_registry = null,
    sync: ?*c.struct_wl_callback = null,
    frame: ?*c.struct_wl_callback = null,
    // Parent globals.
    compositor: ?*c.struct_wl_compositor = null,
    shm: ?*c.struct_wl_shm = null,
    shell: ?*c.struct_xdg_wm_base = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    scales: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    presentation: ?*c.struct_wp_presentation = null,
    // The window.
    surface: ?*c.struct_wl_surface = null,
    cursor_surface: ?*c.struct_wl_surface = null,
    viewport: ?*c.struct_wp_viewport = null,
    scale: ?*c.struct_wp_fractional_scale_v1 = null,
    role: ?*c.struct_xdg_surface = null,
    top: ?*c.struct_xdg_toplevel = null,
    width: c_int = 0,
    height: c_int = 0,
    preferred: u32 = 0,
    // Frames.
    slots: [2]Slot = @splat(.{}),
    submitted: ?*Slot = null,
    dma: ?*Dma = null,
    direct: ?*c.struct_wl_buffer = null,
    queued: ?*c.struct_wl_buffer = null,
    configured: bool = false,
    layout_changed: bool = false,
    dirty: bool = false,
    closed: bool = false,
    deferred: bool = false,
    rendering_tick: bool = false,
    redraw: bool = false,
    gpu_current: bool = false,

    pub fn from(server: *const Server) *Nested {
        return @ptrCast(@alignCast(server.backend.*.data.?));
    }

    pub fn flush(self: *Nested) bool {
        var mask: u32 = c.WL_EVENT_READABLE;
        const flushed = c.wl_display_flush(self.display);
        if (flushed < 0) {
            if (std.c.errno(flushed) != .AGAIN) return false;
            mask |= c.WL_EVENT_WRITABLE;
        }
        return c.wl_event_source_fd_update(self.source, mask) == 0;
    }
};

fn serverOf(data: ?*anyopaque) *Server {
    return @ptrCast(@alignCast(data.?));
}

fn nestedOf(data: ?*anyopaque) *Nested {
    return @ptrCast(@alignCast(data.?));
}

fn fail(server: *Server) void {
    std.debug.print("nested Wayland output failed\n", .{});
    c.desktop_session_failed(server);
}

export fn nested_flush(server: *Server) void {
    if (!Nested.from(server).flush()) fail(server);
}

export fn nested_cursor(cursor: *c.struct_cursor) void {
    const server: *Server = cursor.server;
    if (!cursor.inside or cursor.pointer == null or server.publish == null) return;
    const surface: ?*c.struct_surface = cursor.image;
    if (surface == null or surface.?.visual.buffer.*.image == null) {
        c.wl_pointer_set_cursor(cursor.pointer, cursor.parent_serial, null, 0, 0);
        return nested_flush(server);
    }
    var width: c_int = undefined;
    var height: c_int = undefined;
    c.rediwm_buffer_size(surface.?.visual.buffer, &width, &height);
    if (width <= 0 or height <= 0 or width > c.MAX_SIDE or height > c.MAX_SIDE) return;
    if (!showCursor(Nested.from(server), cursor, &surface.?.visual, width, height)) return fail(server);
    nested_flush(server);
}

fn showCursor(nested: *Nested, cursor: *const c.struct_cursor, visual: *const c.struct_scene_view, width: c_int, height: c_int) bool {
    if (nested.cursor_surface == null) nested.cursor_surface = c.wl_compositor_create_surface(nested.compositor);
    const target = nested.cursor_surface orelse return false;
    const image = visual.buffer.*.image;
    if (gpu and !c.gpu_materialize(image)) return false;
    // Each cursor commit has independent storage. Destroying the proxy
    // after commit never recycles its backing file while the parent reads.
    var slot: Slot = .{};
    defer slot.discard();
    if (!slot.allocate(nested.shm, width, height, c.WL_SHM_FORMAT_ARGB8888)) return false;
    const pixels = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, slot.words(), width * 4) orelse return false;
    c.pixman_image_composite32(c.PIXMAN_OP_SRC, image, visual.mask, pixels, 0, 0, 0, 0, 0, 0, width, height);
    _ = c.pixman_image_unref(pixels);
    c.wl_pointer_set_cursor(cursor.pointer, cursor.parent_serial, target, cursor.x, cursor.y);
    c.wl_surface_attach(target, slot.buffer, 0, 0);
    c.wl_surface_damage(target, 0, 0, width, height);
    c.wl_surface_commit(target);
    return true;
}

fn scaled(length: u32, scale: u32) c_int {
    const unit: u32 = c.SCALE_UNIT;
    return @intCast((length * scale + unit / 2) / unit);
}

// The parent controls logical size. A viewport presents the denser image
// at that size without changing the surface coordinate system used by input.
fn resize(server: *Server, width: c_int, height: c_int) void {
    const nested = Nested.from(server);
    if (width > c.MAX_SIDE or height > c.MAX_SIDE) return fail(server);
    const limit: u32 = @intCast(@divTrunc(@as(c_int, c.MAX_SIDE * c.SCALE_UNIT), @max(width, height)));
    const scale = @min(nested.preferred, limit);
    const mode: c.struct_output_mode = .{
        .width = scaled(@intCast(width), scale),
        .height = scaled(@intCast(height), scale),
        .scale = scale,
    };
    const initial = !nested.configured;
    const resized = width != server.logical.width or height != server.logical.height or scale != server.heads[0].mode.scale;
    if (resized and !c.output_layout(server, &mode, 1)) return fail(server);
    if (initial or resized) nested.layout_changed = true;
    nested.configured = true;
    if (!c.desktop_configure(server, nested.host)) return fail(server);
    if (resized) c.output_resized(server);
    if (initial and nested.host != null) c.seat_desktop_ready(nested.seat);
    @import("native_repaint_origin.zig").emit(server, .nested_output_resize);
    if (initial and server.failed == 0) {
        server.batch_frames = true;
        c.ready(server);
    }
}

const role_events: c.struct_xdg_surface_listener = .{ .configure = configure };
const top_events: c.struct_xdg_toplevel_listener = .{ .configure = size, .close = closed };
const shell_events: c.struct_xdg_wm_base_listener = .{ .ping = ping };
const scale_events: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = preferredScale };
const clock_events: c.struct_wp_presentation_listener = .{ .clock_id = clockId };
const registry_events: c.struct_wl_registry_listener = .{ .global = global, .global_remove = removed };
const sync_events: c.struct_wl_callback_listener = .{ .done = createWindow };

fn configure(data: ?*anyopaque, role: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    const server = serverOf(data);
    const nested = Nested.from(server);
    if (nested.closed or server.failed != 0) return;
    c.xdg_surface_ack_configure(role, serial);
    resize(server, if (nested.width > 0) nested.width else server.logical.width, if (nested.height > 0) nested.height else server.logical.height);
}

fn preferredScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, scale: u32) callconv(.c) void {
    const server = serverOf(data);
    const nested = Nested.from(server);
    if (nested.closed or server.failed != 0) return;
    nested.preferred = @max(scale, c.SCALE_UNIT);
    if (nested.configured) resize(server, server.logical.width, server.logical.height);
}

fn size(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32, _: [*c]c.struct_wl_array) callconv(.c) void {
    const nested = Nested.from(serverOf(data));
    nested.width = width;
    nested.height = height;
}

fn closed(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    const server = serverOf(data);
    Nested.from(server).closed = true;
    c.wl_display_terminate(server.display);
}

fn ping(_: ?*anyopaque, shell: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(shell, serial);
}

fn clockId(data: ?*anyopaque, _: ?*c.struct_wp_presentation, clock: u32) callconv(.c) void {
    const nested = nestedOf(data);
    if (!c.init_presentation(nested.server, clock)) fail(nested.server);
}

fn global(data: ?*anyopaque, registry: ?*c.struct_wl_registry, name: u32, raw: [*c]const u8, version: u32) callconv(.c) void {
    const nested = nestedOf(data);
    const interface: [*:0]const u8 = raw;
    if (nested.host) |host| host.bind.?(host.context, registry, name, raw, version);
    if (gpu) if (nested.dma == null and version >= 3 and is(interface, "zwp_linux_dmabuf_v1")) {
        nested.dma = Dma.bind(registry, name);
    };
    if (nested.presentation == null and is(interface, "wp_presentation")) {
        nested.presentation = @ptrCast(c.wl_registry_bind(registry, name, &c.wp_presentation_interface, @min(version, 2)));
        if (nested.presentation) |clock| _ = c.wp_presentation_add_listener(clock, &clock_events, nested);
    }
    c.pointer_bind(nested.seat, registry, name, raw);
    if (is(interface, "zwp_text_input_manager_v3")) c.text_bind_parent(nested.seat, registry, name);
    if (is(interface, "wp_cursor_shape_manager_v1")) c.cursor_bind(&nested.seat.cursor, registry, name);
    if (is(interface, "wl_seat")) c.seat_bind_parent(nested.seat, registry, name, version);
    if (nested.compositor == null and is(interface, "wl_compositor"))
        nested.compositor = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_compositor_interface, @min(version, 4)));
    if (nested.viewporter == null and is(interface, "wp_viewporter"))
        nested.viewporter = @ptrCast(c.wl_registry_bind(registry, name, &c.wp_viewporter_interface, 1));
    if (nested.scales == null and is(interface, "wp_fractional_scale_manager_v1"))
        nested.scales = @ptrCast(c.wl_registry_bind(registry, name, &c.wp_fractional_scale_manager_v1_interface, 1));
    if (nested.shm == null and is(interface, "wl_shm"))
        nested.shm = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_shm_interface, 1));
    if (nested.shell == null and is(interface, "xdg_wm_base")) {
        nested.shell = @ptrCast(c.wl_registry_bind(registry, name, &c.xdg_wm_base_interface, 1));
        if (nested.shell) |shell| _ = c.xdg_wm_base_add_listener(shell, &shell_events, null);
    }
}

fn is(interface: [*:0]const u8, name: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(interface), name);
}

fn removed(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
    c.seat_remove_parent(nestedOf(data).seat, name);
}

// The registry roundtrip has finished, so every parent global is known.
fn createWindow(data: ?*anyopaque, sync: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const server = serverOf(data);
    const nested = Nested.from(server);
    c.wl_callback_destroy(sync);
    nested.sync = null;
    if (!openWindow(server, nested)) fail(server);
}

fn openWindow(server: *Server, nested: *Nested) bool {
    if (nested.compositor == null or nested.shm == null or nested.shell == null) return false;
    nested.surface = c.wl_compositor_create_surface(nested.compositor);
    nested.seat.protocols.window = nested.surface;
    nested.seat.protocols.compositor = nested.compositor;
    if (nested.surface == null) return false;
    nested.preferred = c.SCALE_UNIT;
    if (nested.viewporter != null and nested.scales != null) {
        nested.viewport = c.wp_viewporter_get_viewport(nested.viewporter, nested.surface);
        nested.scale = c.wp_fractional_scale_manager_v1_get_fractional_scale(nested.scales, nested.surface);
        if (nested.viewport == null or nested.scale == null or
            c.wp_fractional_scale_v1_add_listener(nested.scale, &scale_events, server) != 0) return false;
    }
    if (nested.host) |host| host.attach.?(host.context, nested.surface);
    nested.role = c.xdg_wm_base_get_xdg_surface(nested.shell, nested.surface);
    if (nested.role == null) return false;
    nested.top = c.xdg_surface_get_toplevel(nested.role);
    if (nested.top == null) return false;
    _ = c.xdg_surface_add_listener(nested.role, &role_events, server);
    _ = c.xdg_toplevel_add_listener(nested.top, &top_events, server);
    c.xdg_toplevel_set_title(nested.top, "RediWM Native");
    c.xdg_toplevel_set_app_id(nested.top, if (nested.host != null) "rediwm-native-desktop" else "rediwm-native-nested");
    c.wl_surface_commit(nested.surface);
    return true;
}

fn dispatch(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const server = serverOf(data);
    const nested = Nested.from(server);
    if (mask & (c.WL_EVENT_ERROR | c.WL_EVENT_HANGUP) != 0 or
        (mask & c.WL_EVENT_READABLE != 0 and c.wl_display_dispatch(nested.display) < 0))
    {
        fail(server);
    } else if (server.failed == 0 and !nested.closed) {
        const sent = if (nested.dirty and server.render_idle == null) frame.present(server) else nested.flush();
        if (!sent) fail(server);
    }
    return 0;
}

// The server has changed into the validated private runtime directory.
fn isSocket(name: [*:0]const u8) bool {
    var info: c.struct_stat = undefined;
    return c.lstat(name, &info) == 0 and info.st_mode & c.S_IFMT == c.S_IFSOCK;
}

fn start(raw: [*c]Server) callconv(.c) bool {
    const server: *Server = raw;
    const nested = Nested.from(server);
    c.wl_list_init(&nested.batches);
    nested.server = server;
    server.publish = frame.present;
    server.request_frame = frame.requestFrame;
    server.defer_render = frame.deferRender;
    if (gpu) {
        server.render_direct = frame.renderDirect;
        server.gpu_ready = frame.gpuReady;
    }
    const initialized = c.seat_init(server);
    nested.seat = server.seat;
    if (!initialized or !isSocket(nested.parent)) return false;
    nested.display = c.wl_display_connect(nested.parent) orelse return false;
    nested.source = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(server.display), c.wl_display_get_fd(nested.display), c.WL_EVENT_READABLE, dispatch, server) orelse return false;
    nested.registry = c.wl_display_get_registry(nested.display);
    nested.sync = c.wl_display_sync(nested.display);
    return nested.registry != null and nested.sync != null and
        c.wl_registry_add_listener(nested.registry, &registry_events, nested) == 0 and
        c.wl_callback_add_listener(nested.sync, &sync_events, server) == 0 and nested.flush();
}

fn release(object: anytype, comptime destroy: anytype) void {
    if (object) |live| destroy(live);
}

fn finish(server: [*c]Server) callconv(.c) void {
    const nested = Nested.from(server);
    if (nested.source) |source| _ = c.wl_event_source_remove(source);
    c.seat_finish(nested.seat);
    frame.finishSubmissions(nested);
    release(nested.presentation, c.wp_presentation_destroy);
    release(nested.frame, c.wl_callback_destroy);
    release(nested.sync, c.wl_callback_destroy);
    if (nested.host) |host| host.unbind.?(host.context);
    release(nested.top, c.xdg_toplevel_destroy);
    release(nested.role, c.xdg_surface_destroy);
    release(nested.scale, c.wp_fractional_scale_v1_destroy);
    release(nested.scales, c.wp_fractional_scale_manager_v1_destroy);
    release(nested.viewport, c.wp_viewport_destroy);
    release(nested.viewporter, c.wp_viewporter_destroy);
    release(nested.cursor_surface, c.wl_surface_destroy);
    release(nested.surface, c.wl_surface_destroy);
    for (&nested.slots) |*slot| slot.discard();
    if (gpu) release(nested.dma, Dma.destroy);
    release(nested.shell, c.xdg_wm_base_destroy);
    release(nested.shm, c.wl_shm_destroy);
    release(nested.compositor, c.wl_compositor_destroy);
    release(nested.registry, c.wl_registry_destroy);
    if (nested.display) |display| {
        _ = c.wl_display_flush(display);
        c.wl_display_disconnect(display);
    }
}

pub export fn run_nested(parent: [*:0]const u8, socket: [*:0]const u8, host: ?*const c.struct_desktop_host) c_int {
    const name = std.mem.span(parent);
    if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null or std.mem.eql(u8, name, std.mem.span(socket)) or std.c.getenv("WAYLAND_SOCKET") != null) {
        std.debug.print("require distinct parent and child socket basenames and unset WAYLAND_SOCKET\n", .{});
        return 2;
    }
    var nested: Nested = .{ .parent = parent, .host = host };
    const backend: c.struct_native_output = .{
        .model = "Nested",
        .description = "RediWM virtual output",
        .single_nested_output = true,
        .data = &nested,
        .start = start,
        .finish = finish,
    };
    return c.run_server(socket, &backend);
}
