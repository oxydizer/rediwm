//! Drives the lantern cursor (`files/terminal/lantern.zig`) from RediTerm's
//! frames. It is off by default, and follows the animation settings.
const ui = @import("ui");
const App = @import("app.zig").App;
const paint = @import("../files/terminal/paint.zig");
const tc = @import("../files/terminal/model.zig").c;

/// Called for each frame once the caret's position is known. Adds what the
/// effect changes to the frame, and asks for another while it fades.
pub fn framed(self: *App, session: *tc.FT, tab: u32, region: *ui.repaint.Region) void {
    if (self.lantern_preference.on and ui.anim.enabled() and !ui.anim.reducedMotion()) {
        const cursor = if (self.focused and !self.suspended) paint.Cursor.get(session) else null;
        const metrics = self.metrics;
        self.lantern.step(ui.key_repeat.nowMs(), .{
            .tab = tab,
            .rows = self.rows,
            .cols = self.cols,
            .cell_w = metrics.cell_w,
            .cell_h = metrics.cell_h,
        }, if (cursor) |shown| .{
            .row = shown.row,
            .col = shown.col,
            .box = shown.box(metrics, self.frame_caret orelse shown.rest(metrics)),
        } else null);
    } else self.lantern.extinguish();
    self.lantern.addDamage(region, @import("app.zig").pad, self.gridTop());
    if (self.lantern.active()) self.animating = true;
}
