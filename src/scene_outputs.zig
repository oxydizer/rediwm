//! Per-output state besides the output itself (scene_outputs.h): a target per
//! display (Head) and a view per monitor (Output) drawn into it.
const wlr = @import("wlroots");

pub const SceneTarget = opaque {
    extern fn rediwm_scene_target_destroy(target: *SceneTarget) void;
    /// Destroys the views on it first.
    pub const destroy = rediwm_scene_target_destroy;
    extern fn rediwm_scene_target_needs_frame(target: *const SceneTarget) bool;
    /// Whether anything asks for a frame: the output itself, or damage not yet committed.
    pub const needsFrame = rediwm_scene_target_needs_frame;
    extern fn rediwm_scene_target_has_pending_damage(target: *const SceneTarget) bool;
    pub const hasPendingDamage = rediwm_scene_target_has_pending_damage;
    extern fn rediwm_scene_target_direct_scanout(target: *const SceneTarget) bool;
    /// Whether the last built frame scanned a client buffer out directly.
    pub const directScanout = rediwm_scene_target_direct_scanout;
    extern fn rediwm_scene_target_set_tearing_buffers(target: *SceneTarget, wanted: bool) void;
    /// Draw the next frames into buffers the display can flip asynchronously.
    pub const setTearingBuffers = rediwm_scene_target_set_tearing_buffers;
    extern fn rediwm_scene_target_async_swapchain(target: *const SceneTarget) bool;
    /// Whether the current swapchain was made for asynchronous flips.
    pub const asyncSwapchain = rediwm_scene_target_async_swapchain;
    extern fn rediwm_scene_target_damage_whole(target: *SceneTarget) void;
    /// Repaints all of the display and asks for a frame.
    pub const damageWhole = rediwm_scene_target_damage_whole;
};

pub const WallpaperFog = extern struct {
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
    extern fn rediwm_scene_output_hold_glass(output: *SceneOutput, held: bool) void;
    pub const holdGlass = rediwm_scene_output_hold_glass;
    extern fn rediwm_scene_output_set_panorama(output: *SceneOutput, view: ?*const @import("world/panorama.zig").View) void;
    pub const setPanorama = rediwm_scene_output_set_panorama;
    extern fn rediwm_scene_output_set_cover_flow(output: *SceneOutput, flow: ?*const @import("switcher/cover_flow.zig").Flow) void;
    /// The cover-flow switcher's cards on this output; null ends it.
    pub const setCoverFlow = rediwm_scene_output_set_cover_flow;
    extern fn rediwm_scene_output_damage_whole(output: *SceneOutput) void;
    /// Repaints all of the output and asks for a frame.
    pub const damageWhole = rediwm_scene_output_damage_whole;
    extern fn rediwm_scene_output_set_device_origin(output: *SceneOutput, x: c_int, y: c_int) void;
    /// Where a split display's monitor starts in its buffer (transformed device pixels).
    pub const setDeviceOrigin = rediwm_scene_output_set_device_origin;
    extern fn rediwm_scene_output_device_rect(output: *const SceneOutput, box: *wlr.Box) void;
    /// The monitor's rectangle in its display's buffer.
    pub const deviceRect = rediwm_scene_output_device_rect;
};

pub const SceneOutputs = opaque {
    extern fn rediwm_scene_outputs_create(layout: *wlr.OutputLayout) ?*SceneOutputs;
    /// Outputs follow `layout`: they take its positions as it changes.
    pub fn create(layout: *wlr.OutputLayout) !*SceneOutputs {
        return rediwm_scene_outputs_create(layout) orelse error.OutOfMemory;
    }
    extern fn rediwm_scene_outputs_destroy(outputs: ?*SceneOutputs) void;
    pub const destroy = rediwm_scene_outputs_destroy;
    extern fn rediwm_scene_target_create(outputs: *SceneOutputs, output: *wlr.Output) ?*SceneTarget;
    /// The target of a display; fails without memory or explicit-sync timelines.
    pub fn createTarget(outputs: *SceneOutputs, output: *wlr.Output) !*SceneTarget {
        return rediwm_scene_target_create(outputs, output) orelse error.OutOfMemory;
    }
    extern fn rediwm_scene_output_create(outputs: *SceneOutputs, target: *SceneTarget, output: *wlr.Output, layout_output: ?*wlr.OutputLayout.Output) ?*SceneOutput;
    /// A view of `output` drawn into `target`.
    pub fn createOutput(outputs: *SceneOutputs, target: *SceneTarget, output: *wlr.Output, layout_output: ?*wlr.OutputLayout.Output) !*SceneOutput {
        return rediwm_scene_output_create(outputs, target, output, layout_output) orelse error.OutOfMemory;
    }
    extern fn rediwm_scene_outputs_get(outputs: *SceneOutputs, output: *wlr.Output) ?*SceneOutput;
    pub const get = rediwm_scene_outputs_get;
};
