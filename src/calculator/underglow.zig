//! Experimental accent glow just below a Calculator key. The key's paint and
//! hit box are not changed, and no animation runs once the opacity settles.
const c = @import("c_gfx");
const anim = @import("ui").anim;

const fade_ms = 120;
const reach = 6; // logical px below the key
const span = 0.90; // fraction of the key width
const peak_opacity = 0.76;

pub const Fade = struct {
    curve: anim.Anim = .{ .property = .opacity },

    pub const Sample = struct { opacity: f32, animating: bool };

    pub fn sample(self: *Fade, now: i64, visible: bool) Sample {
        const target: f32 = if (visible) 1 else 0;
        if (self.curve.to != target) self.curve.retarget(now, target, fade_ms, .out_cubic);
        const animating = !self.curve.settled(now);
        if (!animating and self.curve.active()) self.curve.cancel(target);
        return .{ .opacity = self.curve.value(now), .animating = animating };
    }
};

pub fn paint(cr: *c.cairo_t, x: f64, bottom: f64, width: f64, accent: [4]f32, opacity: f32) void {
    if (opacity <= 0 or accent[3] <= 0 or width <= 0) return;
    const gradient = c.cairo_pattern_create_radial(0, 0, 0, 0, 0, 1) orelse return;
    defer c.cairo_pattern_destroy(gradient);

    const alpha = accent[3] * opacity * peak_opacity;
    c.cairo_pattern_add_color_stop_rgba(gradient, 0, accent[0], accent[1], accent[2], alpha);
    c.cairo_pattern_add_color_stop_rgba(gradient, 0.35, accent[0], accent[1], accent[2], alpha * 0.55);
    c.cairo_pattern_add_color_stop_rgba(gradient, 0.70, accent[0], accent[1], accent[2], alpha * 0.12);
    c.cairo_pattern_add_color_stop_rgba(gradient, 1, accent[0], accent[1], accent[2], 0);

    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, x + width / 2, bottom);
    c.cairo_scale(cr, width * span / 2, reach);
    c.cairo_set_source(cr, gradient);
    c.cairo_rectangle(cr, -1, 0, 2, 1);
    c.cairo_fill(cr);
}
