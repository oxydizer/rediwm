//! Classic linear row motion. Opening resets the previous gesture, and
//! subsequent target changes retain the sampled position and velocity.
const anim = @import("ui").anim;
const layout = @import("linear_layout.zig");

pub fn sample(scroll: *anim.Anim, now: i64, selected: u32, opening: bool, moving: *bool) i32 {
    const target: f32 = @floatFromInt(selected * layout.stride);
    if (opening) {
        scroll.* = .{ .to = target };
    } else if (scroll.to != target) {
        scroll.retargetTo(now, target, anim.curveFor(.switcher_scroll));
    }
    moving.* = !scroll.settled(now);
    if (!moving.*) scroll.* = .{ .to = target };
    return @intFromFloat(@round(scroll.value(now)));
}
