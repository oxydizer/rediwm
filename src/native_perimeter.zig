//! Shared check for the Classic mesh and its translated ribbon ABI.
const std = @import("std");

pub fn valid(m: anytype) bool {
    if (m.edge != 1 or m.count < 8 or m.count > 256 or m.count % 2 != 0) return false;
    const strength = m.vertices[0][3];
    if (!(strength > 0 and strength <= 1)) return false;
    for (m.vertices[0..m.count], 0..) |v, i| {
        if (!(v[0] >= 0 and v[0] <= 1 and v[1] >= 0 and v[1] <= 1 and
            v[2] == @as(f32, @floatFromInt(i % 2)) and v[3] == strength)) return false;
    }
    return std.mem.eql(f32, &m.vertices[0], &m.vertices[m.count - 2]) and
        std.mem.eql(f32, &m.vertices[1], &m.vertices[m.count - 1]);
}
