//! Classic owns the cache lifetime, while the toolkit owns plate geometry
//! and rasterization. Native can retain an independent cache.
const shared = @import("ui").chrome_plate;
const gpa = @import("main.zig").gpa;
const chrome = @import("chrome.zig");
const shape = @import("ui").window_shape;

pub const geometry = shared.geometry;
pub const width = shared.width;
pub const titleRight = shared.titleRight;
pub const polygon = shared.polygon;
pub const right = shared.right;
pub const distance = shared.distance;
pub const Mask = shared.Mask;
pub const outlineKey = shared.outlineKey;
pub const color = shared.color;

pub var kept: Mask = .{};

pub fn mask(outline: shape.Resolved, frame_width: i32, state: chrome.ChromeState, height: usize) !*const Mask {
    return shared.mask(&kept, gpa, outline, frame_width, state, height);
}

pub fn deinit() void {
    shared.deinit(&kept, gpa);
}
