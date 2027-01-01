//! Retain a layout-space sector by value. A slot may outlive the seat's draw rows.
const c = @import("native_scene");
pub fn resolve(s: c.struct_desktop_sector, box: c.struct_rediwm_snap, selected: bool, aspect: f64) c.struct_rediwm_clip {
    const sector: @import("switcher/layout.zig").Sector = .{ .x = s.x, .y = s.y, .width = s.width, .height = s.height, .arc = .{ .center = s.arc.center, .radii = s.arc.radii, .axis = s.arc.axis, .half_angle = s.arc.half_angle } };
    const spec: c.struct_rediwm_clip_spec = .{ .width = box.width, .height = box.height, .sector = s.arc, .border = if (selected) 2 else 1 + s.intensity, .border_color = s.border_color, .sector_texture_height = @import("switcher/layout.zig").previewHeight(sector, aspect) };
    return c.rediwm_clip_resolve(.{ .scale = 1 }, @floatFromInt(box.x), @floatFromInt(box.y), &spec);
}
