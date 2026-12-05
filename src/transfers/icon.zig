//! The Transfers taskbar icon: a quiet arrow when nothing runs; a progress
//! ring in the accent around it while transfers run, whose arc is their
//! combined progress; pause bars and a muted ring when all are paused. A dot
//! asks for attention: a conflict waits (accent) or a transfer failed
//! (danger).
const ui_paint = @import("ui").paint;
const theme = @import("ui").theme;
const glyphs = @import("glyphs.zig");
const Server = @import("../Server.zig");
const Summary = @import("model.zig").Summary;

pub fn paint(renderer: *ui_paint.Renderer, server: *Server, x: f32, y: f32, size: f32, color: [4]f32) void {
    const client = server.transfers orelse return glyphs.strokes(renderer, x, y, size, &glyphs.arrow_down, 2, color);
    paintSummary(renderer, client.model.summary(), x, y, size, color);
}

pub fn paintSummary(renderer: *ui_paint.Renderer, summary: Summary, x: f32, y: f32, size: f32, color: [4]f32) void {
    const tokens = theme.global;
    const unit = size / 24;
    if (summary.active == 0) {
        // Only sharing: the arrow points the other way.
        glyphs.strokes(renderer, x, y, size, if (summary.seeding > 0) &glyphs.arrow_up else &glyphs.arrow_down, 2, color);
    } else {
        var track = color;
        track[3] *= 0.22;
        var arc = if (summary.all_paused) color else tokens.accent;
        if (summary.all_paused) arc[3] *= 0.6;
        // An unknown total still shows a ring, so running reads as running.
        glyphs.ring(renderer, x + 12 * unit, y + 12 * unit, 9 * unit, 2.2 * unit, summary.fraction orelse 0, track, arc);
        glyphs.strokes(renderer, x, y, size, if (summary.all_paused) &glyphs.ring_pause else &glyphs.ring_arrow, 2, color);
    }
    if (summary.attention or summary.failed > 0) {
        const dot = if (summary.attention) tokens.accent else tokens.danger;
        renderer.fillRect(x + 17 * unit, y + 1 * unit, 6 * unit, 6 * unit, .{ .color = dot, .radius = 3 * unit });
    }
}
