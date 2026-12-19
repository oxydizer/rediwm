//! Per-button feedback for controls painted directly into a window. Step with
//! the host's current layout before painting; damage is in window coordinates.
const std = @import("std");
const anim = @import("anim.zig");
const button = @import("widgets/button.zig");
const surface = @import("interaction_surface.zig");
const repaint = @import("repaint.zig");
const theme = @import("theme.zig");
const relief = @import("relief.zig");

pub const Rect = button.Rect;

pub const Step = struct { changed: bool = false, active: bool = false };

/// Shared with retained buttons. The input and renderer keep authority over
/// focus, selection and press. Only a visible adaptive bevel needs frames.
pub fn stepElevation(curve: *anim.Anim, now: i64, variant: button.Variant, state: button.State, tokens: theme.Theme) Step {
    if (!button.adaptiveReliefEligible(variant, state) or tokens.button_relief == .flat or
        tokens.relief_depth <= 0 or (tokens.relief_light[3] <= 0 and tokens.relief_dark[3] <= 0))
    {
        const changed = curve.to != 0 or curve.value(now) != 0;
        if (curve.active() or curve.to != 0) curve.cancel(0);
        return .{ .changed = changed };
    }
    const target: f32 = if (state.pointer == .hover) 1 else 0;
    const configured = anim.curveFor(.taskbar_hover);
    if (curve.to != target) {
        curve.retargetTo(now, target, configured);
    } else if (!curve.active()) {
        return .{};
    } else if (!std.meta.eql(curve.curve, configured)) {
        curve.continueFrom(now, curve.value(now), target, curve.velocity(now), configured);
    }
    const changed = curve.sampleChanged(now, anim.rasterAlphaQuantum());
    const active = !curve.settled(now);
    if (!active) curve.cancel(target);
    return .{ .changed = changed, .active = active };
}

pub const Control = struct {
    state: button.State = .{},
    elevation: anim.Anim = .{},
    bounds: ?repaint.Rect = null,
};

pub const Frame = struct {
    now: i64,
    panel: Rect,
    clip: Rect,
    pointer: ?struct { x: f32, y: f32 },
    damage: repaint.Region = .{},
    active: bool = false,
    relief_pad: f32,

    /// Boxes and clip are local to panel. Negative window coordinates mean
    /// pointer leave, even when a button sits within glow reach of the origin.
    pub fn init(now: i64, panel: Rect, x: f64, y: f64) Frame {
        var raised = theme.global;
        raised.relief_depth *= button.hoverDepthFactor(1);
        const spec = relief.Spec.from(raised, 1);
        return .{
            .now = now,
            .relief_pad = if (raised.button_relief != .flat and spec.enabled()) spec.reach() else 0,
            .panel = panel,
            .clip = .{ .x = 0, .y = 0, .w = panel.w, .h = panel.h },
            .pointer = if (x >= 0 and y >= 0) .{ .x = @floatCast(x - panel.x), .y = @floatCast(y - panel.y) } else null,
        };
    }

    pub fn update(self: *Frame, control: *Control, box: ?Rect, variant: button.Variant, base: button.State) void {
        const visible = if (box) |rect| button.intersectRect(rect, self.clip) else null;
        if (visible == null or visible.?.w <= 0 or visible.?.h <= 0) {
            if (control.bounds) |old| self.damage.add(old);
            control.* = .{};
            return;
        }
        const rect = box.?;
        const area = visible.?;
        const tokens = theme.global;
        var state = base;
        if (self.pointer) |pointer| {
            if (state.pointer == .idle and pointer.x >= area.x and pointer.x < area.x + area.w and
                pointer.y >= area.y and pointer.y < area.y + area.h) state.pointer = .hover;
            if (state.pointer != .disabled and button.proximityGlowVisible(tokens)) {
                const sample = surface.sampleButtonProximity(rect, pointer.x, pointer.y, self.clip, tokens.border_glow_reach);
                state.proximity_distance = sample.distance;
                state.proximity_x = sample.x;
                state.proximity_y = sample.y;
            }
        }
        const step = stepElevation(&control.elevation, self.now, variant, state, tokens);
        self.active = self.active or step.active;
        state.hover_elevation = if (!step.active) control.elevation.to else if (step.changed) control.elevation.value(self.now) else control.state.hover_elevation;
        const pad = if (variant == .secondary) self.relief_pad else 0;
        const lower_pad = if (theme.button_underglow.enabled) @max(pad, @import("widgets/button_underglow.zig").reach) else pad;
        const painted = button.intersectRect(.{ .x = rect.x - pad, .y = rect.y - pad, .w = rect.w + 2 * pad, .h = rect.h + pad + lower_pad }, self.clip);
        const bounds = repaint.Rect.around(self.panel.x + painted.x, self.panel.y + painted.y, painted.w, painted.h);
        // Showing a control is a host layout change. Merely learning its
        // initial resting bounds adds no pointer damage.
        const moved = if (control.bounds) |old| !std.meta.eql(old, bounds) else false;
        if (moved) self.damage.add(control.bounds.?);
        if (moved or !std.meta.eql(state, control.state)) self.damage.add(bounds);
        control.bounds = bounds;
        control.state = state;
    }
};

test {
    _ = @import("button_interaction_tests.zig");
}
