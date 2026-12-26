const std = @import("std");
pub const RenderingBackend = enum { auto, vulkan, gles2 };
pub const PanModifier = enum { super, super_alt };
pub const TaskbarPosition = enum {
    top,
    bottom,
    left,
    right,

    pub fn vertical(self: TaskbarPosition) bool {
        return self == .left or self == .right;
    }
};
pub const TaskbarAlignment = enum { left, center, right };
pub const DockPosition = enum {
    top,
    bottom,
    left,
    right,

    pub fn vertical(self: DockPosition) bool {
        return self == .left or self == .right;
    }
};

pub const AccelProfile = enum {
    flat,
    bezier,
};

pub const AccelCurve = struct {
    pub const lut_size: usize = 256;

    p1: [2]f32,
    p2: [2]f32,
    max_speed: f32,
    lut: [lut_size]f32,

    pub fn init(first_point: [2]f32, second_point: [2]f32, max_speed: f32) AccelCurve {
        var curve: AccelCurve = .{
            .p1 = first_point,
            .p2 = second_point,
            .max_speed = if (max_speed > 0 and std.math.isFinite(max_speed)) max_speed else 10.0,
            .lut = undefined,
        };
        curve.computeLut();
        return curve;
    }

    pub fn sampleX(p1_x: f32, p2_x: f32, amount: f32) f32 {
        const one_minus_t = 1.0 - amount;
        return 3.0 * one_minus_t * one_minus_t * amount * p1_x +
            3.0 * one_minus_t * amount * amount * p2_x +
            amount * amount * amount;
    }

    pub fn sampleY(p1_y: f32, p2_y: f32, amount: f32) f32 {
        const one_minus_t = 1.0 - amount;
        return 3.0 * one_minus_t * one_minus_t * amount * p1_y +
            3.0 * one_minus_t * amount * amount * p2_y +
            amount * amount * amount;
    }

    pub fn solveT(p1_x: f32, p2_x: f32, target_x: f32) f32 {
        if (target_x <= 0.0) return 0.0;
        if (target_x >= 1.0) return 1.0;

        var t_low: f32 = 0.0;
        var t_high: f32 = 1.0;
        for (0..32) |_| {
            const t_mid = (t_low + t_high) * 0.5;
            const x_mid = sampleX(p1_x, p2_x, t_mid);
            if (x_mid < target_x) {
                t_low = t_mid;
            } else {
                t_high = t_mid;
            }
        }
        return (t_low + t_high) * 0.5;
    }

    pub fn computeLut(self: *AccelCurve) void {
        for (0..lut_size) |i| {
            const target_x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(lut_size - 1));
            const parameter = solveT(self.p1[0], self.p2[0], target_x);
            const y = sampleY(self.p1[1], self.p2[1], parameter);
            self.lut[i] = @max(0.0, y);
        }
    }

    /// Compositor multiplier on libinput's already accelerated relative
    /// motion. Absolute input and the unaccelerated client deltas bypass it.
    pub fn multiplier(self: *const AccelCurve, profile: AccelProfile, dx: f64, dy: f64) f64 {
        switch (profile) {
            .flat => return 1.0,
            .bezier => {
                const speed: f32 = @floatCast(std.math.hypot(dx, dy));
                return @floatCast(self.lookup(speed / self.max_speed));
            },
        }
    }

    pub fn lookup(self: *const AccelCurve, norm_speed: f32) f32 {
        if (!std.math.isFinite(norm_speed) or norm_speed <= 0.0) {
            return self.lut[0];
        }
        if (norm_speed >= 1.0) {
            return self.lut[lut_size - 1];
        }
        const scaled = norm_speed * @as(f32, @floatFromInt(lut_size - 1));
        const idx: usize = @intFromFloat(scaled);
        if (idx >= lut_size - 1) {
            return self.lut[lut_size - 1];
        }
        const frac = scaled - @as(f32, @floatFromInt(idx));
        return self.lut[idx] * (1.0 - frac) + self.lut[idx + 1] * frac;
    }
};

pub const CanvasEdgeScrollSpeed = enum { slow, normal, fast };
pub const FocusZoom = enum { keep, boost, camera };
/// When focus scrolls a strip (niri's names): never center the column, center
/// one wider than the screen, or always center it.
pub const ScrollCenter = enum { never, on_overflow, always };
pub const SwitcherStyle = enum { linear, circular, cover_flow };
/// Where a dialog's primary action sits (`ui/widgets/dialog_footer.zig`).
pub const DialogButtonOrder = @import("ui").widgets.dialog_footer.Order;

/// How server-decorated windows offer minimize, maximize and tiling: the
/// titlebar buttons, or the control band round the frame
/// (docs/plans/border-window-controls.md).
pub const WindowControls = enum { buttons, border };

/// Taskbar window preview size (`effects/laser.zig` `presetSpec`).
pub const PreviewSize = enum { compact, balanced, detailed, quarter_max };

/// How a projected surface appears (`effects/laser_motion.zig`): grown out of
/// its trigger, or revealed from the trigger's side by a scan line.
pub const ProjectionOpening = enum { grow, scan_in };
/// When the beam moves at rest: never, one pass after opening, a pass now
/// and then, or passes back to back.
pub const ProjectionMotion = enum { off, open_close, periodic, always };
/// What a pass is: a scan line across the surface, a dot tracing its outline, or both.
pub const ProjectionMotionStyle = enum { scan, trace, both };
/// A popup's background material (`effects/popup_material.zig`): drifting
/// smoke, frosted glass over the blurred backdrop, or clear air.
pub const PopupMaterial = enum { smoke, frosted, clear };
/// Static material presets supported by the taskbar.
pub const TaskbarMaterial = enum { frosted, clear };

pub const MiniMapPosition = enum { bottom_right, bottom_center, bottom_left };

pub const LidAction = enum {
    /// Turn off the built-in display (legacy policy hides it only when docked).
    display_off,
    /// Lock, and turn off the built-in display.
    lock,
    /// Suspend through the session power service, honoring lock-before-sleep.
    @"suspend",
    /// Power off through the session power service. A lid already closed
    /// when the lid switch appears (login, VT return) never powers off.
    power_off,
    /// Leave the built-in display on and inhibit logind lid handling.
    ignore,
};

pub const InputMethod = enum { none, fcitx, ibus };

test "relative motion multiplier shares flat and linear bezier profiles" {
    const curve = AccelCurve.init(.{ 1.0 / 3.0, 1.0 / 3.0 }, .{ 2.0 / 3.0, 2.0 / 3.0 }, 8.0);
    try std.testing.expectEqual(@as(f64, 1.0), curve.multiplier(.flat, 2, 0));
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), curve.multiplier(.bezier, 2, 0), 0.00001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.625), curve.multiplier(.bezier, 3, 4), 0.00001);
    try std.testing.expectEqual(@as(f64, 1.0), curve.multiplier(.bezier, 8, 0));
    try std.testing.expectEqual(@as(f64, 0.0), curve.multiplier(.bezier, 0, 0));
}
