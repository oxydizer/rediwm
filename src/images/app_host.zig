//! What the app kit's window host asks of Images beyond input and drawing: the
//! loaders it waits on, repainting only what pointer motion changed, touchpad
//! swipes between pictures, and handing focus back to Files.

const std = @import("std");
const wl = @import("app_kit").wayland.client.wl;
const c = @import("c_gfx");
const ui = @import("ui");
const Region = ui.repaint.Region;
const App = @import("app.zig").App;

/// Takes what the loaders finished and steps the filmstrip's animations.
pub fn onLoop(self: *App, now: i64) void {
    self.sync();
    stepFilenameTrace(self, now);
    self.stepAnimations(now);
}

pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
    fds[0] = .{ .fd = self.loader.fds[0], .events = c.POLLIN, .revents = 0 };
    fds[1] = .{ .fd = self.thumbnail_loader.fds[0], .events = c.POLLIN, .revents = 0 };
    fds[2] = .{ .fd = if (self.operation) |operation| operation.fds[0] else -1, .events = c.POLLIN, .revents = 0 };
    return 3;
}

/// Save As routes keystrokes directly to the filename until the dialog closes
/// or a save starts. No other Images dialog has an editable field.
fn filenameTraceAllowed(self: *const App) bool {
    return self.focused and !self.suspended and !self.closed and self.dialog == .save and
        self.operation == null and @import("app_kit").settings.textFieldFocusTrace() and
        ui.anim.enabled() and !ui.anim.reducedMotion();
}

fn stepFilenameTrace(self: *App, now: i64) void {
    const phase: ?f32 = if (filenameTraceAllowed(self)) ui.anim.outlinePhase(now) else null;
    if (phase == self.filename_trace_phase) return;
    self.filename_trace_phase = phase;
    if (self.dialog == .save) {
        const field = self.filenameRect();
        self.pointer_damage.add(.around(field.x, field.y, field.w, field.h));
    }
}

pub fn timeoutMs(self: *App, now: i64) ?i64 {
    const other: ?i64 = if (self.animationTimeout(now)) |wait| wait else null;
    if (!filenameTraceAllowed(self)) return other;
    const period = ui.anim.outline_tick_ms;
    const trace_wait = period - @mod(now, period);
    return if (other) |wait| @min(wait, trace_wait) else trace_wait;
}

test "Save As focus trace damages only the filename and sleeps without focus or motion" {
    var app: App = .{
        .paths = &.{},
        .selected = 0,
        .loader = undefined,
        .thumbnail_loader = undefined,
        .dirty = false,
        .dialog = .save,
        .focused = true,
    };
    const was_enabled = ui.anim.enabled();
    const was_reduced = ui.anim.reducedMotion();
    defer ui.anim.setEnabled(was_enabled);
    defer ui.anim.setReducedMotion(was_reduced);
    ui.anim.setEnabled(true);
    ui.anim.setReducedMotion(false);

    const now = ui.anim.outline_tick_ms;
    stepFilenameTrace(&app, now);
    const first = app.filename_trace_phase;
    try std.testing.expect(first != null);
    try std.testing.expectEqual(@as(?i64, now), timeoutMs(&app, now));
    const field = app.filenameRect();
    const damage = frameDamage(&app);
    try std.testing.expect(!damage.full);
    try std.testing.expectEqual(@as(usize, 1), damage.len);
    try std.testing.expectEqual(ui.repaint.Rect.around(field.x, field.y, field.w, field.h), damage.slice()[0]);
    stepFilenameTrace(&app, now + 1);
    try std.testing.expect(!repaintPending(&app));
    stepFilenameTrace(&app, 2 * now);
    try std.testing.expect(app.filename_trace_phase != first);

    app.focused = false;
    stepFilenameTrace(&app, 2 * now);
    try std.testing.expectEqual(@as(?f32, null), app.filename_trace_phase);
    try std.testing.expectEqual(@as(?i64, null), timeoutMs(&app, 2 * now));
    app.focused = true;
    ui.anim.setReducedMotion(true);
    try std.testing.expectEqual(@as(?i64, null), timeoutMs(&app, 2 * now));
}

pub fn setSuspended(self: *App, suspended: bool) void {
    self.suspended = suspended;
}

/// Pointer motion changed something small; the host draws it with the next
/// display frame rather than at the pointer's rate.
pub fn repaintPending(self: *const App) bool {
    return self.toolbar_dirty or !self.pointer_damage.isEmpty();
}

/// What the next frame draws differently: everything, or only the toolbar
/// strip and the items whose proximity glow moved.
pub fn frameDamage(self: *App) Region {
    var damage: Region = .{};
    if (self.dirty) damage = .whole else {
        if (self.toolbar_dirty) damage.add(.{ .x = 0, .y = 0, .w = self.w, .h = @intFromFloat(@ceil(self.toolbarBottom())) });
        for (self.pointer_damage.slice()) |area| damage.add(area);
    }
    self.toolbar_dirty = false;
    self.pointer_damage.clear();
    return damage;
}

pub fn keyboardLeave(self: *App) void {
    self.filename.interruptClicks();
    self.filename_drag = false;
}

pub fn pointerLeave(self: *App) void {
    keyboardLeave(self);
    self.swipe.reset();
    self.handleMotion(-1, -1);
}

pub fn handleAxisSource(self: *App, source: wl.Pointer.AxisSource) void {
    if (self.axis_source != source) self.swipe.reset();
    self.axis_source = source;
}

/// The wheel zooms the picture or scrolls the filmstrip under it. A finger's
/// motion over the picture is also collected for a swipe.
pub fn handleAxis(self: *App, dx: f64, dy: f64) void {
    const over_filmstrip = self.overFilmstrip();
    if (self.axis_source == .finger and !over_filmstrip) {
        if (dx != 0) self.swipe.add(true, dx);
        if (dy != 0) self.swipe.add(false, dy);
        self.handleScroll(dy);
    } else self.handleScroll(if (dy == 0 and over_filmstrip) dx else dy);
}

pub fn handleAxisStop(self: *App, horizontal: bool) void {
    if (self.axis_source != .finger) return;
    const swipe = self.swipe.stop(horizontal) orelse return;
    if (swipe.direction) |direction| self.perform(if (direction == .back) .previous else .next);
}

/// A preview Files opened sends focus back to it on closing.
pub fn returnFocusAppId(self: *const App) ?[*:0]const u8 {
    return if (self.return_focus) "rediwm-files" else null;
}

/// Files reads the activation token from our stdout, written only on closing.
pub fn returnFocusToken(_: *App, token: []const u8) void {
    var buffer: [4096]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "{s}\n", .{token}) catch return;
    var offset: usize = 0;
    while (offset < line.len) {
        const written = c.write(1, line.ptr + offset, line.len - offset);
        if (written < 0 and std.posix.errno(written) == .INTR) continue;
        if (written <= 0) break;
        offset += @intCast(written);
    }
}
