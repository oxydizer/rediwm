//! Taskbar, tooltips, overlays and menu actions.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const watcher = @import("desktop/watcher.zig");
const auth_enabled = @import("native_options").auth;
const Bar = @import("taskbar/native.zig");
const Host = @import("native_desktop.zig").Host;
const from = Host.from;
const powerFailure = Host.powerFailure;
const captureReport = Host.captureReport;
const recordingReport = Host.recordingReport;

pub fn panelStep(context: ?*anyopaque, width: c_int, height: c_int, revision: u64, box: [*c]native.struct_panel_box, delay: [*c]c_int) callconv(.c) bool {
    const self = from(context);
    if (self.bar.picker.open and !self.pickerStillValid()) self.bar.dismiss();
    // The first paint after a login, a session switch or an unlock.
    self.power_policy.update(self);
    self.updateNetworkAuthorization();
    self.updateSourceAuthorization();
    self.bar.tray.authorize(native.desktop_hardware_active(self.server));
    var recording_delay: c_int = 0;
    if (self.recording.step(@import("platform").clock.monotonicMs(), &recording_delay)) self.bar.dirty = true;
    const changed = self.bar.step(self.server, width, height, revision, @ptrCast(box), @ptrCast(delay), box.*.repaint_probe);
    if (recording_delay > 0 and (delay.* == 0 or recording_delay < delay.*)) delay.* = recording_delay;
    return changed;
}

pub fn tooltipTarget(self: *Host) ?@import("taskbar/native_tooltip.zig").Target {
    if (!self.screenshot.active() or (self.bar.picker.open and !self.pickerStillValid())) return null;
    return self.bar.captureTooltip();
}

pub fn tooltipStep(context: ?*anyopaque, box: [*c]native.struct_osd_box, head: [*c]u32, delay: [*c]c_int) callconv(.c) bool {
    const self = from(context);
    const changed = self.tooltip.step(self.tooltipTarget(), ui.anim.nowMs(), @ptrCast(delay));
    const bounds = self.tooltip.box;
    box.* = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height };
    head.* = if (self.tooltip.target) |target| target.head else 0;
    return changed;
}

pub fn tooltipPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    return from(context).tooltip.paint(pixels);
}

pub fn tooltipVisible(context: ?*anyopaque) callconv(.c) bool {
    const self = from(context);
    return self.tooltip.visibleFor(self.tooltipTarget());
}

pub fn osdStep(context: ?*anyopaque, box: [*c]native.struct_osd_box, head: [*c]u32, delay: [*c]c_int) callconv(.c) bool {
    const self = from(context);
    var room = if (self.bar.visible) self.bar.work else self.bar.output;
    head.* = 0;
    // A choice for an app is confirmed where its window is.
    if (self.osd.state) |state| if (state.kind == .app_choice and self.app_choice_area.head != 0) {
        const area = self.app_choice_area;
        head.* = area.head;
        room = .{ .x = area.x, .y = area.y, .width = area.width, .height = area.height };
    };
    const changed = self.osd.step(room, ui.anim.nowMs(), @ptrCast(delay));
    const bounds = self.osd.box;
    box.* = .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height };
    return changed;
}

pub fn osdPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    return from(context).osd.paint(pixels);
}

pub fn panelVisibility(context: ?*anyopaque, visible: bool) callconv(.c) void {
    const self = from(context);
    const bar = &self.bar;
    const changed = bar.visible != visible;
    bar.visible = visible;
    if (!visible) {
        bar.slide.cancel();
        bar.chip_preview.cancel();
        bar.chip_drag = null;
        bar.pressed = 0;
        if (!bar.picker.open and !(bar.window_menu.xdg and bar.window_menu.open and bar.window_menu.valid(self.server))) bar.dismiss();
        bar.notices.box = .{};
        bar.notices.pointer = null;
        bar.notices.pressed = null;
    }
    // Locked and fullscreen-covered scenes never publish a stale
    // anchored preview, even if a D-Bus notification arrives mid-frame.
    self.notifications.setPresentation(!visible, bar.menuOpen(), !visible);
    if (changed) {
        bar.dirty = true;
        if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    }
}

pub fn windowGridEnabled(context: ?*anyopaque) callconv(.c) bool {
    const self = from(context);
    const prefs = if (self.preferences) |*p| &p.compositor else return false;
    return prefs.window_grid orelse (prefs.window_controls == .border);
}

pub fn windowGridMotion(context: ?*anyopaque, x: f64, y: f64, initial: bool) callconv(.c) bool {
    const self = from(context);
    const menu = &self.bar.window_menu;
    if (!menu.open or !menu.xdg) return false;
    const grid = if (menu.grid) |*g| g else return false;
    const enabled = if (self.preferences) |*p| p.compositor.window_grid_flick else false;
    if (!grid.flick(menu, self.server, x, y, initial, enabled)) return false;
    self.bar.dirty = true;
    _ = self.keys.syncMenu();
    return true;
}

pub fn showWindowMenu(context: ?*anyopaque, id: u64, x: i32, y: i32, raw: [*c]const native.struct_desktop_window_menu_geometry) callconv(.c) bool {
    const self = from(context);
    const bar = &self.bar;
    const geom: *const native.struct_desktop_window_menu_geometry = raw orelse return false;
    if (bar.menuOpen() or !bar.window_menu.showKind(self.server, id, .{ .x = x, .y = y, .height = geom.anchor_height }, bar.position, .{ .x = geom.x, .y = geom.y, .width = geom.width, .height = geom.height }, geom.head, geom.grid)) return false;
    self.text_paste.cancel();
    bar.layoutMenu();
    bar.dirty = true;
    _ = self.keys.syncMenu();
    return true;
}

pub fn xdgWindowMenu(context: ?*anyopaque, head: [*c]u32) callconv(.c) u64 {
    const self = from(context);
    const window_menu = &self.bar.window_menu;
    if (!window_menu.xdg or !window_menu.open or !window_menu.valid(self.server)) return 0;
    head[0] = window_menu.head;
    return window_menu.id;
}

pub fn dismissXdgWindowMenu(context: ?*anyopaque) callconv(.c) void {
    const self = from(context);
    if (!self.bar.window_menu.xdg or !self.bar.window_menu.open) return;
    self.bar.dismiss();
    _ = self.keys.syncMenu();
}

pub fn menuOpen(context: ?*anyopaque) callconv(.c) bool {
    return from(context).bar.menuOpen();
}

pub fn menuVisible(context: ?*anyopaque) callconv(.c) bool {
    const self = from(context);
    if (self.bar.picker.open and !self.pickerStillValid()) return false;
    if (self.bar.window_menu.xdg and self.bar.window_menu.open and !self.bar.window_menu.valid(self.server)) return false;
    return self.bar.menuVisible();
}

pub fn menuOverlayPaint(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, scale: f32) callconv(.c) bool {
    const self = from(context);
    return self.bar.activeMenu() == .start and self.bar.start.paintCards(pixels, width, height, scale);
}

pub fn menuPreviewCards(context: ?*anyopaque, x: c_int, y: c_int, width: c_int, height: c_int, out: [*c]native.struct_desktop_preview_card, capacity: usize) callconv(.c) usize {
    const self = from(context);
    if (out == null or capacity == 0 or self.bar.activeMenu() != .start or !self.bar.menuVisible()) return 0;
    return self.bar.start.previewCards(.{ .x = x, .y = y, .width = width, .height = height }, out[0..@min(capacity, self.bar.start.painted_previews.len)]);
}

pub fn chipPreviewStep(context: ?*anyopaque, box: [*c]native.struct_osd_box, delay: [*c]c_int) callconv(.c) bool {
    const self = from(context);
    const preview = &self.bar.chip_preview;
    const changed = preview.step(&self.bar, self.server, ui.anim.nowMs(), @ptrCast(delay));
    box.* = .{ .x = preview.box.x, .y = preview.box.y, .width = preview.box.width, .height = preview.box.height };
    return changed;
}

pub fn chipPreviewPaint(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, scale: f32) callconv(.c) bool {
    const bar = &from(context).bar;
    return bar.chip_preview.paint(bar, pixels, width, height, scale);
}

pub fn chipPreviewCard(context: ?*anyopaque, out: [*c]native.struct_desktop_preview_card) callconv(.c) bool {
    const self = from(context);
    const card = self.bar.chip_preview.card(&self.bar, self.server);
    // The window changed its size since the panel was laid out, or may no
    // longer be shown: let the model catch up.
    if (self.bar.chip_preview.shown != 0 and (card == null or card.?.stale)) if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
    const box = (card orelse return false).box;
    out.* = .{ .id = card.?.id, .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    return true;
}

pub fn menuScrim(context: ?*anyopaque) callconv(.c) u32 {
    const bar = &from(context).bar;
    if (!bar.power_menu.open and !(bar.slide.leaving and bar.slide.menu == .power_menu)) return 0;
    return @import("taskbar/types.zig").Color.fromRgba(ui.theme.global.power_menu_backdrop).argb();
}

pub fn menuTipPaint(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, scale: f32) callconv(.c) bool {
    return from(context).bar.start.paintTip(pixels, width, height, scale);
}

pub fn panelPaint(context: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    from(context).bar.paint(pixels) catch return false;
    return true;
}

pub fn panelPaintPhysical(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, scale: f32) callconv(.c) bool {
    from(context).bar.paintAtScale(pixels, width, height, scale) catch return false;
    return true;
}

pub fn panelMotion(context: ?*anyopaque, x: f64, y: f64, inside: bool, changed: [*c]bool) callconv(.c) bool {
    const self = from(context);
    return self.bar.motion(self.server, x, y, inside, @ptrCast(changed));
}

pub fn panelDragging(context: ?*anyopaque) callconv(.c) bool {
    const drag = from(context).bar.chip_drag orelse return false;
    return drag.active;
}

pub fn panelKineticTarget(context: ?*anyopaque, out: [*c]native.struct_desktop_kinetic_target) callconv(.c) bool {
    const self = from(context);
    if (out == null) return false;
    out.* = .{ .popup = 0, .tree = 1, .geometry = 0, .panel = 0, .offset = 0 };
    if (!self.bar.menuVisible()) return false;
    var reason: u64 = 1;
    const target = switch (self.bar.activeMenu()) {
        .start => self.bar.start.kineticTarget(&reason),
        .notices => self.bar.notices.kineticTarget(&reason),
        else => null,
    };
    out.* = target orelse {
        // On false, tree carries only the diagnostic refusal code.
        out.*.tree = reason;
        return false;
    };
    return true;
}

pub fn panelKineticScroll(context: ?*anyopaque, target: [*c]const native.struct_desktop_kinetic_target, delta: f64) callconv(.c) bool {
    const self = from(context);
    var live: native.struct_desktop_kinetic_target = undefined;
    if (target == null or !std.math.isFinite(delta) or @abs(delta) > 4096 or
        !panelKineticTarget(context, &live) or live.panel != target.*.panel or
        live.popup != target.*.popup or live.tree != target.*.tree or live.geometry != target.*.geometry or
        live.offset != target.*.offset) return false;
    const changed = switch (live.panel) {
        native.REDIWM_KINETIC_PANEL_START => self.bar.start.scroll(@floatCast(delta)),
        native.REDIWM_KINETIC_PANEL_NOTICES => self.bar.notices.wheel(@floatCast(delta)),
        else => false,
    };
    if (!changed) return false;
    self.bar.dirty = true;
    return true;
}

pub fn panelScroll(context: ?*anyopaque, delta: f64, discrete: i32) callconv(.c) bool {
    const self = from(context);
    const menu = self.bar.activeMenu();
    if (menu == .picker or menu == .workspace_menu) return true;
    const pixels = ui.widgets.scroll_container.axisDeltaPx(delta, discrete);
    self.bar.tray.authorize(native.desktop_hardware_active(self.server));
    if ((menu == .tray or menu == .none) and self.bar.tray.scroll(pixels, discrete)) {
        self.bar.layoutMenu();
        self.bar.dirty = true;
        return true;
    }
    const changed = switch (menu) {
        .settings => self.bar.settings.scroll(pixels),
        .volume => self.bar.volume.scroll(delta, discrete, self.target.shift),
        .network => self.bar.network.scroll(pixels),
        .sources => self.bar.sources.scroll(pixels),
        .emoji => self.bar.emoji.wheel(pixels),
        .transfers => self.bar.transfers.scrollBy(pixels),
        .notices => self.bar.notices.wheel(pixels),
        .start => self.bar.start.scroll(pixels),
        else => false,
    };
    if (!changed) return false;
    self.bar.dirty = true;
    return true;
}

pub fn panelButton(context: ?*anyopaque, code: u32, pressed: bool) callconv(.c) u64 {
    const self = from(context);
    if (pressed) self.text_paste.cancel();
    self.updateNetworkAuthorization();
    self.updateSourceAuthorization();
    self.bar.tray.authorize(native.desktop_hardware_active(self.server));
    if (self.bar.picker.open and !self.pickerStillValid()) {
        self.bar.dismiss();
        return 0;
    }
    const id = self.bar.button(self.server, code, pressed, &self.app.?);
    self.runTransferIntent();
    self.runWorkspaceSelection();
    if (self.bar.audio_feedback) {
        self.bar.audio_feedback = false;
        if (@import("taskbar/native_osd.zig").audioState(&self.audio.snapshot, false)) |feedback|
            self.osd.show(feedback, ui.anim.nowMs());
    }
    if (self.bar.picker.takePreference()) |desired| self.queueCapturePreference(desired) catch |err| self.capturePreferenceSaved(desired, err);
    if (self.bar.picker.take()) |target| {
        // Keep the retired picker invisible during capture submission.
        // repaint() reorders the scene before the capture ticket stages.
        const mode = self.bar.picker.mode;
        const save = self.bar.picker.save_to_disk;
        native.desktop_capture_picker_retire(self.server);
        if (mode == .recording) {
            self.queueRecording(target) catch |err| recordingReport(self, @import("i18n").tr("Recording failed"), @errorName(err));
        } else self.screenshot.request(target, save) catch |err|
            captureReport(self, @import("i18n").tr("Screenshot failed"), @errorName(err));
        self.bar.picker.dismiss();
        self.bar.dirty = true;
    }
    self.runPowerSelection();
    self.runEmojiSelection();
    _ = self.keys.syncMenu();
    return id;
}

/// A tiled desktop in the mode used last, or a stacking one.
pub fn setNativeLayout(self: *Host, enabled: bool) void {
    setNativeMode(self, if (!enabled) .classic else if (native.desktop_layout_scrolling(self.server)) .scrolling else .tiling);
}

/// `classic`, `tiling` or `scrolling`.
pub fn setNativeMode(self: *Host, mode: @import("config").loader.DesktopMode) void {
    if (mode.tiled()) native.desktop_layout_set_scrolling(self.server, mode == .scrolling);
    native.desktop_layout_set(self.server, mode.tiled());
    // Choose the configured profile for this session without changing
    // the user's installed default desktop preferences.
    if (self.preferences) |*prefs| prefs.compositor.desktop_mode = mode;
}

pub fn runWorkspaceSelection(self: *Host) void {
    const id = self.bar.workspace_selection orelse return;
    self.bar.workspace_selection = null;
    if (!native.desktop_hardware_active(self.server)) return;
    self.text_paste.cancel();
    self.bar.dismiss();
    if (self.app) |*app| self.shell_ime.retire(&self.bar, app);
    const menu = @import("taskbar/native_workspace_menu.zig");
    switch (id) {
        menu.classic_id => self.setNativeLayout(false),
        menu.tiling_id => self.setNativeMode(.tiling),
        menu.scrolling_id => self.setNativeMode(.scrolling),
        menu.floating_id => _ = native.desktop_layout_workspace_toggle(self.server),
        else => _ = native.desktop_workspace_select(self.server, id),
    }
    native.desktop_workspace_state(self.server, &self.bar.workspace_state);
    self.bar.layoutMenu();
    self.bar.dirty = true;
}

pub fn runTransferIntent(self: *Host) void {
    const intent = self.bar.transfer_intent orelse return;
    self.bar.transfer_intent = null;
    const client = self.transfer_client orelse return;
    if (!native.desktop_hardware_active(self.server) or !@import("taskbar/native_transfers.zig").valid(intent, &client.model, client.connection_epoch)) return;
    const home = self.env.getPosix("HOME") orelse "/";
    switch (intent.role) {
        .pause_all => {
            const resume_all = client.model.summary().all_paused;
            for (client.model.liveJobs()) |job| {
                if (job.cancel_requested or job.state.isTerminal() or job.state == .seeding or job.choose_files or job.kind == .extract) continue;
                if (resume_all and job.state == .paused) client.control(.@"resume", job.id);
                if (!resume_all and job.state != .paused) client.control(.pause, job.id);
            }
        },
        .pause => if (client.model.find(intent.id)) |job| client.control(if (job.state == .paused) .@"resume" else .pause, job.id),
        .@"resume" => client.control(.@"resume", intent.id),
        .cancel => client.control(.cancel, intent.id),
        .stop_seeding => client.control(.pause, intent.id),
        .resolve, .choose, .destination => {
            const job = client.model.find(intent.id) orelse return;
            client.openWindow(if (job.destination.len > 0) job.destination.slice() else home, if (intent.role == .destination) null else job.id);
            self.bar.transfers.dismiss();
        },
        .done_row, .show => {
            for (client.model.doneJobs()) |job| if (job.id == intent.id) {
                client.openWindow(job.destination.slice(), null);
                break;
            };
            self.bar.transfers.dismiss();
        },
        .open_files => {
            client.openWindow(home, null);
            self.bar.transfers.dismiss();
        },
        .dismiss_done => client.dismissDone(intent.id),
        .clear_done => client.clearDone(),
        else => return,
    }
    self.bar.layoutMenu();
    self.bar.dirty = true;
}

pub fn runPowerSelection(self: *Host) void {
    const action = self.bar.power_menu.take() orelse return;
    self.bar.layoutMenu();
    self.bar.dirty = true;
    switch (action) {
        .lock_screen => if (auth_enabled) {
            _ = native.desktop_lock_pending(self.server);
        },
        .quit => @import("native_sounds.zig").quit(self),
        .reboot, .poweroff, .@"suspend" => if (self.power_actions) |*power| {
            const kind: @import("session/power.zig").Kind = switch (action) {
                .reboot => .reboot,
                .poweroff => .poweroff,
                .@"suspend" => .@"suspend",
                else => unreachable,
            };
            // Clicks and keys both end here. Input is revoked while another
            // session is in front; do not depend on that alone.
            if (!native.desktop_in_front(self.server) or !power.request(kind)) self.notifyPowerUnavailable();
        } else self.notifyPowerUnavailable(),
        else => {},
    }
}

pub fn notifyPowerUnavailable(self: *Host) void {
    powerFailure(self, @import("i18n").tr("Power action failed"), @import("i18n").tr("Not available on this system."));
}

pub fn bind(context: ?*anyopaque, registry: ?*anyopaque, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    from(context).bar.inspection.bind(@ptrCast(@alignCast(registry.?)), name, std.mem.span(interface), version);
}

pub fn attach(context: ?*anyopaque, surface: ?*anyopaque) callconv(.c) void {
    const bar = &from(context).bar;
    bar.inspection.attach(@ptrCast(@alignCast(surface.?)), bar, Bar.snapshot);
}

pub fn unbind(context: ?*anyopaque) callconv(.c) void {
    from(context).bar.inspection.deinit();
}
