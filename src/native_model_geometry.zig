//! Explicit conversion at the native C ABI boundary. The model never imports
//! native_scene, and no host type is pointer-cast to a model rectangle.
const c = @import("native_scene");
const geometry = @import("desktop_model").geometry;
const Box = c.struct_rediwm_snap;

pub fn toModel(box: Box) geometry.Rect {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}
pub fn fromModel(box: geometry.Rect) Box {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

pub fn edgesFromMask(mask: u32) geometry.Edges {
    return .{
        .top = mask & c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 0,
        .bottom = mask & c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM != 0,
        .left = mask & c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 0,
        .right = mask & c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT != 0,
    };
}
pub fn edgesToMask(edges: geometry.Edges) u32 {
    return (if (edges.top) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP) else 0) |
        (if (edges.bottom) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM) else 0) |
        (if (edges.left) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT) else 0) |
        (if (edges.right) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT) else 0);
}

comptime {
    if (@sizeOf(Box) != 4 * @sizeOf(c_int) or @alignOf(Box) != @alignOf(c_int) or
        @offsetOf(Box, "x") != 0 or @offsetOf(Box, "y") != @sizeOf(c_int) or
        @offsetOf(Box, "width") != 2 * @sizeOf(c_int) or @offsetOf(Box, "height") != 3 * @sizeOf(c_int))
        @compileError("native snap ABI changed");
    if (c.XDG_TOPLEVEL_RESIZE_EDGE_TOP != 1 or c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM != 2 or
        c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT != 4 or c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT != 8)
        @compileError("native XDG resize edge values changed");
}

test "native geometry boundary preserves fields and all known edge bits" {
    const std = @import("std");
    const box: Box = .{ .x = -300, .y = 55, .width = 1280, .height = 720 };
    try std.testing.expectEqual(box, fromModel(toModel(box)));
    for (0..16) |mask| {
        const bits: u32 = @intCast(mask);
        try std.testing.expectEqual(bits, edgesToMask(edgesFromMask(bits)));
    }
}
