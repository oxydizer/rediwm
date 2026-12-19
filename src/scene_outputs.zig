//! Per-output state besides the output itself (scene_outputs.h).
const wlr = @import("wlroots");

pub const WallpaperFog = extern struct {
    pub const wave_count = 5;
    ripples: [wave_count][4]f32 = @splat(@splat(0)),
    wave_frames: [wave_count][4]f32 = @splat(@splat(0)),
    wave_light: [4]f32 = @splat(0),
    extent: [2]f32 = .{ 0, 0 },
    phase: f32 = 0,
    center: [2]f32 = .{ 0, 0 },
    displacement: [2]f32 = .{ 0, 0 },
};

pub const SceneOutput = opaque {
    extern fn rediwm_scene_output_set_wallpaper_fog(output: *SceneOutput, node: ?*const @import("node.zig").Node, fog: ?*const WallpaperFog) void;
    pub const setWallpaperFog = rediwm_scene_output_set_wallpaper_fog;
    extern fn rediwm_scene_output_wallpaper_fog_visible(output: *const SceneOutput) bool;
    pub const wallpaperFogVisible = rediwm_scene_output_wallpaper_fog_visible;
    extern fn rediwm_scene_output_destroy(output: *SceneOutput) void;
    pub const destroy = rediwm_scene_output_destroy;
    extern fn rediwm_scene_output_needs_frame(output: *const SceneOutput) bool;
    /// Whether anything asks for a frame: the output itself, or damage not yet committed.
    pub const needsFrame = rediwm_scene_output_needs_frame;
    extern fn rediwm_scene_output_has_pending_damage(output: *const SceneOutput) bool;
    pub const hasPendingDamage = rediwm_scene_output_has_pending_damage;
    extern fn rediwm_scene_output_hold_glass(output: *SceneOutput, held: bool) void;
    pub const holdGlass = rediwm_scene_output_hold_glass;
    extern fn rediwm_scene_output_direct_scanout(output: *const SceneOutput) bool;
    /// Whether the last built frame scanned a client buffer out directly.
    pub const directScanout = rediwm_scene_output_direct_scanout;
    extern fn rediwm_scene_output_set_tearing_buffers(output: *SceneOutput, wanted: bool) void;
    /// Draw the next frames into buffers the display can flip asynchronously.
    pub const setTearingBuffers = rediwm_scene_output_set_tearing_buffers;
    extern fn rediwm_scene_output_async_swapchain(output: *const SceneOutput) bool;
    /// Whether the current swapchain was made for asynchronous flips.
    pub const asyncSwapchain = rediwm_scene_output_async_swapchain;
    extern fn rediwm_scene_output_set_panorama(output: *SceneOutput, view: ?*const @import("world/panorama.zig").View) void;
    pub const setPanorama = rediwm_scene_output_set_panorama;
    pub const DesktopLayers = [3]*const @import("node.zig").Node;
    extern fn rediwm_scene_output_set_cube_layers(output: *SceneOutput, layers: ?*const DesktopLayers) void;
    pub const setCubeLayers = rediwm_scene_output_set_cube_layers;
    extern fn rediwm_scene_output_set_cover_flow(output: *SceneOutput, flow: ?*const @import("switcher/cover_flow.zig").Flow) void;
    /// The cover-flow switcher's cards on this output; null ends it.
    pub const setCoverFlow = rediwm_scene_output_set_cover_flow;
    extern fn rediwm_scene_output_damage_whole(output: *SceneOutput) void;
    /// Repaints all of the output and asks for a frame.
    pub const damageWhole = rediwm_scene_output_damage_whole;
};

pub const SceneOutputs = opaque {
    extern fn rediwm_scene_outputs_create(layout: *wlr.OutputLayout) ?*SceneOutputs;
    /// Outputs follow `layout`: they take its positions as it changes.
    pub fn create(layout: *wlr.OutputLayout) !*SceneOutputs {
        return rediwm_scene_outputs_create(layout) orelse error.OutOfMemory;
    }
    extern fn rediwm_scene_outputs_destroy(outputs: ?*SceneOutputs) void;
    pub const destroy = rediwm_scene_outputs_destroy;
    extern fn rediwm_scene_output_create(outputs: *SceneOutputs, output: *wlr.Output, layout_output: ?*wlr.OutputLayout.Output) ?*SceneOutput;
    pub fn createOutput(outputs: *SceneOutputs, output: *wlr.Output, layout_output: ?*wlr.OutputLayout.Output) !*SceneOutput {
        return rediwm_scene_output_create(outputs, output, layout_output) orelse error.OutOfMemory;
    }
    extern fn rediwm_scene_outputs_get(outputs: *SceneOutputs, output: *wlr.Output) ?*SceneOutput;
    pub const get = rediwm_scene_outputs_get;
};
