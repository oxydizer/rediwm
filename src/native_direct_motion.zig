// Keep sub-24.8 movement between physical relative events, but never
// reapply motion rejected by a constraint, an output clamp or an external warp.
const c = @import("native_scene");
const Motion = c.struct_direct_motion;
const Fixed = c.wl_fixed_t;

pub export fn direct_motion_begin(motion: *Motion, free: bool, current_x: Fixed, current_y: Fixed, dx: f64, dy: f64, x: *f64, y: *f64) void {
    // An absolute relocation (e.g. a client warp) starts a fresh sequence.
    if (!free or !motion.valid or motion.last_x != current_x or motion.last_y != current_y) {
        motion.remainder_x = 0;
        motion.remainder_y = 0;
    }
    x.* = c.wl_fixed_to_double(current_x) + dx + motion.remainder_x;
    y.* = c.wl_fixed_to_double(current_y) + dy + motion.remainder_y;
}

pub export fn direct_motion_end(motion: *Motion, free: bool, x: f64, y: f64, requested_x: Fixed, requested_y: Fixed, actual_x: Fixed, actual_y: Fixed) void {
    // x and y have already been clamped to a connected output. Carry only
    // the fixed-point rounding error, not an unreachable displacement.
    motion.* = .{
        .valid = free,
        .last_x = actual_x,
        .last_y = actual_y,
        .remainder_x = if (free and actual_x == requested_x) x - c.wl_fixed_to_double(actual_x) else 0,
        .remainder_y = if (free and actual_y == requested_y) y - c.wl_fixed_to_double(actual_y) else 0,
    };
}
