//! Scene transport for ribbon.Geometry. The caller owns the returned node and
//! its parent/lifecycle. Put it in an unclipped subtree when it extends outside
//! a clipped host. The renderer's optional ribbon program must be enabled first.
const sn = @import("../node.zig");
const ribbon = @import("ribbon.zig");

extern fn rediwm_ribbon_create(parent: *sn.Tree) ?*sn.Buffer;
pub const create = rediwm_ribbon_create;
extern fn rediwm_ribbon_update(node: *sn.Buffer, mesh: *const ribbon.Mesh, x: c_int, y: c_int, width: c_int, height: c_int) void;

pub fn present(node: *sn.Buffer, geometry: *const ribbon.Geometry) void {
    rediwm_ribbon_update(node, &geometry.mesh, geometry.x, geometry.y, geometry.width, geometry.height);
}

extern fn rediwm_ribbon_update_checked(node: *sn.Buffer, mesh: *const ribbon.Mesh, x: c_int, y: c_int, width: c_int, height: c_int) bool;

pub fn presentChecked(node: *sn.Buffer, geometry: *const ribbon.Geometry) bool {
    return rediwm_ribbon_update_checked(node, &geometry.mesh, geometry.x, geometry.y, geometry.width, geometry.height);
}

const Cutouts = @import("ui").paint.ProjectionCutouts;
extern fn rediwm_ribbon_set_cutouts(node: *sn.Buffer, faces: [*]const Cutouts.Face, count: usize, keep_tint: bool) void;

/// Rebase the popup's cutouts to this ribbon's box. The output renderer
/// applies its own scale and transform, just as it does for the mesh.
pub fn setCutouts(node: *sn.Buffer, popup: *sn.Buffer, cutouts: *const Cutouts, keep_tint: bool) void {
    if (node.dst_width <= 0 or node.dst_height <= 0) return;
    var rebased: Cutouts = .{};
    const w: f32 = @floatFromInt(node.dst_width);
    const h: f32 = @floatFromInt(node.dst_height);
    const sx: f32 = @as(f32, @floatFromInt(popup.dst_width)) / w;
    const sy: f32 = @as(f32, @floatFromInt(popup.dst_height)) / h;
    const x: f32 = @as(f32, @floatFromInt(popup.node.x - node.node.x)) / w;
    const y: f32 = @as(f32, @floatFromInt(popup.node.y - node.node.y)) / h;
    for (cutouts.slice(), rebased.faces[0..cutouts.count]) |face, *next| {
        next.* = .{
            .x = x + face.x * sx, .y = y + face.y * sy,
            .w = face.w * sx, .h = face.h * sy,
            .rx = face.rx * sx, .ry = face.ry * sy,
        };
    }
    rediwm_ribbon_set_cutouts(node, &rebased.faces, cutouts.count, keep_tint);
}
