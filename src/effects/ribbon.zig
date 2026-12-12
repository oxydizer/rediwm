//! Mesh geometry shared by the window move glow and the resize, minimize and
//! laser passes. Vertices use the caller's coordinate space; enclose() fits
//! them into the box a scene node presents.
const std = @import("std");
pub const Preset = @import("config").effects.Preset;
pub const Point = struct { x: f32, y: f32 };
/// A move glow whose movement stopped fades out fully within this many
/// milliseconds.
pub const stop_fade_ms: u32 = 450;
pub const Mesh = extern struct {
    count: u32 = 0,
    vertices: [256][4]f32 = @splat(@splat(0)),
    color: [4]f32 = @splat(0),
    core_color: [4]f32 = @splat(0),
    edge: u32 = 0,
    fade: [2]f32 = .{ 1, 1 },
    /// Laser projection passes (`laser.Pass`); unused by other modes.
    motion: [4]f32 = .{ -1, -1, -1, 0 },
    collapse: f32 = 0,

    pub fn setColors(self: *Mesh, preset: Preset) void {
        self.color = preset.color orelse @import("ui").theme.shellPalette().accent;
        self.core_color = preset.core_color orelse .{
            std.math.lerp(self.color[0], 1, 0.75),
            std.math.lerp(self.color[1], 1, 0.75),
            std.math.lerp(self.color[2], 1, 0.75),
            self.color[3],
        };
        self.color[3] *= preset.opacity;
        self.core_color[3] *= preset.opacity;
    }
};
pub const Geometry = struct {
    mesh: Mesh = .{},
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 1,
    height: i32 = 1,

    /// Enclose every vertex (including the glow) before publishing damage.
    pub fn enclose(self: *Geometry) void {
        if (self.mesh.count == 0) return;
        var low: Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
        var high: Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
        for (self.mesh.vertices[0..self.mesh.count]) |vertice| {
            low.x = @min(low.x, vertice[0]);
            low.y = @min(low.y, vertice[1]);
            high.x = @max(high.x, vertice[0]);
            high.y = @max(high.y, vertice[1]);
        }
        self.x = @intFromFloat(@floor(low.x) - 1);
        self.y = @intFromFloat(@floor(low.y) - 1);
        self.width = @intFromFloat(@ceil(high.x) + 1 - @as(f32, @floatFromInt(self.x)));
        self.height = @intFromFloat(@ceil(high.y) + 1 - @as(f32, @floatFromInt(self.y)));
        for (self.mesh.vertices[0..self.mesh.count]) |*vertice| {
            vertice[0] = (vertice[0] - @as(f32, @floatFromInt(self.x))) / @as(f32, @floatFromInt(self.width));
            vertice[1] = (vertice[1] - @as(f32, @floatFromInt(self.y))) / @as(f32, @floatFromInt(self.height));
        }
    }
};
