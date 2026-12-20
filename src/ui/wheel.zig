// Mouse-wheel acceleration: a fast run of notches moves further per notch.
// Shared by the shell's scroll containers and the notches forwarded to
// clients (`input/client_wheel.zig`), so both feel the same.
const WheelRate = @import("widget_toolkit").WheelRate;

pub const Accel = struct {
    /// 0 turns acceleration off; larger ramps harder once past the floor.
    gain: f32 = 1.0,
    /// Cap on the per-notch multiplier.
    max: f32 = 5.0,
};

/// Process-wide, like `theme.global`; pushed from `[input]`.
pub var accel: Accel = .{};

pub const Rate = struct {
    state: WheelRate = .{},

    pub fn multiplier(self: *Rate, notches: f32, now_ms: i64) f32 {
        const cfg = accel;
        return self.state.multiplier(notches, now_ms, cfg.gain, cfg.max);
    }
};
