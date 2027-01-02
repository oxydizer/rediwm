//! Only test-vulkan can append a standalone tail strip. Installed strips
//! require the compositor-owned workspace controls and their scene draw.
const c = @import("native_scene");
const Vulkan = @import("native_vulkan.zig");

export fn replay_popup_strip(server: *c.struct_server, mesh: *const c.struct_rediwm_ribbon, box: c.struct_rediwm_snap) bool {
    const gpu = Vulkan.Graphics.from(server.graphics) orelse return false;
    if (gpu.disabled) return false;
    @import("native_vulkan_draw.zig").composeWithStrip(gpu, server, null, 0, .{ .mesh = mesh, .box = box }) catch return false;
    return true;
}

export fn replay_move_strip(server: *c.struct_server, id: u64, mesh: *const c.struct_rediwm_ribbon, box: c.struct_rediwm_snap) bool {
    const gpu = Vulkan.Graphics.from(server.graphics) orelse return false;
    if (gpu.disabled or id == 0) return false;
    @import("native_vulkan_draw.zig").composeWithStrip(gpu, server, null, 0, .{
        .map_id = id, .mesh = mesh, .box = box,
    }) catch return false;
    return true;
}
