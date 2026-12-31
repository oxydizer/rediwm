const wlr = @import("wlroots");
const SceneOutput = @import("scene_outputs.zig").SceneOutput;
const Projection = @import("projection.zig").Projection;

extern var rediwm_scene_output_reblurs: u64;
/// Glass blurs the output pass re-took (stage 5c), for the performance stats.
pub const reblurs: *u64 = &rediwm_scene_output_reblurs;

/// `struct rediwm_pass_encode` (scene_pass.h): how a linear output's frames
/// reach its buffer.
pub const Encode = extern struct {
    /// HDR10 (PQ, BT.2020); else sRGB as displayed.
    pq: bool = false,
    tone_map: bool = false,
    /// cd/m² of SDR white under PQ.
    sdr_white: f32 = 0,
    /// Linear BT.2020 adjustment, column-major; all zero is the identity.
    adjust: [9]f32 = @splat(0),
};

pub const Renderer = opaque {
    extern fn rediwm_output_renderer_set_ribbons(renderer: *Renderer, enabled: bool) bool;
    pub const setRibbons = rediwm_output_renderer_set_ribbons;
    extern fn rediwm_output_renderer_create(renderer: *wlr.Renderer, allocator: *wlr.Allocator, loop: *@import("wayland").server.wl.EventLoop) ?*Renderer;
    pub const create = rediwm_output_renderer_create;
    extern fn rediwm_output_defer_if_busy(renderer: *Renderer, output: *wlr.Output) bool;
    pub const deferIfBusy = rediwm_output_defer_if_busy;
    extern fn rediwm_output_renderer_watch_surfaces(renderer: *Renderer, projection: *Projection, compositor: *wlr.Compositor) void;
    pub const watchSurfaces = rediwm_output_renderer_watch_surfaces;
    extern fn rediwm_output_renderer_enable_shapes(renderer: *Renderer) bool;
    pub const enableShapes = rediwm_output_renderer_enable_shapes;
    extern fn rediwm_output_renderer_enable_external(renderer: *Renderer) bool;
    pub const enableExternal = rediwm_output_renderer_enable_external;
    extern fn rediwm_output_renderer_enable_polygons(renderer: *Renderer) bool;
    pub const enablePolygons = rediwm_output_renderer_enable_polygons;
    extern fn rediwm_output_renderer_enable_backdrops(renderer: *Renderer) bool;
    pub const enableBackdrops = rediwm_output_renderer_enable_backdrops;
    extern fn rediwm_output_renderer_release_panorama(renderer: *Renderer) void;
    pub const releasePanorama = rediwm_output_renderer_release_panorama;
    extern fn rediwm_output_renderer_release_cover_flow(renderer: *Renderer) void;
    /// Frees the cover-flow card texture once the switcher has closed.
    pub const releaseCoverFlow = rediwm_output_renderer_release_cover_flow;
    extern fn rediwm_output_prompt_shutdown(renderer: *Renderer) bool;
    pub fn shutdownPrompt(renderer: *Renderer) void {
        if (!rediwm_output_prompt_shutdown(renderer)) {
            const std = @import("std");
            std.log.err("private GPU producer still live at shutdown; refusing device teardown", .{});
            std.process.exit(1);
        }
    }
    extern fn rediwm_output_renderer_destroy(renderer: ?*Renderer) void;
    pub const destroy = rediwm_output_renderer_destroy;
    extern fn rediwm_scene_output_build_state(renderer: *Renderer, projection: *Projection, output: *SceneOutput, state: *wlr.Output.State, panorama_wallpaper: ?*const @import("node.zig").Node) bool;
    pub const buildState = rediwm_scene_output_build_state;
    extern fn rediwm_output_buffer_texture(renderer: *Renderer, buffer: *@import("node.zig").Buffer) ?*wlr.Texture;
    pub const bufferTexture = rediwm_output_buffer_texture;
    extern fn rediwm_output_begin_pass(renderer: *Renderer, buffer: *wlr.Buffer, options: ?*const wlr.Renderer.BufferPassOptions) ?*wlr.RenderPass;
    pub const beginPass = rediwm_output_begin_pass;
    extern fn rediwm_scene_output_set_veil(renderer: *Renderer, output: *SceneOutput, alpha: f32) bool;
    pub const setVeil = rediwm_scene_output_set_veil;
    extern fn rediwm_scene_output_set_linear(renderer: *Renderer, output: *SceneOutput, on: bool) bool;
    pub const setLinear = rediwm_scene_output_set_linear;
    extern fn rediwm_scene_output_linear(renderer: *Renderer, output: *SceneOutput) bool;
    pub const linear = rediwm_scene_output_linear;
    extern fn rediwm_scene_output_sdr_copy(renderer: *Renderer, output: *SceneOutput) ?*wlr.Buffer;
    /// The last frame of a linear output as sRGB, for captures (null otherwise).
    pub const sdrCopy = rediwm_scene_output_sdr_copy;
    extern fn rediwm_scene_output_set_encode(renderer: *Renderer, output: *SceneOutput, encode: *const Encode) bool;
    pub const setEncode = rediwm_scene_output_set_encode;
};
