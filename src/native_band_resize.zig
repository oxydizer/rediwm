//! Resize targets for the native window frame.
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;

pub fn flags(fx: f64, fy: f64, b: Box, depth: i32, header: i32, outside_only: bool) u32 {
    const edges = @import("resize.zig").detectResizeEdges(fx, fy, b.width, b.height, depth + header, depth, depth, outside_only) orelse return 0;
    return (if (edges.left) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT) else 0) |
        (if (edges.right) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT) else 0) |
        (if (edges.top) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP) else 0) |
        (if (edges.bottom) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM) else 0);
}

pub fn windowGap(server: *const c.struct_server) u32 {
    const host = server.desktop_input orelse return 0;
    return if (host.*.window_gap) |gap| gap(host.*.context) else 0;
}

/// Border controls normally own the painted rim. Without a gutter,
/// reserve a narrow target on the inner edge of a manual half.
pub fn innerEdge(s: *c.struct_surface, box: Box, depth: i32, header: i32, x: f64, y: f64) u32 {
    if (s.maximized or s.fullscreen or (s.tile != 1 and s.tile != 2)) return 0;
    const left = s.tile == 1;
    if (!@import("desktop_model").magnetic.zeroGapInnerRim(left, windowGap(s.server), box, depth, header, x, y)) return 0;
    return if (left) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
}

/// Only the opposing edge can claim the gap beside a manual half.
/// A corner or the painted rim of the next window keeps its own input.
pub fn inInnerGap(s: *c.struct_surface, box: Box, x: f64, edges: u32) bool {
    const gap: f64 = @floatFromInt(windowGap(s.server));
    const width: f64 = @floatFromInt(box.width);
    return if (s.tile == 1)
        edges == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT and x >= width and x < width + gap
    else
        edges == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT and x >= -gap and x < 0;
}
