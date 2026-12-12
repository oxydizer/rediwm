//! Wallpaper views on the available outputs.

const std = @import("std");
const wlr = @import("wlroots");
const c = @import("c_gfx");
const geometry = @import("../geometry.zig");
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;
const TileBuffer = @import("TileBuffer.zig");
const Desktop = @import("embedded.zig").Desktop;

pub fn syncWallpaperViews(self: *Desktop) void {
    var i: usize = 0;
    while (i < self.wallpaper_views.items.len) {
        const view = &self.wallpaper_views.items[i];
        if (!view.output.isAvailable()) {
            view.node.node.destroy();
            _ = self.wallpaper_views.swapRemove(i);
        } else i += 1;
    }
    var iterator = self.server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!output.isAvailable()) continue;
        var box: wlr.Box = undefined;
        self.server.output_layout.getBox(output.wlr_output, &box);
        if (box.width <= 0 or box.height <= 0) continue;
        const view = for (self.wallpaper_views.items) |*view| {
            if (view.output == output) break view;
        } else blk: {
            const node = self.wallpaper_tree.createSceneBuffer(null) catch continue;
            // The icon canvas covers only the primary. Even an empty wallpaper
            // has a destination box for the desktop menu on the other outputs.
            self.scene_data.attach(&node.node);
            self.wallpaper_views.append(a, .{ .output = output, .node = node, .box = box, .scale = 0 }) catch {
                node.node.destroy();
                continue;
            };
            break :blk &self.wallpaper_views.items[self.wallpaper_views.items.len - 1];
        };
        const scale = output.wlr_output.scale;
        if (view.box.width != box.width or view.box.height != box.height or view.scale != scale) view.revision = null;
        view.box = box;
        view.scale = scale;
        view.node.node.setPosition(box.x, box.y);
        view.node.setDestSize(box.width, box.height);
    }
    self.paintWallpapers();
}

/// Redraws a wallpaper view when its wallpaper or geometry changed.
pub fn paintWallpapers(self: *Desktop) void {
    const projection = self.server.world.projection;
    for (self.wallpaper_views.items) |*view| {
        if (view.revision == self.app.wallpaper_revision) continue;
        view.revision = self.app.wallpaper_revision;
        const image = self.app.wallpaper orelse {
            // No desktop wallpaper: the compositor's own shows through.
            view.node.setBuffer(null);
            projection.damageBuffer(view.node, null);
            continue;
        };
        const width = geometry.devicePixels(view.box.width, view.scale);
        const height = geometry.devicePixels(view.box.height, view.scale);
        if (width > 16384 or height > 16384) continue;
        // A static image the size of an output would only bloat the tile pool.
        const buffer = TileBuffer.create(width, height, false) catch |err| {
            log.warn("desktop wallpaper {d}x{d}: {}", .{ width, height, err });
            continue;
        };
        @memset(buffer.pixels, 0);
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(buffer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, width, height, width * 4);
        if (surface) |image_surface| {
            defer c.cairo_surface_destroy(image_surface);
            if (c.cairo_create(image_surface)) |cr| {
                c.cairo_scale(cr, view.scale, view.scale);
                @import("wallpaper.zig").render(image, cr, view.box.width, view.box.height);
                c.cairo_destroy(cr);
            }
            c.cairo_surface_flush(image_surface);
        }
        _ = projection.presentOwned(view.node, self.server.renderer, &buffer.base, null);
        buffer.base.drop();
    }
}
