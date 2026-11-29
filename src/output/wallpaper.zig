//! Output wallpaper.

const std = @import("std");
const Output = @import("../Output.zig");
const wlr = @import("wlroots");
const Wallpaper = @import("../server/wallpaper.zig").Wallpaper;
const log = std.log.scoped(.output);

// Scales the wallpaper to cover the output, cropping the overhanging axis
// so the image keeps its aspect ratio on any screen shape.
pub fn replaceWallpaper(output: *Output, image: Wallpaper) void {
    if (output.wallpaper) |node| node.node.destroy();
    output.wallpaper = output.server.background_tree.createSceneBuffer(null) catch |err| blk: {
        log.err("replaceWallpaper: could not create wallpaper node: {}", .{err});
        break :blk null;
    };
    if (output.wallpaper) |node| {
        node.setBuffer(image.buffer);
        node.setFilterMode(.bilinear);
    }
    output.syncWallpaper();
    output.wlr_output.scheduleFrame();
}

pub fn syncWallpaper(output: *Output) void {
    const node = output.wallpaper orelse return;
    const image = output.server.wallpaper orelse return;

    var box: wlr.Box = undefined;
    output.server.output_layout.getBox(output.wlr_output, &box);
    if (box.width <= 0 or box.height <= 0) return;

    image.attachCover(node, box);
}
