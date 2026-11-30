//! Proxy outputs for split displays (virtual_output.h).
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;

pub const Desc = extern struct {
    name: [*:0]const u8,
    description: ?[*:0]const u8 = null,
    index: c_int,
    count: c_int,
    width: c_int,
    height: c_int,
    scale: f32,
    origin_x: c_int,
    origin_y: c_int,
    capture_buffer: ?*const fn (*wlr.Output, *wlr.Buffer) callconv(.c) ?*wlr.Buffer = null,
};

extern fn rediwm_virtual_backend_create(loop: *wl.EventLoop) ?*wlr.Backend;
/// The owner of every proxy; destroy it after the last one.
pub fn createBackend(loop: *wl.EventLoop) !*wlr.Backend {
    return rediwm_virtual_backend_create(loop) orelse error.OutOfMemory;
}

extern fn rediwm_virtual_output_create(backend: *wlr.Backend, head: *wlr.Output, desc: *const Desc, allocator: ?*wlr.Allocator, renderer: ?*wlr.Renderer) ?*wlr.Output;
/// An enabled proxy of `head`, with nothing allocated.
pub fn create(backend: *wlr.Backend, head: *wlr.Output, desc: Desc, allocator: *wlr.Allocator, renderer: *wlr.Renderer) !*wlr.Output {
    return rediwm_virtual_output_create(backend, head, &desc, allocator, renderer) orelse error.OutOfMemory;
}

extern fn rediwm_virtual_output_is(output: *const wlr.Output) bool;
pub const isProxy = rediwm_virtual_output_is;
extern fn rediwm_virtual_output_head(proxy: *const wlr.Output) ?*wlr.Output;
pub const headOf = rediwm_virtual_output_head;
extern fn rediwm_virtual_output_set_origin(proxy: *wlr.Output, x: c_int, y: c_int) void;
/// Where the proxy starts in its Head (transformed device pixels), for the cursor.
pub const setOrigin = rediwm_virtual_output_set_origin;
extern fn rediwm_virtual_output_follow_cursor_lock(proxy: *wlr.Output) void;
pub const followCursorLock = rediwm_virtual_output_follow_cursor_lock;
extern fn rediwm_virtual_output_configure(proxy: *wlr.Output, state: *const wlr.Output.State) bool;
/// Commits enable, mode, scale or transform without allocating.
pub const configure = rediwm_virtual_output_configure;
