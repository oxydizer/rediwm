// Rectangle operations shared by physical and nested damage tracking.
const Box = @import("native_scene").struct_rediwm_snap;

pub fn local(box: Box, area: Box) Box {
    const dx = @as(i64, area.x) - box.x;
    const dy = @as(i64, area.y) - box.y;
    const x = @max(0, dx);
    const y = @max(0, dy);
    const right = @min(box.width, dx + area.width);
    const bottom = @min(box.height, dy + area.height);
    if (right <= x or bottom <= y) return .{};
    return .{ .x = @intCast(x), .y = @intCast(y), .width = @intCast(right - x), .height = @intCast(bottom - y) };
}

pub fn include(bounds: *Box, box: Box) void {
    if (box.width == 0 or box.height == 0) return;
    if (bounds.width == 0) {
        bounds.* = box;
        return;
    }
    const right = @max(bounds.x + bounds.width, box.x + box.width);
    const bottom = @max(bounds.y + bounds.height, box.y + box.height);
    bounds.x = @min(bounds.x, box.x);
    bounds.y = @min(bounds.y, box.y);
    bounds.width = right - bounds.x;
    bounds.height = bottom - bounds.y;
}
