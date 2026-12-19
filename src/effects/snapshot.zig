//! GPU snapshots shared by window effects and the outgoing desktop face.
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const Output = @import("../Output.zig");
const SceneOutput = @import("../scene_outputs.zig").SceneOutput;

extern fn rediwm_output_snapshot(renderer: *@import("../scene_output.zig").Renderer, projection: *@import("../projection.zig").Projection, output: *@import("../scene_outputs.zig").SceneOutput, root: ?*sn.Node, layers: ?*const SceneOutput.DesktopLayers, box: wlr.Box, scale: f32, buffer: *wlr.Buffer, fence: ?*@import("../explicit_sync.zig").ReadFence, dest: *sn.Buffer) bool;

const Source = union(enum) { window: *sn.Node, desktop: SceneOutput.DesktopLayers };

pub fn capture(output: *Output, node: *sn.Buffer, box: wlr.Box, source: Source) !void {
    const server = output.server;
    const out = server.scene_outputs.get(output.wlr_output) orelse return error.NoOutput;
    const root = if (source == .window) source.window else null;
    const layers = if (source == .desktop) &source.desktop else null;
    // At most 8 Mi pixels per snapshot; oversized windows use a smaller raster.
    const area = @as(f32, @floatFromInt(box.width)) * @as(f32, @floatFromInt(box.height));
    const scale = @min(output.wlr_output.scale, @sqrt(8 * 1024 * 1024 / area));
    const width: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.width)) * scale))));
    const height: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.height)) * scale))));
    const formats = server.renderer.getTextureFormats(server.renderer.render_buffer_caps) orelse return error.NoFormat;
    const format = formats.get(0x34325241) orelse return error.NoFormat;
    const swapchain = try wlr.Swapchain.create(server.allocator, width, height, @constCast(format));
    defer swapchain.destroy();
    const buffer = try swapchain.acquire();
    defer buffer.unlock();
    if (!rediwm_output_snapshot(server.output_renderer, server.world.projection, out, root, layers, box, scale, buffer, server.read_fence, node)) return error.SnapshotFailed;
}
