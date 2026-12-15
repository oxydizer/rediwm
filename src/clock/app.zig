//! State and window lifecycle for the four Clock pages.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const i18n = @import("i18n");
const clock = @import("platform").clock;
const world = @import("world.zig");
const alerts = @import("alerts.zig");
const watch = @import("stopwatch.zig");
const controls = @import("controls.zig");
const layout = @import("layout.zig");
const input = @import("input.zig");
const dialog = @import("dialog.zig");
const menus = @import("menus.zig");
const a = std.heap.c_allocator;
const tr = i18n.tr;

pub const Page = enum { world, alarms, timer, stopwatch };
pub const Action = enum(usize) {
    add,
    undo,
    add_alarm,
    cancel,
    save,
    close,
    toggle_watch,
    lap,
    reset_watch,
    start,
    pause,
    resume_countdown,
    reset,
    restart,
    dismiss_timer,
};
pub const pages = [_]struct { label: i18n.Message, icon: ui.layout.IconId }{
    .{ .label = i18n.msg("World Clock"), .icon = .globe },
    .{ .label = i18n.msg("Alarms"), .icon = .notification },
    .{ .label = i18n.msg("Timer"), .icon = .hourglass },
    .{ .label = i18n.msg("Stopwatch"), .icon = .stopwatch },
};

pub const App = struct {
    w: i32 = 860,
    h: i32 = 670,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    px: f32 = -1,
    py: f32 = -1,
    animating: bool = false,
    clipboard_revision: u64 = 0,
    paste_requested: bool = false,
    clipboard: []u8 = &.{},
    preedit: [4096]u8 = undefined,
    preedit_len: usize = 0,
    page: Page = .world,
    places: world.World,
    client: alerts.Client,
    stopwatch: watch.Stopwatch = .{},
    duration: [3]u8 = .{ 0, 5, 0 },
    draft: alerts.Alarm = .{},
    dialog_kind: enum { none, alarm, confirm_close } = .none,
    panel: controls.Panel = .{},
    modal: controls.Panel = .{},
    menu: menus.Menu = .{},
    geometry: layout.Geometry = undefined,
    dialog_box: ui.cairo.Rect = undefined,
    items: [watch.max_laps]ui.layout.Widget = undefined,
    item_controls: [@max(world.max_rows, alerts.max_alarms)][2]ui.layout.Widget = undefined,
    offsets: [pages.len]f32 = @splat(0),
    initialized: bool = false,
    next_tick: ?i64 = null,
    bar_deadline: ?i64 = null,
    tooltip_at: ?i64 = null,
    tip: ?usize = null,
    message: []const u8 = "",
    notice_until: ?i64 = null,
    damage: ui.repaint.Region = .whole,

    pub fn init(init_data: std.process.Init) !App {
        return .{
            .places = try world.World.init(init_data.io, init_data.minimal.environ),
            .client = alerts.Client.init(init_data),
        };
    }
    pub fn deinit(self: *App) void {
        self.panel.deinit();
        self.modal.deinit();
        self.client.deinit();
        self.places.deinit();
        a.free(self.clipboard);
    }
    pub fn getTitle(_: *App) [*:0]const u8 {
        return i18n.trZ("Clock");
    }
    pub fn requestClose(self: *App) void {
        if (self.stopwatch.started_ns != null) {
            self.dialog_kind = .confirm_close;
            self.menu.close();
            dialog.build(self);
            self.invalidate();
        } else self.closed = true;
    }
    pub fn active(self: *App) *controls.Panel {
        return if (self.dialog_kind == .none) &self.panel else &self.modal;
    }
    pub fn invalidate(self: *App) void {
        self.dirty = true;
        self.damage = .whole;
    }
    pub fn repaint(self: *App, box: ui.cairo.Rect) void {
        self.damage.add(.around(box.x, box.y, box.w, box.h));
    }
    pub fn repaintPending(self: *const App) bool {
        return !self.damage.isEmpty();
    }
    pub fn setSuspended(self: *App, value: bool) void {
        self.suspended = value;
        if (value) self.cancelDrag() else if (self.initialized) self.refresh();
        self.invalidate();
    }
    pub fn refresh(self: *App) void {
        self.next_tick = null;
        if (self.dialog_kind == .alarm) {
            const now = c.time(null);
            self.draft.next_s = alerts.nextAlarm(self.draft, now);
            self.next_tick = clock.monotonicMs() + (std.time.s_per_min - @mod(now, std.time.s_per_min)) * std.time.ms_per_s;
            return;
        }
        if (self.page == .world and self.places.rows().len > 0) {
            self.next_tick = clock.monotonicMs() + self.places.update();
        }
        if (self.page == .timer and self.client.state.timer.mode == .running) {
            const left = self.client.state.timer.remainingMs();
            if (left > 0) self.next_tick = clock.monotonicMs() + 1 + @mod(left - 1, 1000);
        }
    }
    pub fn initialize(self: *App) void {
        if (self.initialized) return;
        self.initialized = true;
        self.themeChanged();
        if (self.places.load_failed) self.notice(tr("Could not load saved clocks"));
    }
    pub fn themeChanged(self: *App) void {
        self.places.regionChanged();
        self.relayout();
    }
    pub fn resize(self: *App, w: i32, h: i32) void {
        self.w = w;
        self.h = h;
        if (!self.initialized) return self.initialize();
        self.relayout();
    }
    fn relayout(self: *App) void {
        self.rebuild();
        if (self.dialog_kind != .none) dialog.build(self);
    }
    pub fn rebuild(self: *App) void {
        self.menu.close();
        self.tip = null;
        self.tooltip_at = null;
        if (self.panel.list) |list| self.offsets[@backingInt(self.page)] = ui.widgets.scroll_container.restingOffset(list);
        layout.build(self);
        self.refresh();
        self.invalidate();
    }
    pub fn navigate(self: *App, page: Page) void {
        self.menu.close();
        if (self.page != page) {
            if (self.panel.list) |list| self.offsets[@backingInt(self.page)] = ui.widgets.scroll_container.restingOffset(list);
            self.panel.deinit();
            self.page = page;
            self.preedit_len = 0;
            self.message = "";
            self.notice_until = null;
            self.rebuild();
        }
        self.panel.focus(&self.panel.nodes[@backingInt(page)]);
        self.invalidate();
    }
    pub fn notice(self: *App, msg: []const u8) void {
        self.message = msg;
        self.notice_until = clock.monotonicMs() + 4200;
        self.invalidate();
    }
    pub fn send(self: *App, cmd: alerts.Command) bool {
        if (!self.client.send(cmd)) {
            self.notice(tr("Could not schedule alert"));
            return false;
        }
        return true;
    }
    pub fn timerSeconds(self: *const App) u32 {
        return @as(u32, self.duration[0]) * 3600 + @as(u32, self.duration[1]) * 60 + self.duration[2];
    }
    pub fn action(self: *App, command: Action) void {
        switch (command) {
            .add => if (self.menu.kind == .search and self.menu.count > 0) menus.choose(self) else menus.search(self),
            .undo => menus.undo(self),
            .add_alarm => dialog.edit(self, null),
            .close => self.closed = true,
            .cancel => dialog.cancel(self),
            .save => dialog.save(self),
            .toggle_watch, .lap, .reset_watch => {
                const now = clock.monotonicNs();
                switch (command) {
                    .toggle_watch => self.stopwatch.toggle(now),
                    .lap => self.stopwatch.lap(now),
                    .reset_watch => self.stopwatch = .{},
                    else => unreachable,
                }
                if (command != .toggle_watch) if (self.panel.list) |list| ui.widgets.scroll_container.scrollBy(list, -std.math.floatMax(f32));
                self.rebuild();
            },
            .start => {
                if (self.timerSeconds() > 0) _ = self.send(.{ .start = self.timerSeconds() });
            },
            .pause => _ = self.send(.pause),
            .resume_countdown => _ = self.send(.resume_timer),
            .reset => {
                if (self.client.state.timer.mode == .idle) {
                    self.duration = @splat(0);
                    self.rebuild();
                } else _ = self.send(.reset);
            },
            .restart => _ = self.send(.restart),
            .dismiss_timer => _ = self.send(.dismiss_timer),
        }
        self.invalidate();
    }

    fn updateAlerts(self: *App) void {
        const timer = self.client.state.timer;
        if (timer.mode != .idle and timer.duration_s > 0) self.duration = .{ @intCast(timer.duration_s / 3600), @intCast(timer.duration_s / 60 % 60), @intCast(timer.duration_s % 60) };
        if (self.page == .timer or self.page == .alarms) self.rebuild() else self.invalidate();
    }
    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        return self.client.pollFds(fds);
    }
    pub fn pollReady(self: *App, fds: []const c.struct_pollfd) void {
        if (self.client.pollReady(fds)) self.updateAlerts();
    }
    fn fieldTracePanel(self: *const App) ?*const controls.Panel {
        if (!self.focused or self.suspended or !@import("app_kit").settings.textFieldFocusTrace() or
            !ui.anim.enabled() or ui.anim.reducedMotion()) return null;
        const panel = switch (self.dialog_kind) {
            .alarm => &self.modal,
            .none => if (self.page == .world) &self.panel else return null,
            .confirm_close => return null,
        };
        return if (panel.editing()) panel else null;
    }

    fn stepFieldTrace(self: *App, now: i64) void {
        const active_panel = self.fieldTracePanel();
        // A modal can cover an editor that still owns its dispatcher's focus.
        for ([_]*controls.Panel{ &self.panel, &self.modal }) |panel| {
            if (!panel.editing()) continue;
            const step = panel.dispatcher.stepFieldTrace(now, active_panel == panel);
            if (step.changed) self.repaint(controls.rect(panel.field.?));
        }
    }

    fn fieldTraceDeadline(self: *const App, now: i64) ?i64 {
        if (self.fieldTracePanel() == null) return null;
        return now + ui.anim.outline_tick_ms - @mod(now, ui.anim.outline_tick_ms);
    }

    pub fn onLoop(self: *App, now: i64) void {
        self.initialize();
        if (self.client.onLoop(now)) self.updateAlerts();
        self.stepFieldTrace(now);
        if (self.suspended) return;
        if (self.notice_until) |at| if (now >= at) {
            self.message = "";
            self.notice_until = null;
            self.invalidate();
        };
        if (self.tooltip_at) |at| if (now >= at) {
            self.tooltip_at = null;
            self.tip = input.hoveredNavigation(self);
            self.invalidate();
        };
        if (self.next_tick) |at| if (now >= at) {
            self.refresh();
            if (self.dialog_kind == .alarm) self.repaint(self.dialog_box) else if (self.page == .timer) self.repaint(self.geometry.display) else if (self.panel.list) |list| {
                for (list.children) |*item| {
                    const box = controls.rect(item);
                    if (box.y + box.h >= list.computed_y and box.y < list.computed_y + list.computed_height) self.repaint(box);
                }
            }
        };
        if (self.bar_deadline) |at| if (now >= at) self.invalidate();
        if (input.caretDue(self, now)) |box| self.repaint(box);
    }
    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        var wait = self.client.timeoutMs(now);
        if (!self.suspended) {
            for ([_]?i64{ self.next_tick, self.bar_deadline, self.tooltip_at, self.notice_until, input.caretDeadline(self, now), self.fieldTraceDeadline(now) }) |deadline| {
                if (deadline) |at| wait = @min(wait orelse std.math.maxInt(i64), @max(1, at - now));
            }
        }
        return wait;
    }
    pub fn frameDamage(self: *App) ui.repaint.Region {
        self.initialize();
        const now = ui.anim.nowMs();
        const step = ui.widgets.scroll_container.stepBars(&self.panel.root, now);
        self.bar_deadline = step.deadline;
        const running = self.page == .stopwatch and self.stopwatch.started_ns != null and self.dialog_kind == .none;
        if (running) self.repaint(self.geometry.display);
        if (step.active or self.bar_deadline != null or self.animating and !running) {
            if (self.panel.list) |list| self.repaint(controls.rect(list));
        }
        const panel = self.active();
        const moving = panel.dispatcher.caret.moving(now) and panel.editing();
        if (moving or self.animating and panel.editing()) self.repaint(controls.rect(panel.field.?));
        self.animating = running or step.active or moving;
        defer self.damage.clear();
        return self.damage;
    }

    pub const render = @import("paint.zig").render;
    pub const cancelDrag = input.cancelDrag;
    pub const pointerLeave = input.pointerLeave;
    pub const handleMotion = input.handleMotion;
    pub const handleAxis = input.handleAxis;
    pub const handleButton = input.handleButton;
    pub const cursorName = input.cursorName;
    pub const handleKey = input.handleKey;
    pub const keyRepeats = input.keyRepeats;
    pub const pasteText = input.pasteText;
    pub const clipboardText = input.clipboardText;
    pub const composition = input.composition;
    pub const commitComposition = input.commitComposition;
    pub const setPreedit = input.setPreedit;
};


test "the world search trace stops with lost focus, reduced motion or a hidden field" {
    const saved_enabled = ui.anim.enabled();
    const saved_reduced_motion = ui.anim.reducedMotion();
    defer ui.anim.setEnabled(saved_enabled);
    defer ui.anim.setReducedMotion(saved_reduced_motion);
    ui.anim.setEnabled(true);
    ui.anim.setReducedMotion(false);

    var self: App = .{ .places = undefined, .client = undefined };
    defer self.panel.deinit();
    self.panel.fieldAt(&self, controls.box(0, 0, 250, 40), true);
    self.panel.finish();
    self.panel.focus(self.panel.field);
    const tick = ui.anim.outline_tick_ms;

    try std.testing.expectEqual(@as(?i64, null), self.fieldTraceDeadline(0));
    self.focused = true;
    try std.testing.expectEqual(@as(?i64, tick), self.fieldTraceDeadline(0));
    self.stepFieldTrace(0);
    const start = self.panel.dispatcher.field_trace_phase;
    try std.testing.expect(start != null);
    self.stepFieldTrace(tick);
    try std.testing.expect(start != self.panel.dispatcher.field_trace_phase);

    self.focused = false;
    self.stepFieldTrace(2 * tick);
    try std.testing.expectEqual(@as(?f32, null), self.panel.dispatcher.field_trace_phase);
    self.focused = true;
    ui.anim.setReducedMotion(true);
    try std.testing.expectEqual(@as(?i64, null), self.fieldTraceDeadline(0));
    ui.anim.setReducedMotion(false);
    self.dialog_kind = .alarm;
    try std.testing.expectEqual(@as(?i64, null), self.fieldTraceDeadline(0));
    self.dialog_kind = .none;
    self.suspended = true;
    try std.testing.expectEqual(@as(?i64, null), self.fieldTraceDeadline(0));
}


test "the focused alarm label traces instead of the covered World Clock search" {
    const saved_enabled = ui.anim.enabled();
    const saved_reduced_motion = ui.anim.reducedMotion();
    defer ui.anim.setEnabled(saved_enabled);
    defer ui.anim.setReducedMotion(saved_reduced_motion);
    ui.anim.setEnabled(true);
    ui.anim.setReducedMotion(false);

    var self: App = .{ .places = undefined, .client = undefined, .focused = true };
    defer self.panel.deinit();
    defer self.modal.deinit();
    self.panel.fieldAt(&self, controls.box(0, 0, 250, 40), true);
    self.panel.finish();
    self.panel.focus(self.panel.field);
    self.stepFieldTrace(0);
    try std.testing.expect(self.panel.dispatcher.field_trace_phase != null);

    self.dialog_kind = .alarm;
    self.modal.fieldAt(&self, controls.box(10, 50, 250, 40), false);
    const stepper = &self.modal.nodes[self.modal.count];
    self.modal.stepper(&self, controls.box(10, 10, 100, 30), 0, 0, 23);
    self.modal.finish();
    self.modal.focus(stepper);
    const tick = ui.anim.outline_tick_ms;
    self.stepFieldTrace(tick);
    try std.testing.expectEqual(@as(?f32, null), self.panel.dispatcher.field_trace_phase);
    try std.testing.expectEqual(@as(?i64, null), self.fieldTraceDeadline(tick));

    self.modal.focus(self.modal.field);
    self.stepFieldTrace(2 * tick);
    try std.testing.expectEqual(@as(?f32, null), self.panel.dispatcher.field_trace_phase);
    try std.testing.expect(self.modal.dispatcher.field_trace_phase != null);
    try std.testing.expectEqual(@as(?i64, 3 * tick), self.fieldTraceDeadline(2 * tick));

    self.focused = false;
    self.stepFieldTrace(3 * tick);
    try std.testing.expectEqual(@as(?f32, null), self.modal.dispatcher.field_trace_phase);
    try std.testing.expectEqual(@as(?i64, null), self.fieldTraceDeadline(3 * tick));
}
